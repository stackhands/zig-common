//! File handling with the checks done on the open file descriptor, not on a
//! path that can change between a check and its use.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const sys = @import("sys.zig");
const atomic = @import("atomic.zig");
const test_support = @import("test_support.zig");
const pytext = @import("pytext.zig");

const Allocator = std.mem.Allocator;
/// A file descriptor, as `sys.fd_t`.
pub const fd_t = sys.fd_t;
/// The errors of this module's calls: `sys.Error`.
pub const Error = sys.Error;
/// The `dir` that makes a path relative to the current directory,
/// `AT_FDCWD`. An absolute path ignores `dir`.
pub const cwd: fd_t = linux.AT.FDCWD;

/// The file type bits of `Stat.mode`, as stat(2) names them.
pub const S = struct {
    /// The mask of the file type bits.
    pub const IFMT: u32 = 0o170000;
    /// A regular file.
    pub const IFREG: u32 = 0o100000;
    /// A directory.
    pub const IFDIR: u32 = 0o040000;
    /// A symbolic link.
    pub const IFLNK: u32 = 0o120000;
};

/// Seconds and nanoseconds since 1970-01-01T00:00:00Z, as statx(2)
/// reports them. Copying a statx time into `linux.timespec` traps where
/// `timespec.sec` is narrower than 64 bits and the seconds do not fit
/// in that field, which a file dated 2040 does.
pub const Timestamp = struct {
    /// Seconds before or after the epoch.
    sec: i64,
    /// Nanoseconds past `sec`, in 0..999999999 for a time the kernel stored.
    nsec: i64,
};

/// What `fstat` and `statAt` return: the statx(2) fields these tools use.
pub const Stat = struct {
    /// The file type bits (`S`) and the permission bits (`perm`).
    mode: u32,
    uid: linux.uid_t,
    gid: linux.gid_t,
    nlink: u32,
    /// Bytes.
    size: u64,
    atime: Timestamp,
    mtime: Timestamp,
    ctime: Timestamp = .{ .sec = 0, .nsec = 0 },
    /// The device the file is on: the major number in the high 32 bits, the
    /// minor number in the low 32.
    dev: u64 = 0,
    ino: u64 = 0,
    /// Preferred filesystem I/O block size in bytes, from `stx_blksize`.
    blksize: u32 = 4096,
    /// Allocated 512-byte blocks, from `stx_blocks` (0 if omitted or sparse).
    blocks: u64 = 0,
    /// Mount identifier from `STATX_MNT_ID` (Linux 5.8+). Meaningful when
    /// `mnt_id_valid` is set, including when the identifier is 0.
    mnt_id: u64 = 0,
    /// True when `mnt_id` was reported by `STATX_MNT_ID`.
    mnt_id_valid: bool = false,
    /// True when the kernel marks the path as a mount root
    /// (`STATX_ATTR_MOUNT_ROOT`), catching same-device bind mounts.
    mount_root: bool = false,
    /// True when the kernel reported whether this path is a mount root.
    mount_root_known: bool = false,

    /// True for a regular file.
    pub fn isReg(s: Stat) bool {
        return s.mode & S.IFMT == S.IFREG;
    }
    /// True for a directory.
    pub fn isDir(s: Stat) bool {
        return s.mode & S.IFMT == S.IFDIR;
    }
    /// True for a symbolic link. `statAt` with `follow` true never returns
    /// one.
    pub fn isLink(s: Stat) bool {
        return s.mode & S.IFMT == S.IFLNK;
    }
    /// The permission bits, including set-id and sticky bits.
    pub fn perm(s: Stat) u32 {
        return s.mode & 0o7777;
    }
    /// True when `s` and `other` sit on the same mount: equal `dev`, and
    /// when the kernel reported `STATX_MNT_ID` on both, equal `mnt_id`.
    /// Catches same-device bind mounts that `dev` alone misses.
    pub fn sameMount(s: Stat, other: Stat) bool {
        if (s.dev != other.dev) return false;
        if (s.mnt_id_valid and other.mnt_id_valid and s.mnt_id != other.mnt_id) return false;
        return true;
    }

    /// True when `no_xdev` can tell a same-device bind mount from this file.
    /// Both `STATX_MNT_ID` and `STATX_ATTR_MOUNT_ROOT` have to be present.
    pub fn xdevCheckable(s: Stat) bool {
        return s.mnt_id_valid and s.mount_root_known;
    }
};

pub const default_statx_mask: linux.STATX = .{
    .TYPE = true,
    .MODE = true,
    .NLINK = true,
    .UID = true,
    .GID = true,
    .ATIME = true,
    .MTIME = true,
    .CTIME = true,
    .INO = true,
    .SIZE = true,
    .BLOCKS = true,
    .MNT_ID = true,
};

/// Minimal `STATX` mask when only file type and mode bits are needed.
pub const type_statx_mask: linux.STATX = .{
    .TYPE = true,
    .MODE = true,
};

/// Metadata-server-only `STATX` mask (`TYPE`, `MODE`, `NLINK`, `UID`, `GID`,
/// `INO`, `MNT_ID`). Excludes `SIZE`, `BLOCKS`, and timestamps so Lustre MDS
/// lookups can skip OST glimpse RPCs completely.
pub const meta_statx_mask: linux.STATX = .{
    .TYPE = true,
    .MODE = true,
    .NLINK = true,
    .UID = true,
    .GID = true,
    .INO = true,
    .MNT_ID = true,
};

/// Lightweight `STATX` mask for modification-time and identity ordering
/// (e.g. picking newest log file) without fetching `SIZE`, `BLOCKS`, or `ATIME`.
pub const mtime_statx_mask: linux.STATX = .{
    .TYPE = true,
    .MODE = true,
    .NLINK = true,
    .MTIME = true,
    .INO = true,
    .MNT_ID = true,
};

const statx_mask = default_statx_mask;

pub fn statFromStatx(x: linux.Statx) Stat {
    return fromStatx(x);
}

fn fromStatx(x: linux.Statx) Stat {
    return .{
        .mode = x.mode,
        .uid = x.uid,
        .gid = x.gid,
        .nlink = x.nlink,
        .size = x.size,
        .atime = .{ .sec = x.atime.sec, .nsec = x.atime.nsec },
        .mtime = .{ .sec = x.mtime.sec, .nsec = x.mtime.nsec },
        .ctime = .{ .sec = x.ctime.sec, .nsec = x.ctime.nsec },
        .dev = (@as(u64, x.dev_major) << 32) | x.dev_minor,
        .ino = x.ino,
        .blksize = if (x.blksize > 0) x.blksize else 4096,
        .blocks = if (x.mask.BLOCKS) x.blocks else 0,
        .mnt_id = if (x.mask.MNT_ID) x.mnt_id else 0,
        .mnt_id_valid = x.mask.MNT_ID,
        .mount_root = x.attributes_mask.MOUNT_ROOT and x.attributes.MOUNT_ROOT,
        .mount_root_known = x.attributes_mask.MOUNT_ROOT,
    };
}

/// The `Stat` of an open descriptor, from statx(2) with `AT_EMPTY_PATH`.
pub fn fstat(fd: fd_t) Error!Stat {
    var x: linux.Statx = undefined;
    _ = try sys.call(linux.statx, .{ fd, "", linux.AT.EMPTY_PATH, statx_mask, &x });
    return fromStatx(x);
}

/// stat of `path` relative to `dir`; `follow` decides whether a final
/// symbolic link is followed. Every call passes `AT_NO_AUTOMOUNT` so a
/// directory walk does not trigger autofs/CVMFS traps. `follow` adds
/// `AT_SYMLINK_NOFOLLOW` only when it is false.
pub fn statAt(dir: fd_t, path: []const u8, follow: bool) Error!Stat {
    const symlink: u32 = if (follow) 0 else linux.AT.SYMLINK_NOFOLLOW;
    return statAtFlags(dir, path, linux.AT.NO_AUTOMOUNT | symlink, statx_mask);
}

/// Fast cached `statx(2)` passing `AT_STATX_DONT_SYNC` (`0x4000`). On Lustre,
/// GPFS, NFS, and CVMFS this avoids server-side OST glimpse / getattr RPCs
/// when the caller only needs cached inode metadata (file type, dev, ino,
/// mode, mnt_id).
pub fn statAtCached(dir: fd_t, path: []const u8, follow: bool) Error!Stat {
    const symlink: u32 = if (follow) 0 else linux.AT.SYMLINK_NOFOLLOW;
    return statAtFlags(dir, path, linux.AT.NO_AUTOMOUNT | symlink | linux.AT.STATX_DONT_SYNC, statx_mask);
}

/// `statx(2)` with caller-specified `AT_*` flags and `STATX` mask.
pub fn statAtFlags(dir: fd_t, path: []const u8, flags: u32, mask: linux.STATX) Error!Stat {
    var buf: [sys.path_max:0]u8 = undefined;
    var x: linux.Statx = undefined;
    _ = try sys.call(linux.statx, .{ dir, (try sys.z(&buf, path)).ptr, flags, mask, &x });
    return fromStatx(x);
}

/// Read extended attribute `name` from open descriptor `fd` into `buf` via
/// `fgetxattr(2)` (retrying `EINTR`). Returns the populated slice of `buf`.
pub fn fgetxattr(fd: fd_t, name: [:0]const u8, buf: []u8) Error![]u8 {
    while (true) {
        const rc = linux.syscall4(
            .fgetxattr,
            @as(usize, @bitCast(@as(isize, fd))),
            @intFromPtr(name.ptr),
            @intFromPtr(buf.ptr),
            buf.len,
        );
        if (linux.errno(rc) == .INTR) continue;
        const n = (try sys.result(rc)) orelse continue;
        if (n > buf.len) return error.Range;
        return buf[0..n];
    }
}

/// Byte length of extended attribute `name`, from `fgetxattr(2)` with a
/// zero-sized buffer. The kernel returns the length and does not write.
pub fn fgetxattrLen(fd: fd_t, name: [:0]const u8) Error!usize {
    while (true) {
        const rc = linux.syscall4(
            .fgetxattr,
            @as(usize, @bitCast(@as(isize, fd))),
            @intFromPtr(name.ptr),
            0,
            0,
        );
        if (linux.errno(rc) == .INTR) continue;
        return (try sys.result(rc)) orelse continue;
    }
}

/// Linux `FICLONE` ioctl (`_IOW(0x94, 9, int)` = `0x40049409`) for O(1) CoW
/// reflinking on Btrfs, XFS, bcachefs, NFSv4.2, and SMB3/CIFS.
pub const ioctl_ficlone: u32 = 0x40049409;

/// Attempt an O(1) kernel CoW reflink of `src` into `dst` via `ioctl(FICLONE)`.
/// Returns `true` if the clone succeeded, or `false` when the filesystem does
/// not support reflinks (`EOPNOTSUPP`, `EXDEV`, `EINVAL`, `EISDIR`, `EBADF`,
/// `ENOSYS`, `EPERM`, `EACCES`). Other I/O errors are returned.
pub fn tryReflink(src: fd_t, dst: fd_t) Error!bool {
    while (true) {
        const rc = linux.ioctl(dst, ioctl_ficlone, @as(usize, @bitCast(@as(isize, src))));
        switch (linux.errno(rc)) {
            .SUCCESS => return true,
            .INTR => continue,
            .OPNOTSUPP, .XDEV, .INVAL, .ISDIR, .BADF, .NOSYS, .PERM, .ACCES, .TXTBSY => return false,
            else => {
                _ = try sys.result(rc);
                return error.Unexpected;
            },
        }
    }
}

/// Set the access time `times[0]` and the modification time `times[1]`.
/// A null `path` sets the times of `dir` itself. The call uses
/// `utimensat_time64` with `kernel_timespec` when `linux.SYS` has that
/// field, and `utimensat` otherwise. x32 has no `utimensat_time64`
/// field and calls `utimensat`, as a 64-bit target does. Where
/// `linux.timespec` stores seconds in a 32-bit `isize`, a time past 2038 does
/// not fit in that struct. Seconds and nanoseconds are stored as given.
pub fn utimensAt(dir: fd_t, path: ?[*:0]const u8, times: *const [2]Timestamp) Error!void {
    const wide = [2]linux.kernel_timespec{
        .{ .sec = times[0].sec, .nsec = times[0].nsec },
        .{ .sec = times[1].sec, .nsec = times[1].nsec },
    };
    const path_ptr: usize = if (path) |p| @intFromPtr(p) else 0;
    const Raw = struct {
        fn call(dir_: fd_t, path_: usize, times_: *const [2]linux.kernel_timespec) usize {
            // Prefer the time64 syscall wherever the target has one.
            // x32 and a 64-bit target have only `utimensat`, and
            // `kernel_timespec` matches `timespec` there.
            const number: linux.SYS = if (@hasField(linux.SYS, "utimensat_time64"))
                .utimensat_time64
            else
                .utimensat;
            return linux.syscall4(number, @as(u32, @bitCast(dir_)), path_, @intFromPtr(times_), @as(u32, 0));
        }
    };
    _ = try sys.call(Raw.call, .{ dir, path_ptr, &wide });
}

/// 2040-01-01T00:00:00Z. Past 2038-01-19, so it does not fit in 32-bit `isize`.
const mtime_2040: i64 = 2208988800;
/// One second before the signed 32-bit minimum. Pre-1970, and `@intCast` into `isize` aborts on a 32-bit target.
const pre_1970: i64 = -2147483649;
const nsec_exact: i64 = 999999999;

test "fstat and statAt keep atime, mtime and ctime" {
    // Each second is outside i32, and the nanoseconds are not zero. A
    // leftover cast of any one field aborts on a 32-bit target. ctime cannot
    // be chosen with utimensat, and ext4 will not store this pre-1970 second,
    // so this part calls fromStatx directly.
    try std.testing.expect(pre_1970 < std.math.minInt(i32));
    try std.testing.expect(pre_1970 - 1 < std.math.minInt(i32));
    try std.testing.expect(mtime_2040 > std.math.maxInt(i32));
    var raw: linux.Statx = std.mem.zeroes(linux.Statx);
    raw.atime = .{ .sec = pre_1970, .nsec = @intCast(nsec_exact), .__pad1 = 0 };
    raw.mtime = .{ .sec = mtime_2040, .nsec = @intCast(nsec_exact), .__pad1 = 0 };
    raw.ctime = .{ .sec = pre_1970 - 1, .nsec = @intCast(nsec_exact), .__pad1 = 0 };
    const converted = fromStatx(raw);
    try std.testing.expectEqual(pre_1970, converted.atime.sec);
    try std.testing.expectEqual(nsec_exact, converted.atime.nsec);
    try std.testing.expectEqual(mtime_2040, converted.mtime.sec);
    try std.testing.expectEqual(nsec_exact, converted.mtime.nsec);
    try std.testing.expectEqual(pre_1970 - 1, converted.ctime.sec);
    try std.testing.expectEqual(nsec_exact, converted.ctime.nsec);

    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "stat-2040");
    defer scratch.deinit();
    const fd = try sys.openat(scratch.fd, "dated", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    defer sys.close(fd);
    try sys.writeAll(fd, "x");
    // -1600000000 is pre-1970 and inside the range ext4 stores. 2040 is not
    // inside 32-bit isize. Both nanosecond fields are nonzero.
    const times = [2]Timestamp{
        .{ .sec = -1_600_000_000, .nsec = nsec_exact },
        .{ .sec = mtime_2040, .nsec = nsec_exact },
    };
    const name: [*:0]const u8 = "dated";
    // GPFS refuses a time before 1970 with EINVAL. The conversion above
    // already ran; there is nothing on disk to compare.
    utimensAt(scratch.fd, name, &times) catch |err| switch (err) {
        error.InvalidArgument => return error.SkipZigTest,
        else => |e| return e,
    };
    const by_fd = try fstat(fd);
    const by_path = try statAt(scratch.fd, "dated", false);
    try std.testing.expectEqual(times[0].sec, by_fd.atime.sec);
    try std.testing.expectEqual(times[0].nsec, by_fd.atime.nsec);
    try std.testing.expectEqual(times[0].sec, by_path.atime.sec);
    try std.testing.expectEqual(times[0].nsec, by_path.atime.nsec);
    try std.testing.expectEqual(times[1].sec, by_fd.mtime.sec);
    try std.testing.expectEqual(times[1].nsec, by_fd.mtime.nsec);
    try std.testing.expectEqual(times[1].sec, by_path.mtime.sec);
    try std.testing.expectEqual(times[1].nsec, by_path.mtime.nsec);
    var kernel: linux.Statx = undefined;
    _ = try sys.call(linux.statx, .{ fd, "", linux.AT.EMPTY_PATH, statx_mask, &kernel });
    try std.testing.expectEqual(kernel.ctime.sec, by_fd.ctime.sec);
    try std.testing.expectEqual(@as(i64, kernel.ctime.nsec), by_fd.ctime.nsec);
    try std.testing.expectEqual(by_fd.ctime.sec, by_path.ctime.sec);
    try std.testing.expectEqual(by_fd.ctime.nsec, by_path.ctime.nsec);
}

/// The absolute path the kernel holds for an open descriptor.
pub fn realpathFd(fd: fd_t, out: *[sys.path_max]u8) Error![]const u8 {
    var link_buf: [64]u8 = undefined;
    const link = std.mem.printSentinel(&link_buf, "/proc/self/fd/{d}", .{fd}, 0) catch unreachable;
    const n = try sys.call(linux.readlinkat, .{ linux.AT.FDCWD, link.ptr, out, out.len });
    if (n == 0 or n >= out.len or out[0] != '/') return error.NotFound;
    return out[0..n];
}

/// The path of this program, as /proc/self/exe reports it, or null when
/// the kernel does not report it whole: a failed read, an empty one, or
/// one that filled the buffer.
pub fn selfExe(out: *[sys.path_max]u8) ?[]const u8 {
    const n = sys.call(linux.readlinkat, .{ linux.AT.FDCWD, "/proc/self/exe", out, out.len }) catch return null;
    if (n == 0 or n >= out.len) return null;
    return out[0..n];
}

/// True when `path` relative to `dir` exists and is a directory (`follow`
/// controls whether a trailing symlink is followed).
pub fn isDir(dir: fd_t, path: []const u8, follow: bool) bool {
    const st = statAt(dir, path, follow) catch return false;
    return st.isDir();
}

/// True when `path` relative to `dir` exists and is a regular file (`follow`
/// controls whether a trailing symlink is followed).
pub fn isFile(dir: fd_t, path: []const u8, follow: bool) bool {
    const st = statAt(dir, path, follow) catch return false;
    return st.isReg();
}

/// Linux filesystem statistics (uniform 64-bit fields across 32-bit and 64-bit
/// Linux kernels).
pub const StatFs = extern struct {
    fs_type: i64,
    block_size: i64,
    blocks: u64,
    blocks_free: u64,
    blocks_available: u64,
    files: u64,
    files_free: u64,
    fsid: [2]i32,
    name_max: i64,
    fragment_size: i64,
    flags: i64,
    spare: [4]i64,
};

const StatFs64_32 = extern struct {
    fs_type: u32,
    block_size: u32,
    blocks: u64 align(4),
    blocks_free: u64 align(4),
    blocks_available: u64 align(4),
    files: u64 align(4),
    files_free: u64 align(4),
    fsid: [2]i32,
    name_max: u32,
    fragment_size: u32,
    flags: u32,
    spare: [4]u32,

    fn widen(self: StatFs64_32) StatFs {
        return .{
            .fs_type = self.fs_type,
            .block_size = self.block_size,
            .blocks = self.blocks,
            .blocks_free = self.blocks_free,
            .blocks_available = self.blocks_available,
            .files = self.files,
            .files_free = self.files_free,
            .fsid = self.fsid,
            .name_max = self.name_max,
            .fragment_size = self.fragment_size,
            .flags = self.flags,
            .spare = .{ self.spare[0], self.spare[1], self.spare[2], self.spare[3] },
        };
    }
};

/// Query filesystem statistics for `path` via `statfs(2)` / `statfs64(2)`.
pub fn statfs(path: []const u8) Error!StatFs {
    var zb: [sys.path_max:0]u8 = undefined;
    const zp = try sys.z(&zb, path);
    if (@sizeOf(usize) == 8) {
        var out: StatFs = undefined;
        _ = try sys.call(linux.syscall2, .{ linux.SYS.statfs, @intFromPtr(zp.ptr), @intFromPtr(&out) });
        return out;
    } else {
        var raw: StatFs64_32 = undefined;
        _ = try sys.call(linux.syscall3, .{ linux.SYS.statfs64, @intFromPtr(zp.ptr), @sizeOf(StatFs64_32), @intFromPtr(&raw) });
        return raw.widen();
    }
}

/// Query filesystem statistics for open descriptor `fd` via `fstatfs(2)` / `fstatfs64(2)`.
pub fn fstatfs(fd: fd_t) Error!StatFs {
    const fd_arg: usize = @bitCast(@as(isize, fd));
    if (@sizeOf(usize) == 8) {
        var out: StatFs = undefined;
        _ = try sys.call(linux.syscall2, .{ linux.SYS.fstatfs, fd_arg, @intFromPtr(&out) });
        return out;
    } else {
        var raw: StatFs64_32 = undefined;
        _ = try sys.call(linux.syscall3, .{ linux.SYS.fstatfs64, fd_arg, @sizeOf(StatFs64_32), @intFromPtr(&raw) });
        return raw.widen();
    }
}

/// Lowercase hexadecimal SHA-256 digest of `bytes`.
pub fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// Streaming lowercase hexadecimal SHA-256 digest of all remaining bytes on `fd`.
pub fn sha256Fd(fd: fd_t) Error![64]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = try sys.read(fd, &buf);
        if (n == 0) break;
        hasher.update(buf[0..n]);
    }
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

/// realpath(1) with -e: every component must exist; symbolic links are
/// followed.
pub fn realpath(dir: fd_t, path: []const u8, out: *[sys.path_max]u8) Error![]const u8 {
    const fd = try sys.openat(dir, path, .{ .PATH = true }, 0);
    defer sys.close(fd);
    return realpathFd(fd, out);
}

/// Normalize `path` like Python's `posixpath.normpath`: drop "." segments
/// and repeated slashes, resolve ".." segments without following symbolic
/// links, and keep one or two leading slashes while collapsing three or
/// more to one. The caller owns the returned slice.
pub fn normPath(gpa: Allocator, path: []const u8) Allocator.Error![]u8 {
    const slashes: usize = if (!std.mem.startsWith(u8, path, "/"))
        0
    else if (std.mem.startsWith(u8, path, "//") and !std.mem.startsWith(u8, path, "///"))
        2
    else
        1;
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(gpa);
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        const after_up = parts.items.len > 0 and std.mem.eql(u8, parts.items[parts.items.len - 1], "..");
        if (!std.mem.eql(u8, part, "..") or (slashes == 0 and parts.items.len == 0) or after_up) {
            try parts.append(gpa, part);
        } else {
            _ = parts.pop();
        }
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendNTimes(gpa, '/', slashes);
    for (parts.items, 0..) |part, i| {
        if (i > 0) try out.append(gpa, '/');
        try out.appendSlice(gpa, part);
    }
    if (out.items.len == 0) try out.append(gpa, '.');
    return out.toOwnedSlice(gpa);
}

/// Join `head` and a relative `tail` as `posixpath.join` does. An empty
/// `head`, or one that already ends in `/`, gains no extra slash, so a
/// working directory of `/` stays a single slash.
fn joinRelative(gpa: Allocator, head: []const u8, tail: []const u8) Allocator.Error![]u8 {
    if (head.len == 0 or head[head.len - 1] == '/') {
        return std.mem.concat(gpa, u8, &.{ head, tail });
    }
    return std.mem.concat(gpa, u8, &.{ head, "/", tail });
}

/// Return a normalized absolute path like Python's `os.path.abspath`,
/// joining relative paths to the current working directory without
/// following symbolic links. The join adds `/` only when that directory
/// does not already end in one. The caller owns the returned slice. A
/// relative path is `error.NotFound` when that directory has been
/// removed, as `os.getcwd` reports.
pub fn absPath(gpa: Allocator, path: []const u8) (Error || Allocator.Error)![]u8 {
    if (std.mem.startsWith(u8, path, "/")) return normPath(gpa, path);
    var buf: [sys.path_max]u8 = undefined;
    const cwd_path = try getcwd(&buf);
    const joined = try joinRelative(gpa, cwd_path, path);
    defer gpa.free(joined);
    return normPath(gpa, joined);
}

test "normPath and absPath match posixpath.normpath and os.path.abspath" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { in: []const u8, want: []const u8 }{
        .{ .in = "", .want = "." },
        .{ .in = ".", .want = "." },
        .{ .in = "a/./b/../c", .want = "a/c" },
        .{ .in = "../a/b/..", .want = "../a" },
        .{ .in = "/a/b/../c/", .want = "/a/c" },
        .{ .in = "/../../a", .want = "/a" },
        .{ .in = "//a/b/..", .want = "//a" },
        .{ .in = "///a//b", .want = "/a/b" },
    };
    for (cases) |tc| {
        const got = try normPath(gpa, tc.in);
        defer gpa.free(got);
        try std.testing.expectEqualStrings(tc.want, got);
    }

    const abs_lit = try absPath(gpa, "///opt/./x/../bin/");
    defer gpa.free(abs_lit);
    try std.testing.expectEqualStrings("/opt/bin", abs_lit);

    var buf: [sys.path_max]u8 = undefined;
    const here = try realpath(cwd, ".", &buf);
    const abs_rel = try absPath(gpa, "sub/./file");
    defer gpa.free(abs_rel);
    const expected = try std.mem.concat(gpa, u8, &.{ here, "/sub/file" });
    defer gpa.free(expected);
    try std.testing.expectEqualStrings(expected, abs_rel);
}

test "absPath reports a removed working directory" {
    const gpa = std.testing.allocator;
    var here_buf: [sys.path_max]u8 = undefined;
    const here = try realpath(cwd, ".", &here_buf);
    var hz: [sys.path_max:0]u8 = undefined;
    const here_z = try sys.z(&hz, here);
    var gb: [sys.path_max]u8 = undefined;
    const gone = try std.fmt.bufPrint(&gb, "{s}/.zig-cache/zig-common-abspath-gone-{d}", .{ here, linux.getpid() });
    var gz: [sys.path_max:0]u8 = undefined;
    const gone_z = try sys.z(&gz, gone);
    try std.testing.expectEqual(@as(usize, 0), linux.mkdirat(cwd, gone_z.ptr, 0o700));
    try std.testing.expectEqual(@as(usize, 0), linux.chdir(gone_z.ptr));
    defer _ = linux.chdir(here_z.ptr);
    try sys.unlinkat(cwd, gone, linux.AT.REMOVEDIR);

    // os.path.abspath raises ENOENT from getcwd. A relative path with a
    // "." segment still needs that directory.
    try std.testing.expectError(error.NotFound, absPath(gpa, "sub/./file"));
    try std.testing.expectEqual(linux.E.NOENT, sys.last_errno);

    const abs = try absPath(gpa, "/tmp/./x/../y");
    defer gpa.free(abs);
    try std.testing.expectEqualStrings("/tmp/y", abs);
}

