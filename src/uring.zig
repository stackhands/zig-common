//! Batched asynchronous filesystem operations (`IORING_OP_STATX`,
//! `IORING_OP_UNLINKAT`) powered by Zig's built-in `std.os.linux.IoUring`
//! (zero C/liburing dependencies).
//!
//! On high-latency parallel filesystems (GPFS, Lustre, NFSv4, BeeGFS, Ceph,
//! CVMFS), overlapping 32–128 `statx(2)` or `unlinkat(2)` requests per
//! `io_uring_enter(2)` hides metadata-server round-trip latency across
//! directory listings and recursive cleanups. Passing `AT_STATX_DONT_SYNC`
//! with a minimal `STATX` mask avoids Lustre OST glimpse RPCs and NFS server
//! getattr round trips when cached inode attributes suffice.
//!
//! Ring initialization prefers Linux 6.1+ `IORING_SETUP_SINGLE_ISSUER |
//! IORING_SETUP_DEFER_TASKRUN` (eliminating `uring_lock` acquisition and
//! cross-CPU IPI task_work wakeups on single-threaded walkers), falling back
//! gracefully through `IORING_SETUP_COOP_TASKRUN` -> vanilla `0` -> synchronous
//! mode when older kernels, `kernel.io_uring_disabled`, or seccomp disallow it.
//!
//! Per-batch kernel buffers (`Statx[]`, `io_uring_cqe[]`, path arena, offset
//! tables) are carved out of a single reusable page-backed slab owned by
//! `BatchStat`, giving zero heap allocations per directory traversal.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const sys = @import("sys.zig");
const fsx = @import("fsx.zig");
const fsprofile = @import("fsprofile.zig");
const test_support = @import("test_support.zig");

const Allocator = std.mem.Allocator;

/// Outcome for one entry in a batched `statx` call.
pub const StatOutcome = union(enum) {
    ok: fsx.Stat,
    err: fsx.Error,
};

/// Outcome for one entry in a batched `unlinkat` call.
pub const UnlinkOutcome = union(enum) {
    ok,
    err: fsx.Error,
};

const max_depth: usize = 256;
const inline_path_arena_bytes: usize = 64 * 1024;

/// Single contiguous scratch slab owned by `BatchStat` so repeated per-directory
/// calls perform zero heap allocations and never retain pointers into a caller's
/// ephemeral arena allocator.
const ScratchSlab = struct {
    raw_bufs: [max_depth]linux.Statx,
    cqes: [max_depth]linux.io_uring_cqe,
    path_offsets: [max_depth]usize,
    valid_entry: [max_depth]bool,
    path_buf: [inline_path_arena_bytes]u8,
};

fn initRingWithFlags(depth: u16, flags: u32) ?linux.IoUring {
    return linux.IoUring.init(depth, flags) catch null;
}

fn initBestRing(depth: u16) ?linux.IoUring {
    // Linux 6.1+: SINGLE_ISSUER | DEFER_TASKRUN avoids uring_lock and IPIs.
    if (initRingWithFlags(depth, linux.IORING_SETUP_SINGLE_ISSUER | linux.IORING_SETUP_DEFER_TASKRUN)) |r| return r;
    // Linux 6.0 / 5.19+: COOP_TASKRUN avoids interrupting userspace via IPIs.
    if (initRingWithFlags(depth, linux.IORING_SETUP_SINGLE_ISSUER | linux.IORING_SETUP_COOP_TASKRUN)) |r| return r;
    if (initRingWithFlags(depth, linux.IORING_SETUP_COOP_TASKRUN)) |r| return r;
    // Linux 5.6+: vanilla ring.
    return initRingWithFlags(depth, 0);
}

