//! Same-directory replacement of a file whose access metadata must survive:
//! the bytes, owner, mode and every listed ACL form are written to a
//! temporary file, read back, made durable, closed, and only then renamed
//! over the destination. The ACL forms are the GPFS native NFSv4 ACL, the
//! generic NFSv4 ACL and the POSIX access ACL, most native first; a
//! filesystem may expose one ACL through several of them.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const sys = @import("sys.zig");
const fsx = @import("fsx.zig");
const pytext = @import("pytext.zig");

const Allocator = std.mem.Allocator;

/// The ACL forms `atomicWrite` keeps, most native first: `fsx.acl_attributes`.
pub const acl_attributes = fsx.acl_attributes;
const posix_access = "system.posix_acl_access";

/// The calls atomicWrite makes on a file descriptor, as raw system-call
/// results. Programs leave them alone; tests replace them to emulate a
/// filesystem's ACL model or a failing call, in a `replaceable` build only
/// (this library's tests, a tool's -Dtest-ops artifact). `created` runs on
/// the temporary file right after its O_EXCL creation, where a filesystem
/// applies an inherited ACL. `close` is the temporary file's close before
/// the rename, and the parent directory's close after its sync; the caller
/// does not retry either.
pub const Ops = struct {
    flistxattr: *const fn (fd: sys.fd_t, buf: []u8) usize = realList,
    fgetxattr: *const fn (fd: sys.fd_t, name: [:0]const u8, buf: []u8) usize = realGet,
    fsetxattr: *const fn (fd: sys.fd_t, name: [:0]const u8, value: []const u8) usize = realSet,
    fremovexattr: *const fn (fd: sys.fd_t, name: [:0]const u8) usize = realRemove,
    fchmod: *const fn (fd: sys.fd_t, mode: u32) usize = realChmod,
    fchown: *const fn (fd: sys.fd_t, uid: linux.uid_t, gid: linux.gid_t) usize = realChown,
    fsync: *const fn (fd: sys.fd_t) usize = realFsync,
    close: *const fn (fd: sys.fd_t) usize = realClose,
    openat: *const fn (dir: sys.fd_t, path: [*:0]const u8, flags: sys.O, mode: linux.mode_t) usize = realOpenat,
    write: *const fn (fd: sys.fd_t, bytes: []const u8) usize = realWrite,
    renameat: *const fn (old_dir: sys.fd_t, old_path: [*:0]const u8, new_dir: sys.fd_t, new_path: [*:0]const u8) usize = realRenameat,
    geteuid: *const fn () linux.uid_t = realGeteuid,
    created: *const fn (fd: sys.fd_t) void = realCreated,
};

var test_ops: Ops = .{};
const real_ops: Ops = .{};

/// Whether `ops` can be replaced: in this library's tests, and in a tool's
/// test artifact built with -Dtest-ops; never in a released binary.
pub const replaceable = builtin.is_test or @import("zig_common_options").test_ops;

/// The calls in use. A replaceable build may assign through it
/// (`ops.* = ...`); any other build points it at constant real calls.
pub const ops = if (replaceable) &test_ops else &real_ops;

fn realList(fd: sys.fd_t, buf: []u8) usize {
    return linux.flistxattr(fd, buf.ptr, buf.len);
}
fn realGet(fd: sys.fd_t, name: [:0]const u8, buf: []u8) usize {
    return linux.fgetxattr(fd, name.ptr, buf.ptr, buf.len);
}
fn realSet(fd: sys.fd_t, name: [:0]const u8, value: []const u8) usize {
    return linux.fsetxattr(fd, name.ptr, value.ptr, value.len, 0);
}
fn realRemove(fd: sys.fd_t, name: [:0]const u8) usize {
    return linux.fremovexattr(fd, name.ptr);
}
fn realChmod(fd: sys.fd_t, mode: u32) usize {
    return linux.fchmod(fd, @intCast(mode));
}
fn realChown(fd: sys.fd_t, uid: linux.uid_t, gid: linux.gid_t) usize {
    return linux.fchown(fd, uid, gid);
}
fn realFsync(fd: sys.fd_t) usize {
    return linux.fsync(fd);
}
fn realClose(fd: sys.fd_t) usize {
    return linux.close(fd);
}
fn realOpenat(dir: sys.fd_t, path: [*:0]const u8, flags: sys.O, mode: linux.mode_t) usize {
    return linux.openat(dir, path, flags, mode);
}
fn realWrite(fd: sys.fd_t, bytes: []const u8) usize {
    return linux.write(fd, bytes.ptr, bytes.len);
}
fn realRenameat(old_dir: sys.fd_t, old_path: [*:0]const u8, new_dir: sys.fd_t, new_path: [*:0]const u8) usize {
    return linux.renameat(old_dir, old_path, new_dir, new_path);
}
fn realGeteuid() linux.uid_t {
    return linux.geteuid();
}
fn realCreated(_: sys.fd_t) void {}

/// Call one of `ops`, retrying on EINTR.
pub fn op(f: anytype, args: anytype) sys.Error!usize {
    while (true) {
        if (try sys.result(@call(.auto, f, args))) |r| return r;
    }
}

fn openTempIn(dir: sys.fd_t, path: []const u8, flags: sys.O, mode: linux.mode_t) sys.Error!sys.fd_t {
    var zb: [sys.path_max:0]u8 = undefined;
    var f = flags;
    f.CLOEXEC = true;
    const rc = try op(ops.openat, .{ dir, (try sys.z(&zb, path)).ptr, f, mode });
    return @intCast(rc);
}

/// Write every byte of `bytes` to `fd`. A short write is continued, EINTR
/// is retried, and zero bytes is `NoSpace`.
pub fn writeTemp(fd: sys.fd_t, bytes: []const u8) sys.Error!void {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = try op(ops.write, .{ fd, bytes[off..] });
        if (n == 0) return error.NoSpace;
        off += n;
    }
}

/// Close the temporary file once. EINTR is not retried, as Linux has
/// freed the descriptor, and is not an error, as `sys.result` treats
/// EINTR. Any other errno is returned with `sys.last_errno` set.
pub fn closeTemp(fd: sys.fd_t) sys.Error!void {
    _ = try sys.result(ops.close(fd));
}

/// Close a temporary file whose result is not the one being returned.
/// Linux frees the descriptor whatever close reports, so the result is
/// ignored, and `sys.last_errno` stays the errno of the failure in hand.
pub fn closeDiscarded(fd: sys.fd_t) void {
    const saved = sys.last_errno;
    defer sys.last_errno = saved;
    _ = ops.close(fd);
}

fn renameAt(old_dir: sys.fd_t, old_path: []const u8, new_dir: sys.fd_t, new_path: []const u8) sys.Error!void {
    var za: [sys.path_max:0]u8 = undefined;
    var zb: [sys.path_max:0]u8 = undefined;
    _ = try op(ops.renameat, .{ old_dir, (try sys.z(&za, old_path)).ptr, new_dir, (try sys.z(&zb, new_path)).ptr });
}

/// Python's OSError text for an error from one of the calls, so a message
/// reads "[Errno 13] Permission denied" as the Python tool prints it; the
/// errno comes from `sys.last_errno` (see `sys.describe`).
pub fn describe(err: Error) []const u8 {
    return switch (err) {
        error.Refused => "refused",
        error.OutOfMemory => "[Errno 12] Cannot allocate memory",
        else => |e| sys.describe(@errorCast(e)),
    };
}

/// Python's text for an OSError from a step of `atomicWrite`. `path` is the
/// filename and `path2` the second filename of a rename. A null path is a
/// call that carries none, such as write or fsync of an open descriptor.
/// The error itself is unchanged; `why.msg` holds the text.
pub fn failOs(a: Allocator, why: *Why, err: sys.Error, path: ?[]const u8, path2: ?[]const u8) Error {
    const text = sys.describe(err);
    if (path2) |second| {
        const q1 = pytext.reprStrAlloc(a, path orelse "") catch {
            why.msg = unallocated_refusal;
            return err;
        };
        defer a.free(q1);
        const q2 = pytext.reprStrAlloc(a, second) catch {
            why.msg = unallocated_refusal;
            return err;
        };
        defer a.free(q2);
        why.msg = a.print("{s}: {s} -> {s}", .{ text, q1, q2 }) catch unallocated_refusal;
    } else if (path) |one| {
        const q1 = pytext.reprStrAlloc(a, one) catch {
            why.msg = unallocated_refusal;
            return err;
        };
        defer a.free(q1);
        why.msg = a.print("{s}: {s}", .{ text, q1 }) catch unallocated_refusal;
    } else why.msg = a.print("{s}", .{text}) catch unallocated_refusal;
    return err;
}

/// Why a replacement failed; filled in when an error is returned. The
/// message may be allocated from the allocator given with `why` and belongs
/// to the caller: call `deinit` after any error.
pub const Why = struct {
    /// The reason for the failure; empty until there is one.
    msg: []const u8 = "",
    /// Set when `open` of this path failed. Python's `os.open` names that
    /// path; a later call on the descriptor does not. Borrowed from the
    /// caller, so `deinit` does not free it.
    open_path: []const u8 = "",

    /// Free the message when it was allocated from `a`, and empty it. An
    /// empty `Why` may be passed, and `deinit` may be called again.
    pub fn deinit(why: *Why, a: Allocator) void {
        if (why.msg.len > 0 and why.msg.ptr != unallocated_refusal.ptr) a.free(why.msg);
        why.* = .{};
    }
};

/// The errors of this module: `error.Refused`, `error.OutOfMemory`, or the
/// `sys.Error` of a failed call, which `describe` words as Python does.
/// `atomicWrite` callers deinitialize `Why` after any error.
pub const Error = error{ Refused, OutOfMemory } || sys.Error;

/// The message of a refusal that could not allocate its own.
const unallocated_refusal: []const u8 = "refused";

fn refuse(a: Allocator, why: *Why, comptime f: []const u8, args: anytype) Error {
    why.msg = a.print(f, args) catch unallocated_refusal;
    return error.Refused;
}

/// The refusal Python raises around `read_metadata`. A failed `open` is an
/// `OSError` whose text names the path. A `Refused` from the inspection is
/// its own sentence. A later call on the descriptor names no file.
fn refuseAccess(a: Allocator, why: *Why, comptime sentence: []const u8, path: []const u8, err: Error, inner: Why) Error {
    if (err == error.Refused) return refuse(a, why, sentence, .{ path, inner.msg });
    if (inner.open_path.len != 0) {
        const text = pytext.osError(a, err, inner.open_path) catch return error.OutOfMemory;
        defer a.free(text);
        return refuse(a, why, sentence, .{ path, text });
    }
    return refuse(a, why, sentence, .{ path, describe(err) });
}

/// The value of each ACL attribute present, keyed by its name.
pub const Acls = struct {
    /// One slot per `acl_attributes` form, in that order: the attribute's
    /// bytes, or null when the file does not have that form.
    present: [acl_attributes.len]?[]const u8 = .{ null, null, null },

    /// True when `x` and `y` have the same forms, with the same bytes.
    pub fn eql(x: Acls, y: Acls) bool {
        for (x.present, y.present) |p, q| {
            if ((p == null) != (q == null)) return false;
            if (p != null and !std.mem.eql(u8, p.?, q.?)) return false;
        }
        return true;
    }

    /// Free the values, allocated from `a` by the read that returned them.
    pub fn deinit(acls: Acls, a: Allocator) void {
        for (acls.present) |p| if (p) |v| a.free(v);
    }
};