test "absPath joins a root working directory with one slash" {
    const gpa = std.testing.allocator;
    var here_buf: [sys.path_max]u8 = undefined;
    const here = try realpath(cwd, ".", &here_buf);
    var hz: [sys.path_max:0]u8 = undefined;
    const here_z = try sys.z(&hz, here);
    try std.testing.expectEqual(@as(usize, 0), linux.chdir("/"));
    defer _ = linux.chdir(here_z.ptr);

    // os.path.abspath("/") is "/". os.path.join("/", rel) does not insert
    // a second slash, and normpath keeps a leading pair, so a join of
    // "/" + "/" + rel would be "//...".
    const cases = [_]struct { in: []const u8, want: []const u8 }{
        .{ .in = "", .want = "/" },
        .{ .in = ".", .want = "/" },
        .{ .in = "..", .want = "/" },
        .{ .in = "a/./b/../c", .want = "/a/c" },
        .{ .in = "a/../../b", .want = "/b" },
        .{ .in = "/tmp/./x/../y", .want = "/tmp/y" },
    };
    for (cases) |tc| {
        const got = try absPath(gpa, tc.in);
        defer gpa.free(got);
        try std.testing.expectEqualStrings(tc.want, got);
    }

    // A relative temporary-directory candidate is normalized the same way.
    var env: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer env.deinit(gpa);
    try env.put(gpa, "TMPDIR", "tmp");
    var td: TempDir = .{};
    defer td.deinit(gpa);
    try std.testing.expectEqualStrings("/tmp", try td.get(gpa, env));
}

/// Open an existing regular file for reading. `follow` decides whether a
/// final symbolic link is followed. A FIFO or device is refused without
/// blocking on it.
pub fn openRegular(dir: fd_t, path: []const u8, follow: bool) Error!struct { fd: fd_t, stat: Stat } {
    const fd = try sys.openat(dir, path, .{ .NOFOLLOW = !follow, .NONBLOCK = true }, 0);
    errdefer sys.close(fd);
    const st = try fstat(fd);
    if (regularTypeError(st)) |err| return err;
    return .{ .fd = fd, .stat = st };
}

/// Open an existing file read-only with `O_NOATIME` (eliminating atime
/// metadata write amplification on Lustre, GPFS, NFS, and Btrfs scans),
/// falling back cleanly without `O_NOATIME` when the caller does not own the
/// inode (`EPERM` -> `error.AccessDenied`).
pub fn openReadOnlyNoAtime(dir: fd_t, path: []const u8, follow: bool) Error!fd_t {
    return sys.openat(dir, path, .{
        .ACCMODE = .RDONLY,
        .NOATIME = true,
        .NOFOLLOW = !follow,
        .NONBLOCK = true,
    }, 0) catch |err| switch (err) {
        error.AccessDenied => return sys.openat(dir, path, .{
            .ACCMODE = .RDONLY,
            .NOFOLLOW = !follow,
            .NONBLOCK = true,
        }, 0),
        else => return err,
    };
}

/// Open an existing regular file read-only with `O_NOATIME` (with `EPERM`
/// fallback), rejecting FIFOs and devices without blocking.
pub fn openRegularNoAtime(dir: fd_t, path: []const u8, follow: bool) Error!struct { fd: fd_t, stat: Stat } {
    const fd = try openReadOnlyNoAtime(dir, path, follow);
    errdefer sys.close(fd);
    const st = try fstat(fd);
    if (regularTypeError(st)) |err| return err;
    return .{ .fd = fd, .stat = st };
}

/// Advise the kernel that cached pages for `fd` are no longer needed
/// (`POSIX_FADV_DONTNEED`), preventing large tree scans and copies from
/// evicting active working sets from the Linux page cache.
pub fn adviseDontNeed(fd: fd_t) void {
    _ = linux.fadvise(fd, 0, 0, linux.POSIX_FADV.DONTNEED);
}

fn regularTypeError(st: Stat) ?Error {
    if (st.isReg()) return null;
    if (st.isLink()) return error.SymLink;
    if (st.isDir()) return error.IsDir;
    return error.NotRegularFile;
}

/// `openat2(2)` `resolve` bitmask flags (`<linux/openat2.h>`).
pub const Resolve = struct {
    pub const NO_XDEV: u64 = 0x01;
    pub const NO_MAGICLINKS: u64 = 0x02;
    pub const NO_SYMLINKS: u64 = 0x04;
    pub const BENEATH: u64 = 0x08;
    pub const IN_ROOT: u64 = 0x10;
    pub const CACHED: u64 = 0x20;
};

/// Kernel `struct open_how` for `openat2(2)`.
pub const OpenHow = extern struct {
    flags: u64,
    mode: u64,
    resolve: u64,
};

comptime {
    std.debug.assert(@sizeOf(OpenHow) == 24);
}

var test_force_no_openat2: bool = false;

/// Open a relative path `rel` strictly beneath `dir` in a single `openat2(2)`
/// syscall (`RESOLVE_BENEATH | RESOLVE_NO_SYMLINKS | RESOLVE_NO_MAGICLINKS`,
/// plus `RESOLVE_NO_XDEV` when `no_xdev` is true). Rejects leading `/`, `..`
/// escapes, intermediate or trailing symlinks, magic links, and (when
/// `no_xdev`) mount crossings.
///
/// Falls back on `ENOSYS`/`EOPNOTSUPP`/`EPERM` (Linux < 5.6 or restricted
/// seccomp) to a component-by-component `O_DIRECTORY|O_NOFOLLOW` walk.
/// Each opened directory is checked to still sit under `dir`. `EINVAL`
/// does not fall back. When `no_xdev` is set, a stat that lacks mount id
/// or mount-root is `error.Unsupported`.
pub fn openBeneath(dir: fd_t, rel: []const u8, flags: linux.O, mode: linux.mode_t, no_xdev: bool) Error!fd_t {
    if (rel.len == 0 or rel[0] == '/') return error.InvalidArgument;
    var zb: [sys.path_max:0]u8 = undefined;
    const zrel = try sys.z(&zb, rel);
    var open_flags = flags;
    open_flags.CLOEXEC = true;
    const allow_at2 = !(comptime builtin.is_test) or !test_force_no_openat2;
    if (allow_at2) {
        const how: OpenHow = .{
            .flags = @as(u32, @bitCast(open_flags)),
            .mode = if (open_flags.CREAT) mode else 0,
            .resolve = Resolve.BENEATH | Resolve.NO_SYMLINKS | Resolve.NO_MAGICLINKS | (if (no_xdev) Resolve.NO_XDEV else 0),
        };
        const fd_arg: linux.syscall_arg_t = @as(u32, @bitCast(dir));
        while (true) {
            const rc = linux.syscall4(.openat2, fd_arg, @intFromPtr(zrel.ptr), @intFromPtr(&how), @sizeOf(OpenHow));
            switch (linux.errno(rc)) {
                .SUCCESS => return @intCast(rc),
                .INTR => continue,
                .NOSYS, .OPNOTSUPP, .PERM => break,
                .LOOP => {
                    sys.last_errno = .LOOP;
                    return error.SymLink;
                },
                else => {
                    _ = try sys.result(rc);
                    return error.Unexpected;
                },
            }
        }
    }
    // Fallback walk for Linux < 5.6 / seccomp blocking openat2.
    const root_st: ?Stat = if (no_xdev) try fstat(dir) else null;
    if (root_st) |rs| if (!rs.mnt_id_valid) return error.Unsupported;
    var cur: fd_t = dir;
    var owned = false;
    errdefer if (owned) sys.close(cur);

    var it = std.mem.splitScalar(u8, rel, '/');
    var prev: ?[]const u8 = null;
    while (it.next()) |comp| {
        if (comp.len == 0 or std.mem.eql(u8, comp, ".")) continue;
        if (std.mem.eql(u8, comp, "..")) return error.CrossDevice;
        if (prev) |mid| {
            const next = try sys.openat(cur, mid, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
            const beneath = descriptorBeneath(dir, next) catch |err| {
                sys.close(next);
                return err;
            };
            if (!beneath) {
                sys.close(next);
                return error.CrossDevice;
            }
            if (root_st) |rs| {
                const nst = fstat(next) catch |err| {
                    sys.close(next);
                    return err;
                };
                if (!nst.mnt_id_valid) {
                    sys.close(next);
                    return error.Unsupported;
                }
                if (!nst.sameMount(rs) or nst.mount_root) {
                    sys.close(next);
                    return error.CrossDevice;
                }
            }
            if (owned) sys.close(cur);
            cur = next;
            owned = true;
        }
        prev = comp;
    }
    const leaf = prev orelse return error.InvalidArgument;
    var leaf_flags = open_flags;
    leaf_flags.NOFOLLOW = true;
    if (rel[rel.len - 1] == '/') leaf_flags.DIRECTORY = true;
    const created = leaf_flags.CREAT and leaf_flags.EXCL;
    const parent_ok = descriptorBeneath(dir, cur) catch |err| return err;
    if (!parent_ok) return error.CrossDevice;
    const fd = try sys.openat(cur, leaf, leaf_flags, mode);
    const still = descriptorBeneath(dir, cur) catch |err| {
        sys.close(fd);
        if (created) sys.unlinkat(cur, leaf, 0) catch {};
        return err;
    };
    if (!still) {
        sys.close(fd);
        if (created) sys.unlinkat(cur, leaf, 0) catch {};
        return error.CrossDevice;
    }
    if (root_st) |rs| {
        const lst = fstat(fd) catch |err| {
            sys.close(fd);
            if (created) sys.unlinkat(cur, leaf, 0) catch {};
            return err;
        };
        if (!lst.mnt_id_valid) {
            sys.close(fd);
            if (created) sys.unlinkat(cur, leaf, 0) catch {};
            return error.Unsupported;
        }
        if (!lst.sameMount(rs) or lst.mount_root) {
            sys.close(fd);
            if (created) sys.unlinkat(cur, leaf, 0) catch {};
            return error.CrossDevice;
        }
    }
    if (owned) sys.close(cur);
    owned = false;
    return fd;
}

fn descriptorBeneath(root: fd_t, start: fd_t) Error!bool {
    const root_st = try fstat(root);
    var cur_st = try fstat(start);
    if (cur_st.dev == root_st.dev and cur_st.ino == root_st.ino) return true;
    var walk = start;
    var walk_owned = false;
    defer if (walk_owned) sys.close(walk);
    var guard: usize = 0;
    while (guard < 64) : (guard += 1) {
        const parent = sys.openat(walk, "..", .{ .DIRECTORY = true, .NOFOLLOW = true }, 0) catch return false;
        const pst = fstat(parent) catch |err| {
            sys.close(parent);
            return err;
        };
        if (walk_owned) sys.close(walk);
        walk = parent;
        walk_owned = true;
        if (pst.dev == cur_st.dev and pst.ino == cur_st.ino) return false;
        if (pst.dev == root_st.dev and pst.ino == root_st.ino) return true;
        cur_st = pst;
    }
    return false;
}

var test_force_no_tmpfile: bool = false;

/// Create an unnamed regular file on `dir`'s filesystem using `O_TMPFILE`
/// (Linux 3.11+). The inode has no directory entry until linked with
/// `linkAnonymous`; if the process crashes beforehand, the kernel reclaims
/// the blocks automatically with zero orphan `.tmp` dentries left behind.
/// Returns `error.Unsupported` on filesystems that reject `O_TMPFILE`
/// (e.g., older NFSv3, GPFS, or FUSE).
pub fn createAnonymous(dir: fd_t, mode: linux.mode_t) Error!fd_t {
    if (comptime !@hasField(linux.O, "TMPFILE")) return error.Unsupported;
    if ((comptime builtin.is_test) and test_force_no_tmpfile) return error.Unsupported;
    const flags: linux.O = .{
        .ACCMODE = .WRONLY,
        .DIRECTORY = true,
        .TMPFILE = true,
        .CLOEXEC = true,
    };
    return sys.openat(dir, ".", flags, mode) catch |err| switch (err) {
        error.Unsupported, error.IsDir, error.InvalidArgument, error.NotFound => error.Unsupported,
        else => err,
    };
}

/// Materialize an unnamed `O_TMPFILE` descriptor `fd` at `dir/name` without
/// overwriting an existing entry (`EEXIST` -> `error.Exists`). Uses
/// `/proc/self/fd/<fd>` with `AT_SYMLINK_FOLLOW` so no `CAP_DAC_READ_SEARCH`
/// privilege is required.
pub fn linkAnonymous(fd: fd_t, dir: fd_t, name: []const u8) Error!void {
    var proc_buf: [32:0]u8 = undefined;
    const proc_path = std.fmt.bufPrintSentinel(&proc_buf, "/proc/self/fd/{d}", .{fd}, 0) catch unreachable;
    var zb: [sys.path_max:0]u8 = undefined;
    const zname = try sys.z(&zb, name);
    _ = try sys.call(linux.linkat, .{ linux.AT.FDCWD, proc_path.ptr, dir, zname.ptr, linux.AT.SYMLINK_FOLLOW });
}

/// Atomically create a brand-new file `dir/name` containing `data` (refusing
/// to overwrite an existing entry). Prefers `O_TMPFILE` + `fsync` + `linkat`
/// (zero orphan `.tmp` files on crash), falling back seamlessly to an
/// `O_CREAT|O_EXCL` sibling temp file + `renameat2(RENAME_NOREPLACE)` where
/// `O_TMPFILE` or `/proc/self/fd` linking is unavailable.
pub fn writeNewAtomic(dir: fd_t, name: []const u8, data: []const u8, mode: linux.mode_t) Error!void {
    if (createAnonymous(dir, mode)) |fd| {
        var open = true;
        errdefer if (open) sys.close(fd);
        try sys.writeAll(fd, data);
        try sys.fsync(fd);
        if (linkAnonymous(fd, dir, name)) |_| {
            open = false;
            sys.close(fd);
            try fsyncNameParent(dir, name);
            return;
        } else |err| switch (err) {
            error.NotFound, error.Unsupported, error.AccessDenied => {
                open = false;
                sys.close(fd);
            },
            else => return err,
        }
    } else |err| switch (err) {
        error.Unsupported => {},
        else => return err,
    }
    var tmp_buf: [sys.path_max]u8 = undefined;
    const tmp = try tmpName(name, &tmp_buf);
    const fd = try sys.openat(dir, tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true }, mode);
    var open = true;
    var done = false;
    errdefer {
        if (open) sys.close(fd);
        if (!done) sys.unlinkat(dir, tmp, 0) catch {};
    }
    try sys.writeAll(fd, data);
    try sys.fsync(fd);
    open = false;
    sys.close(fd);
    var zfrom: [sys.path_max:0]u8 = undefined;
    var zto: [sys.path_max:0]u8 = undefined;
    const from_z = try sys.z(&zfrom, tmp);
    const to_z = try sys.z(&zto, name);
    const rc = linux.renameat2(dir, from_z.ptr, dir, to_z.ptr, .{ .NOREPLACE = true });
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .NOSYS, .INVAL, .OPNOTSUPP => {
            // Older filesystem without RENAME_NOREPLACE: linkat(2) is atomic
            // and never overwrites an existing target.
            _ = try sys.call(linux.linkat, .{ dir, from_z.ptr, dir, to_z.ptr, 0 });
            done = true;
            sys.unlinkat(dir, tmp, 0) catch {};
            try fsyncNameParent(dir, name);
            return;
        },
        else => {
            _ = try sys.result(rc);
            return error.Unexpected;
        },
    }
    done = true;
    try fsyncNameParent(dir, name);
}

/// Open the directory `dir/path` for reading with `O_DIRECTORY`. `follow`
/// decides whether a final symbolic link is followed; one that is not is
/// `error.NotDir`, as the kernel reports `O_NOFOLLOW` on a link with
/// `O_DIRECTORY`. The caller closes the descriptor.
pub fn openDir(dir: fd_t, path: []const u8, follow: bool) Error!fd_t {
    return sys.openat(dir, path, .{ .DIRECTORY = true, .NOFOLLOW = !follow }, 0);
}

var test_force_copy_fallback: bool = false;

fn copyFd(src: fd_t, dst: fd_t) Error!void {
    const use_fast = !(comptime builtin.is_test) or !test_force_copy_fallback;
    // Fast-path 1: O(1) CoW reflink via ioctl(FICLONE) on Btrfs/XFS/NFSv4.2/CIFS.
    // Only safe when dst is at offset 0 and empty (true for copyTo's fresh temp file).
    if (use_fast) {
        if (try tryReflink(src, dst)) {
            // Advance dst offset to EOF to match writeAll/copy_file_range contract.
            _ = lseek(dst, 0, linux.SEEK.END);
            return;
        }
    }
    _ = linux.fadvise(src, 0, 0, linux.POSIX_FADV.SEQUENTIAL);
    var off: linux.off_t = 0;
    // Fast-path 2: in-kernel copy_file_range(2) — zero-copy page-cache splice
    // and server-side copy on NFSv4.2, GPFS, and SMB. Explicit &off keeps `src`'s
    // file description offset untouched, while `off_out = null` advances `dst`.
    var use_cfr = use_fast;
    while (use_cfr) {
        const chunk: usize = 1024 * 1024 * 1024;
        const rc = linux.copy_file_range(src, &off, dst, null, chunk, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) {
                    // Virtual/procfs files report size 0 to copy_file_range;
                    // verify true EOF with pread before returning on 0 copied.
                    if (off == 0) {
                        use_cfr = false;
                        break;
                    }
                    if (off >= 4 * 1024 * 1024) adviseDontNeed(src);
                    return;
                }
            },
            .INTR => continue,
            .XDEV, .NOSYS, .OPNOTSUPP, .INVAL, .PERM, .ACCES => {
                use_cfr = false;
                break;
            },
            else => {
                _ = try sys.result(rc);
                return error.Unexpected;
            },
        }
    }
    var buf: [256 * 1024]u8 = undefined;
    while (true) {
        const n = try sys.call(linux.pread, .{ src, &buf, buf.len, off });
        if (n == 0) {
            if (off >= 4 * 1024 * 1024) adviseDontNeed(src);
            return;
        }
        try sys.writeAll(dst, buf[0..n]);
        off += @intCast(n);
    }
}

/// Copy an open regular file to `dir/name`: all of it, whatever the
/// descriptor's offset, which is left where it was. The bytes are written
/// to a temporary file in `dir`, synced and closed, then renamed over
/// `name`, so a short write (a full disk, a file-size limit) leaves an
/// existing destination as it was and does not publish a partial file
/// under `name`. An existing regular file keeps its owner, when this
/// process may set it, and its mode, less the set-id bits `setIdSafeMode`
/// drops when the owner or group could not be kept; a new file gets the
/// source's permission bits less the umask. A destination that is a symbolic link
/// or not a regular file is refused. A destination with other hard links
/// keeps those links on the previous inode; `name` is the new inode.
/// A failed close before that rename is returned with `sys.last_errno`
/// set, the destination is left as it was, and the temporary file is
/// removed. A write lost on a network file system may be reported only
/// by the close. The temporary descriptor is closed once on every path.
/// A close that EINTR interrupts is not retried, as Linux has freed the
/// descriptor, and is not an error, as `sys.result` treats EINTR. The
/// directory that receives `name` is synced and closed after the rename.
/// A failed close there is returned with `sys.last_errno` set and `name`
/// is left as the rename made it. Both closes are replaceable through
/// `publish_ops`. The temporary descriptor is duplicated before that
/// close, and the duplicate is returned. It shares the open file
/// description, so the close of one still reports a lost network write
/// and the duplicate stays at the end the write left. It still refers
/// to the inode that was written if `name` is replaced after the rename.
pub fn copyTo(src: fd_t, src_stat: Stat, dir: fd_t, name: []const u8) Error!fd_t {
    const existing: ?Stat = statAt(dir, name, false) catch |err| switch (err) {
        error.NotFound => null,
        else => |e| return e,
    };
    if (existing) |st| if (regularTypeError(st)) |err| return err;
    var tmp_buf: [sys.path_max]u8 = undefined;
    const tmp = try tmpName(name, &tmp_buf);
    const fd = try sys.openat(dir, tmp, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .EXCL = true,
        .NOFOLLOW = true,
    }, if (existing != null) 0o600 else @intCast(src_stat.mode & 0o777));
    var open = true;
    var done = false;
    errdefer {
        if (open) {
            // The error being returned keeps its errno.
            const saved = sys.last_errno;
            defer sys.last_errno = saved;
            _ = publish_ops.close(fd);
        }
        if (!done) {
            // The error being returned keeps its errno.
            const saved = sys.last_errno;
            defer sys.last_errno = saved;
            sys.unlinkat(dir, tmp, 0) catch {};
        }
    }
    try copyFd(src, fd);
    if (existing) |st| {
        const dst_st = try fstat(fd);
        if (dst_st.uid != st.uid or dst_st.gid != st.gid) {
            sys.fchown(fd, st.uid, st.gid) catch |err| switch (err) {
                error.AccessDenied => {},
                else => |e| return e,
            };
        }
        try fchmodFrom(fd, st);
    }
    try sys.fsync(fd);
    // Same open file description as fd, so the offset stays where the
    // write left it, and CLOEXEC matches openat. Reopening tmp by name
    // would let another actor swap that name after the close.
    const published: fd_t = @intCast(try sys.call(linux.fcntl, .{
        fd,
        linux.F.DUPFD_CLOEXEC,
        @as(usize, 0),
    }));
    errdefer {
        // The error being returned keeps its errno.
        const saved = sys.last_errno;
        defer sys.last_errno = saved;
        sys.close(published);
    }
    // Once, before the rename. A later failure must not close again.
    open = false;
    try closeBeforePublish(fd);
    try sys.renameat(dir, tmp, dir, name);
    done = true;
    try fsyncNameParent(dir, name);
    return published;
}

/// Append `line` and a newline to `dir/name` in one write, creating the file
/// with mode 0666 less the umask. A symbolic link or non-regular file at the
/// name is refused. The descriptor is closed once on every path. A failed
/// close after the write is returned with `sys.last_errno` set to its errno.
/// A close that EINTR interrupts is not retried, as Linux has freed the
/// descriptor, and is not an error, as `sys.result` treats EINTR. A write
/// lost on NFS may be reported only by the close. The line may or may not
/// be present when that close fails, because the descriptor is already gone
/// and the file cannot be shortened back to its old size. A short write is
/// still rolled back to the size before it. The cleanup close on that path
/// and on any earlier error ignores its result so the earlier error keeps
/// its errno. The close is replaceable through `publish_ops`.
pub fn appendLine(gpa: Allocator, dir: fd_t, name: []const u8, line: []const u8) (Error || Allocator.Error)!void {
    const existing: ?Stat = statAt(dir, name, false) catch |err| switch (err) {
        error.NotFound => null,
        else => |e| return e,
    };
    if (existing) |st| if (regularTypeError(st)) |err| return err;
    const fd = try sys.openat(dir, name, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .APPEND = true,
        .NOFOLLOW = true,
        .NONBLOCK = true,
    }, 0o666);
    var open = true;
    defer {
        if (open) {
            // The error being returned keeps its errno.
            const saved = sys.last_errno;
            defer sys.last_errno = saved;
            _ = publish_ops.close(fd);
        }
    }
    const st = try fstat(fd);
    if (regularTypeError(st)) |err| return err;
    const bytes = try std.mem.concat(gpa, u8, &.{ line, "\n" });
    defer gpa.free(bytes);
    // One write is atomic on Linux only when it completes. A short write
    // (ENOSPC part way through) is rolled back to the size before it, so
    // the list does not gain a partial line. Safe while this process is
    // the only writer; a concurrent append in that window can be shortened.
    sys.writeAll(fd, bytes) catch |err| {
        if (fstat(fd)) |now| {
            if (now.size > st.size and now.size - st.size < bytes.len) {
                _ = linux.ftruncate(fd, @intCast(st.size));
            }
        } else |_| {}
        return err;
    };
    // The descriptor is gone after this close, failed or not, so the file
    // cannot be shortened back to `st.size`. The line may or may not remain.
    open = false;
    try closeBeforePublish(fd);
}

/// Read a whole regular file opened by the caller; more than `limit` bytes
/// is an error.
pub fn readAll(gpa: Allocator, fd: fd_t, limit: usize) (Error || Allocator.Error || error{StreamTooLong})![]u8 {
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(gpa);
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = try sys.read(fd, &buf);
        if (n == 0) break;
        if (list.items.len + n > limit) return error.StreamTooLong;
        try list.appendSlice(gpa, buf[0..n]);
    }
    return list.toOwnedSlice(gpa);
}

/// The access ACL forms, most native first: the GPFS native NFSv4 ACL, the
/// generic NFSv4 ACL and the POSIX access ACL. A filesystem may expose one
/// ACL through several of them.
pub const acl_attributes = [_][:0]const u8{ "system.gpfs_nfs4_acl", "system.nfs4_acl", "system.posix_acl_access" };
const posix_access = acl_attributes[2];

/// How access metadata is preserved when copying across file systems.
pub const MoveAcrossPolicy = enum {
    /// Refuse when an ACL form cannot be read or set.
    strict,
    /// Keep bytes and ownership, but allow ACL downgrade when the destination
    /// does not represent the source form.
    portable,
};

/// Options for `moveAcross`.
pub const MoveAcrossOptions = struct {
    /// Access metadata policy for an EXDEV fallback.
    policy: MoveAcrossPolicy = .strict,
};

/// The xattr calls copyAcls makes, as raw system-call results; a test
/// emulates a filesystem's ACL model with its own.
const Xattrs = struct {
    fn get(fd: fd_t, name: [:0]const u8, buf: []u8) usize {
        return linux.fgetxattr(fd, name.ptr, buf.ptr, buf.len);
    }
    fn set(fd: fd_t, name: [:0]const u8, value: []const u8) usize {
        return linux.fsetxattr(fd, name.ptr, value.ptr, value.len, 0);
    }
};

/// Copy the access ACL of `from` onto `to` in the most native form `from`
/// has; the filesystem derives any other form it shows from that one. An
/// ACL that cannot be set on `to` is an error, and so is a form that cannot
/// be read when no other can be copied.
fn copyAcls(comptime X: type, from: fd_t, to: fd_t) Error!void {
    return copyAclsWithPolicy(X, from, to, .strict);
}

fn copyAclsWithPolicy(comptime X: type, from: fd_t, to: fd_t, policy: MoveAcrossPolicy) Error!void {
    var buf: [64 * 1024]u8 = undefined;
    var unreadable = false;
    for (acl_attributes) |name| {
        const n = sys.call(X.get, .{ from, name, &buf }) catch |err| switch (err) {
            error.NoData, error.Unsupported => continue,
            // GPFS answers EINVAL for an NFSv4 form of a file whose ACL is
            // POSIX, which the last form reads.
            error.InvalidArgument => if (policy == .portable) continue else if (std.mem.eql(u8, name, posix_access)) return err else {
                unreadable = true;
                continue;
            },
            else => return err,
        };
        _ = sys.call(X.set, .{ to, name, buf[0..n] }) catch |err| switch (err) {
            error.Unsupported, error.InvalidArgument => if (policy == .portable) continue else return err,
            else => return err,
        };
        return;
    }
    if (unreadable and policy == .strict) return error.InvalidArgument;
}

