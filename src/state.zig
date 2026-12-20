//! Private state files in a directory other users may write, such as /tmp:
//! a file is trusted only when the open descriptor is a regular file owned by
//! this user with one link and no group or other bits; writes go to a fresh
//! file beside it and are renamed over it; a lock file is trusted the same
//! way before it is locked on.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const fsx = @import("fsx.zig");

const Allocator = std.mem.Allocator;
/// The errors of this module's calls: `sys.Error`.
pub const Error = sys.Error;

/// Python's text for the OSError that made the latest `RootLock.acquire`
/// fail, snapshotted before a later close. `path` is empty when Python
/// names no file (a write, flush, or lock on an open descriptor). Absent
/// when the failure was not an operating-system error.
pub const OsFailure = struct { text: []const u8, path: []const u8 };

threadlocal var os_noted: bool = false;
threadlocal var os_text: [128]u8 = undefined;
threadlocal var os_text_len: usize = 0;
threadlocal var os_path: [sys.path_max]u8 = undefined;
threadlocal var os_path_len: usize = 0;

/// The OSError recorded for the latest `RootLock.acquire` on this thread.
/// Null when that acquire has not failed, or failed for a reason that is
/// not an operating-system error. `text` is Python's "[Errno N] ..." line
/// without a filename. `path` is the file that call would name, or empty
/// when it names none, such as a write or a lock on an open descriptor.
///
/// Both slices refer to thread-local storage. The next `RootLock.acquire`
/// on this thread reuses that storage, so copy them before calling it
/// again.
pub fn osFailure() ?OsFailure {
    if (!os_noted) return null;
    return .{ .text = os_text[0..os_text_len], .path = os_path[0..os_path_len] };
}

fn clearOsFailure() void {
    os_noted = false;
    os_text_len = 0;
    os_path_len = 0;
}

fn noteText(text: []const u8, path: ?[]const u8) void {
    const n = @min(text.len, os_text.len);
    @memcpy(os_text[0..n], text[0..n]);
    os_text_len = n;
    if (path) |p| {
        const m = @min(p.len, os_path.len);
        @memcpy(os_path[0..m], p[0..m]);
        os_path_len = m;
    } else os_path_len = 0;
    os_noted = true;
}

fn noted(err: Error, path: ?[]const u8) Error {
    noteText(sys.describe(err), path);
    return err;
}

fn notedUnder(err: Error, root: []const u8, name: []const u8) Error {
    noteText(sys.describe(err), null);
    var n: usize = 0;
    const root_part = if (std.mem.eql(u8, root, "/")) "" else root;
    const parts = [_][]const u8{ root_part, "/", name };
    for (parts) |part| {
        const take = @min(part.len, os_path.len - n);
        @memcpy(os_path[n..][0..take], part[0..take]);
        n += take;
    }
    os_path_len = n;
    return err;
}

/// Regular, owned by `uid`, one link, mode & 0o077 == 0.
pub fn privateOk(st: fsx.Stat, uid: linux.uid_t) bool {
    return st.isReg() and st.uid == uid and st.nlink == 1 and st.mode & 0o077 == 0;
}

/// Open `dir/name` without following a final symbolic link and without
/// blocking on a FIFO; with `create`, make it mode 0600 when absent. Null
/// when it is absent or not private to this user.
pub fn openPrivate(dir: fsx.fd_t, name: []const u8, create: bool) Error!?fsx.fd_t {
    const fd = sys.openat(dir, name, .{
        .ACCMODE = if (create) .RDWR else .RDONLY,
        .CREAT = create,
        .NOFOLLOW = true,
        .NONBLOCK = true,
    }, 0o600) catch |err| switch (err) {
        error.NotFound, error.SymLink => return null,
        else => return err,
    };
    const st = fsx.fstat(fd) catch |err| {
        sys.close(fd);
        return err;
    };
    if (!privateOk(st, sys.getuid())) {
        sys.close(fd);
        return null;
    }
    return fd;
}

/// The state root pre-check `RootLock.acquire` applies: a root that
/// exists and is not a directory once symbolic links are followed is
/// ENOTDIR, a dangling link and a link loop among them, and a missing
/// name passes for makedirs to create. The Python tool reaches its
/// lexists-and-not-isdir line only after its component check has found
/// no symlink, since that check refuses a symlinked root as unsafe
/// first; a symlinked root is not this pre-check's to refuse either
/// way, and RootLock keeps its own NotDir from the open that does not
/// follow it, a known difference in the message alone.
pub fn preflightRoot(root: []const u8) Error!void {
    if (fsx.statAt(fsx.cwd, root, true)) |st| {
        if (st.isDir()) return;
        return error.NotDir;
    } else |_| {}
    // isdir says no; a name that still exists is a link it could not
    // follow, a dangling link among them, and is ENOTDIR.
    if (fsx.statAt(fsx.cwd, root, false)) |_| return error.NotDir else |_| {}
}

fn notDir() Error {
    sys.last_errno = .NOTDIR;
    return error.NotDir;
}

fn openNoFollowDir(parent: fsx.fd_t, name: []const u8) Error!fsx.fd_t {
    return sys.openat(parent, name, .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .NOFOLLOW = true,
        .NONBLOCK = true,
        .CLOEXEC = true,
    }, 0);
}

fn componentRejected(name: []const u8) bool {
    return name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..") or std.mem.indexOfScalar(u8, name, 0) != null;
}

/// Open `name` under `parent`, creating it as `mode` when it is absent.
/// `.`, `..`, NUL, and a symlink are `error.NotDir`.
fn openOrMake(parent: fsx.fd_t, name: []const u8, mode: u32, gid: ?linux.gid_t) Error!fsx.fd_t {
    if (componentRejected(name)) return notDir();
    if (openNoFollowDir(parent, name)) |fd| return fd else |err| switch (err) {
        error.NotFound => {},
        error.SymLink => return notDir(),
        else => |e| return e,
    }
    var zb: [sys.path_max:0]u8 = undefined;
    const zname = try sys.z(&zb, name);
    var made = false;
    while (true) {
        const rc = linux.mkdirat(parent, zname.ptr, mode);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                made = true;
                break;
            },
            .EXIST => break,
            .INTR => continue,
            else => return mapped(rc),
        }
    }
    const fd = openNoFollowDir(parent, name) catch |err| switch (err) {
        error.SymLink => return notDir(),
        else => |e| return e,
    };
    errdefer sys.close(fd);
    if (made) {
        const st = try fsx.fstat(fd);
        if (!st.isDir() or st.uid != linux.geteuid()) return notDir();
        if (gid) |g| if (st.gid != g) {
            try sys.fchown(fd, @bitCast(@as(i32, -1)), g);
        };
        try sys.fchmod(fd, mode);
    }
    return fd;
}

/// Walk `root` from `/` or the current directory. Each component is opened
/// `O_NOFOLLOW|O_DIRECTORY`. Intermediate symlinks are not followed, and
/// `.` / `..` are rejected. On failure, `failed_path` receives the prefix of
/// `root` ending at the failing component.
fn openStateRoot(root: []const u8, mode: u32, gid: ?linux.gid_t, failed_path: *?[]const u8) Error!fsx.fd_t {
    failed_path.* = null;
    const path = RootLock.withoutTrailingSlashes(root);
    if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) {
        failed_path.* = path;
        return notDir();
    }
    const absolute = path[0] == '/';
    var current = try openNoFollowDir(fsx.cwd, if (absolute) "/" else ".");
    var pos: usize = 0;
    while (pos < path.len and path[pos] == '/') pos += 1;
    if (pos == path.len) return current;
    errdefer sys.close(current);
    while (pos < path.len) {
        const slash = std.mem.indexOfScalarPos(u8, path, pos, '/') orelse path.len;
        const comp = path[pos..slash];
        pos = slash;
        while (pos < path.len and path[pos] == '/') pos += 1;
        if (comp.len == 0) continue;
        const next = openOrMake(current, comp, mode, gid) catch |err| {
            failed_path.* = path[0..slash];
            return err;
        };
        sys.close(current);
        current = next;
    }
    return current;
}

fn rootDirOk(st: fsx.Stat) bool {
    if (!st.isDir() or st.uid != linux.geteuid()) return false;
    const group_or_world = (st.mode & 0o022) != 0;
    const sticky = (st.mode & 0o1000) != 0;
    return !group_or_world or sticky;
}

fn ensurePrivateDir(dir: fsx.fd_t, root: []const u8) RootLock.AcquireError!void {
    var st = fsx.fstat(dir) catch |err| return noted(err, root);
    if (!st.isDir() or st.uid != linux.geteuid()) return error.NotPrivateDir;
    // A directory this user owns is tightened before any lock file is created.
    // Sticky world-writable directories (a caller's own /tmp) stay as they are.
    if ((st.mode & 0o022) != 0 and (st.mode & 0o1000) == 0) {
        const mode = (st.mode & 0o7777) & ~@as(u32, 0o022);
        sys.fchmod(dir, mode) catch |err| return noted(err, root);
        st = fsx.fstat(dir) catch |err| return noted(err, root);
    }
    if (!rootDirOk(st)) return error.NotPrivateDir;
}

/// `error.TimedOut` when another holder kept the lock past the timeout.
pub const LockError = Error || error{TimedOut};

/// The errors of `lockExclusiveCancel`: `LockError`, or `error.Canceled`
/// when `cancel` is set while waiting.
pub const LockCancelError = LockError || error{Canceled};

/// flock(LOCK_EX) on `fd`, giving up after `timeout_ms` when one is given.
/// The timeout is u64 milliseconds, wide enough for the seconds callers
/// like flock -w take: the largest a tool passes is 999_999_999 seconds,
/// whose milliseconds a u32 could not hold. The deadline is read from
/// the monotonic clock. A signal that cuts a sleep short does not
/// consume the whole wait: the next check looks at the clock again. A
/// failure other than contention is the flock error, with its errno in
/// `sys.last_errno`.
pub fn lockExclusive(fd: fsx.fd_t, timeout_ms: ?u64) LockError!void {
    return lockExclusiveCancel(fd, timeout_ms, null) catch |err| switch (err) {
        error.Canceled => unreachable,
        else => |e| return e,
    };
}