/// Reusable batched `statx`/`unlinkat` engine. Create once per tree walk and
/// reuse across directories to amortize ring setup (`io_uring_setup(2)`) and
/// scratch slab allocation.
pub const BatchStat = struct {
    ring: ?linux.IoUring,
    depth: u16,
    /// Separate capability flag for `IORING_OP_UNLINKAT` (Linux 5.11+), so a
    /// Linux 5.6–5.10 kernel keeps using `io_uring` for `statx` even if
    /// `unlinkat` degrades to synchronous mode.
    unlink_supported: bool = true,
    slab: ?*ScratchSlab = null,

    /// Initialize an `io_uring` ring of `entries` slots (power-of-2, clamped
    /// to `[8, 256]`). Passing `0` chooses synchronous mode (ideal for `tmpfs`
    /// where ring setup overhead outweighs syscall savings). Never fails if
    /// `io_uring` is disabled or unsupported: degrades cleanly to sync mode.
    pub fn init(entries: u16) BatchStat {
        if (entries == 0) return initSync();
        const clamped: u16 = std.math.ceilPowerOfTwo(u16, @max(@min(entries, max_depth), 8)) catch 64;
        const ring = initBestRing(clamped);
        return .{ .ring = ring, .depth = clamped, .unlink_supported = ring != null, .slab = null };
    }

    /// Initialize tuned automatically for a probed filesystem `Profile`
    /// (e.g., depth 128 on GPFS/Lustre/BeeGFS, 64 on NFS, 32 on local/CVMFS,
    /// sync on tmpfs/GVFS).
    pub fn initForProfile(prof: fsprofile.Profile) BatchStat {
        return init(prof.uring_batch_depth);
    }

    /// Initialize explicitly in synchronous fallback mode (useful for testing
    /// or when the caller knows `io_uring` should not be touched).
    pub fn initSync() BatchStat {
        return .{ .ring = null, .depth = 64, .unlink_supported = false, .slab = null };
    }

    pub fn deinit(self: *BatchStat) void {
        if (self.ring) |*r| {
            r.deinit();
            self.ring = null;
        }
        self.unlink_supported = false;
        if (self.slab) |s| {
            std.heap.page_allocator.destroy(s);
            self.slab = null;
        }
    }

    fn ensureSlab(self: *BatchStat) Allocator.Error!*ScratchSlab {
        if (self.slab) |s| return s;
        const s = try std.heap.page_allocator.create(ScratchSlab);
        self.slab = s;
        return s;
    }

    /// True when backed by a live kernel `io_uring` ring.
    pub fn usingUring(self: *const BatchStat) bool {
        return self.ring != null;
    }

    /// Issue `statx(2)` for every entry in `names` relative to `dir`, writing
    /// results into `out` (`out.len == names.len`). Non-following calls pass
    /// `AT_SYMLINK_NOFOLLOW | AT_NO_AUTOMOUNT` identically to `fsx.statAt`.
    pub fn statxAll(
        self: *BatchStat,
        a: Allocator,
        dir: fsx.fd_t,
        names: []const []const u8,
        follow: bool,
        out: []StatOutcome,
    ) Allocator.Error!void {
        const flags: u32 = linux.AT.NO_AUTOMOUNT | (if (follow) @as(u32, 0) else linux.AT.SYMLINK_NOFOLLOW);
        return self.statxAllWithFlags(a, dir, names, flags, fsx.default_statx_mask, out);
    }

    /// Issue `statx(2)` for every entry in `names` relative to `dir`, selecting
    /// `AT_STATX_DONT_SYNC` automatically from `prof.statxFlags(follow)`.
    pub fn statxAllForProfile(
        self: *BatchStat,
        a: Allocator,
        dir: fsx.fd_t,
        names: []const []const u8,
        follow: bool,
        prof: fsprofile.Profile,
        out: []StatOutcome,
    ) Allocator.Error!void {
        return self.statxAllWithFlags(a, dir, names, prof.statxFlags(follow), fsx.default_statx_mask, out);
    }

    /// Issue `statx(2)` with explicit `AT_*` flags (e.g. `AT_STATX_DONT_SYNC`
    /// on Lustre, GPFS, NFS, and CVMFS) and `STATX` mask. Uses the reusable
    /// per-engine `ScratchSlab` for zero heap allocations per directory.
    pub fn statxAllWithFlags(
        self: *BatchStat,
        a: Allocator,
        dir: fsx.fd_t,
        names: []const []const u8,
        flags: u32,
        mask: linux.STATX,
        out: []StatOutcome,
    ) Allocator.Error!void {
        std.debug.assert(out.len == names.len);
        if (names.len == 0) return;

        // For tiny batches (< 4 entries) or no ring, sync avoids io_uring_enter overhead.
        if (self.ring == null or names.len < 4) {
            statxSync(dir, names, flags, mask, out);
            return;
        }

        const slab = try self.ensureSlab();
        const batch_cap: usize = @min(names.len, @as(usize, self.depth));

        var overflow_arena: std.ArrayList(u8) = .empty;
        defer overflow_arena.deinit(a);

        var offset: usize = 0;
        while (offset < names.len) {
            const count = @min(batch_cap, names.len - offset);

            var total_bytes: usize = 0;
            for (0..count) |i| {
                const name = names[offset + i];
                if (name.len == 0 or name.len >= sys.path_max or std.mem.indexOfScalar(u8, name, 0) != null) {
                    slab.valid_entry[i] = false;
                    out[offset + i] = .{ .err = if (name.len >= sys.path_max) error.NameTooLong else error.InvalidArgument };
                } else {
                    slab.valid_entry[i] = true;
                    total_bytes += name.len + 1;
                }
            }

            const arena_bytes: []u8 = if (total_bytes <= slab.path_buf.len)
                slab.path_buf[0..total_bytes]
            else blk: {
                overflow_arena.clearRetainingCapacity();
                try overflow_arena.ensureTotalCapacity(a, total_bytes);
                overflow_arena.items.len = total_bytes;
                break :blk overflow_arena.items;
            };

            var write_pos: usize = 0;
            for (0..count) |i| {
                if (!slab.valid_entry[i]) continue;
                const name = names[offset + i];
                slab.path_offsets[i] = write_pos;
                @memcpy(arena_bytes[write_pos .. write_pos + name.len], name);
                arena_bytes[write_pos + name.len] = 0;
                write_pos += name.len + 1;
            }

            var submitted_count: usize = 0;
            var ring = &self.ring.?;
            for (0..count) |i| {
                if (!slab.valid_entry[i]) continue;
                const start = slab.path_offsets[i];
                const zslice: [:0]const u8 = arena_bytes[start .. start + names[offset + i].len :0];
                slab.raw_bufs[i] = std.mem.zeroes(linux.Statx);
                _ = ring.statx(@intCast(i), dir, zslice, flags, mask, &slab.raw_bufs[i]) catch {
                    self.deinit();
                    statxSync(dir, names[offset..], flags, mask, out[offset..]);
                    return;
                };
                submitted_count += 1;
            }

            if (submitted_count == 0) {
                offset += count;
                continue;
            }

            _ = ring.submit_and_wait(@intCast(submitted_count)) catch {
                self.deinit();
                statxSync(dir, names[offset..], flags, mask, out[offset..]);
                return;
            };

            var seen: usize = 0;
            var unsupported_op = false;
            while (seen < submitted_count) {
                const got = ring.copy_cqes(slab.cqes[0..@min(batch_cap, submitted_count - seen)], 1) catch {
                    self.deinit();
                    statxSync(dir, names[offset..], flags, mask, out[offset..]);
                    return;
                };
                for (slab.cqes[0..got]) |cqe| {
                    const idx = batchIndex(cqe.user_data, count) orelse {
                        self.deinit();
                        statxSync(dir, names[offset..], flags, mask, out[offset..]);
                        return;
                    };
                    if (cqe.res == 0) {
                        out[offset + idx] = .{ .ok = fsx.statFromStatx(slab.raw_bufs[idx]) };
                    } else {
                        const raw_rc: usize = @bitCast(@as(isize, cqe.res));
                        const e = linux.errno(raw_rc);
                        if (e == .NOSYS or e == .OPNOTSUPP) {
                            unsupported_op = true;
                        }
                        if (sys.result(raw_rc)) |_| {
                            out[offset + idx] = .{ .err = error.Unexpected };
                        } else |err| {
                            out[offset + idx] = .{ .err = err };
                        }
                    }
                }
                seen += got;
            }

            if (unsupported_op) {
                self.deinit();
                statxSync(dir, names[offset..], flags, mask, out[offset..]);
                return;
            }

            offset += count;
        }
    }

    /// Issue `unlinkat(2)` for every entry in `names` relative to `dir`
    /// (`flags` = `0` for files/symlinks or `linux.AT.REMOVEDIR` for empty
    /// directories), writing per-entry outcomes into `out`. Overlaps up to
    /// `self.depth` unlinks in flight via `IORING_OP_UNLINKAT` (Linux 5.11+),
    /// falling back transparently to synchronous `sys.unlinkat` on older
    /// kernels or when `io_uring` is unavailable.
    pub fn unlinkAtAll(
        self: *BatchStat,
        a: Allocator,
        dir: fsx.fd_t,
        names: []const []const u8,
        flags: u32,
        out: []UnlinkOutcome,
    ) Allocator.Error!void {
        std.debug.assert(out.len == names.len);
        if (names.len == 0) return;

        if (self.ring == null or !self.unlink_supported or names.len < 4) {
            unlinkSync(dir, names, flags, out);
            return;
        }

        const slab = try self.ensureSlab();
        const batch_cap: usize = @min(names.len, @as(usize, self.depth));

        var overflow_arena: std.ArrayList(u8) = .empty;
        defer overflow_arena.deinit(a);

        var offset: usize = 0;
        while (offset < names.len) {
            const count = @min(batch_cap, names.len - offset);

            var total_bytes: usize = 0;
            for (0..count) |i| {
                const name = names[offset + i];
                if (name.len == 0 or name.len >= sys.path_max or std.mem.indexOfScalar(u8, name, 0) != null) {
                    slab.valid_entry[i] = false;
                    out[offset + i] = .{ .err = if (name.len >= sys.path_max) error.NameTooLong else error.InvalidArgument };
                } else {
                    slab.valid_entry[i] = true;
                    total_bytes += name.len + 1;
                }
            }

            const arena_bytes: []u8 = if (total_bytes <= slab.path_buf.len)
                slab.path_buf[0..total_bytes]
            else blk: {
                overflow_arena.clearRetainingCapacity();
                try overflow_arena.ensureTotalCapacity(a, total_bytes);
                overflow_arena.items.len = total_bytes;
                break :blk overflow_arena.items;
            };

            var write_pos: usize = 0;
            for (0..count) |i| {
                if (!slab.valid_entry[i]) continue;
                const name = names[offset + i];
                slab.path_offsets[i] = write_pos;
                @memcpy(arena_bytes[write_pos .. write_pos + name.len], name);
                arena_bytes[write_pos + name.len] = 0;
                write_pos += name.len + 1;
            }

            var submitted_count: usize = 0;
            var ok: [max_depth]bool = std.mem.zeroes([max_depth]bool);
            var ring = &self.ring.?;
            for (0..count) |i| {
                if (!slab.valid_entry[i]) continue;
                const start = slab.path_offsets[i];
                const zptr: [*:0]const u8 = @ptrCast(arena_bytes[start..].ptr);
                _ = ring.unlinkat(@intCast(i), dir, zptr, flags) catch {
                    abandonUnlink(self, slab, dir, names[offset..], flags, out[offset..], count, &ok);
                    return;
                };
                submitted_count += 1;
            }

            if (submitted_count == 0) {
                offset += count;
                continue;
            }

            _ = ring.submit_and_wait(@intCast(submitted_count)) catch {
                abandonUnlink(self, slab, dir, names[offset..], flags, out[offset..], count, &ok);
                return;
            };

            var seen: usize = 0;
            var unsupported_n: usize = 0;
            var bad_cqe = false;
            while (seen < submitted_count) {
                const got = ring.copy_cqes(slab.cqes[0..@min(batch_cap, submitted_count - seen)], 1) catch {
                    abandonUnlink(self, slab, dir, names[offset..], flags, out[offset..], count, &ok);
                    return;
                };
                for (slab.cqes[0..got]) |cqe| {
                    const idx = batchIndex(cqe.user_data, count) orelse {
                        bad_cqe = true;
                        continue;
                    };
                    if (cqe.res == 0) {
                        ok[idx] = true;
                        out[offset + idx] = .ok;
                    } else {
                        const raw_rc: usize = @bitCast(@as(isize, cqe.res));
                        const e = linux.errno(raw_rc);
                        if (e == .NOSYS or e == .OPNOTSUPP or e == .INVAL) unsupported_n += 1;
                        if (sys.result(raw_rc)) |_| {
                            out[offset + idx] = .{ .err = error.Unexpected };
                        } else |err| {
                            out[offset + idx] = .{ .err = err };
                        }
                    }
                }
                seen += got;
            }

            if (bad_cqe) {
                abandonUnlink(self, slab, dir, names[offset..], flags, out[offset..], count, &ok);
                return;
            }

            // Linux 5.6-5.10 posts -EINVAL for IORING_OP_UNLINKAT. Only an
            // all-unsupported batch means the opcode is missing. Successes
            // stay put; a mixed batch syncs the other entries and keeps the ring.
            if (unsupported_n == submitted_count) {
                self.unlink_supported = false;
                unlinkSyncSkipped(dir, names[offset..], flags, out[offset..], count, &ok, true);
                return;
            }
            if (unsupported_n > 0) {
                unlinkSyncSkipped(dir, names[offset..], flags, out[offset..], count, &ok, false);
            }

            offset += count;
        }
    }
};

