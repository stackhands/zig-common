//! Unprivileged Linux Landlock LSM filesystem sandboxing (Linux 5.13+, ABI v1+).
//!
//! Enforces kernel-checked read-only and read-write path policies without root,
//! bubblewrap, or user namespaces (`user.max_user_namespaces = 0`).
//!
//! Landlock is an allowlist: rights listed in `handled_access_fs` are denied
//! everywhere unless a `LANDLOCK_RULE_PATH_BENEATH` rule grants them to a path
//! hierarchy. Because rules are additive (a child rule cannot revoke rights
//! granted on an ancestor), the standard build-sandbox pattern is:
//! 1. Grant `AccessFs.readOnly(abi)` on `/` (or specific read-only trees).
//! 2. Grant `AccessFs.readWrite(abi)` only on explicit writable trees
//!    (e.g., staging directory, build directory, `/tmp`).
//! 3. Call `restrictSelf()` in the child process before `execve(2)`.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const fsx = @import("fsx.zig");
const test_support = @import("test_support.zig");

/// `LANDLOCK_CREATE_RULESET_VERSION` flag for `landlock_create_ruleset(2)`.
pub const CREATE_RULESET_VERSION: u32 = 1 << 0;

/// `LANDLOCK_RULE_PATH_BENEATH` rule type for `landlock_add_rule(2)`.
pub const RULE_PATH_BENEATH: u32 = 1;

/// Filesystem access-right bits from `<linux/landlock.h>`.
pub const AccessFs = struct {
    pub const EXECUTE: u64 = 1 << 0;
    pub const WRITE_FILE: u64 = 1 << 1;
    pub const READ_FILE: u64 = 1 << 2;
    pub const READ_DIR: u64 = 1 << 3;
    pub const REMOVE_DIR: u64 = 1 << 4;
    pub const REMOVE_FILE: u64 = 1 << 5;
    pub const MAKE_CHAR: u64 = 1 << 6;
    pub const MAKE_DIR: u64 = 1 << 7;
    pub const MAKE_REG: u64 = 1 << 8;
    pub const MAKE_SOCK: u64 = 1 << 9;
    pub const MAKE_FIFO: u64 = 1 << 10;
    pub const MAKE_BLOCK: u64 = 1 << 11;
    pub const MAKE_SYM: u64 = 1 << 12;
    /// ABI v2+ (Linux 5.19): cross-directory rename/link.
    pub const REFER: u64 = 1 << 13;
    /// ABI v3+ (Linux 6.2): truncate(2)/ftruncate(2)/O_TRUNC.
    pub const TRUNCATE: u64 = 1 << 14;
    /// ABI v5+ (Linux 6.10): ioctl(2) on character/block devices.
    pub const IOCTL_DEV: u64 = 1 << 15;

    /// Rights valid on a regular file (directory-only bits are rejected by the
    /// kernel with `EINVAL` when attached to a non-directory `parent_fd`).
    pub const FILE_MASK: u64 = EXECUTE | WRITE_FILE | READ_FILE | TRUNCATE | IOCTL_DEV;

    /// Read + execute rights (directory + file).
    pub const READ_ONLY_DIR: u64 = EXECUTE | READ_FILE | READ_DIR;

    /// Read + execute rights for a regular file.
    pub const READ_ONLY_FILE: u64 = EXECUTE | READ_FILE;

    /// All filesystem write/mutation rights supported by `abi` (1..=N).
    pub fn writeRights(abi: u32) u64 {
        var mask: u64 = WRITE_FILE | REMOVE_DIR | REMOVE_FILE |
            MAKE_CHAR | MAKE_DIR | MAKE_REG | MAKE_SOCK |
            MAKE_FIFO | MAKE_BLOCK | MAKE_SYM;
        if (abi >= 2) mask |= REFER;
        if (abi >= 3) mask |= TRUNCATE;
        if (abi >= 5) mask |= IOCTL_DEV;
        return mask;
    }

    /// Full handled filesystem access mask (read + write) for `abi`.
    pub fn allFs(abi: u32) u64 {
        return READ_ONLY_DIR | writeRights(abi);
    }

    /// Mask `rights` to the subset valid for `is_dir` under `abi`.
    pub fn forTarget(rights: u64, is_dir: bool, abi: u32) u64 {
        const supported = allFs(abi);
        const bounded = rights & supported;
        return if (is_dir) bounded else (bounded & FILE_MASK);
    }
};

/// Kernel `struct landlock_ruleset_attr` (v1 prefix; zero-extended by newer
/// kernels when `size == @sizeOf(RulesetAttr)`).
pub const RulesetAttr = extern struct {
    handled_access_fs: u64,
};