/// Like `lockExclusive`, also stopping with `error.Canceled` if `cancel`
/// becomes true while waiting.
pub fn lockExclusiveCancel(fd: fsx.fd_t, timeout_ms: ?u64, cancel: ?*const std.atomic.Value(bool)) LockCancelError!void {
    const deadline: ?i64 = if (timeout_ms) |ms| nowMs() + @as(i64, @intCast(ms)) else null;
    if (deadline == null and cancel == null) {
        _ = try lockCall(lock_ops.flock, .{ fd, @as(i32, std.posix.LOCK.EX) });
        return;
    }
    while (true) {
        if (cancel) |c| if (c.load(.seq_cst)) return error.Canceled;
        const rc = lock_ops.flock(fd, std.posix.LOCK.EX | std.posix.LOCK.NB);
        switch (linux.errno(rc)) {
            .SUCCESS => return,
            .INTR => continue,
            .AGAIN => {},
            else => return mapped(rc),
        }
        var sleep_ms: i64 = 20;
        if (deadline) |dl| {
            const left = dl - nowMs();
            if (left <= 0) return error.TimedOut;
            sleep_ms = @min(left, 20);
        }
        var ts: linux.timespec = .{ .sec = 0, .nsec = @intCast(sleep_ms * std.time.ns_per_ms) };
        _ = linux.nanosleep(&ts, null);
    }
}

/// The contents of `dir/name` when the file is private to this user and no
/// larger than `limit`; null otherwise.
pub fn readPrivate(gpa: Allocator, dir: fsx.fd_t, name: []const u8, limit: usize) (Error || Allocator.Error)!?[]u8 {
    const fd = (try openPrivate(dir, name, false)) orelse return null;
    defer sys.close(fd);
    return fsx.readAll(gpa, fd, limit) catch |err| switch (err) {
        error.StreamTooLong => null,
        else => |e| return e,
    };
}

/// Create `dir/name` with `bytes` at exactly `mode`, never replacing an
/// existing name: the create is O_EXCL with O_NOFOLLOW, an existing
/// name is `error.Exists`, and the mode is set on the descriptor so the
/// umask cannot bite it. The name is created and closed in one step;
/// nothing is renamed, so another name's file is never touched. A
/// symbolic link at the name is refused without being followed, as
/// `openPrivate` refuses one. The descriptor is closed once on every
/// path. A failed close is returned with
/// `sys.last_errno` set to its errno. The created name is left in place
/// on a failed close, and on a failed fchmod or write: nothing unlinks
/// it. A write lost on NFS may be reported only by the close. A close
/// that EINTR interrupts is not retried, as Linux has freed the
/// descriptor, and is not an error, as `sys.result` treats EINTR. A
/// close that only releases the descriptor after an earlier error
/// ignores its result, so `sys.last_errno` stays that error's errno.
pub fn createPrivateAt(dir: fsx.fd_t, name: []const u8, bytes: []const u8, mode: u32) Error!void {
    const fd = try sys.openat(dir, name, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .NONBLOCK = true }, 0o600);
    var open = true;
    defer {
        if (open) {
            // The error being returned keeps its errno.
            const saved = sys.last_errno;
            defer sys.last_errno = saved;
            _ = write_ops.close(fd);
        }
    }
    try sys.fchmod(fd, mode);
    try sys.writeAll(fd, bytes);
    open = false;
    _ = try sys.result(write_ops.close(fd));
}

/// Replace `dir/name` with `bytes`: written beside `name` with mode 0600,
/// flushed with fsync and closed, then renamed over the name. The
/// temporary name is `.NAME.PID.RANDOM.tmp` when that fits in one path
/// component, and `.PID.RANDOM.tmp` when the name would make it longer.
/// A failed write, fchmod, fsync or close is returned with `sys.last_errno`
/// set to its errno; the name is left as it was and the temporary file is
/// removed. A write lost on NFS may be reported only by the close. The
/// descriptor is closed once on every path. A close that EINTR
/// interrupts is not retried, as Linux has freed the descriptor, and is
/// not an error, as `sys.result` treats EINTR; the fsync before it has
/// already flushed the bytes.
pub fn writePrivate(gpa: Allocator, dir: fsx.fd_t, name: []const u8, bytes: []const u8) (Error || Allocator.Error)!void {
    const tag = try fsx.tempTag(gpa);
    defer gpa.free(tag);
    const tmp = try fsx.tempBeside(gpa, name, tag);
    defer gpa.free(tmp);
    const fd = try sys.openat(dir, tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true }, 0o600);
    var open = true;
    var done = false;
    defer {
        if (open) _ = write_ops.close(fd);
        if (!done) {
            // The error being returned keeps its errno.
            const saved = sys.last_errno;
            defer sys.last_errno = saved;
            sys.unlinkat(dir, tmp, 0) catch {};
        }
    }
    try sys.writeAll(fd, bytes);
    try sys.fchmod(fd, 0o600);
    _ = try lockCall(write_ops.fsync, .{fd});
    open = false;
    _ = try sys.result(write_ops.close(fd));
    try sys.renameat(dir, tmp, dir, name);
    // The new name is visible. A failed directory fsync must not unlink it.
    done = true;
    _ = try lockCall(write_ops.dir_fsync, .{dir});
}

/// Raw results of the calls `writePrivate` makes on its temporary file
/// (`fsync` and `close`) and of the close `createPrivateAt` checks on
/// the file it creates. Replaceable in the same builds as `lock_ops`;
/// constant real calls in any other build.
pub const WriteOps = struct {
    fsync: *const fn (fd: fsx.fd_t) usize = realFsync,
    dir_fsync: *const fn (fd: fsx.fd_t) usize = realFsync,
    close: *const fn (fd: fsx.fd_t) usize = realClose,
};

var test_write_ops: WriteOps = .{};
const real_write_ops: WriteOps = .{};
/// The calls in use. A replaceable build may assign through it
/// (`write_ops.* = ...`); any other build points it at constant real calls.
pub const write_ops = if (@import("atomic.zig").replaceable) &test_write_ops else &real_write_ops;

fn realFsync(fd: fsx.fd_t) usize {
    return linux.fsync(fd);
}
fn realClose(fd: fsx.fd_t) usize {
    return linux.close(fd);
}

test "createPrivateAt creates without clobbering" {
    const gpa = std.testing.allocator;
    var pb: [sys.path_max]u8 = undefined;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const base = try std.mem.print(&pb, "{s}/.zig-cache/zig-common-create-at-{d}", .{ cwd, linux.getpid() });
    defer fsx.deleteTree(gpa, fsx.cwd, base) catch {};
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, base)).ptr, 0o700);
    const d = try fsx.openDir(fsx.cwd, base, false);
    defer sys.close(d);

    // a fresh name at an exact mode under a restrictive umask
    const old: u32 = @intCast(linux.syscall1(.umask, 0o077));
    defer _ = linux.syscall1(.umask, old);
    try createPrivateAt(d, "new", "bytes\n", 0o644);
    try std.testing.expectEqual(@as(u32, 0o644), (try fsx.statAt(d, "new", false)).perm());

    // an existing name is refused with its bytes untouched
    try std.testing.expectError(error.Exists, createPrivateAt(d, "new", "second\n", 0o600));
    const f = try fsx.openRegular(d, "new", false);
    defer sys.close(f.fd);
    const got = try fsx.readAll(gpa, f.fd, 100);
    defer gpa.free(got);
    try std.testing.expectEqualStrings("bytes\n", got);

    // a symbolic link at the name is refused, not followed
    _ = linux.symlinkat("new", d, (try sys.z(&zb, "link")).ptr);
    try std.testing.expectError(error.Exists, createPrivateAt(d, "link", "x\n", 0o600));

    // a name under a directory the caller already holds is created there
    var nb: [sys.path_max]u8 = undefined;
    const nested_name = try std.mem.print(&nb, "{s}/nested", .{base});
    try createPrivateAt(fsx.cwd, nested_name, "n\n", 0o600);
    const nested = try fsx.openRegular(fsx.cwd, nested_name, false);
    defer sys.close(nested.fd);
    try std.testing.expectEqual(@as(u32, 0o600), nested.stat.perm());
}

test "a file that is not private is not read" {
    const gpa = std.testing.allocator;
    var pb: [sys.path_max]u8 = undefined;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const base = try std.mem.print(&pb, "{s}/.zig-cache/zig-common-state-{d}", .{ cwd, linux.getpid() });
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, base)).ptr, 0o700);
    const d = try fsx.openDir(fsx.cwd, base, false);
    defer {
        fsx.deleteTree(gpa, fsx.cwd, base) catch {};
        sys.close(d);
    }
    try writePrivate(gpa, d, "c.json", "{\"v\":1}\n");
    const got = (try readPrivate(gpa, d, "c.json", 1024)).?;
    defer gpa.free(got);
    try std.testing.expectEqualStrings("{\"v\":1}\n", got);
    try std.testing.expect((try readPrivate(gpa, d, "c.json", 3)) == null);

    const f = (try openPrivate(d, "c.json", false)).?;
    try sys.fchmod(f, 0o644);
    sys.close(f);
    try std.testing.expect((try readPrivate(gpa, d, "c.json", 1024)) == null);
    try std.testing.expect((try readPrivate(gpa, d, "absent", 1024)) == null);

    const lk = (try openPrivate(d, "c.json.lock", true)).?;
    defer sys.close(lk);
    try lockExclusive(lk, 100);
}

test "writePrivate handles nested names under the opened directory" {
    const gpa = std.testing.allocator;
    var pb: [sys.path_max]u8 = undefined;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const base = try std.mem.print(&pb, "{s}/.zig-cache/zig-common-state-nested-{d}", .{ cwd, linux.getpid() });
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, base)).ptr, 0o700);
    const d = try fsx.openDir(fsx.cwd, base, false);
    defer {
        fsx.deleteTree(gpa, fsx.cwd, base) catch {};
        sys.close(d);
    }
    _ = linux.mkdirat(d, (try sys.z(&zb, "sub")).ptr, 0o700);

    try writePrivate(gpa, d, "sub/c.json", "{\"v\":2}\n");
    const got = (try readPrivate(gpa, d, "sub/c.json", 1024)).?;
    defer gpa.free(got);
    try std.testing.expectEqualStrings("{\"v\":2}\n", got);
}

