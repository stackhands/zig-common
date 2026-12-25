//! Helpers the unit tests share. The library test root imports this file
//! the same way it imports the other test files. A release build does not.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const fsx = @import("fsx.zig");
const env = @import("env.zig");
const proc = @import("proc.zig");

/// Base directory for unit test scratch trees. Honors `ZIG_TEST_TMPDIR`, then
/// `TMPDIR` (moving scratch I/O onto tmpfs when available instead of a slow
/// encrypted or parallel filesystem), falling back to `<cwd>/.zig-cache`.
pub fn scratchRoot(buf: *[sys.path_max]u8) ![]const u8 {
    // The fuzz runner fills the I/O instance and leaves `testing.environ` unset.
    const process_env = env.Env.fromEnvp(std.testing.io_instance.environ.process_environ.block.slice.ptr);
    const candidates = [_]?[]const u8{
        process_env.get("ZIG_TEST_TMPDIR"),
        process_env.get("TMPDIR"),
    };
    for (candidates) |maybe| {
        const dir = maybe orelse continue;
        if (dir.len == 0) continue;
        if (fsx.realpath(fsx.cwd, dir, buf)) |real| {
            return real;
        } else |_| {}
    }
    var cwd_buf: [sys.path_max]u8 = undefined;
    const here = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const cache = std.fmt.bufPrint(buf, "{s}/.zig-cache", .{here}) catch return error.NameTooLong;
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, cache)).ptr, 0o755);
    return cache;
}

/// An empty directory `<scratchRoot>/zig-common-TAG-PID` for one test. A
/// directory a killed run of the same pid left behind is removed first, so
/// the test starts from nothing. `path` is absolute; `fd` is open on it.
pub const ScratchDir = struct {
    gpa: std.mem.Allocator,
    path: []u8,
    fd: fsx.fd_t,

    pub fn init(gpa: std.mem.Allocator, tag: []const u8) !ScratchDir {
        var root_buf: [sys.path_max]u8 = undefined;
        const root = try scratchRoot(&root_buf);
        const path = try std.fmt.allocPrint(gpa, "{s}/zig-common-{s}-{d}", .{ root, tag, linux.getpid() });
        errdefer gpa.free(path);
        fsx.deleteTree(gpa, fsx.cwd, path) catch {};
        var zb: [sys.path_max:0]u8 = undefined;
        _ = try sys.call(linux.mkdirat, .{ fsx.cwd, (try sys.z(&zb, path)).ptr, @as(linux.mode_t, 0o700) });
        errdefer sys.unlinkat(fsx.cwd, path, linux.AT.REMOVEDIR) catch {};
        const fd = try fsx.openDir(fsx.cwd, path, false);
        return .{ .gpa = gpa, .path = path, .fd = fd };
    }

    pub fn deinit(self: ScratchDir) void {
        fsx.deleteTree(self.gpa, fsx.cwd, self.path) catch {};
        sys.close(self.fd);
        self.gpa.free(self.path);
    }
};

/// Open descriptors of this process, not counting the directory descriptor
/// used to read `/proc/self/fd`. Opening that directory or reading an entry
/// returns the error, so a failed read cannot look like a smaller count.
pub fn fdCount(gpa: std.mem.Allocator) (fsx.Error || std.mem.Allocator.Error)!usize {
    const fd = try fsx.openDir(fsx.cwd, "/proc/self/fd", true);
    defer sys.close(fd);
    var it = try fsx.DirIter.init(gpa, fd);
    defer it.deinit(gpa);
    var n: usize = 0;
    while (try it.next()) |_| n += 1;
    return n - 1; // the directory's own descriptor
}

fn childTerm(status: u32) proc.Term {
    if (status & 0x7f == 0) return .{ .exited = linux.W.EXITSTATUS(status) };
    return .{ .signaled = status & 0x7f };
}

/// Run `body` in a forked child, which may close the descriptors the test
/// runner talks over, and expect it to exit 0. `wait4` is retried when the
/// call is interrupted.
pub fn expectChildPasses(comptime body: fn () u8) !void {
    const pid: isize = @bitCast(linux.fork());
    if (pid < 0) return error.Unexpected;
    if (pid == 0) linux.exit_group(body());
    var status: i32 = 0;
    while (linux.errno(linux.wait4(@intCast(pid), &status, 0, null)) == .INTR) {}
    try std.testing.expectEqual(proc.Term{ .exited = 0 }, childTerm(@bitCast(status)));
}

