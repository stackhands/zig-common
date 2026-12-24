//! Rewrite an install prefix inside a staged or imported tree.
//!
//! Two relocation modes are supported:
//! - `Mode.cstring_in_place`: exact in-place C-string shortening for binary
//!   files. A shortened path keeps its length with redundant `/` after the
//!   new prefix; NUL padding is the fallback where no `/` can go.
//! - `Mode.elf_safe`: guards against two classes of binary corruption when
//!   relocating arbitrary EasyBuild/EESSI closures:
//!   1. Python `.pyc`/`.pyo` bytecode embeds `old` inside length-prefixed
//!      marshal strings; `.pyc` files are skipped (or dropped when
//!      `drop_stale_pycache` is set) rather than binary-patched.
//!   2. ELF `.dynstr` tables may tail-merge strings (`lld`, `gold`, `ld -O1`).
//!      Shortening a tail-merged entry with trailing NULs corrupts the shared
//!      suffix entry; `elf_safe` inspects `.dynamic` and `.dynsym` offsets,
//!      uses equal-length redundant-slash padding when safe, or refuses with
//!      a clear diagnostic so the caller can fall back to rebuild.
//!   3. Shebang (`#!`) lines in text scripts are checked against
//!      `max_shebang_len` (default 127 bytes, Linux `BINPRM_BUF_SIZE`).
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const fsx = @import("fsx.zig");
const atomic = @import("atomic.zig");
const pytext = @import("pytext.zig");
const dirseal = @import("dirseal.zig");
const elf_mod = @import("elf.zig");
const fsprofile = @import("fsprofile.zig");
const uring = @import("uring.zig");
const simd = @import("simd.zig");
const Allocator = std.mem.Allocator;

/// Refused, with the reason in the caller's `why`, or out of memory.
pub const Error = error{ Refused, OutOfMemory };

/// Binary relocation safety level.
pub const Mode = enum {
    /// Scan any NUL-containing file as C strings and NUL-pad shortened strings.
    cstring_in_place,
    /// Guard `.pyc`/`.pyo` bytecode, ELF `.dynstr` tail-merging, and `#!` length.
    elf_safe,
};

/// Behavior knobs for `relocateTree` and `rewriteBytes`.
pub const Options = struct {
    mode: Mode = .elf_safe,
    max_bytes: usize = 1 << 30,
    /// Maximum length (excluding trailing newline) of a rewritten `#!` line.
    /// Null disables the check (`cstring_in_place` default).
    max_shebang_len: ?usize = 127,
    /// When true in `elf_safe` mode, do not binary-patch `.pyc`/`.pyo` files.
    skip_pycache: bool = true,
    /// When true in `elf_safe` mode, remove `.pyc`/`.pyo` files containing `old`
    /// so Python regenerates them cleanly under `new`.
    drop_stale_pycache: bool = false,
    /// Allow equal-length redundant-slash padding when a `.dynstr` string is
    /// tail-merged and `new.len < old.len`.
    allow_equal_len_slash_pad: bool = true,
    /// Basenames skipped during tree walks (for example `.eb-staged-rebuild-complete`).
    skip_names: []const []const u8 = &.{},
    /// `each` flushes every rewritten file and the directories around it as
    /// it is published. `deferred` is for a private tree no one else reads
    /// until the caller moves it into place: the per-file flushes are
    /// skipped and the whole filesystem is flushed once (syncfs) before
    /// relocation returns. On GPFS a flush costs about a second, and the
    /// per-file flushes dominated a relocation of a few thousand files.
    flush: dirseal.Flush = .each,
    /// Optional test fault hook fired before unlinking `.ebsr-ready` in multi-link commits.
    fail_ready_unlink: ?*const fn () bool = null,
};

/// A prefix to rewrite: `old` becomes `new`.
pub const Pair = struct { old: []const u8, new: []const u8 };

/// Summary returned by `scanTree` describing how `old` appears in a tree.
pub const ScanReport = struct {
    text_files: usize = 0,
    binary_files: usize = 0,
    elf_files: usize = 0,
    pycache_files: usize = 0,
    symlinks: usize = 0,
    /// True if at least one non-pycache binary file contains `old`.
    has_binary_prefix_refs: bool = false,
    /// Longest `#!` line (bytes before `\n`) among scripts containing `old`.
    max_shebang_len: usize = 0,
};

fn pathChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '+' or c == '-';
}

/// True for Python compiled bytecode files (`.pyc` or `.pyo`).
pub fn isPycachePath(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".pyc") or std.mem.endsWith(u8, path, ".pyo");
}

fn partsOf(a: Allocator, path: []const u8) Allocator.Error![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(a);
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| if (seg.len > 0) try list.append(a, seg);
    return try list.toOwnedSlice(a);
}

/// Absolute path, or `fsx.normPath` when `fsx.absPath` fails for a reason
/// other than out of memory.
/// A removed working directory is that case.
fn absOrNorm(a: Allocator, path: []const u8) Allocator.Error![]u8 {
    return fsx.absPath(a, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fsx.normPath(a, path),
    };
}

/// Compute the differing prefix pair between `staged` and `live` by
/// stripping their longest shared directory suffix.
/// A relative path is normalized when `absPath` fails for any reason other
/// than out of memory, including a removed working directory.
pub fn prefixPair(a: Allocator, staged: []const u8, live: []const u8, why: *[]const u8) Error!Pair {
    const staged_abs = absOrNorm(a, staged) catch |err| return failOs(a, why, err, staged);
    defer a.free(staged_abs);
    const live_abs = absOrNorm(a, live) catch |err| return failOs(a, why, err, live);
    defer a.free(live_abs);
    const sp = try partsOf(a, staged_abs);
    defer a.free(sp);
    const lp = try partsOf(a, live_abs);
    defer a.free(lp);
    var shared: usize = 0;
    while (shared < sp.len and shared < lp.len and std.mem.eql(u8, sp[sp.len - 1 - shared], lp[lp.len - 1 - shared])) shared += 1;
    if (shared == 0) {
        why.* = try a.print("staged path {s} and live path {s} share no directory suffix", .{ staged, live });
        return error.Refused;
    }
    const old_body = try std.mem.join(a, "/", sp[0 .. sp.len - shared]);
    defer a.free(old_body);
    const new_body = try std.mem.join(a, "/", lp[0 .. lp.len - shared]);
    defer a.free(new_body);
    const old = try std.fmt.allocPrint(a, "/{s}", .{old_body});
    errdefer a.free(old);
    const new = try std.fmt.allocPrint(a, "/{s}", .{new_body});
    errdefer a.free(new);
    if (old.len <= 1 or new.len <= 1) {
        why.* = "refusing to rewrite an empty install prefix";
        return error.Refused;
    }
    return .{ .old = old, .new = new };
}

/// The bytes before `index` are an option that takes its path with no
/// separator, as in `-L/dir`, `-I/dir` and `-Wl,-R/dir`: a `-` and letters,
/// with no path character and no `/` before the `-`. Compiler and linker
/// flags in pkg-config files, libtool archives, `*-config` scripts and
/// CMake files carry a prefix this way.
fn afterOption(data: []const u8, index: usize) bool {
    var i = index;
    while (i > 0 and std.ascii.isAlphabetic(data[i - 1])) i -= 1;
    if (i == index or i == 0 or data[i - 1] != '-') return false;
    i -= 1;
    return i == 0 or (!pathChar(data[i - 1]) and data[i - 1] != '/');
}

pub const ReplaceResult = struct {
    bytes: []u8,
    count: usize,
    /// Offset of the first accepted match in the input. Meaningful when `count > 0`.
    at: usize = 0,
};

fn replacePrefixWithFinder(
    a: Allocator,
    data: []const u8,
    old: []const u8,
    new: []const u8,
    finder: simd.Finder,
    why: *[]const u8,
) Error!ReplaceResult {
    if (std.mem.eql(u8, old, new)) return .{ .bytes = try a.dupe(u8, data), .count = 0 };
    if (old.len == 0) {
        why.* = "refusing to rewrite an empty install prefix";
        return error.Refused;
    }
    if (std.mem.findAny(u8, new, "\n\"\x00") != null) {
        why.* = "refusing to write a prefix that contains a quote, newline, or NUL";
        return error.Refused;
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var count: usize = 0;
    var at: usize = 0;
    var cursor: usize = 0;
    var search: usize = 0;
    while (finder.findPos(data, search)) |hit| {
        const after = hit + old.len;
        const left_ok = hit == 0 or !pathChar(data[hit - 1]) or (old[0] == '/' and afterOption(data, hit));
        const right_ok = after >= data.len or !pathChar(data[after]);
        if (left_ok and right_ok) {
            if (count == 0) {
                try out.ensureTotalCapacity(a, data.len);
                at = hit;
            }
            try out.appendSlice(a, data[cursor..hit]);
            try out.appendSlice(a, new);
            cursor = after;
            search = after;
            count += 1;
        } else {
            search = hit + 1;
        }
    }
    if (count == 0) return .{ .bytes = try a.dupe(u8, data), .count = 0 };
    try out.appendSlice(a, data[cursor..]);
    return .{ .bytes = try out.toOwnedSlice(a), .count = count, .at = at };
}

/// Replace whole path-boundary occurrences of `old` with `new`. Inserted text
/// is never scanned again. An absolute `old` directly after an option, as in
/// `-L/old/lib`, is an occurrence too.
pub fn replacePrefix(a: Allocator, data: []const u8, old: []const u8, new: []const u8, why: *[]const u8) Error!ReplaceResult {
    return replacePrefixWithFinder(a, data, old, new, simd.Finder.init(old), why);
}

/// Pad a shorter POSIX path string to `target_len` by inserting redundant `/`
/// after the first `/` inside `prefix_len`, leaving the suffix byte-aligned
/// at the exact same offsets (preserving tail-merged `.dynstr` suffixes).
/// Returns null if `src` has no `/` before `prefix_len` or `src.len > target_len`.
fn equalLenSlashPad(a: Allocator, src: []const u8, prefix_len: usize, target_len: usize) Allocator.Error!?[]u8 {
    if (src.len > target_len) return null;
    if (src.len == target_len) return try a.dupe(u8, src);
    const pad = target_len - src.len;
    const search_end = @min(prefix_len, src.len);
    const slash = std.mem.indexOfScalar(u8, src[0..search_end], '/') orelse return null;
    var out = try a.alloc(u8, target_len);
    @memcpy(out[0 .. slash + 1], src[0 .. slash + 1]);
    @memset(out[slash + 1 .. slash + 1 + pad], '/');
    @memcpy(out[slash + 1 + pad ..], src[slash + 1 ..]);
    return out;
}

/// Pad `src`, a rewritten string that holds `new`, to `target_len` with
/// redundant `/` inside the path, so the string keeps its length. A program
/// can hold a path with its length compiled in (a C++ string literal, a
/// `kj::StringPtr`), and then reads NUL padding as part of the path: the
/// slashes are the same path to the kernel. The padding goes right after
/// `new` when a `/` follows it or the string ends there, and otherwise after
/// the last `/` inside `new`, never after a leading one. Returns null when
/// there is no such place.
fn slashPadAfterPrefix(a: Allocator, src: []const u8, new: []const u8, target_len: usize) Allocator.Error!?[]u8 {
    if (src.len > target_len) return null;
    const at = std.mem.indexOf(u8, src, new) orelse return null;
    const end = at + new.len;
    const cut = if (end == src.len or src[end] == '/')
        end
    else blk: {
        const last = std.mem.lastIndexOfScalar(u8, src[at..end], '/') orelse return null;
        if (last == 0) return null;
        break :blk at + last + 1;
    };
    const pad = target_len - src.len;
    var out = try a.alloc(u8, target_len);
    @memcpy(out[0..cut], src[0..cut]);
    @memset(out[cut .. cut + pad], '/');
    @memcpy(out[cut + pad ..], src[cut..]);
    return out;
}

fn readIntAt(comptime T: type, data: []const u8, off: usize, endian: std.builtin.Endian) ?T {
    if (off + @sizeOf(T) > data.len) return null;
    return std.mem.readInt(T, data[off..][0..@sizeOf(T)], endian);
}

/// True when `[begin, end)` overlaps an `SHF_MERGE|SHF_STRINGS` section.
/// A parse problem is false: the caller already refused an unreadable ELF.
fn overlapsStringMerge(data: []const u8, begin: usize, end: usize) bool {
    if (begin >= end or data.len < 52 or !std.mem.eql(u8, data[0..4], "\x7fELF")) return false;
    const wide = data[4] == 2;
    if (data[4] != 1 and !wide) return false;
    const endian: std.builtin.Endian = switch (data[5]) {
        1 => .little,
        2 => .big,
        else => return false,
    };
    const shoff = if (wide) readIntAt(u64, data, 40, endian) orelse return false else readIntAt(u32, data, 32, endian) orelse return false;
    const shentsize = readIntAt(u16, data, if (wide) 58 else 46, endian) orelse return false;
    const shnum = readIntAt(u16, data, if (wide) 60 else 48, endian) orelse return false;
    const sh_min: u16 = if (wide) 64 else 40;
    if (shoff == 0 or shnum == 0 or shentsize < sh_min) return false;
    const flags_mask: u64 = 0x30; // SHF_MERGE | SHF_STRINGS
    var i: u16 = 0;
    while (i < shnum) : (i += 1) {
        const off = std.math.mul(u64, i, shentsize) catch return false;
        const at_u = std.math.add(u64, shoff, off) catch return false;
        const at: usize = std.math.cast(usize, at_u) orelse return false;
        const flags = if (wide) readIntAt(u64, data, at + 8, endian) orelse return false else readIntAt(u32, data, at + 8, endian) orelse return false;
        if (flags & flags_mask != flags_mask) continue;
        const sec_off = if (wide) readIntAt(u64, data, at + 24, endian) orelse return false else readIntAt(u32, data, at + 16, endian) orelse return false;
        const sec_size = if (wide) readIntAt(u64, data, at + 32, endian) orelse return false else readIntAt(u32, data, at + 20, endian) orelse return false;
        const sec_end = std.math.add(u64, sec_off, sec_size) catch return false;
        const b: u64 = @intCast(begin);
        const e: u64 = @intCast(end);
        if (b < sec_end and e > sec_off) return true;
    }
    return false;
}

/// Rewrite NUL-terminated C strings inside binary `data` using `opts`.
pub fn rewriteBinaryWithOptions(
    a: Allocator,
    data: []const u8,
    old: []const u8,
    new: []const u8,
    path: []const u8,
    opts: Options,
    why: *[]const u8,
) Error![]u8 {
    if (opts.mode == .elf_safe and opts.skip_pycache and isPycachePath(path)) {
        return try a.dupe(u8, data);
    }
    if (data.len == 0 or std.mem.eql(u8, old, new)) {
        return try a.dupe(u8, data);
    }
    if (old.len == 0) {
        why.* = "refusing to rewrite an empty install prefix";
        return error.Refused;
    }
    if (std.mem.findAny(u8, new, "\n\"\x00") != null) {
        why.* = "refusing to write a prefix that contains a quote, newline, or NUL";
        return error.Refused;
    }
    if (simd.findByte(old, 0) != null) {
        return try a.dupe(u8, data);
    }

    // Fast SIMD pre-scan: skip ELF parsing and per-C-string iteration entirely
    // when `old` does not appear anywhere in the binary.
    const finder = simd.Finder.init(old);
    const first_hit = finder.find(data) orelse return try a.dupe(u8, data);

    var elf_arena = std.heap.ArenaAllocator.init(a);
    defer elf_arena.deinit();
    var parsed_elf: ?elf_mod.Elf = null;
    if (opts.mode == .elf_safe and data.len >= 16 and std.mem.eql(u8, data[0..4], "\x7fELF")) {
        parsed_elf = elf_mod.parseBytes(elf_arena.allocator(), data) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                why.* = try a.print("{s}: elf_safe cannot parse this ELF; rebuild required", .{path});
                return error.Refused;
            },
        };
    }

    const buf = try a.dupe(u8, data);
    errdefer a.free(buf);
    var hit_opt: ?usize = first_hit;
    while (hit_opt) |hit| {
        // Locate enclosing NUL-terminated C string `[begin, end)` around `hit`.
        const begin = if (std.mem.lastIndexOfScalar(u8, buf[0..hit], 0)) |z| z + 1 else 0;
        const end = simd.findBytePos(buf, hit + old.len, 0) orelse buf.len;
        const updated = try replacePrefixWithFinder(a, buf[begin..end], old, new, finder, why);
        defer a.free(updated.bytes);
        const orig_len = end - begin;
        if (updated.count > 0 and updated.bytes.len > orig_len) {
            why.* = try a.print("{s} records the generation path in a binary, and the stable prefix is longer than that string", .{path});
            return error.Refused;
        }
        if (updated.count > 0 and end == buf.len and updated.bytes.len != orig_len) {
            why.* = try a.print("{s} records the generation path in a binary that has no room to shorten it", .{path});
            return error.Refused;
        }
        if (updated.count > 0 and updated.bytes.len == orig_len) {
            @memcpy(buf[begin..end], updated.bytes);
        } else if (updated.count > 0 and updated.bytes.len < orig_len) {
            const aliased = if (parsed_elf) |e| e.dynstrRangeAliased(begin, end) else false;
            if (aliased) {
                if (opts.allow_equal_len_slash_pad and updated.count == 1) {
                    // Preserve exact byte length so tail-merged suffix offsets remain valid.
                    // Only pad when a single prefix occurrence sits before the aliased tail.
                    const first_new = std.mem.indexOf(u8, updated.bytes, new);
                    if (first_new) |at| {
                        // Verify the aliased offset starts strictly after the prefix occurrence.
                        const new_end = at + new.len;
                        const e = parsed_elf.?;
                        const base = e.dynstr_file_offset.?;
                        const rel_begin = @as(u64, @intCast(begin)) - base;
                        var tail_safe = true;
                        const orig_prefix_end = rel_begin + @as(u64, @intCast(updated.at)) + old.len;
                        for (e.dynstr_refs) |ref_off| {
                            if (ref_off > rel_begin and ref_off < rel_begin + orig_len) {
                                if (ref_off < orig_prefix_end) {
                                    tail_safe = false;
                                    break;
                                }
                            }
                        }
                        if (tail_safe) {
                            if (try equalLenSlashPad(a, updated.bytes, new_end, orig_len)) |padded| {
                                defer a.free(padded);
                                const slot = buf[begin..end];
                                var kept = true;
                                for (e.dynstr_refs) |ref_off| {
                                    if (ref_off <= rel_begin or ref_off >= rel_begin + orig_len) continue;
                                    const at_rel: usize = @intCast(ref_off - rel_begin);
                                    if (!std.mem.eql(u8, padded[at_rel..], slot[at_rel..])) {
                                        kept = false;
                                        break;
                                    }
                                }
                                if (kept) {
                                    @memcpy(buf[begin..end], padded);
                                    hit_opt = if (end < buf.len) finder.findPos(buf, end + 1) else null;
                                    continue;
                                }
                            }
                        }
                    }
                }
                why.* = try a.print("{s} tail-merges strings in .dynstr across {s}; rebuild required instead of in-place rewrite", .{ path, old });
                return error.Refused;
            }
            const merge_outside_dynstr = opts.mode == .elf_safe and overlapsStringMerge(data, begin, end) and
                if (parsed_elf) |e| !e.inDynstr(begin, end) else true;
            if (merge_outside_dynstr) {
                why.* = try a.print("{s} shares a merged string with {s}; rebuild required instead of in-place rewrite", .{ path, old });
                return error.Refused;
            }
            if (opts.allow_equal_len_slash_pad) {
                if (try slashPadAfterPrefix(a, updated.bytes, new, orig_len)) |padded| {
                    defer a.free(padded);
                    const tail = updated.at + old.len;
                    if (tail <= orig_len and std.mem.eql(u8, padded[tail..], buf[begin + tail .. end])) {
                        @memcpy(buf[begin..end], padded);
                        hit_opt = if (end < buf.len) finder.findPos(buf, end + 1) else null;
                        continue;
                    }
                }
            }
            if (opts.mode == .elf_safe and parsed_elf != null) {
                why.* = try a.print("{s} records a shortened path in a binary; rebuild required", .{path});
                return error.Refused;
            }
            @memcpy(buf[begin .. begin + updated.bytes.len], updated.bytes);
            buf[begin + updated.bytes.len] = 0;
            @memset(buf[begin + updated.bytes.len + 1 .. end], 0);
        }
        hit_opt = if (end < buf.len) finder.findPos(buf, end + 1) else null;
    }
    return buf;
}