test "writePrivate stores a name its own temporary file alone would overflow" {
    const gpa = std.testing.allocator;
    var pb: [sys.path_max]u8 = undefined;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const base = try std.mem.print(&pb, "{s}/.zig-cache/zig-common-state-long-{d}", .{ cwd, linux.getpid() });
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, base)).ptr, 0o700);
    const d = try fsx.openDir(fsx.cwd, base, false);
    defer {
        fsx.deleteTree(gpa, fsx.cwd, base) catch {};
        sys.close(d);
    }

    // 240 bytes fits in one path component. Adding a pid and a random
    // suffix on top overflows that component for any pid width.
    var name_buf: [240]u8 = undefined;
    @memset(&name_buf, 's');
    const name = &name_buf;
    try writePrivate(gpa, d, name, "state\n");
    const got = (try readPrivate(gpa, d, name, 64)).?;
    defer gpa.free(got);
    try std.testing.expectEqualStrings("state\n", got);
    try std.testing.expectEqual(@as(u32, 0o600), (try fsx.statAt(d, name, false)).perm());

    var long_buf: [255]u8 = undefined;
    @memset(&long_buf, 'u');
    try writePrivate(gpa, d, &long_buf, "edge\n");
    const edge = (try readPrivate(gpa, d, &long_buf, 64)).?;
    defer gpa.free(edge);
    try std.testing.expectEqualStrings("edge\n", edge);

    var too_buf: [256]u8 = undefined;
    @memset(&too_buf, 't');
    try std.testing.expectError(error.NameTooLong, writePrivate(gpa, d, &too_buf, "nope\n"));
    try std.testing.expectError(error.NameTooLong, readPrivate(gpa, d, &too_buf, 64));

    var it = try fsx.DirIter.init(gpa, d);
    defer it.deinit(gpa);
    var seen: usize = 0;
    while (try it.next()) |e| {
        seen += 1;
        try std.testing.expect(e.name[0] != '.');
    }
    try std.testing.expectEqual(@as(usize, 2), seen);
}

fn onUsr1(_: linux.SIG) callconv(.c) void {}

test "lockExclusive waits out the timeout while signals arrive" {
    const gpa = std.testing.allocator;
    var pb: [sys.path_max]u8 = undefined;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const base = try std.mem.print(&pb, "{s}/.zig-cache/zig-common-locktime-{d}", .{ cwd, linux.getpid() });
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, base)).ptr, 0o700);
    const d = try fsx.openDir(fsx.cwd, base, false);
    defer {
        fsx.deleteTree(gpa, fsx.cwd, base) catch {};
        sys.close(d);
    }
    const held = try sys.openat(d, "L", .{ .ACCMODE = .RDWR, .CREAT = true }, 0o600);
    defer sys.close(held);
    const waiter = try sys.openat(d, "L", .{ .ACCMODE = .RDWR }, 0);
    defer sys.close(waiter);
    _ = try sys.call(linux.flock, .{ held, std.posix.LOCK.EX });
    defer _ = linux.flock(held, std.posix.LOCK.UN);

    const handler: linux.Sigaction = .{ .handler = .{ .handler = &onUsr1 }, .mask = linux.sigemptyset(), .flags = 0 };
    var prev: linux.Sigaction = undefined;
    _ = linux.sigaction(.USR1, &handler, &prev);
    defer _ = linux.sigaction(.USR1, &prev, null);
    const Ping = struct {
        var go = std.atomic.Value(bool).init(false);
        fn once() void {
            while (!go.load(.acquire)) std.atomic.spinLoopHint();
            _ = linux.kill(linux.getpid(), .USR1);
        }
    };
    Ping.go.store(false, .release);
    const ping = try std.Thread.spawn(.{}, Ping.once, .{});
    defer ping.join();
    const timeout_ms: u64 = 30;
    var t0: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &t0);
    Ping.go.store(true, .release);
    try std.testing.expectError(error.TimedOut, lockExclusive(waiter, timeout_ms));
    var t1: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &t1);
    const ms = (t1.sec - t0.sec) * 1000 + @divTrunc(t1.nsec - t0.nsec, 1_000_000);
    try std.testing.expect(ms + 1 >= timeout_ms);
}

test "a lock that fails reports its errno, with or without a timeout" {
    for ([_]?u64{ null, 0, 50 }) |timeout| {
        sys.last_errno = .SUCCESS;
        try std.testing.expectError(error.InvalidArgument, lockExclusive(-1, timeout));
        try std.testing.expectEqualStrings("[Errno 9] Bad file descriptor", sys.describe(error.InvalidArgument));
    }
}

test "lockExclusive takes the timeout flock -w seconds give" {
    const gpa = std.testing.allocator;
    var pb: [sys.path_max]u8 = undefined;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const base = try std.mem.print(&pb, "{s}/.zig-cache/zig-common-locku64-{d}", .{ cwd, linux.getpid() });
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, base)).ptr, 0o700);
    const d = try fsx.openDir(fsx.cwd, base, false);
    defer {
        fsx.deleteTree(gpa, fsx.cwd, base) catch {};
        sys.close(d);
    }

    // the 999_999_999 seconds a tool may pass, as milliseconds: wider
    // than a u32 holds, and with the lock free it returns at once
    const fd1 = try sys.openat(d, "L", .{ .ACCMODE = .RDWR, .CREAT = true }, 0o600);
    defer sys.close(fd1);
    try lockExclusive(fd1, 999_999_999 * std.time.ms_per_s);

    // with the lock held, a timeout past u32 range still waits for the
    // release instead of wrapping to a deadline already past
    const fd2 = try sys.openat(d, "L", .{ .ACCMODE = .RDWR }, 0);
    defer sys.close(fd2);
    const Holder = struct {
        var fd: fsx.fd_t = -1;
        fn letGo() void {
            var ts: linux.timespec = .{ .sec = 0, .nsec = 20 * std.time.ns_per_ms };
            _ = linux.nanosleep(&ts, null);
            _ = linux.flock(fd, std.posix.LOCK.UN);
        }
    };
    Holder.fd = fd1;
    const thread = try std.Thread.spawn(.{}, Holder.letGo, .{});
    thread.join();
    try lockExclusive(fd2, 500_000_000 * std.time.ms_per_s);
    _ = linux.flock(fd2, std.posix.LOCK.UN);
}

// ---- the state-root lock: a flock gate and a POSIX record lock -------------

