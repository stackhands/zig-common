//! Batched asynchronous filesystem metadata (`IORING_OP_STATX`) powered by
//! Zig's built-in `std.os.linux.IoUring` (zero C/liburing dependencies).
//!
//! On high-latency parallel filesystems (GPFS, Lustre, NFSv4, BeeGFS, Ceph,
//! CVMFS), overlapping 32–128 `statx(2)` requests per `io_uring_enter(2)` hides
//! metadata-server round-trip latency across directory listings. Passing
//! `AT_STATX_DONT_SYNC` avoids Lustre OST glimpse RPCs and NFS server getattr
//! round trips when cached inode attributes suffice.
//!
//! When `io_uring_setup(2)` is blocked (`kernel.io_uring_disabled`, seccomp,
//! or Linux < 5.6 without `IORING_OP_STATX`), `BatchStat` falls back
//! transparently to synchronous `fsx.statAtFlags` with identical results.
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

/// Reusable batched `statx` engine. Create once per tree walk and reuse
/// across directories to amortize ring setup (`io_uring_setup(2)`) and
/// scratch buffer allocations.
pub const BatchStat = struct {
    ring: ?linux.IoUring,
    depth: u16,

    /// Initialize an `io_uring` ring of `entries` slots (power-of-2, clamped
    /// to `[8, 256]`). Passing `0` chooses synchronous mode (ideal for `tmpfs`
    /// where ring setup overhead outweighs syscall savings). Never fails if
    /// `io_uring` is disabled or unsupported: degrades cleanly to sync mode.
    pub fn init(entries: u16) BatchStat {
        if (entries == 0) return initSync();
        const clamped: u16 = std.math.ceilPowerOfTwo(u16, @max(@min(entries, 256), 8)) catch 64;
        const ring = linux.IoUring.init(clamped, 0) catch null;
        return .{ .ring = ring, .depth = clamped };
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
        return .{ .ring = null, .depth = 64 };
    }

    pub fn deinit(self: *BatchStat) void {
        if (self.ring) |*r| {
            r.deinit();
            self.ring = null;
        }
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
        const flags: u32 = if (follow) 0 else (linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT);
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
    /// on Lustre, GPFS, NFS, and CVMFS) and `STATX` mask. Uses a single contiguous
    /// NUL-delimited path arena per batch — zero per-filename heap allocations.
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

        const batch_cap: usize = @min(names.len, @as(usize, self.depth));
        const raw_bufs = try a.alloc(linux.Statx, batch_cap);
        defer a.free(raw_bufs);
        const cqes = try a.alloc(linux.io_uring_cqe, batch_cap);
        defer a.free(cqes);

        // Single contiguous buffer holding NUL-terminated filenames for the whole chunk.
        var path_arena: std.ArrayList(u8) = .empty;
        defer path_arena.deinit(a);
        const path_offsets = try a.alloc(usize, batch_cap);
        defer a.free(path_offsets);
        const valid_entry = try a.alloc(bool, batch_cap);
        defer a.free(valid_entry);

        var offset: usize = 0;
        while (offset < names.len) {
            const count = @min(batch_cap, names.len - offset);
            path_arena.clearRetainingCapacity();

            // Pre-size path_arena once so pointers never invalidate during SQE population.
            var total_bytes: usize = 0;
            for (0..count) |i| {
                const name = names[offset + i];
                if (name.len == 0 or name.len >= sys.path_max or std.mem.indexOfScalar(u8, name, 0) != null) {
                    valid_entry[i] = false;
                    out[offset + i] = .{ .err = if (name.len >= sys.path_max) error.NameTooLong else error.InvalidArgument };
                } else {
                    valid_entry[i] = true;
                    total_bytes += name.len + 1;
                }
            }
            try path_arena.ensureTotalCapacity(a, total_bytes);
            for (0..count) |i| {
                if (!valid_entry[i]) continue;
                const name = names[offset + i];
                path_offsets[i] = path_arena.items.len;
                path_arena.appendSliceAssumeCapacity(name);
                path_arena.appendAssumeCapacity(0);
            }

            var submitted_count: usize = 0;
            var ring = &self.ring.?;
            for (0..count) |i| {
                if (!valid_entry[i]) continue;
                const start = path_offsets[i];
                const zslice: [:0]const u8 = path_arena.items[start .. start + names[offset + i].len :0];
                raw_bufs[i] = std.mem.zeroes(linux.Statx);
                _ = ring.statx(@intCast(i), dir, zslice, flags, mask, &raw_bufs[i]) catch {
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
                const got = ring.copy_cqes(cqes[0..@min(cqes.len, submitted_count - seen)], 1) catch {
                    self.deinit();
                    statxSync(dir, names[offset..], flags, mask, out[offset..]);
                    return;
                };
                for (cqes[0..got]) |cqe| {
                    const idx: usize = @intCast(cqe.user_data);
                    if (cqe.res == 0) {
                        out[offset + idx] = .{ .ok = fsx.statFromStatx(raw_bufs[idx]) };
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
};

fn statxSync(dir: fsx.fd_t, names: []const []const u8, flags: u32, mask: linux.STATX, out: []StatOutcome) void {
    for (names, 0..) |name, i| {
        if (fsx.statAtFlags(dir, name, flags, mask)) |st| {
            out[i] = .{ .ok = st };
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

    // Also verify AT_STATX_DONT_SYNC mode with minimal mask matches.
    const dont_sync_flags: u32 = linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT | linux.AT.STATX_DONT_SYNC;
    const min_mask: linux.STATX = .{ .TYPE = true, .MODE = true, .INO = true, .NLINK = true, .MNT_ID = true };
    try ring_engine.statxAllWithFlags(gpa, scratch.fd, names_const, dont_sync_flags, min_mask, out_ring);
    try std.testing.expect(out_ring[0].ok.isReg());
    try std.testing.expect(out_ring[40].ok.isDir());
    try std.testing.expect(out_ring[41].ok.isLink());
    try std.testing.expectEqual(error.NotFound, out_ring[42].err);
}