/// The access metadata of a file, as `readMetadata` returns it: its stat,
/// for the owner, group and mode, and its ACLs.
pub const Metadata = struct {
    info: fsx.Stat,
    acls: Acls,

    /// Free the ACL values, allocated from `a` by `readMetadata`.
    pub fn deinit(m: Metadata, a: Allocator) void {
        m.acls.deinit(a);
    }
};

/// (dev, ino, uid, gid, mode, ctime): what a concurrent change moves.
fn identity(s: fsx.Stat) [7]i128 {
    return .{ s.dev, s.ino, s.uid, s.gid, s.mode, s.ctime.sec, s.ctime.nsec };
}

fn sameIdentity(x: fsx.Stat, y: fsx.Stat) bool {
    return std.mem.eql(i128, &identity(x), &identity(y));
}

fn isNfs4Family(name: []const u8) bool {
    return std.mem.eql(u8, name, "system.gpfs_nfs4_acl") or std.mem.eql(u8, name, "system.nfs4_acl");
}

/// Names of the listed ACL attributes; any other system.* attribute is
/// unsupported. A listed form is an ACL the file stores; a view the
/// filesystem derives from the mode can be read without being listed.
pub fn listedAcls(a: Allocator, fd: sys.fd_t, why: *Why) Error![acl_attributes.len]bool {
    var buf: [64 * 1024]u8 = undefined;
    const n = try op(ops.flistxattr, .{ fd, buf[0..] });
    var listed = [_]bool{ false, false, false };
    var it = std.mem.splitScalar(u8, buf[0..n], 0);
    while (it.next()) |name| {
        if (name.len == 0) continue;
        var known = false;
        for (acl_attributes, 0..) |acl, i| if (std.mem.eql(u8, acl, name)) {
            listed[i] = true;
            known = true;
        };
        if (!known and std.mem.startsWith(u8, name, "system."))
            return refuse(a, why, "unsupported access-control attribute {s}", .{name});
    }
    return listed;
}

/// One `fgetxattr`, retrying when a signal interrupts it. `op` cannot be
/// used here: the errno itself decides whether a missing attribute is an
/// error, and `op` collapses errnos into `sys.Error`.
fn xattrGet(fd: sys.fd_t, name: [:0]const u8, buf: []u8) usize {
    while (true) {
        const rc = ops.fgetxattr(fd, name, buf);
        if (linux.errno(rc) != .INTR) return rc;
    }
}

fn readAllAcls(a: Allocator, fd: sys.fd_t, why: *Why) Error!Acls {
    const listed = try listedAcls(a, fd, why);
    var acls: Acls = .{};
    errdefer acls.deinit(a);
    var buf: [64 * 1024]u8 = undefined;
    for (acl_attributes, 0..) |name, i| {
        const rc = xattrGet(fd, name, &buf);
        const e = linux.errno(rc);
        if (e == .SUCCESS) {
            acls.present[i] = try a.dupe(u8, buf[0..rc]);
            continue;
        }
        if (listed[i]) {
            if (e == .NODATA) return refuse(a, why, "{s} was listed but is no longer readable", .{name});
            return refuse(a, why, "cannot read {s}: {s}", .{ name, sys.describeErrno(e) });
        }
        if (e == .NODATA or e == .OPNOTSUPP) continue;
        // An unlisted NFSv4-family name may answer EINVAL where the same
        // inspection lists a POSIX access ACL, which is read here.
        if (e == .INVAL and isNfs4Family(name) and listed[2]) continue;
        return refuse(a, why, "cannot read {s}: {s}", .{ name, sys.describeErrno(e) });
    }
    if (listed[2] and acls.present[2] == null) return refuse(a, why, "{s} was listed but is no longer readable", .{posix_access});
    return acls;
}

/// Every listed or virtual ACL of an open regular file, read twice; a change
/// between the reads, or of the file's identity, is refused. The values are
/// allocated from `a`; `Acls.deinit` frees them.
pub fn readAcls(a: Allocator, fd: sys.fd_t, why: *Why) Error!Acls {
    const before = try fsx.fstat(fd);
    const acls = try readAllAcls(a, fd, why);
    errdefer acls.deinit(a);
    const again = try readAllAcls(a, fd, why);
    defer again.deinit(a);
    if (!acls.eql(again) or !sameIdentity(try fsx.fstat(fd), before))
        return refuse(a, why, "access metadata changed during inspection", .{});
    return acls;
}

/// The stat and ACLs of an open regular file. `label` is the path named in
/// a refusal. `Metadata.deinit` frees the ACLs, allocated from `a`.
pub fn readMetadataFd(a: Allocator, fd: sys.fd_t, label: []const u8, why: *Why) Error!Metadata {
    const info = try fsx.fstat(fd);
    if (!info.isReg()) return refuse(a, why, "metadata source is not a regular file: {s}", .{label});
    const acls = try readAcls(a, fd, why);
    errdefer acls.deinit(a);
    if (!sameIdentity(try fsx.fstat(fd), info)) return refuse(a, why, "access metadata changed during inspection", .{});
    return .{ .info = info, .acls = acls };
}

/// The stat and ACLs of the regular file at `path`; `Metadata.deinit` frees
/// the ACLs, allocated from `a`.
pub fn readMetadata(a: Allocator, path: []const u8, why: *Why) Error!Metadata {
    const fd = sys.openat(fsx.cwd, path, .{ .NOFOLLOW = true, .NONBLOCK = true }, 0) catch |err| {
        why.open_path = path;
        return err;
    };
    defer sys.close(fd);
    return readMetadataFd(a, fd, path, why);
}

pub fn sameMetadata(x: Metadata, y: Metadata) bool {
    return sameIdentity(x.info, y.info) and x.acls.eql(y.acls);
}

/// Ownership and mode first (chown can clear set-id bits, chmod can rewrite
/// an NFSv4 ACL or a POSIX mask), then the most native ACL, then any extra
/// form removed, then everything read back.
pub fn restoreMetadata(a: Allocator, fd: sys.fd_t, metadata: ?Metadata, mode: u32, why: *Why) Error!void {
    const m = metadata orelse {
        _ = try op(ops.fchmod, .{ fd, mode });
        return;
    };
    _ = try op(ops.fchown, .{ fd, m.info.uid, m.info.gid });
    _ = try op(ops.fchmod, .{ fd, mode });
    try dropExtraAcls(a, fd, m, true, why);

    var primary: ?usize = null;
    for (m.acls.present, 0..) |p, i| if (p != null) {
        primary = i;
        break;
    };
    if (primary) |i| {
        const now = try readAcls(a, fd, why);
        defer now.deinit(a);
        if (!now.eql(m.acls)) {
            const v = m.acls.present[i].?;
            _ = try op(ops.fsetxattr, .{ fd, acl_attributes[i], v });
        }
    }
    try dropExtraAcls(a, fd, m, false, why);
    const restored = try fsx.fstat(fd);
    if (restored.uid != m.info.uid or restored.gid != m.info.gid or restored.perm() != mode)
        return refuse(a, why, "ownership or mode did not round-trip: expected {d}:{d} {o}, found {d}:{d} {o}", .{ m.info.uid, m.info.gid, mode, restored.uid, restored.gid, restored.perm() });
    const restored_acls = try readAcls(a, fd, why);
    defer restored_acls.deinit(a);
    if (!restored_acls.eql(m.acls)) return refuse(a, why, "access-control attributes did not round-trip", .{});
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
fn dropExtraAcls(a: Allocator, fd: sys.fd_t, m: Metadata, only_listed: bool, why: *Why) Error!void {
    for (acl_attributes) |_| {
        const present = try readAcls(a, fd, why);
        defer present.deinit(a);
        const listed = if (only_listed) try listedAcls(a, fd, why) else @as([acl_attributes.len]bool, @splat(true));
        var extra: ?usize = null;
        for (present.present, m.acls.present, 0..) |p, want, i| if (p != null and want == null and listed[i]) {
            extra = i;
            break;
        };
        const i = extra orelse break;
        _ = try op(ops.fremovexattr, .{ fd, acl_attributes[i] });
    }
}

/// Called before each named step; a test hook can stop the program there.
/// In a replaceable build (tests, a tool's -Dtest-ops artifact) `fail_fn`
/// can also make the step fail; in any other build it is never asked.
pub const Faults = struct {
    /// Passed to both functions.
    ctx: ?*anyopaque = null,
    reach_fn: ?*const fn (?*anyopaque, []const u8) void = null,
    /// True makes the step fail. Asked only in a replaceable build.
    fail_fn: ?*const fn (?*anyopaque, []const u8) bool = null,

    /// Call `reach_fn`, when there is one, with the name of the step about
    /// to run.
    pub fn reach(f: Faults, step: []const u8) void {
        if (f.reach_fn) |r| r(f.ctx, step);
    }

    /// Reach `step`, then whether a test asked it to fail.
    pub fn fails(f: Faults, step: []const u8) bool {
        f.reach(step);
        if (comptime !replaceable) return false;
        const ff = f.fail_fn orelse return false;
        return ff(f.ctx, step);
    }
};

/// The refusal text for a step a test made fail: Python's str() of
/// OSError(errno.EIO, "injected failure at STEP"). It is a refusal, so
/// describe() does not apply to it.
pub fn injected(a: Allocator, why: *Why, step: []const u8) Error {
    return refuse(a, why, "[Errno 5] injected failure at {s}", .{step});
}

fn existsIn(dir: sys.fd_t, name: []const u8) bool {
    _ = fsx.statAt(dir, name, false) catch return false;
    return true;
}

fn exists(path: []const u8) bool {
    return existsIn(fsx.cwd, path);
}

/// The process umask, read from the Umask line of /proc/self/status
/// (Linux 4.7 and later) so that no other thread sees it changed. Without
/// that line it is set to 0 and back, which another thread creating a file
/// at that moment would see.
fn currentUmask() u32 {
    if (umaskFromProc()) |m| return m;
    const old = linux.syscall1(.umask, 0);
    _ = linux.syscall1(.umask, old);
    return @intCast(old);
}

fn umaskFromProc() ?u32 {
    const fd = sys.openat(fsx.cwd, "/proc/self/status", .{}, 0) catch return null;
    defer sys.close(fd);
    var buf: [4096]u8 = undefined;
    var len: usize = 0;
    while (len < buf.len) {
        const n = sys.read(fd, buf[len..]) catch return null;
        if (n == 0) break;
        len += n;
    }
    var lines = std.mem.splitScalar(u8, buf[0..len], '\n');
    while (lines.next()) |line| {
        const rest = if (std.mem.startsWith(u8, line, "Umask:")) line["Umask:".len..] else continue;
        return std.fmt.parseInt(u32, std.mem.trim(u8, rest, " \t"), 8) catch null;
    }
    return null;
}

/// Mode for a new file: an existing file's mode, otherwise 0644 less the
/// umask. A symbolic link is not a mode to copy. The mode of an existing
/// file includes its set-id bits: a caller that creates the new file as
/// itself, with no chown to the existing owner, passes the result through
/// `fsx.setIdSafeMode` with the stat of the file it created.
pub fn createMode(existing: ?fsx.Stat) u32 {
    if (existing) |st| if (!st.isLink()) return st.perm();
    return 0o644 & ~currentUmask();
}

/// Mode for a new file: the existing file's mode, otherwise 0644 less the
/// umask.
pub fn fileMode(path: []const u8) u32 {
    if (fsx.statAt(fsx.cwd, path, false)) |st| return createMode(st) else |_| {}
    return createMode(null);
}

/// Open `path` read-only, fsync it and close it. For a directory, that
/// makes a rename or a new name in it durable. The open passes
/// `O_DIRECTORY` and `O_NONBLOCK`, so a FIFO returns `ENOTDIR`.
/// A failed close is returned with `sys.last_errno` set.
/// A close that EINTR interrupts is not retried and is not an error, as
/// `sys.result` treats EINTR. The close goes through `ops.close`. On an
/// earlier error the cleanup close is ignored and that errno is kept.
pub fn fsyncDir(path: []const u8) sys.Error!void {
    const fd = try sys.openat(fsx.cwd, path, .{ .DIRECTORY = true, .NONBLOCK = true }, 0);
    try syncAndClose(fd);
}

/// fsync `fd` and close it once through `ops.close`. A failed close is
/// returned with `sys.last_errno` set. A close that EINTR interrupts is
/// not retried and is not an error. On an earlier error the cleanup
/// close is ignored and that errno is kept.
fn syncAndClose(fd: sys.fd_t) sys.Error!void {
    var open = true;
    errdefer if (open) closeDiscarded(fd);
    try sys.fsync(fd);
    open = false;
    try closeTemp(fd);
}

fn modeIn(dir: sys.fd_t, name: []const u8) u32 {
    if (fsx.statAt(dir, name, false)) |st| return createMode(st) else |_| {}
    return createMode(null);
}

fn readMetadataIn(a: Allocator, dir: sys.fd_t, name: []const u8, label: []const u8, why: *Why) Error!Metadata {
    const fd = sys.openat(dir, name, .{ .NOFOLLOW = true, .NONBLOCK = true }, 0) catch |err| {
        why.open_path = label;
        return err;
    };
    defer sys.close(fd);
    return readMetadataFd(a, fd, label, why);
}

fn openNoFollowDir(dir: sys.fd_t, name: []const u8) sys.Error!sys.fd_t {
    const flags: sys.O = .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true };
    return sys.openat(dir, name, flags, 0);
}