fn batchIndex(user_data: u64, count: usize) ?usize {
    const idx = std.math.cast(usize, user_data) orelse return null;
    if (idx >= count) return null;
    return idx;
}

fn discardRing(self: *BatchStat) void {
    const depth = self.depth;
    if (self.ring) |*r| {
        r.deinit();
        self.ring = null;
    }
    self.ring = initBestRing(depth);
    self.unlink_supported = self.ring != null;
}

fn abandonUnlink(
    self: *BatchStat,
    slab: *ScratchSlab,
    dir: fsx.fd_t,
    names: []const []const u8,
    flags: u32,
    out: []UnlinkOutcome,
    batch_count: usize,
    ok: *[max_depth]bool,
) void {
    if (self.ring) |*ring| {
        const cap = @min(batch_count, slab.cqes.len);
        while (cap > 0) {
            const got = ring.copy_cqes(slab.cqes[0..cap], 0) catch break;
            if (got == 0) break;
            for (slab.cqes[0..got]) |cqe| {
                const idx = batchIndex(cqe.user_data, batch_count) orelse continue;
                if (cqe.res != 0) continue;
                ok[idx] = true;
                out[idx] = .ok;
            }
        }
    }
    // deinit drops unsubmitted SQEs before path bytes are reused.
    discardRing(self);
    unlinkSyncSkipped(dir, names, flags, out, batch_count, ok, true);
}