/// Rewrite NUL-terminated C strings inside binary `data` using default
/// `cstring_in_place` mode (matching `eb-staged-rebuild`).
pub fn rewriteBinary(a: Allocator, data: []const u8, old: []const u8, new: []const u8, path: []const u8, why: *[]const u8) Error![]u8 {
    return rewriteBinaryWithOptions(a, data, old, new, path, .{ .mode = .cstring_in_place, .max_shebang_len = null }, why);
}

/// Transform either text or binary bytes according to `opts`.
pub fn rewriteBytes(
    a: Allocator,
    data: []const u8,
    old: []const u8,
    new: []const u8,
    path: []const u8,
    opts: Options,
    why: *[]const u8,
) Error![]u8 {
    if (simd.findByte(data, 0) != null) {
        return rewriteBinaryWithOptions(a, data, old, new, path, opts, why);
    }
    const updated = try replacePrefix(a, data, old, new, why);
    if (updated.count > 0) {
        if (opts.max_shebang_len) |limit| {
            if (std.mem.startsWith(u8, updated.bytes, "#!")) {
                const nl = std.mem.indexOfScalar(u8, updated.bytes, '\n') orelse updated.bytes.len;
                const line = std.mem.trimEnd(u8, updated.bytes[0..nl], "\r");
                if (line.len > limit) {
                    a.free(updated.bytes);
                    why.* = try a.print("{s}: rewritten shebang is {d} bytes (exceeds {d}-byte Linux limit); rebuild required", .{ path, line.len, limit });
                    return error.Refused;
                }
            }
        }
    }
    return updated.bytes;
}

/// Open `rel` under `dir`, one component at a time, with `O_DIRECTORY` and
/// `O_NOFOLLOW`. `..` is `error.Outside`.
pub fn openDirComponents(dir: sys.fd_t, rel: []const u8) (sys.Error || error{Outside})!sys.fd_t {
    var fd = dir;
    var owned = false;
    errdefer if (owned) sys.close(fd);
    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |comp| {
        if (comp.len == 0 or std.mem.eql(u8, comp, ".")) continue;
        if (std.mem.eql(u8, comp, "..")) return error.Outside;
        const next = try fsx.openDir(fd, comp, false);
        if (owned) sys.close(fd);
        fd = next;
        owned = true;
    }
    if (!owned) return fsx.openDir(dir, ".", false);
    return fd;
}

/// `close(2)` once. Linux releases the descriptor even on error; `EINTR` is
/// treated as success.
pub fn closeChecked(fd: sys.fd_t) sys.Error!void {
    if (try sys.result(linux.close(fd))) |_| return;
}

/// `fsync` `fd`, then close it with `closeChecked`.
pub fn fsyncCloseFd(fd: sys.fd_t) sys.Error!void {
    sys.fsync(fd) catch |err| {
        sys.close(fd);
        return err;
    };
    return closeChecked(fd);
}

const Window = struct {
    fd: fsx.fd_t,
    parent: sys.fd_t = -1,
    ticket: ?dirseal.Ticket = null,
    a: Allocator,
    /// Owned by a `Windows` cache: `finish` and `abandon` leave it open,
    /// and the cache commits it once at the end of the relocation.
    shared: bool = false,

    fn abandon(self: *Window) void {
        if (self.shared) return;
        if (self.ticket) |*t| t.deinit();
        self.ticket = null;
        if (self.fd >= 0) sys.close(self.fd);
        self.fd = -1;
        if (self.parent >= 0) sys.close(self.parent);
        self.parent = -1;
    }

    fn finish(self: *Window, directory: []const u8, why: *[]const u8) Error!void {
        if (self.shared) return;
        if (self.ticket) |*t| {
            dirseal.commit(self.a, self.fd, self.parent, t, directory, why) catch |err| {
                self.abandon();
                return err;
            };
            self.ticket = null;
        }
        self.abandon();
    }
};

/// The directories a deferred relocation has made writable, each opened
/// and sealed once and committed once when the relocation ends. A
/// directory of a few hundred rewritten files is then sealed once rather
/// than once per file.
const Windows = struct {
    a: Allocator,
    held: std.StringArrayHashMapUnmanaged(Window) = .empty,

    fn get(self: *Windows, directory: []const u8) ?Window {
        var w = self.held.get(directory) orelse return null;
        w.shared = true;
        return w;
    }

    fn put(self: *Windows, directory: []const u8, window: Window) Error!Window {
        const key = try self.a.dupe(u8, directory);
        try self.held.put(self.a, key, window);
        var w = window;
        w.shared = true;
        return w;
    }

    /// Commit every held window, deepest directory first, so a child's
    /// journal is dropped while its parent is still writable. The first
    /// failure is reported after the rest have been tried.
    fn finishAll(self: *Windows, why: *[]const u8) Error!void {
        const keys = self.held.keys();
        const order = try self.a.alloc(usize, keys.len);
        for (order, 0..) |*o, i| o.* = i;
        std.mem.sort(usize, order, keys, deeperFirst);
        var first: ?Error = null;
        var first_why: []const u8 = "";
        for (order) |i| {
            var w = &self.held.values()[i];
            w.shared = false;
            var one: []const u8 = "";
            w.finish(keys[i], &one) catch |err| if (first == null) {
                first = err;
                first_why = one;
            };
        }
        self.held.clearRetainingCapacity();
        if (first) |err| {
            why.* = first_why;
            return err;
        }
    }

    fn deeperFirst(keys: [][]const u8, l: usize, r: usize) bool {
        const dl = std.mem.count(u8, keys[l], "/");
        const dr = std.mem.count(u8, keys[r], "/");
        if (dl != dr) return dl > dr;
        return std.mem.order(u8, keys[l], keys[r]) == .lt;
    }
};

fn openParent(directory: []const u8) !struct { fd: sys.fd_t, name: []const u8 } {
    if (directory.len == 0 or std.mem.eql(u8, directory, "/")) return error.InvalidArgument;
    const slash = std.mem.lastIndexOfScalar(u8, directory, '/') orelse return error.InvalidArgument;
    const parent = if (slash == 0) "/" else directory[0..slash];
    const name = directory[slash + 1 ..];
    if (name.len == 0) return error.InvalidArgument;
    return .{ .fd = try dirseal.openDirLong(parent, false), .name = name };
}

fn openWritable(a: Allocator, anchor: Anchor, directory: []const u8, flush: dirseal.Flush, why: *[]const u8) Error!Window {
    if (anchor.windows) |cache| {
        if (cache.get(directory)) |w| return w;
        return cache.put(directory, try openWindow(a, anchor, directory, flush, why));
    }
    return openWindow(a, anchor, directory, flush, why);
}

/// `holdReadOnlyParent` holds a read-only parent of `directory` in the
/// deferred window cache before `openWindow` arms `directory`. That parent
/// is sealed once, and the seal waits for the relocation's final flush.
fn holdReadOnlyParent(a: Allocator, anchor: Anchor, directory: []const u8, flush: dirseal.Flush, why: *[]const u8) Error!void {
    if (anchor.windows == null) return;
    const slash = std.mem.lastIndexOfScalar(u8, directory, '/') orelse return;
    if (slash == 0) return;
    const parent = directory[0..slash];
    _ = relOf(anchor, parent) catch return;
    const st = statAnchored(anchor, parent, false) catch return;
    if (!st.isDir() or st.perm() & 0o200 != 0) return;
    _ = try openWritable(a, anchor, parent, flush, why);
}

fn openWindow(a: Allocator, anchor: Anchor, directory: []const u8, flush: dirseal.Flush, why: *[]const u8) Error!Window {
    try holdReadOnlyParent(a, anchor, directory, flush, why);
    const fd = openAnchored(anchor, directory, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0) catch |err| return failOs(a, why, err, directory);
    const parent = openParent(directory) catch |err| {
        sys.close(fd);
        return failOs(a, why, err, directory);
    };
    const ticket = dirseal.armWith(a, fd, parent.fd, parent.name, directory, flush, why) catch |err| {
        sys.close(fd);
        sys.close(parent.fd);
        return err;
    };
    if (ticket == null) {
        sys.close(parent.fd);
        return .{ .fd = fd, .a = a };
    }
    return .{ .fd = fd, .parent = parent.fd, .ticket = ticket, .a = a };
}

fn heldDirectory(defer_dir: ?[]const u8, parent: []const u8) bool {
    const held = defer_dir orelse return false;
    return std.mem.eql(u8, held, parent);
}

fn failOs(a: Allocator, why: *[]const u8, err: anyerror, path: []const u8) Error {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    why.* = pytext.osError(a, err, path) catch return error.OutOfMemory;
    return error.Refused;
}

fn metadataFromFd(a: Allocator, fd: sys.fd_t, path: []const u8, why: *atomic.Why) atomic.Error!atomic.Metadata {
    const info = try fsx.fstat(fd);
    if (!info.isReg()) {
        why.msg = a.print("metadata source is not a regular file: {s}", .{path}) catch return error.OutOfMemory;
        return error.Refused;
    }
    const acls = try atomic.readAcls(a, fd, why);
    errdefer acls.deinit(a);
    const again = try fsx.fstat(fd);
    if (again.dev != info.dev or again.ino != info.ino or again.uid != info.uid or again.gid != info.gid or again.mode != info.mode or again.ctime.sec != info.ctime.sec or again.ctime.nsec != info.ctime.nsec) {
        why.msg = a.dupe(u8, "access metadata changed during inspection") catch return error.OutOfMemory;
        return error.Refused;
    }
    return .{ .info = info, .acls = acls };
}

fn punchIgnored() bool {
    return switch (sys.last_errno) {
        .OPNOTSUPP, .NOSYS, .INVAL => true,
        else => false,
    };
}

fn refusePunch(a: Allocator, why: *[]const u8, partial: []const u8) Error {
    var out: std.ArrayList(u8) = .empty;
    const text = sys.errnoText(sys.last_errno) orelse "Unknown error";
    out.print(a, "[Errno {d}] fallocate(PUNCH_HOLE): {s}: ", .{ @backingInt(sys.last_errno), text }) catch return error.OutOfMemory;
    pytext.reprStr(&out, a, partial) catch return error.OutOfMemory;
    why.* = out.items;
    return error.Refused;
}

fn punchBlockAlign() usize {
    // `fallocate(PUNCH_HOLE | KEEP_SIZE)` does not require filesystem-block
    // alignment (the kernel zeroes partial edge blocks and frees full blocks
    // inside the range). Aligning to host page size avoids syscalls on tiny
    // zero runs without skipping 4 KiB..512 KiB holes on NFSv4 where
    // `stx_blksize` reports `rsize` (often 1 MiB).
    return @max(std.heap.pageSize(), 4096);
}

/// Skip ahead to the next zero byte starting at `from`, using 32-byte SIMD.
fn findZeroSimd(data: []const u8, from: usize) usize {
    const Vec = @Vector(32, u8);
    const zeros: Vec = @splat(0);
    var i = from;
    while (i + 32 <= data.len) : (i += 32) {
        const chunk: Vec = data[i..][0..32].*;
        if (@reduce(.Or, chunk == zeros)) break;
    }
    while (i < data.len and data[i] != 0) : (i += 1) {}
    return i;
}

/// Skip ahead to the end of a contiguous zero run starting at `from`, using
/// 32-byte SIMD.
fn findNonZeroSimd(data: []const u8, from: usize) usize {
    const Vec = @Vector(32, u8);
    const zeros: Vec = @splat(0);
    var i = from;
    while (i + 32 <= data.len) : (i += 32) {
        const chunk: Vec = data[i..][0..32].*;
        if (@reduce(.Or, chunk != zeros)) break;
    }
    while (i < data.len and data[i] == 0) : (i += 1) {}
    return i;
}

fn punchZeros(a: Allocator, fd: fsx.fd_t, data: []const u8, partial: []const u8, why: *[]const u8) Error!void {
    const block_align = punchBlockAlign();
    const mask = block_align - 1;
    const punch_mode: linux.mode_t = linux.FALLOC.FL_KEEP_SIZE | linux.FALLOC.FL_PUNCH_HOLE;
    var index = findZeroSimd(data, 0);
    while (index < data.len) {
        const end = findNonZeroSimd(data, index);
        const start = (index + mask) & ~mask;
        const aligned = end & ~mask;
        if (aligned > start) {
            while (true) {
                if (sys.result(linux.fallocate(fd, punch_mode, @intCast(start), @intCast(aligned - start))) catch {
                    if (punchIgnored()) break;
                    return refusePunch(a, why, partial);
                }) |_| break;
            }
        }
        index = findZeroSimd(data, end);
    }
}

fn copyUserXattrs(a: Allocator, src: fsx.fd_t, dst: fsx.fd_t, source: []const u8, partial: []const u8, why: *[]const u8) Error!void {
    var names: [64 * 1024]u8 = undefined;
    const n = while (true) {
        if (sys.result(atomic.ops.flistxattr(src, &names)) catch |err| switch (err) {
            error.Unsupported => return,
            else => return failOs(a, why, err, source),
        }) |got| break got;
    };
    var it = std.mem.splitScalar(u8, names[0..n], 0);
    while (it.next()) |name| {
        if (name.len == 0) continue;
        if (!std.mem.startsWith(u8, name, "user.") and !std.mem.startsWith(u8, name, "trusted.")) continue;
        var named: [256:0]u8 = undefined;
        if (name.len >= named.len) continue;
        @memcpy(named[0..name.len], name);
        named[name.len] = 0;
        var value: [64 * 1024]u8 = undefined;
        const vn = while (true) {
            if (sys.result(atomic.ops.fgetxattr(src, named[0..name.len :0], &value)) catch |err| return failOs(a, why, err, source)) |got| break got;
        };
        while (true) {
            if (sys.result(atomic.ops.fsetxattr(dst, named[0..name.len :0], value[0..vn])) catch |err| return failOs(a, why, err, partial)) |_| break;
        }
    }
}

fn restoreAccess(a: Allocator, fd: fsx.fd_t, meta: atomic.Metadata, why: *[]const u8) Error!void {
    while (true) {
        const e = linux.errno(atomic.ops.fchown(fd, meta.info.uid, meta.info.gid));
        if (e == .INTR) continue;
        if (e != .SUCCESS) {
            why.* = "cannot preserve ownership of a rewritten file";
            return error.Refused;
        }
        break;
    }
    const mode = meta.info.perm();
    while (true) {
        const e = linux.errno(atomic.ops.fchmod(fd, mode));
        if (e == .INTR) continue;
        if (e != .SUCCESS) {
            why.* = "cannot preserve the mode of a rewritten file";
            return error.Refused;
        }
        break;
    }
    try dropExtraAcls(a, fd, meta, true, why);

    var inner: atomic.Why = .{};
    const now = atomic.readAcls(a, fd, &inner) catch {
        why.* = if (inner.msg.len > 0) inner.msg else "cannot read access metadata";
        return error.Refused;
    };
    if (!now.eql(meta.acls)) {
        for (meta.acls.present, 0..) |present, i| if (present) |value| {
            while (true) {
                const e = linux.errno(atomic.ops.fsetxattr(fd, atomic.acl_attributes[i], value));
                if (e == .INTR) continue;
                if (e != .SUCCESS) {
                    why.* = "cannot preserve access control of a rewritten file";
                    return error.Refused;
                }
                break;
            }
            break;
        };
    }
    try dropExtraAcls(a, fd, meta, false, why);
    const after = atomic.readAcls(a, fd, &inner) catch {
        why.* = if (inner.msg.len > 0) inner.msg else "cannot read access metadata";
        return error.Refused;
    };
    const restored = fsx.fstat(fd) catch |err| return failOs(a, why, err, "rewritten file");
    if (restored.uid != meta.info.uid or restored.gid != meta.info.gid or restored.perm() != mode or !after.eql(meta.acls)) {
        why.* = "access metadata of a rewritten file did not round-trip";
        return error.Refused;
    }
}