const MoveFaults = struct {
    force_cross_device_rename: bool = false,
    reach_fn: ?*const fn (?*anyopaque, []const u8) void = null,
    fail_fn: ?*const fn (?*anyopaque, []const u8) ?Error = null,
    trace_fn: ?*const fn (?*anyopaque, MoveCall) void = null,
    ctx: ?*anyopaque = null,
};

/// A rename or directory sync that moveAcross completed; the descriptor of
/// a sync is open only while the trace runs.
const MoveCall = union(enum) {
    rename,
    fsync: fd_t,
};

fn moveFaultsStep(faults: MoveFaults, step: []const u8) Error!void {
    if (faults.reach_fn) |f| f(faults.ctx, step);
    if (faults.fail_fn) |f| if (f(faults.ctx, step)) |err| return err;
}

fn moveRename(faults: MoveFaults, old_dir: fd_t, old_name: []const u8, new_dir: fd_t, new_name: []const u8) Error!void {
    try sys.renameat(old_dir, old_name, new_dir, new_name);
    if (faults.trace_fn) |f| f(faults.ctx, .rename);
}

fn moveFsync(faults: MoveFaults, dir: fd_t) Error!void {
    try sys.fsync(dir);
    if (faults.trace_fn) |f| f(faults.ctx, .{ .fsync = dir });
}

/// `fsyncNameParent` for moveAcross, reported to its trace.
fn moveFsyncNameParent(faults: MoveFaults, dir: fd_t, name: []const u8) Error!void {
    const parent_dir = try openDir(dir, std.fs.path.dirname(name) orelse ".", true);
    var open = true;
    errdefer if (open) {
        // The error being returned keeps its errno.
        const saved = sys.last_errno;
        defer sys.last_errno = saved;
        _ = publish_ops.close(parent_dir);
    };
    try moveFsync(faults, parent_dir);
    open = false;
    try closeBeforePublish(parent_dir);
}

/// Whether `a_dir/a_name` and `b_dir/b_name` name entries of the same
/// directory by the same path. False does not mean the directories differ.
fn sameNameParent(a_dir: fd_t, a_name: []const u8, b_dir: fd_t, b_name: []const u8) bool {
    const a = std.fs.path.dirname(a_name) orelse ".";
    const b = std.fs.path.dirname(b_name) orelse ".";
    return a_dir == b_dir and std.mem.eql(u8, a, b);
}

/// The longest one path component may be on the filesystems these tools
/// use. ext4, xfs, btrfs and tmpfs all share this limit.
const name_component_max = 255;

/// A process id and six random bytes, formatted `{pid}.{hex}` for
/// `tempBeside`. The caller frees the result.
pub fn tempTag(gpa: Allocator) (Allocator.Error || Error)![]u8 {
    var rnd: [6]u8 = undefined;
    _ = try sys.call(linux.getrandom, .{ &rnd, rnd.len, 0 });
    return gpa.print("{d}.{x}", .{ linux.getpid(), rnd });
}

/// A temporary path in the same directory as `name`. `tag` is a pid and
/// a random suffix, already formatted. The result is
/// `{parent}/.{base}.{tag}.tmp` when that component fits in
/// `name_component_max` bytes, and `{parent}/.{tag}.tmp` when the base
/// would push it over. The suffix alone keeps two temporary files in one
/// directory from colliding, so a final name that fits is not failed by
/// the temporary one. The caller frees the result.
pub fn tempBeside(gpa: Allocator, name: []const u8, tag: []const u8) Allocator.Error![]u8 {
    const parent = std.fs.path.dirname(name) orelse ".";
    const base = std.fs.path.basename(name);
    const component = std.fmt.count(".{s}.{s}.tmp", .{ base, tag });
    if (component <= name_component_max) {
        return gpa.print("{s}/.{s}.{s}.tmp", .{ parent, base, tag });
    }
    return gpa.print("{s}/.{s}.tmp", .{ parent, tag });
}

/// A temporary name beside `base`: `parent/.basename.pid.random.tmp`.
/// `parent` is the directory of `base`, or `.` when `base` has none.
/// The slice points into `out`. A name that does not fit is
/// `error.NameTooLong`.
pub fn tmpName(base: []const u8, out: *[sys.path_max]u8) Error![]const u8 {
    var rnd: [4]u8 = undefined;
    _ = try sys.call(linux.getrandom, .{ &rnd, rnd.len, 0 });
    const parent = std.fs.path.dirname(base) orelse ".";
    return std.fmt.bufPrint(out, "{s}/.{s}.{d}.{x:0>8}.tmp", .{
        parent,
        std.fs.path.basename(base),
        linux.getpid(),
        std.mem.readInt(u32, &rnd, .little),
    }) catch error.NameTooLong;
}

/// Sync the directory that receives `name`, which is the parent of `name`
/// when it is nested and `dir` itself otherwise.
pub fn fsyncNameParent(dir: fd_t, name: []const u8) Error!void {
    const parent = std.fs.path.dirname(name) orelse ".";
    const parent_dir = try openDir(dir, parent, true);
    var open = true;
    errdefer if (open) {
        // The error being returned keeps its errno.
        const saved = sys.last_errno;
        defer sys.last_errno = saved;
        _ = publish_ops.close(parent_dir);
    };
    try sys.fsync(parent_dir);
    open = false;
    try closeBeforePublish(parent_dir);
}

/// The permission bits `want`, read from a file with the owner and group of
/// `src`, that a copy with the owner and group of `dst` may carry. The
/// set-user-ID bit is dropped when the owners differ and the set-group-ID
/// bit when the groups differ, on a file and on a directory alike: a set-id
/// bit hands out the identity of whoever holds the file, and after a chown
/// that was refused that is the copying user, not the user the bit was set
/// for. Every other bit of `want & 0o7777` is kept.
pub fn setIdSafeMode(want: u32, src: Stat, dst: Stat) u32 {
    var mode = want & 0o7777;
    if (dst.uid != src.uid) mode &= ~@as(u32, 0o4000);
    if (dst.gid != src.gid) mode &= ~@as(u32, 0o2000);
    return mode;
}

/// fchmod `fd` to the permission bits of `src`, less the set-id bits that
/// `setIdSafeMode` drops for the owner and group `fd` has at this moment.
/// Call it after the attempt to give `fd` the owner and group of `src`,
/// whether or not that attempt was allowed.
pub fn fchmodFrom(fd: fd_t, src: Stat) Error!void {
    try sys.fchmod(fd, @intCast(setIdSafeMode(src.perm(), src, try fstat(fd))));
}

fn setModeOwnerAndAcl(src_fd: fd_t, src: Stat, dst_fd: fd_t, policy: MoveAcrossPolicy) Error!void {
    if ((try fstat(dst_fd)).uid != src.uid or (try fstat(dst_fd)).gid != src.gid) {
        sys.fchown(dst_fd, src.uid, src.gid) catch |err| switch (err) {
            error.AccessDenied => {},
            else => return err,
        };
    }
    try fchmodFrom(dst_fd, src);
    try copyAclsWithPolicy(Xattrs, src_fd, dst_fd, policy);
}

/// The close of a file about to be published by `replaceContents` or by the
/// cross-device copy inside `moveAcross`, the close after `appendLine`
/// writes, and the close of a directory after the sync that makes that
/// directory durable, as a raw system-call result. Replaceable in the same
/// builds as `atomic.ops`; constant real calls in any other build. A close
/// that EINTR interrupts is not retried.
pub const PublishOps = struct {
    close: *const fn (fd: fd_t) usize = realPublishClose,
};

var test_publish_ops: PublishOps = .{};
const real_publish_ops: PublishOps = .{};
/// The close in use. A replaceable build may assign through it
/// (`publish_ops.* = ...`); any other build points it at constant real calls.
pub const publish_ops = if (atomic.replaceable) &test_publish_ops else &real_publish_ops;

fn realPublishClose(fd: fd_t) usize {
    return linux.close(fd);
}

/// Close `fd` once. `replaceContents` and the cross-device copy inside
/// `moveAcross` do this before the file is published; `appendLine` does this
/// after the write; a directory is closed after the sync that makes it
/// durable. EINTR is success and is not retried, as Linux has freed the
/// descriptor and `sys.result` does not treat EINTR as an error. Any other
/// errno is returned with `sys.last_errno` set. The caller does not close
/// `fd` again.
fn closeBeforePublish(fd: fd_t) Error!void {
    _ = try sys.result(publish_ops.close(fd));
}

fn copyRegularInto(src_fd: fd_t, src: Stat, dst_dir: fd_t, name: []const u8, policy: MoveAcrossPolicy) Error!void {
    const fd = try sys.openat(dst_dir, name, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .EXCL = true,
        .NOFOLLOW = true,
    }, 0o600);
    var open = true;
    errdefer {
        if (open) _ = publish_ops.close(fd);
        // The error being returned keeps its errno.
        const saved = sys.last_errno;
        defer sys.last_errno = saved;
        sys.unlinkat(dst_dir, name, 0) catch {};
    }
    try copyFd(src_fd, fd);
    try setModeOwnerAndAcl(src_fd, src, fd, policy);
    try sys.fsync(fd);
    open = false;
    try closeBeforePublish(fd);
}

fn copyLinkAt(src_dir: fd_t, src_name: []const u8, dst_dir: fd_t, dst_name: []const u8) Error!void {
    var in: [sys.path_max:0]u8 = undefined;
    var out: [sys.path_max:0]u8 = undefined;
    const n = try sys.call(linux.readlinkat, .{ src_dir, (try sys.z(&in, src_name)).ptr, &out, sys.path_max - 1 });
    out[n] = 0;
    _ = try sys.call(linux.symlinkat, .{ (&out).ptr, dst_dir, (try sys.z(&in, dst_name)).ptr });
}

const TreeNode = struct { dev: u64, ino: u64 };
const max_tree_depth: usize = 64;

const ListedEntry = struct {
    name: []u8,
    type: u8,
    ino: u64,
};

fn freeListed(gpa: Allocator, entries: *std.ArrayList(ListedEntry)) void {
    for (entries.items) |ent| gpa.free(ent.name);
    entries.deinit(gpa);
}

/// `getdents64` refills `dir_buf`, so a name from `DirIter.next` does not
/// survive the next batch or a nested listing.
fn listBorrowed(gpa: Allocator, fd: fd_t, dir_buf: []align(8) u8) (Error || Allocator.Error)!std.ArrayList(ListedEntry) {
    var entries: std.ArrayList(ListedEntry) = .empty;
    errdefer freeListed(gpa, &entries);
    var it = DirIter.initBorrowed(fd, dir_buf);
    defer it.deinit(gpa);
    while (try it.next()) |ent| {
        const name = try gpa.dupe(u8, ent.name);
        entries.append(gpa, .{
            .name = name,
            .type = ent.type,
            .ino = ent.ino,
        }) catch |err| {
            gpa.free(name);
            return err;
        };
    }
    return entries;
}

fn copyTreeContents(gpa: Allocator, src_fd: fd_t, dst_fd: fd_t, policy: MoveAcrossPolicy) (Error || Allocator.Error)!void {
    const dir_buf = try gpa.alignedAlloc(u8, .@"8", dir_iter_buf_len);
    defer gpa.free(dir_buf);
    var seen: std.ArrayList(TreeNode) = .empty;
    defer seen.deinit(gpa);
    const root = try fstat(src_fd);
    try seen.append(gpa, .{ .dev = root.dev, .ino = root.ino });
    try copyTreeWalk(gpa, src_fd, dst_fd, policy, &seen, root, dir_buf);
}

fn copyTreeWalk(
    gpa: Allocator,
    src_fd: fd_t,
    dst_fd: fd_t,
    policy: MoveAcrossPolicy,
    seen: *std.ArrayList(TreeNode),
    root: Stat,
    dir_buf: []align(8) u8,
) (Error || Allocator.Error)!void {
    var entries = try listBorrowed(gpa, src_fd, dir_buf);
    defer freeListed(gpa, &entries);
    for (entries.items) |e| {
        const t = try entryType(src_fd, .{ .name = e.name, .type = e.type, .ino = e.ino });
        switch (t) {
            DT.REG => {
                const opened = try openRegular(src_fd, e.name, false);
                defer sys.close(opened.fd);
                try copyRegularInto(opened.fd, opened.stat, dst_fd, e.name, policy);
            },
            DT.DIR => {
                const sdir = try openDir(src_fd, e.name, false);
                defer sys.close(sdir);
                const st = try fstat(sdir);
                if (st.mount_root or !st.sameMount(root)) return error.CrossDevice;
                for (seen.items) |prev| {
                    if (prev.dev == st.dev and prev.ino == st.ino) return error.CrossDevice;
                }
                if (seen.items.len >= max_tree_depth) return error.CrossDevice;
                try seen.append(gpa, .{ .dev = st.dev, .ino = st.ino });
                defer _ = seen.pop();
                var zbuf: [sys.path_max:0]u8 = undefined;
                _ = try sys.call(linux.mkdirat, .{ dst_fd, (try sys.z(&zbuf, e.name)).ptr, @as(linux.mode_t, 0o700) });
                const ddir = try openDir(dst_fd, e.name, false);
                var dopen = true;
                errdefer if (dopen) {
                    // The error being returned keeps its errno.
                    const saved = sys.last_errno;
                    defer sys.last_errno = saved;
                    _ = publish_ops.close(ddir);
                };
                try copyTreeWalk(gpa, sdir, ddir, policy, seen, root, dir_buf);
                try setModeOwnerAndAcl(sdir, st, ddir, policy);
                try sys.fsync(ddir);
                dopen = false;
                try closeBeforePublish(ddir);
            },
            DT.LNK => try copyLinkAt(src_fd, e.name, dst_fd, e.name),
            else => return error.NotRegularFile,
        }
    }
    try sys.fsync(dst_fd);
}

fn moveAcrossCopy(gpa: Allocator, src_dir: fd_t, src_name: []const u8, dst_dir: fd_t, dst_name: []const u8, opts: MoveAcrossOptions, faults: MoveFaults) (Error || Allocator.Error)!void {
    const src = try statAt(src_dir, src_name, false);
    var tmp_buf: [sys.path_max]u8 = undefined;
    const tmp = try tmpName(dst_name, &tmp_buf);
    var published = false;
    errdefer if (!published) {
        // The error being returned keeps its errno.
        const saved = sys.last_errno;
        defer sys.last_errno = saved;
        if (src.isDir()) {
            deleteTree(gpa, dst_dir, tmp) catch {};
        } else {
            sys.unlinkat(dst_dir, tmp, 0) catch {};
        }
    };

    if (src.isReg()) {
        const opened = try openRegular(src_dir, src_name, false);
        defer sys.close(opened.fd);
        try copyRegularInto(opened.fd, opened.stat, dst_dir, tmp, opts.policy);
    } else if (src.isDir()) {
        var zbuf: [sys.path_max:0]u8 = undefined;
        _ = try sys.call(linux.mkdirat, .{ dst_dir, (try sys.z(&zbuf, tmp)).ptr, @as(linux.mode_t, 0o700) });
        const sdir = try openDir(src_dir, src_name, false);
        defer sys.close(sdir);
        const ddir = try openDir(dst_dir, tmp, false);
        var dopen = true;
        errdefer if (dopen) {
            // The error being returned keeps its errno.
            const saved = sys.last_errno;
            defer sys.last_errno = saved;
            _ = publish_ops.close(ddir);
        };
        try copyTreeContents(gpa, sdir, ddir, opts.policy);
        try setModeOwnerAndAcl(sdir, src, ddir, opts.policy);
        try sys.fsync(ddir);
        dopen = false;
        try closeBeforePublish(ddir);
    } else if (src.isLink()) {
        try copyLinkAt(src_dir, src_name, dst_dir, tmp);
    } else {
        return error.NotRegularFile;
    }

    try moveFaultsStep(faults, "move.publish");
    try moveRename(faults, dst_dir, tmp, dst_dir, dst_name);
    published = true;
    try moveFsyncNameParent(faults, dst_dir, dst_name);
    try moveFaultsStep(faults, "move.remove-source");
    if (src.isDir()) {
        try deleteTree(gpa, src_dir, src_name);
    } else {
        try sys.unlinkat(src_dir, src_name, 0);
    }
    try moveFsyncNameParent(faults, src_dir, src_name);
}

fn moveAcrossInternal(gpa: Allocator, src_dir: fd_t, src_name: []const u8, dst_dir: fd_t, dst_name: []const u8, opts: MoveAcrossOptions, faults: MoveFaults) (Error || Allocator.Error)!void {
    try moveFaultsStep(faults, "move.rename");
    if (!faults.force_cross_device_rename) {
        if (moveRename(faults, src_dir, src_name, dst_dir, dst_name)) |_| {
            try moveFsyncNameParent(faults, dst_dir, dst_name);
            if (!sameNameParent(src_dir, src_name, dst_dir, dst_name)) try moveFsyncNameParent(faults, src_dir, src_name);
            return;
        } else |err| switch (err) {
            error.CrossDevice => {},
            else => return err,
        }
    }
    try moveAcrossCopy(gpa, src_dir, src_name, dst_dir, dst_name, opts, faults);
}

/// Move `src_dir/src_name` to `dst_dir/dst_name`. On one file system this is
/// a rename; on `error.CrossDevice` it copies to a destination-side temporary
/// path, syncs and closes each copied regular file and each copied
/// directory, then atomically publishes with rename and removes the source.
/// A copy gets the source's owner and group when this process may set them,
/// and the source's mode. Where it may not, the copy belongs to this process
/// and loses the set-user-ID bit, and the set-group-ID bit when the group
/// differs too, as `setIdSafeMode` describes.
/// A failed close before that rename is returned with `sys.last_errno` set,
/// the destination name is left as it was, and the temporary path is
/// removed. The parent directory is synced and closed after the rename. A
/// failed close there is returned and the published name is left as the
/// rename made it. Each of these descriptors is closed once. A close that
/// EINTR interrupts is not retried and is not an error, as `sys.result`
/// treats EINTR. The close is replaceable through `publish_ops`.
pub fn moveAcross(gpa: Allocator, src_dir: fd_t, src_name: []const u8, dst_dir: fd_t, dst_name: []const u8, opts: MoveAcrossOptions) (Error || Allocator.Error)!void {
    return moveAcrossInternal(gpa, src_dir, src_name, dst_dir, dst_name, opts, .{});
}

/// Replace the contents of the regular file `dir/name` atomically. The new
/// file keeps the old one's owner (when this process may set it), mode
/// (less the set-id bits `setIdSafeMode` drops when the owner or group
/// could not be kept) and access ACL, in the most native of the `acl_attributes` forms the old one
/// has. The bytes are written beside the old file, synced and closed, then
/// renamed over it. A failed write, fchmod, fsync or close is returned with
/// `sys.last_errno` set to its errno; the name is left as it was and the
/// temporary file is removed. A write lost on NFS may be reported only by
/// the close. The temporary descriptor is closed once on every path. A close
/// that EINTR interrupts is not retried, as Linux has freed the descriptor,
/// and is not an error, as `sys.result` treats EINTR. The close is
/// replaceable through `publish_ops`.
pub fn replaceContents(gpa: Allocator, dir: fd_t, name: []const u8, bytes: []const u8) (Error || Allocator.Error)!void {
    const old = try openRegular(dir, name, false);
    defer sys.close(old.fd);
    _ = gpa;
    var tmp_buf: [sys.path_max]u8 = undefined;
    const tmp = try tmpName(name, &tmp_buf);
    const fd = try sys.openat(dir, tmp, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .EXCL = true,
        .NOFOLLOW = true,
    }, 0o600);
    var open = true;
    var done = false;
    defer {
        if (open) _ = publish_ops.close(fd);
        if (!done) {
            // The error being returned keeps its errno.
            const saved = sys.last_errno;
            defer sys.last_errno = saved;
            sys.unlinkat(dir, tmp, 0) catch {};
        }
    }
    try sys.writeAll(fd, bytes);
    const st = try fstat(fd);
    if (st.uid != old.stat.uid or st.gid != old.stat.gid) {
        sys.fchown(fd, old.stat.uid, old.stat.gid) catch |err| switch (err) {
            error.AccessDenied => {},
            else => return err,
        };
    }
    try fchmodFrom(fd, old.stat);
    try copyAcls(Xattrs, old.fd, fd);
    try sys.fsync(fd);
    open = false;
    try closeBeforePublish(fd);
    try sys.renameat(dir, tmp, dir, name);
    done = true;
}

/// Eight random characters from `a-z`, `0-9` and `_`, the alphabet of
/// Python's `tempfile`.
fn randomName() Error![8]u8 {
    const alphabet = "abcdefghijklmnopqrstuvwxyz0123456789_";
    var rnd: [8]u8 = undefined;
    // A name from bytes getrandom did not fill would not be random.
    const got = try sys.call(linux.getrandom, .{ &rnd, rnd.len, 0 });
    if (got != rnd.len) return error.Unexpected;
    for (&rnd) |*b| b.* = alphabet[b.* % alphabet.len];
    return rnd;
}

/// Create a private 0700 directory `{dir}/{prefix}XXXXXXXX` with a random
/// suffix, retrying on `error.Exists`, and return its path allocated from
/// `gpa`. The caller owns the returned slice.
pub fn mkdtemp(gpa: Allocator, dir: []const u8, prefix: []const u8) (Error || Allocator.Error)![]u8 {
    var why: atomic.Why = .{};
    defer why.deinit(gpa);
    return mkdtempReport(gpa, dir, prefix, &why);
}

/// mkdtemp that names the directory it failed in: on failure `why` holds
/// the OSError text Python gives, `pytext.osError` of the path. When the
/// failure is the create itself, the path is the directory joined with the
/// name it tried, random part included, in one repr as Python writes it.
pub fn mkdtempReport(gpa: Allocator, dir: []const u8, prefix: []const u8, why: *atomic.Why) (Error || Allocator.Error)![]u8 {
    return mkdtempReportInner(gpa, dir, prefix, why) catch |err| {
        if (why.msg.len == 0) reportMkError(gpa, why, err, dir, null);
        return err;
    };
}

fn reportMkError(gpa: Allocator, why: *atomic.Why, err: anyerror, dir: []const u8, name: ?[]const u8) void {
    why.deinit(gpa);
    const path = if (name) |n| std.fs.path.join(gpa, &.{ dir, n }) catch return else dir;
    defer if (name != null) gpa.free(path);
    why.msg = pytext.osError(gpa, err, path) catch return;
}

fn mkdtempReportInner(gpa: Allocator, dir: []const u8, prefix: []const u8, why: *atomic.Why) (Error || Allocator.Error)![]u8 {
    var tries: usize = 0;
    while (tries < 100) : (tries += 1) {
        const rnd = try randomName();
        const name = try std.fmt.allocPrint(gpa, "{s}{s}", .{ prefix, rnd });
        defer gpa.free(name);
        const path = try std.fs.path.join(gpa, &.{ dir, name });
        errdefer gpa.free(path);
        var zb: [sys.path_max:0]u8 = undefined;
        const z = try sys.z(&zb, path);
        _ = sys.call(linux.mkdirat, .{ cwd, z.ptr, @as(linux.mode_t, 0o700) }) catch |err| switch (err) {
            error.Exists => {
                gpa.free(path);
                continue;
            },
            else => {
                reportMkError(gpa, why, err, dir, name);
                return err;
            },
        };
        return path;
    }
    return error.Exists;
}

test "selfExe names this program as a readable regular file" {
    var out: [sys.path_max]u8 = undefined;
    const got = selfExe(&out) orelse return error.TestUnexpectedResult;
    const st = try statAt(cwd, got, true);
    try std.testing.expect(st.isReg());
}

/// Fail unless `msg` is `pytext.osError` of `err` and the path a create
/// tried, `dir` joined with `prefix` and eight characters of the random
/// alphabet. Those characters need no escape and do not change the quote
/// repr picks, so they are the eight bytes before the closing quote.
fn expectTriedPath(gpa: Allocator, msg: []const u8, err: anyerror, dir: []const u8, prefix: []const u8) !void {
    try std.testing.expect(msg.len > 9);
    const rnd = msg[msg.len - 9 .. msg.len - 1];
    for (rnd) |b| try std.testing.expect(std.ascii.isLower(b) or std.ascii.isDigit(b) or b == '_');
    const name = try std.mem.concat(gpa, u8, &.{ prefix, rnd });
    defer gpa.free(name);
    const tried = try std.fs.path.join(gpa, &.{ dir, name });
    defer gpa.free(tried);
    const want = try pytext.osError(gpa, err, tried);
    defer gpa.free(want);
    try std.testing.expectEqualStrings(want, msg);
}