/// Kernel `struct landlock_path_beneath_attr` (`__attribute__((packed))`).
pub const PathBeneathAttr = extern struct {
    allowed_access: u64 align(1),
    parent_fd: i32 align(1),
};

comptime {
    std.debug.assert(@sizeOf(RulesetAttr) == 8);
    std.debug.assert(@sizeOf(PathBeneathAttr) == 12);
    std.debug.assert(@offsetOf(PathBeneathAttr, "parent_fd") == 8);
}

pub const Error = sys.Error || error{
    /// Landlock is not compiled in or not enabled in the running kernel.
    Unavailable,
};

const resolve_no_magiclinks: u64 = 0x02;
const resolve_no_symlinks: u64 = 0x04;

const OpenHow = extern struct {
    flags: u64,
    mode: u64,
    resolve: u64,
};

fn openNoSymlink(path: []const u8) Error!fsx.fd_t {
    var buf: [sys.path_max:0]u8 = undefined;
    const zpath = try sys.z(&buf, path);
    const how = OpenHow{
        .flags = @as(u32, @bitCast(linux.O{ .PATH = true, .CLOEXEC = true })),
        .mode = 0,
        .resolve = resolve_no_magiclinks | resolve_no_symlinks,
    };
    const fd_arg: linux.syscall_arg_t = @as(u32, @bitCast(fsx.cwd));
    while (true) {
        const rc = linux.syscall4(
            .openat2,
            fd_arg,
            @intFromPtr(zpath.ptr),
            @intFromPtr(&how),
            @sizeOf(OpenHow),
        );
        switch (linux.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            else => {
                _ = try sys.result(rc);
                return error.Unexpected;
            },
        }
    }
}

/// Query the highest Landlock ABI version supported by the running kernel
/// (1 on Linux 5.13+, 2 on 5.19+, 3 on 6.2+, ...). Returns `null` when
/// Landlock is unavailable (`ENOSYS` or `EOPNOTSUPP`).
pub fn abiVersion() ?u32 {
    const rc = linux.syscall3(
        .landlock_create_ruleset,
        0,
        0,
        CREATE_RULESET_VERSION,
    );
    return switch (linux.errno(rc)) {
        .SUCCESS => if (rc > 0 and rc <= std.math.maxInt(u32)) @intCast(rc) else null,
        else => null,
    };
}