/// Remove each ACL form the file has that the source lacks; with
/// `only_listed`, only a form the file lists, which is an ACL it stores.
/// That pass runs before the source's form is written: an ACL the new file
/// inherited from its directory is then gone, and where the source's only
/// form is one the filesystem derives from the mode (GPFS
/// `system.nfs4_acl`), the file matches it without a write. Writing that
/// form would store an ACL, which GPFS then also lists as
/// `system.gpfs_nfs4_acl` and refuses to remove. A derived view is left
/// to the write of the source's form, which replaces it.
fn dropExtraAcls(a: Allocator, fd: fsx.fd_t, meta: atomic.Metadata, only_listed: bool, why: *[]const u8) Error!void {
    var inner: atomic.Why = .{};
    for (0..atomic.acl_attributes.len) |_| {
        const present = atomic.readAcls(a, fd, &inner) catch {
            why.* = if (inner.msg.len > 0) inner.msg else "cannot read access metadata";
            return error.Refused;
        };
        const listed = if (only_listed) atomic.listedAcls(a, fd, &inner) catch {
            why.* = if (inner.msg.len > 0) inner.msg else "cannot read access metadata";
            return error.Refused;
        } else @as([atomic.acl_attributes.len]bool, @splat(true));
        var extra: ?usize = null;
        for (present.present, meta.acls.present, 0..) |have, want, i| if (have != null and want == null and listed[i]) {
            extra = i;
            break;
        };
        const i = extra orelse break;
        if (linux.errno(atomic.ops.fremovexattr(fd, atomic.acl_attributes[i])) != .SUCCESS) {
            why.* = "cannot preserve access control of a rewritten file";
            return error.Refused;
        }
    }
}

/// True when `dir/name` is a regular file and the inode `pin` is open on.
/// `pin` keeps that inode allocated, so its number cannot be given to
/// another file while the comparison is relied on.
fn isPinned(dir: sys.fd_t, name: []const u8, pin: fsx.Stat) bool {
    const st = fsx.statAt(dir, name, false) catch return false;
    return st.isReg() and st.dev == pin.dev and st.ino == pin.ino;
}

fn readyReplaced(a: Allocator, why: *[]const u8, ready: []const u8) Error {
    why.* = try a.print("{s} was replaced while it was being applied; nothing more is published from it", .{ready});
    return error.Refused;
}

fn linkAt(old_dir: sys.fd_t, old_name: []const u8, new_dir: sys.fd_t, new_name: []const u8) !void {
    var zo: [sys.path_max:0]u8 = undefined;
    var zn: [sys.path_max:0]u8 = undefined;
    const left = try sys.z(&zo, old_name);
    const right = try sys.z(&zn, new_name);
    _ = try sys.call(linux.linkat, .{ old_dir, left.ptr, new_dir, right.ptr, @as(u32, 0) });
}

/// Put the file `pin` is open on, which `ready` names, under each of
/// `names`. The directory of `ready` is opened once and every step goes
/// through that descriptor and one on the directory of the name. Before
/// each rename or link the name `ready` is compared with `pin`, and a new
/// link is compared again before it is renamed over its name, so a file
/// that someone swaps in under the name `ready` is never published.
fn destinationStill(anchor: Anchor, path: []const u8, dev: u64, ino: u64) bool {
    const st = statAnchored(anchor, path, false) catch return false;
    return st.isReg() and st.dev == dev and st.ino == ino;
}

fn commitNames(a: Allocator, anchor: Anchor, names: []const []const u8, ready: []const u8, pin: sys.fd_t, defer_dir: ?[]const u8, expect_dev: u64, expect_ino: u64, opts: Options, why: *[]const u8) Error!void {
    const staged = fsx.fstat(pin) catch |err| return failOs(a, why, err, ready);
    const from = parentFd(anchor, ready) catch |err| return failOs(a, why, err, ready);
    defer from.close();
    if (names.len == 1) {
        const parent = std.fs.path.dirname(names[0]) orelse "/";
        const to = parentFd(anchor, names[0]) catch |err| return failOs(a, why, err, names[0]);
        defer to.close();
        if (!isPinned(from.fd, from.name, staged)) return readyReplaced(a, why, ready);
        if (!destinationStill(anchor, names[0], expect_dev, expect_ino)) return readyReplaced(a, why, names[0]);
        sys.renameat(from.fd, from.name, to.fd, to.name) catch |err| return failOs(a, why, err, names[0]);
        if (opts.flush == .each and !heldDirectory(defer_dir, parent)) fsyncAnchored(anchor, parent) catch |err| return failOs(a, why, err, parent);
        return;
    }
    const ready_parent = std.fs.path.dirname(ready) orelse "/";
    // The names beside the ready file go last. An interrupted commit then
    // always leaves a name on the old inode in the ready file's own
    // directory, which is what `recoverTree` requires before it applies one.
    for ([_]bool{ false, true }) |beside| for (names) |name| {
        const parent = std.fs.path.dirname(name) orelse ".";
        if (std.mem.eql(u8, parent, ready_parent) != beside) continue;
        var tmp_buf: [64]u8 = undefined;
        const temporary = std.fmt.bufPrint(&tmp_buf, ".{x}.{d}.ebsr-link", .{ expect_ino, linux.getpid() }) catch return error.Refused;
        const to = parentFd(anchor, name) catch |err| return failOs(a, why, err, name);
        defer to.close();
        if (!isPinned(from.fd, from.name, staged)) return readyReplaced(a, why, ready);
        linkAt(from.fd, from.name, to.fd, temporary) catch |err| return failOs(a, why, err, name);
        // The link is by name. What it made is checked before it is
        // published.
        if (!isPinned(to.fd, temporary, staged)) {
            sys.unlinkat(to.fd, temporary, 0) catch {};
            return readyReplaced(a, why, ready);
        }
        if (!destinationStill(anchor, name, expect_dev, expect_ino)) {
            sys.unlinkat(to.fd, temporary, 0) catch {};
            return readyReplaced(a, why, name);
        }
        sys.renameat(to.fd, temporary, to.fd, to.name) catch |err| {
            sys.unlinkat(to.fd, temporary, 0) catch {};
            return failOs(a, why, err, name);
        };
        if (opts.flush == .each and !heldDirectory(defer_dir, parent)) fsyncAnchored(anchor, parent) catch |err| return failOs(a, why, err, parent);
    };
    if (comptime atomic.replaceable) {
        if (opts.fail_ready_unlink) |f| if (f()) return failOs(a, why, error.AccessDenied, ready);
    }
    // A file of another inode under the ready name is not this commit's to
    // remove.
    if (!isPinned(from.fd, from.name, staged)) return readyReplaced(a, why, ready);
    sys.unlinkat(from.fd, from.name, 0) catch |err| return failOs(a, why, err, ready);
    if (opts.flush == .each and !heldDirectory(defer_dir, ready_parent)) fsyncAnchored(anchor, ready_parent) catch |err| return failOs(a, why, err, ready_parent);
}

fn publish(a: Allocator, anchor: Anchor, names: []const []const u8, image: []const u8, opts: Options, why: *[]const u8) Error!void {
    const source = names[0];
    const info = statAnchored(anchor, source, false) catch |err| return failOs(a, why, err, source);
    const parent = std.fs.path.dirname(source) orelse ".";
    const partial = try std.fmt.allocPrint(a, "{s}/.{d}.ebsr-partial", .{ parent, info.ino });
    const ready = try std.fmt.allocPrint(a, "{s}/.{d}.ebsr-ready", .{ parent, info.ino });
    const src = openAnchored(anchor, source, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true }, 0) catch |err| return failOs(a, why, err, source);
    defer sys.close(src);
    var inner: atomic.Why = .{};
    const meta = metadataFromFd(a, src, source, &inner) catch {
        why.* = if (inner.msg.len > 0) inner.msg else "cannot read access metadata";
        return error.Refused;
    };
    var window = try openWritable(a, anchor, parent, opts.flush, why);
    const sealing = window.ticket != null;
    const defer_dir: ?[]const u8 = if (sealing) parent else null;
    const fd = openAnchored(anchor, partial, .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .NOFOLLOW = true }, 0o600) catch |err| {
        var cleanup_why: []const u8 = "";
        window.finish(parent, &cleanup_why) catch {};
        return failOs(a, why, err, partial);
    };
    atomic.ops.created(fd);
    var fd_open = true;
    var failed = true;
    defer if (failed) {
        if (fd_open) sys.close(fd);
        unlinkAnchored(anchor, partial, 0) catch {};
        var cleanup_why: []const u8 = "";
        window.finish(parent, &cleanup_why) catch {};
    };
    sys.writeAll(fd, image) catch |err| return failOs(a, why, err, partial);
    try punchZeros(a, fd, image, partial, why);
    try copyUserXattrs(a, src, fd, source, partial, why);
    try restoreAccess(a, fd, meta, why);
    if (opts.flush == .each) sys.fsync(fd) catch |err| return failOs(a, why, err, partial);
    // A second descriptor on the staged file, taken while the first still
    // holds its inode: `commitNames` compares every name it publishes with
    // it. O_PATH, so the published file is never open for writing.
    const pin = openAnchored(anchor, partial, .{ .PATH = true, .NOFOLLOW = true }, 0) catch |err| return failOs(a, why, err, partial);
    defer sys.close(pin);
    {
        const written = fsx.fstat(fd) catch |err| return failOs(a, why, err, partial);
        const pinned = fsx.fstat(pin) catch |err| return failOs(a, why, err, partial);
        if (written.dev != pinned.dev or written.ino != pinned.ino) return readyReplaced(a, why, partial);
    }
    fd_open = false;
    if (sys.result(linux.close(fd))) |_| {} else |err| return failOs(a, why, err, partial);
    renameAnchored(anchor, partial, ready) catch |err| return failOs(a, why, err, ready);
    failed = false;
    if (!sealing and opts.flush == .each) fsyncAnchored(anchor, parent) catch |err| {
        unlinkAnchored(anchor, ready, 0) catch {};
        var cleanup_why: []const u8 = "";
        window.finish(parent, &cleanup_why) catch {};
        return failOs(a, why, err, parent);
    };
    commitNames(a, anchor, names, ready, pin, defer_dir, info.dev, info.ino, opts, why) catch |err| {
        var cleanup_why: []const u8 = "";
        window.finish(parent, &cleanup_why) catch {};
        return err;
    };
    return window.finish(parent, why);
}

fn rewriteSymlink(a: Allocator, anchor: Anchor, path: []const u8, old: []const u8, new: []const u8, opts: Options, why: *[]const u8) Error!void {
    const before = statAnchored(anchor, path, false) catch |err| return failOs(a, why, err, path);
    if (!before.isLink()) {
        why.* = try a.print("{s} is no longer a symbolic link", .{path});
        return error.Refused;
    }
    const target = readlinkAnchored(a, anchor, path) catch |err| return failOs(a, why, err, path);
    defer a.free(target);
    const updated = try replacePrefix(a, target, old, new, why);
    defer a.free(updated.bytes);
    if (updated.count == 0) return;
    const parent = std.fs.path.dirname(path) orelse ".";
    const temporary = try std.fmt.allocPrint(a, "{s}/.{s}.{d}.ebsr-symlink", .{ parent, std.fs.path.basename(path), linux.getpid() });
    defer a.free(temporary);
    var window = try openWritable(a, anchor, parent, opts.flush, why);
    const sealing = window.ticket != null;
    symlinkAnchored(anchor, updated.bytes, temporary) catch {
        window.finish(parent, why) catch {};
        why.* = try a.print("cannot replace symbolic link {s}", .{path});
        return error.Refused;
    };
    const now = statAnchored(anchor, path, false) catch |err| {
        unlinkAnchored(anchor, temporary, 0) catch {};
        window.finish(parent, why) catch {};
        return failOs(a, why, err, path);
    };
    if (now.dev != before.dev or now.ino != before.ino or !now.isLink()) {
        unlinkAnchored(anchor, temporary, 0) catch {};
        window.finish(parent, why) catch {};
        why.* = try a.print("{s} was replaced while its target was rewritten", .{path});
        return error.Refused;
    }
    renameAnchored(anchor, temporary, path) catch |err| {
        unlinkAnchored(anchor, temporary, 0) catch {};
        window.finish(parent, why) catch {};
        return failOs(a, why, err, path);
    };
    if (!sealing and opts.flush == .each) fsyncAnchored(anchor, parent) catch |err| {
        window.finish(parent, why) catch {};
        return failOs(a, why, err, parent);
    };
    return window.finish(parent, why);
}

const private_suffixes = [_][]const u8{
    ".ebsr-partial",
    ".ebsr-ready",
    ".ebsr-symlink",
    ".ebsr-link",
};

fn isSkipped(name: []const u8, skip_names: []const []const u8) bool {
    for (skip_names) |s| if (std.mem.eql(u8, name, s)) return true;
    if (std.mem.endsWith(u8, name, ".ebsr-seal")) return true;
    for (private_suffixes) |suffix| {
        if (std.mem.endsWith(u8, name, suffix)) return true;
    }
    return false;
}

const Anchor = struct {
    fd: sys.fd_t,
    path: []const u8,
    /// Set for a deferred relocation: writable windows are kept open.
    windows: ?*Windows = null,
};

const Parent = struct {
    fd: sys.fd_t,
    name: []const u8,
    owned: bool,

    fn close(self: Parent) void {
        if (self.owned) sys.close(self.fd);
    }
};

fn relOf(anchor: Anchor, path: []const u8) error{Outside}![]const u8 {
    if (std.mem.eql(u8, path, anchor.path)) return "";
    if (anchor.path.len > 0 and path.len > anchor.path.len and std.mem.startsWith(u8, path, anchor.path) and path[anchor.path.len] == '/')
        return path[anchor.path.len + 1 ..];
    return error.Outside;
}

fn openDirRel(anchor: Anchor, rel: []const u8) !sys.fd_t {
    return openDirComponents(anchor.fd, rel) catch |err| switch (err) {
        error.Outside => error.InvalidArgument,
        else => |e| e,
    };
}

fn parentFd(anchor: Anchor, path: []const u8) !Parent {
    const rel = try relOf(anchor, path);
    if (rel.len == 0) return error.InvalidArgument;
    const cut = std.mem.lastIndexOfScalar(u8, rel, '/');
    const parent_rel = if (cut) |i| rel[0..i] else "";
    const name = if (cut) |i| rel[i + 1 ..] else rel;
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.InvalidArgument;
    if (parent_rel.len == 0) return .{ .fd = anchor.fd, .name = name, .owned = false };
    return .{ .fd = try openDirRel(anchor, parent_rel), .name = name, .owned = true };
}

fn openAnchored(anchor: Anchor, path: []const u8, flags: sys.O, mode: linux.mode_t) !sys.fd_t {
    const rel = try relOf(anchor, path);
    if (rel.len == 0) return sys.openat(anchor.fd, ".", flags, mode);
    const parent = try parentFd(anchor, path);
    defer parent.close();
    return sys.openat(parent.fd, parent.name, flags, mode);
}

fn statAnchored(anchor: Anchor, path: []const u8, follow: bool) !fsx.Stat {
    const rel = try relOf(anchor, path);
    if (rel.len == 0) return fsx.fstat(anchor.fd);
    const parent = try parentFd(anchor, path);
    defer parent.close();
    return fsx.statAt(parent.fd, parent.name, follow);
}

fn kindAnchored(anchor: Anchor, path: []const u8) []const u8 {
    const st = statAnchored(anchor, path, false) catch return "missing";
    if (st.isLink()) return "symlink";
    if (st.isDir()) return "dir";
    if (st.isReg()) return "file";
    return "other";
}

fn unlinkAnchored(anchor: Anchor, path: []const u8, flags: u32) !void {
    const parent = try parentFd(anchor, path);
    defer parent.close();
    try sys.unlinkat(parent.fd, parent.name, flags);
}

fn renameAnchored(anchor: Anchor, old_path: []const u8, new_path: []const u8) !void {
    const old_p = try parentFd(anchor, old_path);
    defer old_p.close();
    const new_p = try parentFd(anchor, new_path);
    defer new_p.close();
    try sys.renameat(old_p.fd, old_p.name, new_p.fd, new_p.name);
}

fn symlinkAnchored(anchor: Anchor, target: []const u8, path: []const u8) !void {
    const parent = try parentFd(anchor, path);
    defer parent.close();
    var zt: [sys.path_max:0]u8 = undefined;
    var zn: [sys.path_max:0]u8 = undefined;
    const text = try sys.z(&zt, target);
    const name = try sys.z(&zn, parent.name);
    _ = try sys.call(linux.symlinkat, .{ text.ptr, parent.fd, name.ptr });
}

