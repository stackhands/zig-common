//! Unprivileged Linux user + mount namespace primitives (`unshare(2)`,
//! `/proc/self/{setgroups,uid_map,gid_map}`, private root propagation,
//! bind mounts, `PR_SET_PDEATHSIG`, `PR_SET_NO_NEW_PRIVS`, and ambient
//! capability clearing).
//!
//! Centralizes namespace setup so stackhands tools (`eb-local`,
//! `eb-staged-rebuild`, etc.) enter namespaces via direct Linux syscalls
//! instead of shelling out to `unshare ... bash -c 'mount --bind ...'`.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");

const PR_SET_PDEATHSIG: i32 = 1;
const PR_SET_NO_NEW_PRIVS: i32 = 38;
const PR_CAP_AMBIENT: i32 = 47;
const PR_CAP_AMBIENT_CLEAR_ALL: usize = 4;

/// Structured failure from namespace setup, carrying the step, optional
/// path, and exact Linux errno.
pub const Failure = struct {
    step: []const u8,
    path: []const u8,
    errno: linux.E,

    /// True when the kernel or site policy forbids unprivileged user
    /// namespaces (e.g., `user.max_user_namespaces=0`, Ubuntu's
    /// `kernel.apparmor_restrict_unprivileged_userns=1`, or seccomp).
    /// True only when `unshare` itself failed. The process is then still
    /// in the host namespaces. A later step runs after `unshare` and must
    /// not be treated as a host-namespace refusal.
    pub fn namespaceRefused(f: Failure) bool {
        if (std.mem.eql(u8, f.step, "unshare")) {
            return f.errno == .PERM or f.errno == .ACCES or f.errno == .USERS or f.errno == .NOSPC;
        }
        return false;
    }
};

pub const Options = struct {
    /// Inside-namespace UID to map the caller's UID to. `null` maps the
    /// caller's UID to itself (`<uid> <uid> 1`); `0` maps to namespace root.
    map_uid: ?linux.uid_t = null,
    /// Inside-namespace GID to map the caller's GID to. `null` maps the
    /// caller's GID to itself (`<gid> <gid> 1`); `0` maps to namespace root.
    map_gid: ?linux.gid_t = null,
    /// Remount `/` recursively as `MS_PRIVATE` after entering the mount
    /// namespace so bind mounts never propagate back to the host.
    make_root_private: bool = true,
    /// Optional signal sent to this process if its parent dies
    /// (`prctl(PR_SET_PDEATHSIG)`).
    pdeathsig: ?linux.SIG = null,
    /// Set `PR_SET_NO_NEW_PRIVS` after namespace setup.
    no_new_privs: bool = false,
    /// Clear ambient capabilities (`PR_CAP_AMBIENT_CLEAR_ALL`).
    clear_ambient_caps: bool = false,
};

fn writeProcText(path: [*:0]const u8, text: []const u8) linux.E {
    const open_rc = linux.openat(linux.AT.FDCWD, path, .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
    const open_err = linux.errno(open_rc);
    if (open_err != .SUCCESS) return open_err;
    const fd: sys.fd_t = @intCast(open_rc);
    defer _ = linux.close(fd);
    var off: usize = 0;
    while (off < text.len) {
        const wrc = linux.write(fd, text[off..].ptr, text.len - off);
        const werr = linux.errno(wrc);
        if (werr == .INTR) continue;
        if (werr != .SUCCESS) return werr;
        if (wrc == 0) return .IO;
        off += wrc;
    }
    return .SUCCESS;
}

/// `unshare` has succeeded. This process cannot rejoin the host mount
/// namespace. Returning would let a fallback `bindMount` into a shared
/// peer group.
fn abortEnteredNamespace() noreturn {
    linux.exit_group(1);
}

/// Enter a new user + mount namespace (`CLONE_NEWUSER | CLONE_NEWNS`) using
/// direct Linux syscalls and stack-only formatting (zero heap allocation).
pub fn enter(opts: Options) ?Failure {
    const outer_uid = linux.getuid();
    const outer_gid = linux.getgid();
    const inner_uid = opts.map_uid orelse outer_uid;
    const inner_gid = opts.map_gid orelse outer_gid;

    if (opts.pdeathsig) |sig| {
        const prc = linux.prctl(PR_SET_PDEATHSIG, @intCast(@backingInt(sig)), 0, 0, 0);
        const perr = linux.errno(prc);
        if (perr != .SUCCESS) return .{ .step = "prctl(PR_SET_PDEATHSIG)", .path = "", .errno = perr };
    }

    const urc = linux.unshare(linux.CLONE.NEWUSER | linux.CLONE.NEWNS);
    const uerr = linux.errno(urc);
    if (uerr != .SUCCESS) return .{ .step = "unshare", .path = "", .errno = uerr };

    // On Linux >= 3.19 unprivileged gid_map requires writing "deny" to
    // /proc/self/setgroups first. Ignore ENOENT on older kernels.
    const sg_err = writeProcText("/proc/self/setgroups", "deny");
    if (sg_err != .SUCCESS and sg_err != .NOENT) abortEnteredNamespace();

    var uid_buf: [64]u8 = undefined;
    const uid_line = std.fmt.bufPrint(&uid_buf, "{d} {d} 1\n", .{ inner_uid, outer_uid }) catch unreachable;
    const uid_err = writeProcText("/proc/self/uid_map", uid_line);
    if (uid_err != .SUCCESS) abortEnteredNamespace();

    var gid_buf: [64]u8 = undefined;
    const gid_line = std.fmt.bufPrint(&gid_buf, "{d} {d} 1\n", .{ inner_gid, outer_gid }) catch unreachable;
    const gid_err = writeProcText("/proc/self/gid_map", gid_line);
    if (gid_err != .SUCCESS) abortEnteredNamespace();

    if (opts.make_root_private) {
        const mrc = linux.mount("none", "/", null, linux.MS.REC | linux.MS.PRIVATE, 0);
        const merr = linux.errno(mrc);
        if (merr != .SUCCESS) abortEnteredNamespace();
    }

    if (opts.clear_ambient_caps) {
        const crc = linux.prctl(PR_CAP_AMBIENT, PR_CAP_AMBIENT_CLEAR_ALL, 0, 0, 0);
        const cerr = linux.errno(crc);
        if (cerr != .SUCCESS and cerr != .INVAL) abortEnteredNamespace();
    }

    if (opts.no_new_privs) {
        const nrc = linux.prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0);
        const nerr = linux.errno(nrc);
        if (nerr != .SUCCESS) abortEnteredNamespace();
    }

    return null;
}