/// An unprivileged Landlock ruleset descriptor being constructed before
/// `restrictSelf()`.
pub const Ruleset = struct {
    fd: fsx.fd_t,
    abi: u32,
    handled_fs: u64,

    /// Create a ruleset handling `handled_fs` (masked to `abi`).
    /// Pass `null` for `handled_fs` to handle all read+write filesystem rights
    /// supported by the running kernel.
    pub fn init(handled_fs_override: ?u64) Error!Ruleset {
        const abi = abiVersion() orelse return error.Unavailable;
        const handled = (handled_fs_override orelse AccessFs.allFs(abi)) & AccessFs.allFs(abi);
        var attr: RulesetAttr = .{ .handled_access_fs = handled };
        while (true) {
            const rc = linux.syscall3(
                .landlock_create_ruleset,
                @intFromPtr(&attr),
                @sizeOf(RulesetAttr),
                0,
            );
            switch (linux.errno(rc)) {
                .SUCCESS => return .{
                    .fd = @intCast(rc),
                    .abi = abi,
                    .handled_fs = handled,
                },
                .INTR => continue,
                .NOSYS, .OPNOTSUPP => return error.Unavailable,
                else => {
                    _ = try sys.result(rc);
                    return error.Unexpected;
                },
            }
        }
    }

    pub fn deinit(self: *Ruleset) void {
        if (self.fd >= 0) {
            sys.close(self.fd);
            self.fd = -1;
        }
    }

    /// Add a `LANDLOCK_RULE_PATH_BENEATH` rule for an open descriptor `parent_fd`
    /// (typically opened with `O_PATH | O_CLOEXEC`). `allowed` is masked to
    /// `self.handled_fs` and to file-only rights when `!is_dir`.
    pub fn addPathFd(self: *const Ruleset, parent_fd: fsx.fd_t, allowed: u64, is_dir: bool) Error!void {
        const effective = AccessFs.forTarget(allowed, is_dir, self.abi) & self.handled_fs;
        var attr: PathBeneathAttr = .{
            .allowed_access = effective,
            .parent_fd = parent_fd,
        };
        while (true) {
            const rc = linux.syscall4(
                .landlock_add_rule,
                @as(u32, @bitCast(self.fd)),
                RULE_PATH_BENEATH,
                @intFromPtr(&attr),
                0,
            );
            switch (linux.errno(rc)) {
                .SUCCESS => return,
                .INTR => continue,
                .NOSYS, .OPNOTSUPP => return error.Unavailable,
                else => {
                    _ = try sys.result(rc);
                    return error.Unexpected;
                },
            }
        }
    }

    /// Open `path` without following a symlink and attach a path-beneath rule.
    /// `openat2(RESOLVE_NO_SYMLINKS | RESOLVE_NO_MAGICLINKS)` rejects a link
    /// anywhere in the path. A link is not given write rights.
    pub fn addPath(self: *const Ruleset, path: []const u8, allowed: u64) Error!void {
        const pfd = try openNoSymlink(path);
        defer sys.close(pfd);
        const st = try fsx.fstat(pfd);
        if (st.isLink()) return error.SymLink;
        try self.addPathFd(pfd, allowed, st.isDir());
    }

    /// Grant read+execute access beneath `path`.
    pub fn allowReadOnly(self: *const Ruleset, path: []const u8) Error!void {
        try self.addPath(path, AccessFs.READ_ONLY_DIR);
    }

    /// Grant full read+write+execute access beneath `path`.
    pub fn allowReadWrite(self: *const Ruleset, path: []const u8) Error!void {
        try self.addPath(path, self.handled_fs);
    }

    /// Set `PR_SET_NO_NEW_PRIVS` and enforce this ruleset on the calling thread
    /// and all future descendants. Irreversible for the current thread.
    pub fn restrictSelf(self: *const Ruleset) Error!void {
        _ = try sys.call(linux.prctl, .{ @as(i32, @backingInt(linux.PR.SET_NO_NEW_PRIVS)), @as(usize, 1), @as(usize, 0), @as(usize, 0), @as(usize, 0) });
        while (true) {
            const rc = linux.syscall2(
                .landlock_restrict_self,
                @as(u32, @bitCast(self.fd)),
                0,
            );
            switch (linux.errno(rc)) {
                .SUCCESS => return,
                .INTR => continue,
                .NOSYS, .OPNOTSUPP => return error.Unavailable,
                else => {
                    _ = try sys.result(rc);
                    return error.Unexpected;
                },
            }
        }
    }
};

/// Enforce a build-sandbox policy on the current thread: read-only access to
/// all of `/` (so system libraries, `/cvmfs`, and protected install prefixes
/// stay readable/executable) and read-write access ONLY to `writable_paths`.
/// Missing paths in `writable_paths` are skipped (`ENOENT`); any other error
/// aborts without partially enforcing the ruleset.
pub fn enforceReadOnlyRootExcept(writable_paths: []const []const u8) Error!void {
    var rs = try Ruleset.init(null);
    defer rs.deinit();
    try rs.allowReadOnly("/");
    for (writable_paths) |p| {
        rs.allowReadWrite(p) catch |err| switch (err) {
            error.NotFound => continue,
            else => return err,
        };
    }
    try rs.restrictSelf();
}