fn fsyncAnchored(anchor: Anchor, path: []const u8) !void {
    const fd = try openAnchored(anchor, path, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
    try fsyncCloseFd(fd);
}

fn readlinkAnchored(a: Allocator, anchor: Anchor, path: []const u8) ![]u8 {
    const parent = try parentFd(anchor, path);
    defer parent.close();
    var zb: [sys.path_max:0]u8 = undefined;
    var buf: [sys.path_max]u8 = undefined;
    const n = try sys.call(linux.readlinkat, .{ parent.fd, (try sys.z(&zb, parent.name)).ptr, &buf, buf.len });
    if (n == buf.len) return error.NameTooLong;
    return a.dupe(u8, buf[0..n]);
}

const Group = struct { dev: u64, ino: u64, nlink: u32, names: std.ArrayList([]const u8) };
const InodeKey = struct { dev: u64, ino: u64 };
const InodeMap = std.AutoHashMapUnmanaged(InodeKey, usize);

fn addRegular(a: Allocator, groups: *std.ArrayList(Group), inode_map: *InodeMap, info: fsx.Stat, path: []const u8) Allocator.Error!void {
    const key: InodeKey = .{ .dev = info.dev, .ino = info.ino };
    const gop = try inode_map.getOrPut(a, key);
    if (gop.found_existing) {
        try groups.items[gop.value_ptr.*].names.append(a, path);
        return;
    }
    var names: std.ArrayList([]const u8) = .empty;
    try names.append(a, path);
    gop.value_ptr.* = groups.items.len;
    try groups.append(a, .{ .dev = info.dev, .ino = info.ino, .nlink = info.nlink, .names = names });
}

const StatCandidate = struct {
    name: []const u8,
    ino: u64,
};

fn lessStatCandidate(_: void, a: StatCandidate, b: StatCandidate) bool {
    return a.ino < b.ino;
}

fn lessGroupByInode(_: void, a: Group, b: Group) bool {
    if (a.dev != b.dev) return a.dev < b.dev;
    return a.ino < b.ino;
}

fn collect(a: Allocator, anchor: Anchor, root: []const u8, skip_names: []const []const u8, groups: *std.ArrayList(Group), links: *std.ArrayList([]const u8), why: *[]const u8) Error!void {
    const prof = fsprofile.probeFd(a, anchor.fd) catch fsprofile.Profile{};
    var batch = uring.BatchStat.initForProfile(prof);
    defer batch.deinit();
    var inode_map: InodeMap = .empty;
    defer inode_map.deinit(a);
    const dir_buf = try a.alignedAlloc(u8, .@"8", 64 * 1024);
    defer a.free(dir_buf);
    const statx_flags: u32 = linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT |
        (if (prof.prefer_dont_sync_statx) linux.AT.STATX_DONT_SYNC else @as(u32, 0));
    const statx_mask: linux.STATX = .{ .TYPE = true, .MODE = true, .INO = true, .NLINK = true };
    try collectDir(a, anchor, root, skip_names, &batch, dir_buf, statx_flags, statx_mask, &inode_map, groups, links, why);
}

fn collectDir(
    a: Allocator,
    anchor: Anchor,
    root: []const u8,
    skip_names: []const []const u8,
    batch: *uring.BatchStat,
    dir_buf: []align(8) u8,
    statx_flags: u32,
    statx_mask: linux.STATX,
    inode_map: *InodeMap,
    groups: *std.ArrayList(Group),
    links: *std.ArrayList([]const u8),
    why: *[]const u8,
) Error!void {
    var subdirs: std.ArrayList([]const u8) = .empty;
    {
        const fd = openAnchored(anchor, root, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0) catch |err| return failOs(a, why, err, root);
        defer sys.close(fd);
        var it = fsx.DirIter.initBorrowed(fd, dir_buf);
        // Gather entry names needing statx so we can sort by d_ino and issue
        // one io_uring batch directly on `fd` (avoiding per-file path re-walks).
        var candidates: std.ArrayList(StatCandidate) = .empty;
        defer candidates.deinit(a);
        while (true) {
            const entry = it.next() catch |err| return failOs(a, why, err, root);
            const item = entry orelse break;
            if (isSkipped(item.name, skip_names)) continue;
            switch (item.type) {
                fsx.DT.LNK => try links.append(a, try std.fs.path.join(a, &.{ root, item.name })),
                fsx.DT.DIR => try subdirs.append(a, try std.fs.path.join(a, &.{ root, item.name })),
                fsx.DT.FIFO, fsx.DT.CHR, fsx.DT.BLK, fsx.DT.SOCK => {},
                else => {
                    // Regular files (need dev/ino/nlink) and DT_UNKNOWN entries go through batched statx.
                    try candidates.append(a, .{ .name = try a.dupe(u8, item.name), .ino = item.ino });
                },
            }
        }
        if (candidates.items.len > 0) {
            if (candidates.items.len > 1) {
                std.mem.sort(StatCandidate, candidates.items, {}, lessStatCandidate);
            }
            const need_stat_names = try a.alloc([]const u8, candidates.items.len);
            defer a.free(need_stat_names);
            for (candidates.items, 0..) |c, i| need_stat_names[i] = c.name;
            const outcomes = try a.alloc(uring.StatOutcome, need_stat_names.len);
            defer a.free(outcomes);
            try batch.statxAllWithFlags(a, fd, need_stat_names, statx_flags, statx_mask, outcomes);
            for (need_stat_names, outcomes) |name, outcome| {
                const child = try std.fs.path.join(a, &.{ root, name });
                switch (outcome) {
                    .ok => |info| {
                        if (info.isLink()) {
                            try links.append(a, child);
                        } else if (info.isDir()) {
                            try subdirs.append(a, child);
                        } else if (info.isReg()) {
                            try addRegular(a, groups, inode_map, info, child);
                        }
                    },
                    .err => |err| switch (err) {
                        error.NotFound => {},
                        else => return failOs(a, why, err, child),
                    },
                }
            }
        }
    }
    for (subdirs.items) |dir| try collectDir(a, anchor, dir, skip_names, batch, dir_buf, statx_flags, statx_mask, inode_map, groups, links, why);
}

const SEEK_DATA: usize = 3;
const SEEK_HOLE: usize = 4;

fn containsChunked(fd: fsx.fd_t, old: []const u8) !bool {
    if (old.len == 0 or old.len > 4096) return error.Unexpected;
    return containsChunkedWithFinder(fd, simd.Finder.init(old));
}

fn containsChunkedWithFinder(fd: fsx.fd_t, finder: simd.Finder) !bool {
    const old = finder.needle;
    if (old.len == 0 or old.len > 4096) return error.Unexpected;
    _ = linux.fadvise(fd, 0, 0, linux.POSIX_FADV.SEQUENTIAL);
    // When `old` contains no NUL bytes (every real filesystem prefix), skip
    // sparse zero holes in O(extents) using Linux `SEEK_DATA` / `SEEK_HOLE`.
    const can_skip_holes = simd.findByte(old, 0) == null;
    if (can_skip_holes) {
        if (containsChunkedSparse(fd, finder)) |found| return found else |err| switch (err) {
            error.Unsupported => {
                // Filesystem lacks SEEK_DATA/SEEK_HOLE: rewind and scan linearly.
                _ = try fsx.seek(fd, 0, linux.SEEK.SET);
            },
            else => return err,
        }
    }
    return containsChunkedLinear(fd, finder);
}

fn containsChunkedSparse(fd: fsx.fd_t, finder: simd.Finder) !bool {
    const old = finder.needle;
    var carry: [4096]u8 = undefined;
    var buf: [256 * 1024]u8 = undefined;
    const max_carry = old.len - 1;
    var off: linux.off_t = 0;
    while (true) {
        const drc = fsx.lseek(fd, off, SEEK_DATA);
        const data_off: linux.off_t = switch (linux.errno(drc)) {
            .SUCCESS => @intCast(drc),
            .NXIO => return false, // at or past EOF; only holes remain
            .INVAL, .OPNOTSUPP, .SPIPE => return error.Unsupported,
            else => |e| return sys.failErrno(e),
        };
        const hrc = fsx.lseek(fd, data_off, SEEK_HOLE);
        const hole_off: linux.off_t = switch (linux.errno(hrc)) {
            .SUCCESS => @intCast(hrc),
            .NXIO => return false,
            .INVAL, .OPNOTSUPP, .SPIPE => return error.Unsupported,
            else => |e| return sys.failErrno(e),
        };
        if (hole_off <= data_off) {
            off = data_off + 1;
            continue;
        }
        // Scan only the non-hole extent [data_off, hole_off).
        var cur: linux.off_t = data_off;
        var carry_len: usize = 0;
        while (cur < hole_off) {
            const want: usize = @intCast(@min(@as(i64, buf.len), hole_off - cur));
            const n = try sys.call(linux.pread, .{ fd, &buf, want, cur });
            if (n == 0) return false;
            if (finder.contains(buf[0..n])) return true;
            if (carry_len > 0) {
                var window: [4096 * 2]u8 = undefined;
                const take = @min(old.len, n);
                @memcpy(window[0..carry_len], carry[0..carry_len]);
                @memcpy(window[carry_len .. carry_len + take], buf[0..take]);
                if (finder.contains(window[0 .. carry_len + take])) return true;
            }
            updateCarry(&carry, &carry_len, max_carry, buf[0..n]);
            cur += @intCast(n);
        }
        off = hole_off;
    }
}

fn updateCarry(carry: *[4096]u8, carry_len: *usize, max_carry: usize, chunk: []const u8) void {
    if (max_carry == 0) {
        carry_len.* = 0;
    } else if (chunk.len >= max_carry) {
        @memcpy(carry[0..max_carry], chunk[chunk.len - max_carry .. chunk.len]);
        carry_len.* = max_carry;
    } else {
        const total = carry_len.* + chunk.len;
        if (total > max_carry) {
            const drop = total - max_carry;
            const keep_old = carry_len.* - drop;
            if (keep_old > 0) std.mem.copyForwards(u8, carry[0..keep_old], carry[drop..carry_len.*]);
            @memcpy(carry[keep_old .. keep_old + chunk.len], chunk);
            carry_len.* = max_carry;
        } else {
            @memcpy(carry[carry_len.* .. carry_len.* + chunk.len], chunk);
            carry_len.* = total;
        }
    }
}

fn containsChunkedLinear(fd: fsx.fd_t, finder: simd.Finder) !bool {
    const old = finder.needle;
    var carry: [4096]u8 = undefined;
    var carry_len: usize = 0;
    var buf: [256 * 1024]u8 = undefined;
    const max_carry = old.len - 1;
    while (true) {
        const n = try sys.read(fd, &buf);
        if (n == 0) return false;
        if (finder.contains(buf[0..n])) return true;
        if (carry_len > 0) {
            var window: [4096 * 2]u8 = undefined;
            const take = @min(old.len, n);
            @memcpy(window[0..carry_len], carry[0..carry_len]);
            @memcpy(window[carry_len .. carry_len + take], buf[0..take]);
            if (finder.contains(window[0 .. carry_len + take])) return true;
        }
        updateCarry(&carry, &carry_len, max_carry, buf[0..n]);
    }
}

fn discardPath(a: Allocator, anchor: Anchor, path: []const u8, why: *[]const u8) Error!void {
    unlinkAnchored(anchor, path, 0) catch |err| switch (err) {
        error.NotFound => return,
        else => return failOs(a, why, err, path),
    };
}

fn pathLess(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.order(u8, left, right) == .lt;
}

fn recoverTree(a: Allocator, anchor: Anchor, opts: Options, why: *[]const u8) Error!void {
    const dir_buf = try a.alignedAlloc(u8, .@"8", 64 * 1024);
    defer a.free(dir_buf);
    var readies: std.ArrayList([]const u8) = .empty;
    try sweepReady(a, anchor, anchor.path, &readies, true, dir_buf, why);
    for (readies.items) |ready| {
        const inode = readyInode(ready) orelse continue;
        const parent = std.fs.path.dirname(ready) orelse ".";
        // The ready file and its directory are opened once. Every later
        // decision reads these two descriptors, and `commitNames` compares
        // each name it publishes with the file `pin` is open on.
        const held = parentFd(anchor, ready) catch |err| return failOs(a, why, err, ready);
        defer held.close();
        const pin = sys.openat(held.fd, held.name, .{ .PATH = true, .NOFOLLOW = true }, 0) catch |err| switch (err) {
            error.NotFound => continue,
            else => return failOs(a, why, err, ready),
        };
        defer sys.close(pin);
        const ready_info = fsx.fstat(pin) catch |err| return failOs(a, why, err, ready);
        const dir_info = fsx.fstat(held.fd) catch |err| return failOs(a, why, err, parent);
        var names: std.ArrayList([]const u8) = .empty;
        try namesOnInode(a, anchor, anchor.path, opts.skip_names, ready_info.dev, inode, ready, &names, dir_buf, why);
        // Nothing in the tree is changed until the ready file passes
        // `readyRefusal`: a file that fails it is left where it is.
        var target: ?fsx.Stat = null;
        var beside = false;
        for (names.items) |name| {
            if (target == null) target = statAnchored(anchor, name, false) catch |err| return failOs(a, why, err, name);
            if (std.mem.eql(u8, std.fs.path.dirname(name) orelse ".", parent)) beside = true;
        }
        const fresh = fsx.fstat(pin) catch |err| return failOs(a, why, err, ready);
        var links: u64 = 0;
        try linksInTree(a, anchor, anchor.path, fresh.dev, fresh.ino, &links, dir_buf, why);
        if (readyRefusal(fresh, target, linux.geteuid(), links, beside)) |reason| {
            why.* = try a.print("{s} is not a rewrite this user left unfinished ({s}); it is left in place and not applied: check it and remove it", .{ ready, reason });
            return error.Refused;
        }
        // Someone else can write the ready file's directory: its content is
        // theirs to choose, as is every name in that directory, and nothing
        // more. The names of the group in other directories stay on the old
        // inode, and the walk that follows rewrites them from their own
        // content as a group of their own.
        if (!readyDirTrusted(dir_info, linux.geteuid())) {
            var kept: usize = 0;
            for (names.items) |name| {
                if (!std.mem.eql(u8, std.fs.path.dirname(name) orelse ".", parent)) continue;
                names.items[kept] = name;
                kept += 1;
            }
            names.shrinkRetainingCapacity(kept);
        }
        var window = try openWritable(a, anchor, parent, opts.flush, why);
        const defer_dir: ?[]const u8 = if (window.ticket != null) parent else null;
        if (names.items.len == 0) {
            if (isPinned(held.fd, held.name, ready_info)) sys.unlinkat(held.fd, held.name, 0) catch |err| switch (err) {
                error.NotFound => {},
                else => {
                    window.finish(parent, why) catch {};
                    return failOs(a, why, err, ready);
                },
            };
            try window.finish(parent, why);
            continue;
        }
        std.mem.sort([]const u8, names.items, {}, pathLess);
        commitNames(a, anchor, names.items, ready, pin, defer_dir, ready_info.dev, inode, opts, why) catch |err| {
            window.finish(parent, why) catch {};
            return err;
        };
        try window.finish(parent, why);
    }
    var gone: std.ArrayList([]const u8) = .empty;
    try sweepReady(a, anchor, anchor.path, &gone, false, dir_buf, why);
}

fn readyInode(ready: []const u8) ?u64 {
    const base = std.fs.path.basename(ready);
    if (base.len < 2 or base[0] != '.') return null;
    const rest = base[1..];
    const dot = std.mem.indexOfScalar(u8, rest, '.') orelse return null;
    if (!std.mem.eql(u8, rest[dot + 1 ..], "ebsr-ready")) return null;
    return std.fmt.parseInt(u64, rest[0..dot], 10) catch null;
}

fn sweepReady(a: Allocator, anchor: Anchor, root: []const u8, found: *std.ArrayList([]const u8), keep_ready: bool, dir_buf: []align(8) u8, why: *[]const u8) Error!void {
    var subdirs: std.ArrayList([]const u8) = .empty;
    {
        const fd = openAnchored(anchor, root, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0) catch |err| return failOs(a, why, err, root);
        defer sys.close(fd);
        var it = fsx.DirIter.initBorrowed(fd, dir_buf);
        defer it.deinit(a);
        while (true) {
            const entry = it.next() catch |err| return failOs(a, why, err, root);
            const item = entry orelse break;
            if (item.type == fsx.DT.LNK) continue;
            const is_dir = switch (item.type) {
                fsx.DT.DIR => true,
                fsx.DT.REG, fsx.DT.FIFO, fsx.DT.CHR, fsx.DT.BLK, fsx.DT.SOCK => false,
                else => blk: {
                    const st = fsx.statAtCached(fd, item.name, false) catch continue;
                    if (st.isLink()) continue;
                    break :blk st.isDir();
                },
            };
            if (is_dir) {
                try subdirs.append(a, try std.fs.path.join(a, &.{ root, item.name }));
                continue;
            }
            if (keep_ready and std.mem.startsWith(u8, item.name, ".") and std.mem.endsWith(u8, item.name, ".ebsr-ready")) {
                try found.append(a, try std.fs.path.join(a, &.{ root, item.name }));
            } else if (!std.mem.endsWith(u8, item.name, ".ebsr-ready")) {
                for (private_suffixes) |suffix| {
                    if (std.mem.endsWith(u8, item.name, suffix)) {
                        const child = try std.fs.path.join(a, &.{ root, item.name });
                        try discardPath(a, anchor, child, why);
                        break;
                    }
                }
            }
        }
    }
    for (subdirs.items) |dir| try sweepReady(a, anchor, dir, found, keep_ready, dir_buf, why);
}

/// Why `recoverTree` does not act on a `.<inode>.ebsr-ready` file, or null
/// when it does. A directory inside the tree can be writable by someone
/// else, who can put a file of that name there, so the name alone proves
/// nothing. `ready` is the file, `target` a name still on the inode the file
/// is named for (null when none is left, and the only action is removing the
/// leftover name), `links` the names inside the tree on the ready file's own
/// inode, itself included, and `beside` whether one of the target's names is
/// in the ready file's directory.
///
/// `publish` writes the ready file beside the first name of its group, gives
/// it the owner of the file it replaces, and links it to every name before
/// it removes it, the names beside it last. So a ready file is acted on
/// only when:
/// - it is a regular file owned by the effective user, or by the owner of
///   the file it replaces, who can rewrite that file anyway; root also
///   removes a leftover with no target for any owner;
/// - every link to it is inside the tree, which for a link count of 1 is
///   the file itself: a file linked in from elsewhere is not a rewrite;
/// - it is on the device of its target and one of the target's names is in
///   its own directory, where write access already allows replacing that
///   name.
/// True when only the effective user or root can put a name into the
/// directory with stat `dir`: one of them owns it, and neither group nor
/// others can write it. A ready file in such a directory is one its writer
/// staged, and `recoverTree` applies it to every name of its hard-link
/// group. In any other directory a user with write access can rename or
/// link one of the effective user's own files to the ready name, so the
/// file is applied to the names in that directory alone, which that user
/// can replace anyway. The sticky bit does not make a writable directory
/// trusted: it stops rename and unlink of another user's file, and not
/// link(2) of a file that user can reach.
fn readyDirTrusted(dir: fsx.Stat, euid: linux.uid_t) bool {
    if (dir.uid != euid and dir.uid != 0) return false;
    return dir.perm() & 0o022 == 0;
}

fn readyRefusal(ready: fsx.Stat, target: ?fsx.Stat, euid: linux.uid_t, links: u64, beside: bool) ?[]const u8 {
    if (!ready.isReg()) return "it is not a regular file";
    if (ready.nlink == 0 or ready.nlink != links) return "it has hard links outside the tree";
    const of = target orelse {
        if (ready.uid != euid and euid != 0) return "another user owns it";
        return null;
    };
    if (ready.uid != euid and ready.uid != of.uid) return "another user owns it";
    if (ready.dev != of.dev) return "the file it names is on another file system";
    if (!beside) return "the file it names is in another directory";
    return null;
}

/// Count the regular files under `root` on device `dev` with inode `inode`,
/// private names included.
fn linksInTree(a: Allocator, anchor: Anchor, root: []const u8, dev: u64, inode: u64, count: *u64, dir_buf: []align(8) u8, why: *[]const u8) Error!void {
    var subdirs: std.ArrayList([]const u8) = .empty;
    {
        const fd = openAnchored(anchor, root, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0) catch |err| return failOs(a, why, err, root);
        defer sys.close(fd);
        var it = fsx.DirIter.initBorrowed(fd, dir_buf);
        defer it.deinit(a);
        while (true) {
            const entry = it.next() catch |err| return failOs(a, why, err, root);
            const item = entry orelse break;
            const child = try std.fs.path.join(a, &.{ root, item.name });
            const info = statAnchored(anchor, child, false) catch continue;
            if (info.isDir()) {
                try subdirs.append(a, child);
            } else if (info.isReg() and info.dev == dev and info.ino == inode) {
                count.* += 1;
            }
        }
    }
    for (subdirs.items) |dir| try linksInTree(a, anchor, dir, dev, inode, count, dir_buf, why);
}

fn namesOnInode(a: Allocator, anchor: Anchor, root: []const u8, skip_names: []const []const u8, dev: u64, inode: u64, ready: []const u8, names: *std.ArrayList([]const u8), dir_buf: []align(8) u8, why: *[]const u8) Error!void {
    var subdirs: std.ArrayList([]const u8) = .empty;
    {
        const fd = openAnchored(anchor, root, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0) catch |err| return failOs(a, why, err, root);
        defer sys.close(fd);
        var it = fsx.DirIter.initBorrowed(fd, dir_buf);
        defer it.deinit(a);
        while (true) {
            const entry = it.next() catch |err| return failOs(a, why, err, root);
            const item = entry orelse break;
            if (isSkipped(item.name, skip_names)) continue;
            const child = try std.fs.path.join(a, &.{ root, item.name });
            if (std.mem.eql(u8, child, ready)) continue;
            const kind = kindAnchored(anchor, child);
            if (std.mem.eql(u8, kind, "symlink")) continue;
            if (std.mem.eql(u8, kind, "dir")) {
                try subdirs.append(a, child);
                continue;
            }
            if (!std.mem.eql(u8, kind, "file")) continue;
            const info = statAnchored(anchor, child, false) catch |err| return failOs(a, why, err, child);
            if (info.isReg() and info.dev == dev and info.ino == inode) try names.append(a, child);
        }
    }
    for (subdirs.items) |dir| try namesOnInode(a, anchor, dir, skip_names, dev, inode, ready, names, dir_buf, why);
}

fn relocateAnchored(a: Allocator, base: Anchor, old: []const u8, new: []const u8, opts: Options, why: *[]const u8) Error!void {
    try dirseal.finishTree(a, base.path, why);
    if (std.mem.eql(u8, old, new)) return;
    if (opts.flush == .each) return relocateWalk(a, base, old, new, opts, why);
    var cache: Windows = .{ .a = a };
    var anchor = base;
    anchor.windows = &cache;
    relocateWalk(a, anchor, old, new, opts, why) catch |err| {
        // Put every directory's mode back; the walk's own reason stands.
        var ignored: []const u8 = "";
        cache.finishAll(&ignored) catch {};
        return err;
    };
    try cache.finishAll(why);
    sys.syncfs(anchor.fd) catch |err| return failOs(a, why, err, anchor.path);
}

fn relocateWalk(a: Allocator, anchor: Anchor, old: []const u8, new: []const u8, opts: Options, why: *[]const u8) Error!void {
    try recoverTree(a, anchor, opts, why);
    var groups: std.ArrayList(Group) = .empty;
    var links: std.ArrayList([]const u8) = .empty;
    try collect(a, anchor, anchor.path, opts.skip_names, &groups, &links, why);
    // Visit regular files in (dev, ino) order for ext4/XFS/Lustre inode-table locality.
    if (groups.items.len > 1) {
        std.mem.sort(Group, groups.items, {}, lessGroupByInode);
    }
    const finder = simd.Finder.init(old);
    for (groups.items) |group| {
        if (group.nlink != group.names.items.len) {
            why.* = try a.print("{s} has {d} hard links and this tree holds {d}; refusing to split them", .{ group.names.items[0], group.nlink, group.names.items.len });
            return error.Refused;
        }
        const fd = openAnchored(anchor, group.names.items[0], .{ .ACCMODE = .RDONLY, .NOATIME = true, .NOFOLLOW = true, .NONBLOCK = true }, 0) catch |err| switch (err) {
            error.AccessDenied => openAnchored(anchor, group.names.items[0], .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true }, 0) catch |err2| return failOs(a, why, err2, group.names.items[0]),
            else => return failOs(a, why, err, group.names.items[0]),
        };
        const info = fsx.fstat(fd) catch |err| {
            sys.close(fd);
            return failOs(a, why, err, group.names.items[0]);
        };
        if (info.dev != group.dev or info.ino != group.ino or info.nlink != group.names.items.len) {
            sys.close(fd);
            why.* = try a.print("{s} has {d} hard links and this tree holds {d}; refusing to split them", .{ group.names.items[0], info.nlink, group.names.items.len });
            return error.Refused;
        }
        if (info.size > opts.max_bytes) {
            const found = containsChunkedWithFinder(fd, finder) catch |err| {
                sys.close(fd);
                return failOs(a, why, err, group.names.items[0]);
            };
            fsx.adviseDontNeed(fd);
            sys.close(fd);
            if (!found) continue;
            why.* = try a.print("{s} is larger than 1 GiB and records the generation path", .{group.names.items[0]});
            return error.Refused;
        }
        // Stream-scan large files before allocating up to 1 GiB in heap RAM;
        // almost all large shared libraries in EasyBuild trees are untouched.
        if (info.size > 16 * 1024 * 1024 and old.len > 0 and old.len <= 4096) {
            const found = containsChunkedWithFinder(fd, finder) catch |err| {
                sys.close(fd);
                return failOs(a, why, err, group.names.items[0]);
            };
            if (!found) {
                fsx.adviseDontNeed(fd);
                sys.close(fd);
                continue;
            }
            _ = fsx.seek(fd, 0, linux.SEEK.SET) catch |err| {
                sys.close(fd);
                return failOs(a, why, err, group.names.items[0]);
            };
        }
        const data = fsx.readAll(a, fd, opts.max_bytes) catch |err| {
            sys.close(fd);
            return failOs(a, why, err, group.names.items[0]);
        };
        defer a.free(data);
        if (info.size >= 4 * 1024 * 1024) fsx.adviseDontNeed(fd);
        sys.close(fd);
        if (!finder.contains(data)) continue;
        if (opts.mode == .elf_safe) {
            var pyc_names: usize = 0;
            for (group.names.items) |p| {
                if (isPycachePath(p)) pyc_names += 1;
            }
            if (pyc_names != 0 and pyc_names != group.names.items.len) {
                why.* = try a.print("{s} is one inode with both bytecode and another name; refusing to rewrite or delete it", .{group.names.items[0]});
                return error.Refused;
            }
            if (pyc_names == group.names.items.len) {
                if (opts.drop_stale_pycache) {
                    for (group.names.items) |p| {
                        const still = statAnchored(anchor, p, false) catch |err| return failOs(a, why, err, p);
                        if (still.dev != group.dev or still.ino != group.ino) {
                            why.* = try a.print("{s} changed while its bytecode was being removed", .{p});
                            return error.Refused;
                        }
                        const parent = std.fs.path.dirname(p) orelse ".";
                        var window = try openWritable(a, anchor, parent, opts.flush, why);
                        unlinkAnchored(anchor, p, 0) catch |err| {
                            window.finish(parent, why) catch {};
                            return failOs(a, why, err, p);
                        };
                        try window.finish(parent, why);
                    }
                }
                if (opts.drop_stale_pycache or opts.skip_pycache) continue;
            }
        }
        const updated = try rewriteBytes(a, data, old, new, group.names.items[0], opts, why);
        defer a.free(updated);
        if (std.mem.eql(u8, updated, data)) continue;
        try publish(a, anchor, group.names.items, updated, opts, why);
    }
    for (links.items) |link| if (std.mem.eql(u8, kindAnchored(anchor, link), "symlink")) try rewriteSymlink(a, anchor, link, old, new, opts, why);
}