fn unlinkSyncSkipped(
    dir: fsx.fd_t,
    names: []const []const u8,
    flags: u32,
    out: []UnlinkOutcome,
    batch_count: usize,
    skip: *const [max_depth]bool,
    include_tail: bool,
) void {
    const n = @min(batch_count, names.len);
    for (0..n) |i| {
        if (skip[i]) continue;
        if (sys.unlinkat(dir, names[i], flags)) |_| {
            out[i] = .ok;
        } else |err| {
            out[i] = .{ .err = err };
        }
    }
    if (include_tail and n < names.len) unlinkSync(dir, names[n..], flags, out[n..]);
}

fn statxSync(dir: fsx.fd_t, names: []const []const u8, flags: u32, mask: linux.STATX, out: []StatOutcome) void {
    for (names, 0..) |name, i| {
        if (fsx.statAtFlags(dir, name, flags, mask)) |st| {
            out[i] = .{ .ok = st };
        } else |err| {
            out[i] = .{ .err = err };
        }
    }
}

fn unlinkSync(dir: fsx.fd_t, names: []const []const u8, flags: u32, out: []UnlinkOutcome) void {
    for (names, 0..) |name, i| {
        if (sys.unlinkat(dir, name, flags)) |_| {
            out[i] = .ok;
        } else |err| {
            out[i] = .{ .err = err };
        }
    }
}