/// Deterministic in-process Linux syscall interception harness built on
/// `seccomp(SECCOMP_RET_USER_NOTIF)` + `pidfd_open(2)` + `pidfd_getfd(2)`.
///
/// Lets tests pause a child on any chosen syscall, mutate filesystem state
/// in the exact race window (e.g., swapping a directory for a symlink right
/// before `fchmodat`), or inject an arbitrary kernel errno (e.g., `ENOSYS`,
/// `EINTR`, `EIO`), without root, FUSE, or mutable function-pointer hooks.
/// Returns `error.SkipZigTest` cleanly if the host kernel or sandbox denies
/// `SECCOMP_FILTER_FLAG_NEW_LISTENER` or `pidfd_getfd`.
pub const SyscallTrap = struct {
    const SockFilter = extern struct {
        code: u16,
        jt: u8,
        jf: u8,
        k: u32,
    };

    const SockFprog = extern struct {
        len: u16,
        filter: [*]const SockFilter,
    };

    comptime {
        std.debug.assert(@sizeOf(SockFilter) == 8);
    }

    pub const Action = union(enum) {
        /// Resume the trapped syscall in the kernel (`SECCOMP_USER_NOTIF_FLAG_CONTINUE`).
        continue_syscall,
        /// Fail the trapped syscall immediately with `-errno` without executing it.
        fail: linux.E,
    };

    /// Read a NUL-terminated string from `pid`'s virtual memory at `addr`
    /// using `process_vm_readv(2)`.
    pub fn readRemoteString(pid: linux.pid_t, addr: u64, out: []u8) ?[]const u8 {
        if (addr == 0 or out.len == 0) return null;
        var local = [_]std.posix.iovec{.{ .base = out.ptr, .len = out.len }};
        var remote = [_]std.posix.iovec_const{.{ .base = @ptrFromInt(@as(usize, @intCast(addr))), .len = out.len }};
        const rc = linux.process_vm_readv(pid, &local, &remote, 0);
        if (linux.errno(rc) != .SUCCESS or rc == 0) return null;
        const slice = out[0..rc];
        const end = std.mem.indexOfScalar(u8, slice, 0) orelse slice.len;
        return slice[0..end];
    }

    /// Run `child_body.run()` inside a forked child with `SECCOMP_RET_USER_NOTIF`
    /// trapping `nr`. For every trapped invocation, `handler.onSyscall(pid, data)`
    /// runs in the parent before resuming or failing the syscall.
    /// Returns the child's `proc.Term`.
    pub fn run(nr: linux.SYS, child_body: anytype, handler: anytype) !proc.Term {
        var pipe_fd: [2]linux.fd_t = undefined;
        if (linux.errno(linux.pipe2(&pipe_fd, .{ .CLOEXEC = true })) != .SUCCESS) return error.Unexpected;
        defer _ = linux.close(pipe_fd[0]);

        const fork_rc = linux.fork();
        if (linux.errno(fork_rc) != .SUCCESS) {
            _ = linux.close(pipe_fd[1]);
            return error.Unexpected;
        }
        if (fork_rc == 0) {
            _ = linux.close(pipe_fd[0]);
            const filter = [_]SockFilter{
                .{ .code = linux.BPF.LD | linux.BPF.W | linux.BPF.ABS, .jt = 0, .jf = 0, .k = 0 },
                .{ .code = linux.BPF.JMP | linux.BPF.JEQ | linux.BPF.K, .jt = 0, .jf = 1, .k = @intCast(@backingInt(nr)) },
                .{ .code = linux.BPF.RET | linux.BPF.K, .jt = 0, .jf = 0, .k = linux.SECCOMP.RET.USER_NOTIF },
                .{ .code = linux.BPF.RET | linux.BPF.K, .jt = 0, .jf = 0, .k = linux.SECCOMP.RET.ALLOW },
            };
            const prog: SockFprog = .{ .len = filter.len, .filter = &filter };
            if (linux.errno(linux.prctl(@backingInt(linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0)) != .SUCCESS) linux.exit_group(101);
            const listener = linux.seccomp(linux.SECCOMP.SET_MODE_FILTER, linux.SECCOMP.FILTER_FLAG.NEW_LISTENER, &prog);
            if (linux.errno(listener) != .SUCCESS) linux.exit_group(102);
            var bytes: [4]u8 = undefined;
            std.mem.writeInt(i32, &bytes, @intCast(listener), .little);
            _ = linux.write(pipe_fd[1], &bytes, 4);
            _ = linux.close(pipe_fd[1]);
            linux.exit_group(child_body.run());
        }

        _ = linux.close(pipe_fd[1]);
        const pid: linux.pid_t = @intCast(fork_rc);
        const pidfd_rc = linux.pidfd_open(pid, 0);
        if (linux.errno(pidfd_rc) != .SUCCESS) {
            _ = linux.kill(pid, .KILL);
            var st: i32 = 0;
            _ = linux.wait4(pid, &st, 0, null);
            return error.SkipZigTest;
        }
        const pidfd: linux.fd_t = @intCast(pidfd_rc);
        defer _ = linux.close(pidfd);

        var bytes: [4]u8 = undefined;
        var fds_init = [2]linux.pollfd{
            .{ .fd = pipe_fd[0], .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = pidfd, .events = linux.POLL.IN, .revents = 0 },
        };
        while (true) {
            const pr = linux.poll(&fds_init, 2, 5_000);
            if (linux.errno(pr) == .INTR) continue;
            if (linux.errno(pr) != .SUCCESS or pr == 0) {
                _ = linux.pidfd_send_signal(pidfd, .KILL, null, 0);
                var st: i32 = 0;
                _ = linux.wait4(pid, &st, 0, null);
                return error.Unexpected;
            }
            break;
        }
        const got_hdr = linux.read(pipe_fd[0], &bytes, 4);
        if (linux.errno(got_hdr) != .SUCCESS or got_hdr != 4) {
            var st: i32 = 0;
            _ = linux.wait4(pid, &st, 0, null);
            return error.SkipZigTest;
        }
        const listener_rc = linux.pidfd_getfd(pidfd, std.mem.readInt(i32, &bytes, .little), 0);
        if (linux.errno(listener_rc) != .SUCCESS) {
            _ = linux.pidfd_send_signal(pidfd, .KILL, null, 0);
            var st: i32 = 0;
            _ = linux.wait4(pid, &st, 0, null);
            return error.SkipZigTest;
        }
        const listener: linux.fd_t = @intCast(listener_rc);
        defer _ = linux.close(listener);

        var pfds = [2]linux.pollfd{
            .{ .fd = pidfd, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = listener, .events = linux.POLL.IN, .revents = 0 },
        };
        while (true) {
            pfds[0].revents = 0;
            pfds[1].revents = 0;
            const pr = linux.poll(&pfds, 2, 5_000);
            if (linux.errno(pr) == .INTR) continue;
            if (linux.errno(pr) != .SUCCESS or pr == 0) {
                _ = linux.pidfd_send_signal(pidfd, .KILL, null, 0);
                break;
            }
            if ((pfds[1].revents & linux.POLL.IN) != 0) {
                var note: linux.SECCOMP.notif = std.mem.zeroes(linux.SECCOMP.notif);
                const rr = linux.ioctl(listener, linux.SECCOMP.IOCTL_NOTIF.RECV, @intFromPtr(&note));
                if (linux.errno(rr) == .NOENT) continue;
                if (linux.errno(rr) != .SUCCESS) {
                    _ = linux.pidfd_send_signal(pidfd, .KILL, null, 0);
                    break;
                }
                const action: Action = handler.onSyscall(@intCast(note.pid), &note.data);
                var resp: linux.SECCOMP.notif_resp = switch (action) {
                    .continue_syscall => .{
                        .id = note.id,
                        .val = 0,
                        .@"error" = 0,
                        .flags = linux.SECCOMP.USER_NOTIF_FLAG_CONTINUE,
                    },
                    .fail => |e| .{
                        .id = note.id,
                        .val = 0,
                        .@"error" = -@as(i32, @intCast(@backingInt(e))),
                        .flags = 0,
                    },
                };
                _ = linux.ioctl(listener, linux.SECCOMP.IOCTL_NOTIF.SEND, @intFromPtr(&resp));
                continue;
            }
            if ((pfds[0].revents & (linux.POLL.IN | linux.POLL.HUP | linux.POLL.ERR)) != 0) break;
        }
        var status: i32 = 0;
        while (linux.errno(linux.wait4(pid, &status, 0, null)) == .INTR) {}
        return childTerm(@bitCast(status));
    }
};

test "ScratchDir starts empty when a directory of the same name was left behind" {
    const gpa = std.testing.allocator;
    {
        const stale = try ScratchDir.init(gpa, "scratch-stale");
        errdefer stale.deinit();
        const file = try sys.openat(stale.fd, "a.log", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
        sys.close(file);
        var zb: [sys.path_max:0]u8 = undefined;
        _ = try sys.call(linux.mkdirat, .{ stale.fd, (try sys.z(&zb, "sub")).ptr, @as(linux.mode_t, 0o700) });
        sys.close(stale.fd);
        gpa.free(stale.path);
    }

    const fresh = try ScratchDir.init(gpa, "scratch-stale");
    defer fresh.deinit();
    const again = try sys.openat(fresh.fd, "a.log", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    sys.close(again);
    try std.testing.expectError(error.NotFound, fsx.statAt(fresh.fd, "sub", false));
}