/// Rewrite all references to `old` inside `root` to `new`.
/// Rewrite all references to `old` under `root`.
///
/// A rewrite that an earlier call left unfinished is finished first: a
/// `.<inode>.ebsr-ready` file replaces the names on that inode. The file is
/// applied only when the calling user (or the owner of the file it replaces)
/// owns it, every hard link to it is inside the tree, and a name it replaces
/// is in its own directory on the same file system. Any other file of that
/// name is left where it is and the call is refused with its path in `why`,
/// so that a file someone else put into a writable directory of the tree is
/// never published.
///
/// A ready file reaches the names of its hard-link group in other
/// directories only from a directory that the calling user or root owns and
/// that group and others cannot write, sticky or not. From any other
/// directory it replaces the names beside it alone; the rest of the group
/// keeps the old inode, is rewritten from its own content by this same
/// call, and ends as a separate file with the same bytes. The ready file is
/// held open while it is applied, and each name is compared with that
/// descriptor before it is published.
pub fn relocateTree(a: Allocator, root: []const u8, old: []const u8, new: []const u8, opts: Options, why: *[]const u8) Error!void {
    if (std.mem.eql(u8, old, new)) return;
    const fd = dirseal.openDirLong(root, false) catch |err| return failOs(a, why, err, root);
    defer sys.close(fd);
    try relocateAnchored(a, .{ .fd = fd, .path = root }, old, new, opts, why);
}

/// Rewrite all references to `old` under an already-open directory descriptor `dir`
/// for `root` (opened `O_DIRECTORY | O_NOFOLLOW`).
pub fn relocateTreePinned(a: Allocator, dir: sys.fd_t, root: []const u8, old: []const u8, new: []const u8, opts: Options, why: *[]const u8) Error!void {
    try relocateAnchored(a, .{ .fd = dir, .path = root }, old, new, opts, why);
}

/// Scan `root` without modifying any file, classifying how `old` appears.
pub fn scanTree(a: Allocator, root: []const u8, old: []const u8, opts: Options, why: *[]const u8) Error!ScanReport {
    var report: ScanReport = .{};
    const fd = dirseal.openDirLong(root, false) catch |err| return failOs(a, why, err, root);
    defer sys.close(fd);
    const anchor: Anchor = .{ .fd = fd, .path = root };
    var groups: std.ArrayList(Group) = .empty;
    var links: std.ArrayList([]const u8) = .empty;
    try collect(a, anchor, root, opts.skip_names, &groups, &links, why);
    if (groups.items.len > 1) {
        std.mem.sort(Group, groups.items, {}, lessGroupByInode);
    }
    const finder = simd.Finder.init(old);
    for (groups.items) |group| {
        const p = group.names.items[0];
        const f = openAnchored(anchor, p, .{ .ACCMODE = .RDONLY, .NOATIME = true, .NOFOLLOW = true, .NONBLOCK = true }, 0) catch |err| switch (err) {
            error.AccessDenied => openAnchored(anchor, p, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true }, 0) catch |err2| return failOs(a, why, err2, p),
            else => return failOs(a, why, err, p),
        };
        defer sys.close(f);
        const info = fsx.fstat(f) catch |err| return failOs(a, why, err, p);
        if (info.size > opts.max_bytes) {
            const matched = containsChunkedWithFinder(f, finder) catch |err| return failOs(a, why, err, p);
            fsx.adviseDontNeed(f);
            if (matched) {
                if (isPycachePath(p)) {
                    report.pycache_files += 1;
                } else {
                    report.binary_files += 1;
                    report.has_binary_prefix_refs = true;
                }
            }
            continue;
        }
        // Stream-scan large files before allocating them in heap RAM.
        if (info.size > 16 * 1024 * 1024 and old.len > 0 and old.len <= 4096) {
            const found = containsChunkedWithFinder(f, finder) catch |err| return failOs(a, why, err, p);
            if (!found) {
                fsx.adviseDontNeed(f);
                continue;
            }
            _ = fsx.seek(f, 0, linux.SEEK.SET) catch |err| return failOs(a, why, err, p);
        }
        const data = fsx.readAll(a, f, opts.max_bytes) catch |err| return failOs(a, why, err, p);
        defer a.free(data);
        if (info.size >= 4 * 1024 * 1024) fsx.adviseDontNeed(f);
        if (!finder.contains(data)) continue;
        if (isPycachePath(p)) {
            report.pycache_files += 1;
        } else if (simd.findByte(data, 0) != null) {
            report.binary_files += 1;
            report.has_binary_prefix_refs = true;
            if (data.len >= 4 and std.mem.eql(u8, data[0..4], "\x7fELF")) report.elf_files += 1;
        } else {
            report.text_files += 1;
            if (std.mem.startsWith(u8, data, "#!")) {
                const nl = simd.findByte(data, '\n') orelse data.len;
                const line_len = std.mem.trimEnd(u8, data[0..nl], "\r").len;
                if (line_len > report.max_shebang_len) report.max_shebang_len = line_len;
            }
        }
    }
    for (links.items) |link| {
        const target = readlinkAnchored(a, anchor, link) catch |err| return failOs(a, why, err, link);
        defer a.free(target);
        if (finder.contains(target)) report.symlinks += 1;
    }
    return report;
}

test "elf_safe skips pycache, preserves tail-merged dynstr via slash padding, and checks shebang length" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var why: []const u8 = "";

    // 1. .pyc is untouched by elf_safe binary rewrite
    const pyc = "magic\x00/home/alice/eessi/lib/foo.py\x00";
    const pyc_out = try rewriteBytes(a, pyc, "/home/alice/eessi", "/home/bob/eessi", "__pycache__/foo.cpython-312.pyc", .{ .mode = .elf_safe }, &why);
    try std.testing.expectEqualStrings(pyc, pyc_out);

    // 2. Shebang exceeding 127 bytes is refused in elf_safe mode
    const long_new = "/very/long/project/storage/cluster/group/alpha/beta/gamma/delta/epsilon/zeta/eta/theta/iota/kappa/lambda/mu/nu/xi/omicron/eessi";
    try std.testing.expectError(error.Refused, rewriteBytes(a, "#!/home/a/eessi/bin/python3\nprint(1)\n", "/home/a/eessi", long_new, "bin/tool", .{ .mode = .elf_safe }, &why));
    try std.testing.expect(std.mem.indexOf(u8, why, "shebang") != null);

    // 3. Synthetic ELF with tail-merged .dynstr: RPATH="/home/alice/eessi/lib/libfoo.so", DT_NEEDED="libfoo.so"
    const dynstr = "\x00/home/alice/eessi/lib/libfoo.so\x00";
    var elf_buf = std.mem.zeroes([512]u8);
    @memcpy(elf_buf[0..4], "\x7fELF");
    elf_buf[4] = 2;
    elf_buf[5] = 1;
    std.mem.writeInt(u16, elf_buf[16..18], 3, .little);
    std.mem.writeInt(u16, elf_buf[18..20], 62, .little);
    std.mem.writeInt(u64, elf_buf[32..40], 64, .little);
    std.mem.writeInt(u16, elf_buf[54..56], 56, .little);
    std.mem.writeInt(u16, elf_buf[56..58], 2, .little);
    std.mem.writeInt(u32, elf_buf[64..68], 1, .little); // PT_LOAD
    std.mem.writeInt(u64, elf_buf[64 + 32 ..][0..8], 512, .little);
    std.mem.writeInt(u32, elf_buf[120..124], 2, .little); // PT_DYNAMIC
    std.mem.writeInt(u64, elf_buf[120 + 8 ..][0..8], 176, .little);
    std.mem.writeInt(u64, elf_buf[120 + 32 ..][0..8], 80, .little);
    std.mem.writeInt(u64, elf_buf[176..184], 5, .little); // DT_STRTAB
    std.mem.writeInt(u64, elf_buf[184..192], 256, .little);
    std.mem.writeInt(u64, elf_buf[192..200], 10, .little); // DT_STRSZ
    std.mem.writeInt(u64, elf_buf[200..208], dynstr.len, .little);
    std.mem.writeInt(u64, elf_buf[208..216], 15, .little); // DT_RPATH
    std.mem.writeInt(u64, elf_buf[216..224], 1, .little);
    std.mem.writeInt(u64, elf_buf[224..232], 1, .little); // DT_NEEDED
    std.mem.writeInt(u64, elf_buf[232..240], 23, .little); // "libfoo.so"
    @memcpy(elf_buf[256 .. 256 + dynstr.len], dynstr);

    // With slash padding enabled, shortening "/home/alice/eessi" -> "/home/bob/eessi" keeps DT_NEEDED="libfoo.so" intact!
    const padded = try rewriteBytes(a, &elf_buf, "/home/alice/eessi", "/home/bob/eessi", "libdemo.so", .{ .mode = .elf_safe, .allow_equal_len_slash_pad = true }, &why);
    const parsed = try elf_mod.parseBytes(a, padded);
    try std.testing.expectEqualStrings("libfoo.so", parsed.needed[0]);
    try std.testing.expect(std.mem.indexOf(u8, parsed.rpath.?, "bob") != null);
    try std.testing.expect(std.mem.indexOf(u8, parsed.rpath.?, "alice") == null);

    // With slash padding disabled, tail-merged .dynstr is refused cleanly instead of corrupting DT_NEEDED!
    try std.testing.expectError(error.Refused, rewriteBytes(a, &elf_buf, "/home/alice/eessi", "/home/bob/eessi", "libdemo.so", .{ .mode = .elf_safe, .allow_equal_len_slash_pad = false }, &why));
    try std.testing.expect(std.mem.indexOf(u8, why, "tail-merges") != null);
}

