//! Modern Linux FD-based Mount API (`open_tree(2)`, `mount_setattr(2)`,
//! `move_mount(2)` — Linux 5.2+/5.12+).
//!
//! Creates detached recursive bind mounts as file descriptors and applies
//! `MOUNT_ATTR_RDONLY` atomically **before** attaching them to the mount
//! namespace (`move_mount`), eliminating both path-based mount TOCTOU and the
//! brief writable window between `mount(MS_BIND)` and `mount(MS_REMOUNT)`.
//!
//! Uses `linux.syscall5(.mount_setattr, ...)` directly because Zig 0.17.1's
//! `std.os.linux.mount_setattr` wrapper passes 3 arguments instead of 5.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const fsx = @import("fsx.zig");

/// `open_tree(2)` flags (`<linux/mount.h>`).
pub const OPEN_TREE_CLONE: u32 = 1 << 0;
pub const OPEN_TREE_CLOEXEC: u32 = @as(u32, @bitCast(linux.O{ .CLOEXEC = true }));

/// `move_mount(2)` flags (`<linux/mount.h>`).
pub const MOVE_MOUNT_F_EMPTY_PATH: u32 = 0x00000004;
pub const MOVE_MOUNT_T_EMPTY_PATH: u32 = 0x00000040;

/// `mount_setattr(2)` attribute bits (`<linux/mount.h>`).
pub const MOUNT_ATTR_RDONLY: u64 = 0x00000001;
pub const MOUNT_ATTR_NOSUID: u64 = 0x00000002;
pub const MOUNT_ATTR_NODEV: u64 = 0x00000004;
pub const MOUNT_ATTR_NOEXEC: u64 = 0x00000008;
pub const MOUNT_ATTR_NOSYMFOLLOW: u64 = 0x00200000;

/// Kernel `struct mount_attr` (`<linux/mount.h>`).
pub const MountAttr = extern struct {
    attr_set: u64 = 0,
    attr_clr: u64 = 0,
    propagation: u64 = 0,
    userns_fd: u64 = 0,
};

comptime {
    std.debug.assert(@sizeOf(MountAttr) == 32);
    std.debug.assert(@offsetOf(MountAttr, "userns_fd") == 24);
}