test "mkdtempReport names the path a failed create tried" {
    const gpa = std.testing.allocator;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const here = try realpath(cwd, ".", &cwd_buf);
    var pb: [sys.path_max]u8 = undefined;
    const base = try std.mem.print(&pb, "{s}/.zig-cache/zig-common-mkdtemp-report-{d}", .{ here, linux.getpid() });
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(cwd, (try sys.z(&zb, base)).ptr, 0o700);
    defer sys.unlinkat(cwd, sys.z(&zb, base) catch "", linux.AT.REMOVEDIR) catch {};

    var why: atomic.Why = .{};
    defer why.deinit(gpa);
    // a missing directory: the whole path the create tried is in one repr
    const missing = try std.fmt.allocPrint(gpa, "{s}/missing", .{base});
    defer gpa.free(missing);
    try std.testing.expectError(error.NotFound, mkdtempReport(gpa, missing, "pre-", &why));
    try expectTriedPath(gpa, why.msg, error.NotFound, missing, "pre-");

    // a quote in the directory makes repr pick the other quote for all of it
    const quoted = try std.fmt.allocPrint(gpa, "{s}/it's", .{base});
    defer gpa.free(quoted);
    try std.testing.expectError(error.NotFound, mkdtempReport(gpa, quoted, "pre-", &why));
    try std.testing.expect(std.mem.endsWith(u8, why.msg, "\""));
    try expectTriedPath(gpa, why.msg, error.NotFound, quoted, "pre-");

    // a file in the parent's place: ENOTDIR's errno text, the same path
    const blocker = try std.fmt.allocPrint(gpa, "{s}/blocker", .{base});
    defer gpa.free(blocker);
    const fd = try sys.openat(cwd, blocker, .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
    sys.writeAll(fd, "x") catch {};
    sys.close(fd);
    var zb2: [sys.path_max:0]u8 = undefined;
    defer sys.unlinkat(cwd, sys.z(&zb2, blocker) catch "", 0) catch {};
    const under = try std.fmt.allocPrint(gpa, "{s}/blocker/sub", .{base});
    defer gpa.free(under);
    try std.testing.expectError(error.NotDir, mkdtempReport(gpa, under, "pre-", &why));
    try expectTriedPath(gpa, why.msg, error.NotDir, under, "pre-");
}

test "mkdtemp creates private 0700 directories with distinct names" {
    const gpa = std.testing.allocator;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const here = try realpath(cwd, ".", &cwd_buf);
    var pb: [sys.path_max]u8 = undefined;
    const base = try std.fmt.bufPrint(&pb, "{s}/.zig-cache/zig-common-mkdtemp-{d}", .{ here, linux.getpid() });
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(cwd, (try sys.z(&zb, base)).ptr, 0o700);
    defer deleteTree(gpa, cwd, base) catch {};

    const a = try mkdtemp(gpa, base, "pre-");
    defer gpa.free(a);
    const b_base = try std.fmt.allocPrint(gpa, "{s}/", .{base});
    defer gpa.free(b_base);
    const b = try mkdtemp(gpa, b_base, "pre-");
    defer gpa.free(b);

    try std.testing.expect(!std.mem.eql(u8, a, b));
    const expected_prefix = try std.fmt.allocPrint(gpa, "{s}/pre-", .{base});
    defer gpa.free(expected_prefix);
    try std.testing.expect(std.mem.startsWith(u8, a, expected_prefix));
    try std.testing.expectEqual(expected_prefix.len + 8, a.len);
    try std.testing.expect(std.mem.startsWith(u8, b, expected_prefix));
    try std.testing.expectEqual(expected_prefix.len + 8, b.len);

    const st = try statAt(cwd, a, false);
    try std.testing.expect(st.isDir());
    try std.testing.expectEqual(@as(u32, 0), st.perm() & 0o077);

    const missing = try std.fmt.allocPrint(gpa, "{s}/missing", .{base});
    defer gpa.free(missing);
    try std.testing.expectError(error.NotFound, mkdtemp(gpa, missing, "pre-"));
}

/// A file `mkstemp` made.
pub const TempFile = struct {
    /// Open for reading and writing, close-on-exec.
    fd: fd_t,
    /// The path, allocated from the `gpa` given to `mkstemp`.
    path: []u8,
};

/// `tempfile.mkstemp(prefix=prefix, dir=dir)`: a new file
/// `{dir}/{prefix}XXXXXXXX` with a random suffix, mode 0600, opened for
/// reading and writing without following a link. Like Python, it makes
/// `dir` absolute with `absPath` first, so the path is absolute for a
/// relative `dir` too. Python tries 10000 names and goes on only after a
/// name that exists. When the open fails with another error, `failed`
/// receives the path that was refused, for the caller to format with
/// `pytext.osError`, as Python's error names it. It is null when no name
/// was tried or when every name existed.
pub fn mkstemp(gpa: Allocator, dir: []const u8, prefix: []const u8, failed: *?[]u8) (Error || Allocator.Error)!TempFile {
    failed.* = null;
    const abs = try absPath(gpa, dir);
    defer gpa.free(abs);
    var tries: usize = 0;
    while (tries < 10000) : (tries += 1) {
        const rnd = try randomName();
        const name = try std.fmt.allocPrint(gpa, "{s}{s}", .{ prefix, rnd });
        defer gpa.free(name);
        const path = try std.fs.path.join(gpa, &.{ abs, name });
        const fd = sys.openat(cwd, path, .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o600) catch |err| switch (err) {
            error.Exists => {
                gpa.free(path);
                continue;
            },
            else => {
                failed.* = path;
                return err;
            },
        };
        return .{ .fd = fd, .path = path };
    }
    return error.Exists;
}

test "mkstemp makes a private file and names the path it was refused" {
    const gpa = std.testing.allocator;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const here = try realpath(cwd, ".", &cwd_buf);
    var pb: [sys.path_max]u8 = undefined;
    const base = try std.fmt.bufPrint(&pb, "{s}/.zig-cache/zig-common-mkstemp-{d}", .{ here, linux.getpid() });
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(cwd, (try sys.z(&zb, base)).ptr, 0o700);
    defer deleteTree(gpa, cwd, base) catch {};

    var failed: ?[]u8 = null;
    const made = try mkstemp(gpa, base, "pre-", &failed);
    defer gpa.free(made.path);
    defer sys.close(made.fd);
    try std.testing.expect(failed == null);
    const expected_prefix = try std.fmt.allocPrint(gpa, "{s}/pre-", .{base});
    defer gpa.free(expected_prefix);
    try std.testing.expect(std.mem.startsWith(u8, made.path, expected_prefix));
    try std.testing.expectEqual(expected_prefix.len + 8, made.path.len);
    const st = try fstat(made.fd);
    try std.testing.expect(st.isReg());
    try std.testing.expectEqual(@as(u32, 0o600), st.perm());
    try sys.writeAll(made.fd, "x");

    const missing = try std.fmt.allocPrint(gpa, "{s}/missing", .{base});
    defer gpa.free(missing);
    try std.testing.expectError(error.NotFound, mkstemp(gpa, missing, "pre-", &failed));
    defer if (failed) |p| gpa.free(p);
    const path = failed orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.startsWith(u8, path, missing));
    try std.testing.expectEqual(missing.len + "/pre-".len + 8, path.len);
}

test "mkstemp makes a relative directory absolute as Python does" {
    const gpa = std.testing.allocator;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const here = try realpath(cwd, ".", &cwd_buf);
    var rb: [sys.path_max]u8 = undefined;
    const rel = try std.fmt.bufPrint(&rb, ".zig-cache/zig-common-mkstemp-rel-{d}", .{linux.getpid()});
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(cwd, (try sys.z(&zb, rel)).ptr, 0o700);
    defer deleteTree(gpa, cwd, rel) catch {};
    const abs = try std.fs.path.join(gpa, &.{ here, rel });
    defer gpa.free(abs);

    var failed: ?[]u8 = null;
    const dotted = try std.fmt.allocPrint(gpa, "./{s}/../{s}", .{ rel, std.fs.path.basename(rel) });
    defer gpa.free(dotted);
    const made = try mkstemp(gpa, dotted, "pre-", &failed);
    defer gpa.free(made.path);
    defer sys.close(made.fd);
    const expected_prefix = try std.fmt.allocPrint(gpa, "{s}/pre-", .{abs});
    defer gpa.free(expected_prefix);
    try std.testing.expect(std.mem.startsWith(u8, made.path, expected_prefix));
    try std.testing.expectEqual(expected_prefix.len + 8, made.path.len);

    const missing = try std.fmt.allocPrint(gpa, "{s}/missing", .{rel});
    defer gpa.free(missing);
    try std.testing.expectError(error.NotFound, mkstemp(gpa, missing, "pre-", &failed));
    defer if (failed) |p| gpa.free(p);
    const refused = failed orelse return error.TestUnexpectedResult;
    const missing_prefix = try std.fmt.allocPrint(gpa, "{s}/missing/pre-", .{abs});
    defer gpa.free(missing_prefix);
    try std.testing.expect(std.mem.startsWith(u8, refused, missing_prefix));
    try std.testing.expectEqual(missing_prefix.len + 8, refused.len);
}

/// The directories `tempfile.gettempdir` tries, in its order: the values of
/// TMPDIR, TEMP and TMP that are set and not empty, then `/tmp`,
/// `/var/tmp` and `/usr/tmp`, then the working directory, or "." when that
/// cannot be read. `env` is anything with `get(name) ?[]const u8`, such as
/// `Env` or a string map. The strings are as given, not made absolute. The
/// last one, the working directory, is a copy allocated from `gpa`;
/// `freeTempDirCandidates` frees it with the list.
pub fn tempDirCandidates(gpa: Allocator, env: anytype) Allocator.Error![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(gpa);
    for ([_][]const u8{ "TMPDIR", "TEMP", "TMP" }) |name| {
        const v = env.get(name) orelse continue;
        if (v.len > 0) try list.append(gpa, v);
    }
    try list.appendSlice(gpa, &.{ "/tmp", "/var/tmp", "/usr/tmp" });
    var buf: [sys.path_max]u8 = undefined;
    const here = try gpa.dupe(u8, getcwd(&buf) catch ".");
    errdefer gpa.free(here);
    try list.append(gpa, here);
    return list.toOwnedSlice(gpa);
}

/// Free a list `tempDirCandidates` returned, with the copy at its end.
pub fn freeTempDirCandidates(gpa: Allocator, candidates: []const []const u8) void {
    gpa.free(candidates[candidates.len - 1]);
    gpa.free(candidates);
}

/// `os.getcwd()`: the working directory as the kernel names it, which is an
/// error when the directory has been removed.
fn getcwd(buf: *[sys.path_max]u8) Error![]const u8 {
    const n = try sys.call(linux.getcwd, .{ buf, buf.len });
    return buf[0..n -| 1];
}

fn realTempProbeClose(fd: fd_t) usize {
    return linux.close(fd);
}

/// The close of the probe file `tempDirUsable` writes before a directory
/// can be chosen. Replaceable in the same builds as `publish_ops`; a
/// constant real close in any other build. A close that EINTR interrupts
/// is not retried.
const TempProbeOps = struct {
    close: *const fn (fd: fd_t) usize = realTempProbeClose,
};

var test_temp_probe_ops: TempProbeOps = .{};
const real_temp_probe_ops: TempProbeOps = .{};
/// The close in use. A replaceable build may assign through it
/// (`temp_probe_ops.* = ...`); any other build points it at a constant
/// real close.
pub const temp_probe_ops = if (atomic.replaceable) &test_temp_probe_ops else &real_temp_probe_ops;

/// `tempfile._get_default_tempdir`'s probe of one directory: a new file with
/// a random name, `blat` written to it, closed and removed. Python tries
/// 100 names, goes on only after a name that exists, and gives up on the
/// directory at any other error. A short write is not an error there.
/// The probe is closed once. A failed close gives up on the directory, the
/// same way Python's `os.close` does: a write lost on NFS may be reported
/// only by the close, and that directory is not chosen. The probe file is
/// still removed. A close that EINTR interrupts is not retried and is not
/// an error, as `sys.result` treats EINTR. The close goes through
/// `temp_probe_ops`. A cleanup close after an earlier error ignores its
/// result so that error keeps its errno.
fn tempDirUsable(gpa: Allocator, dir: []const u8) bool {
    var tries: usize = 0;
    while (tries < 100) : (tries += 1) {
        const rnd = randomName() catch return false;
        const path = std.fs.path.join(gpa, &.{ dir, &rnd }) catch return false;
        defer gpa.free(path);
        const fd = sys.openat(cwd, path, .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o600) catch |err| switch (err) {
            error.Exists => continue,
            else => return false,
        };
        var open = true;
        defer if (open) {
            // The error being returned keeps its errno.
            const saved = sys.last_errno;
            defer sys.last_errno = saved;
            _ = temp_probe_ops.close(fd);
        };
        const wrote = if (sys.call(linux.write, .{ fd, "blat", 4 })) |_| true else |_| false;
        if (!wrote) {
            open = false;
            // The error being returned keeps its errno.
            const saved = sys.last_errno;
            defer sys.last_errno = saved;
            _ = temp_probe_ops.close(fd);
            sys.unlinkat(cwd, path, 0) catch return false;
            return false;
        }
        // Once. A later failure must not close again.
        open = false;
        if (sys.result(temp_probe_ops.close(fd))) |_| {} else |_| {
            // The close error keeps its errno across the removal.
            const saved = sys.last_errno;
            defer sys.last_errno = saved;
            sys.unlinkat(cwd, path, 0) catch {};
            return false;
        }
        sys.unlinkat(cwd, path, 0) catch return false;
        return true;
    }
    return false;
}

/// The directory `_get_default_tempdir` probes for `candidate`, as a copy
/// allocated from `gpa`: "." as it is, any other value made absolute and
/// normalized like `os.path.abspath`. A relative value needs `os.getcwd()`,
/// and Python lets its error out of gettempdir.
fn tempDirPath(gpa: Allocator, candidate: []const u8) (Error || Allocator.Error)![]u8 {
    if (std.mem.eql(u8, candidate, ".")) return gpa.dupe(u8, candidate);
    if (candidate[0] == '/') return normPath(gpa, candidate);
    var buf: [sys.path_max]u8 = undefined;
    const here = try getcwd(&buf);
    const joined = try joinRelative(gpa, here, candidate);
    defer gpa.free(joined);
    return normPath(gpa, joined);
}

/// `tempfile.gettempdir`: the first of `tempDirCandidates` that takes the
/// probe file, made absolute and normalized like `os.path.abspath`. A
/// directory whose probe close fails did not take it. Python keeps the
/// answer for the life of the process, and so does `path` here: a later
/// call returns it without looking at the environment or the directory
/// again. A failure is not kept; each call tries again.
///
/// `path` and `message` are allocated from the `gpa` given to `get` and
/// owned by the `TempDir`; `deinit` frees them. Nothing else a call
/// allocates outlives it.
pub const TempDir = struct {
    /// The directory once one has been found.
    path: ?[]const u8 = null,
    /// After `error.NoTempDir`, `str()` of the FileNotFoundError Python
    /// raises, "[Errno 2] No usable temporary directory found in [...]",
    /// with the candidates as repr writes them, or "[Errno 2] No such file
    /// or directory" when a relative value needed a working directory that
    /// was removed. Each failed call replaces it.
    message: []const u8 = "",

    /// Free `path` and `message` and reset `td`.
    pub fn deinit(td: *TempDir, gpa: Allocator) void {
        if (td.path) |p| gpa.free(p);
        if (td.message.len > 0) gpa.free(td.message);
        td.* = .{};
    }

    /// The directory, from the cache or by trying the candidates.
    pub fn get(td: *TempDir, gpa: Allocator, env: anytype) error{ NoTempDir, OutOfMemory }![]const u8 {
        if (td.path) |p| return p;
        const candidates = try tempDirCandidates(gpa, env);
        defer freeTempDirCandidates(gpa, candidates);
        for (candidates) |candidate| {
            const dir = tempDirPath(gpa, candidate) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => |e| {
                    td.setMessage(gpa, try gpa.dupe(u8, sys.describe(e)));
                    return error.NoTempDir;
                },
            };
            if (tempDirUsable(gpa, dir)) {
                td.path = dir;
                return dir;
            }
            gpa.free(dir);
        }
        td.setMessage(gpa, try noTempDirMessage(gpa, candidates));
        return error.NoTempDir;
    }

    fn setMessage(td: *TempDir, gpa: Allocator, message: []const u8) void {
        if (td.message.len > 0) gpa.free(td.message);
        td.message = message;
    }
};

fn noTempDirMessage(gpa: Allocator, candidates: []const []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "[Errno 2] No usable temporary directory found in [");
    for (candidates, 0..) |c, i| {
        if (i > 0) try out.appendSlice(gpa, ", ");
        try pytext.reprStr(&out, gpa, c);
    }
    try out.append(gpa, ']');
    return out.toOwnedSlice(gpa);
}

test "tempDirCandidates follows tempfile's order and skips empty values" {
    const gpa = std.testing.allocator;
    var env: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer env.deinit(gpa);
    try env.put(gpa, "TMP", "/m");
    try env.put(gpa, "TMPDIR", "rel/./dir/");
    try env.put(gpa, "TEMP", "");
    const got = try tempDirCandidates(gpa, env);
    defer freeTempDirCandidates(gpa, got);
    var buf: [sys.path_max]u8 = undefined;
    const here = try realpath(cwd, ".", &buf);
    const want = [_][]const u8{ "rel/./dir/", "/m", "/tmp", "/var/tmp", "/usr/tmp", here };
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try std.testing.expectEqualStrings(w, g);
    const bare = try tempDirCandidates(gpa, std.StringHashMapUnmanaged([]const u8).empty);
    defer freeTempDirCandidates(gpa, bare);
    try std.testing.expectEqual(@as(usize, 4), bare.len);
}

test "TempDir takes the first usable candidate and keeps it" {
    const gpa = std.testing.allocator;
    var buf: [sys.path_max]u8 = undefined;
    const here = try realpath(cwd, ".", &buf);
    var pb: [sys.path_max]u8 = undefined;
    const base = try std.fmt.bufPrint(&pb, "{s}/.zig-cache/zig-common-tempdir-{d}", .{ here, linux.getpid() });
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(cwd, (try sys.z(&zb, base)).ptr, 0o700);
    defer deleteTree(gpa, cwd, base) catch {};

    var env: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer env.deinit(gpa);
    const unnormalized = try std.fmt.allocPrint(gpa, "{s}/./sub/..//", .{base});
    defer gpa.free(unnormalized);
    try env.put(gpa, "TMPDIR", "/nonexistent-zig-common-dir");
    try env.put(gpa, "TEMP", unnormalized);
    var td: TempDir = .{};
    defer td.deinit(gpa);
    try std.testing.expectEqualStrings(base, try td.get(gpa, env));

    try env.put(gpa, "TEMP", "/nonexistent-zig-common-dir");
    try std.testing.expectEqualStrings(base, try td.get(gpa, env));

    var fresh: TempDir = .{};
    defer fresh.deinit(gpa);
    const system = try fresh.get(gpa, env);
    try std.testing.expect(!std.mem.eql(u8, system, base));
    try std.testing.expect(system[0] == '/');
}

test "TempDir frees what its failed calls allocate" {
    // std.testing.allocator fails the test on a leak, so each candidate
    // that fails, each join of a relative value and each replaced message
    // must be freed, and deinit must free what the TempDir keeps.
    const gpa = std.testing.allocator;
    var env: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer env.deinit(gpa);
    try env.put(gpa, "TMPDIR", "/nonexistent-zig-common-dir/./x/..");
    try env.put(gpa, "TEMP", "relative-zig-common-missing");
    try env.put(gpa, "TMP", "it's");
    var td: TempDir = .{};
    defer td.deinit(gpa);

    {
        // Under a file size limit of 0 with SIGXFSZ ignored, every probe
        // write fails with EFBIG, so every candidate fails, twice over.
        var lim: linux.rlimit = undefined;
        try std.testing.expectEqual(@as(usize, 0), linux.getrlimit(.FSIZE, &lim));
        const ignore: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.IGN }, .mask = linux.sigemptyset(), .flags = 0 };
        var old: linux.Sigaction = undefined;
        _ = linux.sigaction(linux.SIG.XFSZ, &ignore, &old);
        defer _ = linux.sigaction(linux.SIG.XFSZ, &old, null);
        const zero: linux.rlimit = .{ .cur = 0, .max = lim.max };
        try std.testing.expectEqual(@as(usize, 0), linux.setrlimit(.FSIZE, &zero));
        defer _ = linux.setrlimit(.FSIZE, &lim);
        try std.testing.expectError(error.NoTempDir, td.get(gpa, env));
        try std.testing.expectError(error.NoTempDir, td.get(gpa, env));
    }
    try std.testing.expect(td.path == null);
    try std.testing.expect(std.mem.startsWith(u8, td.message, "[Errno 2] No usable temporary directory found in ['/nonexistent-zig-common-dir/./x/..', 'relative-zig-common-missing', \"it's\", '/tmp', "));

    {
        // A relative value under a removed working directory replaces the
        // message with the error of os.getcwd().
        var here_buf: [sys.path_max]u8 = undefined;
        const here = try realpath(cwd, ".", &here_buf);
        var hz: [sys.path_max:0]u8 = undefined;
        const here_z = try sys.z(&hz, here);
        var gb: [sys.path_max]u8 = undefined;
        const gone = try std.fmt.bufPrint(&gb, "{s}/.zig-cache/zig-common-tempdir-gone-{d}", .{ here, linux.getpid() });
        var gz: [sys.path_max:0]u8 = undefined;
        const gone_z = try sys.z(&gz, gone);
        try std.testing.expectEqual(@as(usize, 0), linux.mkdirat(cwd, gone_z.ptr, 0o700));
        try std.testing.expectEqual(@as(usize, 0), linux.chdir(gone_z.ptr));
        defer _ = linux.chdir(here_z.ptr);
        try sys.unlinkat(cwd, gone, linux.AT.REMOVEDIR);
        try std.testing.expectError(error.NoTempDir, td.get(gpa, env));
        try std.testing.expectEqualStrings("[Errno 2] No such file or directory", td.message);
    }

    try env.put(gpa, "TMPDIR", "/tmp/./");
    const dir = try td.get(gpa, env);
    try std.testing.expectEqualStrings("/tmp", dir);
    try std.testing.expectEqual(dir.ptr, (try td.get(gpa, env)).ptr);
}

test "the temporary directory message quotes candidates as repr does" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const msg = try noTempDirMessage(a, &.{ "/tmp", "it's", "a\"b'c\n", "\xff" });
    try std.testing.expectEqualStrings(
        "[Errno 2] No usable temporary directory found in ['/tmp', \"it's\", 'a\"b\\'c\\n', '\\udcff']",
        msg,
    );
}

/// The `d_type` values of a directory entry, as `std.os.linux.DT`:
/// `DT.REG`, `DT.DIR`, `DT.LNK`, `DT.UNKNOWN` and the rest.
pub const DT = linux.DT;

/// One entry of a directory, as `DirIter.next` returns it.
pub const Entry = struct {
    /// Points into the iterator's buffer: valid until the next call to
    /// `DirIter.next`.
    name: []const u8,
    /// A `DT` value; `DT.UNKNOWN` when the file system does not say, which
    /// `entryType` resolves.
    type: u8,
    /// Inode number (`d_ino`) from `getdents64` (0 if unset). Callers can sort
    /// entries by `ino` before `stat`/`open`/`unlink` for ext4/XFS/Lustre
    /// inode-order locality.
    ino: u64 = 0,
};

/// The offset `linux.lseek` would return. A 32-bit syscall register cannot
/// hold `off_t`, so those targets use `linux.llseek` and take the offset
/// from its result. Callers discard a failed status, or compare the offset,
/// as they did with `linux.lseek`.
pub fn lseek(fd: fd_t, offset: linux.off_t, whence: u32) u64 {
    if (@sizeOf(linux.syscall_arg_t) < 8) {
        var result: linux.off_t = undefined;
        const rc = linux.llseek(fd, offset, &result, whence);
        const e = linux.errno(rc);
        // llseek's status is a u32. Zero-extending it makes linux.errno,
        // which uses the width of its argument, report SUCCESS. Return the
        // same -errno bits linux.lseek returns in a u64.
        if (e != .SUCCESS) return @bitCast(@as(i64, -@as(isize, @backingInt(e))));
        return @bitCast(result);
    }
    return linux.lseek(fd, offset, whence);
}

/// Seek `fd` to `offset` relative to `whence`, portable across 32-bit and
/// 64-bit Linux, mapping kernel errors to `sys.Error`.
pub fn seek(fd: fd_t, offset: linux.off_t, whence: u32) sys.Error!u64 {
    while (true) {
        const rc = lseek(fd, offset, whence);
        const e = linux.errno(rc);
        if (e == .SUCCESS) return rc;
        if (e == .INTR) continue;
        return sys.failErrno(e);
    }
}

test "lseek reports BADF on a bad descriptor and INVAL on a bad whence" {
    const bad = lseek(-1, 0, linux.SEEK.SET);
    try std.testing.expectEqual(linux.E.BADF, linux.errno(bad));
    const d = try openDir(cwd, "/", false);
    defer sys.close(d);
    const inv = lseek(d, 0, 99);
    try std.testing.expectEqual(linux.E.INVAL, linux.errno(inv));
}

/// One getdents64 record inside a filled buffer.
pub const Dirent = struct {
    /// Bytes before the first NUL. The slice points into the buffer
    /// passed to `direntAt`.
    name: []const u8,
    /// The record's type byte, as `DT`.
    type: u8,
    /// Index of the following record, `off + reclen`.
    next: usize,
    /// Inode number (`d_ino`) from `linux.dirent64`.
    ino: u64 = 0,
};

/// The record at `off` in the first `n` bytes of `buf`.
/// The name runs from the name field to the first NUL and stays inside
/// the record. A malformed record is `error.Unexpected`: `n` past the
/// allocation, `off` past the filled bytes, a header that does not fit,
/// a zero length, a length with no byte past the header, a length past
/// the filled bytes, or a name with no NUL inside the record.
pub fn direntAt(buf: []const u8, off: usize, n: usize) Error!Dirent {
    const name_at = @offsetOf(linux.dirent64, "name");
    if (n > buf.len) return error.Unexpected;
    if (off > n) return error.Unexpected;
    if (n - off < name_at) return error.Unexpected;
    const ent: *align(1) const linux.dirent64 = @ptrCast(buf[off..].ptr);
    const reclen: usize = ent.reclen;
    if (reclen == 0) return error.Unexpected;
    if (reclen > n - off) return error.Unexpected;
    // `reclen < name_at + 1`. A zero length returned above, so this
    // subtraction does not wrap.
    if (reclen - 1 < name_at) return error.Unexpected;
    const bytes = buf[off + name_at .. off + reclen];
    const nul = std.mem.findScalar(u8, bytes, 0) orelse return error.Unexpected;
    return .{
        .name = bytes[0..nul],
        .type = ent.type,
        .next = off + reclen,
        .ino = ent.ino,
    };
}

fn direntNameOk(name: []const u8) bool {
    if (name.len == 0 or name.len > 255) return false;
    return std.mem.indexOfScalar(u8, name, '/') == null;
}

const dir_iter_buf_len: usize = 64 * 1024;

/// Directory entries, without "." and "..", in the order the file system
/// returns them.
pub const DirIter = struct {
    fd: fd_t,
    buf: []align(8) u8,
    pos: usize = 0,
    end: usize = 0,
    owned: bool = true,

    /// Iterate `fd` from its first entry, whatever an earlier iteration
    /// of the same descriptor left its offset at.
    pub fn init(gpa: Allocator, fd: fd_t) Allocator.Error!DirIter {
        return initWithBufSize(gpa, fd, dir_iter_buf_len);
    }

    /// Iterate `fd` with a custom-sized heap buffer (e.g. 128 KiB on GPFS/Lustre).
    pub fn initWithBufSize(gpa: Allocator, fd: fd_t, size: usize) Allocator.Error!DirIter {
        _ = lseek(fd, 0, linux.SEEK.SET);
        return .{ .fd = fd, .buf = try gpa.alignedAlloc(u8, .@"8", @max(size, 4096)), .owned = true };
    }

    /// Iterate `fd` using a caller-owned reusable `getdents64` buffer, avoiding
    /// per-directory `mmap`/`munmap` allocations across deep tree walks.
    pub fn initBorrowed(fd: fd_t, buf: []align(8) u8) DirIter {
        _ = lseek(fd, 0, linux.SEEK.SET);
        return .{ .fd = fd, .buf = buf, .owned = false };
    }

    /// Free the buffer if `init` / `initWithBufSize` allocated it. No-op for
    /// `initBorrowed`. The descriptor stays open; the caller closes it.
    pub fn deinit(it: *DirIter, gpa: Allocator) void {
        if (it.owned) gpa.free(it.buf);
    }

    /// The next entry, or null after the last one.
    /// A malformed record is `error.Unexpected`. The kernel has already
    /// advanced the directory offset. A null return on a bad record would
    /// let the tree copy publish a partial tree. If a file or subdirectory
    /// remained, `deleteTree` would return an error, not success.
    /// `copyTreeContents` and `removeTree` call this with `try`, so the
    /// tree copy and `deleteTree` return `error.Unexpected` instead.
    pub fn next(it: *DirIter) Error!?Entry {
        while (true) {
            if (it.pos >= it.end) {
                it.end = try sys.call(linux.getdents64, .{ it.fd, it.buf.ptr, @as(c_uint, @intCast(it.buf.len)) });
                it.pos = 0;
                if (it.end == 0) return null;
            }
            const rec = try direntAt(it.buf, it.pos, it.end);
            it.pos = rec.next;
            if (!direntNameOk(rec.name)) return error.Unexpected;
            if (std.mem.eql(u8, rec.name, ".") or std.mem.eql(u8, rec.name, "..")) continue;
            return .{ .name = rec.name, .type = rec.type, .ino = rec.ino };
        }
    }
};