fn tailMergedLibfooElf() [512]u8 {
    const dynstr = "\x00/home/alice/eessi/lib/libfoo.so\x00";
    var elf_buf = std.mem.zeroes([512]u8);
    @memcpy(elf_buf[0..4], "\x7fELF");
    elf_buf[4] = 2;
    elf_buf[5] = 1;
    std.mem.writeInt(u16, elf_buf[16..18], 3, .little);
    std.mem.writeInt(u16, elf_buf[18..20], 62, .little);
    std.mem.writeInt(u64, elf_buf[32..40], 64, .little);
    std.mem.writeInt(u16, elf_buf[54..56], 56, .little);
    std.mem.writeInt(u16, elf_buf[56..58], 2, .little);
    std.mem.writeInt(u32, elf_buf[64..68], 1, .little); // PT_LOAD
    std.mem.writeInt(u64, elf_buf[64 + 32 ..][0..8], 512, .little);
    std.mem.writeInt(u32, elf_buf[120..124], 2, .little); // PT_DYNAMIC
    std.mem.writeInt(u64, elf_buf[120 + 8 ..][0..8], 176, .little);
    std.mem.writeInt(u64, elf_buf[120 + 32 ..][0..8], 80, .little);
    std.mem.writeInt(u64, elf_buf[176..184], 5, .little); // DT_STRTAB
    std.mem.writeInt(u64, elf_buf[184..192], 256, .little);
    std.mem.writeInt(u64, elf_buf[192..200], 10, .little); // DT_STRSZ
    std.mem.writeInt(u64, elf_buf[200..208], dynstr.len, .little);
    std.mem.writeInt(u64, elf_buf[208..216], 15, .little); // DT_RPATH
    std.mem.writeInt(u64, elf_buf[216..224], 1, .little);
    std.mem.writeInt(u64, elf_buf[224..232], 1, .little); // DT_NEEDED
    std.mem.writeInt(u64, elf_buf[232..240], 23, .little); // "libfoo.so"
    @memcpy(elf_buf[256 .. 256 + dynstr.len], dynstr);
    return elf_buf;
}

fn expectBobLibfoo(bytes: []const u8) !void {
    try std.testing.expect(std.mem.indexOf(u8, bytes, "/home/bob/eessi") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "libfoo.so") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "alice") == null);
}

test "elf_safe frees the parsed ELF on a slash-pad rewrite and a refusal" {
    const gpa = std.testing.allocator;
    const elf_buf = tailMergedLibfooElf();
    var why: []const u8 = "";

    const padded = try rewriteBytes(gpa, &elf_buf, "/home/alice/eessi", "/home/bob/eessi", "libdemo.so", .{ .mode = .elf_safe, .allow_equal_len_slash_pad = true }, &why);
    defer gpa.free(padded);
    try expectBobLibfoo(padded);
    try std.testing.expectEqual(@as(usize, 0), why.len);

    try std.testing.expectError(error.Refused, rewriteBytes(gpa, &elf_buf, "/home/alice/eessi", "/home/bob/eessi", "libdemo.so", .{ .mode = .elf_safe, .allow_equal_len_slash_pad = false }, &why));
    defer gpa.free(why);
    try std.testing.expect(std.mem.indexOf(u8, why, "tail-merges") != null);
}

test "elf_safe slash-pad rewrite handles every allocation failure" {
    const gpa = std.testing.allocator;
    const elf_buf = tailMergedLibfooElf();
    var index: usize = 0;
    while (index < 10000) : (index += 1) {
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = index });
        const alloc = failing.allocator();
        const unchanged: []const u8 = "";
        var why: []const u8 = unchanged;
        if (rewriteBytes(alloc, &elf_buf, "/home/alice/eessi", "/home/bob/eessi", "libdemo.so", .{ .mode = .elf_safe, .allow_equal_len_slash_pad = true }, &why)) |padded| {
            defer alloc.free(padded);
            if (why.ptr != unchanged.ptr) alloc.free(why);
            try expectBobLibfoo(padded);
        } else |err| {
            defer if (why.ptr != unchanged.ptr) alloc.free(why);
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
        if (!failing.has_induced_failure) break;
    } else return error.TestUnexpectedResult;
}

test "scanTree and relocateTree drop stale pycache and rewrite text, symlinks, and longer text-only prefixes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const root_path = try std.fmt.allocPrint(a, "{s}/.zig-cache/zig-common-relocate-{d}", .{ cwd, linux.getpid() });
    defer fsx.deleteTree(a, fsx.cwd, root_path) catch {};

    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, root_path)).ptr, 0o755);
    const bin_dir = try std.fmt.allocPrint(a, "{s}/bin", .{root_path});
    const lib_dir = try std.fmt.allocPrint(a, "{s}/lib", .{root_path});
    const py_dir = try std.fmt.allocPrint(a, "{s}/lib/__pycache__", .{root_path});
    _ = try sys.result(linux.mkdirat(fsx.cwd, (try sys.z(&zb, bin_dir)).ptr, 0o755));
    _ = try sys.result(linux.mkdirat(fsx.cwd, (try sys.z(&zb, lib_dir)).ptr, 0o755));
    _ = try sys.result(linux.mkdirat(fsx.cwd, (try sys.z(&zb, py_dir)).ptr, 0o755));

    const script_path = try std.fmt.allocPrint(a, "{s}/run.sh", .{bin_dir});
    {
        const fd = try sys.openat(fsx.cwd, script_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o755);
        defer sys.close(fd);
        try sys.writeAll(fd, "#!/home/a/eb/bin/sh\necho /home/a/eb/data\n");
    }

    const pyc_path = try std.fmt.allocPrint(a, "{s}/mod.cpython-312.pyc", .{py_dir});
    {
        const fd = try sys.openat(fsx.cwd, pyc_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
        defer sys.close(fd);
        try sys.writeAll(fd, "magic\x00/home/a/eb/lib/mod.py\x00");
    }

    const link_path = try std.fmt.allocPrint(a, "{s}/current", .{root_path});
    var tb: [sys.path_max:0]u8 = undefined;
    var lb: [sys.path_max:0]u8 = undefined;
    _ = try sys.result(linux.symlinkat((try sys.z(&tb, "/home/a/eb/share")).ptr, fsx.cwd, (try sys.z(&lb, link_path)).ptr));

    var why: []const u8 = "";
    const rep = try scanTree(a, root_path, "/home/a/eb", .{ .mode = .elf_safe }, &why);
    try std.testing.expect(!rep.has_binary_prefix_refs);
    try std.testing.expectEqual(@as(usize, 1), rep.text_files);
    try std.testing.expectEqual(@as(usize, 1), rep.pycache_files);
    try std.testing.expectEqual(@as(usize, 1), rep.symlinks);

    // Pure text + symlink + pycache tree allows relocating to a LONGER prefix!
    const long_dest = "/projects/group-alpha/eessi-local";
    try relocateTree(a, root_path, "/home/a/eb", long_dest, .{ .mode = .elf_safe, .drop_stale_pycache = true }, &why);

    const script_fd = try fsx.openRegular(fsx.cwd, script_path, false);
    defer sys.close(script_fd.fd);
    const script_after = try fsx.readAll(a, script_fd.fd, 4096);
    try std.testing.expectEqualStrings("#!/projects/group-alpha/eessi-local/bin/sh\necho /projects/group-alpha/eessi-local/data\n", script_after);

    const link_after = try readlinkAnchored(a, .{ .fd = fsx.cwd, .path = cwd }, link_path);
    try std.testing.expectEqualStrings("/projects/group-alpha/eessi-local/share", link_after);
    try std.testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, pyc_path, false));
}

const SealCount = struct {
    var dir_chmods: usize = 0;
    var fsyncs: usize = 0;
    fn chmod(fd: sys.fd_t, mode: u32) usize {
        const st = fsx.fstat(fd) catch unreachable;
        if (st.isDir()) dir_chmods += 1;
        return linux.fchmod(fd, mode);
    }
    fn fsync(fd: sys.fd_t) usize {
        fsyncs += 1;
        return linux.fsync(fd);
    }
};

fn sealedTree(a: Allocator, root: []const u8, files: usize, pycs: usize, pycs_first: bool) !void {
    var zb: [sys.path_max:0]u8 = undefined;
    const lib = try std.fmt.allocPrint(a, "{s}/lib", .{root});
    const py = try std.fmt.allocPrint(a, "{s}/lib/__pycache__", .{root});
    try atomic.makedirs(py);
    for ([2]bool{ pycs_first, !pycs_first }) |pycs_now| {
        if (pycs_now) {
            for (0..pycs) |i| {
                const p = try std.fmt.allocPrint(a, "{s}/m{d}.cpython-312.pyc", .{ py, i });
                const fd = try sys.openat(fsx.cwd, p, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
                defer sys.close(fd);
                try sys.writeAll(fd, "magic\x00/home/a/eb/lib/m.py\x00");
            }
        } else {
            for (0..files) |i| {
                const p = try std.fmt.allocPrint(a, "{s}/f{d}.txt", .{ lib, i });
                const fd = try sys.openat(fsx.cwd, p, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
                defer sys.close(fd);
                try sys.writeAll(fd, "prefix=/home/a/eb/lib\n");
            }
        }
    }
    _ = try sys.result(linux.fchmodat(fsx.cwd, (try sys.z(&zb, py)).ptr, 0o555));
    _ = try sys.result(linux.fchmodat(fsx.cwd, (try sys.z(&zb, lib)).ptr, 0o555));
}

fn unsealTree(a: Allocator, root: []const u8) void {
    var zb: [sys.path_max:0]u8 = undefined;
    for ([_][]const u8{ "lib", "lib/__pycache__" }) |rel| {
        const p = std.fmt.allocPrint(a, "{s}/{s}", .{ root, rel }) catch return;
        if (sys.z(&zb, p)) |z| _ = linux.fchmodat(fsx.cwd, z.ptr, 0o755) else |_| {}
    }
    fsx.deleteTree(a, fsx.cwd, root) catch {};
}

test "a deferred relocation seals each read-only directory once and flushes once" {
    if (linux.geteuid() == 0) return;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);

    const old_ops = atomic.ops.*;
    defer atomic.ops.* = old_ops;
    atomic.ops.fchmod = SealCount.chmod;
    atomic.ops.fsync = SealCount.fsync;

    const files = 20;
    var dir_chmods: [2]usize = undefined;
    var fsyncs: [2]usize = undefined;
    for ([_]dirseal.Flush{ .each, .deferred }, 0..) |flush, k| {
        const root = try std.fmt.allocPrint(a, "{s}/.zig-cache/zig-common-relocate-flush-{d}-{d}", .{ cwd, linux.getpid(), k });
        defer unsealTree(a, root);
        try sealedTree(a, root, files, 10, false);
        SealCount.dir_chmods = 0;
        SealCount.fsyncs = 0;
        var why: []const u8 = "";
        relocateTree(a, root, "/home/a/eb", "/apps/x/eb", .{ .drop_stale_pycache = true, .flush = flush }, &why) catch |err| {
            std.debug.print("relocate ({s}): {s}\n", .{ @tagName(flush), why });
            return err;
        };
        dir_chmods[k] = SealCount.dir_chmods;
        fsyncs[k] = SealCount.fsyncs;

        const lib = try std.fmt.allocPrint(a, "{s}/lib", .{root});
        const py = try std.fmt.allocPrint(a, "{s}/lib/__pycache__", .{root});
        try std.testing.expectEqual(@as(u32, 0o555), (try fsx.statAt(fsx.cwd, lib, false)).perm());
        try std.testing.expectEqual(@as(u32, 0o555), (try fsx.statAt(fsx.cwd, py, false)).perm());
        for (0..files) |i| {
            const p = try std.fmt.allocPrint(a, "{s}/f{d}.txt", .{ lib, i });
            const f = try fsx.openRegular(fsx.cwd, p, false);
            defer sys.close(f.fd);
            try std.testing.expectEqualStrings("prefix=/apps/x/eb/lib\n", try fsx.readAll(a, f.fd, 64));
        }
        const pyc = try std.fmt.allocPrint(a, "{s}/m0.cpython-312.pyc", .{py});
        try std.testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, pyc, false));
        // Both seals were committed: no journal is left behind.
        const journals = [_][]const u8{
            try std.fmt.allocPrint(a, "{s}/.lib.ebsr-seal", .{root}),
            try std.fmt.allocPrint(a, "{s}/.__pycache__.ebsr-seal", .{lib}),
        };
        for (journals) |j| try std.testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, j, false));
        if (flush == .deferred) {
            unsealTree(a, root);
            try sealedTree(a, root, files, 10, true);
            SealCount.dir_chmods = 0;
            SealCount.fsyncs = 0;
            relocateTree(a, root, "/home/a/eb", "/apps/x/eb", .{ .drop_stale_pycache = true, .flush = flush }, &why) catch |err| {
                std.debug.print("relocate (deferred, child first): {s}\n", .{why});
                return err;
            };
            try std.testing.expectEqual(@as(usize, 4), SealCount.dir_chmods);
            try std.testing.expectEqual(@as(usize, 0), SealCount.fsyncs);
            try std.testing.expectEqual(@as(u32, 0o555), (try fsx.statAt(fsx.cwd, lib, false)).perm());
            try std.testing.expectEqual(@as(u32, 0o555), (try fsx.statAt(fsx.cwd, py, false)).perm());
            try std.testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, pyc, false));
        }
    }
    // Each rewrite or delete opened its own window: two directory chmods
    // apiece. Deferred: two per directory, and no per-seal flush.
    try std.testing.expect(dir_chmods[0] >= 2 * (files + 10));
    try std.testing.expectEqual(@as(usize, 4), dir_chmods[1]);
    try std.testing.expect(fsyncs[0] > 0);
    try std.testing.expectEqual(@as(usize, 0), fsyncs[1]);
}

test "a GPFS file relocated under a default ACL keeps its mode-derived ACL unstored" {
    if (linux.geteuid() == 0) return;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const root = try std.fmt.allocPrint(a, "{s}/.zig-cache/zig-common-relocate-gpfs-{d}", .{ cwd, linux.getpid() });
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    var zb: [sys.path_max:0]u8 = undefined;
    _ = try sys.result(linux.mkdirat(fsx.cwd, (try sys.z(&zb, root)).ptr, 0o755));
    const script = try std.fmt.allocPrint(a, "{s}/run.sh", .{root});
    {
        const fd = try sys.openat(fsx.cwd, script, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o555);
        defer sys.close(fd);
        try sys.writeAll(fd, "#!/bin/sh\nexec /stage/gen-1/bin/tool\n");
    }

    const old = atomic.ops.*;
    defer atomic.ops.* = old;
    dirseal.GpfsVirtual.reset();
    dirseal.GpfsVirtual.inherit = "posix-default";
    dirseal.GpfsVirtual.install();

    var why: []const u8 = "";
    relocateTree(a, root, "/stage/gen-1", "/live/tool/1.0", .{}, &why) catch |err| {
        std.debug.print("relocateTree: {s}\n", .{why});
        return err;
    };

    const f = try fsx.openRegular(fsx.cwd, script, false);
    defer sys.close(f.fd);
    try std.testing.expectEqualStrings("#!/bin/sh\nexec /live/tool/1.0/bin/tool\n", try fsx.readAll(a, f.fd, 128));
    try std.testing.expectEqual(@as(u32, 0o555), (try fsx.fstat(f.fd)).perm());
    try std.testing.expect(!dirseal.GpfsVirtual.hasPosix(f.fd));
    try std.testing.expectEqual(@as(usize, 0), dirseal.GpfsVirtual.writes);
}

test "a shortened path keeps its length with slashes, not NULs" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var why: []const u8 = "";
    const old = "/home/alice/eessi-workflow-installs/0123456789abcdef";
    const new = "/project/team/eessi";
    // A sized literal, a bare prefix, and a prefix followed by a separator.
    const data = "x\x00" ++ old ++ "/include\x00" ++ old ++ "\x00LIBDIR=" ++ old ++ ":/usr\x00y";
    const out = try rewriteBinary(a, data, old, new, "bin/capnp", &why);
    try std.testing.expectEqual(data.len, out.len);
    const pad = old.len - new.len;
    var it = std.mem.splitScalar(u8, out, 0);
    try std.testing.expectEqualStrings("x", it.next().?);
    const first = it.next().?;
    try std.testing.expectEqualStrings(new, first[0..new.len]);
    try std.testing.expect(std.mem.allEqual(u8, first[new.len .. new.len + pad], '/'));
    try std.testing.expectEqualStrings("/include", first[new.len + pad ..]);
    const second = it.next().?;
    try std.testing.expectEqual(old.len, second.len);
    try std.testing.expectEqualStrings(new, second[0..new.len]);
    try std.testing.expect(std.mem.allEqual(u8, second[new.len..], '/'));
    // ':' follows the prefix: the padding goes after its last '/'.
    const third = it.next().?;
    try std.testing.expectEqualStrings("LIBDIR=/project/team/", third[0..21]);
    try std.testing.expect(std.mem.allEqual(u8, third[21 .. 21 + pad], '/'));
    try std.testing.expectEqualStrings("eessi:/usr", third[21 + pad ..]);
    try std.testing.expectEqualStrings("y", it.next().?);
    try std.testing.expect(std.mem.indexOf(u8, out[0 .. out.len - 2], "\x00\x00") == null);
}

test "replacePrefix takes a prefix directly after an option and leaves a longer path alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var why: []const u8 = "";
    const cases = [_]struct { in: []const u8, out: []const u8, n: usize }{
        .{ .in = "Libs: -L/old/p/lib -lz", .out = "Libs: -L/new/q/lib -lz", .n = 1 },
        .{ .in = "-I/old/p/include", .out = "-I/new/q/include", .n = 1 },
        .{ .in = "dependency_libs=' -L/old/p/lib -R/old/p/lib'", .out = "dependency_libs=' -L/new/q/lib -R/new/q/lib'", .n = 2 },
        .{ .in = "-Wl,-rpath,/old/p/lib -Wl,-R/old/p/lib", .out = "-Wl,-rpath,/new/q/lib -Wl,-R/new/q/lib", .n = 2 },
        .{ .in = "-isystem/old/p/include", .out = "-isystem/new/q/include", .n = 1 },
        .{ .in = "prefix=/old/p", .out = "prefix=/new/q", .n = 1 },
        // A longer path that ends in the prefix, and a longer name, are other paths.
        .{ .in = "/srv/copy/old/p/lib", .out = "/srv/copy/old/p/lib", .n = 0 },
        .{ .in = "copy/old/p/lib", .out = "copy/old/p/lib", .n = 0 },
        .{ .in = "a-L/old/p", .out = "a-L/old/p", .n = 0 },
        .{ .in = "dir/-L/old/p", .out = "dir/-L/old/p", .n = 0 },
        .{ .in = "-L/old/pq/lib", .out = "-L/old/pq/lib", .n = 0 },
        .{ .in = "-/old/p", .out = "-/old/p", .n = 0 },
    };
    for (cases) |c| {
        const got = try replacePrefix(a, c.in, "/old/p", "/new/q", &why);
        try std.testing.expectEqualStrings(c.out, got.bytes);
        try std.testing.expectEqual(c.n, got.count);
    }
}