/// A state root's lock. The flock gate excludes processes on one kernel; an
/// open-file-description lock (`F_OFD_*`) on a separate sidecar excludes
/// nodes where the filesystem keeps byte-range locks coherent. The OFD lock
/// is tied to `posix`, so closing some other descriptor for the same inode
/// does not drop it. It is released on `posix` before the gate. Neither file is
/// ever unlinked.
///
/// Others may be able to write the state root. The root is opened without
/// following a symbolic link as its last component, both files through its
/// descriptor without following one at their names, and each is trusted
/// only as a regular file of this user with one link: a FIFO planted at a
/// name is never opened, and the file behind a planted hard link, or a file
/// another user owns, is never truncated.
pub const RootLock = struct {
    /// STATE_ROOT/.lock, with the flock held.
    gate: fsx.fd_t,
    /// STATE_ROOT/.lock.posix, with the record lock held.
    posix: fsx.fd_t,
    /// The process that took the lock. A forked child that releases it only
    /// closes its descriptors: unlocking the shared gate would drop the
    /// parent's lock.
    owner: linux.pid_t,

    /// The errors of `acquire`, beside the `sys.Error` of a failed call.
    /// `error.OutOfMemory` stays in the set with the `gpa` argument; it is
    /// not returned.
    pub const AcquireError = Error || error{
        /// Another holder kept a lock past `timeout_ms`.
        Busy,
        /// STATE_ROOT/.lock.posix is not a regular file of this user with
        /// one link.
        NotPrivate,
        /// STATE_ROOT/.lock is not a regular file of this user with one link.
        GateNotPrivate,
        /// STATE_ROOT is not a directory owned by this user, or group/other
        /// can write it and the sticky bit is clear.
        NotPrivateDir,
        OutOfMemory,
    };

    const gate_name = ".lock";
    const sidecar_name = ".lock.posix";

    fn takeFlock(fd: fsx.fd_t, deadline_ms: ?i64) AcquireError!void {
        const d = deadline_ms orelse {
            _ = lockCall(lock_ops.flock, .{ fd, @as(i32, std.posix.LOCK.EX) }) catch |err| return noted(err, null);
            return;
        };
        while (true) {
            const rc = lock_ops.flock(fd, std.posix.LOCK.EX | std.posix.LOCK.NB);
            switch (linux.errno(rc)) {
                .SUCCESS => return,
                .INTR => continue,
                .AGAIN, .ACCES => {},
                else => return noted(mapped(rc), null),
            }
            if (try pause(d)) return error.Busy;
        }
    }

    fn takeRecord(fd: fsx.fd_t, deadline_ms: ?i64) AcquireError!void {
        var fl: linux.Flock = std.mem.zeroes(linux.Flock);
        fl.type = linux.F.WRLCK;
        fl.whence = 0; // SEEK_SET, offset 0, length 0: the whole file
        const cmd: i32 = if (deadline_ms == null) linux.F.OFD_SETLKW else linux.F.OFD_SETLK;
        while (true) {
            const rc = lock_ops.fcntl(fd, cmd, @intFromPtr(&fl));
            switch (linux.errno(rc)) {
                .SUCCESS => return,
                .INTR => continue,
                .AGAIN, .ACCES => if (deadline_ms) |d| {
                    if (try pause(d)) return error.Busy;
                } else {
                    // F_SETLKW does not treat these as contention. Return the
                    // mapped error so describe agrees with the snapshot:
                    // EAGAIN is Unexpected, EACCES is AccessDenied.
                    return noted(mapped(rc), null);
                },
                else => return noted(mapped(rc), null),
            }
        }
    }

    /// True once the deadline has passed; otherwise sleeps up to 20 ms.
    fn pause(deadline_ms: i64) Error!bool {
        const left = deadline_ms - nowMs();
        if (left <= 0) return true;
        var ts: linux.timespec = .{ .sec = 0, .nsec = @intCast(@min(left, 20) * std.time.ns_per_ms) };
        _ = linux.nanosleep(&ts, null);
        return false;
    }

    /// Lock STATE_ROOT/.lock and STATE_ROOT/.lock.posix, waiting up to
    /// `timeout_ms` (null: no limit). The gate then records this pid.
    ///
    /// STATE_ROOT is created when absent. Every component is opened
    /// O_DIRECTORY|O_NOFOLLOW; `.`, `..`, and any symlink are NotDir.
    /// The directory must be owned by this user and must not be group- or
    /// world-writable unless it is sticky. Each lock file is opened relative to
    /// that descriptor with O_NOFOLLOW, created mode 0600, only when its name
    /// is absent or a regular file of this user with one link, and its
    /// descriptor must be that file. An accepted descriptor is tightened to
    /// mode 0600. The gate is checked again once both locks are held, right
    /// before it is truncated. Allocates nothing; `gpa` stays for source
    /// compatibility.
    pub fn acquire(gpa: Allocator, state_root: []const u8, timeout_ms: ?u32) AcquireError!RootLock {
        _ = gpa;
        const root = withoutTrailingSlashes(state_root);
        sys.last_errno = .SUCCESS;
        clearOsFailure();
        preflightRoot(root) catch |err| return noted(err, root);
        var failed_path: ?[]const u8 = null;
        const dir = openStateRoot(root, 0o700, null, &failed_path) catch |err| return noted(err, failed_path orelse root);
        defer sys.close(dir);
        return acquireFd(dir, root, timeout_ms);
    }

    /// The lock files of an already-open state directory. `dir` stays open:
    /// the returned lock holds the two file descriptors, not `dir`. `root`
    /// is the path named in an error.
    pub fn acquireFd(dir: fsx.fd_t, root: []const u8, timeout_ms: ?u32) AcquireError!RootLock {
        try ensurePrivateDir(dir, root);
        const deadline: ?i64 = if (timeout_ms) |t| nowMs() + t else null;
        const gate = (try openLockFile(dir, root, gate_name, realOpenLock)) orelse return error.GateNotPrivate;
        errdefer sys.close(gate);
        try takeFlock(gate, deadline);
        const posix = (try openLockFile(dir, root, sidecar_name, lock_ops.open_sidecar)) orelse return error.NotPrivate;
        errdefer sys.close(posix);
        try takeRecord(posix, deadline);
        if (!try isSoleLink(dir, root, gate_name, gate)) return error.GateNotPrivate;
        _ = lockCall(lock_ops.ftruncate, .{ gate, @as(i64, 0) }) catch |err| return noted(err, null);
        var buf: [24]u8 = undefined;
        const line = std.mem.print(&buf, "{d}\n", .{linux.getpid()}) catch unreachable;
        const n = lockCall(lock_ops.write, .{ gate, line }) catch |err| return noted(err, null);
        if (n != line.len) return noted(error.NoSpace, null);
        return .{ .gate = gate, .posix = posix, .owner = linux.getpid() };
    }

    /// `dir/name` opened read-write through `open`; null unless the name is
    /// absent or a regular file of this user with one link before the open,
    /// so a FIFO, device or symbolic link there is never opened, and the
    /// descriptor is that file after it.
    fn openLockFile(dir: fsx.fd_t, root: []const u8, name: [:0]const u8, open: *const fn (dir: fsx.fd_t, name: [*:0]const u8) usize) Error!?fsx.fd_t {
        if (fsx.statAt(dir, name, false)) |st| {
            if (!st.isReg() or st.nlink != 1 or st.uid != linux.geteuid()) return null;
        } else |err| switch (err) {
            error.NotFound => {},
            else => |e| return notedUnder(e, root, name),
        }
        const fd: fsx.fd_t = @intCast(lockCall(open, .{ dir, name.ptr }) catch |err| switch (err) {
            error.SymLink, error.IsDir => return null,
            else => |e| return notedUnder(e, root, name),
        });
        errdefer sys.close(fd);
        if (try isSoleLink(dir, root, name, fd)) {
            sys.fchmod(fd, 0o600) catch |err| return noted(err, null);
            return fd;
        }
        sys.close(fd);
        return null;
    }

    /// Whether `fd` is a regular file of this user whose one link is
    /// `dir/name`. The name is looked up as well as the descriptor: a
    /// planted hard link unlinked while the lock is awaited leaves the
    /// descriptor on the other name's file, with one link.
    fn isSoleLink(dir: fsx.fd_t, root: []const u8, name: []const u8, fd: fsx.fd_t) Error!bool {
        const st = fsx.fstat(fd) catch |err| return noted(err, null);
        if (!st.isReg() or st.nlink != 1 or st.uid != linux.geteuid()) return false;
        const at = fsx.statAt(dir, name, false) catch |err| switch (err) {
            error.NotFound => return false,
            else => |e| return notedUnder(e, root, name),
        };
        return at.dev == st.dev and at.ino == st.ino and at.nlink == 1;
    }

    /// A trailing slash makes the kernel follow a final symbolic link even
    /// under O_NOFOLLOW. "/" stays "/".
    fn withoutTrailingSlashes(path: []const u8) []const u8 {
        const trimmed = std.mem.trimEnd(u8, path, "/");
        return if (trimmed.len == 0 and path.len != 0) "/" else trimmed;
    }

    /// Unlock the record lock, close its descriptor, then unlock and close
    /// the gate. Both descriptors are closed whatever an unlock returns; a
    /// forked child only closes them. The first unlock error is returned
    /// after both closes, as Python's release lets the OSError out, and
    /// `sys.last_errno` holds that error's errno, not a later one's.
    pub fn release(l: RootLock) sys.Error!void {
        var first: ?sys.Error = null;
        var first_errno: linux.E = .SUCCESS;
        if (linux.getpid() == l.owner) {
            var fl: linux.Flock = std.mem.zeroes(linux.Flock);
            fl.type = linux.F.UNLCK;
            _ = lockCall(lock_ops.fcntl, .{ l.posix, linux.F.OFD_SETLK, @intFromPtr(&fl) }) catch |err| {
                first = err;
                first_errno = sys.last_errno;
            };
        }
        sys.close(l.posix);
        if (linux.getpid() == l.owner) {
            _ = lockCall(lock_ops.flock, .{ l.gate, std.posix.LOCK.UN }) catch |err| {
                if (first == null) {
                    first = err;
                    first_errno = sys.last_errno;
                }
            };
        }
        sys.close(l.gate);
        if (first) |err| {
            sys.last_errno = first_errno;
            return err;
        }
    }
};

/// The calls RootLock makes, as raw system-call results. Replaceable in the
/// same builds as atomic.ops (this library's tests, a tool's -Dtest-ops
/// artifact); constant real calls in any other build.
pub const LockOps = struct {
    flock: *const fn (fd: fsx.fd_t, op: i32) usize = realFlock,
    fcntl: *const fn (fd: fsx.fd_t, cmd: i32, arg: usize) usize = realFcntl,
    ftruncate: *const fn (fd: fsx.fd_t, len: i64) usize = realFtruncate,
    write: *const fn (fd: fsx.fd_t, bytes: []const u8) usize = realWrite,
    open_sidecar: *const fn (dir: fsx.fd_t, name: [*:0]const u8) usize = realOpenLock,
};

var test_lock_ops: LockOps = .{};
const real_lock_ops: LockOps = .{};
/// The calls in use. A replaceable build may assign through it
/// (`lock_ops.* = ...`); any other build points it at constant real calls.
pub const lock_ops = if (@import("atomic.zig").replaceable) &test_lock_ops else &real_lock_ops;

fn realFlock(fd: fsx.fd_t, op: i32) usize {
    return linux.flock(fd, op);
}
fn realFcntl(fd: fsx.fd_t, cmd: i32, arg: usize) usize {
    return linux.fcntl(fd, cmd, arg);
}
fn realFtruncate(fd: fsx.fd_t, len: i64) usize {
    return linux.ftruncate(fd, len);
}
fn realWrite(fd: fsx.fd_t, bytes: []const u8) usize {
    return linux.write(fd, bytes.ptr, bytes.len);
}
fn realOpenLock(dir: fsx.fd_t, name: [*:0]const u8) usize {
    return linux.openat(dir, name, .{ .ACCMODE = .RDWR, .CREAT = true, .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, 0o600);
}

/// One of `lock_ops` or `write_ops`, retrying on EINTR.
fn lockCall(f: anytype, args: anytype) Error!usize {
    while (true) {
        if (try sys.result(@call(.auto, f, args))) |rc| return rc;
    }
}

fn mapped(rc: usize) Error {
    _ = sys.result(rc) catch |e| return e;
    return error.Unexpected;
}

fn nowMs() i64 {
    return @import("time.zig").monotonicMs();
}

test "the state root preflight matches lexists and isdir" {
    const gpa = std.testing.allocator;
    var pb: [sys.path_max]u8 = undefined;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const base = try std.mem.print(&pb, "{s}/.zig-cache/zig-common-preflight-{d}", .{ cwd, linux.getpid() });
    defer fsx.deleteTree(gpa, fsx.cwd, base) catch {};
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, base)).ptr, 0o700);
    const dir = try fsx.openDir(fsx.cwd, base, false);
    defer sys.close(dir);

    const fd = try sys.openat(dir, "plain", .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
    sys.close(fd);
    _ = linux.mkdirat(dir, (try sys.z(&zb, "real")).ptr, 0o700);
    _ = linux.symlinkat("real", dir, (try sys.z(&zb, "link-dir")).ptr);
    _ = linux.symlinkat("plain", dir, (try sys.z(&zb, "link-file")).ptr);
    _ = linux.symlinkat("nowhere", dir, (try sys.z(&zb, "link-dangling")).ptr);
    _ = linux.symlinkat("link-loop", dir, (try sys.z(&zb, "link-loop")).ptr);

    var nb: [sys.path_max]u8 = undefined;
    const at = struct {
        fn at(b: []const u8, name: []const u8, out: *[sys.path_max]u8) []const u8 {
            return std.fmt.bufPrint(out, "{s}/{s}", .{ b, name }) catch unreachable;
        }
    };

    // accepted: a directory, a missing name that makedirs will create,
    // and a link to a directory, which the expression in isolation
    // follows as isdir does. A symlinked root never reaches this line
    // in the Python tool, whose component check refuses it as unsafe
    // first, and RootLock refuses it after the pre-check with NotDir.
    try preflightRoot(at.at(base, "real", &nb));
    try preflightRoot(at.at(base, "link-dir", &nb));
    try preflightRoot(at.at(base, "absent", &nb));

    // refused with ENOTDIR: a file, a link to a file, a dangling link
    // and a link loop, all lexists-true and isdir-false
    try std.testing.expectError(error.NotDir, preflightRoot(at.at(base, "plain", &nb)));
    try std.testing.expectError(error.NotDir, preflightRoot(at.at(base, "link-file", &nb)));
    try std.testing.expectError(error.NotDir, preflightRoot(at.at(base, "link-dangling", &nb)));
    try std.testing.expectError(error.NotDir, preflightRoot(at.at(base, "link-loop", &nb)));
}