/// Directory `path` with every component opened `O_DIRECTORY|O_NOFOLLOW`.
/// The returned fd is owned by the caller. `..` is a real directory entry.
fn pinDirFrom(root: sys.fd_t, path: []const u8) sys.Error!sys.fd_t {
    var cur: sys.fd_t = root;
    var owned = false;
    errdefer if (owned) sys.close(cur);
    if (std.fs.path.isAbsolute(path)) {
        cur = try openNoFollowDir(root, "/");
        owned = true;
    }
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        const next = try openNoFollowDir(cur, part);
        if (owned) sys.close(cur);
        cur = next;
        owned = true;
    }
    if (!owned) {
        cur = try openNoFollowDir(root, ".");
        owned = true;
    }
    return cur;
}

fn mkdirLeaf(dir: sys.fd_t, name: []const u8) sys.Error!void {
    var zb: [sys.path_max:0]u8 = undefined;
    const z = try sys.z(&zb, name);
    _ = try sys.call(linux.mkdirat, .{ dir, z.ptr, @as(linux.mode_t, 0o777) });
}

fn randomU64() u64 {
    var raw: [8]u8 = undefined;
    if (sys.call(linux.getrandom, .{ &raw, raw.len, @as(u32, 0) })) |_| {
        return std.mem.readInt(u64, &raw, .little);
    } else |_| {}
    return @as(u64, @intCast(linux.getpid())) *% 0x9E3779B97F4A7C15 +% @as(u64, @truncate(@as(u128, @intFromPtr(&raw))));
}

fn writeTempLeaf(base: []const u8, buf: []u8) error{InvalidArgument}![]u8 {
    const pid = linux.getpid();
    const rnd = randomU64();
    if (std.fmt.bufPrint(buf, ".{s}.{d}.{x:0>16}.tmp", .{ base, pid, rnd })) |full| {
        if (full.len <= 255) return full;
    } else |_| {}
    return std.fmt.bufPrint(buf, ".{d}.{x:0>16}.tmp", .{ pid, rnd }) catch return error.InvalidArgument;
}

fn createExclusive(dir: sys.fd_t, base: []const u8, name_buf: []u8, name_len: *usize) sys.Error!sys.fd_t {
    const flags: sys.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true };
    var attempt: u8 = 0;
    while (attempt < 16) : (attempt += 1) {
        const name = writeTempLeaf(base, name_buf) catch return error.InvalidArgument;
        name_len.* = name.len;
        if (openTempIn(dir, name, flags, 0o600)) |fd| return fd else |err| {
            if (err == error.Exists) continue;
            return err;
        }
    }
    return error.Exists;
}

fn openAnonymous(dir: sys.fd_t) sys.Error!?sys.fd_t {
    if (comptime @hasField(sys.O, "TMPFILE")) {
        const flags: sys.O = .{
            .ACCMODE = .WRONLY,
            .CLOEXEC = true,
            .DIRECTORY = true,
            .TMPFILE = true,
        };
        if (openTempIn(dir, ".", flags, 0o600)) |fd| return fd else |_| return null;
    }
    return null;
}

fn openReplacement(dir: sys.fd_t, base: []const u8, name_buf: []u8, name_len: *usize) sys.Error!struct { fd: sys.fd_t, anon: bool } {
    if (try openAnonymous(dir)) |fd| {
        name_len.* = 0;
        return .{ .fd = fd, .anon = true };
    }
    return .{ .fd = try createExclusive(dir, base, name_buf, name_len), .anon = false };
}

fn linkAnon(fd: sys.fd_t, dir: sys.fd_t, name: []const u8) sys.Error!void {
    var proc: [64]u8 = undefined;
    const text = std.fmt.bufPrint(&proc, "/proc/self/fd/{d}", .{@as(u32, @intCast(fd))}) catch return error.InvalidArgument;
    var zz: [sys.path_max:0]u8 = undefined;
    const p = try sys.z(&zz, text);
    var zb: [sys.path_max:0]u8 = undefined;
    const zname = try sys.z(&zb, name);
    _ = try sys.call(linux.linkat, .{ fsx.cwd, p.ptr, dir, zname.ptr, linux.AT.SYMLINK_FOLLOW });
}

fn materialize(fd: sys.fd_t, anon: bool, dir: sys.fd_t, base: []const u8, name_buf: []u8, name_len: *usize) sys.Error!void {
    if (!anon) return;
    var attempt: u8 = 0;
    while (attempt < 16) : (attempt += 1) {
        const name = writeTempLeaf(base, name_buf) catch return error.InvalidArgument;
        name_len.* = name.len;
        linkAnon(fd, dir, name) catch |err| {
            if (err == error.Exists) continue;
            name_len.* = 0;
            return err;
        };
        return;
    }
    name_len.* = 0;
    return error.Exists;
}

fn identityFlags() sys.O {
    if (comptime @hasField(sys.O, "PATH")) return .{ .PATH = true, .NOFOLLOW = true, .CLOEXEC = true };
    return .{ .NONBLOCK = true, .NOFOLLOW = true, .CLOEXEC = true };
}

fn assertTempOurs(dir: sys.fd_t, name: []const u8, created: fsx.Stat) sys.Error!void {
    if (name.len == 0) {
        sys.last_errno = .INVAL;
        return error.InvalidArgument;
    }
    const pfd = try sys.openat(dir, name, identityFlags(), 0);
    const st = fsx.fstat(pfd) catch |err| {
        sys.close(pfd);
        return err;
    };
    sys.close(pfd);
    if (st.dev != created.dev or st.ino != created.ino or st.nlink != 1 or !st.isReg()) {
        sys.last_errno = .INVAL;
        return error.InvalidArgument;
    }
}

fn discardAt(dir: sys.fd_t, tmp: []const u8, created: fsx.Stat) void {
    const saved = sys.last_errno;
    defer sys.last_errno = saved;
    const cur = fsx.statAt(dir, tmp, false) catch return;
    if (cur.dev == created.dev and cur.ino == created.ino) sys.unlinkat(dir, tmp, 0) catch {};
}

fn publishFd(a: Allocator, parent_dir: sys.fd_t, why: ?*Why) sys.Error!void {
    var open = true;
    errdefer if (open) {
        const saved = sys.last_errno;
        defer sys.last_errno = saved;
        _ = fsx.publish_ops.close(parent_dir);
    };
    sys.fsync(parent_dir) catch |err| return reportAt(a, why, err, null, null);
    open = false;
    _ = sys.result(fsx.publish_ops.close(parent_dir)) catch |err| return reportAt(a, why, err, null, null);
}

/// os.makedirs(path, exist_ok=True): a name that exists as something
/// other than a directory is EEXIST, as Python re-raises FileExistsError,
/// and a name under a file is ENOTDIR. Symlink components are not followed.
/// The recursion below a name only runs when that name is absent, as Python
/// checks `exists(head)` first and swallows the recursion's FileExistsError.
/// A directory created here is durable only after its parent is fsynced.
pub fn makedirs(path: []const u8) sys.Error!void {
    var failed_path: ?[]const u8 = null;
    return makedirsTracked(path, &failed_path);
}

/// `makedirs`, also returning the path passed to the system call that
/// failed. The slice points into `path` and remains null on success.
pub fn makedirsTracked(path: []const u8, failed_path: *?[]const u8) sys.Error!void {
    failed_path.* = null;
    if (fsx.statAt(fsx.cwd, path, true)) |st| {
        if (st.isDir()) return;
        failed_path.* = path;
        return error.Exists;
    } else |_| {}
    if (std.fs.path.dirname(path)) |parent| if (parent.len > 0) {
        if (fsx.statAt(fsx.cwd, parent, true)) |_| {} else |_| {
            makedirsTracked(parent, failed_path) catch |err| switch (err) {
                error.Exists => failed_path.* = null,
                else => return err,
            };
        }
    };
    const parent_name = if (std.fs.path.dirname(path)) |d| (if (d.len > 0) d else ".") else ".";
    const parent_fd = pinDirFrom(fsx.cwd, parent_name) catch |err| {
        failed_path.* = path;
        return err;
    };
    const leaf = std.fs.path.basename(path);
    mkdirLeaf(parent_fd, leaf) catch |err| switch (err) {
        error.Exists => {
            // A name another process created meanwhile passes only when
            // it is a directory; anything else keeps Python's EEXIST.
            const st = fsx.statAt(parent_fd, leaf, true) catch {
                closeDiscarded(parent_fd);
                failed_path.* = path;
                return error.Exists;
            };
            if (!st.isDir()) {
                closeDiscarded(parent_fd);
                failed_path.* = path;
                return error.Exists;
            }
        },
        else => {
            closeDiscarded(parent_fd);
            failed_path.* = path;
            return err;
        },
    };
    syncAndClose(parent_fd) catch |err| {
        failed_path.* = path;
        return err;
    };
}