/// The type of an entry, from the directory when it says, else from lstat.
pub fn entryType(dir: fd_t, e: Entry) Error!u8 {
    if (e.type != DT.UNKNOWN) return e.type;
    const st = try statAt(dir, e.name, false);
    return switch (st.mode & S.IFMT) {
        S.IFDIR => DT.DIR,
        S.IFREG => DT.REG,
        S.IFLNK => DT.LNK,
        else => DT.UNKNOWN,
    };
}

/// rm -rf of `dir/name`. Symbolic links are removed, never followed. An
/// empty directory is removed without opening it, so a mode that denies
/// search does not leave it behind. On `error.AccessDenied`, the mode
/// is set to `0o700` and the removal is tried once more, as
/// `tempfile.TemporaryDirectory` does. Stops at the first error after
/// that try.
pub fn deleteTree(gpa: Allocator, dir: fd_t, name: []const u8) (Error || Allocator.Error)!void {
    var dir_buf: ?[]align(8) u8 = null;
    defer if (dir_buf) |buf| gpa.free(buf);
    return removeTree(gpa, dir, name, false, &dir_buf);
}

/// `retried` is set for the one repeat after a directory mode was widened.
fn removeTree(gpa: Allocator, dir: fd_t, name: []const u8, retried: bool, dir_buf: *?[]align(8) u8) (Error || Allocator.Error)!void {
    sys.unlinkat(dir, name, 0) catch |err| switch (err) {
        error.IsDir, error.AccessDenied => {
            const st = try statAt(dir, name, false);
            if (!st.isDir()) return err;
            // The parent's write and search permissions remove an empty
            // directory. Opening it needs search on the directory itself.
            if (sys.unlinkat(dir, name, linux.AT.REMOVEDIR)) |_| {
                return;
            } else |rmerr| switch (rmerr) {
                error.NotEmpty, error.AccessDenied => {},
                else => return rmerr,
            }
            const fd = openDir(dir, name, false) catch |oerr| switch (oerr) {
                error.AccessDenied => {
                    if (retried) return oerr;
                    chmodOwned(dir, name);
                    return removeTree(gpa, dir, name, true, dir_buf);
                },
                else => return oerr,
            };
            {
                defer sys.close(fd);
                const buf = dir_buf.* orelse blk: {
                    const allocated = try gpa.alignedAlloc(u8, .@"8", dir_iter_buf_len);
                    dir_buf.* = allocated;
                    break :blk allocated;
                };
                var entries = try listBorrowed(gpa, fd, buf);
                defer freeListed(gpa, &entries);
                for (entries.items) |e| {
                    if (try entryType(fd, .{ .name = e.name, .type = e.type, .ino = e.ino }) == DT.DIR) {
                        removeTree(gpa, fd, e.name, false, dir_buf) catch |cerr| switch (cerr) {
                            error.AccessDenied => {
                                try sys.fchmod(fd, 0o700);
                                try removeTree(gpa, fd, e.name, false, dir_buf);
                            },
                            else => return cerr,
                        };
                    } else {
                        sys.unlinkat(fd, e.name, 0) catch |uerr| switch (uerr) {
                            error.AccessDenied => {
                                try sys.fchmod(fd, 0o700);
                                try sys.unlinkat(fd, e.name, 0);
                            },
                            else => return uerr,
                        };
                    }
                }
            }
            try sys.unlinkat(dir, name, linux.AT.REMOVEDIR);
        },
        else => return err,
    };
}

var test_force_no_fchmodat2: bool = false;

/// Change the mode of `dir/name` without following a symbolic link.
/// Uses `fchmodat2(..., AT_SYMLINK_NOFOLLOW)` on Linux 6.6+. On older
/// kernels (such as RHEL 9 / Linux 5.14) where `fchmodat2` returns `ENOSYS`,
/// pins the target with `O_PATH | O_NOFOLLOW` (which works even on mode 0000
/// directories), verifies it is not a symbolic link via `fstat`, and calls
/// `fchmodat` on `/proc/self/fd/<fd>` so the kernel resolves the exact pinned
/// inode with no symlink TOCTOU window.
pub fn chmodNoFollow(dir: fd_t, name: []const u8, mode: linux.mode_t) Error!void {
    var zb: [sys.path_max:0]u8 = undefined;
    const z = try sys.z(&zb, name);
    const try_at2 = !(comptime builtin.is_test) or !test_force_no_fchmodat2;
    if (try_at2) {
        while (true) {
            const rc = linux.fchmodat2(dir, z.ptr, mode, linux.AT.SYMLINK_NOFOLLOW);
            switch (linux.errno(rc)) {
                .SUCCESS => return,
                .INTR => continue,
                .NOSYS, .OPNOTSUPP, .INVAL => break,
                else => {
                    _ = try sys.result(rc);
                    return error.Unexpected;
                },
            }
        }
    }
    const pfd = try sys.openat(dir, name, .{ .PATH = true, .NOFOLLOW = true }, 0);
    defer sys.close(pfd);
    const st = try fstat(pfd);
    if (st.isLink()) {
        sys.last_errno = .OPNOTSUPP;
        return error.SymLink;
    }
    chmodVerified(pfd, st, mode) catch |err| switch (err) {
        error.NotFound => {
            // Minimal container without /proc mounted: open without
            // following symlinks, verify same inode as the O_PATH pin,
            // and fchmod(2) the descriptor directly.
            const rfd = try sys.openat(dir, name, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true, .NOCTTY = true }, 0);
            defer sys.close(rfd);
            const rst = try fstat(rfd);
            if (rst.dev != st.dev or rst.ino != st.ino or rst.isLink()) {
                sys.last_errno = .LOOP;
                return error.SymLink;
            }
            return sys.fchmod(rfd, mode);
        },
        else => return err,
    };
}

fn chmodVerified(pfd: fd_t, pin: Stat, mode: linux.mode_t) Error!void {
    var proc_buf: [64:0]u8 = undefined;
    const proc_path = std.fmt.bufPrintSentinel(&proc_buf, "/proc/self/fd/{d}", .{pfd}, 0) catch return error.NameTooLong;
    openMatchFchmod(proc_path, pin, mode) catch |err| switch (err) {
        error.AccessDenied => return chmodPathMatch(proc_path, pin, mode),
        else => return err,
    };
}

fn openMatchFchmod(path: [:0]const u8, pin: Stat, mode: linux.mode_t) Error!void {
    const rfd = try sys.openat(linux.AT.FDCWD, path, .{
        .ACCMODE = .RDONLY,
        .NONBLOCK = true,
        .NOCTTY = true,
    }, 0);
    defer sys.close(rfd);
    const rst = try fstat(rfd);
    if (rst.dev != pin.dev or rst.ino != pin.ino or rst.isLink()) {
        sys.last_errno = .LOOP;
        return error.SymLink;
    }
    return sys.fchmod(rfd, mode);
}

fn chmodPathMatch(path: [:0]const u8, pin: Stat, mode: linux.mode_t) Error!void {
    const pfd = try sys.openat(linux.AT.FDCWD, path, .{ .PATH = true }, 0);
    defer sys.close(pfd);
    const st = try fstat(pfd);
    if (st.dev != pin.dev or st.ino != pin.ino or st.isLink()) {
        sys.last_errno = .LOOP;
        return error.SymLink;
    }
    while (true) {
        const prc = linux.fchmodat(linux.AT.FDCWD, path.ptr, mode);
        switch (linux.errno(prc)) {
            .SUCCESS => return,
            .INTR => continue,
            else => {
                _ = try sys.result(prc);
                return error.Unexpected;
            },
        }
    }
}

/// Set mode `0o700` on the directory `dir/name` without following a
/// symbolic link. A failure is ignored. The removal that needed the mode
/// reports its own error if the directory is still unreachable.
fn chmodOwned(dir: fd_t, name: []const u8) void {
    const pfd = sys.openat(dir, name, .{ .PATH = true, .NOFOLLOW = true, .DIRECTORY = true }, 0) catch return;
    defer sys.close(pfd);
    const st = fstat(pfd) catch return;
    if (!st.isDir()) return;
    chmodVerified(pfd, st, 0o700) catch |err| switch (err) {
        error.NotFound => {
            const rfd = sys.openat(dir, name, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .DIRECTORY = true, .NONBLOCK = true, .NOCTTY = true }, 0) catch return;
            defer sys.close(rfd);
            const rst = fstat(rfd) catch return;
            if (rst.dev != st.dev or rst.ino != st.ino or !rst.isDir()) return;
            sys.fchmod(rfd, 0o700) catch {};
        },
        else => {},
    };
}

/// Set the mode of the directory `dir/name` with `fchmodat`, which every
/// kernel has. It follows a symbolic link, so pass only real directories.
fn setDirMode(dir: fd_t, name: []const u8, mode: linux.mode_t) !void {
    var zb: [sys.path_max:0]u8 = undefined;
    _ = try sys.call(linux.fchmodat, .{ dir, (try sys.z(&zb, name)).ptr, mode });
}

const DirBufCount = struct {
    parent: Allocator,
    n64: usize = 0,

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *DirBufCount = @ptrCast(@alignCast(ctx));
        if (len == dir_iter_buf_len) self.n64 += 1;
        return self.parent.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *DirBufCount = @ptrCast(@alignCast(ctx));
        return self.parent.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *DirBufCount = @ptrCast(@alignCast(ctx));
        return self.parent.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *DirBufCount = @ptrCast(@alignCast(ctx));
        self.parent.rawFree(memory, alignment, ret_addr);
    }

    fn allocator(self: *DirBufCount) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }
};

fn putLongNames(dir: fd_t, n: usize) !void {
    var i: usize = 0;
    while (i < n) : (i += 1) {
        var name: [200]u8 = undefined;
        @memset(&name, 'n');
        _ = std.fmt.bufPrint(name[196..], "{d:0>4}", .{i}) catch unreachable;
        try putBytes(dir, &name, "kept\n");
    }
}

test "copyTreeWalk and removeTree reuse one directory buffer" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fsx-dir-buf");
    defer scratch.deinit();
    try mkdirAt(scratch.fd, "src");
    try mkdirAt(scratch.fd, "src/nest");
    try putBytes(scratch.fd, "src/leaf", "leaf\n");
    try putBytes(scratch.fd, "src/nest/marker", "mark\n");
    try mkdirAt(scratch.fd, "src/nest/inner");
    try putBytes(scratch.fd, "src/nest/inner/f", "deep\n");
    _ = try sys.call(linux.symlinkat, .{ "marker", scratch.fd, "src/nest/alias" });
    // getdents64 aligns a 200-byte name to 224 bytes, so 320 names refill 64 KiB.
    const nest = try openDir(scratch.fd, "src/nest", false);
    defer sys.close(nest);
    try putLongNames(nest, 320);
    const src = try openDir(scratch.fd, "src", false);
    defer sys.close(src);
    try putLongNames(src, 320);
    try mkdirAt(scratch.fd, "dst");
    const dst = try openDir(scratch.fd, "dst", false);
    defer sys.close(dst);

    var copy_count = DirBufCount{ .parent = gpa };
    try copyTreeContents(copy_count.allocator(), src, dst, .strict);
    try std.testing.expectEqual(@as(usize, 1), copy_count.n64);
    try expectText(gpa, scratch.fd, "dst/leaf", "leaf\n");
    try expectText(gpa, scratch.fd, "dst/nest/marker", "mark\n");
    try expectText(gpa, scratch.fd, "dst/nest/inner/f", "deep\n");
    var link_buf: [16]u8 = undefined;
    const link_n = try sys.call(linux.readlinkat, .{ dst, "nest/alias", &link_buf, link_buf.len });
    try std.testing.expectEqualStrings("marker", link_buf[0..link_n]);

    var i: usize = 0;
    while (i < 320) : (i += 1) {
        var name: [200]u8 = undefined;
        @memset(&name, 'n');
        _ = std.fmt.bufPrint(name[196..], "{d:0>4}", .{i}) catch unreachable;
        var parent_path: [220]u8 = undefined;
        const parent = try std.fmt.bufPrint(&parent_path, "dst/{s}", .{&name});
        try expectText(gpa, scratch.fd, parent, "kept\n");
        var child_path: [230]u8 = undefined;
        const child = try std.fmt.bufPrint(&child_path, "dst/nest/{s}", .{&name});
        try expectText(gpa, scratch.fd, child, "kept\n");
    }

    var remove_count = DirBufCount{ .parent = gpa };
    try putBytes(scratch.fd, "one", "z\n");
    try deleteTree(remove_count.allocator(), scratch.fd, "one");
    try std.testing.expectEqual(@as(usize, 0), remove_count.n64);
    try deleteTree(remove_count.allocator(), scratch.fd, "dst");
    try std.testing.expectEqual(@as(usize, 1), remove_count.n64);
    try std.testing.expectError(error.NotFound, statAt(scratch.fd, "dst", false));
    try expectText(gpa, scratch.fd, "src/leaf", "leaf\n");
    try expectText(gpa, scratch.fd, "src/nest/marker", "mark\n");
}

test "deleteTree removes a temporary directory that denies search" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fsx-delete-unsearchable");
    defer scratch.deinit();
    // A failed removal leaves the mode in place. Restore it so the scratch
    // directory can still be removed.
    defer {
        setDirMode(scratch.fd, "locked", 0o700) catch {};
        setDirMode(scratch.fd, "half", 0o700) catch {};
        setDirMode(scratch.fd, "empty", 0o700) catch {};
    }

    var cwd_buf: [sys.path_max]u8 = undefined;
    const here = try realpath(cwd, ".", &cwd_buf);
    const outside = try std.fmt.allocPrint(gpa, "{s}/.zig-cache/zig-common-delete-outside-{d}", .{ here, linux.getpid() });
    defer gpa.free(outside);
    var zb: [sys.path_max:0]u8 = undefined;
    _ = try sys.call(linux.mkdirat, .{ cwd, (try sys.z(&zb, outside)).ptr, @as(linux.mode_t, 0o700) });
    defer deleteTree(gpa, cwd, outside) catch {};
    const secret = try std.fmt.allocPrint(gpa, "{s}/secret", .{outside});
    defer gpa.free(secret);
    const sfd = try sys.openat(cwd, secret, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    try sys.writeAll(sfd, "keep\n");
    sys.close(sfd);
    _ = try sys.call(linux.symlinkat, .{ (try sys.z(&zb, outside)).ptr, scratch.fd, "link" });

    try mkdirAt(scratch.fd, "plain");
    try mkdirAt(scratch.fd, "plain/sub");
    try putBytes(scratch.fd, "plain/sub/f", "z\n");
    try deleteTree(gpa, scratch.fd, "plain");
    try std.testing.expectError(error.NotFound, statAt(scratch.fd, "plain", false));

    // Mode 000 hides the file inside from a walk that has to open the
    // directory. tempfile.TemporaryDirectory still removes that tree.
    try mkdirAt(scratch.fd, "locked");
    try putBytes(scratch.fd, "locked/file", "x\n");
    try setDirMode(scratch.fd, "locked", 0);
    try deleteTree(gpa, scratch.fd, "locked");
    try std.testing.expectError(error.NotFound, statAt(scratch.fd, "locked", false));

    // Mode 0500 can be opened. Removal of the file and the subdirectory
    // inside is refused until the directory itself is writable.
    try mkdirAt(scratch.fd, "half");
    try mkdirAt(scratch.fd, "half/sub");
    try putBytes(scratch.fd, "half/file", "y\n");
    try setDirMode(scratch.fd, "half", 0o500);
    try deleteTree(gpa, scratch.fd, "half");
    try std.testing.expectError(error.NotFound, statAt(scratch.fd, "half", false));

    try mkdirAt(scratch.fd, "empty");
    try setDirMode(scratch.fd, "empty", 0);
    try deleteTree(gpa, scratch.fd, "empty");
    try std.testing.expectError(error.NotFound, statAt(scratch.fd, "empty", false));

    try deleteTree(gpa, scratch.fd, "link");
    try std.testing.expectError(error.NotFound, statAt(scratch.fd, "link", false));
    const kept = try openRegular(cwd, secret, false);
    defer sys.close(kept.fd);
    const text = try readAll(gpa, kept.fd, 16);
    defer gpa.free(text);
    try std.testing.expectEqualStrings("keep\n", text);
}

test "chmodOwnedPinned opens a mode-000 directory and does not follow a symlink" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fsx-chmod-pinned");
    defer scratch.deinit();
    defer {
        setDirMode(scratch.fd, "locked", 0o700) catch {};
        setDirMode(scratch.fd, "target", 0o700) catch {};
    }
    try mkdirAt(scratch.fd, "locked");
    try setDirMode(scratch.fd, "locked", 0);
    chmodOwned(scratch.fd, "locked");
    try std.testing.expectEqual(@as(u32, 0o700), (try statAt(scratch.fd, "locked", false)).perm());

    // A symbolic link at the name: its target keeps its mode.
    try mkdirAt(scratch.fd, "target");
    try setDirMode(scratch.fd, "target", 0o500);
    _ = try sys.call(linux.symlinkat, .{ "target", scratch.fd, "link" });
    chmodOwned(scratch.fd, "link");
    try std.testing.expectEqual(@as(u32, 0o500), (try statAt(scratch.fd, "target", false)).perm());

    // A regular file is not a directory to widen.
    try putBytes(scratch.fd, "file", "x\n");
    const before = (try statAt(scratch.fd, "file", false)).perm();
    chmodOwned(scratch.fd, "file");
    try std.testing.expectEqual(before, (try statAt(scratch.fd, "file", false)).perm());
}

test "DirIter starts from the first entry on a reused descriptor" {
    const gpa = std.testing.allocator;
    const d = try openDir(cwd, "/", false);
    defer sys.close(d);
    var n1: usize = 0;
    var a = try DirIter.init(gpa, d);
    defer a.deinit(gpa);
    while (try a.next()) |_| n1 += 1;
    var n2: usize = 0;
    var b = try DirIter.init(gpa, d);
    defer b.deinit(gpa);
    while (try b.next()) |_| n2 += 1;
    try std.testing.expect(n1 > 0);
    try std.testing.expectEqual(n1, n2);
}

test "replaceContents keeps the mode" {
    const gpa = std.testing.allocator;
    var tmp_path_buf: [sys.path_max]u8 = undefined;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const here = try realpath(cwd, ".", &cwd_buf);
    const base = try std.mem.print(&tmp_path_buf, "{s}/.zig-cache/zig-common-test-{d}", .{ here, linux.getpid() });
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(cwd, (try sys.z(&zb, base)).ptr, 0o700);
    const d = try openDir(cwd, base, false);
    defer {
        deleteTree(gpa, cwd, base) catch {};
        sys.close(d);
    }
    const f = try sys.openat(d, "list", .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o600);
    try sys.writeAll(f, "a\n");
    try sys.fchmod(f, 0o640);
    sys.close(f);
    try replaceContents(gpa, d, "list", "b\n");
    const st = try statAt(d, "list", false);
    try std.testing.expectEqual(@as(u32, 0o640), st.perm());
    const r = try openRegular(d, "list", false);
    defer sys.close(r.fd);
    const got = try readAll(gpa, r.fd, 100);
    defer gpa.free(got);
    try std.testing.expectEqualStrings("b\n", got);
}

fn withFileLimit(bytes: u64, body: *const fn () anyerror!void) anyerror!void {
    var old: linux.rlimit = undefined;
    if (linux.errno(linux.prlimit(0, .FSIZE, null, &old)) != .SUCCESS) return error.Unexpected;
    const lim: linux.rlimit = .{ .cur = @intCast(bytes), .max = old.max };
    if (linux.errno(linux.prlimit(0, .FSIZE, &lim, null)) != .SUCCESS) return error.Unexpected;
    const ign: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.IGN }, .mask = linux.sigemptyset(), .flags = 0 };
    var prev: linux.Sigaction = undefined;
    _ = linux.sigaction(.XFSZ, &ign, &prev);
    defer {
        _ = linux.sigaction(.XFSZ, &prev, null);
        _ = linux.prlimit(0, .FSIZE, &old, null);
    }
    try body();
}

fn ownedStat(uid: linux.uid_t, gid: linux.gid_t, mode: u32) Stat {
    const zero: Timestamp = .{ .sec = 0, .nsec = 0 };
    return .{ .mode = mode, .uid = uid, .gid = gid, .nlink = 1, .size = 0, .atime = zero, .mtime = zero };
}

test "setIdSafeMode drops a set-id bit the copy's owner or group did not have" {
    const src = ownedStat(1001, 200, S.IFREG | 0o6755);
    // The chown went through: everything is kept.
    try std.testing.expectEqual(@as(u32, 0o6755), setIdSafeMode(src.perm(), src, ownedStat(1001, 200, S.IFREG | 0o600)));
    // Another owner: no set-user-ID. The group is the source's.
    try std.testing.expectEqual(@as(u32, 0o2755), setIdSafeMode(src.perm(), src, ownedStat(1000, 200, S.IFREG | 0o600)));
    // Another group: no set-group-ID.
    try std.testing.expectEqual(@as(u32, 0o4755), setIdSafeMode(src.perm(), src, ownedStat(1001, 100, S.IFREG | 0o600)));
    // Neither: the plain permission bits.
    try std.testing.expectEqual(@as(u32, 0o755), setIdSafeMode(src.perm(), src, ownedStat(1000, 100, S.IFREG | 0o600)));
    // A directory loses set-group-ID the same way and keeps the sticky bit.
    const dir = ownedStat(1001, 200, S.IFDIR | 0o3775);
    try std.testing.expectEqual(@as(u32, 0o1775), setIdSafeMode(dir.perm(), dir, ownedStat(1000, 100, S.IFDIR | 0o700)));
    try std.testing.expectEqual(@as(u32, 0o3775), setIdSafeMode(dir.perm(), dir, ownedStat(1000, 200, S.IFDIR | 0o700)));
    // File type bits never reach chmod.
    try std.testing.expectEqual(@as(u32, 0o644), setIdSafeMode(S.IFREG | 0o644, src, src));
}

test "replaceContents keeps a set-user-ID bit on a file this user owns" {
    const gpa = std.testing.allocator;
    var tmp_path_buf: [sys.path_max]u8 = undefined;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const here = try realpath(cwd, ".", &cwd_buf);
    const base = try std.mem.print(&tmp_path_buf, "{s}/.zig-cache/zig-common-setid-{d}", .{ here, linux.getpid() });
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(cwd, (try sys.z(&zb, base)).ptr, 0o700);
    const d = try openDir(cwd, base, false);
    defer {
        deleteTree(gpa, cwd, base) catch {};
        sys.close(d);
    }
    const f = try sys.openat(d, "tool", .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o600);
    try sys.writeAll(f, "a\n");
    try sys.fchmod(f, 0o4750);
    sys.close(f);
    try replaceContents(gpa, d, "tool", "b\n");
    try std.testing.expectEqual(@as(u32, 0o4750), (try statAt(d, "tool", false)).perm());
}