test "lock filenames are joined to every state-root spelling without allocation" {
    try std.testing.expectEqual(error.Unexpected, notedUnder(error.Unexpected, "/", ".lock.posix"));
    var failure = osFailure() orelse unreachable;
    try std.testing.expectEqualStrings("/.lock.posix", failure.path);

    try std.testing.expectEqual(error.Unexpected, notedUnder(error.Unexpected, ".lock", ".lock"));
    failure = osFailure() orelse unreachable;
    try std.testing.expectEqualStrings(".lock/.lock", failure.path);
}

test "RootLock refuses a non-directory state root with NotDir" {
    const gpa = std.testing.allocator;
    var pb: [sys.path_max]u8 = undefined;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const base = try std.mem.print(&pb, "{s}/.zig-cache/zig-common-rootfile-{d}", .{ cwd, linux.getpid() });
    defer fsx.deleteTree(gpa, fsx.cwd, base) catch {};
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, base)).ptr, 0o700);

    // a regular file as the root
    const file_root = try std.fmt.allocPrint(gpa, "{s}/file-root", .{base});
    defer gpa.free(file_root);
    const fd = try sys.openat(fsx.cwd, file_root, .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
    sys.close(fd);
    try std.testing.expectError(error.NotDir, RootLock.acquire(gpa, file_root, 0));
    var failure = osFailure() orelse unreachable;
    try std.testing.expectEqualStrings(file_root, failure.path);
    try std.testing.expectEqualStrings("[Errno 20] Not a directory", failure.text);

    // a dangling symbolic link as the root
    const dangling_root = try std.fmt.allocPrint(gpa, "{s}/dangling-root", .{base});
    defer gpa.free(dangling_root);
    _ = linux.symlinkat("nowhere", fsx.cwd, (try sys.z(&zb, dangling_root)).ptr);
    try std.testing.expectError(error.NotDir, RootLock.acquire(gpa, dangling_root, 0));
    failure = osFailure() orelse unreachable;
    try std.testing.expectEqualStrings(dangling_root, failure.path);
    try std.testing.expectEqualStrings("[Errno 20] Not a directory", failure.text);

    // A path through a symlink is refused without creating children under it,
    // naming the failing symlink ancestor.
    const nested_root = try std.fmt.allocPrint(gpa, "{s}/child/grandchild", .{dangling_root});
    defer gpa.free(nested_root);
    try std.testing.expectError(error.NotDir, RootLock.acquire(gpa, nested_root, 0));
    failure = osFailure() orelse unreachable;
    try std.testing.expectEqualStrings(dangling_root, failure.path);
    try std.testing.expectEqualStrings("[Errno 20] Not a directory", failure.text);
    const dot = try std.fmt.allocPrint(gpa, "{s}/.", .{base});
    defer gpa.free(dot);
    const dotdot = try std.fmt.allocPrint(gpa, "{s}/..", .{base});
    defer gpa.free(dotdot);
    try std.testing.expectError(error.NotDir, RootLock.acquire(gpa, dot, 0));
    try std.testing.expectError(error.NotDir, RootLock.acquire(gpa, dotdot, 0));

    // a symbolic-link loop as the root
    const loop_root = try std.fmt.allocPrint(gpa, "{s}/loop-root", .{base});
    defer gpa.free(loop_root);
    _ = linux.symlinkat("loop-root", fsx.cwd, (try sys.z(&zb, loop_root)).ptr);
    try std.testing.expectError(error.NotDir, RootLock.acquire(gpa, loop_root, 0));
    failure = osFailure() orelse unreachable;
    try std.testing.expectEqualStrings(loop_root, failure.path);
    try std.testing.expectEqualStrings("[Errno 20] Not a directory", failure.text);

    // a symlink to a directory as the root: the Python tool refuses it
    // as unsafe through its component check, RootLock with the NotDir
    // of the open that does not follow it, and neither accepts it
    const real_root = try std.fmt.allocPrint(gpa, "{s}/real-root", .{base});
    defer gpa.free(real_root);
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, real_root)).ptr, 0o700);
    const link_root = try std.fmt.allocPrint(gpa, "{s}/link-root", .{base});
    defer gpa.free(link_root);
    _ = linux.symlinkat("real-root", fsx.cwd, (try sys.z(&zb, link_root)).ptr);
    try std.testing.expectError(error.NotDir, RootLock.acquire(gpa, link_root, 0));
    failure = osFailure() orelse unreachable;
    try std.testing.expectEqualStrings(link_root, failure.path);
    try std.testing.expectEqualStrings("[Errno 20] Not a directory", failure.text);
}

test "writePrivate keeps a renamed file when the directory sync fails" {
    const gpa = std.testing.allocator;
    var pb: [sys.path_max]u8 = undefined;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const base = try std.mem.print(&pb, "{s}/.zig-cache/zig-common-dirsync-{d}", .{ cwd, linux.getpid() });
    defer fsx.deleteTree(gpa, fsx.cwd, base) catch {};
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, base)).ptr, 0o700);
    const d = try fsx.openDir(fsx.cwd, base, false);
    defer sys.close(d);
    const FailDir = struct {
        fn fsync(fd: fsx.fd_t) usize {
            const st = fsx.fstat(fd) catch return linux.fsync(fd);
            if (st.isDir()) return @bitCast(-@as(isize, @backingInt(linux.E.IO)));
            return linux.fsync(fd);
        }
    };
    const saved = write_ops.*;
    defer write_ops.* = saved;
    write_ops.dir_fsync = FailDir.fsync;
    try std.testing.expectError(error.Unexpected, writePrivate(gpa, d, "c.json", "new\n"));
    const f = try fsx.openRegular(d, "c.json", false);
    defer sys.close(f.fd);
    const got = try fsx.readAll(gpa, f.fd, 16);
    defer gpa.free(got);
    try std.testing.expectEqualStrings("new\n", got);
}

test "closing another descriptor does not drop the OFD sidecar lock" {
    const gpa = std.testing.allocator;
    var pb: [sys.path_max]u8 = undefined;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const base = try std.mem.print(&pb, "{s}/.zig-cache/zig-common-ofd-{d}", .{ cwd, linux.getpid() });
    defer fsx.deleteTree(gpa, fsx.cwd, base) catch {};
    const held = try RootLock.acquire(gpa, base, 0);
    defer held.release() catch {};
    const dir = try fsx.openDir(fsx.cwd, base, false);
    defer sys.close(dir);
    const extra = try sys.openat(dir, ".lock.posix", .{ .ACCMODE = .RDWR, .NOFOLLOW = true }, 0);
    sys.close(extra);
    const Child = struct {
        var path: []const u8 = "";
        fn run() u8 {
            const fd = sys.openat(fsx.cwd, path, .{ .ACCMODE = .RDWR, .NOFOLLOW = true }, 0) catch return 2;
            defer sys.close(fd);
            var fl: linux.Flock = std.mem.zeroes(linux.Flock);
            fl.type = linux.F.WRLCK;
            const rc = linux.fcntl(fd, linux.F.OFD_SETLK, @intFromPtr(&fl));
            return if (linux.errno(rc) == .AGAIN) 0 else 1;
        }
    };
    const sidecar = try std.fmt.allocPrint(gpa, "{s}/.lock.posix", .{base});
    defer gpa.free(sidecar);
    Child.path = sidecar;
    try expectChildExit(Child.run);
}

test "RootLock refuses a second holder and is free after release" {
    const gpa = std.testing.allocator;
    var pb: [sys.path_max]u8 = undefined;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const base = try std.mem.print(&pb, "{s}/.zig-cache/zig-common-rootlock-{d}", .{ cwd, linux.getpid() });
    defer fsx.deleteTree(gpa, fsx.cwd, base) catch {};
    const first = try RootLock.acquire(gpa, base, 0);
    try std.testing.expectError(error.Busy, RootLock.acquire(gpa, base, 0));
    first.release() catch unreachable;
    const again = try RootLock.acquire(gpa, base, 0);
    again.release() catch unreachable;
}

test "lockExclusiveCancel returns Canceled when cancel is set" {
    const gpa = std.testing.allocator;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const lock_path = try gpa.print("{s}/.zig-cache/zig-common-cancel-{d}.lock", .{ cwd, linux.getpid() });
    defer {
        _ = sys.unlinkat(fsx.cwd, lock_path, 0) catch {};
        gpa.free(lock_path);
    }
    const fd1 = try sys.openat(fsx.cwd, lock_path, .{ .ACCMODE = .RDWR, .CREAT = true }, 0o600);
    defer sys.close(fd1);
    try lockExclusive(fd1, null);
    const fd2 = try sys.openat(fsx.cwd, lock_path, .{ .ACCMODE = .RDWR }, 0);
    defer sys.close(fd2);
    var cancel = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.Canceled, lockExclusiveCancel(fd2, 60_000, &cancel));
}