test "landlock ABI mask scaling and live kernel enforcement in child process" {
    try std.testing.expectEqual(@as(u64, AccessFs.READ_ONLY_DIR), AccessFs.forTarget(AccessFs.READ_ONLY_DIR, true, 1));
    try std.testing.expectEqual(@as(u64, AccessFs.READ_ONLY_FILE), AccessFs.forTarget(AccessFs.READ_ONLY_DIR, false, 1));
    try std.testing.expect((AccessFs.writeRights(1) & AccessFs.REFER) == 0);
    try std.testing.expect((AccessFs.writeRights(2) & AccessFs.REFER) != 0);
    try std.testing.expect((AccessFs.writeRights(2) & AccessFs.TRUNCATE) == 0);
    try std.testing.expect((AccessFs.writeRights(3) & AccessFs.TRUNCATE) != 0);
    try std.testing.expect((AccessFs.writeRights(4) & AccessFs.IOCTL_DEV) == 0);
    try std.testing.expect((AccessFs.writeRights(5) & AccessFs.IOCTL_DEV) != 0);
    try std.testing.expect((AccessFs.READ_ONLY_DIR & AccessFs.IOCTL_DEV) == 0);
    try std.testing.expect((AccessFs.forTarget(AccessFs.READ_ONLY_DIR, true, 5) & AccessFs.IOCTL_DEV) == 0);

    const abi = abiVersion() orelse return; // Kernel without Landlock LSM enabled.
    try std.testing.expect(abi >= 1);

    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "landlock-enforce");
    defer scratch.deinit();
    _ = try sys.call(linux.mkdirat, .{ scratch.fd, "ro_tree", @as(linux.mode_t, 0o755) });
    _ = try sys.call(linux.mkdirat, .{ scratch.fd, "rw_tree", @as(linux.mode_t, 0o755) });
    {
        const fd = try sys.openat(scratch.fd, "ro_tree/data", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
        defer sys.close(fd);
        try sys.writeAll(fd, "immutable\n");
    }

    const ro_path = try std.fmt.allocPrint(gpa, "{s}/ro_tree", .{scratch.path});
    defer gpa.free(ro_path);
    const rw_path = try std.fmt.allocPrint(gpa, "{s}/rw_tree", .{scratch.path});
    defer gpa.free(rw_path);
    const ro_file = try std.fmt.allocPrint(gpa, "{s}/ro_tree/data", .{scratch.path});
    defer gpa.free(ro_file);
    const ro_new = try std.fmt.allocPrint(gpa, "{s}/ro_tree/new", .{scratch.path});
    defer gpa.free(ro_new);
    const rw_new = try std.fmt.allocPrint(gpa, "{s}/rw_tree/new", .{scratch.path});
    defer gpa.free(rw_new);

    const pid_rc = try sys.call(linux.fork, .{});
    if (pid_rc == 0) {
        enforceReadOnlyRootExcept(&.{rw_path}) catch linux.exit_group(10);

        // 1. Reading from protected tree must succeed.
        const rfd = sys.openat(fsx.cwd, ro_file, .{ .ACCMODE = .RDONLY }, 0) catch linux.exit_group(11);
        var buf: [16]u8 = undefined;
        const n = sys.read(rfd, &buf) catch linux.exit_group(12);
        sys.close(rfd);
        if (!std.mem.eql(u8, buf[0..n], "immutable\n")) linux.exit_group(13);

        // 2. Writing or creating in protected tree must fail with AccessDenied (EACCES).
        if (sys.openat(fsx.cwd, ro_new, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600)) |fd| {
            sys.close(fd);
            linux.exit_group(14);
        } else |err| if (err != error.AccessDenied) linux.exit_group(15);

        if (sys.openat(fsx.cwd, ro_file, .{ .ACCMODE = .WRONLY }, 0)) |fd| {
            sys.close(fd);
            linux.exit_group(16);
        } else |err| if (err != error.AccessDenied) linux.exit_group(17);

        // 3. Unlinking in protected tree must fail with AccessDenied.
        if (sys.unlinkat(fsx.cwd, ro_file, 0)) |_| {
            linux.exit_group(18);
        } else |err| if (err != error.AccessDenied) linux.exit_group(19);

        // 4. Creating, writing, and unlinking in allowed writable tree must succeed.
        const wfd = sys.openat(fsx.cwd, rw_new, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600) catch linux.exit_group(20);
        sys.writeAll(wfd, "ok\n") catch linux.exit_group(21);
        sys.close(wfd);
        sys.unlinkat(fsx.cwd, rw_new, 0) catch linux.exit_group(22);

        linux.exit_group(0);
    }
    const child_pid: linux.pid_t = @intCast(pid_rc);
    var status: i32 = 0;
    _ = try sys.call(linux.wait4, .{ child_pid, &status, 0, null });
    const raw: u32 = @bitCast(status);
    try std.testing.expect(linux.W.IFEXITED(raw));
    try std.testing.expectEqual(@as(u8, 0), linux.W.EXITSTATUS(raw));
}

test "addPath rejects a symlink instead of granting its target" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "landlock-nosym");
    defer scratch.deinit();
    _ = try sys.call(linux.mkdirat, .{ scratch.fd, "real", @as(linux.mode_t, 0o755) });
    const real = try std.fmt.allocPrint(gpa, "{s}/real", .{scratch.path});
    defer gpa.free(real);
    const link = try std.fmt.allocPrint(gpa, "{s}/link", .{scratch.path});
    defer gpa.free(link);
    var zb: [sys.path_max:0]u8 = undefined;
    var lb: [sys.path_max:0]u8 = undefined;
    _ = try sys.call(linux.symlinkat, .{ (try sys.z(&zb, real)).ptr, fsx.cwd, (try sys.z(&lb, link)).ptr });
    var rs = Ruleset.init(null) catch |err| switch (err) {
        error.Unavailable => return error.SkipZigTest,
        else => return err,
    };
    defer rs.deinit();
    rs.allowReadWrite(link) catch |err| switch (err) {
        error.SymLink => return,
        error.Unsupported => return error.SkipZigTest,
        else => return err,
    };
    return error.TestUnexpectedResult;
}