test "makedirs surfaces the errnos of os.makedirs with exist_ok" {
    const gpa = std.testing.allocator;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const base = try std.fmt.allocPrint(gpa, "{s}/.zig-cache/zig-common-makedirs-{d}", .{ cwd, linux.getpid() });
    defer gpa.free(base);
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, base)).ptr, 0o700);
    defer fsx.deleteTree(gpa, fsx.cwd, base) catch {};

    // an existing directory passes, as Python's isdir branch does
    try makedirs(base);

    const file = try std.fmt.allocPrint(gpa, "{s}/f", .{base});
    defer gpa.free(file);
    const fd = try sys.openat(fsx.cwd, file, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    sys.close(fd);
    try std.testing.expectError(error.Exists, makedirs(file));
    try std.testing.expectEqualStrings("[Errno 17] File exists", sys.describe(error.Exists));

    const below_file = try std.fmt.allocPrint(gpa, "{s}/f/child", .{base});
    defer gpa.free(below_file);
    try std.testing.expectError(error.NotDir, makedirs(below_file));
    try std.testing.expectEqualStrings("[Errno 20] Not a directory", sys.describe(error.NotDir));

    // a dangling link at the final name also raises EEXIST in Python
    const dangling = try std.fmt.allocPrint(gpa, "{s}/dangling", .{base});
    defer gpa.free(dangling);
    _ = linux.symlinkat("nowhere", fsx.cwd, (try sys.z(&zb, dangling)).ptr);
    try std.testing.expectError(error.Exists, makedirs(dangling));

    // a symlink component is not followed
    const below_dangling = try std.fmt.allocPrint(gpa, "{s}/dangling/child", .{base});
    defer gpa.free(below_dangling);
    try std.testing.expectError(error.NotDir, makedirs(below_dangling));
    try std.testing.expectEqualStrings("[Errno 20] Not a directory", sys.describe(error.NotDir));

    // A caller receives the ancestor passed to the mkdir that failed, not
    // the deeper leaf whose recursive creation was requested.
    const nested_target = try std.fmt.allocPrint(gpa, "{s}/dangling/child/grandchild/file", .{base});
    defer gpa.free(nested_target);
    const failed_ancestor = try std.fmt.allocPrint(gpa, "{s}/dangling/child", .{base});
    defer gpa.free(failed_ancestor);
    var why: Why = .{};
    defer why.deinit(gpa);
    try std.testing.expectError(error.NotDir, atomicWrite(gpa, nested_target, "x", .{}, &why));
    const quoted = try pytext.reprStrAlloc(gpa, failed_ancestor);
    defer gpa.free(quoted);
    const want = try std.fmt.allocPrint(gpa, "[Errno 20] Not a directory: {s}", .{quoted});
    defer gpa.free(want);
    try std.testing.expectEqualStrings(want, why.msg);
}

/// What `atomicWrite` gives the new file besides its bytes, and the names
/// of its fault points.
pub const WriteOptions = struct {
    /// The permission bits. Null takes those of the metadata source, or,
    /// for a new file without one, 0644 less the umask.
    mode: ?u32 = null,
    /// A file whose owner, group, mode and ACLs the new file gets in place
    /// of the existing file's.
    metadata_from: ?[]const u8 = null,
    faults: Faults = .{},
    /// The first part of each fault point's name: `STEP.write`,
    /// `STEP.fsync` and `STEP.rename`.
    step: []const u8 = "write",
    /// When set, `anchor.writeAt` re-reads metadata from this directory
    /// entry after the temporary file is synced. The snapshot was taken
    /// from that name, which may be a different file from the destination.
    metadata_at: ?struct { dir: sys.fd_t, name: []const u8, label: []const u8 } = null,
};

/// atomic_write: replace `path` only after its bytes and access metadata
/// are durable. The temporary file is synced and closed before the rename.
/// A failed close is reported the way a failed write or fsync is, with
/// no path in the message; the temporary file is removed and the
/// destination is left as it was. The descriptor is closed once on every
/// path. A close that EINTR interrupts is not retried, as Linux has freed
/// the descriptor, and is not an error, as `sys.result` treats EINTR; the
/// fsync before it has already flushed the bytes. An existing file keeps
/// its owner, mode and ACL forms, including the absence of one;
/// `metadata_from` names another file whose metadata to apply. Fault
/// points STEP.write, STEP.fsync and STEP.rename precede those
/// operations, and in a replaceable build can fail them (Faults.fails);
/// the destination is never unlinked first. The close goes through
/// `ops.close`. After the rename the parent directory is synced and closed
/// through that same call. A failed close of the directory is reported
/// with no path, and the destination keeps the bytes the rename published.
/// Everything it allocates from `a` is freed before it returns, except the
/// failure message in `why`. Call `why.deinit(a)` after any error.
pub fn atomicWrite(a: Allocator, path: []const u8, data: []const u8, opts: WriteOptions, why: *Why) Error!void {
    sys.last_errno = .SUCCESS;
    const parent = if (std.fs.path.dirname(path)) |d| (if (d.len > 0) d else ".") else ".";
    var failed_path: ?[]const u8 = null;
    makedirsTracked(parent, &failed_path) catch |err| return failOs(a, why, err, failed_path orelse parent, null);
    const parent_fd = pinDirFrom(fsx.cwd, parent) catch |err| return failOs(a, why, err, parent, null);
    var parent_open = true;
    errdefer if (parent_open) {
        const saved = sys.last_errno;
        sys.close(parent_fd);
        sys.last_errno = saved;
    };

    const base = std.fs.path.basename(path);
    if (fsx.statAt(parent_fd, base, false)) |st| {
        if (st.isLink()) return refuse(a, why, "refusing to replace a symlink: {s}", .{path});
    } else |_| {}
    const metadata_path: ?[]const u8 = opts.metadata_from orelse (if (existsIn(parent_fd, base)) path else null);
    var metadata: ?Metadata = null;
    defer if (metadata) |m| m.deinit(a);
    if (metadata_path) |mp| {
        var inner: Why = .{};
        defer inner.deinit(a);
        const loaded = if (opts.metadata_from == null)
            readMetadataIn(a, parent_fd, base, path, &inner)
        else
            readMetadata(a, mp, &inner);
        metadata = loaded catch |err|
            return refuseAccess(a, why, "cannot read access metadata for {s}: {s}", mp, err, inner);
    }
    const mode: u32 = opts.mode orelse (if (metadata) |m| m.info.perm() else modeIn(parent_fd, base));

    {
        const step = try a.print("{s}.write", .{opts.step});
        defer a.free(step);
        if (opts.faults.fails(step)) return injected(a, why, step);
    }
    var name_buf: [sys.path_max]u8 = undefined;
    var name_len: usize = 0;
    const opened = openReplacement(parent_fd, base, &name_buf, &name_len) catch |err|
        return failOs(a, why, err, if (name_len > 0) name_buf[0..name_len] else path, null);
    const fd = opened.fd;
    const created = fsx.fstat(fd) catch |err| {
        const failed = failOs(a, why, err, null, null);
        const saved = sys.last_errno;
        closeDiscarded(fd);
        if (name_len > 0) sys.unlinkat(parent_fd, name_buf[0..name_len], 0) catch {};
        sys.last_errno = saved;
        return failed;
    };
    ops.created(fd);
    var file_open = true;
    var renamed = false;
    errdefer if (!renamed and name_len > 0) discardAt(parent_fd, name_buf[0..name_len], created);
    defer if (file_open) closeDiscarded(fd);
    writeTemp(fd, data) catch |err| return failOs(a, why, err, null, null);
    {
        var inner: Why = .{};
        defer inner.deinit(a);
        restoreMetadata(a, fd, metadata, mode, &inner) catch |err| return refuse(a, why, "cannot preserve access metadata for {s}: {s}", .{ path, if (err == error.Refused) inner.msg else describe(err) });
    }
    {
        const step = try a.print("{s}.fsync", .{opts.step});
        defer a.free(step);
        if (opts.faults.fails(step)) return injected(a, why, step);
    }
    _ = op(ops.fsync, .{fd}) catch |err| return failOs(a, why, err, null, null);
    if (metadata) |m| {
        var inner: Why = .{};
        defer inner.deinit(a);
        const current = if (opts.metadata_from == null)
            readMetadataIn(a, parent_fd, base, metadata_path.?, &inner)
        else
            readMetadata(a, metadata_path.?, &inner);
        const got = current catch |err|
            return refuseAccess(a, why, "cannot recheck access metadata for {s}: {s}", metadata_path.?, err, inner);
        defer got.deinit(a);
        if (!sameMetadata(got, m)) return refuse(a, why, "access metadata of {s} changed before {s} was replaced", .{ metadata_path.?, path });
    }
    materialize(fd, opened.anon, parent_fd, base, &name_buf, &name_len) catch |err|
        return failOs(a, why, err, if (name_len > 0) name_buf[0..name_len] else path, null);
    assertTempOurs(parent_fd, name_buf[0..name_len], created) catch |err| {
        if (err == error.InvalidArgument) return refuse(a, why, "temporary file changed before it was published: {s}", .{path});
        return failOs(a, why, err, name_buf[0..name_len], null);
    };
    file_open = false;
    closeTemp(fd) catch |err| return failOs(a, why, err, null, null);
    {
        const step = try a.print("{s}.rename", .{opts.step});
        defer a.free(step);
        if (opts.faults.fails(step)) return injected(a, why, step);
    }
    assertTempOurs(parent_fd, name_buf[0..name_len], created) catch |err| {
        if (err == error.InvalidArgument) return refuse(a, why, "temporary file changed before it was published: {s}", .{path});
        return failOs(a, why, err, name_buf[0..name_len], null);
    };
    if (fsx.statAt(parent_fd, base, false)) |st| {
        if (st.isLink()) return refuse(a, why, "refusing to replace a symlink: {s}", .{path});
    } else |_| {}
    renameAt(parent_fd, name_buf[0..name_len], parent_fd, base) catch |err|
        return failOs(a, why, err, name_buf[0..name_len], path);
    renamed = true;
    parent_open = false;
    syncAndClose(parent_fd) catch |err| return failOs(a, why, err, null, null);
}

/// True when `name` is absolute or has a ".." path component.
/// `a..b` and `..x` are ordinary file names.
fn nameEscapesDir(name: []const u8) bool {
    if (std.fs.path.isAbsolute(name)) return true;
    var it = std.mem.splitScalar(u8, name, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return true;
    }
    return false;
}

/// atomic_write pinned to an open directory: replace `dir/name` with
/// `bytes` at exactly `mode`, whatever the process umask leaves, as
/// the tools' metrics writer does with the descriptor it holds. The
/// bytes go to a temporary file in the same directory as `name`, synced
/// and closed, and only then renamed over the destination. A nested
/// name puts that file in the parent of the final component.
/// `sub/metrics` uses `sub/.metrics.` plus the process id, a random
/// suffix and `.tmp`. An absolute name, or a name with a ".."
/// component, is `error.InvalidArgument` and creates nothing. A name
/// such as `a..b` or `..x` is an ordinary file name. A failed write,
/// fchmod, fsync or close is returned with `sys.last_errno` set to its
/// errno; the destination is left as it was and the temporary file is
/// removed. A write lost on NFS may be reported only by the close. The
/// temporary descriptor is closed once on every path. A close that EINTR
/// interrupts is not retried, as Linux has freed the descriptor, and is
/// not an error, as `sys.result` treats EINTR; the fsync before it has
/// already flushed the bytes. After the rename, the directory that
/// received the new name is opened, synced and closed, the same steps
/// as `fsx.fsyncNameParent`. A nested name opens that parent.
/// A name in the caller's directory opens `.`
/// and leaves the caller's descriptor open. That close goes through
/// `fsx.publish_ops`. A failed close is returned and the destination
/// keeps the bytes the rename published. Shares atomicWrite's write,
/// sync, close and rename steps, through the same ops a replaceable
/// build may fail. The temporary name comes from `fsx.tmpName`. This
/// call allocates nothing; `a` stays for source compatibility. It
/// passes no `Why`, so a failure builds no message.
/// `atomicWriteAtWhy` is this walk and fills one.
pub fn atomicWriteAt(a: Allocator, dir: sys.fd_t, name: []const u8, data: []const u8, mode: u32) (Allocator.Error || sys.Error)!void {
    return atomicWriteAtWhy(a, dir, name, data, mode, null);
}