test "lockExclusive covers timeout 0, bounded timeout, and unsupported flock" {
    const gpa = std.testing.allocator;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const base = try gpa.print("{s}/.zig-cache/zig-common-lockerr-{d}", .{ cwd, linux.getpid() });
    defer {
        fsx.deleteTree(gpa, fsx.cwd, base) catch {};
        gpa.free(base);
    }
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, base)).ptr, 0o700);
    const dir = try fsx.openDir(fsx.cwd, base, false);
    defer sys.close(dir);

    var sub_z: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(dir, (try sys.z(&sub_z, "sub")).ptr, 0o700);
    try std.testing.expectError(error.IsDir, openPrivate(dir, "sub", true));
    try std.testing.expectError(error.InvalidArgument, readPrivate(gpa, -1, "x", 64));
    try std.testing.expectError(error.InvalidArgument, writePrivate(gpa, -1, "x", "y"));

    const fd1 = (try openPrivate(dir, "lck", true)).?;
    defer sys.close(fd1);
    try lockExclusive(fd1, 0);

    const fd2 = try sys.openat(dir, "lck", .{ .ACCMODE = .RDWR }, 0);
    defer sys.close(fd2);
    try std.testing.expectError(error.TimedOut, lockExclusive(fd2, 0));
    try std.testing.expectError(error.TimedOut, lockExclusive(fd2, 40));

    const Hooks = struct {
        var err_code: linux.E = .OPNOTSUPP;
        fn fail(_: fsx.fd_t, _: i32) usize {
            return @bitCast(-@as(isize, @backingInt(err_code)));
        }
    };
    defer lock_ops.* = .{};
    lock_ops.flock = Hooks.fail;
    for ([_]linux.E{ .OPNOTSUPP, .NOSYS }) |e| {
        Hooks.err_code = e;
        for ([_]?u64{ null, 0, 25 }) |timeout| {
            sys.last_errno = .SUCCESS;
            try std.testing.expectError(error.Unsupported, lockExclusive(fd2, timeout));
            try std.testing.expectEqual(e, sys.last_errno);
        }
    }
}

test "creating the gate in a read-only directory names .lock" {
    if (linux.geteuid() == 0) return;
    const gpa = std.testing.allocator;
    var pb: [sys.path_max]u8 = undefined;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const base = try std.mem.print(&pb, "{s}/.zig-cache/zig-common-ro-{d}", .{ cwd, linux.getpid() });
    const held = try RootLock.acquire(gpa, base, 0);
    held.release() catch unreachable;
    var zb: [sys.path_max:0]u8 = undefined;
    const gate = try std.mem.print(zb[0..zb.len], "{s}/.lock", .{base});
    try sys.unlinkat(fsx.cwd, gate, 0);
    const sidecar = try std.mem.print(zb[0..zb.len], "{s}/.lock.posix", .{base});
    sys.unlinkat(fsx.cwd, sidecar, 0) catch {};
    const zbase = try sys.z(&zb, base);
    try std.testing.expect(linux.errno(linux.fchmodat(fsx.cwd, zbase.ptr, 0o555)) == .SUCCESS);
    defer _ = linux.fchmodat(fsx.cwd, zbase.ptr, 0o755);
    defer fsx.deleteTree(gpa, fsx.cwd, base) catch {};
    try std.testing.expectError(error.AccessDenied, RootLock.acquire(gpa, base, 0));
    const note = osFailure() orelse unreachable;
    const want_gate = try std.fmt.allocPrint(gpa, "{s}/.lock", .{base});
    defer gpa.free(want_gate);
    try std.testing.expectEqualStrings(want_gate, note.path);
    try std.testing.expectEqualStrings("[Errno 13] Permission denied", note.text);
}

// ---- shared project lock: group-owned gate and POSIX record lock -----------

/// True when this process is root, its real or effective gid is `gid`, or
/// `gid` appears in the supplementary groups returned by `getgroups(2)`.
pub fn callerInGroup(gid: linux.gid_t) bool {
    if (linux.geteuid() == 0) return true;
    if (sys.getegid() == gid or sys.getgid() == gid) return true;
    var small: [64]linux.gid_t = undefined;
    if (sys.getgroups(&small)) |list| {
        for (list) |g| if (g == gid) return true;
        return false;
    } else |_| {}
    const n = sys.getgroupsCount() catch return false;
    if (n == 0) return false;
    const big = std.heap.page_allocator.alloc(linux.gid_t, n) catch return false;
    defer std.heap.page_allocator.free(big);
    const list = sys.getgroups(big) catch return false;
    for (list) |g| if (g == gid) return true;
    return false;
}

/// A regular file with one link and group `gid` is a group lock only when
/// its mode is exactly 0660, set-id and sticky bits included.
pub fn groupOk(st: fsx.Stat, gid: linux.gid_t) bool {
    return st.isReg() and st.gid == gid and st.nlink == 1 and st.perm() == 0o660;
}