test "BatchStat io_uring and synchronous fallback produce identical Stat results" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "uring-batch-statx");
    defer scratch.deinit();

    // Create 40 files, a subdirectory, and a symlink (exceeding small ring depth 16
    // to exercise multi-chunk submission and draining).
    var names_list: std.ArrayList([]u8) = .empty;
    defer {
        for (names_list.items) |n| gpa.free(n);
        names_list.deinit(gpa);
    }

    for (0..40) |i| {
        const name = try std.fmt.allocPrint(gpa, "file_{d:0>2}.dat", .{i});
        try names_list.append(gpa, name);
        const fd = try sys.openat(scratch.fd, name, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600);
        defer sys.close(fd);
        const content = try std.fmt.allocPrint(gpa, "payload-{d}\n", .{i});
        defer gpa.free(content);
        try sys.writeAll(fd, content);
    }
    _ = try sys.call(linux.mkdirat, .{ scratch.fd, "subdir", @as(linux.mode_t, 0o755) });
    try names_list.append(gpa, try gpa.dupe(u8, "subdir"));
    _ = try sys.call(linux.symlinkat, .{ "file_00.dat", scratch.fd, "sym_link" });
    try names_list.append(gpa, try gpa.dupe(u8, "sym_link"));
    try names_list.append(gpa, try gpa.dupe(u8, "does_not_exist"));

    const names_const: []const []const u8 = names_list.items;
    const out_ring = try gpa.alloc(StatOutcome, names_const.len);
    defer gpa.free(out_ring);
    const out_sync = try gpa.alloc(StatOutcome, names_const.len);
    defer gpa.free(out_sync);

    var ring_engine = BatchStat.init(16);
    defer ring_engine.deinit();
    var sync_engine = BatchStat.initSync();
    defer sync_engine.deinit();

    try ring_engine.statxAll(gpa, scratch.fd, names_const, false, out_ring);
    try sync_engine.statxAll(gpa, scratch.fd, names_const, false, out_sync);

    for (out_ring, out_sync) |r, s| {
        switch (s) {
            .ok => |sst| {
                const rst = switch (r) {
                    .ok => |v| v,
                    .err => return error.TestUnexpectedResult,
                };
                try std.testing.expectEqual(sst.ino, rst.ino);
                try std.testing.expectEqual(sst.dev, rst.dev);
                try std.testing.expectEqual(sst.mode, rst.mode);
                try std.testing.expectEqual(sst.size, rst.size);
                try std.testing.expectEqual(sst.mnt_id, rst.mnt_id);
                try std.testing.expectEqual(sst.blksize, rst.blksize);
            },
            .err => |serr| {
                const rerr = switch (r) {
                    .err => |e| e,
                    .ok => return error.TestUnexpectedResult,
                };
                try std.testing.expectEqual(serr, rerr);
            },
        }
    }
    try std.testing.expect(out_ring[40].ok.isDir());
    try std.testing.expect(out_ring[41].ok.isLink());
    try std.testing.expectEqual(error.NotFound, out_ring[42].err);

    // Also verify AT_STATX_DONT_SYNC mode with minimal meta mask matches across reuse.
    const dont_sync_flags: u32 = linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT | linux.AT.STATX_DONT_SYNC;
    try ring_engine.statxAllWithFlags(gpa, scratch.fd, names_const, dont_sync_flags, fsx.meta_statx_mask, out_ring);
    try std.testing.expect(out_ring[0].ok.isReg());
    try std.testing.expect(out_ring[40].ok.isDir());
    try std.testing.expect(out_ring[41].ok.isLink());
    try std.testing.expectEqual(error.NotFound, out_ring[42].err);
}