/// `atomicWriteAt` with Python's OSError text in `why`. Null `why`
/// builds no text and allocates nothing. A non-null `why` is filled
/// from `failOs`, and the caller frees it with `why.deinit(a)`. A
/// message already in `why` is freed first. An absolute name, or a
/// name with a ".." component, is `error.InvalidArgument` and leaves
/// `why` as it was. The open of the temporary names that file.
/// `fchmod`, `write`, `fsync` and `close` name no file: they are
/// descriptor calls, and Python 3.14.10's `os.fchmod`, `os.write`,
/// `os.fsync` and `os.close` leave the filename empty. The rename
/// names the temporary and then the destination, as `os.replace`
/// does. Opening the parent names that directory. The parent's
/// `fsync` and `close` name no file. `sys.last_errno` stays the errno
/// of the failed step.
pub fn atomicWriteAtWhy(a: Allocator, dir: sys.fd_t, name: []const u8, data: []const u8, mode: u32, why: ?*Why) (Allocator.Error || sys.Error)!void {
    sys.last_errno = .SUCCESS;
    if (nameEscapesDir(name)) return error.InvalidArgument;
    const base = std.fs.path.basename(name);
    if (base.len == 0 or std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..")) return error.InvalidArgument;
    const parent = std.fs.path.dirname(name) orelse ".";
    const parent_fd = pinDirFrom(dir, parent) catch |err| return reportAt(a, why, err, parent, null);
    var parent_open = true;
    defer if (parent_open) {
        const saved = sys.last_errno;
        defer sys.last_errno = saved;
        _ = fsx.publish_ops.close(parent_fd);
    };
    var name_buf: [sys.path_max]u8 = undefined;
    var name_len: usize = 0;
    const opened = openReplacement(parent_fd, base, &name_buf, &name_len) catch |err|
        return reportAt(a, why, err, if (name_len > 0) name_buf[0..name_len] else parent, null);
    const fd = opened.fd;
    const created = fsx.fstat(fd) catch |err| {
        closeDiscarded(fd);
        if (name_len > 0) sys.unlinkat(parent_fd, name_buf[0..name_len], 0) catch {};
        return reportAt(a, why, err, null, null);
    };
    var file_open = true;
    var done = false;
    defer {
        if (file_open) closeDiscarded(fd);
        if (!done and name_len > 0) discardAt(parent_fd, name_buf[0..name_len], created);
    }
    // Stay 0600 until the bytes are durable, then set the caller's mode.
    writeTemp(fd, data) catch |err| return reportAt(a, why, err, null, null);
    _ = op(ops.fsync, .{fd}) catch |err| return reportAt(a, why, err, null, null);
    _ = op(ops.fchmod, .{ fd, mode }) catch |err| return reportAt(a, why, err, null, null);
    _ = op(ops.fsync, .{fd}) catch |err| return reportAt(a, why, err, null, null);
    materialize(fd, opened.anon, parent_fd, base, &name_buf, &name_len) catch |err|
        return reportAt(a, why, err, if (name_len > 0) name_buf[0..name_len] else null, null);
    assertTempOurs(parent_fd, name_buf[0..name_len], created) catch |err|
        return reportAt(a, why, err, if (name_len > 0) name_buf[0..name_len] else null, null);
    file_open = false;
    closeTemp(fd) catch |err| return reportAt(a, why, err, null, null);
    assertTempOurs(parent_fd, name_buf[0..name_len], created) catch |err|
        return reportAt(a, why, err, name_buf[0..name_len], name);
    renameAt(parent_fd, name_buf[0..name_len], parent_fd, base) catch |err|
        return reportAt(a, why, err, name_buf[0..name_len], name);
    done = true;
    parent_open = false;
    try publishFd(a, parent_fd, why);
}

/// Python's text for one failed step. Null `why` returns `err` and
/// allocates nothing. The free of an old message and the allocation of
/// the new one sit between the failed call and the caller's read of
/// `sys.last_errno`, so that errno is restored around them. `failOs`
/// reads it while building the text.
fn reportAt(a: Allocator, why: ?*Why, err: sys.Error, path: ?[]const u8, path2: ?[]const u8) sys.Error {
    if (why) |w| {
        const saved = sys.last_errno;
        defer sys.last_errno = saved;
        w.deinit(a);
        sys.last_errno = saved;
        // failOs returns the same sys.Error it was given.
        const kept: sys.Error = @errorCast(failOs(a, w, err, path, path2));
        return kept;
    }
    return err;
}

var saved_nofile: linux.rlimit = undefined;
var nofile_lowered = false;

fn renameThenExhaustFiles(old_dir: sys.fd_t, old_path: [*:0]const u8, new_dir: sys.fd_t, new_path: [*:0]const u8) usize {
    const rc = linux.renameat(old_dir, old_path, new_dir, new_path);
    if (linux.errno(rc) != .SUCCESS) return rc;
    if (linux.errno(linux.prlimit(0, .NOFILE, null, &saved_nofile)) != .SUCCESS) return @bitCast(-@as(isize, @backingInt(linux.E.IO)));
    const none: linux.rlimit = .{ .cur = 0, .max = saved_nofile.max };
    if (linux.errno(linux.prlimit(0, .NOFILE, &none, null)) != .SUCCESS) return @bitCast(-@as(isize, @backingInt(linux.E.IO)));
    nofile_lowered = true;
    return rc;
}

fn restoreFileLimit() void {
    if (nofile_lowered) _ = linux.prlimit(0, .NOFILE, &saved_nofile, null);
    nofile_lowered = false;
}

test "Why.deinit frees a refusal's message only when it was allocated" {
    const gpa = std.testing.allocator;
    var why: Why = .{};
    why.deinit(gpa);
    try std.testing.expectEqual(error.Refused, refuse(gpa, &why, "cannot {s}", .{"write"}));
    try std.testing.expectEqualStrings("cannot write", why.msg);
    why.deinit(gpa);
    try std.testing.expectEqualStrings("", why.msg);
    try std.testing.expectEqual(error.Refused, refuse(std.testing.failing_allocator, &why, "cannot {s}", .{"write"}));
    try std.testing.expectEqualStrings("refused", why.msg);
    why.deinit(gpa);
    try std.testing.expectEqualStrings("", why.msg);
}

test "an OOM while formatting any OSError path keeps the system error" {
    const gpa = std.testing.allocator;
    var why: Why = .{};
    try std.testing.expectEqual(error.NoSpace, failOs(std.testing.failing_allocator, &why, error.NoSpace, "path", null));
    try std.testing.expectEqualStrings("refused", why.msg);
    why.deinit(gpa);

    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 1 });
    try std.testing.expectEqual(error.NoSpace, failOs(failing.allocator(), &why, error.NoSpace, "path", null));
    try std.testing.expectEqualStrings("refused", why.msg);
    why.deinit(gpa);

    for (0..3) |fail_index| {
        var two_path_failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index });
        try std.testing.expectEqual(error.NoSpace, failOs(two_path_failing.allocator(), &why, error.NoSpace, "old", "new"));
        try std.testing.expectEqualStrings("refused", why.msg);
        why.deinit(gpa);
    }
}

test "atomicWrite keeps the mode and refuses a symlink" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var pb: [sys.path_max]u8 = undefined;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const base = try std.mem.print(&pb, "{s}/.zig-cache/zig-common-atomic-{d}", .{ cwd, linux.getpid() });
    try makedirs(base);
    defer fsx.deleteTree(a, fsx.cwd, base) catch {};
    const p = try a.print("{s}/j.json", .{base});
    var why: Why = .{};
    defer why.deinit(a);
    try atomicWrite(a, p, "one\n", .{ .mode = 0o640 }, &why);
    try std.testing.expectEqual(@as(u32, 0o640), (try fsx.statAt(fsx.cwd, p, false)).perm());
    try atomicWrite(a, p, "two\n", .{}, &why);
    try std.testing.expectEqual(@as(u32, 0o640), (try fsx.statAt(fsx.cwd, p, false)).perm());
    const f = try fsx.openRegular(fsx.cwd, p, false);
    defer sys.close(f.fd);
    try std.testing.expectEqualStrings("two\n", try fsx.readAll(a, f.fd, 100));
    const link = try a.print("{s}/l.json", .{base});
    var zl: [sys.path_max:0]u8 = undefined;
    var zt: [sys.path_max:0]u8 = undefined;
    _ = linux.symlinkat((try sys.z(&zt, p)).ptr, fsx.cwd, (try sys.z(&zl, link)).ptr);
    try std.testing.expectError(error.Refused, atomicWrite(a, link, "x", .{}, &why));
    try std.testing.expect(std.mem.startsWith(u8, why.msg, "refusing to replace a symlink"));
    const planted = try a.print("{s}/.j.json.new", .{base});
    const planted_fd = try sys.openat(fsx.cwd, planted, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600);
    try sys.writeAll(planted_fd, "keep\n");
    sys.close(planted_fd);
    try atomicWrite(a, p, "three\n", .{}, &why);
    const kept = try fsx.openRegular(fsx.cwd, planted, false);
    defer sys.close(kept.fd);
    try std.testing.expectEqualStrings("keep\n", try fsx.readAll(a, kept.fd, 16));
    const live = try fsx.openRegular(fsx.cwd, p, false);
    defer sys.close(live.fd);
    try std.testing.expectEqualStrings("three\n", try fsx.readAll(a, live.fd, 16));
}

fn failAt(ctx: ?*anyopaque, step: []const u8) bool {
    const want: *const []const u8 = @ptrCast(@alignCast(ctx.?));
    return std.mem.eql(u8, want.*, step);
}

test "a step a test makes fail leaves the destination and no temporary file" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const dir = try a.print("{s}/.zig-cache/fails-test-{d}", .{ cwd, linux.getpid() });
    try makedirs(dir);
    defer fsx.deleteTree(a, fsx.cwd, dir) catch {};
    const path = try a.print("{s}/f", .{dir});
    var why: Why = .{};
    defer why.deinit(a);
    try atomicWrite(a, path, "old\n", .{}, &why);
    for ([_][]const u8{ "j.write", "j.fsync", "j.rename" }) |step| {
        var want: []const u8 = step;
        const faults: Faults = .{ .ctx = @ptrCast(&want), .fail_fn = failAt };
        try std.testing.expectError(error.Refused, atomicWrite(a, path, "new\n", .{ .faults = faults, .step = "j" }, &why));
        try std.testing.expectEqualStrings(try a.print("[Errno 5] injected failure at {s}", .{step}), why.msg);
        const f = try fsx.openRegular(fsx.cwd, path, false);
        defer sys.close(f.fd);
        try std.testing.expectEqualStrings("old\n", try fsx.readAll(a, f.fd, 16));
        try std.testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, try a.print("{s}/.f.new", .{dir}), false));
        why.deinit(a);
    }
}