test "a prefix with no inner slash still falls back to NUL padding" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var why: []const u8 = "";
    const data = "/long/old/prefix:z\x00";
    const out = try rewriteBinary(a, data, "/long/old/prefix", "/p", "lib/x.so", &why);
    try std.testing.expectEqual(data.len, out.len);
    try std.testing.expectEqualStrings("/p:z", out[0..4]);
    try std.testing.expect(std.mem.allEqual(u8, out[4..], 0));
}

test "containsChunked handles long needles across 64 KiB chunk boundaries without overflow" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const path = try std.fmt.allocPrint(a, "{s}/.zig-cache/zig-common-chunked-{d}.bin", .{ cwd, linux.getpid() });
    defer sys.unlinkat(fsx.cwd, path, 0) catch {};

    const needle = try a.alloc(u8, 2500);
    @memset(needle, 'A');
    needle[0] = 'S';
    needle[needle.len - 1] = 'E';

    // Place needle spanning the 64 KiB read boundary.
    const total: usize = 64 * 1024 + 4096;
    const payload = try a.alloc(u8, total);
    @memset(payload, 'x');
    @memcpy(payload[64 * 1024 - 1200 .. 64 * 1024 - 1200 + needle.len], needle);

    {
        const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        defer sys.close(fd);
        try sys.writeAll(fd, payload);
    }
    const rfd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .RDONLY }, 0);
    defer sys.close(rfd);
    try std.testing.expect(try containsChunked(rfd, needle));
}

test "rewriteBinaryWithOptions refuses multi-occurrence aliased dynstr even with slash padding" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // Synthetic ELF64 with .dynstr containing two occurrences of /old/prefix
    // and a DT_NEEDED suffix aliased at the tail "libfoo.so".
    const dynstr = "\x00/old/prefix/a:/old/prefix/lib/libfoo.so\x00";
    var buf = std.mem.zeroes([512]u8);
    @memcpy(buf[0..4], "\x7fELF");
    buf[4] = 2;
    buf[5] = 1;
    std.mem.writeInt(u16, buf[16..18], 3, .little);
    std.mem.writeInt(u16, buf[18..20], 62, .little);
    std.mem.writeInt(u64, buf[32..40], 64, .little);
    std.mem.writeInt(u16, buf[54..56], 56, .little);
    std.mem.writeInt(u16, buf[56..58], 2, .little);
    std.mem.writeInt(u32, buf[64..68], 1, .little); // PT_LOAD
    std.mem.writeInt(u64, buf[64 + 32 ..][0..8], 512, .little);
    std.mem.writeInt(u32, buf[120..124], 2, .little); // PT_DYNAMIC
    std.mem.writeInt(u64, buf[120 + 8 ..][0..8], 176, .little);
    std.mem.writeInt(u64, buf[120 + 32 ..][0..8], 80, .little);
    std.mem.writeInt(u64, buf[176..184], 5, .little); // DT_STRTAB
    std.mem.writeInt(u64, buf[184..192], 256, .little);
    std.mem.writeInt(u64, buf[192..200], 10, .little); // DT_STRSZ
    std.mem.writeInt(u64, buf[200..208], dynstr.len, .little);
    std.mem.writeInt(u64, buf[208..216], 15, .little); // DT_RPATH
    std.mem.writeInt(u64, buf[216..224], 1, .little);
    std.mem.writeInt(u64, buf[224..232], 1, .little); // DT_NEEDED
    std.mem.writeInt(u64, buf[232..240], 31, .little); // "libfoo.so"
    std.mem.writeInt(u64, buf[240..248], 0, .little); // DT_NULL
    @memcpy(buf[256 .. 256 + dynstr.len], dynstr);

    var why: []const u8 = "";
    try std.testing.expectError(
        error.Refused,
        rewriteBinaryWithOptions(a, &buf, "/old/prefix", "/new", "libtest.so", .{ .allow_equal_len_slash_pad = true }, &why),
    );
}

fn syntheticStat(uid: linux.uid_t, nlink: u32, dev: u64, ino: u64) fsx.Stat {
    const zero: fsx.Timestamp = .{ .sec = 0, .nsec = 0 };
    return .{ .mode = fsx.S.IFREG | 0o644, .uid = uid, .gid = 100, .nlink = nlink, .size = 0, .atime = zero, .mtime = zero, .dev = dev, .ino = ino };
}

test "readyRefusal accepts only a ready file its writer could have left" {
    const euid: linux.uid_t = 1000;
    const target = syntheticStat(euid, 1, 7, 40);
    const ready = syntheticStat(euid, 1, 7, 41);
    try std.testing.expect(readyRefusal(ready, target, euid, 1, true) == null);
    // An interrupted hard-link commit: every link is a name in the tree.
    try std.testing.expect(readyRefusal(syntheticStat(euid, 3, 7, 41), target, euid, 3, true) == null);
    // A leftover with no name on the old inode is removed.
    try std.testing.expect(readyRefusal(ready, null, euid, 1, false) == null);

    // Another user's file, with and without a target.
    try std.testing.expect(readyRefusal(syntheticStat(1001, 1, 7, 41), target, euid, 1, true) != null);
    try std.testing.expect(readyRefusal(syntheticStat(1001, 1, 7, 41), null, euid, 1, false) != null);
    // Root restores another user's file and gives the ready file to that
    // user; a third user's file is still refused.
    const theirs = syntheticStat(1001, 1, 7, 40);
    try std.testing.expect(readyRefusal(syntheticStat(1001, 1, 7, 41), theirs, 0, 1, true) == null);
    try std.testing.expect(readyRefusal(syntheticStat(1002, 1, 7, 41), theirs, 0, 1, true) != null);
    // A link from outside the tree.
    try std.testing.expect(readyRefusal(syntheticStat(euid, 2, 7, 41), target, euid, 1, true) != null);
    try std.testing.expect(readyRefusal(syntheticStat(euid, 2, 7, 41), null, euid, 1, false) != null);
    // Another device, another directory, and a file that is not regular.
    try std.testing.expect(readyRefusal(syntheticStat(euid, 1, 8, 41), target, euid, 1, true) != null);
    try std.testing.expect(readyRefusal(ready, target, euid, 1, false) != null);
    var directory = ready;
    directory.mode = fsx.S.IFDIR | 0o755;
    try std.testing.expect(readyRefusal(directory, target, euid, 1, true) != null);
}

fn writeTestFile(path: []const u8, body: []const u8) !void {
    const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    defer sys.close(fd);
    try sys.writeAll(fd, body);
}

fn readTestFile(a: Allocator, path: []const u8) ![]u8 {
    const f = try fsx.openRegular(fsx.cwd, path, false);
    defer sys.close(f.fd);
    return fsx.readAll(a, f.fd, 4096);
}

test "a ready file in another directory than its target is refused and left in place" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const root = try std.fmt.allocPrint(a, "{s}/.zig-cache/zig-common-relocate-planted-{d}", .{ cwd, linux.getpid() });
    fsx.deleteTree(a, fsx.cwd, root) catch {};
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    try atomic.makedirs(try std.fmt.allocPrint(a, "{s}/bin", .{root}));
    try atomic.makedirs(try std.fmt.allocPrint(a, "{s}/share/open", .{root}));

    const python = try std.fmt.allocPrint(a, "{s}/bin/python", .{root});
    try writeTestFile(python, "#!/home/a/eb/bin/sh\n");
    const ino = (try fsx.statAt(fsx.cwd, python, false)).ino;
    const planted = try std.fmt.allocPrint(a, "{s}/share/open/.{d}.ebsr-ready", .{ root, ino });
    try writeTestFile(planted, "#!/bin/planted\n");

    var why: []const u8 = "";
    try std.testing.expectError(error.Refused, relocateTree(a, root, "/home/a/eb", "/apps/x/eb", .{}, &why));
    try std.testing.expect(std.mem.indexOf(u8, why, planted) != null);
    try std.testing.expect(std.mem.indexOf(u8, why, "another directory") != null);
    try std.testing.expectEqualStrings("#!/home/a/eb/bin/sh\n", try readTestFile(a, python));
    try std.testing.expectEqualStrings("#!/bin/planted\n", try readTestFile(a, planted));
}

test "a ready file beside its target finishes the interrupted rewrite" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const root = try std.fmt.allocPrint(a, "{s}/.zig-cache/zig-common-relocate-resume-{d}", .{ cwd, linux.getpid() });
    fsx.deleteTree(a, fsx.cwd, root) catch {};
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    try atomic.makedirs(try std.fmt.allocPrint(a, "{s}/bin", .{root}));

    const python = try std.fmt.allocPrint(a, "{s}/bin/python", .{root});
    try writeTestFile(python, "#!/home/a/eb/bin/sh\n");
    const ino = (try fsx.statAt(fsx.cwd, python, false)).ino;
    const ready = try std.fmt.allocPrint(a, "{s}/bin/.{d}.ebsr-ready", .{ root, ino });
    try writeTestFile(ready, "#!/apps/x/eb/bin/sh\n");

    var why: []const u8 = "";
    relocateTree(a, root, "/home/a/eb", "/apps/x/eb", .{}, &why) catch |err| {
        std.debug.print("relocate: {s}\n", .{why});
        return err;
    };
    try std.testing.expectEqualStrings("#!/apps/x/eb/bin/sh\n", try readTestFile(a, python));
    try std.testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, ready, false));
}

const DirBufCount = struct {
    parent: Allocator,
    scratch: Allocator,
    n64: usize = 0,
    nfree: usize = 0,

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *DirBufCount = @ptrCast(@alignCast(ctx));
        if (len == 64 * 1024) {
            self.n64 += 1;
            return self.parent.rawAlloc(len, alignment, ret_addr);
        }
        return self.scratch.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *DirBufCount = @ptrCast(@alignCast(ctx));
        if (memory.len == 64 * 1024) return self.parent.rawResize(memory, alignment, new_len, ret_addr);
        return self.scratch.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *DirBufCount = @ptrCast(@alignCast(ctx));
        if (memory.len == 64 * 1024) return self.parent.rawRemap(memory, alignment, new_len, ret_addr);
        return self.scratch.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *DirBufCount = @ptrCast(@alignCast(ctx));
        if (memory.len == 64 * 1024) {
            self.nfree += 1;
            self.parent.rawFree(memory, alignment, ret_addr);
            return;
        }
        self.scratch.rawFree(memory, alignment, ret_addr);
    }

    fn allocator(self: *DirBufCount) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }
};

const RefillDirs = struct {
    clobbered: []const u8,
    surviving: []const u8,
    clobber_at: usize,
    survive_at: usize,
    second: usize,
};

// The next getdents64 overwrites the start of the same buffer.
// A directory record that overlaps that write has to already be copied.
fn refillDirs(a: Allocator, fd: fsx.fd_t) !RefillDirs {
    var buf: [64 * 1024]u8 align(8) = undefined;
    _ = try fsx.seek(fd, 0, linux.SEEK.SET);
    const n1 = try sys.call(linux.getdents64, .{ fd, &buf, @as(c_uint, buf.len) });
    if (n1 == 0) return error.Unexpected;
    const NameAt = struct { name: []const u8, at: usize };
    var names: std.ArrayList(NameAt) = .empty;
    defer names.deinit(a);
    var off: usize = 0;
    while (off < n1) {
        const rec = try fsx.direntAt(&buf, off, n1);
        const at = off;
        off = rec.next;
        const is_dir = rec.type == fsx.DT.DIR or (rec.type == fsx.DT.UNKNOWN and fsx.isDir(fd, rec.name, false));
        if (!is_dir) continue;
        if (std.mem.eql(u8, rec.name, ".") or std.mem.eql(u8, rec.name, "..")) continue;
        try names.append(a, .{ .name = try a.dupe(u8, rec.name), .at = at });
    }
    const n2 = try sys.call(linux.getdents64, .{ fd, &buf, @as(c_uint, buf.len) });
    var clobbered: ?NameAt = null;
    var surviving: ?NameAt = null;
    for (names.items) |ent| {
        if (ent.at < n2) {
            if (clobbered == null) clobbered = ent;
        } else if (surviving == null) {
            surviving = ent;
        }
    }
    const hit = clobbered orelse return error.Unexpected;
    const keep = surviving orelse return error.Unexpected;
    return .{
        .clobbered = hit.name,
        .surviving = keep.name,
        .clobber_at = hit.at,
        .survive_at = keep.at,
        .second = n2,
    };
}

const Planted = struct {
    tool: []const u8,
    ready: []const u8,
    marker: []const u8,
};

fn plantReady(a: Allocator, root: []const u8, name: []const u8) !Planted {
    const dir = try std.fmt.allocPrint(a, "{s}/{s}", .{ root, name });
    const tool = try std.fmt.allocPrint(a, "{s}/tool", .{dir});
    try writeTestFile(tool, "#!/home/a/eb/bin/sh\n");
    const ino = (try fsx.statAt(fsx.cwd, tool, false)).ino;
    const ready = try std.fmt.allocPrint(a, "{s}/.{d}.ebsr-ready", .{ dir, ino });
    try writeTestFile(ready, "#!/apps/x/eb/bin/sh\n");
    const marker = try std.fmt.allocPrint(a, "{s}/marker", .{dir});
    try writeTestFile(marker, "kept\n");
    return .{ .tool = tool, .ready = ready, .marker = marker };
}

test "recoverTree keeps one directory buffer when a listing refills it" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const root = try std.fmt.allocPrint(a, "{s}/.zig-cache/zig-common-relocate-buf-{d}", .{ cwd, linux.getpid() });
    fsx.deleteTree(a, fsx.cwd, root) catch {};
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    try atomic.makedirs(root);

    // getdents64 aligns a 200-byte name to 224 bytes, so 320 names refill 64 KiB.
    var i: usize = 0;
    while (i < 320) : (i += 1) {
        var name: [200]u8 = undefined;
        @memset(&name, 'n');
        _ = std.fmt.bufPrint(name[196..], "{d:0>4}", .{i}) catch unreachable;
        const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ root, &name });
        try atomic.makedirs(path);
    }

    const scan = try dirseal.openDirLong(root, false);
    const placed = try refillDirs(a, scan);
    sys.close(scan);
    try std.testing.expect(placed.second > 0);
    try std.testing.expect(placed.clobber_at < placed.second);
    try std.testing.expect(placed.survive_at >= placed.second);
    // 6272 bytes is 28 records of 224 bytes, the tail of a 320-name listing.
    try std.testing.expect(placed.second >= 6272);
    try std.testing.expect(placed.clobber_at < 6272);
    try std.testing.expect(placed.survive_at >= 6272);
    try std.testing.expect(!std.mem.eql(u8, placed.clobbered, placed.surviving));
    const early = try plantReady(a, root, placed.clobbered);
    const late = try plantReady(a, root, placed.surviving);

    const fd = try dirseal.openDirLong(root, false);
    defer sys.close(fd);
    var count = DirBufCount{ .parent = gpa, .scratch = a };
    var why: []const u8 = "";
    recoverTree(count.allocator(), .{ .fd = fd, .path = root }, .{}, &why) catch |err| {
        std.debug.print("relocate: {s}\n", .{why});
        return err;
    };
    try std.testing.expectEqual(@as(usize, 1), count.n64);
    try std.testing.expectEqual(@as(usize, 1), count.nfree);
    try std.testing.expectEqualStrings("#!/apps/x/eb/bin/sh\n", try readTestFile(a, early.tool));
    try std.testing.expectEqualStrings("#!/apps/x/eb/bin/sh\n", try readTestFile(a, late.tool));
    try std.testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, early.ready, false));
    try std.testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, late.ready, false));
    try std.testing.expectEqualStrings("kept\n", try readTestFile(a, early.marker));
    try std.testing.expectEqualStrings("kept\n", try readTestFile(a, late.marker));
}

test "readyDirTrusted needs a directory only the effective user or root can fill" {
    const euid: linux.uid_t = 1000;
    var dir = syntheticStat(euid, 2, 7, 50);
    dir.mode = fsx.S.IFDIR | 0o755;
    try std.testing.expect(readyDirTrusted(dir, euid));
    dir.mode = fsx.S.IFDIR | 0o555;
    try std.testing.expect(readyDirTrusted(dir, euid));
    // Group or others may write, with or without the sticky bit.
    dir.mode = fsx.S.IFDIR | 0o775;
    try std.testing.expect(!readyDirTrusted(dir, euid));
    dir.mode = fsx.S.IFDIR | 0o757;
    try std.testing.expect(!readyDirTrusted(dir, euid));
    dir.mode = fsx.S.IFDIR | 0o2775;
    try std.testing.expect(!readyDirTrusted(dir, euid));
    dir.mode = fsx.S.IFDIR | 0o1777;
    try std.testing.expect(!readyDirTrusted(dir, euid));
    dir.mode = fsx.S.IFDIR | 0o1775;
    try std.testing.expect(!readyDirTrusted(dir, euid));
    dir.mode = fsx.S.IFDIR | 0o1755;
    try std.testing.expect(readyDirTrusted(dir, euid));
    // Another user's directory, whatever its mode; root's counts.
    var theirs = syntheticStat(1001, 2, 7, 51);
    theirs.mode = fsx.S.IFDIR | 0o755;
    try std.testing.expect(!readyDirTrusted(theirs, euid));
    var roots = syntheticStat(0, 2, 7, 52);
    roots.mode = fsx.S.IFDIR | 0o755;
    try std.testing.expect(readyDirTrusted(roots, euid));
    roots.mode = fsx.S.IFDIR | 0o775;
    try std.testing.expect(!readyDirTrusted(roots, euid));
}

const ReadyDirCase = enum { writable_by_others, sticky, private };