/// A shared project state root's lock.
/// Like `RootLock`, it pairs an `flock` gate (`.lock`) with an OFD
/// lock sidecar (`.lock.posix`). The directory must be owned by the caller
/// and group `gid`. A group-writable directory must have the sticky bit, so a
/// peer cannot rename or unlink the caller's names.
///
/// Lock files are born atomically via a sibling temporary file
/// (`fchown(-1, gid)`, `fchmod(0o660)`, `renameat2(RENAME_NOREPLACE)`), so a
/// restrictive `umask 0077` never leaves a `0600` lock file visible and a
/// crash cannot leave `nlink == 2`.
/// An existing lock is opened only when `perm()` is 0660.
/// `perm()` is `mode & 0o7777`, so the set-id and sticky bits count.
/// The repair runs only when the caller owns the opened file and the low
/// nine mode bits are not 0660.
/// A file that passed the pre-open check does not meet that test unless the
/// inode is replaced, or its low nine mode bits change, between the stat
/// and the open.
/// When the repair runs, `fchmod` to 0660 clears set-id and sticky.
/// A mode that is not exactly 0660 is refused by the `groupOk` recheck.
pub const GroupLock = struct {
    /// STATE_ROOT/.lock, with the flock held.
    gate: fsx.fd_t,
    /// STATE_ROOT/.lock.posix, with the record lock held.
    posix: fsx.fd_t,
    /// The process that took the lock.
    owner: linux.pid_t,
    /// The group id that owns the project state directory.
    gid: linux.gid_t,

    pub const AcquireError = Error || error{
        /// Another holder kept a lock past `timeout_ms`.
        Busy,
        /// The calling process does not belong to `gid`.
        NotGroupMember,
        /// `state_root` does not have group `gid` or is world-writable.
        NotGroupDir,
        /// STATE_ROOT/.lock.posix is not a safe group-owned 0660 regular file.
        NotGroupLock,
        /// STATE_ROOT/.lock is not a safe group-owned 0660 regular file.
        GateNotGroupLock,
        OutOfMemory,
    };

    const gate_name = ".lock";
    const sidecar_name = ".lock.posix";

    fn takeFlock(fd: fsx.fd_t, deadline_ms: ?i64) AcquireError!void {
        const d = deadline_ms orelse {
            _ = lockCall(lock_ops.flock, .{ fd, @as(i32, std.posix.LOCK.EX) }) catch |err| return noted(err, null);
            return;
        };
        while (true) {
            const rc = lock_ops.flock(fd, std.posix.LOCK.EX | std.posix.LOCK.NB);
            switch (linux.errno(rc)) {
                .SUCCESS => return,
                .INTR => continue,
                .AGAIN, .ACCES => {},
                else => return noted(mapped(rc), null),
            }
            if (try pauseMs(d)) return error.Busy;
        }
    }

    fn takeRecord(fd: fsx.fd_t, deadline_ms: ?i64) AcquireError!void {
        var fl: linux.Flock = std.mem.zeroes(linux.Flock);
        fl.type = linux.F.WRLCK;
        fl.whence = 0;
        const cmd: i32 = if (deadline_ms == null) linux.F.OFD_SETLKW else linux.F.OFD_SETLK;
        while (true) {
            const rc = lock_ops.fcntl(fd, cmd, @intFromPtr(&fl));
            switch (linux.errno(rc)) {
                .SUCCESS => return,
                .INTR => continue,
                .AGAIN, .ACCES => if (deadline_ms) |d| {
                    if (try pauseMs(d)) return error.Busy;
                } else return noted(mapped(rc), null),
                else => return noted(mapped(rc), null),
            }
        }
    }

    fn pauseMs(deadline_ms: i64) Error!bool {
        const left = deadline_ms - nowMs();
        if (left <= 0) return true;
        var ts: linux.timespec = .{ .sec = 0, .nsec = @intCast(@min(left, 20) * std.time.ns_per_ms) };
        _ = linux.nanosleep(&ts, null);
        return false;
    }

    fn ensureGroupDir(dir: fsx.fd_t, root: []const u8, gid: linux.gid_t) AcquireError!void {
        var st = fsx.fstat(dir) catch |err| return noted(err, root);
        if (!st.isDir() or st.uid != linux.geteuid() or st.gid != gid) return error.NotGroupDir;
        if ((st.mode & 0o002) != 0) return error.NotGroupDir;
        if ((st.mode & 0o020) != 0 and (st.mode & 0o1000) == 0) {
            const mode = (st.mode & 0o7777) | 0o3100;
            sys.fchmod(dir, mode) catch |err| return noted(err, root);
            st = fsx.fstat(dir) catch |err| return noted(err, root);
        }
        const world = (st.mode & 0o002) != 0;
        const group_write_unsticky = (st.mode & 0o020) != 0 and (st.mode & 0o1000) == 0;
        if (!st.isDir() or st.uid != linux.geteuid() or st.gid != gid or world or group_write_unsticky) {
            return error.NotGroupDir;
        }
    }

    /// Lock `state_root/.lock` and `state_root/.lock.posix` for group `gid`.
    /// Creates `state_root` if missing with mode `03770` and group `gid`.
    /// Each path component is opened `O_NOFOLLOW`; `.`, `..`, and symlinks
    /// are refused.
    pub fn acquire(gpa: Allocator, state_root: []const u8, gid: linux.gid_t, timeout_ms: ?u32) AcquireError!GroupLock {
        if (!callerInGroup(gid)) return error.NotGroupMember;
        const root = RootLock.withoutTrailingSlashes(state_root);
        sys.last_errno = .SUCCESS;
        clearOsFailure();
        preflightRoot(root) catch |err| return noted(err, root);
        var failed_path: ?[]const u8 = null;
        const dir = openStateRoot(root, 0o3770, gid, &failed_path) catch |err| return noted(err, failed_path orelse root);
        defer sys.close(dir);
        return acquireFd(gpa, dir, root, gid, timeout_ms);
    }

    /// Lock `.lock` and `.lock.posix` inside an already-open group directory.
    pub fn acquireFd(gpa: Allocator, dir: fsx.fd_t, root: []const u8, gid: linux.gid_t, timeout_ms: ?u32) AcquireError!GroupLock {
        if (!callerInGroup(gid)) return error.NotGroupMember;
        try ensureGroupDir(dir, root, gid);
        const deadline: ?i64 = if (timeout_ms) |t| nowMs() + t else null;
        const gate = (try openGroupLockFile(gpa, dir, root, gate_name, gid)) orelse return error.GateNotGroupLock;
        errdefer sys.close(gate);
        try takeFlock(gate, deadline);
        const posix = (try openGroupLockFile(gpa, dir, root, sidecar_name, gid)) orelse return error.NotGroupLock;
        errdefer sys.close(posix);
        try takeRecord(posix, deadline);
        if (!try isSoleGroupLink(dir, root, gate_name, gate, gid)) return error.GateNotGroupLock;
        if (!try isSoleGroupLink(dir, root, sidecar_name, posix, gid)) return error.NotGroupLock;
        _ = lockCall(lock_ops.ftruncate, .{ gate, @as(i64, 0) }) catch |err| return noted(err, null);
        var buf: [24]u8 = undefined;
        const line = std.mem.print(&buf, "{d}\n", .{linux.getpid()}) catch unreachable;
        const n = lockCall(lock_ops.write, .{ gate, line }) catch |err| return noted(err, null);
        if (n != line.len) return noted(error.NoSpace, null);
        return .{ .gate = gate, .posix = posix, .owner = linux.getpid(), .gid = gid };
    }

    fn openGroupLockFile(gpa: Allocator, dir: fsx.fd_t, root: []const u8, name: [:0]const u8, gid: linux.gid_t) (Error || Allocator.Error)!?fsx.fd_t {
        var attempt: u8 = 0;
        var repaired = false;
        while (attempt < 4) : (attempt += 1) {
            if (fsx.statAt(dir, name, false)) |st| {
                if (!repaired and st.isReg() and st.gid == gid and st.perm() == 0o660 and st.nlink > 1) {
                    unlinkLockTemps(gpa, dir, name, st);
                    repaired = true;
                    continue;
                }
                if (!st.isReg() or st.nlink != 1 or st.gid != gid or st.perm() != 0o660) return null;
                const fd = sys.openat(dir, name, .{
                    .ACCMODE = .RDWR,
                    .NOFOLLOW = true,
                    .NONBLOCK = true,
                }, 0) catch |err| switch (err) {
                    error.NotFound => continue,
                    error.SymLink, error.IsDir => return null,
                    else => |e| return notedUnder(e, root, name),
                };
                errdefer sys.close(fd);
                const fst = fsx.fstat(fd) catch |err| return noted(err, null);
                if (fst.dev != st.dev or fst.ino != st.ino or !fst.isReg() or fst.nlink != 1 or fst.gid != gid) {
                    sys.close(fd);
                    return null;
                }
                if (fst.uid == linux.geteuid() and (fst.mode & 0o777) != 0o660) {
                    sys.fchmod(fd, 0o660) catch |err| return noted(err, null);
                }
                if (try isSoleGroupLink(dir, root, name, fd, gid)) return fd;
                sys.close(fd);
                return null;
            } else |err| switch (err) {
                error.NotFound => {},
                else => |e| return notedUnder(e, root, name),
            }

            // Atomic group-visible birth: prepare 0660 + gid before linking into `name`.
            const tag = try fsx.tempTag(gpa);
            defer gpa.free(tag);
            const tmp = try gpa.print(".{s}.{s}.tmp", .{ name, tag });
            defer gpa.free(tmp);
            const fd = sys.openat(dir, tmp, .{
                .ACCMODE = .RDWR,
                .CREAT = true,
                .EXCL = true,
                .NOFOLLOW = true,
                .NONBLOCK = true,
            }, 0o600) catch |err| switch (err) {
                error.Exists => continue,
                else => |e| return notedUnder(e, root, name),
            };
            var cleanup_tmp = true;
            defer if (cleanup_tmp) {
                const saved = sys.last_errno;
                defer sys.last_errno = saved;
                sys.unlinkat(dir, tmp, 0) catch {};
            };
            errdefer sys.close(fd);

            const created_st = fsx.fstat(fd) catch |err| return noted(err, null);
            if (created_st.gid != gid) {
                sys.fchown(fd, @bitCast(@as(i32, -1)), gid) catch |err| return noted(err, null);
            }
            sys.fchmod(fd, 0o660) catch |err| return noted(err, null);

            var zt: [sys.path_max:0]u8 = undefined;
            var zn: [sys.path_max:0]u8 = undefined;
            const ztmp = try sys.z(&zt, tmp);
            const zname = try sys.z(&zn, name);
            var failed_rc = while (true) {
                const rc = linux.renameat2(dir, ztmp.ptr, dir, zname.ptr, .{ .NOREPLACE = true });
                if (linux.errno(rc) == .INTR) continue;
                break rc;
            };
            var ren_e = linux.errno(failed_rc);
            if (ren_e == .INVAL or ren_e == .NOSYS or ren_e == .OPNOTSUPP) {
                if (fsx.statAt(dir, name, false)) |_| {
                    sys.close(fd);
                    continue;
                } else |stat_err| switch (stat_err) {
                    error.NotFound => {},
                    else => |e| return notedUnder(e, root, name),
                }
                failed_rc = while (true) {
                    const rc = linux.renameat(dir, ztmp.ptr, dir, zname.ptr);
                    if (linux.errno(rc) == .INTR) continue;
                    break rc;
                };
                ren_e = linux.errno(failed_rc);
            }
            if (ren_e == .EXIST) {
                // Another caller won the birth race; discard tmp and open the winner.
                sys.close(fd);
                continue;
            }
            if (ren_e != .SUCCESS) return notedUnder(mapped(failed_rc), root, name);
            cleanup_tmp = false;
            if (try isSoleGroupLink(dir, root, name, fd, gid)) return fd;
            sys.close(fd);
            return null;
        }
        return null;
    }

    fn isSoleGroupLink(dir: fsx.fd_t, root: []const u8, name: []const u8, fd: fsx.fd_t, gid: linux.gid_t) Error!bool {
        const st = fsx.fstat(fd) catch |err| return noted(err, null);
        if (!groupOk(st, gid)) return false;
        const at = fsx.statAt(dir, name, false) catch |err| switch (err) {
            error.NotFound => return false,
            else => |e| return notedUnder(e, root, name),
        };
        return at.dev == st.dev and at.ino == st.ino and at.nlink == 1;
    }

    /// Unlock the record lock, close its descriptor, then unlock and close
    /// the gate, matching `RootLock.release`.
    pub fn release(l: GroupLock) sys.Error!void {
        const as_root: RootLock = .{ .gate = l.gate, .posix = l.posix, .owner = l.owner };
        return as_root.release();
    }
};

fn isLockTemp(ent: []const u8, name: []const u8) bool {
    if (ent.len <= name.len + 6 or ent[0] != '.') return false;
    if (!std.mem.startsWith(u8, ent[1..], name)) return false;
    const tail = ent[1 + name.len ..];
    if (tail.len < 6 or tail[0] != '.') return false;
    return std.mem.endsWith(u8, tail, ".tmp");
}

/// Drop same-inode `.{name}.*.tmp` names left by a crash between the old
/// linkat and unlinkat. Other names stay.
fn unlinkLockTemps(gpa: Allocator, dir: fsx.fd_t, name: []const u8, lock_st: fsx.Stat) void {
    var it = fsx.DirIter.init(gpa, dir) catch return;
    defer it.deinit(gpa);
    var saved: [4][160]u8 = undefined;
    var slen: [4]usize = undefined;
    var sn: usize = 0;
    while (it.next() catch return) |ent| {
        if (sn >= saved.len or !isLockTemp(ent.name, name) or ent.name.len >= saved[0].len) continue;
        const st = fsx.statAt(dir, ent.name, false) catch continue;
        if (st.dev != lock_st.dev or st.ino != lock_st.ino) continue;
        @memcpy(saved[sn][0..ent.name.len], ent.name);
        slen[sn] = ent.name.len;
        sn += 1;
    }
    var i: usize = 0;
    while (i < sn) : (i += 1) sys.unlinkat(dir, saved[i][0..slen[i]], 0) catch {};
}

test "GroupLock births 0660 locks under umask 0077 and enforces group safety" {
    const gpa = std.testing.allocator;
    var pb: [sys.path_max]u8 = undefined;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const base = try std.mem.print(&pb, "{s}/.zig-cache/zig-common-grouplock-{d}", .{ cwd, linux.getpid() });
    defer fsx.deleteTree(gpa, fsx.cwd, base) catch {};

    const my_gid = sys.getegid();
    try std.testing.expect(callerInGroup(my_gid));

    // Restrictive umask must not produce 0600 lock files.
    const old_umask: u32 = @intCast(linux.syscall1(.umask, 0o077));
    defer _ = linux.syscall1(.umask, old_umask);

    const first = try GroupLock.acquire(gpa, base, my_gid, 0);
    const root_st = try fsx.statAt(fsx.cwd, base, false);
    try std.testing.expect((root_st.mode & 0o1000) != 0);
    try std.testing.expect((root_st.mode & 0o2000) != 0);
    const gate_st = try fsx.fstat(first.gate);
    const posix_st = try fsx.fstat(first.posix);
    try std.testing.expectEqual(@as(u32, 0o660), gate_st.perm());
    try std.testing.expectEqual(@as(u32, 0o660), posix_st.perm());
    try std.testing.expectEqual(my_gid, gate_st.gid);
    try std.testing.expectEqual(@as(u32, 1), gate_st.nlink);

    // Second concurrent holder is refused with Busy.
    try std.testing.expectError(error.Busy, GroupLock.acquire(gpa, base, my_gid, 0));
    try first.release();

    // Re-acquiring existing 0660 lock files works cleanly.
    const second = try GroupLock.acquire(gpa, base, my_gid, 0);
    try second.release();

    // World-writable state root is refused with NotGroupDir.
    var zb: [sys.path_max:0]u8 = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fchmodat(fsx.cwd, (try sys.z(&zb, base)).ptr, 0o2777)));
    try std.testing.expectError(error.NotGroupDir, GroupLock.acquire(gpa, base, my_gid, 0));
    _ = linux.fchmodat(fsx.cwd, (try sys.z(&zb, base)).ptr, 0o2770);

    // Unrelated gid is refused with NotGroupMember (when non-root).
    if (linux.geteuid() != 0) {
        const fake_gid: linux.gid_t = 0x7fff_fff0;
        if (!callerInGroup(fake_gid)) {
            try std.testing.expectError(error.NotGroupMember, GroupLock.acquire(gpa, base, fake_gid, 0));
        }
    }
}