test "copyTo leaves an existing file unchanged when the write cannot finish" {
    const gpa = std.testing.allocator;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const here = try realpath(cwd, ".", &cwd_buf);
    var pb: [sys.path_max]u8 = undefined;
    const base = try std.mem.print(&pb, "{s}/.zig-cache/zig-common-copy-{d}", .{ here, linux.getpid() });
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(cwd, (try sys.z(&zb, base)).ptr, 0o700);
    const d = try openDir(cwd, base, false);
    defer {
        deleteTree(gpa, cwd, base) catch {};
        sys.close(d);
    }
    const dst = try sys.openat(d, "dest", .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o640);
    try sys.writeAll(dst, "OLDDATA\n");
    sys.close(dst);
    const srcfd = try sys.openat(d, "src", .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
    try sys.writeAll(srcfd, "NEWDATA-IS-LONGER-THAN-THE-LIMIT\n");
    sys.close(srcfd);
    const opened = try openRegular(d, "src", false);
    defer sys.close(opened.fd);

    const Hold = struct {
        var dir: fd_t = -1;
        var src: fd_t = -1;
        var st: Stat = undefined;
        fn go() Error!void {
            if (copyTo(src, st, dir, "dest")) |fd| sys.close(fd) else |_| {}
        }
    };
    Hold.dir = d;
    Hold.src = opened.fd;
    Hold.st = opened.stat;
    try withFileLimit(8, Hold.go);

    const got = try openRegular(d, "dest", false);
    defer sys.close(got.fd);
    const text = try readAll(gpa, got.fd, 100);
    defer gpa.free(text);
    try std.testing.expectEqualStrings("OLDDATA\n", text);
    try std.testing.expectEqual(@as(u32, 0o640), got.stat.perm());
}

/// Scratch directory under `.zig-cache` whose `xdev` entry is a symlink to a
/// directory on `/dev/shm`, so a nested destination crosses filesystems.
const XdevFixture = struct {
    gpa: Allocator,
    base: []u8,
    ext: []u8,
    d: fd_t,

    fn init(gpa: Allocator, tag: []const u8) !XdevFixture {
        const shm = openDir(cwd, "/dev/shm", true) catch return error.SkipZigTest;
        sys.close(shm);
        var cwd_buf: [sys.path_max]u8 = undefined;
        const here = try realpath(cwd, ".", &cwd_buf);
        const base = try std.fmt.allocPrint(gpa, "{s}/.zig-cache/zig-common-{s}-{d}", .{ here, tag, linux.getpid() });
        errdefer gpa.free(base);
        const ext = try std.fmt.allocPrint(gpa, "/dev/shm/zig-common-{s}-{d}", .{ tag, linux.getpid() });
        errdefer gpa.free(ext);
        var zb: [sys.path_max:0]u8 = undefined;
        _ = linux.mkdirat(cwd, (try sys.z(&zb, base)).ptr, 0o700);
        const d = try openDir(cwd, base, false);
        _ = linux.mkdirat(cwd, (try sys.z(&zb, ext)).ptr, 0o700);
        _ = linux.symlinkat((try sys.z(&zb, ext)).ptr, d, "xdev");
        return .{ .gpa = gpa, .base = base, .ext = ext, .d = d };
    }

    fn deinit(self: XdevFixture) void {
        deleteTree(self.gpa, cwd, self.ext) catch {};
        deleteTree(self.gpa, cwd, self.base) catch {};
        sys.close(self.d);
        self.gpa.free(self.ext);
        self.gpa.free(self.base);
    }
};

test "copyTo supports nested destinations across a symlinked mount" {
    const gpa = std.testing.allocator;
    const fx = try XdevFixture.init(gpa, "copyto-nested");
    defer fx.deinit();
    const d = fx.d;

    const srcfd = try sys.openat(d, "src", .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    try sys.writeAll(srcfd, "nested\n");
    sys.close(srcfd);
    const src = try openRegular(d, "src", false);
    defer sys.close(src.fd);

    const outfd = try copyTo(src.fd, src.stat, d, "xdev/dest");
    defer sys.close(outfd);
    const got = try openRegular(d, "xdev/dest", false);
    defer sys.close(got.fd);
    const text = try readAll(gpa, got.fd, 64);
    defer gpa.free(text);
    try std.testing.expectEqualStrings("nested\n", text);
}

test "appendLine does not leave a partial line when the write cannot finish" {
    const gpa = std.testing.allocator;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const here = try realpath(cwd, ".", &cwd_buf);
    var pb: [sys.path_max]u8 = undefined;
    const base = try std.mem.print(&pb, "{s}/.zig-cache/zig-common-append-{d}", .{ here, linux.getpid() });
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(cwd, (try sys.z(&zb, base)).ptr, 0o700);
    const d = try openDir(cwd, base, false);
    defer {
        deleteTree(gpa, cwd, base) catch {};
        sys.close(d);
    }
    const f = try sys.openat(d, "list", .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
    try sys.writeAll(f, "hi\n");
    sys.close(f);
    const Hold = struct {
        var dir: fd_t = -1;
        fn go() Error!void {
            appendLine(std.testing.allocator, dir, "list", "this line is far longer than the file size limit") catch {};
        }
    };
    Hold.dir = d;
    try withFileLimit(8, Hold.go);
    const got = try openRegular(d, "list", false);
    defer sys.close(got.fd);
    const text = try readAll(gpa, got.fd, 200);
    defer gpa.free(text);
    try std.testing.expectEqualStrings("hi\n", text);
}

test "a FIFO is not a regular file" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fifo");
    defer scratch.deinit();
    const d = scratch.fd;
    _ = linux.mkdirat(d, "tree", 0o700);
    const tree = try openDir(d, "tree", false);
    defer sys.close(tree);
    _ = try sys.call(linux.mknodat, .{ tree, "pipe", @as(linux.mode_t, linux.S.IFIFO | 0o600), @as(linux.dev_t, 0) });
    const srcfd = try sys.openat(d, "src", .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o600);
    try sys.writeAll(srcfd, "text\n");
    sys.close(srcfd);

    const Op = enum { open, append, copy_dest, move_source, move_tree };
    for ([_]Op{ .open, .append, .copy_dest, .move_source, .move_tree }) |op| {
        switch (op) {
            .open => try std.testing.expectError(error.NotRegularFile, openRegular(tree, "pipe", false)),
            .append => try std.testing.expectError(error.NotRegularFile, appendLine(gpa, tree, "pipe", "x")),
            .copy_dest => {
                const src = try openRegular(d, "src", false);
                defer sys.close(src.fd);
                try std.testing.expectError(error.NotRegularFile, copyTo(src.fd, src.stat, tree, "pipe"));
            },
            .move_source => try std.testing.expectError(error.NotRegularFile, moveAcrossInternal(gpa, tree, "pipe", tree, "dst", .{ .policy = .strict }, .{
                .force_cross_device_rename = true,
            })),
            .move_tree => try std.testing.expectError(error.NotRegularFile, moveAcrossInternal(gpa, d, "tree", d, "moved", .{ .policy = .strict }, .{
                .force_cross_device_rename = true,
            })),
        }
        try std.testing.expectEqualStrings("not a regular file", sys.describe(error.NotRegularFile));
    }
}

test "copyTo copies the whole source and leaves its offset" {
    const gpa = std.testing.allocator;
    var tmp_path_buf: [sys.path_max]u8 = undefined;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const here = try realpath(cwd, ".", &cwd_buf);
    const base = try std.mem.print(&tmp_path_buf, "{s}/.zig-cache/zig-common-copy-{d}", .{ here, linux.getpid() });
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(cwd, (try sys.z(&zb, base)).ptr, 0o700);
    const d = try openDir(cwd, base, false);
    defer {
        deleteTree(gpa, cwd, base) catch {};
        sys.close(d);
    }
    const f = try sys.openat(d, "src", .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o600);
    try sys.writeAll(f, "header\nbody\n");
    sys.close(f);
    const src = try openRegular(d, "src", false);
    defer sys.close(src.fd);
    var head: [7]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 7), try sys.read(src.fd, &head));
    sys.close(try copyTo(src.fd, src.stat, d, "dst"));
    const dst = try openRegular(d, "dst", false);
    defer sys.close(dst.fd);
    const got = try readAll(gpa, dst.fd, 100);
    defer gpa.free(got);
    try std.testing.expectEqualStrings("header\nbody\n", got);
    try std.testing.expectEqual(@as(u64, 7), lseek(src.fd, 0, linux.SEEK.CUR));
}

test "openRegular reports IsDir for a directory" {
    const gpa = std.testing.allocator;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const here = try realpath(cwd, ".", &cwd_buf);
    var pb: [sys.path_max]u8 = undefined;
    const base = try std.mem.print(&pb, "{s}/.zig-cache/zig-common-open-regular-dir-{d}", .{ here, linux.getpid() });
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(cwd, (try sys.z(&zb, base)).ptr, 0o700);
    const d = try openDir(cwd, base, false);
    defer {
        deleteTree(gpa, cwd, base) catch {};
        sys.close(d);
    }
    _ = linux.mkdirat(d, "subdir", 0o700);
    try std.testing.expectError(error.IsDir, openRegular(d, "subdir", false));
    try std.testing.expectEqualStrings("[Errno 21] Is a directory", sys.describe(error.IsDir));
}

/// A filesystem's answer to each ACL form, GPFS native, generic NFSv4 and
/// POSIX access: the bytes of a form it shows, or its errno. Any other name
/// is unsupported. Records what copyAcls sets.
const FakeAcls = struct {
    const Answer = union(enum) { bytes: []const u8, errno: linux.E };
    const forms = [_][]const u8{ "system.gpfs_nfs4_acl", "system.nfs4_acl", "system.posix_acl_access" };
    var answers: [3]Answer = undefined;
    var sets: usize = 0;
    var set_name: []const u8 = "";
    var set_buf: [32]u8 = undefined;
    var set_len: usize = 0;

    fn reset(a: [3]Answer) void {
        answers = a;
        sets = 0;
        set_name = "";
        set_len = 0;
    }
    fn rc(e: linux.E) usize {
        return @bitCast(-@as(isize, @backingInt(e)));
    }
    fn get(_: fd_t, name: [:0]const u8, buf: []u8) usize {
        for (forms, answers) |form, answer| if (std.mem.eql(u8, form, name)) return switch (answer) {
            .bytes => |b| blk: {
                @memcpy(buf[0..b.len], b);
                break :blk b.len;
            },
            .errno => |e| rc(e),
        };
        return rc(.OPNOTSUPP);
    }
    fn set(_: fd_t, name: [:0]const u8, value: []const u8) usize {
        sets += 1;
        set_name = name;
        @memcpy(set_buf[0..value.len], value);
        set_len = value.len;
        return 0;
    }
};

test "replaceContents copies the most native ACL form, GPFS's included" {
    const F = FakeAcls;
    const unsupported: F.Answer = .{ .errno = .OPNOTSUPP };
    const cases = [_]struct { answers: [3]F.Answer, name: []const u8, bytes: []const u8 }{
        // GPFS: its native NFSv4 ACL alone.
        .{ .answers = .{ .{ .bytes = "gpfs" }, unsupported, unsupported }, .name = "system.gpfs_nfs4_acl", .bytes = "gpfs" },
        // GPFS showing the same ACL through the generic and POSIX forms too.
        .{ .answers = .{ .{ .bytes = "gpfs" }, .{ .bytes = "generic" }, .{ .bytes = "posix" } }, .name = "system.gpfs_nfs4_acl", .bytes = "gpfs" },
        // An NFSv4 mount.
        .{ .answers = .{ unsupported, .{ .bytes = "nfs4" }, unsupported }, .name = "system.nfs4_acl", .bytes = "nfs4" },
        // A POSIX ACL on GPFS, which answers EINVAL for the NFSv4 forms.
        .{ .answers = .{ .{ .errno = .INVAL }, .{ .errno = .INVAL }, .{ .bytes = "posix" } }, .name = "system.posix_acl_access", .bytes = "posix" },
    };
    for (cases) |c| {
        F.reset(c.answers);
        try copyAcls(F, 0, 1);
        try std.testing.expectEqual(@as(usize, 1), F.sets);
        try std.testing.expectEqualStrings(c.name, F.set_name);
        try std.testing.expectEqualStrings(c.bytes, F.set_buf[0..F.set_len]);
    }
    // No ACL at all.
    F.reset(.{ unsupported, unsupported, .{ .errno = .NODATA } });
    try copyAcls(F, 0, 1);
    try std.testing.expectEqual(@as(usize, 0), F.sets);
    // A form that could not be read and no other: refused, not dropped.
    F.reset(.{ .{ .errno = .INVAL }, unsupported, .{ .errno = .NODATA } });
    try std.testing.expectError(error.InvalidArgument, copyAcls(F, 0, 1));
}

test "copyAcls portable mode allows an unsupported destination ACL form" {
    const F = FakeAcls;
    const unsupported: F.Answer = .{ .errno = .OPNOTSUPP };
    F.reset(.{ .{ .bytes = "gpfs" }, unsupported, unsupported });
    const Portable = struct {
        fn get(fd: fd_t, name: [:0]const u8, buf: []u8) usize {
            return F.get(fd, name, buf);
        }
        fn set(_: fd_t, _: [:0]const u8, _: []const u8) usize {
            return @bitCast(-@as(isize, @backingInt(linux.E.OPNOTSUPP)));
        }
    };
    try copyAclsWithPolicy(Portable, 0, 1, .portable);
    try std.testing.expectError(error.Unsupported, copyAclsWithPolicy(Portable, 0, 1, .strict));

    const Mixed = struct {
        fn get(fd: fd_t, name: [:0]const u8, buf: []u8) usize {
            return F.get(fd, name, buf);
        }
        fn set(_: fd_t, name: [:0]const u8, value: []const u8) usize {
            if (std.mem.eql(u8, name, "system.posix_acl_access")) return F.set(0, name, value);
            return @bitCast(-@as(isize, @backingInt(linux.E.OPNOTSUPP)));
        }
    };
    F.reset(.{ .{ .bytes = "nfs4" }, .{ .bytes = "nfs4" }, .{ .bytes = "posix" } });
    try copyAclsWithPolicy(Mixed, 0, 1, .portable);
    try std.testing.expectEqualStrings("system.posix_acl_access", F.set_name);
    try std.testing.expectEqualStrings("posix", F.set_buf[0..F.set_len]);
}

const MoveProbe = struct {
    seen: std.ArrayList([]const u8) = .empty,
    fail_step: []const u8 = "",
    fail_error: ?Error = null,

    fn reach(ctx: ?*anyopaque, step: []const u8) void {
        const self: *MoveProbe = @ptrCast(@alignCast(ctx.?));
        self.seen.append(std.testing.allocator, std.testing.allocator.dupe(u8, step) catch return) catch {};
    }
    fn fail(ctx: ?*anyopaque, step: []const u8) ?Error {
        const self: *MoveProbe = @ptrCast(@alignCast(ctx.?));
        if (std.mem.eql(u8, step, self.fail_step)) return self.fail_error;
        return null;
    }
    fn hit(self: MoveProbe, step: []const u8) bool {
        for (self.seen.items) |s| if (std.mem.eql(u8, s, step)) return true;
        return false;
    }
    fn deinit(self: *MoveProbe) void {
        for (self.seen.items) |s| std.testing.allocator.free(s);
        self.seen.deinit(std.testing.allocator);
    }
};

/// The renames and directory syncs one moveAcross call makes, in order. A
/// sync is kept as the device and inode of the directory it flushed.
const MoveTrace = struct {
    calls: [16]Call = undefined,
    len: usize = 0,

    const Call = union(enum) {
        rename,
        fsync: struct { dev: u64, ino: u64 },
    };

    fn record(ctx: ?*anyopaque, call: MoveCall) void {
        const self: *MoveTrace = @ptrCast(@alignCast(ctx.?));
        if (self.len == self.calls.len) return;
        self.calls[self.len] = switch (call) {
            .rename => .rename,
            .fsync => |fd| if (fstat(fd)) |st| .{ .fsync = .{ .dev = st.dev, .ino = st.ino } } else |_| .{ .fsync = .{ .dev = 0, .ino = 0 } },
        };
        self.len += 1;
    }

    fn faults(self: *MoveTrace, cross_device: bool) MoveFaults {
        return .{ .force_cross_device_rename = cross_device, .trace_fn = record, .ctx = self };
    }

    fn sync(dir: Stat) Call {
        return .{ .fsync = .{ .dev = dir.dev, .ino = dir.ino } };
    }

    fn expectCalls(self: *const MoveTrace, want: []const Call) !void {
        try std.testing.expectEqualSlices(Call, want, self.calls[0..self.len]);
    }

    /// Whether `dir` is synced after the last rename.
    fn syncedAfterPublish(self: *const MoveTrace, dir: Stat) bool {
        var i = self.len;
        while (i > 0) {
            i -= 1;
            switch (self.calls[i]) {
                .rename => return false,
                .fsync => |s| if (s.dev == dir.dev and s.ino == dir.ino) return true,
            }
        }
        return false;
    }
};

/// Scratch directory under `.zig-cache` for the moveAcross trace tests.
const MoveScratch = struct {
    gpa: Allocator,
    scratch: test_support.ScratchDir,
    d: fd_t,

    fn init(gpa: Allocator, tag: []const u8) !MoveScratch {
        const scratch = try test_support.ScratchDir.init(gpa, tag);
        return .{ .gpa = gpa, .scratch = scratch, .d = scratch.fd };
    }

    fn deinit(self: MoveScratch) void {
        self.scratch.deinit();
    }

    fn mkdir(self: MoveScratch, name: []const u8) !Stat {
        var zb: [sys.path_max:0]u8 = undefined;
        _ = try sys.call(linux.mkdirat, .{ self.d, (try sys.z(&zb, name)).ptr, @as(linux.mode_t, 0o700) });
        return statAt(self.d, name, false);
    }

    fn put(self: MoveScratch, name: []const u8) !void {
        const fd = try sys.openat(self.d, name, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
        defer sys.close(fd);
        try sys.writeAll(fd, "moved\n");
    }

    fn expectMoved(self: MoveScratch, src: []const u8, dst: []const u8) !void {
        try std.testing.expectError(error.NotFound, statAt(self.d, src, false));
        const got = try openRegular(self.d, dst, false);
        defer sys.close(got.fd);
        const text = try readAll(self.gpa, got.fd, 64);
        defer self.gpa.free(text);
        try std.testing.expectEqualStrings("moved\n", text);
    }
};

test "moveAcross syncs the directories that publish a rename" {
    const gpa = std.testing.allocator;
    const s = try MoveScratch.init(gpa, "move-sync");
    defer s.deinit();
    const root = try fstat(s.d);
    const sub = try s.mkdir("sub");
    const a = try s.mkdir("a");

    const DirId = enum { root, sub, a };
    const Row = struct {
        src: []const u8,
        dst: []const u8,
        exdev: bool,
        /// Directories synced after the rename, in order. `exact` requires
        /// that list and nothing else; otherwise each must be synced.
        synced: []const DirId,
        exact: bool,
        /// File to create before the move. Null moves the previous destination.
        put: ?[]const u8,
    };
    const rows = [_]Row{
        .{ .src = "src", .dst = "dst", .exdev = false, .synced = &.{.root}, .exact = true, .put = "src" },
        .{ .src = "dst", .dst = "src", .exdev = true, .synced = &.{ .root, .root }, .exact = true, .put = null },
        .{ .src = "src", .dst = "sub/renamed", .exdev = false, .synced = &.{.sub}, .exact = false, .put = null },
        .{ .src = "src", .dst = "sub/copied", .exdev = true, .synced = &.{.sub}, .exact = false, .put = "src" },
        .{ .src = "src", .dst = "sub/flat", .exdev = false, .synced = &.{ .sub, .root }, .exact = false, .put = "src" },
        .{ .src = "a/src", .dst = "sub/from-a", .exdev = false, .synced = &.{ .sub, .a }, .exact = false, .put = "a/src" },
        .{ .src = "a/src", .dst = "sub/from-a-copy", .exdev = true, .synced = &.{ .sub, .a }, .exact = false, .put = "a/src" },
        .{ .src = "sub/from-a-copy", .dst = "sub/beside", .exdev = false, .synced = &.{.sub}, .exact = true, .put = null },
    };

    for (rows) |row| {
        if (row.put) |name| try s.put(name);
        var trace = MoveTrace{};
        try moveAcrossInternal(gpa, s.d, row.src, s.d, row.dst, .{}, trace.faults(row.exdev));
        try s.expectMoved(row.src, row.dst);
        const dirOf = struct {
            fn get(id: DirId, root_st: Stat, sub_st: Stat, a_st: Stat) Stat {
                return switch (id) {
                    .root => root_st,
                    .sub => sub_st,
                    .a => a_st,
                };
            }
        }.get;
        if (row.exact) {
            var want: [8]MoveTrace.Call = undefined;
            want[0] = .rename;
            for (row.synced, 0..) |id, i| want[i + 1] = MoveTrace.sync(dirOf(id, root, sub, a));
            try trace.expectCalls(want[0 .. row.synced.len + 1]);
        } else {
            for (row.synced) |id| try std.testing.expect(trace.syncedAfterPublish(dirOf(id, root, sub, a)));
        }
    }
}

test "moveAcross falls back on EXDEV and removes the source after publish" {
    const gpa = std.testing.allocator;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const here = try realpath(cwd, ".", &cwd_buf);
    var pb: [sys.path_max]u8 = undefined;
    const base = try std.mem.print(&pb, "{s}/.zig-cache/zig-common-move-{d}", .{ here, linux.getpid() });
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(cwd, (try sys.z(&zb, base)).ptr, 0o700);
    const d = try openDir(cwd, base, false);
    defer {
        deleteTree(gpa, cwd, base) catch {};
        sys.close(d);
    }
    const srcf = try sys.openat(d, "src", .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
    try sys.writeAll(srcf, "payload\n");
    sys.close(srcf);

    var probe = MoveProbe{};
    defer probe.deinit();
    try moveAcrossInternal(gpa, d, "src", d, "dst", .{ .policy = .strict }, .{
        .force_cross_device_rename = true,
        .reach_fn = MoveProbe.reach,
        .fail_fn = MoveProbe.fail,
        .ctx = &probe,
    });
    try std.testing.expect(probe.hit("move.rename"));
    try std.testing.expect(probe.hit("move.publish"));
    try std.testing.expect(probe.hit("move.remove-source"));
    try std.testing.expectError(error.NotFound, statAt(d, "src", false));
    const dst = try openRegular(d, "dst", false);
    defer sys.close(dst.fd);
    const text = try readAll(gpa, dst.fd, 100);
    defer gpa.free(text);
    try std.testing.expectEqualStrings("payload\n", text);
}

test "moveAcross keeps the source when publish fails before rename" {
    const gpa = std.testing.allocator;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const here = try realpath(cwd, ".", &cwd_buf);
    var pb: [sys.path_max]u8 = undefined;
    const base = try std.mem.print(&pb, "{s}/.zig-cache/zig-common-move-fail-{d}", .{ here, linux.getpid() });
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(cwd, (try sys.z(&zb, base)).ptr, 0o700);
    const d = try openDir(cwd, base, false);
    defer {
        deleteTree(gpa, cwd, base) catch {};
        sys.close(d);
    }
    const srcf = try sys.openat(d, "src", .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
    try sys.writeAll(srcf, "payload\n");
    sys.close(srcf);

    var probe = MoveProbe{ .fail_step = "move.publish", .fail_error = error.NoSpace };
    defer probe.deinit();
    try std.testing.expectError(error.NoSpace, moveAcrossInternal(gpa, d, "src", d, "dst", .{ .policy = .strict }, .{
        .force_cross_device_rename = true,
        .reach_fn = MoveProbe.reach,
        .fail_fn = MoveProbe.fail,
        .ctx = &probe,
    }));
    const src = try openRegular(d, "src", false);
    defer sys.close(src.fd);
    const text = try readAll(gpa, src.fd, 100);
    defer gpa.free(text);
    try std.testing.expectEqualStrings("payload\n", text);
    try std.testing.expectError(error.NotFound, statAt(d, "dst", false));
}

test "fsx public helpers return expected errors on bad paths and descriptors" {
    const gpa = std.testing.allocator;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const here = try realpath(cwd, ".", &cwd_buf);
    var pb: [sys.path_max]u8 = undefined;
    const base = try std.mem.print(&pb, "{s}/.zig-cache/zig-common-fsx-err-{d}", .{ here, linux.getpid() });
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(cwd, (try sys.z(&zb, base)).ptr, 0o700);
    const d = try openDir(cwd, base, false);
    defer {
        deleteTree(gpa, cwd, base) catch {};
        sys.close(d);
    }

    const reg_fd = try sys.openat(d, "reg", .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
    try sys.writeAll(reg_fd, "0123456789");
    sys.close(reg_fd);
    var dir_z: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(d, (try sys.z(&dir_z, "sub")).ptr, 0o700);
    var lnk_z: [sys.path_max:0]u8 = undefined;
    _ = linux.symlinkat("reg", d, (try sys.z(&lnk_z, "lnk")).ptr);
    var dlnk_z: [sys.path_max:0]u8 = undefined;
    _ = linux.symlinkat("sub", d, (try sys.z(&dlnk_z, "dlnk")).ptr);

    try std.testing.expectError(error.InvalidArgument, fstat(-1));
    try std.testing.expectError(error.NotFound, statAt(d, "missing", false));
    var out: [sys.path_max]u8 = undefined;
    try std.testing.expectError(error.NotFound, realpathFd(-1, &out));
    try std.testing.expectError(error.NotFound, realpath(d, "missing", &out));

    try std.testing.expectError(error.NotFound, openRegular(d, "missing", false));
    try std.testing.expectError(error.SymLink, openRegular(d, "lnk", false));
    try std.testing.expectError(error.IsDir, openRegular(d, "sub", false));

    try std.testing.expectError(error.NotFound, openDir(d, "missing", false));
    try std.testing.expectError(error.NotDir, openDir(d, "reg", false));
    try std.testing.expectError(error.NotDir, openDir(d, "dlnk", false));

    const opened = try openRegular(d, "reg", false);
    defer sys.close(opened.fd);
    try std.testing.expectError(error.SymLink, copyTo(opened.fd, opened.stat, d, "lnk"));
    try std.testing.expectError(error.IsDir, copyTo(opened.fd, opened.stat, d, "sub"));
    try std.testing.expectError(error.SymLink, appendLine(gpa, d, "lnk", "x"));
    try std.testing.expectError(error.IsDir, appendLine(gpa, d, "sub", "x"));
    try std.testing.expectError(error.StreamTooLong, readAll(gpa, opened.fd, 4));
    try std.testing.expectError(error.NotFound, moveAcross(gpa, d, "missing", d, "dst", .{}));
    try std.testing.expectError(error.NotFound, replaceContents(gpa, d, "missing", "x"));
    try std.testing.expectError(error.SymLink, replaceContents(gpa, d, "lnk", "x"));
    try std.testing.expectError(error.NotFound, entryType(d, .{ .name = "missing", .type = DT.UNKNOWN }));
    var bad_it = try DirIter.init(gpa, -1);
    defer bad_it.deinit(gpa);
    try std.testing.expectError(error.InvalidArgument, bad_it.next());
    try std.testing.expectError(error.NotFound, deleteTree(gpa, d, "missing"));
}

// ---- publishing close: checked once, before the rename --------------------

const PublishHook = struct {
    var closes: usize = 0;
    var errno: linux.E = .SUCCESS;

    fn arm(e: linux.E) void {
        closes = 0;
        errno = e;
        publish_ops.* = .{ .close = close };
    }

    /// Linux frees the descriptor whatever close returns, so the hook closes
    /// it for real and then reports the errno it was given, on the first
    /// call only: a second close of the descriptor is EBADF.
    fn close(fd: fd_t) usize {
        closes += 1;
        const rc = linux.close(fd);
        if (errno == .SUCCESS or closes > 1) return rc;
        return @bitCast(-@as(isize, @backingInt(errno)));
    }
};

fn expectNoTmp(gpa: Allocator, dir: fd_t) !void {
    var it = try DirIter.init(gpa, dir);
    defer it.deinit(gpa);
    while (try it.next()) |e| try std.testing.expect(std.mem.indexOf(u8, e.name, ".tmp") == null);
}

fn expectText(gpa: Allocator, dir: fd_t, name: []const u8, text: []const u8) !void {
    const opened = try openRegular(dir, name, false);
    defer sys.close(opened.fd);
    const got = try readAll(gpa, opened.fd, 64);
    defer gpa.free(got);
    try std.testing.expectEqualStrings(text, got);
}

fn putBytes(dir: fd_t, name: []const u8, text: []const u8) !void {
    const fd = try sys.openat(dir, name, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    defer sys.close(fd);
    try sys.writeAll(fd, text);
}

fn crossMove(gpa: Allocator, dir: fd_t, src: []const u8, dst: []const u8) (Error || Allocator.Error)!void {
    try moveAcrossInternal(gpa, dir, src, dir, dst, .{ .policy = .strict }, .{
        .force_cross_device_rename = true,
    });
}

test "fsx publish close: replaceContents returns EIO and leaves the destination" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fsx-close-repl-eio");
    defer scratch.deinit();
    defer publish_ops.* = .{};
    try putBytes(scratch.fd, "list", "old\n");
    const before = try test_support.fdCount(gpa);
    PublishHook.arm(.IO);
    sys.last_errno = .SUCCESS;
    try std.testing.expectError(error.Unexpected, replaceContents(gpa, scratch.fd, "list", "new\n"));
    try std.testing.expectEqual(linux.E.IO, sys.last_errno);
    try std.testing.expectEqual(@as(usize, 1), PublishHook.closes);
    try std.testing.expectEqual(before, try test_support.fdCount(gpa));
    try expectText(gpa, scratch.fd, "list", "old\n");
    try expectNoTmp(gpa, scratch.fd);
}

test "fsx publish close: replaceContents publishes on EINTR" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fsx-close-repl-eintr");
    defer scratch.deinit();
    defer publish_ops.* = .{};
    try putBytes(scratch.fd, "list", "old\n");
    const before = try test_support.fdCount(gpa);
    PublishHook.arm(.INTR);
    try replaceContents(gpa, scratch.fd, "list", "new\n");
    try std.testing.expectEqual(@as(usize, 1), PublishHook.closes);
    try std.testing.expectEqual(before, try test_support.fdCount(gpa));
    try expectText(gpa, scratch.fd, "list", "new\n");
    try expectNoTmp(gpa, scratch.fd);
}

test "fsx publish close: moveAcross file returns EIO and leaves the destination" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fsx-close-move-eio");
    defer scratch.deinit();
    defer publish_ops.* = .{};
    try putBytes(scratch.fd, "src", "new\n");
    try putBytes(scratch.fd, "dst", "keep\n");
    const before = try test_support.fdCount(gpa);
    PublishHook.arm(.IO);
    sys.last_errno = .SUCCESS;
    try std.testing.expectError(error.Unexpected, crossMove(gpa, scratch.fd, "src", "dst"));
    try std.testing.expectEqual(linux.E.IO, sys.last_errno);
    try std.testing.expectEqual(@as(usize, 1), PublishHook.closes);
    try std.testing.expectEqual(before, try test_support.fdCount(gpa));
    try expectText(gpa, scratch.fd, "src", "new\n");
    try expectText(gpa, scratch.fd, "dst", "keep\n");
    try expectNoTmp(gpa, scratch.fd);
}

test "fsx publish close: moveAcross file publishes on EINTR" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fsx-close-move-eintr");
    defer scratch.deinit();
    defer publish_ops.* = .{};
    try putBytes(scratch.fd, "src", "new\n");
    try putBytes(scratch.fd, "dst", "keep\n");
    const before = try test_support.fdCount(gpa);
    PublishHook.arm(.INTR);
    try crossMove(gpa, scratch.fd, "src", "dst");
    // The file, then the destination parent and the source parent.
    try std.testing.expectEqual(@as(usize, 3), PublishHook.closes);
    try std.testing.expectEqual(before, try test_support.fdCount(gpa));
    try std.testing.expectError(error.NotFound, statAt(scratch.fd, "src", false));
    try expectText(gpa, scratch.fd, "dst", "new\n");
    try expectNoTmp(gpa, scratch.fd);
}

test "fsx publish close: moveAcross tree returns EIO and leaves the destination" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fsx-close-tree-eio");
    defer scratch.deinit();
    defer publish_ops.* = .{};
    var zb: [sys.path_max:0]u8 = undefined;
    _ = try sys.call(linux.mkdirat, .{ scratch.fd, (try sys.z(&zb, "src")).ptr, @as(linux.mode_t, 0o700) });
    const sub = try openDir(scratch.fd, "src", false);
    defer sys.close(sub);
    try putBytes(sub, "a", "tree\n");
    const before = try test_support.fdCount(gpa);
    PublishHook.arm(.IO);
    sys.last_errno = .SUCCESS;
    try std.testing.expectError(error.Unexpected, crossMove(gpa, scratch.fd, "src", "dst"));
    try std.testing.expectEqual(linux.E.IO, sys.last_errno);
    // The file close fails, then the temporary directory is closed on the way out.
    try std.testing.expectEqual(@as(usize, 2), PublishHook.closes);
    try std.testing.expectEqual(before, try test_support.fdCount(gpa));
    try expectText(gpa, sub, "a", "tree\n");
    try std.testing.expectError(error.NotFound, statAt(scratch.fd, "dst", false));
    try expectNoTmp(gpa, scratch.fd);
}