test "opening a file in an unwritable directory names the temporary file" {
    if (linux.geteuid() == 0) return;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const dir = try a.print("{s}/.zig-cache/atomic-ro-{d}", .{ cwd, linux.getpid() });
    try makedirs(dir);
    const directory = try sys.openat(fsx.cwd, dir, .{ .DIRECTORY = true }, 0);
    _ = linux.fchmod(directory, 0o555);
    sys.close(directory);
    defer {
        const again = sys.openat(fsx.cwd, dir, .{ .DIRECTORY = true }, 0) catch unreachable;
        _ = linux.fchmod(again, 0o755);
        sys.close(again);
        fsx.deleteTree(a, fsx.cwd, dir) catch {};
    }
    const path = try a.print("{s}/metrics.prom", .{dir});
    var why: Why = .{};
    defer why.deinit(a);
    try std.testing.expectError(error.AccessDenied, atomicWrite(a, path, "x\n", .{}, &why));
    try std.testing.expect(std.mem.indexOf(u8, why.msg, "[Errno 13] Permission denied: ") != null);
    try std.testing.expect(std.mem.indexOf(u8, why.msg, ".metrics.prom.") != null);
    try std.testing.expect(std.mem.indexOf(u8, why.msg, ".tmp") != null);
    try std.testing.expect(std.mem.indexOf(u8, why.msg, ".metrics.prom.new") == null);
}

test "atomicWrite frees what it allocates" {
    const gpa = std.testing.allocator;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const dir = try std.fmt.allocPrint(gpa, "{s}/.zig-cache/atomic-noleak-{d}", .{ cwd, linux.getpid() });
    defer gpa.free(dir);
    try makedirs(dir);
    defer fsx.deleteTree(gpa, fsx.cwd, dir) catch {};
    const path = try std.fmt.allocPrint(gpa, "{s}/j.json", .{dir});
    defer gpa.free(path);
    var why: Why = .{};
    try atomicWrite(gpa, path, "one\n", .{}, &why);
    try atomicWrite(gpa, path, "two\n", .{}, &why);
    try std.testing.expectEqual(@as(usize, 0), why.msg.len);
}

test "atomicWrite publishes through the directory it already pinned" {
    const gpa = std.testing.allocator;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const dir = try std.fmt.allocPrint(gpa, "{s}/.zig-cache/atomic-parent-open-{d}", .{ cwd, linux.getpid() });
    defer gpa.free(dir);
    try makedirs(dir);
    defer fsx.deleteTree(gpa, fsx.cwd, dir) catch {};
    const path = try std.fmt.allocPrint(gpa, "{s}/f", .{dir});
    defer gpa.free(path);
    var why: Why = .{};
    defer why.deinit(gpa);
    const old_ops = ops.*;
    defer ops.* = old_ops;
    ops.renameat = renameThenExhaustFiles;
    defer restoreFileLimit();

    const wrote = atomicWrite(gpa, path, "new\n", .{}, &why);
    restoreFileLimit();
    try wrote;
    const live = try fsx.openRegular(fsx.cwd, path, false);
    defer sys.close(live.fd);
    const bytes = try fsx.readAll(gpa, live.fd, 16);
    defer gpa.free(bytes);
    try std.testing.expectEqualStrings("new\n", bytes);
}

test "an interrupted ACL read is retried" {
    const gpa = std.testing.allocator;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const dir = try std.fmt.allocPrint(gpa, "{s}/.zig-cache/atomic-eintr-{d}", .{ cwd, linux.getpid() });
    defer gpa.free(dir);
    try makedirs(dir);
    defer fsx.deleteTree(gpa, fsx.cwd, dir) catch {};
    const path = try std.fmt.allocPrint(gpa, "{s}/f", .{dir});
    defer gpa.free(path);
    const created = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o600);
    sys.close(created);
    const fd = try sys.openat(fsx.cwd, path, .{}, 0);
    defer sys.close(fd);
    const old = ops.*;
    defer ops.* = old;
    const S = struct {
        var left: u8 = 0;
        fn get(fd_: sys.fd_t, name: [:0]const u8, buf: []u8) usize {
            if (left > 0) {
                left -= 1;
                return @bitCast(-@as(isize, @backingInt(linux.E.INTR)));
            }
            return linux.fgetxattr(fd_, name.ptr, buf.ptr, buf.len);
        }
    };
    S.left = 2;
    ops.fgetxattr = S.get;
    var why: Why = .{};
    const acls = try readAcls(gpa, fd, &why);
    defer acls.deinit(gpa);
}

test "atomicWriteAt publishes the exact mode under any umask" {
    const gpa = std.testing.allocator;
    var pb: [sys.path_max]u8 = undefined;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const base = try std.mem.print(&pb, "{s}/.zig-cache/zig-common-atomic-at-{d}", .{ cwd, linux.getpid() });
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, base)).ptr, 0o700);
    const dir = try fsx.openDir(fsx.cwd, base, false);
    defer {
        fsx.deleteTree(gpa, fsx.cwd, base) catch {};
        sys.close(dir);
    }

    // the umask bites the create but not the published mode, which is
    // exactly what the caller names, as the metrics writer's chmod does
    const old: u32 = @intCast(linux.syscall1(.umask, 0o077));
    defer _ = linux.syscall1(.umask, old);
    try atomicWriteAt(gpa, dir, "metrics", "first\n", 0o644);
    const first = try fsx.statAt(dir, "metrics", false);
    try std.testing.expectEqual(@as(u32, 0o644), first.perm());

    // an existing destination is replaced with the mode it is given and
    // keeps its bytes when a step fails, with no temporary left behind
    try atomicWriteAt(gpa, dir, "metrics", "second\n", 0o640);
    const second = try fsx.statAt(dir, "metrics", false);
    try std.testing.expectEqual(@as(u32, 0o640), second.perm());
    const f = try fsx.openRegular(dir, "metrics", false);
    defer sys.close(f.fd);
    const second_text = try fsx.readAll(gpa, f.fd, 100);
    defer gpa.free(second_text);
    try std.testing.expectEqualStrings("second\n", second_text);

    const S = struct {
        var fail_fsync = false;
        fn fsync(fd_: sys.fd_t) usize {
            if (fail_fsync) return @bitCast(-@as(isize, @backingInt(linux.E.IO)));
            return linux.fsync(fd_);
        }
    };
    defer ops.* = .{};
    S.fail_fsync = true;
    ops.fsync = S.fsync;
    try std.testing.expectError(error.Unexpected, atomicWriteAt(gpa, dir, "metrics", "broken\n", 0o644));
    S.fail_fsync = false;
    const after = try fsx.openRegular(dir, "metrics", false);
    defer sys.close(after.fd);
    const after_text = try fsx.readAll(gpa, after.fd, 100);
    defer gpa.free(after_text);
    try std.testing.expectEqualStrings("second\n", after_text);
    var it = try fsx.DirIter.init(gpa, dir);
    defer it.deinit(gpa);
    while (try it.next()) |e| {
        try std.testing.expect(std.mem.indexOf(u8, e.name, ".tmp") == null);
    }
}

test "atomicWriteAt publishes a nested file in its own directory" {
    const gpa = std.testing.allocator;
    var pb: [sys.path_max]u8 = undefined;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const base = try std.mem.print(&pb, "{s}/.zig-cache/zig-common-atomic-nested-{d}", .{ cwd, linux.getpid() });
    fsx.deleteTree(gpa, fsx.cwd, base) catch {};
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, base)).ptr, 0o700);
    const dir = try fsx.openDir(fsx.cwd, base, false);
    defer {
        fsx.deleteTree(gpa, fsx.cwd, base) catch {};
        sys.close(dir);
    }
    _ = linux.mkdirat(dir, (try sys.z(&zb, "sub")).ptr, 0o700);
    const Check = struct {
        fn temps(alloc: Allocator, parent: sys.fd_t) !void {
            const sub = try fsx.openDir(parent, "sub", false);
            defer sys.close(sub);
            var it = try fsx.DirIter.init(alloc, sub);
            defer it.deinit(alloc);
            while (try it.next()) |e| {
                try std.testing.expect(std.mem.indexOf(u8, e.name, ".tmp") == null);
                try std.testing.expect(!std.mem.startsWith(u8, e.name, ".metrics."));
                try std.testing.expect(!std.mem.startsWith(u8, e.name, ".other."));
            }
        }
    };
    const created = try sys.openat(dir, "sub/metrics", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600);
    try sys.writeAll(created, "old\n");
    sys.close(created);

    // 0o077 would leave a created file at 0o600. The published mode is the
    // one named here, and the temporary file has to live in `sub`.
    const old_umask: u32 = @intCast(linux.syscall1(.umask, 0o077));
    defer _ = linux.syscall1(.umask, old_umask);
    try atomicWriteAt(gpa, dir, "sub/metrics", "new\n", 0o644);
    try std.testing.expectEqual(@as(u32, 0o644), (try fsx.statAt(dir, "sub/metrics", false)).perm());
    {
        const f = try fsx.openRegular(dir, "sub/metrics", false);
        defer sys.close(f.fd);
        const text = try fsx.readAll(gpa, f.fd, 32);
        defer gpa.free(text);
        try std.testing.expectEqualStrings("new\n", text);
    }
    try std.testing.expectError(error.NotFound, fsx.statAt(dir, ".sub", false));
    try Check.temps(gpa, dir);

    const saved_write = ops.*;
    defer ops.* = saved_write;
    const FailWrite = struct {
        fn write(_: sys.fd_t, _: []const u8) usize {
            return @bitCast(-@as(isize, @backingInt(linux.E.NOSPC)));
        }
    };
    ops.write = FailWrite.write;
    try std.testing.expectError(error.NoSpace, atomicWriteAt(gpa, dir, "sub/other", "x\n", 0o644));
    try std.testing.expectEqual(linux.E.NOSPC, sys.last_errno);
    try std.testing.expectError(error.NotFound, fsx.statAt(dir, "sub/other", false));
    try Check.temps(gpa, dir);
    ops.* = saved_write;

    const sub_id = try fsx.statAt(dir, "sub", false);
    const DirClose = struct {
        var dev: u64 = 0;
        var ino: u64 = 0;
        var saw: bool = false;
        var n: usize = 0;
        fn close(fd: sys.fd_t) usize {
            const match = if (fsx.fstat(fd)) |st|
                st.isDir() and st.dev == dev and st.ino == ino
            else |_|
                false;
            const rc = linux.close(fd);
            if (!match) return rc;
            n += 1;
            saw = true;
            return @bitCast(-@as(isize, @backingInt(linux.E.IO)));
        }
    };
    DirClose.dev = sub_id.dev;
    DirClose.ino = sub_id.ino;
    DirClose.saw = false;
    DirClose.n = 0;
    const saved_publish = fsx.publish_ops.*;
    defer fsx.publish_ops.* = saved_publish;
    fsx.publish_ops.close = DirClose.close;
    try std.testing.expectError(error.Unexpected, atomicWriteAt(gpa, dir, "sub/metrics", "third\n", 0o640));
    try std.testing.expect(DirClose.saw);
    try std.testing.expectEqual(@as(usize, 1), DirClose.n);
    try std.testing.expectEqual(linux.E.IO, sys.last_errno);
    try std.testing.expectEqual(@as(u32, 0o640), (try fsx.statAt(dir, "sub/metrics", false)).perm());
    {
        const f = try fsx.openRegular(dir, "sub/metrics", false);
        defer sys.close(f.fd);
        const text = try fsx.readAll(gpa, f.fd, 32);
        defer gpa.free(text);
        try std.testing.expectEqualStrings("third\n", text);
    }
    try Check.temps(gpa, dir);
}