fn chmodAt(path: []const u8, mode: u32) !void {
    var zb: [sys.path_max:0]u8 = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fchmodat(fsx.cwd, (try sys.z(&zb, path)).ptr, mode)));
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

fn groupScratch(gpa: Allocator, tag: []const u8, buf: []u8) ![]const u8 {
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const base = try std.fmt.bufPrint(buf, "{s}/.zig-cache/zig-common-{s}-{d}", .{ cwd, tag, linux.getpid() });
    fsx.deleteTree(gpa, fsx.cwd, base) catch {};
    return base;
}

test "groupOk and acquire accept mode 0660 and refuse 0640, 0670, 0770, 01660, 2660 and 4660" {
    const gpa = std.testing.allocator;
    var pb: [sys.path_max]u8 = undefined;
    const base = try groupScratch(gpa, "groupmode", &pb);
    defer fsx.deleteTree(gpa, fsx.cwd, base) catch {};
    const my_gid = sys.getegid();
    const old_umask: u32 = @intCast(linux.syscall1(.umask, 0o077));
    defer _ = linux.syscall1(.umask, old_umask);
    const held = try GroupLock.acquire(gpa, base, my_gid, 0);
    try held.release();

    var gate_buf: [sys.path_max]u8 = undefined;
    const gate = try std.fmt.bufPrint(&gate_buf, "{s}/.lock", .{base});
    const modes = [_]u32{ 0o640, 0o670, 0o770, 0o1660, 0o2660, 0o4660 };
    for (modes) |mode| {
        try chmodAt(gate, mode);
        const st = try fsx.statAt(fsx.cwd, gate, false);
        try std.testing.expect(!groupOk(st, my_gid));
        try std.testing.expectError(error.GateNotGroupLock, GroupLock.acquire(gpa, base, my_gid, 0));
    }
    try chmodAt(gate, 0o660);
    const ok_st = try fsx.statAt(fsx.cwd, gate, false);
    try std.testing.expect(groupOk(ok_st, my_gid));
    const other: linux.gid_t = if (my_gid == 0) 1 else 0;
    try std.testing.expect(!groupOk(ok_st, other));
    const again = try GroupLock.acquire(gpa, base, my_gid, 0);
    try again.release();

    const dir = try fsx.openDir(fsx.cwd, base, false);
    defer sys.close(dir);
    const created = try sys.openat(dir, "nlink", .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true }, 0o660);
    try sys.fchmod(created, 0o660);
    sys.close(created);
    _ = try sys.call(linux.linkat, .{ dir, "nlink", dir, "nlink-2", @as(u32, 0) });
    const linked = try fsx.statAt(dir, "nlink", false);
    try std.testing.expectEqual(@as(u32, 2), linked.nlink);
    try std.testing.expect(!groupOk(linked, linked.gid));
}

const GroupPlant = struct {
    var dir: fsx.fd_t = -1;
    var which: u8 = 0;

    fn swap(name: [:0]const u8, bak: [:0]const u8) void {
        _ = linux.renameat(dir, name, dir, bak);
        const fd = sys.openat(dir, name, .{
            .ACCMODE = .RDWR,
            .CREAT = true,
            .EXCL = true,
            .NOFOLLOW = true,
        }, 0o660) catch return;
        sys.close(fd);
    }

    fn flock(fd: fsx.fd_t, op: i32) usize {
        const rc = linux.flock(fd, op);
        if (which == 1 and linux.errno(rc) == .SUCCESS) {
            which = 0;
            swap(".lock", ".lock.moved");
        }
        return rc;
    }

    fn fcntl(fd: fsx.fd_t, cmd: i32, arg: usize) usize {
        const rc = linux.fcntl(fd, cmd, arg);
        if (which == 2 and linux.errno(rc) == .SUCCESS) {
            which = 0;
            swap(".lock.posix", ".lock.posix.moved");
        }
        return rc;
    }
};

test "a lock file swapped after the open and before the recheck is refused" {
    const gpa = std.testing.allocator;
    var pb: [sys.path_max]u8 = undefined;
    const base = try groupScratch(gpa, "groupswap", &pb);
    defer fsx.deleteTree(gpa, fsx.cwd, base) catch {};
    const my_gid = sys.getegid();
    const first = try GroupLock.acquire(gpa, base, my_gid, 0);
    try first.release();
    const dir = try fsx.openDir(fsx.cwd, base, false);
    defer sys.close(dir);
    defer lock_ops.* = .{};
    defer GroupPlant.which = 0;
    GroupPlant.dir = dir;

    GroupPlant.which = 1;
    lock_ops.flock = GroupPlant.flock;
    try std.testing.expectError(error.GateNotGroupLock, GroupLock.acquire(gpa, base, my_gid, 0));

    // The gate name was replaced.
    // Put a normal 0660 file back, then swap the sidecar.
    sys.unlinkat(dir, ".lock", 0) catch {};
    const restored = try sys.openat(dir, ".lock", .{
        .ACCMODE = .RDWR,
        .CREAT = true,
        .EXCL = true,
        .NOFOLLOW = true,
    }, 0o660);
    try sys.fchmod(restored, 0o660);
    sys.close(restored);
    GroupPlant.which = 2;
    lock_ops.flock = realFlock;
    lock_ops.fcntl = GroupPlant.fcntl;
    try std.testing.expectError(error.NotGroupLock, GroupLock.acquire(gpa, base, my_gid, 0));
}

test "a symlink at the group lock is refused before the timeout" {
    const gpa = std.testing.allocator;
    var pb: [sys.path_max]u8 = undefined;
    const base = try groupScratch(gpa, "grouplink", &pb);
    defer fsx.deleteTree(gpa, fsx.cwd, base) catch {};
    var zb: [sys.path_max:0]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.mkdirat(fsx.cwd, (try sys.z(&zb, base)).ptr, 0o770));
    const dir = try fsx.openDir(fsx.cwd, base, false);
    defer sys.close(dir);
    try sys.fchmod(dir, 0o770);
    _ = linux.symlinkat("nowhere", dir, ".lock");
    const my_gid = sys.getegid();
    var t0: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &t0);
    try std.testing.expectError(error.GateNotGroupLock, GroupLock.acquire(gpa, base, my_gid, 5000));
    var t1: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &t1);
    const ms = (t1.sec - t0.sec) * 1000 + @divTrunc(t1.nsec - t0.nsec, 1_000_000);
    try std.testing.expect(ms < 1000);
}

const DropMember = struct {
    var dir: fsx.fd_t = -1;
    var root: []const u8 = "";
    var gid: linux.gid_t = 0;

    fn run() u8 {
        var dummy = [_]linux.gid_t{65534};
        if (linux.errno(linux.setgroups(0, &dummy)) != .SUCCESS) return 21;
        if (linux.errno(linux.setresgid(65534, 65534, 65534)) != .SUCCESS) return 22;
        if (linux.errno(linux.setresuid(65534, 65534, 65534)) != .SUCCESS) return 23;
        if (linux.geteuid() == 0) return 24;
        var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        const a = arena_state.allocator();
        const held = GroupLock.acquireFd(a, dir, root, gid, 0) catch |err| {
            return if (err == error.NotGroupMember) 0 else 25;
        };
        _ = held;
        return 26;
    }
};

fn outsideGroupDir() ?struct { path: []const u8, gid: linux.gid_t } {
    // `/tmp` and `/var/tmp` are world-writable, so with the membership check
    // removed `acquireFd` returns `NotGroupDir` before it creates any file.
    // `/` is not world-writable, so it is not used.
    const candidates = [_][]const u8{ "/tmp", "/var/tmp" };
    for (candidates) |path| {
        const st = fsx.statAt(fsx.cwd, path, false) catch continue;
        if (!st.isDir() or callerInGroup(st.gid)) continue;
        if ((st.mode & 0o002) == 0) continue;
        return .{ .path = path, .gid = st.gid };
    }
    return null;
}

test "acquireFd returns NotGroupMember for a directory whose group excludes the caller" {
    if (linux.geteuid() != 0) {
        const found = outsideGroupDir() orelse return error.SkipZigTest;
        const gpa = std.testing.allocator;
        const dir = try fsx.openDir(fsx.cwd, found.path, true);
        defer sys.close(dir);
        try std.testing.expectError(error.NotGroupMember, GroupLock.acquireFd(gpa, dir, found.path, found.gid, 0));
    } else {
        const gpa = std.testing.allocator;
        var pb: [sys.path_max]u8 = undefined;
        const base = try groupScratch(gpa, "groupuid", &pb);
        defer fsx.deleteTree(gpa, fsx.cwd, base) catch {};
        var zb: [sys.path_max:0]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 0), linux.mkdirat(fsx.cwd, (try sys.z(&zb, base)).ptr, 0o770));
        const dir = try fsx.openDir(fsx.cwd, base, false);
        defer sys.close(dir);
        try sys.fchmod(dir, 0o770);
        try sys.fchown(dir, 0, 0);
        DropMember.dir = dir;
        DropMember.root = base;
        DropMember.gid = 0;
        try expectChildExit(DropMember.run);
    }
}