test "a ready file in a directory others can write replaces only the names beside it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    var zb: [sys.path_max:0]u8 = undefined;
    var zo: [sys.path_max:0]u8 = undefined;
    for ([_]ReadyDirCase{ .writable_by_others, .sticky, .private }) |case| {
        const root = try std.fmt.allocPrint(a, "{s}/.zig-cache/zig-common-relocate-links-{d}-{s}", .{ cwd, linux.getpid(), @tagName(case) });
        fsx.deleteTree(a, fsx.cwd, root) catch {};
        defer fsx.deleteTree(a, fsx.cwd, root) catch {};
        const bin = try std.fmt.allocPrint(a, "{s}/bin", .{root});
        const open = try std.fmt.allocPrint(a, "{s}/open", .{root});
        try atomic.makedirs(bin);
        try atomic.makedirs(open);
        // The mode stands in for another party with write access to `open`.
        const open_mode: linux.mode_t = switch (case) {
            .writable_by_others => 0o777,
            .sticky => 0o1777,
            .private => 0o755,
        };
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fchmodat(fsx.cwd, (try sys.z(&zb, open)).ptr, open_mode)));

        // One file under two names, one of them in `open`.
        const tool = try std.fmt.allocPrint(a, "{s}/tool", .{bin});
        const alias = try std.fmt.allocPrint(a, "{s}/tool", .{open});
        try writeTestFile(tool, "#!/home/a/eb/bin/sh\n");
        _ = try sys.call(linux.linkat, .{ fsx.cwd, (try sys.z(&zo, tool)).ptr, fsx.cwd, (try sys.z(&zb, alias)).ptr, @as(u32, 0) });
        const ino = (try fsx.statAt(fsx.cwd, tool, false)).ino;
        // A file of the same user under the ready name in `open`: what a
        // rename by that other party leaves (a link, where the directory
        // is sticky), and what an interrupted rewrite leaves too.
        const ready = try std.fmt.allocPrint(a, "{s}/.{d}.ebsr-ready", .{ open, ino });
        try writeTestFile(ready, "#!/apps/x/eb/bin/other\n");

        var why: []const u8 = "";
        relocateTree(a, root, "/home/a/eb", "/apps/x/eb", .{}, &why) catch |err| {
            std.debug.print("relocate ({s}): {s}\n", .{ @tagName(case), why });
            return err;
        };
        try std.testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, ready, false));
        try std.testing.expectEqualStrings("#!/apps/x/eb/bin/other\n", try readTestFile(a, alias));
        const tool_st = try fsx.statAt(fsx.cwd, tool, false);
        const alias_st = try fsx.statAt(fsx.cwd, alias, false);
        switch (case) {
            // `bin/tool` is rewritten from its own content, not from the
            // ready file, and is a file of its own.
            .writable_by_others, .sticky => {
                try std.testing.expectEqualStrings("#!/apps/x/eb/bin/sh\n", try readTestFile(a, tool));
                try std.testing.expect(tool_st.ino != alias_st.ino);
                try std.testing.expectEqual(@as(u32, 1), tool_st.nlink);
            },
            // The interrupted rewrite is finished for the whole group.
            .private => {
                try std.testing.expectEqualStrings("#!/apps/x/eb/bin/other\n", try readTestFile(a, tool));
                try std.testing.expectEqual(tool_st.ino, alias_st.ino);
                try std.testing.expectEqual(@as(u32, 2), tool_st.nlink);
            },
        }
    }
}

const SwapReady = struct {
    var dir: sys.fd_t = -1;
    var name: []const u8 = "";
    var armed = false;
    /// Stands in for a writer in the ready file's directory: right before
    /// the commit removes the ready name, put another file under it.
    fn swap() bool {
        if (!armed) return false;
        armed = false;
        sys.unlinkat(dir, name, 0) catch {};
        const fd = sys.openat(dir, name, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644) catch return false;
        sys.close(fd);
        return false;
    }
};

test "isPinned tells the staged file from another file under its name" {
    const scratch = try @import("test_support.zig").ScratchDir.init(std.testing.allocator, "relocate-pinned");
    defer scratch.deinit();
    {
        const fd = try sys.openat(scratch.fd, "staged", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600);
        sys.close(fd);
    }
    const pin = try sys.openat(scratch.fd, "staged", .{ .PATH = true, .NOFOLLOW = true }, 0);
    defer sys.close(pin);
    const staged = try fsx.fstat(pin);
    try std.testing.expect(isPinned(scratch.fd, "staged", staged));
    try std.testing.expect(!isPinned(scratch.fd, "absent", staged));

    // Replaced under its name: the open descriptor keeps the inode number
    // from being given to the new file.
    try sys.unlinkat(scratch.fd, "staged", 0);
    const other = try sys.openat(scratch.fd, "staged", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600);
    sys.close(other);
    try std.testing.expect(!isPinned(scratch.fd, "staged", staged));

    // A symbolic link to a file is not that file.
    const other_pin = try sys.openat(scratch.fd, "staged", .{ .PATH = true, .NOFOLLOW = true }, 0);
    defer sys.close(other_pin);
    _ = try sys.call(linux.symlinkat, .{ "staged", scratch.fd, "link" });
    try std.testing.expect(isPinned(scratch.fd, "staged", try fsx.fstat(other_pin)));
    try std.testing.expect(!isPinned(scratch.fd, "link", try fsx.fstat(other_pin)));
}

test "a file swapped in under the ready name during a commit is not taken for the staged one" {
    if (!atomic.replaceable) return;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const root = try std.fmt.allocPrint(a, "{s}/.zig-cache/zig-common-relocate-swap-{d}", .{ cwd, linux.getpid() });
    fsx.deleteTree(a, fsx.cwd, root) catch {};
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const bin = try std.fmt.allocPrint(a, "{s}/bin", .{root});
    try atomic.makedirs(bin);
    const tool = try std.fmt.allocPrint(a, "{s}/tool", .{bin});
    const alias = try std.fmt.allocPrint(a, "{s}/tool3", .{bin});
    try writeTestFile(tool, "#!/home/a/eb/bin/sh\n");
    var zb: [sys.path_max:0]u8 = undefined;
    var zo: [sys.path_max:0]u8 = undefined;
    _ = try sys.call(linux.linkat, .{ fsx.cwd, (try sys.z(&zo, tool)).ptr, fsx.cwd, (try sys.z(&zb, alias)).ptr, @as(u32, 0) });
    const ino = (try fsx.statAt(fsx.cwd, tool, false)).ino;

    SwapReady.dir = try fsx.openDir(fsx.cwd, bin, false);
    defer sys.close(SwapReady.dir);
    SwapReady.name = try std.fmt.allocPrint(a, ".{d}.ebsr-ready", .{ino});
    SwapReady.armed = true;
    defer SwapReady.armed = false;

    var why: []const u8 = "";
    try std.testing.expectError(error.Refused, relocateTree(a, root, "/home/a/eb", "/apps/x/eb", .{ .fail_ready_unlink = SwapReady.swap }, &why));
    try std.testing.expect(std.mem.indexOf(u8, why, "was replaced") != null);
    // Both names were switched before the swap; the swapped file is left.
    try std.testing.expectEqualStrings("#!/apps/x/eb/bin/sh\n", try readTestFile(a, tool));
    try std.testing.expectEqualStrings("#!/apps/x/eb/bin/sh\n", try readTestFile(a, alias));
    const left = try fsx.statAt(SwapReady.dir, SwapReady.name, false);
    try std.testing.expectEqual(@as(u64, 0), left.size);
    try std.testing.expectEqual(@as(u32, 1), left.nlink);
}

test "SIMD zero-run scanners match scalar across all alignments" {
    var data: [193]u8 = undefined;
    for (&data, 0..) |*b, i| b.* = @intCast((i % 7) + 1);
    @memset(data[13..49], 0);
    @memset(data[95..96], 0);
    @memset(data[128..193], 0);

    var pos: usize = 0;
    while (pos <= data.len) : (pos += 1) {
        var expected_zero = pos;
        while (expected_zero < data.len and data[expected_zero] != 0) : (expected_zero += 1) {}
        try std.testing.expectEqual(expected_zero, findZeroSimd(&data, pos));

        var expected_nz = pos;
        while (expected_nz < data.len and data[expected_nz] == 0) : (expected_nz += 1) {}
        try std.testing.expectEqual(expected_nz, findNonZeroSimd(&data, pos));
    }
}

test "containsChunked skips sparse holes via SEEK_DATA and finds needle inside data extent" {
    const gpa = std.testing.allocator;
    const scratch = try @import("test_support.zig").ScratchDir.init(gpa, "reloc-sparse");
    defer scratch.deinit();

    const fd = try sys.openat(scratch.fd, "sparse.bin", .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true }, 0o600);
    defer sys.close(fd);
    // Create a 32 MiB sparse file with only one tiny data extent at 16 MiB.
    _ = try sys.call(linux.ftruncate, .{ fd, @as(linux.off_t, 32 * 1024 * 1024) });
    const marker = "/stage/old/prefix/lib/libdemo.so";
    _ = try sys.call(linux.pwrite, .{ fd, marker.ptr, marker.len, @as(linux.off_t, 16 * 1024 * 1024) });

    try std.testing.expect(try containsChunked(fd, "/stage/old/prefix"));
    try std.testing.expect(!try containsChunked(fd, "/stage/missing/prefix"));
}

fn expectChildExit(comptime body: fn () u8) !void {
    const pid: isize = @bitCast(linux.fork());
    if (pid < 0) return error.Unexpected;
    if (pid == 0) linux.exit_group(body());
    var status: i32 = 0;
    while (linux.errno(linux.wait4(@intCast(pid), &status, 0, null)) == .INTR) {}
    const word: u32 = @bitCast(status);
    const code = if (word & 0x7f == 0) linux.W.EXITSTATUS(word) else 0xff;
    if (code != 0) std.debug.print("child status {d} code {d}\n", .{ word, code });
    try std.testing.expectEqual(@as(u32, 0), code);
}

fn prefixPairGoneCwd() u8 {
    var here_buf: [sys.path_max]u8 = undefined;
    const here = fsx.realpath(fsx.cwd, ".", &here_buf) catch return 10;
    _ = linux.mkdirat(fsx.cwd, ".zig-cache", 0o755);
    var gb: [sys.path_max]u8 = undefined;
    const gone = std.fmt.bufPrint(&gb, "{s}/.zig-cache/prefixpair-gone-{d}", .{ here, linux.getpid() }) catch return 11;
    var gz: [sys.path_max:0]u8 = undefined;
    const gone_z = sys.z(&gz, gone) catch return 12;
    if (linux.mkdirat(fsx.cwd, gone_z.ptr, 0o700) != 0) return 13;
    if (linux.chdir(gone_z.ptr) != 0) return 14;
    sys.unlinkat(fsx.cwd, gone, linux.AT.REMOVEDIR) catch return 15;
    var checking: std.heap.DebugAllocator(.{}) = .init;
    const a = checking.allocator();
    var why: []const u8 = "";
    const pair = prefixPair(a, "gen/app/1.0", "live/app/1.0", &why) catch return 16;
    if (!std.mem.eql(u8, pair.old, "/gen")) return 17;
    if (!std.mem.eql(u8, pair.new, "/live")) return 18;
    a.free(pair.old);
    a.free(pair.new);
    return if (checking.deinit() == .leak) 1 else 0;
}

test "prefixPair frees temporary paths and keeps an exact slice" {
    const a = std.testing.allocator;
    var why: []const u8 = "";
    const pair = try prefixPair(a, "/var/gen/app/1.0", "/var/live/app/1.0", &why);
    defer a.free(pair.old);
    defer a.free(pair.new);
    try std.testing.expectEqualStrings("/var/gen", pair.old);
    try std.testing.expectEqualStrings("/var/live", pair.new);
    try std.testing.expectEqualStrings("", why);
}

test "prefixPair normalizes a relative pair when the working directory is gone" {
    try expectChildExit(prefixPairGoneCwd);
}

test "prefixPair frees a relative pair while the working directory exists" {
    const a = std.testing.allocator;
    var why: []const u8 = "";
    const pair = try prefixPair(a, "gen/app/1.0", "live/app/1.0", &why);
    defer a.free(pair.old);
    defer a.free(pair.new);
    try std.testing.expect(std.mem.endsWith(u8, pair.old, "/gen"));
    try std.testing.expect(std.mem.endsWith(u8, pair.new, "/live"));
    try std.testing.expectEqualStrings("", why);
}

test "rewriteSymlink frees the temporary name" {
    const a = std.testing.allocator;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    _ = linux.mkdirat(fsx.cwd, ".zig-cache", 0o755);
    var rb: [sys.path_max]u8 = undefined;
    const root = try std.fmt.bufPrint(&rb, "{s}/.zig-cache/zig-common-symlink-free-{d}", .{ cwd, linux.getpid() });
    var zb: [sys.path_max:0]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.mkdirat(fsx.cwd, (try sys.z(&zb, root)).ptr, 0o755));
    defer fsx.deleteTree(std.heap.page_allocator, fsx.cwd, root) catch {};
    var lb: [sys.path_max]u8 = undefined;
    const link = try std.fmt.bufPrint(&lb, "{s}/current", .{root});
    var tb: [sys.path_max:0]u8 = undefined;
    var nb: [sys.path_max:0]u8 = undefined;
    _ = try sys.result(linux.symlinkat((try sys.z(&tb, "/old/share")).ptr, fsx.cwd, (try sys.z(&nb, link)).ptr));
    var why: []const u8 = "";
    const anchor: Anchor = .{ .fd = fsx.cwd, .path = cwd };
    try rewriteSymlink(a, anchor, link, "/old", "/new", .{ .mode = .cstring_in_place, .flush = .deferred }, &why);
    const got = try readlinkAnchored(a, anchor, link);
    defer a.free(got);
    try std.testing.expectEqualStrings("/new/share", got);
    try std.testing.expectEqualStrings("", why);
}

test "replacePrefix does not rescan a new prefix that ends with the old one" {
    const a = std.testing.allocator;
    var why: []const u8 = "";
    const cases = [_]struct { data: []const u8, old: []const u8, new: []const u8, want: []const u8 }{
        .{ .data = " /opt ", .old = "/opt", .new = "//opt", .want = " //opt " },
        .{ .data = "/opt", .old = "/opt", .new = "x /opt", .want = "x /opt" },
        .{ .data = "/opt", .old = "/opt", .new = "=/opt", .want = "=/opt" },
        .{ .data = "a", .old = "a", .new = "/a", .want = "/a" },
        .{ .data = "x=/opt/bin", .old = "/opt", .new = "//opt", .want = "x=//opt/bin" },
    };
    for (cases) |c| {
        const got = try replacePrefix(a, c.data, c.old, c.new, &why);
        defer a.free(got.bytes);
        try std.testing.expectEqual(@as(usize, 1), got.count);
        try std.testing.expectEqualStrings(c.want, got.bytes);
    }
    const twice = try replacePrefix(a, "/opt /opt", "/opt", "/NEW", &why);
    defer a.free(twice.bytes);
    try std.testing.expectEqual(@as(usize, 2), twice.count);
    try std.testing.expectEqualStrings("/NEW /NEW", twice.bytes);
}

fn boundaryByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '+' or c == '-';
}

test "a prefix match stops at every byte outside A-Za-z0-9._+-" {
    const a = std.testing.allocator;
    var why: []const u8 = "";
    var left_buf: [5]u8 = undefined;
    var right_buf: [5]u8 = undefined;
    var b: u16 = 0;
    while (b < 256) : (b += 1) {
        const c: u8 = @intCast(b);
        const boundary = boundaryByte(c);
        left_buf[0] = c;
        @memcpy(left_buf[1..5], "/opt");
        const left = try replacePrefix(a, left_buf[0..5], "/opt", "/NEW", &why);
        defer a.free(left.bytes);
        if (boundary) {
            try std.testing.expectEqual(@as(usize, 0), left.count);
            try std.testing.expectEqualStrings(left_buf[0..5], left.bytes);
        } else {
            try std.testing.expectEqual(@as(usize, 1), left.count);
            try std.testing.expectEqual(c, left.bytes[0]);
            try std.testing.expectEqualStrings("/NEW", left.bytes[1..]);
        }
        @memcpy(right_buf[0..4], "/opt");
        right_buf[4] = c;
        const right = try replacePrefix(a, &right_buf, "/opt", "/NEW", &why);
        defer a.free(right.bytes);
        if (boundary) {
            try std.testing.expectEqual(@as(usize, 0), right.count);
            try std.testing.expectEqualStrings(&right_buf, right.bytes);
        } else {
            try std.testing.expectEqual(@as(usize, 1), right.count);
            try std.testing.expectEqualStrings("/NEW", right.bytes[0..4]);
            try std.testing.expectEqual(c, right.bytes[4]);
        }
    }
}

test "rewriteBinary frees each C string, refuses a longer one, and pads a shorter one with slashes" {
    const a = std.testing.allocator;
    const data = "/ab/x\x00next\x00";
    var why: []const u8 = "";
    try std.testing.expectError(error.Refused, rewriteBinary(a, data, "/ab", "/abc", "f.bin", &why));
    try std.testing.expect(why.len != 0);
    try std.testing.expect(std.mem.indexOf(u8, why, "f.bin") != null);
    a.free(why);
    why = "";
    const same = try rewriteBinary(a, data, "/ab", "/xy", "f.bin", &why);
    defer a.free(same);
    try std.testing.expectEqualStrings("/xy/x\x00next\x00", same);
    const short = try rewriteBinary(a, data, "/ab", "/a", "f.bin", &why);
    defer a.free(short);
    try std.testing.expectEqualStrings("/a//x\x00next\x00", short);
    try std.testing.expectEqualStrings("", why);
}

test "replacePrefix returns OutOfMemory when the unmatched copy fails" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const failing_a = failing.allocator();
    var why: []const u8 = "";
    try std.testing.expectError(error.OutOfMemory, replacePrefix(failing_a, "no-match", "/opt", "/NEW", &why));
    const got = try replacePrefix(std.testing.allocator, "no-match", "/opt", "/NEW", &why);
    defer std.testing.allocator.free(got.bytes);
    try std.testing.expectEqual(@as(usize, 0), got.count);
    try std.testing.expectEqualStrings("no-match", got.bytes);
    try std.testing.expectEqualStrings("", why);
}