test "BatchStat unlinkAtAll removes files and dirs via io_uring and sync fallback" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "uring-batch-unlink");
    defer scratch.deinit();

    var names_list: std.ArrayList([]u8) = .empty;
    defer {
        for (names_list.items) |n| gpa.free(n);
        names_list.deinit(gpa);
    }

    for (0..36) |i| {
        const name = try std.fmt.allocPrint(gpa, "tmp_{d:0>2}.bin", .{i});
        try names_list.append(gpa, name);
        const fd = try sys.openat(scratch.fd, name, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600);
        sys.close(fd);
    }
    try names_list.append(gpa, try gpa.dupe(u8, "never_existed.bin"));

    const outcomes = try gpa.alloc(UnlinkOutcome, names_list.items.len);
    defer gpa.free(outcomes);

    var engine = BatchStat.init(16);
    defer engine.deinit();
    try engine.unlinkAtAll(gpa, scratch.fd, names_list.items, 0, outcomes);

    for (0..36) |i| {
        try std.testing.expectEqual(UnlinkOutcome.ok, outcomes[i]);
        try std.testing.expectError(error.NotFound, fsx.statAt(scratch.fd, names_list.items[i], false));
    }
    try std.testing.expectEqual(UnlinkOutcome{ .err = error.NotFound }, outcomes[36]);

    // Also test AT_REMOVEDIR via sync fallback.
    var sync_engine = BatchStat.initSync();
    defer sync_engine.deinit();
    _ = try sys.call(linux.mkdirat, .{ scratch.fd, "d1", @as(linux.mode_t, 0o700) });
    _ = try sys.call(linux.mkdirat, .{ scratch.fd, "d2", @as(linux.mode_t, 0o700) });
    var dir_out: [3]UnlinkOutcome = undefined;
    try sync_engine.unlinkAtAll(gpa, scratch.fd, &.{ "d1", "d2", "d3" }, linux.AT.REMOVEDIR, &dir_out);
    try std.testing.expectEqual(UnlinkOutcome.ok, dir_out[0]);
    try std.testing.expectEqual(UnlinkOutcome.ok, dir_out[1]);
    try std.testing.expectEqual(UnlinkOutcome{ .err = error.NotFound }, dir_out[2]);
}