/// Bind-mount `source` onto `target` via direct `mount(2)`.
pub fn bindMount(source: []const u8, target: []const u8, recursive: bool) ?Failure {
    var src_buf: [sys.path_max:0]u8 = undefined;
    var dst_buf: [sys.path_max:0]u8 = undefined;
    const zsrc = sys.z(&src_buf, source) catch return .{ .step = "bind", .path = source, .errno = .NAMETOOLONG };
    const zdst = sys.z(&dst_buf, target) catch return .{ .step = "bind", .path = target, .errno = .NAMETOOLONG };
    const flags: u32 = linux.MS.BIND | (if (recursive) @as(u32, linux.MS.REC) else @as(u32, 0));
    const rc = linux.mount(zsrc.ptr, zdst.ptr, null, flags, 0);
    const err = linux.errno(rc);
    if (err != .SUCCESS) return .{ .step = "bind", .path = target, .errno = err };
    return null;
}

/// Mount a kernel pseudo-filesystem (e.g., `binfmt_misc`, `proc`, `sysfs`,
/// `tmpfs`, `devtmpfs`, `virtiofs`) directly via `mount(2)`.
pub fn mountFs(source: []const u8, target: []const u8, fstype: []const u8, flags: u32, data: ?[]const u8) ?Failure {
    var src_buf: [sys.path_max:0]u8 = undefined;
    var dst_buf: [sys.path_max:0]u8 = undefined;
    var fs_buf: [64:0]u8 = undefined;
    var data_buf: [512:0]u8 = undefined;
    const zsrc = sys.z(&src_buf, source) catch return .{ .step = "mount", .path = source, .errno = .NAMETOOLONG };
    const zdst = sys.z(&dst_buf, target) catch return .{ .step = "mount", .path = target, .errno = .NAMETOOLONG };
    const zfs = sys.z(&fs_buf, fstype) catch return .{ .step = "mount", .path = fstype, .errno = .NAMETOOLONG };
    const data_ptr: usize = if (data) |d| blk: {
        const zd = sys.z(&data_buf, d) catch return .{ .step = "mount", .path = d, .errno = .NAMETOOLONG };
        break :blk @intFromPtr(zd.ptr);
    } else 0;
    const rc = linux.mount(zsrc.ptr, zdst.ptr, zfs.ptr, flags, data_ptr);
    const err = linux.errno(rc);
    if (err != .SUCCESS) return .{ .step = "mount", .path = target, .errno = err };
    return null;
}

test "namespaceRefused is only a failed unshare" {
    const refused: Failure = .{ .step = "unshare", .path = "", .errno = .PERM };
    try std.testing.expect(refused.namespaceRefused());
    const users: Failure = .{ .step = "unshare", .path = "", .errno = .USERS };
    try std.testing.expect(users.namespaceRefused());
    const private: Failure = .{ .step = "make / private", .path = "/", .errno = .PERM };
    try std.testing.expect(!private.namespaceRefused());
    const write: Failure = .{ .step = "write", .path = "/proc/self/uid_map", .errno = .ACCES };
    try std.testing.expect(!write.namespaceRefused());
    const other: Failure = .{ .step = "unshare", .path = "", .errno = .INVAL };
    try std.testing.expect(!other.namespaceRefused());
}