/// Clone the mount tree rooted at `dir/path` (recursively when `recursive` is
/// true) into a detached mount file descriptor (`OPEN_TREE_CLONE | OPEN_TREE_CLOEXEC`).
/// Returns the detached mount descriptor; closing it before `moveMount` discards
/// the clone automatically.
pub fn openTreeClone(dir: fsx.fd_t, path: [:0]const u8, recursive: bool) sys.Error!fsx.fd_t {
    const flags: u32 = OPEN_TREE_CLONE | OPEN_TREE_CLOEXEC | linux.AT.SYMLINK_NOFOLLOW |
        (if (recursive) @as(u32, linux.AT.RECURSIVE) else 0);
    const fd_arg: linux.syscall_arg_t = @as(u32, @bitCast(dir));
    while (true) {
        const rc = linux.syscall3(.open_tree, fd_arg, @intFromPtr(path.ptr), flags);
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

/// Apply `attr` to `dir/path` (or the descriptor itself when `at_flags`
/// includes `AT_EMPTY_PATH` and `path` is `""`).
pub fn mountSetattr(dir: fsx.fd_t, path: [:0]const u8, at_flags: u32, attr: *const MountAttr) sys.Error!void {
    const fd_arg: linux.syscall_arg_t = @as(u32, @bitCast(dir));
    while (true) {
        const rc = linux.syscall5(
            .mount_setattr,
            fd_arg,
            @intFromPtr(path.ptr),
            at_flags,
            @intFromPtr(attr),
            @sizeOf(MountAttr),
        );
        switch (linux.errno(rc)) {
            .SUCCESS => return,
            .INTR => continue,
            else => {
                _ = try sys.result(rc);
                return error.Unexpected;
            },
        }
    }
}

fn openNoFollowDir(dir: fsx.fd_t, path: [:0]const u8) sys.Error!fsx.fd_t {
    const flags: linux.O = .{
        .PATH = true,
        .CLOEXEC = true,
        .DIRECTORY = true,
        .NOFOLLOW = true,
    };
    const fd_arg: linux.syscall_arg_t = @as(u32, @bitCast(dir));
    while (true) {
        const rc = linux.syscall4(
            .openat,
            fd_arg,
            @intFromPtr(path.ptr),
            @as(u32, @bitCast(flags)),
            0,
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

fn moveMountFdToFd(from_fd: fsx.fd_t, to_fd: fsx.fd_t) sys.Error!void {
    const from_arg: linux.syscall_arg_t = @as(u32, @bitCast(from_fd));
    const to_arg: linux.syscall_arg_t = @as(u32, @bitCast(to_fd));
    const empty: [*:0]const u8 = "";
    while (true) {
        const rc = linux.syscall5(
            .move_mount,
            from_arg,
            @intFromPtr(empty),
            to_arg,
            @intFromPtr(empty),
            MOVE_MOUNT_F_EMPTY_PATH | MOVE_MOUNT_T_EMPTY_PATH,
        );
        switch (linux.errno(rc)) {
            .SUCCESS => return,
            .INTR => continue,
            else => {
                _ = try sys.result(rc);
                return error.Unexpected;
            },
        }
    }
}

/// Attach a detached mount descriptor `from_fd` onto `to_dir/to_path`.
pub fn moveMountFromFd(from_fd: fsx.fd_t, to_dir: fsx.fd_t, to_path: [:0]const u8) sys.Error!void {
    const from_arg: linux.syscall_arg_t = @as(u32, @bitCast(from_fd));
    const to_arg: linux.syscall_arg_t = @as(u32, @bitCast(to_dir));
    const empty: [*:0]const u8 = "";
    while (true) {
        const rc = linux.syscall5(
            .move_mount,
            from_arg,
            @intFromPtr(empty),
            to_arg,
            @intFromPtr(to_path.ptr),
            MOVE_MOUNT_F_EMPTY_PATH,
        );
        switch (linux.errno(rc)) {
            .SUCCESS => return,
            .INTR => continue,
            else => {
                _ = try sys.result(rc);
                return error.Unexpected;
            },
        }
    }
}

/// Atomically create a detached recursive bind mount of `src`, mark the entire
/// detached tree read-only via `mount_setattr(AT_EMPTY_PATH | AT_RECURSIVE)`,
/// and attach it onto `dst` in one `move_mount(2)` call.
///
/// The destination is never mounted writable for even a single microsecond.
/// Callers in older kernels or restricted user namespaces should fall back to
/// `mount(MS_BIND | MS_REC)` + `mountSetattr` / `/proc/self/mountinfo` remount
/// on `error.Unsupported` / `error.AccessDenied` / `error.InvalidArgument`.
pub fn bindReadonlyDetached(src: [:0]const u8, dst: [:0]const u8) sys.Error!void {
    const mfd = try openTreeClone(fsx.cwd, src, true);
    defer sys.close(mfd);
    const attr: MountAttr = .{
        .attr_set = MOUNT_ATTR_RDONLY | MOUNT_ATTR_NOSUID | MOUNT_ATTR_NODEV,
        .propagation = linux.MS.PRIVATE,
    };
    try mountSetattr(mfd, "", linux.AT.EMPTY_PATH | linux.AT.RECURSIVE, &attr);
    const dst_fd = try openNoFollowDir(fsx.cwd, dst);
    defer sys.close(dst_fd);
    try moveMountFdToFd(mfd, dst_fd);
}

test "mount API ABI constants and unprivileged error mapping" {
    try std.testing.expectEqual(@as(u32, 1), OPEN_TREE_CLONE);
    try std.testing.expectEqual(@as(u64, 1), MOUNT_ATTR_RDONLY);
    // Unprivileged open_tree outside a mount namespace returns EPERM (AccessDenied)
    // or ENOSYS (Unsupported), never panics or mis-encodes syscall args.
    if (openTreeClone(fsx.cwd, "/tmp", true)) |fd| {
        sys.close(fd);
    } else |err| {
        try std.testing.expect(err == error.AccessDenied or err == error.Unsupported or err == error.InvalidArgument);
    }
}

test "a symlink is not a bind destination" {
    const gpa = std.testing.allocator;
    const scratch = try @import("test_support.zig").ScratchDir.init(gpa, "mount-nofollow");
    defer scratch.deinit();
    _ = try sys.call(linux.mkdirat, .{ scratch.fd, "real", @as(linux.mode_t, 0o755) });
    _ = try sys.call(linux.symlinkat, .{ "real", scratch.fd, "link" });
    const opened = openNoFollowDir(scratch.fd, "link");
    if (opened) |fd| {
        sys.close(fd);
        return error.TestUnexpectedResult;
    } else |err| {
        try std.testing.expect(err == error.SymLink or err == error.NotDir);
    }
}