test "fsx publish close: moveAcross tree publishes on EINTR" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fsx-close-tree-eintr");
    defer scratch.deinit();
    defer publish_ops.* = .{};
    var zb: [sys.path_max:0]u8 = undefined;
    _ = try sys.call(linux.mkdirat, .{ scratch.fd, (try sys.z(&zb, "src")).ptr, @as(linux.mode_t, 0o700) });
    const sub = try openDir(scratch.fd, "src", false);
    try putBytes(sub, "a", "tree\n");
    sys.close(sub);
    const before = try test_support.fdCount(gpa);
    PublishHook.arm(.INTR);
    try crossMove(gpa, scratch.fd, "src", "dst");
    // The file, the temporary directory, then both parent directories.
    try std.testing.expectEqual(@as(usize, 4), PublishHook.closes);
    try std.testing.expectEqual(before, try test_support.fdCount(gpa));
    try std.testing.expectError(error.NotFound, statAt(scratch.fd, "src", false));
    try expectText(gpa, scratch.fd, "dst/a", "tree\n");
    try expectNoTmp(gpa, scratch.fd);
}

test "fsx publish close: appendLine returns EIO" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fsx-close-append-eio");
    defer scratch.deinit();
    defer publish_ops.* = .{};
    try putBytes(scratch.fd, "list", "old\n");
    const before = try test_support.fdCount(gpa);
    PublishHook.arm(.IO);
    sys.last_errno = .SUCCESS;
    try std.testing.expectError(error.Unexpected, appendLine(gpa, scratch.fd, "list", "new"));
    try std.testing.expectEqual(linux.E.IO, sys.last_errno);
    try std.testing.expectEqual(@as(usize, 1), PublishHook.closes);
    try std.testing.expectEqual(before, try test_support.fdCount(gpa));
    // The write finished before close failed, and the descriptor is already
    // gone, so the new line is not shortened away.
    try expectText(gpa, scratch.fd, "list", "old\nnew\n");
}

test "fsx publish close: appendLine keeps the line on EINTR" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fsx-close-append-eintr");
    defer scratch.deinit();
    defer publish_ops.* = .{};
    try putBytes(scratch.fd, "list", "old\n");
    const before = try test_support.fdCount(gpa);
    PublishHook.arm(.INTR);
    try appendLine(gpa, scratch.fd, "list", "new");
    try std.testing.expectEqual(@as(usize, 1), PublishHook.closes);
    try std.testing.expectEqual(before, try test_support.fdCount(gpa));
    try expectText(gpa, scratch.fd, "list", "old\nnew\n");
}

test "fsx publish close: copyTo returns EIO and leaves the destination" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fsx-close-copyto-eio");
    defer scratch.deinit();
    defer publish_ops.* = .{};
    try putBytes(scratch.fd, "src", "new\n");
    try putBytes(scratch.fd, "dst", "old\n");
    const opened = try openRegular(scratch.fd, "src", false);
    defer sys.close(opened.fd);
    const before = try test_support.fdCount(gpa);
    PublishHook.arm(.IO);
    sys.last_errno = .SUCCESS;
    try std.testing.expectError(error.Unexpected, copyTo(opened.fd, opened.stat, scratch.fd, "dst"));
    try std.testing.expectEqual(linux.E.IO, sys.last_errno);
    try std.testing.expectEqual(@as(usize, 1), PublishHook.closes);
    try std.testing.expectEqual(before, try test_support.fdCount(gpa));
    try expectText(gpa, scratch.fd, "dst", "old\n");
    try expectNoTmp(gpa, scratch.fd);
}

test "fsx publish close: copyTo publishes on EINTR" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fsx-close-copyto-eintr");
    defer scratch.deinit();
    defer publish_ops.* = .{};
    try putBytes(scratch.fd, "src", "new\n");
    try putBytes(scratch.fd, "dst", "old\n");
    const opened = try openRegular(scratch.fd, "src", false);
    defer sys.close(opened.fd);
    const before = try test_support.fdCount(gpa);
    PublishHook.arm(.INTR);
    const fd = try copyTo(opened.fd, opened.stat, scratch.fd, "dst");
    // The same offset the write left, so a later write appends.
    try std.testing.expectEqual(@as(u64, 4), lseek(fd, 0, linux.SEEK.CUR));
    sys.close(fd);
    // The file close, then the parent directory close. EINTR is not retried.
    try std.testing.expectEqual(@as(usize, 2), PublishHook.closes);
    try std.testing.expectEqual(before, try test_support.fdCount(gpa));
    try expectText(gpa, scratch.fd, "dst", "new\n");
    try expectNoTmp(gpa, scratch.fd);
}

const CopyToReplaceHook = struct {
    var dir: fd_t = -1;
    var directory_closes: usize = 0;

    fn arm(d: fd_t) void {
        dir = d;
        directory_closes = 0;
        publish_ops.* = .{ .close = close };
    }

    fn close(fd: fd_t) usize {
        const is_dir = if (fstat(fd)) |st| st.isDir() else |_| false;
        const rc = linux.close(fd);
        if (is_dir) {
            directory_closes += 1;
            if (directory_closes == 1) {
                sys.renameat(dir, "dst", dir, "published") catch unreachable;
                sys.renameat(dir, "other", dir, "dst") catch unreachable;
            }
        }
        return rc;
    }
};

test "copyTo returns the inode it published if the name is replaced" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fsx-copyto-replaced");
    defer scratch.deinit();
    defer publish_ops.* = .{};
    try putBytes(scratch.fd, "src", "new\n");
    try putBytes(scratch.fd, "dst", "old\n");
    try putBytes(scratch.fd, "other", "other\n");
    const opened = try openRegular(scratch.fd, "src", false);
    defer sys.close(opened.fd);
    CopyToReplaceHook.arm(scratch.fd);
    const fd = try copyTo(opened.fd, opened.stat, scratch.fd, "dst");
    defer sys.close(fd);
    const returned = try fstat(fd);
    const published = try statAt(scratch.fd, "published", false);
    const replacement = try statAt(scratch.fd, "dst", false);
    try std.testing.expectEqual(published.ino, returned.ino);
    try std.testing.expect(returned.ino != replacement.ino);
    try expectText(gpa, scratch.fd, "published", "new\n");
    try expectText(gpa, scratch.fd, "dst", "other\n");
}

const DirCloseHook = struct {
    var closes: usize = 0;
    var errno: linux.E = .SUCCESS;
    /// 1-based index of the directory close that reports `errno`.
    var fail_at: usize = 1;

    fn arm(e: linux.E, at: usize) void {
        closes = 0;
        errno = e;
        fail_at = at;
        publish_ops.* = .{ .close = close };
    }

    /// Closes `fd` for real. A file is returned unchanged. `errno` is
    /// reported for one directory close, and later directory closes are the
    /// real result, so that call is not retried.
    fn close(fd: fd_t) usize {
        const is_dir = if (fstat(fd)) |st| st.isDir() else |_| false;
        const rc = linux.close(fd);
        if (!is_dir) return rc;
        closes += 1;
        if (errno == .SUCCESS or closes != fail_at) return rc;
        return @bitCast(-@as(isize, @backingInt(errno)));
    }
};

fn mkdirAt(dir: fd_t, name: []const u8) !void {
    var zb: [sys.path_max:0]u8 = undefined;
    _ = try sys.call(linux.mkdirat, .{ dir, (try sys.z(&zb, name)).ptr, @as(linux.mode_t, 0o700) });
}

test "dir close: moveAcross empty directory returns EIO and leaves the destination" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fsx-dir-close-empty-eio");
    defer scratch.deinit();
    defer publish_ops.* = .{};
    try mkdirAt(scratch.fd, "src");
    const before = try test_support.fdCount(gpa);
    DirCloseHook.arm(.IO, 1);
    sys.last_errno = .SUCCESS;
    try std.testing.expectError(error.Unexpected, crossMove(gpa, scratch.fd, "src", "dst"));
    try std.testing.expectEqual(linux.E.IO, sys.last_errno);
    try std.testing.expectEqual(@as(usize, 1), DirCloseHook.closes);
    try std.testing.expectEqual(before, try test_support.fdCount(gpa));
    try std.testing.expect((try statAt(scratch.fd, "src", false)).isDir());
    try std.testing.expectError(error.NotFound, statAt(scratch.fd, "dst", false));
    try expectNoTmp(gpa, scratch.fd);
}

test "dir close: moveAcross empty directory publishes on EINTR" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fsx-dir-close-empty-eintr");
    defer scratch.deinit();
    defer publish_ops.* = .{};
    try mkdirAt(scratch.fd, "src");
    const before = try test_support.fdCount(gpa);
    DirCloseHook.arm(.INTR, 1);
    try crossMove(gpa, scratch.fd, "src", "dst");
    // Temporary directory, then the destination parent and the source parent.
    try std.testing.expectEqual(@as(usize, 3), DirCloseHook.closes);
    try std.testing.expectEqual(before, try test_support.fdCount(gpa));
    try std.testing.expectError(error.NotFound, statAt(scratch.fd, "src", false));
    try std.testing.expect((try statAt(scratch.fd, "dst", false)).isDir());
    try expectNoTmp(gpa, scratch.fd);
}

test "dir close: copied subdirectory returns EIO and leaves the destination" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fsx-dir-close-sub-eio");
    defer scratch.deinit();
    defer publish_ops.* = .{};
    try mkdirAt(scratch.fd, "src");
    const sub = try openDir(scratch.fd, "src", false);
    defer sys.close(sub);
    try mkdirAt(sub, "child");
    const before = try test_support.fdCount(gpa);
    DirCloseHook.arm(.IO, 1);
    sys.last_errno = .SUCCESS;
    try std.testing.expectError(error.Unexpected, crossMove(gpa, scratch.fd, "src", "dst"));
    try std.testing.expectEqual(linux.E.IO, sys.last_errno);
    // The child close fails, then the temporary directory is closed on the way out.
    try std.testing.expectEqual(@as(usize, 2), DirCloseHook.closes);
    try std.testing.expectEqual(before, try test_support.fdCount(gpa));
    try std.testing.expect((try statAt(sub, "child", false)).isDir());
    try std.testing.expectError(error.NotFound, statAt(scratch.fd, "dst", false));
    try expectNoTmp(gpa, scratch.fd);
}

test "dir close: copied subdirectory publishes on EINTR" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fsx-dir-close-sub-eintr");
    defer scratch.deinit();
    defer publish_ops.* = .{};
    try mkdirAt(scratch.fd, "src");
    const sub = try openDir(scratch.fd, "src", false);
    try mkdirAt(sub, "child");
    sys.close(sub);
    const before = try test_support.fdCount(gpa);
    DirCloseHook.arm(.INTR, 1);
    try crossMove(gpa, scratch.fd, "src", "dst");
    // Child directory, temporary root, then both parents.
    try std.testing.expectEqual(@as(usize, 4), DirCloseHook.closes);
    try std.testing.expectEqual(before, try test_support.fdCount(gpa));
    try std.testing.expectError(error.NotFound, statAt(scratch.fd, "src", false));
    try std.testing.expect((try statAt(scratch.fd, "dst/child", false)).isDir());
    try expectNoTmp(gpa, scratch.fd);
}

test "dir close: copyTo parent returns EIO and leaves the published file" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fsx-dir-close-copy-eio");
    defer scratch.deinit();
    defer publish_ops.* = .{};
    try putBytes(scratch.fd, "src", "new\n");
    try putBytes(scratch.fd, "dst", "old\n");
    const opened = try openRegular(scratch.fd, "src", false);
    defer sys.close(opened.fd);
    const before = try test_support.fdCount(gpa);
    DirCloseHook.arm(.IO, 1);
    sys.last_errno = .SUCCESS;
    try std.testing.expectError(error.Unexpected, copyTo(opened.fd, opened.stat, scratch.fd, "dst"));
    try std.testing.expectEqual(linux.E.IO, sys.last_errno);
    try std.testing.expectEqual(@as(usize, 1), DirCloseHook.closes);
    try std.testing.expectEqual(before, try test_support.fdCount(gpa));
    try expectText(gpa, scratch.fd, "dst", "new\n");
}

test "dir close: copyTo parent publishes on EINTR" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fsx-dir-close-copy-eintr");
    defer scratch.deinit();
    defer publish_ops.* = .{};
    try putBytes(scratch.fd, "src", "new\n");
    try putBytes(scratch.fd, "dst", "old\n");
    const opened = try openRegular(scratch.fd, "src", false);
    defer sys.close(opened.fd);
    const before = try test_support.fdCount(gpa);
    DirCloseHook.arm(.INTR, 1);
    const fd = try copyTo(opened.fd, opened.stat, scratch.fd, "dst");
    sys.close(fd);
    try std.testing.expectEqual(@as(usize, 1), DirCloseHook.closes);
    try std.testing.expectEqual(before, try test_support.fdCount(gpa));
    try expectText(gpa, scratch.fd, "dst", "new\n");
}

test "dir close: moveAcross parent sync returns EIO and leaves the published tree" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fsx-dir-close-parent-eio");
    defer scratch.deinit();
    defer publish_ops.* = .{};
    try mkdirAt(scratch.fd, "src");
    const before = try test_support.fdCount(gpa);
    // The second directory close is the destination parent, after the rename.
    DirCloseHook.arm(.IO, 2);
    sys.last_errno = .SUCCESS;
    try std.testing.expectError(error.Unexpected, crossMove(gpa, scratch.fd, "src", "dst"));
    try std.testing.expectEqual(linux.E.IO, sys.last_errno);
    try std.testing.expectEqual(@as(usize, 2), DirCloseHook.closes);
    try std.testing.expectEqual(before, try test_support.fdCount(gpa));
    try std.testing.expect((try statAt(scratch.fd, "src", false)).isDir());
    try std.testing.expect((try statAt(scratch.fd, "dst", false)).isDir());
    try expectNoTmp(gpa, scratch.fd);
}

test "dir close: moveAcross parent sync publishes on EINTR" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fsx-dir-close-parent-eintr");
    defer scratch.deinit();
    defer publish_ops.* = .{};
    try mkdirAt(scratch.fd, "src");
    const before = try test_support.fdCount(gpa);
    DirCloseHook.arm(.INTR, 2);
    try crossMove(gpa, scratch.fd, "src", "dst");
    // Temporary directory, destination parent, then the source parent.
    try std.testing.expectEqual(@as(usize, 3), DirCloseHook.closes);
    try std.testing.expectEqual(before, try test_support.fdCount(gpa));
    try std.testing.expectError(error.NotFound, statAt(scratch.fd, "src", false));
    try std.testing.expect((try statAt(scratch.fd, "dst", false)).isDir());
    try expectNoTmp(gpa, scratch.fd);
}

const TempProbeHook = struct {
    var closes: usize = 0;
    var errno: linux.E = .SUCCESS;

    fn arm(e: linux.E) void {
        closes = 0;
        errno = e;
        temp_probe_ops.* = .{ .close = close };
    }

    /// Linux frees the descriptor whatever close returns, so the hook closes
    /// it for real and then reports the errno it was given.
    fn close(fd: fd_t) usize {
        closes += 1;
        const rc = linux.close(fd);
        if (errno == .SUCCESS) return rc;
        return @bitCast(-@as(isize, @backingInt(errno)));
    }
};

fn expectEmptyDir(gpa: Allocator, dir: fd_t) !void {
    var it = try DirIter.init(gpa, dir);
    defer it.deinit(gpa);
    try std.testing.expect(try it.next() == null);
}

test "temp dir probe close: EIO leaves the directory unchosen" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fsx-temp-probe-eio");
    defer scratch.deinit();
    defer temp_probe_ops.* = .{};
    const before = try test_support.fdCount(gpa);
    TempProbeHook.arm(.IO);
    sys.last_errno = .SUCCESS;
    try std.testing.expect(!tempDirUsable(gpa, scratch.path));
    try std.testing.expectEqual(linux.E.IO, sys.last_errno);
    try std.testing.expectEqual(@as(usize, 1), TempProbeHook.closes);
    try std.testing.expectEqual(before, try test_support.fdCount(gpa));
    try expectEmptyDir(gpa, scratch.fd);

    var env: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer env.deinit(gpa);
    try env.put(gpa, "TMPDIR", scratch.path);
    try env.put(gpa, "TEMP", "/nonexistent-zig-common-temp-probe");
    try env.put(gpa, "TMP", "/nonexistent-zig-common-temp-probe-2");
    TempProbeHook.arm(.IO);
    var td: TempDir = .{};
    defer td.deinit(gpa);
    try std.testing.expectError(error.NoTempDir, td.get(gpa, env));
    try std.testing.expect(td.path == null);
    try expectEmptyDir(gpa, scratch.fd);
    try std.testing.expectEqual(before, try test_support.fdCount(gpa));
}

test "temp dir probe close: EINTR counts the directory usable" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fsx-temp-probe-eintr");
    defer scratch.deinit();
    defer temp_probe_ops.* = .{};
    const before = try test_support.fdCount(gpa);
    TempProbeHook.arm(.INTR);
    try std.testing.expect(tempDirUsable(gpa, scratch.path));
    try std.testing.expectEqual(@as(usize, 1), TempProbeHook.closes);
    try std.testing.expectEqual(before, try test_support.fdCount(gpa));
    try expectEmptyDir(gpa, scratch.fd);

    TempProbeHook.arm(.INTR);
    var env: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer env.deinit(gpa);
    try env.put(gpa, "TMPDIR", scratch.path);
    var td: TempDir = .{};
    defer td.deinit(gpa);
    try std.testing.expectEqualStrings(scratch.path, try td.get(gpa, env));
    try std.testing.expect(td.path != null);
    try std.testing.expectEqual(@as(usize, 1), TempProbeHook.closes);
    try expectEmptyDir(gpa, scratch.fd);
    try std.testing.expectEqual(before, try test_support.fdCount(gpa));
}

fn putHeader(buf: []u8, at: usize, ino: u64, reclen: u16, kind: u8) void {
    const ent: *align(1) linux.dirent64 = @ptrCast(buf[at..].ptr);
    ent.ino = ino;
    ent.off = 0;
    ent.reclen = reclen;
    ent.type = kind;
}

/// One valid getdents64 record. Returns the index of the next record.
fn writeDirent(buf: []u8, at: usize, ino: u64, kind: u8, name: []const u8) usize {
    const name_at = @offsetOf(linux.dirent64, "name");
    const reclen = name_at + name.len + 1;
    putHeader(buf, at, ino, @intCast(reclen), kind);
    const start = at + name_at;
    @memcpy(buf[start..][0..name.len], name);
    buf[start + name.len] = 0;
    return at + reclen;
}

test "a directory name stops at the first NUL inside its record" {
    var buf: [128]u8 = undefined;
    @memset(&buf, 0xff);
    const end = writeDirent(&buf, 0, 5, linux.DT.REG, "ab");
    const reclen = end + 2;
    const ent: *align(1) linux.dirent64 = @ptrCast(buf[0..].ptr);
    ent.reclen = @intCast(reclen);
    buf[end] = 'Z';
    buf[end + 1] = 'Z';
    buf[reclen] = 'Q';
    buf[reclen + 1] = 0;
    const rec = try direntAt(&buf, 0, reclen);
    try std.testing.expectEqualStrings("ab", rec.name);
    try std.testing.expect(rec.next == reclen);
}

test "a directory record with no NUL inside it is an error when a NUL follows the record" {
    var buf: [64]u8 = undefined;
    @memset(&buf, 'x');
    const name_at = @offsetOf(linux.dirent64, "name");
    const reclen: usize = name_at + 4;
    putHeader(&buf, 0, 9, @intCast(reclen), linux.DT.REG);
    buf[name_at] = 'a';
    buf[name_at + 1] = 'b';
    buf[name_at + 2] = 'c';
    buf[name_at + 3] = 'd';
    buf[reclen] = 0;
    var extra: usize = 1;
    const n = reclen + @as(*volatile usize, &extra).*;
    try std.testing.expectError(error.Unexpected, direntAt(&buf, 0, n));
}

test "a directory record that holds only the terminating zero byte has an empty name" {
    var buf: [64]u8 align(8) = undefined;
    @memset(&buf, 0xff);
    const name_at = @offsetOf(linux.dirent64, "name");
    const reclen: usize = name_at + 1;
    putHeader(&buf, 0, 1, @intCast(reclen), linux.DT.REG);
    buf[name_at] = 0;
    const rec = try direntAt(&buf, 0, reclen);
    try std.testing.expectEqualStrings("", rec.name);
    try std.testing.expectEqual(reclen, rec.next);
    try std.testing.expectEqual(@as(u8, linux.DT.REG), rec.type);
}

test "DirIter returns an error when the second record has length zero" {
    var buf: [96]u8 align(8) = undefined;
    @memset(&buf, 0xff);
    const name_at = @offsetOf(linux.dirent64, "name");
    const second = writeDirent(&buf, 0, 1, linux.DT.REG, "keep");
    putHeader(&buf, second, 2, 0, linux.DT.DIR);
    buf[second + name_at] = '.';
    buf[second + name_at + 1] = 0;
    const n = second + name_at + 2;
    var it: DirIter = .{ .fd = -1, .buf = &buf, .pos = 0, .end = n };
    const first = (try it.next()).?;
    try std.testing.expectEqualStrings("keep", first.name);
    try std.testing.expectError(error.Unexpected, it.next());
}

test "DirIter returns an error when a record has no NUL inside it" {
    var buf: [64]u8 align(8) = undefined;
    @memset(&buf, 'x');
    const name_at = @offsetOf(linux.dirent64, "name");
    const reclen: usize = name_at + 4;
    putHeader(&buf, 0, 9, @intCast(reclen), linux.DT.REG);
    buf[name_at] = 'a';
    buf[name_at + 1] = 'b';
    buf[name_at + 2] = 'c';
    buf[name_at + 3] = 'd';
    buf[reclen] = 'e';
    buf[reclen + 1] = 'f';
    buf[reclen + 2] = 0;
    var it: DirIter = .{ .fd = -1, .buf = &buf, .pos = 0, .end = reclen };
    try std.testing.expectError(error.Unexpected, it.next());
}

test "DirIter returns both names from two crafted records" {
    var buf: [128]u8 align(8) = undefined;
    @memset(&buf, 0xff);
    const second = writeDirent(&buf, 0, 3, linux.DT.REG, "one");
    const end = writeDirent(&buf, second, 4, linux.DT.DIR, "two");
    var it: DirIter = .{ .fd = -1, .buf = &buf, .pos = 0, .end = end };
    const a = (try it.next()).?;
    try std.testing.expectEqualStrings("one", a.name);
    try std.testing.expectEqual(@as(u8, linux.DT.REG), a.type);
    const b = (try it.next()).?;
    try std.testing.expectEqualStrings("two", b.name);
    try std.testing.expectEqual(@as(u8, linux.DT.DIR), b.type);
}

test "a directory record shorter than its name field is an error" {
    var buf: [96]u8 = undefined;
    @memset(&buf, 0x22);
    const name_at = @offsetOf(linux.dirent64, "name");
    putHeader(&buf, 0, 11, 8, linux.DT.REG);
    buf[name_at] = 'O';
    buf[name_at + 1] = 'U';
    buf[name_at + 2] = 'T';
    buf[name_at + 3] = 0;
    var n: usize = 40;
    const filled = @as(*volatile usize, &n).*;
    try std.testing.expectError(error.Unexpected, direntAt(&buf, 0, filled));
}

test "a later directory record whose length runs past the filled bytes is an error" {
    var buf: [128]u8 align(8) = undefined;
    @memset(&buf, 0xff);
    const off = writeDirent(&buf, 0, 1, linux.DT.DIR, "ab");
    const name_at = @offsetOf(linux.dirent64, "name");
    var remain: usize = 24;
    const gap = @as(*volatile usize, &remain).*;
    const n = off + gap;
    const reclen: u16 = 40;
    putHeader(&buf, off, 2, reclen, linux.DT.REG);
    buf[off + name_at] = 'z';
    buf[off + name_at + 1] = 0;
    try std.testing.expect(off > 0);
    try std.testing.expect(gap >= name_at);
    try std.testing.expect(reclen > gap);
    try std.testing.expect(reclen <= n);
    try std.testing.expect(off + @as(usize, reclen) <= buf.len);
    const first = try direntAt(&buf, 0, n);
    try std.testing.expectEqualStrings("ab", first.name);
    try std.testing.expectError(error.Unexpected, direntAt(&buf, off, n));
}