fn apparmorRestrictsUnconfinedUserns() bool {
    var val_buf: [8]u8 = undefined;
    const sfd = sys.openat(linux.AT.FDCWD, "/proc/sys/kernel/apparmor_restrict_unprivileged_userns", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) catch return false;
    defer sys.close(sfd);
    const sn = linux.read(sfd, &val_buf, val_buf.len);
    if (linux.errno(sn) != .SUCCESS or sn == 0 or val_buf[0] != '1') return false;

    var cur_buf: [64]u8 = undefined;
    const afd = sys.openat(linux.AT.FDCWD, "/proc/self/attr/apparmor/current", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) catch return true;
    defer sys.close(afd);
    const an = linux.read(afd, &cur_buf, cur_buf.len);
    if (linux.errno(an) != .SUCCESS) return true;
    return std.mem.startsWith(u8, cur_buf[0..an], "unconfined");
}

test "userns.enter succeeds in forked child and maps uid/gid" {
    const pid_rc = try sys.call(linux.fork, .{});
    if (pid_rc == 0) {
        if (enter(.{ .map_uid = 0, .map_gid = 0, .no_new_privs = true, .clear_ambient_caps = true })) |f| {
            if (f.namespaceRefused()) linux.exit_group(77);
            linux.exit_group(1);
        }
        if (linux.getuid() != 0 or linux.getgid() != 0) linux.exit_group(2);
        linux.exit_group(0);
    }
    const pid: linux.pid_t = @intCast(pid_rc);
    var status: i32 = 0;
    while (true) {
        const wrc = linux.waitpid(pid, &status, 0);
        if (linux.errno(wrc) == .INTR) continue;
        break;
    }
    const code = (@as(u32, @bitCast(status)) >> 8) & 0xff;
    if (code == 77 or (code == 1 and apparmorRestrictsUnconfinedUserns())) return error.SkipZigTest;
    try std.testing.expectEqual(@as(u32, 0), code);
}

test "userns.bindMount replaces a target file inside an isolated mount namespace" {
    const gpa = std.testing.allocator;
    const scratch = try @import("test_support.zig").ScratchDir.init(gpa, "userns-bind");
    defer scratch.deinit();

    const src = try std.fmt.allocPrint(gpa, "{s}/src.txt", .{scratch.path});
    defer gpa.free(src);
    const dst = try std.fmt.allocPrint(gpa, "{s}/dst.txt", .{scratch.path});
    defer gpa.free(dst);

    {
        const sfd = try sys.openat(scratch.fd, "src.txt", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
        defer sys.close(sfd);
        try sys.writeAll(sfd, "from-source\n");
        const dfd = try sys.openat(scratch.fd, "dst.txt", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
        defer sys.close(dfd);
        try sys.writeAll(dfd, "original\n");
    }

    const pid_rc = try sys.call(linux.fork, .{});
    if (pid_rc == 0) {
        if (enter(.{})) |f| {
            if (f.namespaceRefused()) linux.exit_group(77);
            linux.exit_group(1);
        }
        if (bindMount(src, dst, false) != null) linux.exit_group(2);
        const rfd = sys.openat(linux.AT.FDCWD, dst, .{ .ACCMODE = .RDONLY }, 0) catch linux.exit_group(3);
        defer sys.close(rfd);
        var buf: [32]u8 = undefined;
        const n = linux.read(rfd, &buf, buf.len);
        if (linux.errno(n) != .SUCCESS) linux.exit_group(4);
        if (!std.mem.eql(u8, buf[0..n], "from-source\n")) linux.exit_group(5);
        linux.exit_group(0);
    }
    const pid: linux.pid_t = @intCast(pid_rc);
    var status: i32 = 0;
    while (true) {
        const wrc = linux.waitpid(pid, &status, 0);
        if (linux.errno(wrc) == .INTR) continue;
        break;
    }
    const code = (@as(u32, @bitCast(status)) >> 8) & 0xff;
    if (code == 77 or (code == 1 and apparmorRestrictsUnconfinedUserns())) return error.SkipZigTest;
    try std.testing.expectEqual(@as(u32, 0), code);

    // Outside the namespace, dst.txt is completely untouched!
    const ofd = try sys.openat(scratch.fd, "dst.txt", .{ .ACCMODE = .RDONLY }, 0);
    defer sys.close(ofd);
    const outside = try @import("fsx.zig").readAll(gpa, ofd, 64);
    defer gpa.free(outside);
    try std.testing.expectEqualStrings("original\n", outside);
}