test "atomicWriteAt refuses an absolute name or a .. component" {
    const gpa = std.testing.allocator;
    var pb: [sys.path_max]u8 = undefined;
    var abs_buf: [sys.path_max]u8 = undefined;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const base = try std.mem.print(&pb, "{s}/.zig-cache/zig-common-atomic-escape-{d}", .{ cwd, linux.getpid() });
    const abs = try std.mem.print(&abs_buf, "{s}/.zig-cache/zig-common-atomic-abs-{d}", .{ cwd, linux.getpid() });
    fsx.deleteTree(gpa, fsx.cwd, base) catch {};
    sys.unlinkat(fsx.cwd, abs, 0) catch {};
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, base)).ptr, 0o700);
    const root = try fsx.openDir(fsx.cwd, base, false);
    defer {
        fsx.deleteTree(gpa, fsx.cwd, base) catch {};
        sys.unlinkat(fsx.cwd, abs, 0) catch {};
        sys.close(root);
    }
    _ = linux.mkdirat(root, (try sys.z(&zb, "jail")).ptr, 0o700);
    _ = linux.mkdirat(root, (try sys.z(&zb, "jail/sub")).ptr, 0o700);
    _ = linux.mkdirat(root, (try sys.z(&zb, "outside")).ptr, 0o700);
    const jail = try fsx.openDir(root, "jail", false);
    defer sys.close(jail);

    // `sub/../../outside/pwned` and `../x` leave `jail`. The absolute path
    // names a file outside this scratch directory. Each is refused, and
    // none of those files is created.
    try std.testing.expect(!std.mem.startsWith(u8, abs, base));
    try std.testing.expectError(error.InvalidArgument, atomicWriteAt(gpa, jail, "sub/../../outside/pwned", "no\n", 0o644));
    try std.testing.expectError(error.NotFound, fsx.statAt(root, "outside/pwned", false));
    try std.testing.expectError(error.InvalidArgument, atomicWriteAt(gpa, jail, "../x", "no\n", 0o644));
    try std.testing.expectError(error.NotFound, fsx.statAt(root, "x", false));
    try std.testing.expectError(error.InvalidArgument, atomicWriteAt(gpa, jail, abs, "no\n", 0o644));
    try std.testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, abs, false));
    _ = linux.symlinkat("../outside", jail, (try sys.z(&zb, "escape")).ptr);
    try std.testing.expectError(error.NotDir, atomicWriteAt(gpa, jail, "escape/pwned", "no\n", 0o644));
    try std.testing.expectError(error.NotFound, fsx.statAt(root, "outside/pwned", false));

    // `a..b` and `..x` are file names. `sub/metrics` is published in `sub`.
    const old_umask: u32 = @intCast(linux.syscall1(.umask, 0o077));
    defer _ = linux.syscall1(.umask, old_umask);
    try atomicWriteAt(gpa, jail, "a..b", "dots\n", 0o644);
    try std.testing.expectEqual(@as(u32, 0o644), (try fsx.statAt(jail, "a..b", false)).perm());
    {
        const f = try fsx.openRegular(jail, "a..b", false);
        defer sys.close(f.fd);
        const text = try fsx.readAll(gpa, f.fd, 32);
        defer gpa.free(text);
        try std.testing.expectEqualStrings("dots\n", text);
    }
    try atomicWriteAt(gpa, jail, "..x", "lead\n", 0o644);
    try std.testing.expectEqual(@as(u32, 0o644), (try fsx.statAt(jail, "..x", false)).perm());
    {
        const f = try fsx.openRegular(jail, "..x", false);
        defer sys.close(f.fd);
        const text = try fsx.readAll(gpa, f.fd, 32);
        defer gpa.free(text);
        try std.testing.expectEqualStrings("lead\n", text);
    }
    try atomicWriteAt(gpa, jail, "sub/metrics", "ok\n", 0o644);
    try std.testing.expectEqual(@as(u32, 0o644), (try fsx.statAt(jail, "sub/metrics", false)).perm());
    {
        const f = try fsx.openRegular(jail, "sub/metrics", false);
        defer sys.close(f.fd);
        const text = try fsx.readAll(gpa, f.fd, 32);
        defer gpa.free(text);
        try std.testing.expectEqualStrings("ok\n", text);
    }
    try std.testing.expectError(error.NotFound, fsx.statAt(jail, ".sub", false));
    const Check = struct {
        fn temps(alloc: Allocator, parent: sys.fd_t) !void {
            var it = try fsx.DirIter.init(alloc, parent);
            defer it.deinit(alloc);
            while (try it.next()) |entry| {
                try std.testing.expect(std.mem.indexOf(u8, entry.name, ".tmp") == null);
            }
        }
    };
    try Check.temps(gpa, jail);
    const sub = try fsx.openDir(jail, "sub", false);
    defer sys.close(sub);
    try Check.temps(gpa, sub);
    const outside = try fsx.openDir(root, "outside", false);
    defer sys.close(outside);
    try Check.temps(gpa, outside);
    try std.testing.expectError(error.NotFound, fsx.statAt(outside, "pwned", false));
    try std.testing.expectError(error.NotFound, fsx.statAt(root, "x", false));
    try std.testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, abs, false));
}