test "a directory header that does not fit in the remaining bytes is an error" {
    var buf: [64]u8 = undefined;
    @memset(&buf, 0);
    putHeader(&buf, 0, 3, 24, linux.DT.REG);
    buf[19] = 'h';
    buf[20] = 'i';
    buf[21] = 0;
    var n4: usize = 4;
    var n18: usize = 18;
    try std.testing.expectError(error.Unexpected, direntAt(&buf, 0, @as(*volatile usize, &n4).*));
    try std.testing.expectError(error.Unexpected, direntAt(&buf, 0, @as(*volatile usize, &n18).*));
}

test "a getdents64 record that ends on the last filled byte keeps its name" {
    var buf: [96]u8 = undefined;
    @memset(&buf, 0xff);
    const name_at = @offsetOf(linux.dirent64, "name");
    try std.testing.expectEqual(@as(usize, 19), name_at);
    var n: usize = 32;
    const filled = @as(*volatile usize, &n).*;
    putHeader(&buf, 0, 9, @intCast(filled), linux.DT.REG);
    buf[name_at] = 'f';
    buf[name_at + 1] = 'i';
    buf[name_at + 2] = 't';
    buf[name_at + 3] = 0;
    const got = try direntAt(&buf, 0, filled);
    try std.testing.expectEqualStrings("fit", got.name);
    try std.testing.expectEqual(filled, got.next);
    try std.testing.expectEqual(@as(u8, linux.DT.REG), got.type);
}

test "a filled length past the allocation is an error" {
    var buf: [64]u8 align(8) = undefined;
    @memset(&buf, 0);
    const end = writeDirent(&buf, 0, 1, linux.DT.REG, "ok");
    var extra: usize = 1;
    const n = buf.len + @as(*volatile usize, &extra).*;
    try std.testing.expect(end <= buf.len);
    try std.testing.expect(n > buf.len);
    try std.testing.expectError(error.Unexpected, direntAt(&buf, 0, n));
}

test "a record offset past the filled bytes is an error" {
    var buf: [96]u8 align(8) = undefined;
    @memset(&buf, 0);
    const at: usize = 40;
    _ = writeDirent(&buf, at, 7, linux.DT.REG, "zz");
    var off: usize = at;
    var n: usize = at - 1;
    const off_r = @as(*volatile usize, &off).*;
    const n_r = @as(*volatile usize, &n).*;
    try std.testing.expect(off_r > n_r);
    try std.testing.expectError(error.Unexpected, direntAt(&buf, off_r, n_r));
}

test "a directory tail shorter than the header at a page end is an error" {
    const page_len = std.heap.pageSize();
    const map = try std.posix.mmap(
        null,
        2 * page_len,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    );
    defer std.posix.munmap(map);
    _ = try sys.call(linux.mprotect, .{ map[page_len..].ptr, page_len, linux.PROT{} });
    const page = map[0..page_len];
    @memset(page, 0xaa);
    var tail_len: usize = 10;
    const tail = page.len - @as(*volatile usize, &tail_len).*;
    const name_at = @offsetOf(linux.dirent64, "name");
    const start = tail - (name_at + 5);
    try std.testing.expectEqual(tail, writeDirent(page, start, 3, linux.DT.REG, "abcd"));
    const rec = try direntAt(page, start, page.len);
    try std.testing.expectEqualStrings("abcd", rec.name);
    try std.testing.expectEqual(tail, rec.next);
    try std.testing.expectError(error.Unexpected, direntAt(page, tail, page.len));
}

test "a directory name with no zero byte at a page end is an error" {
    const page_len = std.heap.pageSize();
    const map = try std.posix.mmap(
        null,
        2 * page_len,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    );
    defer std.posix.munmap(map);
    _ = try sys.call(linux.mprotect, .{ map[page_len..].ptr, page_len, linux.PROT{} });
    const page = map[0..page_len];
    @memset(page, 0xaa);
    const name_at = @offsetOf(linux.dirent64, "name");
    var rec_len: usize = name_at + 8;
    const reclen = @as(*volatile usize, &rec_len).*;
    const off = page_len - reclen;
    putHeader(page, off, 1, @intCast(reclen), linux.DT.REG);
    var n_store: usize = page_len;
    const n = @as(*volatile usize, &n_store).*;
    try std.testing.expect(std.mem.findScalar(u8, page[off + name_at .. off + reclen], 0) == null);
    try std.testing.expectError(error.Unexpected, direntAt(page, off, n));
}

test "a directory tail one byte short of the header is an error" {
    var buf: [64]u8 = undefined;
    @memset(&buf, 0xff);
    const name_at = @offsetOf(linux.dirent64, "name");
    var tail: usize = name_at - 1;
    const n = @as(*volatile usize, &tail).*;
    try std.testing.expect(n + 1 == name_at);
    try std.testing.expect(n <= buf.len);
    putHeader(&buf, 0, 3, @intCast(n), linux.DT.REG);
    try std.testing.expectError(error.Unexpected, direntAt(&buf, 0, n));
}

test "a directory record whose length is one past the filled bytes is an error" {
    var buf: [64]u8 = undefined;
    @memset(&buf, 0xff);
    const name_at = @offsetOf(linux.dirent64, "name");
    var filled: usize = name_at + 2;
    const n = @as(*volatile usize, &filled).*;
    var long: usize = n + 1;
    const reclen = @as(*volatile usize, &long).*;
    try std.testing.expect(reclen == n + 1);
    try std.testing.expect(reclen <= buf.len);
    putHeader(&buf, 0, 4, @intCast(reclen), linux.DT.DIR);
    buf[name_at] = 'a';
    buf[name_at + 1] = 'b';
    buf[n] = 0;
    try std.testing.expectError(error.Unexpected, direntAt(&buf, 0, n));
}

test "a directory name field that holds two zero bytes has an empty name" {
    var buf: [64]u8 align(8) = undefined;
    @memset(&buf, 0xff);
    const name_at = @offsetOf(linux.dirent64, "name");
    const reclen: usize = name_at + 2;
    putHeader(&buf, 0, 8, @intCast(reclen), linux.DT.LNK);
    buf[name_at] = 0;
    buf[name_at + 1] = 0;
    const rec = try direntAt(&buf, 0, reclen);
    try std.testing.expectEqualStrings("", rec.name);
    try std.testing.expectEqual(reclen, rec.next);
    try std.testing.expectEqual(@as(u8, linux.DT.LNK), rec.type);
}

test "a directory tail two bytes short of the header at a page end is an error" {
    const page_len = std.heap.pageSize();
    const map = try std.posix.mmap(
        null,
        2 * page_len,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    );
    defer std.posix.munmap(map);
    _ = try sys.call(linux.mprotect, .{ map[page_len..].ptr, page_len, linux.PROT{} });
    const page = map[0..page_len];
    @memset(page, 0xaa);
    const name_at = @offsetOf(linux.dirent64, "name");
    var tail_len: usize = name_at - 2;
    const off = page_len - @as(*volatile usize, &tail_len).*;
    var n_store: usize = page_len;
    const n = @as(*volatile usize, &n_store).*;
    try std.testing.expect(n - off + 2 == name_at);
    try std.testing.expectError(error.Unexpected, direntAt(page, off, n));
}

test "a directory record one byte short of its name offset is an error" {
    var buf: [64]u8 align(8) = undefined;
    @memset(&buf, 0);
    const name_at = @offsetOf(linux.dirent64, "name");
    var short: usize = name_at - 1;
    const reclen = @as(*volatile usize, &short).*;
    var filled: usize = name_at;
    const n = @as(*volatile usize, &filled).*;
    try std.testing.expect(reclen < n);
    putHeader(&buf, 0, 5, @intCast(reclen), linux.DT.REG);
    try std.testing.expectError(error.Unexpected, direntAt(&buf, 0, n));
}

test "isDir, isFile, statfs, fstatfs and sha256 helpers work on live paths" {
    try std.testing.expect(isDir(cwd, ".", true));
    try std.testing.expect(!isFile(cwd, ".", true));
    const sf = try statfs(".");
    try std.testing.expect(sf.block_size > 0);
    const dir_fd = try openDir(cwd, ".", true);
    defer sys.close(dir_fd);
    const fsf = try fstatfs(dir_fd);
    try std.testing.expectEqual(sf.fs_type, fsf.fs_type);
    try std.testing.expectEqualStrings(
        "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
        &sha256Hex(""),
    );
    try std.testing.expectEqualStrings(
        "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824",
        &sha256Hex("hello"),
    );
    var pipe_fds: [2]fd_t = undefined;
    _ = try sys.call(linux.pipe2, .{ &pipe_fds, linux.O{ .CLOEXEC = true } });
    defer sys.close(pipe_fds[0]);
    try sys.writeAll(pipe_fds[1], "hello");
    sys.close(pipe_fds[1]);
    try std.testing.expectEqualStrings(
        "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824",
        &try sha256Fd(pipe_fds[0]),
    );
}

test "statx populates blksize, mnt_id and sameMount catches same-device bind mounts" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fsx-statx-mnt");
    defer scratch.deinit();
    try putBytes(scratch.fd, "a", "hello\n");
    try putBytes(scratch.fd, "b", "world\n");
    const a = try statAt(scratch.fd, "a", false);
    const b = try statAt(scratch.fd, "b", false);
    try std.testing.expect(a.blksize >= 512);
    try std.testing.expect(a.mnt_id > 0);
    try std.testing.expect(a.sameMount(b));
    // Simulate a same-device bind mount (identical dev, distinct mnt_id).
    var bind_peer = b;
    bind_peer.mnt_id = a.mnt_id +% 1;
    try std.testing.expect(!a.sameMount(bind_peer));
    // Different dev always differs even when mnt_id is unavailable (0).
    var other_dev = b;
    other_dev.mnt_id = 0;
    other_dev.dev = a.dev +% 1;
    try std.testing.expect(!a.sameMount(other_dev));
}

test "chmodNoFollow updates mode-0000 dir and refuses symlinks on fchmodat2 and O_PATH fallback" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fsx-chmod-nofollow");
    defer scratch.deinit();
    try putBytes(scratch.fd, "target", "keep\n");
    try chmodNoFollow(scratch.fd, "target", 0o600);
    _ = try sys.call(linux.symlinkat, .{ "target", scratch.fd, "link" });

    defer test_force_no_fchmodat2 = false;
    for ([_]bool{ false, true }) |force_fallback| {
        test_force_no_fchmodat2 = force_fallback;
        const dir_name = if (force_fallback) "locked_fallback" else "locked_at2";
        try mkdirAt(scratch.fd, dir_name);
        defer chmodNoFollow(scratch.fd, dir_name, 0o700) catch {};
        try setDirMode(scratch.fd, dir_name, 0);
        try std.testing.expectEqual(@as(u32, 0), (try statAt(scratch.fd, dir_name, false)).perm());
        try chmodNoFollow(scratch.fd, dir_name, 0o700);
        try std.testing.expectEqual(@as(u32, 0o700), (try statAt(scratch.fd, dir_name, false)).perm());

        // Symlink must be rejected without changing target's mode.
        const err = chmodNoFollow(scratch.fd, "link", 0o777);
        try std.testing.expect(std.meta.isError(err));
        try std.testing.expectEqual(@as(u32, 0o600), (try statAt(scratch.fd, "target", false)).perm());
    }
}

test "copyTo preserves src offset on both copy_file_range and pread fallback" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fsx-copy-cfr");
    defer scratch.deinit();

    const payload = try gpa.alloc(u8, 128 * 1024 + 37);
    defer gpa.free(payload);
    for (payload, 0..) |*b, i| b.* = @truncate((i * 131 + 17) & 0xff);
    try putBytes(scratch.fd, "src.bin", payload);
    try putBytes(scratch.fd, "empty.bin", "");

    defer test_force_copy_fallback = false;
    for ([_]bool{ false, true }) |force_fallback| {
        test_force_copy_fallback = force_fallback;
        const dst_name = if (force_fallback) "dst_pread.bin" else "dst_cfr.bin";
        const src = try openRegular(scratch.fd, "src.bin", false);
        defer sys.close(src.fd);
        // Move src offset to mid-file and verify copyTo copies from 0 and leaves offset intact.
        _ = try seek(src.fd, 4096, linux.SEEK.SET);
        const dst_fd = try copyTo(src.fd, src.stat, scratch.fd, dst_name);
        defer sys.close(dst_fd);
        const pos = try seek(src.fd, 0, linux.SEEK.CUR);
        try std.testing.expectEqual(@as(u64, 4096), pos);
        const dst_pos = try seek(dst_fd, 0, linux.SEEK.CUR);
        try std.testing.expectEqual(@as(u64, payload.len), dst_pos);
        const copied_f = try openRegular(scratch.fd, dst_name, false);
        defer sys.close(copied_f.fd);
        const copied = try readAll(gpa, copied_f.fd, payload.len + 16);
        defer gpa.free(copied);
        try std.testing.expectEqualSlices(u8, payload, copied);

        const empty_name = if (force_fallback) "empty_pread.bin" else "empty_cfr.bin";
        const esrc = try openRegular(scratch.fd, "empty.bin", false);
        defer sys.close(esrc.fd);
        const edst = try copyTo(esrc.fd, esrc.stat, scratch.fd, empty_name);
        defer sys.close(edst);
        const ecopied = try openRegular(scratch.fd, empty_name, false);
        defer sys.close(ecopied.fd);
        const ebytes = try readAll(gpa, ecopied.fd, 16);
        defer gpa.free(ebytes);
        try std.testing.expectEqual(@as(usize, 0), ebytes.len);
    }
}

test "openBeneath resolves nested paths in one syscall and rejects escapes on openat2 and fallback" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fsx-open-beneath");
    defer scratch.deinit();
    try mkdirAt(scratch.fd, "a");
    try mkdirAt(scratch.fd, "a/b");
    try putBytes(scratch.fd, "a/b/file", "inside\n");
    _ = try sys.call(linux.symlinkat, .{ "b", scratch.fd, "a/sym" });
    _ = try sys.call(linux.symlinkat, .{ "file", scratch.fd, "a/b/leaf_sym" });

    defer test_force_no_openat2 = false;
    for ([_]bool{ false, true }) |no_at2| {
        test_force_no_openat2 = no_at2;
        const fd = try openBeneath(scratch.fd, "a/b/file", .{ .ACCMODE = .RDONLY }, 0, true);
        defer sys.close(fd);
        const got = try readAll(gpa, fd, 32);
        defer gpa.free(got);
        try std.testing.expectEqualStrings("inside\n", got);

        // Reject leading slash, parent escape, intermediate symlink, and trailing symlink.
        try std.testing.expectError(error.InvalidArgument, openBeneath(scratch.fd, "/etc/hosts", .{ .ACCMODE = .RDONLY }, 0, true));
        try std.testing.expect(std.meta.isError(openBeneath(scratch.fd, "a/../../etc/hosts", .{ .ACCMODE = .RDONLY }, 0, true)));
        try std.testing.expect(std.meta.isError(openBeneath(scratch.fd, "a/sym/file", .{ .ACCMODE = .RDONLY }, 0, true)));
        try std.testing.expect(std.meta.isError(openBeneath(scratch.fd, "a/b/leaf_sym", .{ .ACCMODE = .RDONLY }, 0, true)));
    }
}

test "writeNewAtomic publishes via O_TMPFILE and fallback without overwriting existing files" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fsx-tmpfile");
    defer scratch.deinit();

    defer test_force_no_tmpfile = false;
    for ([_]bool{ false, true }) |no_tmpfile| {
        test_force_no_tmpfile = no_tmpfile;
        const name = if (no_tmpfile) "fallback.txt" else "tmpfile.txt";
        try writeNewAtomic(scratch.fd, name, "fresh payload\n", 0o600);
        const f = try openRegular(scratch.fd, name, false);
        defer sys.close(f.fd);
        const got = try readAll(gpa, f.fd, 64);
        defer gpa.free(got);
        try std.testing.expectEqualStrings("fresh payload\n", got);
        // Must never overwrite an existing file.
        try std.testing.expectError(error.Exists, writeNewAtomic(scratch.fd, name, "clobber\n", 0o600));
    }
}

test "SyscallTrap proves chmodNoFollow O_PATH fallback defeats live mid-syscall symlink swap" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fsx-seccomp-chmod-race");
    defer scratch.deinit();

    // Outside secret file stays mode 0600. Victim dir starts mode 0000.
    try putBytes(scratch.fd, "outside_secret", "top-secret\n");
    try chmodNoFollow(scratch.fd, "outside_secret", 0o600);
    try mkdirAt(scratch.fd, "victim");
    try setDirMode(scratch.fd, "victim", 0);
    defer {
        chmodNoFollow(scratch.fd, "victim", 0o700) catch {};
        chmodNoFollow(scratch.fd, "victim_moved", 0o700) catch {};
    }

    const Child = struct {
        dir: fd_t,
        pub fn run(self: @This()) u8 {
            test_force_no_fchmodat2 = true;
            chmodNoFollow(self.dir, "victim", 0o700) catch return 20;
            return 0;
        }
    };
    const Swapper = struct {
        dir: fd_t,
        swapped: bool = false,
        saw_proc_fd: bool = false,
        pub fn onSyscall(self: *@This(), pid: linux.pid_t, data: *const linux.SECCOMP.data) test_support.SyscallTrap.Action {
            var pbuf: [64]u8 = undefined;
            if (test_support.SyscallTrap.readRemoteString(pid, data.arg1, &pbuf)) |p| {
                if (std.mem.startsWith(u8, p, "/proc/self/fd/")) {
                    self.saw_proc_fd = true;
                    if (!self.swapped) {
                        // Exact TOCTOU window: swap "victim" for a symlink to "outside_secret"
                        // right before fchmodat executes!
                        _ = linux.renameat(self.dir, "victim", self.dir, "victim_moved");
                        _ = linux.symlinkat("outside_secret", self.dir, "victim");
                        self.swapped = true;
                    }
                }
            }
            return .continue_syscall;
        }
    };
    var swapper: Swapper = .{ .dir = scratch.fd };
    const term = try test_support.SyscallTrap.run(.fchmodat, Child{ .dir = scratch.fd }, &swapper);
    try std.testing.expectEqual(@as(u32, 0), term.code());
    try std.testing.expect(swapper.saw_proc_fd);
    try std.testing.expect(swapper.swapped);
    // Proof: outside_secret stayed 0600 (never chmodded!) while the pinned original dir got 0700.
    try std.testing.expectEqual(@as(u32, 0o600), (try statAt(scratch.fd, "outside_secret", false)).perm());
    try std.testing.expectEqual(@as(u32, 0o700), (try statAt(scratch.fd, "victim_moved", false)).perm());
}

test "SyscallTrap injects real kernel ENOSYS on openat2 and proves openBeneath fallback" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fsx-seccomp-openat2-enosys");
    defer scratch.deinit();

    try mkdirAt(scratch.fd, "sub");
    try putBytes(scratch.fd, "sub/ok", "safe\n");
    _ = try sys.call(linux.symlinkat, .{ "sub", scratch.fd, "sym" });

    const Child = struct {
        dir: fd_t,
        pub fn run(self: @This()) u8 {
            const fd = openBeneath(self.dir, "sub/ok", .{ .ACCMODE = .RDONLY }, 0, true) catch return 11;
            var buf: [16]u8 = undefined;
            const n = sys.read(fd, &buf) catch return 12;
            sys.close(fd);
            if (!std.mem.eql(u8, buf[0..n], "safe\n")) return 13;
            // Symlink traversal must still be rejected in fallback mode.
            if (openBeneath(self.dir, "sym/ok", .{ .ACCMODE = .RDONLY }, 0, true)) |bad| {
                sys.close(bad);
                return 14;
            } else |_| {}
            return 0;
        }
    };
    const DenyOpenat2 = struct {
        hits: usize = 0,
        pub fn onSyscall(self: *@This(), _: linux.pid_t, _: *const linux.SECCOMP.data) test_support.SyscallTrap.Action {
            self.hits += 1;
            return .{ .fail = .NOSYS };
        }
    };
    var handler: DenyOpenat2 = .{};
    const term = try test_support.SyscallTrap.run(.openat2, Child{ .dir = scratch.fd }, &handler);
    try std.testing.expectEqual(@as(u32, 0), term.code());
    try std.testing.expect(handler.hits >= 2);
}

test "DirIter.initBorrowed exposes d_ino and openReadOnlyNoAtime reads regular files" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fsx-borrowed-noatime");
    defer scratch.deinit();

    try putBytes(scratch.fd, "alpha.txt", "hello");
    try putBytes(scratch.fd, "beta.txt", "world");

    const st_alpha = try statAtFlags(scratch.fd, "alpha.txt", linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT | linux.AT.STATX_DONT_SYNC, meta_statx_mask);
    try std.testing.expect(st_alpha.isReg());
    try std.testing.expect(st_alpha.ino != 0);

    var buf: [8192]u8 align(8) = undefined;
    var it = DirIter.initBorrowed(scratch.fd, &buf);
    defer it.deinit(gpa);
    var seen_alpha = false;
    var count: usize = 0;
    while (try it.next()) |e| {
        count += 1;
        try std.testing.expect(e.ino != 0);
        if (std.mem.eql(u8, e.name, "alpha.txt")) {
            try std.testing.expectEqual(st_alpha.ino, e.ino);
            seen_alpha = true;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expect(seen_alpha);

    const rfd = try openReadOnlyNoAtime(scratch.fd, "alpha.txt", false);
    defer sys.close(rfd);
    const bytes = try readAll(gpa, rfd, 64);
    defer gpa.free(bytes);
    try std.testing.expectEqualStrings("hello", bytes);
    adviseDontNeed(rfd);
}

test "fgetxattr does not slice past a short buffer" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fsx-xattr-probe");
    defer scratch.deinit();
    const fd = try sys.openat(scratch.fd, "attr", .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true }, 0o600);
    defer sys.close(fd);
    const rc = linux.syscall5(
        .fsetxattr,
        @as(usize, @bitCast(@as(isize, fd))),
        @intFromPtr(@as([*:0]const u8, "user.x")),
        @intFromPtr(@as([*]const u8, "abcd")),
        4,
        0,
    );
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .OPNOTSUPP, .NOSYS, .PERM, .ACCES => return error.SkipZigTest,
        else => return error.TestUnexpectedResult,
    }
    var empty: [0]u8 = .{};
    try std.testing.expectError(error.Range, fgetxattr(fd, "user.x", &empty));
    var short: [2]u8 = undefined;
    try std.testing.expectError(error.Range, fgetxattr(fd, "user.x", &short));
    try std.testing.expectEqual(@as(usize, 4), try fgetxattrLen(fd, "user.x"));
    var buf: [4]u8 = undefined;
    try std.testing.expectEqualStrings("abcd", try fgetxattr(fd, "user.x", &buf));
}

test "dirent names with a slash are refused" {
    try std.testing.expect(direntNameOk("file"));
    try std.testing.expect(direntNameOk("."));
    try std.testing.expect(direntNameOk(".."));
    try std.testing.expect(!direntNameOk(""));
    try std.testing.expect(!direntNameOk("a/b"));
    try std.testing.expect(!direntNameOk("../../.ssh/authorized_keys"));
    var long: [256]u8 = undefined;
    @memset(&long, 'a');
    try std.testing.expect(!direntNameOk(&long));
}

test "xdevCheckable requires both mount id and mount root" {
    const bare: Stat = .{
        .mode = S.IFREG,
        .uid = 0,
        .gid = 0,
        .nlink = 1,
        .size = 0,
        .atime = .{ .sec = 0, .nsec = 0 },
        .mtime = .{ .sec = 0, .nsec = 0 },
        .dev = 1,
        .ino = 2,
    };
    try std.testing.expect(!bare.xdevCheckable());
    var known = bare;
    known.mnt_id_valid = true;
    known.mount_root_known = true;
    known.mnt_id = 7;
    try std.testing.expect(known.xdevCheckable());
    try std.testing.expect(known.sameMount(known));
    var other = known;
    other.mnt_id = 8;
    try std.testing.expect(!known.sameMount(other));
}

test "openBeneath fallback closes the parent once and honors a trailing slash" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fsx-beneath-fallback");
    defer scratch.deinit();
    _ = try sys.call(linux.mkdirat, .{ scratch.fd, "sub", @as(linux.mode_t, 0o755) });
    const made = try sys.openat(scratch.fd, "sub/file", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    sys.close(made);
    const saved = test_force_no_openat2;
    test_force_no_openat2 = true;
    defer test_force_no_openat2 = saved;
    const fd = try openBeneath(scratch.fd, "sub/file", .{ .ACCMODE = .RDONLY }, 0, false);
    defer sys.close(fd);
    _ = try fstat(scratch.fd);
    try std.testing.expectError(error.NotDir, openBeneath(scratch.fd, "sub/file/", .{ .ACCMODE = .RDONLY }, 0, false));
    try std.testing.expectError(error.NotFound, openBeneath(scratch.fd, "sub/missing", .{ .ACCMODE = .RDONLY }, 0, false));
    _ = try fstat(scratch.fd);
    const st = try fstat(scratch.fd);
    if (st.mnt_id_valid) {
        const guarded = try openBeneath(scratch.fd, "sub/file", .{ .ACCMODE = .RDONLY }, 0, true);
        sys.close(guarded);
    } else {
        try std.testing.expectError(error.Unsupported, openBeneath(scratch.fd, "sub/file", .{ .ACCMODE = .RDONLY }, 0, true));
    }
}

test "replaceContents publishes when the pid temporary name is taken" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fsx-replace-tmp");
    defer scratch.deinit();
    const fd = try sys.openat(scratch.fd, "cfg", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    try sys.writeAll(fd, "old\n");
    sys.close(fd);
    const blocked = try std.fmt.allocPrint(gpa, "cfg.tmp.{d}", .{linux.getpid()});
    defer gpa.free(blocked);
    const blocker = try sys.openat(scratch.fd, blocked, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    sys.close(blocker);
    try replaceContents(gpa, scratch.fd, "cfg", "new\n");
    const got = try openRegular(scratch.fd, "cfg", false);
    defer sys.close(got.fd);
    const text = try readAll(gpa, got.fd, 16);
    defer gpa.free(text);
    try std.testing.expectEqualStrings("new\n", text);
}

test "chmodNoFollow fallback does not follow a symlink" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fsx-chmod-symlink");
    defer scratch.deinit();
    const fd = try sys.openat(scratch.fd, "file", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600);
    sys.close(fd);
    _ = try sys.call(linux.symlinkat, .{ "file", scratch.fd, "link" });
    const saved = test_force_no_fchmodat2;
    test_force_no_fchmodat2 = true;
    defer test_force_no_fchmodat2 = saved;
    try std.testing.expectError(error.SymLink, chmodNoFollow(scratch.fd, "link", 0o777));
    try std.testing.expectEqual(@as(u32, 0o600), (try statAt(scratch.fd, "file", false)).perm());
    try chmodNoFollow(scratch.fd, "file", 0o640);
    try std.testing.expectEqual(@as(u32, 0o640), (try statAt(scratch.fd, "file", false)).perm());
}