test "batchIndex rejects a completion outside the batch" {
    try std.testing.expectEqual(@as(?usize, 0), batchIndex(0, 4));
    try std.testing.expectEqual(@as(?usize, 3), batchIndex(3, 4));
    try std.testing.expect(batchIndex(4, 4) == null);
    try std.testing.expect(batchIndex(std.math.maxInt(u64), 4) == null);
}

test "unlinkSyncSkipped does not unlink a completion that already succeeded" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "uring-unlink-skip");
    defer scratch.deinit();
    const names = [_][]const u8{ "keep.bin", "drop.bin" };
    for (names) |name| {
        const fd = try sys.openat(scratch.fd, name, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600);
        sys.close(fd);
    }
    var out: [2]UnlinkOutcome = .{ .{ .err = error.Unexpected }, .{ .err = error.Unexpected } };
    var skip: [max_depth]bool = std.mem.zeroes([max_depth]bool);
    skip[0] = true;
    unlinkSyncSkipped(scratch.fd, &names, 0, &out, 2, &skip, false);
    try std.testing.expectEqual(UnlinkOutcome{ .err = error.Unexpected }, out[0]);
    try std.testing.expectEqual(UnlinkOutcome.ok, out[1]);
    _ = try fsx.statAt(scratch.fd, "keep.bin", false);
    try std.testing.expectError(error.NotFound, fsx.statAt(scratch.fd, "drop.bin", false));
}