test "atomicWriteAtWhy names each failed step the way Python does" {
    const gpa = std.testing.allocator;
    var pb: [sys.path_max]u8 = undefined;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const base = try std.mem.print(&pb, "{s}/.zig-cache/zig-common-at-why-{d}", .{ cwd, linux.getpid() });
    fsx.deleteTree(gpa, fsx.cwd, base) catch {};
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, base)).ptr, 0o700);
    const dir = try fsx.openDir(fsx.cwd, base, false);
    defer {
        fsx.deleteTree(gpa, fsx.cwd, base) catch {};
        sys.close(dir);
    }
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mkdirat(dir, "sub", 0o700)));

    // Texts measured from Python 3.14.10. os.open names its path.
    // os.fchmod, os.write, os.fsync and os.close name no file.
    // os.replace names the source and then the destination.
    // Opening a parent names that directory. fsync of the directory
    // descriptor names no file, and neither does its close.
    const Check = struct {
        fn py(alloc: Allocator, msg: []const u8, text: []const u8, path: []const u8, path2: ?[]const u8) !void {
            const q1 = try pytext.reprStrAlloc(alloc, path);
            defer alloc.free(q1);
            if (path2) |second| {
                const q2 = try pytext.reprStrAlloc(alloc, second);
                defer alloc.free(q2);
                const want = try std.fmt.allocPrint(alloc, "{s}: {s} -> {s}", .{ text, q1, q2 });
                defer alloc.free(want);
                try std.testing.expectEqualStrings(want, msg);
            } else {
                const want = try std.fmt.allocPrint(alloc, "{s}: {s}", .{ text, q1 });
                defer alloc.free(want);
                try std.testing.expectEqualStrings(want, msg);
            }
        }

        fn bare(msg: []const u8, text: []const u8) !void {
            try std.testing.expectEqualStrings(text, msg);
            try std.testing.expect(std.mem.indexOf(u8, msg, "'") == null);
        }

        fn bytes(alloc: Allocator, parent: sys.fd_t, name: []const u8, text: []const u8) !void {
            const f = try fsx.openRegular(parent, name, false);
            defer sys.close(f.fd);
            const got = try fsx.readAll(alloc, f.fd, 32);
            defer alloc.free(got);
            try std.testing.expectEqualStrings(text, got);
        }

        fn temps(alloc: Allocator, parent: sys.fd_t) !void {
            var it = try fsx.DirIter.init(alloc, parent);
            defer it.deinit(alloc);
            while (try it.next()) |entry| {
                try std.testing.expect(std.mem.indexOf(u8, entry.name, ".tmp") == null);
            }
        }
    };

    var why: Why = .{};
    defer why.deinit(gpa);
    try std.testing.expectError(error.InvalidArgument, atomicWriteAtWhy(gpa, dir, "../x", "no\n", 0o644, &why));
    try std.testing.expectEqualStrings("", why.msg);

    // The allocation-free entry point never asks the allocator for memory.
    try atomicWriteAt(std.testing.failing_allocator, dir, "bare", "b\n", 0o644);
    try Check.bytes(gpa, dir, "bare", "b\n");
    try atomicWriteAtWhy(std.testing.failing_allocator, dir, "nullwhy", "n\n", 0o644, null);
    try Check.bytes(gpa, dir, "nullwhy", "n\n");

    try atomicWriteAtWhy(gpa, dir, "metrics", "old\n", 0o644, &why);
    try std.testing.expectEqualStrings("", why.msg);
    try atomicWriteAtWhy(gpa, dir, "sub/metrics", "old\n", 0o644, &why);
    try std.testing.expectEqualStrings("", why.msg);

    const Hook = struct {
        var buf: [sys.path_max]u8 = undefined;
        var len: usize = 0;
        var fail_open = false;
        var fail_fchmod = false;
        var fail_write = false;
        var fail_fsync = false;
        var fail_close = false;
        var fail_rename = false;
        var hide_parent = false;
        var proc_parent = false;

        fn reset() void {
            fail_open = false;
            fail_fchmod = false;
            fail_write = false;
            fail_fsync = false;
            fail_close = false;
            fail_rename = false;
            hide_parent = false;
            proc_parent = false;
            len = 0;
        }

        fn saved() []const u8 {
            return buf[0..len];
        }

        fn e(errno: linux.E) usize {
            return @bitCast(-@as(isize, @backingInt(errno)));
        }

        fn openat(dir_: sys.fd_t, path: [*:0]const u8, flags: sys.O, mode: linux.mode_t) usize {
            const p = std.mem.span(path);
            const n = @min(p.len, buf.len);
            @memcpy(buf[0..n], p[0..n]);
            len = n;
            if (fail_open) return e(.IO);
            return linux.openat(dir_, path, flags, mode);
        }

        fn fchmod(fd: sys.fd_t, mode: u32) usize {
            if (fail_fchmod) return e(.IO);
            return linux.fchmod(fd, @intCast(mode));
        }

        fn write(fd: sys.fd_t, bytes_: []const u8) usize {
            if (fail_write) return e(.NOSPC);
            return linux.write(fd, bytes_.ptr, bytes_.len);
        }

        fn fsync(fd: sys.fd_t) usize {
            if (fail_fsync) return e(.IO);
            return linux.fsync(fd);
        }

        fn close(fd: sys.fd_t) usize {
            const rc = linux.close(fd);
            if (fail_close) return e(.IO);
            return rc;
        }

        fn renameat(old_dir: sys.fd_t, old_path: [*:0]const u8, new_dir: sys.fd_t, new_path: [*:0]const u8) usize {
            if (fail_rename) return e(.IO);
            const rc = linux.renameat(old_dir, old_path, new_dir, new_path);
            if (linux.errno(rc) != .SUCCESS) return rc;
            if (hide_parent or proc_parent) {
                _ = linux.renameat(old_dir, "sub", old_dir, "sub.hidden");
                if (proc_parent) _ = linux.symlinkat("/proc", old_dir, "sub");
            }
            return rc;
        }
    };
    const saved_ops = ops.*;
    defer ops.* = saved_ops;
    const saved_pub = fsx.publish_ops.*;
    defer fsx.publish_ops.* = saved_pub;
    ops.* = .{
        .openat = Hook.openat,
        .fchmod = Hook.fchmod,
        .write = Hook.write,
        .fsync = Hook.fsync,
        .close = Hook.close,
        .renameat = Hook.renameat,
    };

    // A failure of atomicWriteAt still allocates nothing.
    Hook.fail_write = true;
    try std.testing.expectError(error.NoSpace, atomicWriteAt(std.testing.failing_allocator, dir, "metrics", "x\n", 0o644));
    try std.testing.expectEqual(linux.E.NOSPC, sys.last_errno);
    try Check.bytes(gpa, dir, "metrics", "old\n");
    Hook.reset();

    Hook.fail_open = true;
    try std.testing.expectError(error.Unexpected, atomicWriteAtWhy(gpa, dir, "metrics", "x\n", 0o644, &why));
    try std.testing.expectEqual(linux.E.IO, sys.last_errno);
    try std.testing.expect(Hook.len > 0);
    try Check.py(gpa, why.msg, "[Errno 5] Input/output error", Hook.saved(), null);
    try Check.bytes(gpa, dir, "metrics", "old\n");
    why.deinit(gpa);
    Hook.reset();

    Hook.fail_fchmod = true;
    try std.testing.expectError(error.Unexpected, atomicWriteAtWhy(gpa, dir, "metrics", "x\n", 0o644, &why));
    try std.testing.expectEqual(linux.E.IO, sys.last_errno);
    try Check.bare(why.msg, "[Errno 5] Input/output error");
    try Check.bytes(gpa, dir, "metrics", "old\n");
    why.deinit(gpa);
    Hook.reset();

    Hook.fail_write = true;
    try std.testing.expectError(error.NoSpace, atomicWriteAtWhy(gpa, dir, "metrics", "x\n", 0o644, &why));
    try std.testing.expectEqual(linux.E.NOSPC, sys.last_errno);
    try Check.bare(why.msg, "[Errno 28] No space left on device");
    try Check.bytes(gpa, dir, "metrics", "old\n");
    why.deinit(gpa);
    // The system error is kept when the message cannot be allocated.
    Hook.fail_write = true;
    try std.testing.expectError(error.NoSpace, atomicWriteAtWhy(std.testing.failing_allocator, dir, "metrics", "x\n", 0o644, &why));
    try std.testing.expectEqual(linux.E.NOSPC, sys.last_errno);
    try std.testing.expectEqualStrings("refused", why.msg);
    why.deinit(gpa);
    Hook.reset();

    Hook.fail_fsync = true;
    try std.testing.expectError(error.Unexpected, atomicWriteAtWhy(gpa, dir, "metrics", "x\n", 0o644, &why));
    try std.testing.expectEqual(linux.E.IO, sys.last_errno);
    try Check.bare(why.msg, "[Errno 5] Input/output error");
    try Check.bytes(gpa, dir, "metrics", "old\n");
    why.deinit(gpa);
    Hook.reset();

    Hook.fail_close = true;
    try std.testing.expectError(error.Unexpected, atomicWriteAtWhy(gpa, dir, "metrics", "x\n", 0o644, &why));
    try std.testing.expectEqual(linux.E.IO, sys.last_errno);
    try Check.bare(why.msg, "[Errno 5] Input/output error");
    try Check.bytes(gpa, dir, "metrics", "old\n");
    why.deinit(gpa);
    Hook.reset();

    Hook.fail_rename = true;
    try std.testing.expectError(error.Unexpected, atomicWriteAtWhy(gpa, dir, "metrics", "x\n", 0o644, &why));
    try std.testing.expectEqual(linux.E.IO, sys.last_errno);
    try std.testing.expect(std.mem.startsWith(u8, why.msg, "[Errno 5] Input/output error: "));
    try std.testing.expect(std.mem.endsWith(u8, why.msg, " -> 'metrics'"));
    try std.testing.expect(std.mem.indexOf(u8, why.msg, ".tmp'") != null);
    try Check.bytes(gpa, dir, "metrics", "old\n");
    why.deinit(gpa);
    Hook.reset();
    try Check.temps(gpa, dir);

    // The parent fd is pinned before the rename, so a later name swap cannot
    // aim the directory fsync at a different inode. The payload stays published.
    Hook.hide_parent = true;
    try atomicWriteAtWhy(gpa, dir, "sub/metrics", "second\n", 0o644, &why);
    try std.testing.expectEqualStrings("", why.msg);
    Hook.reset();
    try Check.bytes(gpa, dir, "sub/metrics", "second\n");

    Hook.proc_parent = true;
    try atomicWriteAtWhy(gpa, dir, "sub/metrics", "sync\n", 0o644, &why);
    try std.testing.expectEqualStrings("", why.msg);
    Hook.reset();
    try Check.bytes(gpa, dir, "sub/metrics", "sync\n");
    try Check.temps(gpa, dir);
    const sub = try fsx.openDir(dir, "sub", false);
    defer sys.close(sub);
    try Check.temps(gpa, sub);

    const DirClose = struct {
        var dev: u64 = 0;
        var ino: u64 = 0;
        fn close(fd: sys.fd_t) usize {
            const match = if (fsx.fstat(fd)) |st|
                st.isDir() and st.dev == dev and st.ino == ino
            else |_|
                false;
            const rc = linux.close(fd);
            if (!match) return rc;
            return @bitCast(-@as(isize, @backingInt(linux.E.IO)));
        }
    };
    const id = try fsx.fstat(dir);
    DirClose.dev = id.dev;
    DirClose.ino = id.ino;
    fsx.publish_ops.close = DirClose.close;
    try std.testing.expectError(error.Unexpected, atomicWriteAtWhy(gpa, dir, "metrics", "third\n", 0o640, &why));
    try std.testing.expectEqual(linux.E.IO, sys.last_errno);
    try Check.bare(why.msg, "[Errno 5] Input/output error");
    try std.testing.expectEqual(@as(u32, 0o640), (try fsx.statAt(dir, "metrics", false)).perm());
    try Check.bytes(gpa, dir, "metrics", "third\n");
    why.deinit(gpa);
    fsx.publish_ops.* = saved_pub;
    try Check.temps(gpa, dir);
}

test "the umask is read without changing it" {
    const old: u32 = @intCast(linux.syscall1(.umask, 0o027));
    defer _ = linux.syscall1(.umask, old);
    try std.testing.expectEqual(@as(?u32, 0o027), umaskFromProc());
    try std.testing.expectEqual(@as(u32, 0o027), currentUmask());
    try std.testing.expectEqual(@as(u32, 0o640), fileMode("/nonexistent/zig-common-umask-test"));
}

fn chmodAt(path: []const u8, mode: u32) void {
    var zb: [sys.path_max:0]u8 = undefined;
    const z = sys.z(&zb, path) catch return;
    _ = linux.fchmodat(linux.AT.FDCWD, z.ptr, mode);
}

const MetaDir = struct { dir: []const u8 };

fn blockMetadataDir(ctx: ?*anyopaque, step: []const u8) void {
    if (!std.mem.endsWith(u8, step, ".fsync")) return;
    const box: *const MetaDir = @ptrCast(@alignCast(ctx.?));
    chmodAt(box.dir, 0);
}

/// The refusal `atomicWrite` owes for a failed open of `path`. `label` is
/// the read or recheck sentence. Python 3.14.10's text for that open, when
/// the directory mode denies search, is `[Errno 13] Permission denied`
/// followed by `repr` of `path`.
fn metadataOpenRefusal(a: Allocator, label: []const u8, path: []const u8) ![]u8 {
    const quoted = try pytext.reprStrAlloc(a, path);
    defer a.free(quoted);
    return std.fmt.allocPrint(a, "{s} {s}: [Errno 13] Permission denied: {s}", .{ label, path, quoted });
}

test "a failed metadata open quotes the path the way Python does" {
    if (linux.geteuid() == 0) return;
    const gpa = std.testing.allocator;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const base = try std.fmt.allocPrint(gpa, "{s}/.zig-cache/atomic-meta-read-{d}", .{ cwd, linux.getpid() });
    defer gpa.free(base);
    const meta_dir = try std.fmt.allocPrint(gpa, "{s}/meta", .{base});
    defer gpa.free(meta_dir);
    const source = try std.fmt.allocPrint(gpa, "{s}/policy", .{meta_dir});
    defer gpa.free(source);
    const dest = try std.fmt.allocPrint(gpa, "{s}/out", .{base});
    defer gpa.free(dest);
    try makedirs(meta_dir);
    defer fsx.deleteTree(gpa, fsx.cwd, base) catch {};
    defer chmodAt(meta_dir, 0o700);
    const created = try sys.openat(fsx.cwd, source, .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
    sys.close(created);
    chmodAt(meta_dir, 0);
    const expected = try metadataOpenRefusal(gpa, "cannot read access metadata for", source);
    defer gpa.free(expected);
    var why: Why = .{};
    defer why.deinit(gpa);
    try std.testing.expectError(error.Refused, atomicWrite(gpa, dest, "x", .{ .metadata_from = source }, &why));
    try std.testing.expectEqualStrings(expected, why.msg);
}

test "a failed metadata recheck quotes the path the way Python does" {
    if (linux.geteuid() == 0) return;
    const gpa = std.testing.allocator;
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const base = try std.fmt.allocPrint(gpa, "{s}/.zig-cache/atomic-meta-recheck-{d}", .{ cwd, linux.getpid() });
    defer gpa.free(base);
    const meta_dir = try std.fmt.allocPrint(gpa, "{s}/meta", .{base});
    defer gpa.free(meta_dir);
    const source = try std.fmt.allocPrint(gpa, "{s}/policy", .{meta_dir});
    defer gpa.free(source);
    const dest = try std.fmt.allocPrint(gpa, "{s}/out", .{base});
    defer gpa.free(dest);
    try makedirs(meta_dir);
    defer fsx.deleteTree(gpa, fsx.cwd, base) catch {};
    defer chmodAt(meta_dir, 0o700);
    const created = try sys.openat(fsx.cwd, source, .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
    sys.close(created);
    const expected = try metadataOpenRefusal(gpa, "cannot recheck access metadata for", source);
    defer gpa.free(expected);
    var box: MetaDir = .{ .dir = meta_dir };
    var why: Why = .{};
    defer why.deinit(gpa);
    try std.testing.expectError(error.Refused, atomicWrite(gpa, dest, "x", .{
        .metadata_from = source,
        .faults = .{ .ctx = @ptrCast(&box), .reach_fn = blockMetadataDir },
    }, &why));
    try std.testing.expectEqualStrings(expected, why.msg);
}
