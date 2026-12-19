//! Running a child program. The program is named by an absolute path, never
//! looked up in a PATH the child's environment might set; `which` does the
//! lookup, in an explicit PATH, beforehand. The child starts with an empty
//! signal mask, default signal handlers and no descriptors above 2, and by
//! default in its own session, so its whole process group can be killed.
//! Input is written and both outputs are read at the same time, so a child
//! that fills one pipe while the other is unread does not deadlock.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const sys = @import("sys.zig");
const fsx = @import("fsx.zig");
const test_support = @import("test_support.zig");

const Allocator = std.mem.Allocator;
/// The child's environment block, as execve(2) takes it; `env.Builder.envp`
/// makes one.
pub const Envp = [*:null]const ?[*:0]const u8;

/// How the child ended.
pub const Term = union(enum) {
    /// Its exit status, 0 to 255.
    exited: u8,
    /// The number of the signal that killed it.
    signaled: u32,

    /// The shell's view of the status: the exit code, or 128 + signal.
    pub fn code(t: Term) u32 {
        return switch (t) {
            .exited => |c| c,
            .signaled => |s| 128 + s,
        };
    }
};

/// How `run` starts the child and waits for it. By default stdout may be
/// up to 1 MiB, stderr goes to /dev/null, and the child's process group is
/// killed 300 000 ms after the start.
pub const Options = struct {
    /// Bytes written to the child's stdin, which is then closed; null means
    /// stdin is /dev/null.
    stdin: ?[]const u8 = null,
    /// More stdout than this is an error and the child is killed.
    stdout_limit: usize = 1 << 20,
    /// Stderr is captured up to this many bytes and the rest discarded; 0
    /// sends stderr to /dev/null.
    stderr_limit: usize = 0,
    /// Milliseconds before the child's group is killed; null waits without
    /// a limit.
    timeout_ms: ?u32 = 300_000,
    /// Milliseconds between SIGTERM and SIGKILL after the deadline.
    grace_ms: u32 = 2_000,
    /// Start the child in a new session (and process group). Without it the
    /// child stays in this process's group, so a kill of this group reaches
    /// it.
    new_session: bool = true,
    /// When true, `error.Canceled` is returned. With `new_session` the
    /// call kills the child's group. With `new_session` false the call
    /// signals only the child. The poll loop checks the flag, and so
    /// does the wait after the child closes its pipes.
    cancel: ?*const std.atomic.Value(bool) = null,
    /// Set to the child's process group id while it runs, 0 otherwise, so a
    /// signal handler can kill it with `killGroup` or `stopGroup`. It is set
    /// before the child has made the group, which a kill of the group alone
    /// then misses. Only with `new_session`.
    pgid_out: ?*std.atomic.Value(i32) = null,
    /// `truncate`: stdout past `stdout_limit` is read and dropped, and the
    /// call goes on; `fail`: it is an error and the child is killed.
    stdout_overflow: enum { fail, truncate } = .fail,
    /// Return once the child exits, whoever else still holds its pipes: its
    /// group is killed, what the pipes already hold is drained (at most 16
    /// reads of 16 KiB, 256 KiB, per stream; enough for a default 64 KiB
    /// pipe, not for one a writer enlarged with F_SETPIPE_SZ) and they are
    /// closed, so a writer that left the group gets EPIPE instead of holding
    /// the call. Only with `new_session`.
    end_with_leader: bool = false,
    /// After the group is killed, wait (up to 10 s) until no member of it
    /// is alive, so nothing of the child outlives the call. Only with
    /// `new_session`.
    wait_for_group: bool = false,
    /// A failed exec is returned as its errno's error, as Python's Popen
    /// raises OSError, instead of a child that exits 127.
    exec_error: bool = false,
    /// When set, the child's stdout is redirected directly to this open file
    /// descriptor instead of a capture pipe (`Result.stdout` will be empty).
    /// The caller retains ownership and is responsible for closing it.
    stdout_fd: ?sys.fd_t = null,
    /// When set, the child's stderr is redirected directly to this open file
    /// descriptor instead of a capture pipe or `/dev/null` (`Result.stderr`
    /// will be empty). The caller retains ownership and must close it.
    stderr_fd: ?sys.fd_t = null,
    /// Read end the child blocks on, for one byte, after the fork and
    /// before `setsid`. -1 does not block. A test holds the write end,
    /// stops the child, then releases the pipe.
    hold_before_setsid: sys.fd_t = -1,
};

/// What `run` returns once the child has ended: how, and what it wrote.
/// The two outputs are allocated from the allocator given to `run`;
/// `deinit` frees them.
pub const Result = struct {
    term: Term,
    /// What the child wrote to stdout, at most `Options.stdout_limit`
    /// bytes.
    stdout: []u8,
    /// What the child wrote to stderr, at most `Options.stderr_limit`
    /// bytes; empty when that is 0.
    stderr: []u8,

    /// Free `stdout` and `stderr`, with the allocator `run` was given.
    pub fn deinit(r: Result, gpa: Allocator) void {
        gpa.free(r.stdout);
        gpa.free(r.stderr);
    }
};

/// The errors of `run`. Each of the first three kills the child's process
/// group, or with `new_session` false the child, before it is returned:
///
/// - `error.TimedOut`: the child was still running at `Options.timeout_ms`
/// - `error.Canceled`: `Options.cancel` was set
/// - `error.StreamTooLong`: stdout passed `Options.stdout_limit`, with
///   `stdout_overflow` at `.fail`
/// - `error.NotAbsolute`: `exe` does not start with `/`
/// - `error.InvalidArgument`: `exe` or an argument has a NUL byte
/// - `error.NoChild`: the caller ignores SIGCHLD, so the status is lost
///
/// With `Options.exec_error`, a failed exec is its errno's `sys.Error`,
/// such as `error.NotFound` for ENOENT. Otherwise it is a child that
/// exits 127.
pub const Error = sys.Error || Allocator.Error || error{ StreamTooLong, TimedOut, Canceled, NotAbsolute };

const PathUnset = enum {
    none,
    use_default,
};

const EmptyPath = enum {
    return_none,
    search_cwd,
    /// An empty entry is passed over, and so is an empty path.
    skip,
};

const ResultPath = enum {
    absolute,
    candidate,
};

const ExecutableCheck = enum {
    regular_file,
    not_directory,
};

const SlashName = enum {
    reject,
    check_direct,
};

const WhichOptions = struct {
    unset_path: PathUnset = .none,
    default_path: []const u8 = "",
    empty_path: EmptyPath = .return_none,
    result_path: ResultPath = .absolute,
    executable_check: ExecutableCheck = .regular_file,
    slash_name: SlashName = .reject,
    slash_split_join: bool = false,
};

/// Search `path_env` (colon-separated) for an executable regular file
/// `name`. Returns an absolute path to it, without resolving symbolic
/// links, or null. A name containing '/' is not looked up.
///
/// An empty entry, as in `/usr/bin:` or `::`, is skipped. execvp reads one
/// as the working directory; a tool that runs in a directory other users
/// can write to must not take its programs from there because of a stray
/// colon. A relative entry that is not empty, such as `bin` or `.`, is
/// still searched from the working directory: a caller that wants none
/// passes absolute entries only. `whichShutil` keeps Python's reading of
/// an empty entry.
pub fn which(gpa: Allocator, name: []const u8, path_env: []const u8) Allocator.Error!?[]u8 {
    return whichAt(gpa, std.Io.Dir.cwd().handle, name, path_env);
}

fn whichAt(gpa: Allocator, cwd_dir: fsx.fd_t, name: []const u8, path_env: []const u8) Allocator.Error!?[]u8 {
    return whichWithOptions(gpa, cwd_dir, name, path_env, .{ .empty_path = .skip });
}

fn isExecutableAt(cwd_dir: fsx.fd_t, path: []const u8, check: ExecutableCheck) bool {
    var zb: [sys.path_max:0]u8 = undefined;
    const z = sys.z(&zb, path) catch return false;
    if (linux.errno(linux.faccessat(cwd_dir, z.ptr, linux.X_OK, 0)) != .SUCCESS) return false;
    const st = fsx.statAt(cwd_dir, path, true) catch return false;
    return switch (check) {
        .regular_file => st.isReg(),
        .not_directory => !st.isDir(),
    };
}

fn isExecutableFile(path: []const u8) bool {
    return isExecutableAt(fsx.cwd, path, .regular_file);
}

fn resolveSearchPath(path_env: ?[]const u8, opts: WhichOptions) ?[]const u8 {
    if (path_env) |path| return path;
    return switch (opts.unset_path) {
        .none => null,
        .use_default => opts.default_path,
    };
}

fn candidatePath(gpa: Allocator, dir_raw: []const u8, name: []const u8, opts: WhichOptions) Allocator.Error![]u8 {
    if (dir_raw.len == 0 and opts.empty_path == .search_cwd) return std.fs.path.join(gpa, &.{ "", name });
    return std.fs.path.join(gpa, &.{ dir_raw, name });
}

fn toAbsoluteAt(gpa: Allocator, cwd_dir: fsx.fd_t, candidate: []const u8, dir_raw: []const u8, opts: WhichOptions) Allocator.Error!?[]u8 {
    if (candidate[0] == '/') return try gpa.dupe(u8, candidate);
    const base_dir = if (dir_raw.len == 0 and opts.empty_path == .search_cwd) "." else dir_raw;
    // An empty PATH entry that is not the working directory has no name
    // to join.
    if (base_dir.len == 0) return null;
    var rb: [sys.path_max]u8 = undefined;
    // `realpath` of the entry would follow a symlink and drop it. Join
    // this directory with the entry. Normalize lexically when that still
    // names the file that was checked. A `..` that crosses a symlink stays,
    // so the absolute path is that file and the symlink remains.
    const dir_abs = fsx.realpath(cwd_dir, ".", &rb) catch return null;
    const joined = try std.fs.path.join(gpa, &.{ dir_abs, base_dir, std.fs.path.basename(candidate) });
    defer gpa.free(joined);
    const lexical = try fsx.normPath(gpa, joined);
    if (sameCheckedFile(cwd_dir, candidate, lexical)) return lexical;
    gpa.free(lexical);
    return try gpa.dupe(u8, joined);
}

fn sameCheckedFile(cwd_dir: fsx.fd_t, checked: []const u8, lexical: []const u8) bool {
    const a = fsx.statAt(cwd_dir, checked, true) catch return false;
    const b = fsx.statAt(cwd_dir, lexical, true) catch return false;
    return a.dev == b.dev and a.ino == b.ino;
}

fn whichWithOptions(gpa: Allocator, cwd_dir: fsx.fd_t, name: []const u8, path_env: ?[]const u8, opts: WhichOptions) Allocator.Error!?[]u8 {
    if (name.len == 0) return null;
    if (std.mem.findScalar(u8, name, '/') != null) return switch (opts.slash_name) {
        .reject => null,
        .check_direct => blk: {
            const candidate = if (opts.slash_split_join)
                try shutilSplitJoinPosix(gpa, name)
            else
                try gpa.dupe(u8, name);
            if (!isExecutableAt(cwd_dir, candidate, opts.executable_check)) {
                gpa.free(candidate);
                break :blk null;
            }
            break :blk candidate;
        },
    };

    const path = resolveSearchPath(path_env, opts) orelse return null;
    if (path.len == 0 and opts.empty_path == .return_none) return null;
    var it = std.mem.splitScalar(u8, path, ':');
    while (it.next()) |dir_raw| {
        if (dir_raw.len == 0 and opts.empty_path == .skip) continue;
        const cand = try candidatePath(gpa, dir_raw, name, opts);
        defer gpa.free(cand);
        if (!isExecutableAt(cwd_dir, cand, opts.executable_check)) continue;
        return switch (opts.result_path) {
            .candidate => try gpa.dupe(u8, cand),
            .absolute => (try toAbsoluteAt(gpa, cwd_dir, cand, dir_raw, opts)) orelse continue,
        };
    }
    return null;
}

fn shutilSplitPosix(path: []const u8) struct { head: []const u8, tail: []const u8 } {
    const cut = (std.mem.lastIndexOfScalar(u8, path, '/') orelse return .{ .head = "", .tail = path }) + 1;
    var head = path[0..cut];
    const tail = path[cut..];
    if (head.len > 0) {
        var all_slash = true;
        for (head) |c| if (c != '/') {
            all_slash = false;
            break;
        };
        if (!all_slash) head = std.mem.trimEnd(u8, head, "/");
    }
    return .{ .head = head, .tail = tail };
}

fn shutilJoinPosix(gpa: Allocator, head: []const u8, tail: []const u8) Allocator.Error![]u8 {
    if (head.len == 0 or tail.len > 0 and tail[0] == '/') return gpa.dupe(u8, tail);
    if (head[head.len - 1] == '/') return std.fmt.allocPrint(gpa, "{s}{s}", .{ head, tail });
    return std.fmt.allocPrint(gpa, "{s}/{s}", .{ head, tail });
}

fn shutilSplitJoinPosix(gpa: Allocator, path: []const u8) Allocator.Error![]u8 {
    const parts = shutilSplitPosix(path);
    return shutilJoinPosix(gpa, parts.head, parts.tail);
}

/// Search an executable path with POSIX `shutil.which` behavior:
/// an unset PATH uses "/bin:/usr/bin", an empty PATH returns null, empty
/// PATH entries search the current directory and keep relative hits, and a
/// name containing '/' is checked directly after split/join normalization.
pub fn whichShutil(gpa: Allocator, name: []const u8, path_env: ?[]const u8) Allocator.Error!?[]u8 {
    return whichWithOptions(gpa, std.Io.Dir.cwd().handle, name, path_env, .{
        .unset_path = .use_default,
        .default_path = "/bin:/usr/bin",
        .empty_path = .return_none,
        .result_path = .candidate,
        .executable_check = .not_directory,
        .slash_name = .check_direct,
        .slash_split_join = true,
    });
}

/// Resolve an executable name to an absolute path. A name with '/' is treated
/// as a path and returned as an absolute path when it names an executable
/// regular file; other names are looked up in `path_env`, or in
/// "/bin:/usr/bin" when `path_env` is null, as `which` does: an empty
/// entry of `path_env` is skipped and is not the working directory.
pub fn resolveExecutable(gpa: Allocator, name: []const u8, path_env: ?[]const u8) Allocator.Error!?[]u8 {
    if (name.len == 0) return null;
    if (std.mem.findScalar(u8, name, '/') == null) return which(gpa, name, path_env orelse "/bin:/usr/bin");

    const abs = if (std.fs.path.isAbsolute(name))
        try gpa.dupe(u8, name)
    else
        fsx.absPath(gpa, name) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // `else => null` also swallows `ERANGE` and any other `getcwd`
            // failure, not only a removed working directory.
            else => return null,
        };
    if (!isExecutableFile(abs)) {
        gpa.free(abs);
        return null;
    }
    return abs;
}

fn nowMs() i64 {
    return @import("time.zig").monotonicMs();
}

fn childExec(
    path: [*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    envp: Envp,
    new_session: bool,
    in_fd: sys.fd_t,
    out_fd: sys.fd_t,
    err_fd: sys.fd_t,
    exec_err_fd: sys.fd_t,
    hold_fd: sys.fd_t,
) noreturn {
    if (hold_fd >= 0) {
        var held: [1]u8 = undefined;
        while (true) {
            const rc = linux.read(hold_fd, &held, 1);
            switch (linux.errno(rc)) {
                .INTR => continue,
                else => break,
            }
        }
    }
    if (new_session) _ = linux.setsid();
    const empty = linux.sigemptyset();
    var act: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = empty, .flags = 0 };
    var s: u32 = 1;
    while (s < linux.NSIG) : (s += 1) {
        if (s == @backingInt(linux.SIG.KILL) or s == @backingInt(linux.SIG.STOP)) continue;
        _ = linux.sigaction(@fromBackingInt(@intCast(s)), &act, null);
    }
    _ = linux.sigprocmask(linux.SIG.SETMASK, &empty, null);
    // A source at 0, 1 or 2 (the caller started with that descriptor
    // closed) moves above 2 first: a dup2 onto it would clobber it, and a
    // dup2 onto itself keeps its close-on-exec flag.
    var src = [3]sys.fd_t{ in_fd, out_fd, err_fd };
    for (&src, 0..) |*fd, i| if (fd.* < 3) {
        const old = fd.*;
        fd.* = sys.keepAboveStdio(old) catch linux.exit_group(127);
        for (src[i + 1 ..]) |*later| if (later.* == old) {
            later.* = fd.*;
        };
    };
    for (src, 0..) |fd, target| {
        if (linux.errno(linux.dup2(fd, @intCast(target))) != .SUCCESS) linux.exit_group(127);
    }
    const keep_fd = exec_err_fd;
    closeAboveStdio(keep_fd);
    const rc = linux.execve(path, argv, envp);
    if (keep_fd >= 3) {
        const e: u32 = @backingInt(linux.errno(rc));
        _ = linux.write(keep_fd, std.mem.asBytes(&e), 4);
    }
    linux.exit_group(127);
}

/// Close every file descriptor >= 3 except `keep_fd` (if >= 3).
/// Prefers `close_range(2)` (Linux 5.9+); falls back on `ENOSYS`/`EPERM`
/// to scanning `/proc/self/fd` with `getdents64` (allocation-free and
/// async-signal-safe after `fork`), and finally to `getrlimit(RLIMIT_NOFILE)`.
fn closeAboveStdio(keep_fd: sys.fd_t) void {
    var need_fallback = false;
    if (keep_fd > 3) {
        const rc = linux.close_range(3, @intCast(keep_fd - 1), .{ .UNSHARE = false, .CLOEXEC = false });
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .NOSYS, .PERM => need_fallback = true,
            else => {},
        }
    }
    if (!need_fallback) {
        const start: linux.fd_t = if (keep_fd >= 3) keep_fd + 1 else 3;
        const rc = linux.close_range(start, std.math.maxInt(linux.fd_t), .{ .UNSHARE = false, .CLOEXEC = false });
        switch (linux.errno(rc)) {
            .SUCCESS => return,
            .NOSYS, .PERM => need_fallback = true,
            else => return,
        }
    }
    closeAboveStdioFallback(keep_fd);
}

fn closeAboveStdioFallback(keep_fd: sys.fd_t) void {
    const dir_rc = linux.openat(linux.AT.FDCWD, "/proc/self/fd", .{ .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(dir_rc) == .SUCCESS) {
        const dir: linux.fd_t = @intCast(dir_rc);
        var dents: [4096]u8 align(8) = undefined;
        while (true) {
            const n = linux.getdents64(dir, &dents, dents.len);
            if (linux.errno(n) == .INTR) continue;
            if (linux.errno(n) != .SUCCESS or n == 0) break;
            var pos: usize = 0;
            while (pos < n) {
                const rec = fsx.direntAt(&dents, pos, n) catch break;
                pos = rec.next;
                const fd = std.fmt.parseInt(linux.fd_t, rec.name, 10) catch continue;
                if (fd < 3 or fd == keep_fd or fd == dir) continue;
                _ = linux.close(fd);
            }
        }
        _ = linux.close(dir);
        return;
    }
    var lim: linux.rlimit = .{ .cur = 1024, .max = 1024 };
    _ = linux.prlimit(0, .NOFILE, null, &lim);
    const top: linux.fd_t = @intCast(@min(lim.cur, 65536));
    var fd: linux.fd_t = 3;
    while (fd < top) : (fd += 1) {
        if (fd != keep_fd) _ = linux.close(fd);
    }
}

var test_force_no_pidfd: bool = false;

fn openPidfd(pid: linux.pid_t) ?sys.fd_t {
    if (comptime builtin.is_test) {
        if (test_force_no_pidfd) return null;
    }
    const rc = linux.pidfd_open(pid, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    return @intCast(rc);
}

fn decode(status: u32) Term {
    if (status & 0x7f == 0) return .{ .exited = linux.W.EXITSTATUS(status) };
    return .{ .signaled = status & 0x7f };
}

/// `waitid` result for this child.
const ChildState = enum {
    running,
    exited,
    vanished,
};

/// Wait up to `ms` (null: no limit) for the child to exit, leaving it
/// unreaped (a zombie still holds its process group id, so the group cannot
/// be reused while it is signalled). `.exited` once that zombie is visible,
/// or `pidfd` is readable (the fd pins the pid). `.vanished` on ECHILD.
/// `.running` when `ms` elapses or `cancel` is set.
/// Uses `poll(2)` on `pidfd` when available (Linux 5.3+) so waiting has
/// zero polling latency and zero wasted timer wakeups.
fn exitedWithin(pid: linux.pid_t, pidfd: ?sys.fd_t, ms: ?i64, cancel: ?*const std.atomic.Value(bool)) ChildState {
    const until: ?i64 = if (ms) |m| nowMs() + m else null;
    while (true) {
        var info = std.mem.zeroes(linux.siginfo_t);
        const rc = linux.waitid(.PID, pid, &info, linux.W.EXITED | linux.W.NOHANG | linux.W.NOWAIT, null);
        switch (linux.errno(rc)) {
            .SUCCESS => if (@backingInt(info.signo) != 0) return .exited,
            .INTR => continue,
            .CHILD => return .vanished,
            else => return .exited,
        }
        if (cancel) |c| if (c.load(.seq_cst)) return .running;
        const wait_ms: i32 = if (until) |u| blk: {
            const left = u - nowMs();
            if (left <= 0) return .running;
            const capped = if (cancel != null) @min(left, 20) else left;
            break :blk @intCast(@min(capped, std.math.maxInt(i32)));
        } else if (cancel != null) 20 else -1;
        if (pidfd) |pfd| {
            var p = [1]linux.pollfd{.{ .fd = pfd, .events = linux.POLL.IN, .revents = 0 }};
            const prc = linux.poll(&p, 1, wait_ms);
            switch (linux.errno(prc)) {
                .SUCCESS => if (prc > 0 and (p[0].revents & (linux.POLL.IN | linux.POLL.HUP | linux.POLL.ERR)) != 0) return .exited,
                .INTR => continue,
                else => {},
            }
            continue;
        }
        var ts: linux.timespec = .{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
        _ = linux.nanosleep(&ts, null);
    }
}

fn signalChild(pid: linux.pid_t, pidfd: ?sys.fd_t, opts: Options, err: Error) void {
    if (pidfd == null and exitedWithin(pid, pidfd, 0, null) == .vanished) return;
    if (err == error.Canceled) {
        kill(pid, pidfd, opts.new_session, .KILL);
    } else {
        kill(pid, pidfd, opts.new_session, .TERM);
        if (exitedWithin(pid, pidfd, opts.grace_ms, null) == .running) {
            kill(pid, pidfd, opts.new_session, .KILL);
        }
    }
    if (pidfd == null and exitedWithin(pid, pidfd, 0, null) == .vanished) return;
    if (opts.new_session) killGroup(pid, .KILL);
    if (opts.new_session and opts.wait_for_group) waitGroupGone(pid);
}

fn finishFailure(pid: linux.pid_t, pidfd: ?sys.fd_t, opts: Options, err: Error) Error {
    if (err != error.NoChild) {
        signalChild(pid, pidfd, opts, err);
    } else if (pidfd != null and opts.new_session) {
        killGroup(pid, .KILL);
        if (opts.wait_for_group) waitGroupGone(pid);
    }
    if (opts.pgid_out) |o| o.store(0, .seq_cst);
    _ = reap(pid) catch null;
    return err;
}

/// Reap the child. With SIGCHLD ignored (SIG_IGN or SA_NOCLDWAIT) the
/// kernel has reaped it and its status is gone: `error.NoChild`.
fn reap(pid: linux.pid_t) sys.Error!Term {
    var status: i32 = 0;
    _ = try sys.call(linux.wait4, .{ pid, &status, 0, null });
    return decode(@bitCast(status));
}

/// Test double for `getdents64` inside `groupAlive`. Null calls the kernel.
/// A test returns `EINTR` once and then the real scan, so the retry is not
/// a signal delivered to this process.
var test_getdents: ?*const fn (fd: linux.fd_t, buf: [*]u8, len: usize) usize = null;

fn scanGetdents(fd: linux.fd_t, buf: [*]u8, len: usize) usize {
    if (test_getdents) |hook| return hook(fd, buf, len);
    return linux.getdents64(fd, buf, @intCast(len));
}

/// True while a live (not zombie) process is in process group `pgid`. A
/// /proc read that fails mid-scan answers false, so a wait on this is best
/// effort. A malformed directory record answers false.
pub fn groupAlive(pgid: linux.pid_t) bool {
    const dir = sys.openat(linux.AT.FDCWD, "/proc", .{ .DIRECTORY = true }, 0) catch return false;
    defer sys.close(dir);
    var dents: [16 * 1024]u8 align(8) = undefined;
    while (true) {
        const n = scanGetdents(dir, &dents, dents.len);
        // EINTR is not a failed scan. Treating it as "nobody is alive"
        // would let waitGroupGone return while the group is still running.
        if (linux.errno(n) == .INTR) continue;
        if (linux.errno(n) != .SUCCESS or n == 0) return false;
        var pos: usize = 0;
        while (pos < n) {
            const rec = fsx.direntAt(&dents, pos, n) catch return false;
            pos = rec.next;
            const name = rec.name;
            if (name.len == 0 or !std.ascii.isDigit(name[0])) continue;
            var path_buf: [64]u8 = undefined;
            const path = std.mem.print(&path_buf, "/proc/{s}/stat", .{name}) catch continue;
            const fd = sys.openat(linux.AT.FDCWD, path, .{}, 0) catch continue;
            var buf: [512]u8 = undefined;
            const got = sys.read(fd, &buf) catch 0;
            sys.close(fd);
            const stat = buf[0..got];
            const close_paren = std.mem.findScalarLast(u8, stat, ')') orelse continue;
            var fields = std.mem.tokenizeScalar(u8, stat[close_paren + 1 ..], ' ');
            const state = fields.next() orelse continue;
            _ = fields.next(); // ppid
            const pgrp = std.fmt.parseInt(linux.pid_t, fields.next() orelse continue, 10) catch continue;
            if (pgrp == pgid and state[0] != 'Z' and state[0] != 'X') return true;
        }
    }
}

/// Send `sig` to the process group `pgid` of a child that `run` started in
/// a new session, as `Options.pgid_out` publishes it. The child makes that
/// group with setsid after the fork, so until then there is no such group:
/// the child itself is signalled, as it has started nothing before it
/// execs, and then the group again in case it was made meanwhile. The child
/// is reaped only after pgid_out is cleared, so a published pid is still
/// the child's. A `pgid` of 0 or less does nothing: 0 is pgid_out's "no
/// child", which kill would take for this process's own group. Safe in a
/// signal handler: only kill system calls, and no waiting; `stopGroup`
/// also waits until the group is gone.
pub fn killGroup(pgid: linux.pid_t, sig: linux.SIG) void {
    if (pgid <= 0) return;
    if (linux.errno(linux.kill(-pgid, sig)) != .SRCH) return;
    _ = linux.kill(pgid, sig);
    _ = linux.kill(-pgid, sig);
}

/// `killGroup(pgid, .KILL)`, then wait (up to 10 s) until no member of the
/// group is alive. Only system calls and stack buffers, so a signal handler
/// may call it, with the pgid that `Options.pgid_out` published.
pub fn stopGroup(pgid: linux.pid_t) void {
    if (pgid <= 0) return;
    killGroup(pgid, .KILL);
    waitGroupGone(pgid);
}

/// Wait up to 10 s until group `pgid` has no live member; best effort, as
/// groupAlive is.
fn waitGroupGone(pgid: linux.pid_t) void {
    const until = nowMs() + 10_000;
    while (groupAlive(pgid) and nowMs() < until) {
        killGroup(pgid, .KILL);
        var ts: linux.timespec = .{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
        _ = linux.nanosleep(&ts, null);
    }
}

/// Signal the child `pid` (via `pidfd_send_signal` when available to avoid
/// PID-reuse races), or with `group` its process group.
fn kill(pid: linux.pid_t, pidfd: ?sys.fd_t, group: bool, sig: linux.SIG) void {
    if (group) return killGroup(pid, sig);
    if (pidfd) |pfd| {
        if (linux.errno(linux.pidfd_send_signal(pfd, sig, null, 0)) != .NOSYS) return;
    }
    _ = linux.kill(pid, sig);
}

const Pipe = struct { r: sys.fd_t, w: sys.fd_t };

fn pipe() sys.Error!Pipe {
    var p: [2]sys.fd_t = undefined;
    _ = try sys.call(linux.pipe2, .{ &p, linux.O{ .CLOEXEC = true } });
    return .{ .r = p[0], .w = p[1] };
}

fn setNonblock(fd: sys.fd_t) void {
    const fl = linux.fcntl(fd, linux.F.GETFL, 0);
    _ = linux.fcntl(fd, linux.F.SETFL, fl | (1 << @bitOffsetOf(linux.O, "NONBLOCK")));
}

/// Append `bytes` read from stdout (`i` 1) or stderr (2) within the limits.
fn keep(i: usize, bytes: []const u8, out: *std.ArrayList(u8), err_buf: *std.ArrayList(u8), gpa: Allocator, opts: Options) Error!void {
    if (i == 1) {
        if (out.items.len + bytes.len > opts.stdout_limit) {
            if (opts.stdout_overflow == .fail) return error.StreamTooLong;
            const room = opts.stdout_limit -| out.items.len;
            try out.appendSlice(gpa, bytes[0..@min(bytes.len, room)]);
            return;
        }
        try out.appendSlice(gpa, bytes);
    } else {
        const room = opts.stderr_limit -| err_buf.items.len;
        try err_buf.appendSlice(gpa, bytes[0..@min(bytes.len, room)]);
    }
}

/// Run `exe` (an absolute path) with `argv` (argv[0] included) and `envp`.
/// The caller must not ignore SIGCHLD (SIG_IGN or SA_NOCLDWAIT): the kernel
/// then reaps the child and its status is lost, which is `error.NoChild`.
pub fn run(gpa: Allocator, exe: []const u8, argv: []const []const u8, envp: Envp, opts: Options) Error!Result {
    if (exe.len == 0 or exe[0] != '/') return error.NotAbsolute;
    if (argv.len == 0) return error.InvalidArgument;
    if (opts.stdout_fd) |fd| if (fd < 0) return error.InvalidArgument;
    if (opts.stderr_fd) |fd| if (fd < 0) return error.InvalidArgument;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (std.mem.findScalar(u8, exe, 0) != null) return error.InvalidArgument;
    const zexe = try arena.dupeSentinel(u8, exe, 0);
    const zargv = try arena.allocSentinel(?[*:0]const u8, argv.len, null);
    for (argv, 0..) |a, i| {
        if (std.mem.findScalar(u8, a, 0) != null) return error.InvalidArgument;
        zargv[i] = try arena.dupeSentinel(u8, a, 0);
    }

    const devnull = try sys.openat(linux.AT.FDCWD, "/dev/null", .{ .ACCMODE = .RDWR }, 0);
    defer sys.close(devnull);
    var fds = [_]sys.fd_t{ -1, -1, -1 }; // parent ends: stdin write, stdout read, stderr read
    defer for (fds) |fd| if (fd >= 0) sys.close(fd);
    // The child's ends, closed in the parent once the child has them, and
    // on every error before that.
    var child_ends = [_]sys.fd_t{ -1, -1, -1 };
    defer for (child_ends) |fd| if (fd >= 0) sys.close(fd);
    var child_in: sys.fd_t = devnull;
    var child_out: sys.fd_t = devnull;
    var child_err: sys.fd_t = devnull;
    if (opts.stdin != null) {
        const p = try pipe();
        fds[0] = p.w;
        child_ends[0] = p.r;
        child_in = p.r;
    }
    if (opts.stdout_fd) |fd| {
        child_out = fd;
    } else {
        const out_p = try pipe();
        fds[1] = out_p.r;
        child_ends[1] = out_p.w;
        child_out = out_p.w;
    }
    if (opts.stderr_fd) |fd| {
        child_err = fd;
    } else if (opts.stderr_limit > 0) {
        const p = try pipe();
        fds[2] = p.r;
        child_ends[2] = p.w;
        child_err = p.w;
    }

    // The write end is close-on-exec and kept at 3 or above, past the
    // child's dup2 targets; a failed exec writes its errno there.
    var exec_p: ?Pipe = null;
    defer if (exec_p) |p| sys.close(p.r);
    if (opts.exec_error) {
        var p = try pipe();
        p.w = sys.keepAboveStdio(p.w) catch |e| {
            sys.close(p.r);
            // A failed duplicate leaves this descriptor open. A writeback
            // error from closing the low slot means that number is already
            // released, so closing it again would close a reused descriptor.
            if (linux.errno(linux.fcntl(p.w, linux.F.GETFD, 0)) == .SUCCESS) sys.close(p.w);
            return e;
        };
        exec_p = p;
    }

    const fork_rc = sys.call(linux.fork, .{}) catch |e| {
        if (exec_p) |p| sys.close(p.w);
        return e;
    };
    if (fork_rc == 0) childExec(zexe.ptr, zargv.ptr, envp, opts.new_session, child_in, child_out, child_err, if (exec_p) |p| p.w else -1, opts.hold_before_setsid);
    const pid: linux.pid_t = @intCast(fork_rc);
    const pidfd = openPidfd(pid);
    defer if (pidfd) |p| sys.close(p);
    if (opts.new_session) {
        if (opts.pgid_out) |p| p.store(pid, .seq_cst);
    }
    defer if (opts.pgid_out) |p| p.store(0, .seq_cst);
    for (&child_ends) |*fd| if (fd.* >= 0) {
        sys.close(fd.*);
        fd.* = -1;
    };
    if (fds[0] >= 0) setNonblock(fds[0]);
    // A stdin write after the child closes its pipe raises SIGPIPE in this
    // thread. Block it on this thread and drop it before restoring the mask.
    // The process-wide disposition is left alone.
    const pipe_signal: ?sys.PipeSignal = if (fds[0] >= 0) sys.ignorePipeSignal() else null;
    defer if (pipe_signal) |saved| saved.restore();
    const deadline: ?i64 = if (opts.timeout_ms) |t| nowMs() + t else null;
    if (exec_p) |p| {
        sys.close(p.w);
        var e: u32 = 0;
        const got = exec_wait: while (true) {
            if (opts.cancel) |c| if (c.load(.seq_cst)) {
                return finishFailure(pid, pidfd, opts, error.Canceled);
            };
            var wait_ms: i32 = -1;
            if (deadline) |d| {
                const left = d - nowMs();
                if (left <= 0) return finishFailure(pid, pidfd, opts, error.TimedOut);
                wait_ms = @intCast(@min(left, std.math.maxInt(i32)));
            }
            if (opts.cancel != null and (wait_ms < 0 or wait_ms > 20)) wait_ms = 20;
            var pfd = [1]linux.pollfd{.{ .fd = p.r, .events = linux.POLL.IN, .revents = 0 }};
            const prc = linux.poll(&pfd, 1, wait_ms);
            switch (linux.errno(prc)) {
                .SUCCESS => {},
                .INTR => continue,
                else => break :exec_wait @as(usize, 0),
            }
            if (prc == 0) continue;
            const rc = linux.read(p.r, std.mem.asBytes(&e), 4);
            if (linux.errno(rc) == .INTR) continue;
            break :exec_wait if (linux.errno(rc) == .SUCCESS) rc else 0;
        };
        if (got == 4) {
            if (opts.pgid_out) |o| o.store(0, .seq_cst);
            _ = reap(pid) catch null;
            _ = try sys.result(@bitCast(-@as(isize, @intCast(e))));
            return error.Unexpected;
        }
    }

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var err_buf: std.ArrayList(u8) = .empty;
    defer err_buf.deinit(gpa);
    var in_off: usize = 0;
    if (opts.stdin) |s| if (s.len == 0) {
        sys.close(fds[0]);
        fds[0] = -1;
    };

    var failure: ?Error = null;
    var buf: [16 * 1024]u8 = undefined;
    loop: while (fds[0] >= 0 or fds[1] >= 0 or fds[2] >= 0) {
        if (opts.cancel) |c| if (c.load(.seq_cst)) {
            failure = error.Canceled;
            break;
        };
        if (opts.end_with_leader and opts.new_session) switch (exitedWithin(pid, pidfd, 0, null)) {
            .running => {},
            .vanished => {
                failure = error.NoChild;
                break :loop;
            },
            .exited => {
                // The child is gone: stop its group, keep what is already in
                // the pipes, and close them under any writer that left it.
                killGroup(pid, .KILL);
                for (fds[1..], 1..) |fd, i| {
                    if (fd < 0) continue;
                    setNonblock(fd);
                    var reads: usize = 0;
                    while (reads < 16) : (reads += 1) {
                        const rc = linux.read(fd, &buf, buf.len);
                        if (linux.errno(rc) != .SUCCESS or rc == 0) break;
                        keep(i, buf[0..rc], &out, &err_buf, gpa, opts) catch |e| {
                            failure = e;
                            break;
                        };
                    }
                    sys.close(fds[i]);
                    fds[i] = -1;
                }
                if (fds[0] >= 0) {
                    sys.close(fds[0]);
                    fds[0] = -1;
                }
                break :loop;
            },
        };
        var wait: i32 = -1;
        if (deadline) |d| {
            const left = d - nowMs();
            if (left <= 0) {
                failure = error.TimedOut;
                break;
            }
            wait = @intCast(@min(left, std.math.maxInt(i32)));
        }
        const watch_pidfd = opts.end_with_leader and opts.new_session and pidfd != null;
        if (opts.end_with_leader and !watch_pidfd and (wait < 0 or wait > 20)) wait = 20;
        if (opts.cancel != null and (wait < 0 or wait > 20)) wait = 20;
        var pfds: [4]linux.pollfd = undefined;
        var which_fd: [4]usize = undefined;
        var n: usize = 0;
        for (fds, 0..) |fd, i| {
            if (fd < 0) continue;
            pfds[n] = .{ .fd = fd, .events = if (i == 0) linux.POLL.OUT else linux.POLL.IN };
            which_fd[n] = i;
            n += 1;
        }
        if (watch_pidfd) {
            pfds[n] = .{ .fd = pidfd.?, .events = linux.POLL.IN };
            which_fd[n] = 3;
            n += 1;
        }
        const prc = linux.poll(&pfds, n, wait);
        switch (linux.errno(prc)) {
            .SUCCESS => {},
            .INTR => continue,
            else => {
                failure = error.Unexpected;
                break;
            },
        }
        for (pfds[0..n], which_fd[0..n]) |p, i| {
            if (p.revents == 0) continue;
            if (i == 3) continue; // pidfd readable: leader exited; next iteration handles drain & killGroup
            if (i == 0) {
                const s = opts.stdin.?;
                const rc = linux.write(fds[0], s[in_off..].ptr, s.len - in_off);
                switch (linux.errno(rc)) {
                    .SUCCESS => in_off += rc,
                    .AGAIN, .INTR => {},
                    else => in_off = s.len, // EPIPE: the child stopped reading
                }
                if (in_off >= s.len) {
                    sys.close(fds[0]);
                    fds[0] = -1;
                }
                continue;
            }
            const got = sys.read(fds[i], &buf) catch |e| {
                failure = e;
                break :loop;
            };
            if (got == 0) {
                sys.close(fds[i]);
                fds[i] = -1;
                continue;
            }
            keep(i, buf[0..got], &out, &err_buf, gpa, opts) catch |e| {
                failure = e;
                break :loop;
            };
        }
    }

    if (failure == null) {
        const left: ?i64 = if (deadline) |d| @max(d - nowMs(), 0) else null;
        switch (exitedWithin(pid, pidfd, left, opts.cancel)) {
            .exited => {},
            .vanished => failure = error.NoChild,
            .running => {
                const canceled = if (opts.cancel) |c| c.load(.seq_cst) else false;
                failure = if (canceled) error.Canceled else error.TimedOut;
            },
        }
    }
    if (failure) |err| return finishFailure(pid, pidfd, opts, err);
    // Members of the child's group outliving it are not ours to keep; the
    // unreaped leader keeps the group id from being reused until this is sent.
    if (opts.new_session) killGroup(pid, .KILL);
    if (opts.new_session and opts.wait_for_group) waitGroupGone(pid);
    if (opts.pgid_out) |o| o.store(0, .seq_cst);
    const term = try reap(pid);
    const o = try out.toOwnedSlice(gpa);
    errdefer gpa.free(o);
    return .{ .term = term, .stdout = o, .stderr = try err_buf.toOwnedSlice(gpa) };
}

const no_env: Envp = &[_:null]?[*:0]const u8{};

test "cancel is observed while poll waits on an idle child" {
    var flag = std.atomic.Value(bool).init(false);
    const thr = try std.Thread.spawn(.{}, struct {
        fn go(f: *std.atomic.Value(bool)) void {
            const ts: linux.timespec = .{ .sec = 0, .nsec = 30 * std.time.ns_per_ms };
            _ = linux.nanosleep(&ts, null);
            f.store(true, .seq_cst);
        }
    }.go, .{&flag});
    defer thr.join();
    const failed = run(std.testing.allocator, "/bin/sleep", &.{ "sleep", "30" }, no_env, .{
        .timeout_ms = 2_000,
        .cancel = &flag,
        .grace_ms = 50,
    });
    try std.testing.expectError(error.Canceled, failed);
}

test "exec_error timeout kills a child held before exec" {
    var fds: [2]sys.fd_t = undefined;
    _ = try sys.call(linux.pipe2, .{ &fds, linux.O{ .CLOEXEC = true } });
    defer sys.close(fds[0]);
    defer sys.close(fds[1]);
    const started = nowMs();
    const failed = run(std.testing.allocator, "/bin/sleep", &.{ "sleep", "30" }, no_env, .{
        .exec_error = true,
        .timeout_ms = 300,
        .hold_before_setsid = fds[0],
        .grace_ms = 50,
    });
    try std.testing.expectError(error.TimedOut, failed);
    try std.testing.expect(nowMs() - started < 5_000);
}

test "run captures stdout, stderr and the exit code" {
    const gpa = std.testing.allocator;
    const r = try run(gpa, "/bin/sh", &.{ "sh", "-c", "echo hi; echo no >&2; exit 3" }, no_env, .{ .stderr_limit = 100 });
    defer r.deinit(gpa);
    try std.testing.expectEqualStrings("hi\n", r.stdout);
    try std.testing.expectEqualStrings("no\n", r.stderr);
    try std.testing.expectEqual(@as(u32, 3), r.term.code());
}

test "stdin and both outputs larger than a pipe do not deadlock" {
    const gpa = std.testing.allocator;
    const input = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(input);
    @memset(input, 'x');
    const r = try run(gpa, "/bin/sh", &.{ "sh", "-c", "cat; head -c 300000 /dev/zero >&2" }, no_env, .{
        .stdin = input,
        .stdout_limit = 2 << 20,
        .stderr_limit = 1 << 20,
    });
    defer r.deinit(gpa);
    try std.testing.expectEqual(input.len, r.stdout.len);
    try std.testing.expectEqual(@as(usize, 300000), r.stderr.len);
}

test "run kills a child past its deadline" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.TimedOut, run(gpa, "/bin/sh", &.{ "sh", "-c", "sleep 30" }, no_env, .{ .timeout_ms = 20, .grace_ms = 20 }));
}

test "a set cancel flag kills the child" {
    const gpa = std.testing.allocator;
    var flag = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.Canceled, run(gpa, "/bin/sh", &.{ "sh", "-c", "sleep 30" }, no_env, .{ .cancel = &flag }));
}

test "cancel is honored after the child closes its pipes" {
    const gpa = std.testing.allocator;
    var flag = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, struct {
        fn go(flag_p: *std.atomic.Value(bool)) void {
            var ts: linux.timespec = .{ .sec = 0, .nsec = 300 * std.time.ns_per_ms };
            _ = linux.nanosleep(&ts, null);
            flag_p.store(true, .seq_cst);
        }
    }.go, .{&flag});
    const start = nowMs();
    const result = run(gpa, "/bin/sh", &.{ "sh", "-c", "exec >/dev/null; sleep 30" }, no_env, .{
        .timeout_ms = 4000,
        .grace_ms = 200,
        .cancel = &flag,
    });
    const elapsed = nowMs() - start;
    thread.join();
    try std.testing.expectError(error.Canceled, result);
    try std.testing.expect(elapsed < 2000);
}

const GroupScan = struct {
    var calls: usize = 0;

    fn getdents(fd: linux.fd_t, buf: [*]u8, len: usize) usize {
        calls += 1;
        if (calls == 1) return @bitCast(-@as(isize, @backingInt(linux.E.INTR)));
        return linux.getdents64(fd, buf, @intCast(len));
    }
};

test "groupAlive stays true for a live group while signals arrive" {
    GroupScan.calls = 0;
    test_getdents = GroupScan.getdents;
    defer test_getdents = null;
    const pgid: linux.pid_t = @intCast(linux.getpgid(0));
    try std.testing.expect(groupAlive(pgid));
    try std.testing.expect(GroupScan.calls >= 2);
}

const Crafted = struct {
    var bytes: [256]u8 align(8) = undefined;
    var n: usize = 0;
    var calls: usize = 0;

    fn getdents(fd: linux.fd_t, buf: [*]u8, len: usize) usize {
        _ = fd;
        calls += 1;
        if (calls > 1) return 0;
        std.debug.assert(n <= len);
        @memcpy(buf[0..n], bytes[0..n]);
        return n;
    }
};

fn ownPid(buf: []u8) []const u8 {
    return std.mem.print(buf, "{d}", .{linux.getpid()}) catch unreachable;
}

fn fillRecord(pid: []const u8, reclen: usize, filled: usize, nul_after_name: bool) void {
    const name_at = @offsetOf(linux.dirent64, "name");
    @memset(&Crafted.bytes, 0xff);
    const ent: *align(1) linux.dirent64 = @ptrCast(Crafted.bytes[0..].ptr);
    ent.ino = 1;
    ent.off = 0;
    ent.reclen = @intCast(reclen);
    ent.type = linux.DT.DIR;
    @memcpy(Crafted.bytes[name_at..][0..pid.len], pid);
    if (nul_after_name) Crafted.bytes[name_at + pid.len] = 0;
    Crafted.n = filled;
}

fn expectGroup(alive: bool) !void {
    Crafted.calls = 0;
    test_getdents = Crafted.getdents;
    defer test_getdents = null;
    const got = groupAlive(@intCast(linux.getpgid(0)));
    try std.testing.expectEqual(alive, got);
    try std.testing.expectEqual(@as(usize, 1), Crafted.calls);
}

test "groupAlive returns true for a valid record of this process" {
    var pid_buf: [16]u8 = undefined;
    const pid = ownPid(&pid_buf);
    const name_at = @offsetOf(linux.dirent64, "name");
    var raw: usize = name_at + pid.len + 1;
    const reclen = @as(*volatile usize, &raw).*;
    fillRecord(pid, reclen, reclen, true);
    try expectGroup(true);
}

test "groupAlive returns false when a record length is zero" {
    var pid_buf: [16]u8 = undefined;
    const pid = ownPid(&pid_buf);
    const name_at = @offsetOf(linux.dirent64, "name");
    var raw: usize = 0;
    const reclen = @as(*volatile usize, &raw).*;
    var filled_raw: usize = name_at + pid.len + 1;
    const filled = @as(*volatile usize, &filled_raw).*;
    fillRecord(pid, reclen, filled, true);
    try expectGroup(false);
}

test "groupAlive returns false when a record has no byte past the header" {
    var pid_buf: [16]u8 = undefined;
    const pid = ownPid(&pid_buf);
    const name_at = @offsetOf(linux.dirent64, "name");
    var raw: usize = name_at;
    const reclen = @as(*volatile usize, &raw).*;
    var filled_raw: usize = name_at + pid.len + 1;
    const filled = @as(*volatile usize, &filled_raw).*;
    try std.testing.expect(reclen == name_at);
    try std.testing.expect(filled > reclen);
    fillRecord(pid, reclen, filled, true);
    try expectGroup(false);
}

test "groupAlive returns false when a record is one byte short of the name field" {
    var pid_buf: [16]u8 = undefined;
    const pid = ownPid(&pid_buf);
    const name_at = @offsetOf(linux.dirent64, "name");
    var short: usize = name_at - 1;
    const reclen = @as(*volatile usize, &short).*;
    var base: usize = name_at + pid.len + 1;
    const filled = @as(*volatile usize, &base).*;
    try std.testing.expect(reclen + 1 == name_at);
    try std.testing.expect(filled > name_at);
    try std.testing.expect(reclen < filled);
    fillRecord(pid, reclen, filled, true);
    try expectGroup(false);
}

test "groupAlive returns false when a record length runs past the filled bytes" {
    var pid_buf: [16]u8 = undefined;
    const pid = ownPid(&pid_buf);
    const name_at = @offsetOf(linux.dirent64, "name");
    var base: usize = name_at + pid.len + 1;
    const filled = @as(*volatile usize, &base).*;
    var extra: usize = 8;
    const bump = @as(*volatile usize, &extra).*;
    const claimed = filled + bump;
    try std.testing.expect(claimed == filled + 8);
    try std.testing.expect(claimed <= Crafted.bytes.len);
    fillRecord(pid, claimed, filled, true);
    try expectGroup(false);
}

test "groupAlive returns false when a record has no NUL inside it" {
    var pid_buf: [16]u8 = undefined;
    const pid = ownPid(&pid_buf);
    const name_at = @offsetOf(linux.dirent64, "name");
    var raw: usize = name_at + pid.len;
    const reclen = @as(*volatile usize, &raw).*;
    var extra: usize = 1;
    const filled = reclen + @as(*volatile usize, &extra).*;
    fillRecord(pid, reclen, filled, false);
    Crafted.bytes[reclen] = 0;
    try std.testing.expect(std.mem.findScalar(u8, Crafted.bytes[name_at..reclen], 0) == null);
    try std.testing.expect(filled == reclen + 1);
    try expectGroup(false);
}

test "run refuses a relative program" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.NotAbsolute, run(gpa, "sh", &.{"sh"}, no_env, .{}));
}

test "run rejects an empty argv" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.InvalidArgument, run(gpa, "/bin/true", &.{}, no_env, .{}));
}

/// 0 when `script` under /bin/sh prints `want`, 1 when it prints something
/// else, 2 when it cannot be run.
fn shPrints(script: []const u8, stdin: ?[]const u8, want: []const u8) u8 {
    const r = run(std.heap.page_allocator, "/bin/sh", &.{ "sh", "-c", script }, no_env, .{ .stdin = stdin }) catch return 2;
    if (std.mem.eql(u8, r.stdout, want)) return 0;
    std.debug.print("stdout \"{s}\", want \"{s}\"\n", .{ r.stdout, want });
    return 1;
}

const ExecFixture = struct {
    base: []u8,
    exe_path: []u8,
    plain_path: []u8,

    fn deinit(self: ExecFixture, gpa: Allocator) void {
        fsx.deleteTree(gpa, fsx.cwd, self.base) catch {};
        gpa.free(self.plain_path);
        gpa.free(self.exe_path);
        gpa.free(self.base);
    }
};

fn fixtureBasePath(gpa: Allocator, tag: []const u8) (sys.Error || Allocator.Error)![]u8 {
    var cwd_buf: [sys.path_max]u8 = undefined;
    const here = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    return std.fmt.allocPrint(gpa, "{s}/.zig-cache/zig-common-proc-fixture-{s}-{d}", .{ here, tag, linux.getpid() });
}

fn makeExecFixtureWithCreated(gpa: Allocator, tag: []const u8, created_dir: ?*bool) (sys.Error || Allocator.Error)!ExecFixture {
    if (created_dir) |state| state.* = false;
    const base = try fixtureBasePath(gpa, tag);
    errdefer gpa.free(base);
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, base)).ptr, 0o700);
    if (created_dir) |state| state.* = true;
    errdefer fsx.deleteTree(std.heap.page_allocator, fsx.cwd, base) catch {};

    const exe_path = try std.fs.path.join(gpa, &.{ base, "tool.sh" });
    errdefer gpa.free(exe_path);
    const exe_fd = try sys.openat(fsx.cwd, exe_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o755);
    defer sys.close(exe_fd);
    try sys.writeAll(exe_fd, "#!/bin/sh\nexit 0\n");

    const plain_path = try std.fs.path.join(gpa, &.{ base, "plain.txt" });
    errdefer gpa.free(plain_path);
    const plain_fd = try sys.openat(fsx.cwd, plain_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    defer sys.close(plain_fd);
    try sys.writeAll(plain_fd, "text\n");
    return .{ .base = base, .exe_path = exe_path, .plain_path = plain_path };
}

fn makeExecFixture(gpa: Allocator, tag: []const u8) (sys.Error || Allocator.Error)!ExecFixture {
    return makeExecFixtureWithCreated(gpa, tag, null);
}

test "makeExecFixture removes scratch directories after setup failures" {
    const gpa = std.testing.allocator;
    var saw_success = false;
    var saw_failure_after_dir = false;

    for (0..64) |fail_index| {
        var tag_buf: [64]u8 = undefined;
        const tag = try std.fmt.bufPrint(&tag_buf, "oom-cleanup-{d}", .{fail_index});
        const base = try fixtureBasePath(gpa, tag);
        defer gpa.free(base);
        fsx.deleteTree(gpa, fsx.cwd, base) catch {};

        var created_dir = false;
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index });
        const fixture = makeExecFixtureWithCreated(failing.allocator(), tag, &created_dir) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, base, false));
            if (created_dir) saw_failure_after_dir = true;
            continue;
        };

        saw_success = true;
        fixture.deinit(gpa);
        break;
    }

    try std.testing.expect(saw_success);
    try std.testing.expect(saw_failure_after_dir);
}

const ClosedStdio = struct {
    fd: i32,
    script: []const u8,
    stdin: ?[]const u8,
    want: []const u8,
};

const closed_stdio_rows = [_]ClosedStdio{
    .{ .fd = 1, .script = "echo out; echo err >&2", .stdin = null, .want = "out\n" },
    .{ .fd = 0, .script = "readlink /proc/self/fd/0 || echo closed", .stdin = null, .want = "/dev/null\n" },
    .{ .fd = 0, .script = "cat; readlink /proc/self/fd/2", .stdin = "in\n", .want = "in\n/dev/null\n" },
    .{ .fd = 2, .script = "readlink /proc/self/fd/2 || echo closed", .stdin = null, .want = "/dev/null\n" },
};

var closed_stdio_row: usize = 0;

fn closedStdioChild() u8 {
    const row = closed_stdio_rows[closed_stdio_row];
    sys.close(row.fd);
    return shPrints(row.script, row.stdin, row.want);
}

test "a closed standard stream at start stays on its own file" {
    for (0..closed_stdio_rows.len) |i| {
        closed_stdio_row = i;
        try test_support.expectChildPasses(closedStdioChild);
    }
}

test "a status lost to an ignored SIGCHLD is an error, not a kill by signal 9" {
    const ignore: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.IGN }, .mask = linux.sigemptyset(), .flags = 0 };
    var old: linux.Sigaction = undefined;
    _ = linux.sigaction(.CHLD, &ignore, &old);
    defer _ = linux.sigaction(.CHLD, &old, null);
    try std.testing.expectError(error.NoChild, run(std.testing.allocator, "/bin/sh", &.{ "sh", "-c", "exit 3" }, no_env, .{}));
    try std.testing.expectEqual(linux.E.CHILD, sys.last_errno);
}

test "resolveExecutable resolves slash paths and PATH lookup" {
    const gpa = std.testing.allocator;
    const fixture = try makeExecFixture(gpa, "resolve");
    defer fixture.deinit(gpa);

    const dir_path = try std.fs.path.join(gpa, &.{ fixture.base, "dir" });
    defer gpa.free(dir_path);
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, dir_path)).ptr, 0o755);

    const by_path = (try resolveExecutable(gpa, fixture.exe_path, null)).?;
    defer gpa.free(by_path);
    try std.testing.expectEqualStrings(fixture.exe_path, by_path);

    const by_name = (try resolveExecutable(gpa, "tool.sh", fixture.base)).?;
    defer gpa.free(by_name);
    try std.testing.expectEqualStrings(fixture.exe_path, by_name);

    try std.testing.expectEqual(@as(?[]u8, null), try resolveExecutable(gpa, fixture.plain_path, null));
    try std.testing.expectEqual(@as(?[]u8, null), try resolveExecutable(gpa, dir_path, null));
    try std.testing.expectEqual(@as(?[]u8, null), try resolveExecutable(gpa, "not-present-tool", fixture.base));
}

test "resolveExecutable handles relative slash paths" {
    const gpa = std.testing.allocator;
    const fixture = try makeExecFixture(gpa, "resolve-relative");
    defer fixture.deinit(gpa);

    var cwd_buf: [sys.path_max:0]u8 = undefined;
    const here = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const exe_rel = try std.fs.path.relativeAlloc(gpa, here, null, here, fixture.exe_path);
    defer gpa.free(exe_rel);
    const rel_exe = try std.fs.path.join(gpa, &.{ ".", exe_rel });
    defer gpa.free(rel_exe);
    const resolved = (try resolveExecutable(gpa, rel_exe, null)).?;
    defer gpa.free(resolved);
    try std.testing.expectEqualStrings(fixture.exe_path, resolved);

    const plain_rel = try std.fs.path.relativeAlloc(gpa, here, null, here, fixture.plain_path);
    defer gpa.free(plain_rel);
    const rel_plain = try std.fs.path.join(gpa, &.{ ".", plain_rel });
    defer gpa.free(rel_plain);
    try std.testing.expectEqual(@as(?[]u8, null), try resolveExecutable(gpa, rel_plain, null));
}

test "whichShutil uses os.defpath when PATH is unset" {
    const gpa = std.testing.allocator;
    const fixture = try makeExecFixture(gpa, "which-shutil-defpath");
    defer fixture.deinit(gpa);
    const sh_path = try std.fs.path.join(gpa, &.{ fixture.base, "sh" });
    defer gpa.free(sh_path);
    const sh_fd = try sys.openat(fsx.cwd, sh_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o755);
    defer sys.close(sh_fd);
    try sys.writeAll(sh_fd, "#!/bin/sh\nexit 0\n");

    const found = (try whichWithOptions(gpa, std.Io.Dir.cwd().handle, "sh", null, .{
        .unset_path = .use_default,
        .default_path = fixture.base,
        .empty_path = .return_none,
        .result_path = .candidate,
        .executable_check = .not_directory,
        .slash_name = .check_direct,
        .slash_split_join = true,
    })).?;
    defer gpa.free(found);
    try std.testing.expectEqualStrings(sh_path, found);
}

test "whichShutil covers an empty PATH, an empty entry, and slash paths" {
    const gpa = std.testing.allocator;
    const fixture = try makeExecFixture(gpa, "which-shutil");
    defer fixture.deinit(gpa);
    const shutil_opts: WhichOptions = .{
        .unset_path = .use_default,
        .default_path = "/bin:/usr/bin",
        .empty_path = .search_cwd,
        .result_path = .candidate,
        .executable_check = .not_directory,
        .slash_name = .check_direct,
        .slash_split_join = true,
    };

    const Row = enum { empty_path, empty_entry, slash_collapse, slash_keep, slash_dot, slash_hit, slash_miss };
    for ([_]Row{ .empty_path, .empty_entry, .slash_collapse, .slash_keep, .slash_dot, .slash_hit, .slash_miss }) |row| {
        switch (row) {
            .empty_path => try std.testing.expectEqual(@as(?[]u8, null), try whichShutil(gpa, "tool.sh", "")),
            .empty_entry => {
                const dir = try fsx.openDir(fsx.cwd, fixture.base, false);
                defer sys.close(dir);
                const found = (try whichWithOptions(gpa, dir, "tool.sh", ":", shutil_opts)).?;
                defer gpa.free(found);
                try std.testing.expectEqualStrings("tool.sh", found);
            },
            .slash_collapse => {
                const collapsed = try shutilSplitJoinPosix(gpa, "a//x");
                defer gpa.free(collapsed);
                try std.testing.expectEqualStrings("a/x", collapsed);
            },
            .slash_keep => {
                const double = try shutilSplitJoinPosix(gpa, "//x");
                defer gpa.free(double);
                try std.testing.expectEqualStrings("//x", double);
            },
            .slash_dot => {
                const dotted = try shutilSplitJoinPosix(gpa, ".//a/x");
                defer gpa.free(dotted);
                try std.testing.expectEqualStrings(".//a/x", dotted);
            },
            .slash_hit => {
                const slash = try std.fmt.allocPrint(gpa, "{s}//tool.sh", .{fixture.base});
                defer gpa.free(slash);
                const found = (try whichShutil(gpa, slash, "")).?;
                defer gpa.free(found);
                try std.testing.expectEqualStrings(fixture.exe_path, found);
            },
            .slash_miss => {
                const trailing = try std.fmt.allocPrint(gpa, "{s}/tool.sh/", .{fixture.base});
                defer gpa.free(trailing);
                try std.testing.expectEqual(@as(?[]u8, null), try whichShutil(gpa, trailing, ""));
            },
        }
    }
}

test "which skips an empty PATH entry and still searches a relative one" {
    const gpa = std.testing.allocator;
    const fixture = try makeExecFixture(gpa, "which-empty-entry");
    defer fixture.deinit(gpa);
    const dir = try fsx.openDir(fsx.cwd, fixture.base, false);
    defer sys.close(dir);

    // The working directory of these lookups holds tool.sh: the old
    // reading of an empty entry finds it there.
    const old = (try whichWithOptions(gpa, dir, "tool.sh", ":", .{ .empty_path = .search_cwd })).?;
    defer gpa.free(old);
    try std.testing.expectEqualStrings(fixture.exe_path, old);

    for ([_][]const u8{ "", ":", "::", "/nonexistent-zig-common:", ":/nonexistent-zig-common" }) |path| {
        try std.testing.expectEqual(@as(?[]u8, null), try whichAt(gpa, dir, "tool.sh", path));
    }
    // An absolute entry beside an empty one is still searched.
    const mixed = try std.fmt.allocPrint(gpa, ":{s}:", .{fixture.base});
    defer gpa.free(mixed);
    const found = (try whichAt(gpa, dir, "tool.sh", mixed)).?;
    defer gpa.free(found);
    try std.testing.expectEqualStrings(fixture.exe_path, found);
    // A relative entry that is not empty names the working directory.
    const dot = (try whichAt(gpa, dir, "tool.sh", ".")).?;
    defer gpa.free(dot);
    try std.testing.expectEqualStrings(fixture.exe_path, dot);

    try std.testing.expectEqual(@as(?[]u8, null), try which(gpa, "sh", ""));
    try std.testing.expectEqual(@as(?[]u8, null), try resolveExecutable(gpa, "no-such-zig-common-tool", ":"));
}

test "which keeps a symlink in a relative PATH entry" {
    const gpa = std.testing.allocator;
    const fixture = try makeExecFixture(gpa, "which-link");
    defer fixture.deinit(gpa);
    var zb: [sys.path_max:0]u8 = undefined;
    const real = try std.fmt.allocPrint(gpa, "{s}/real", .{fixture.base});
    defer gpa.free(real);
    _ = try sys.call(linux.mkdirat, .{ fsx.cwd, (try sys.z(&zb, real)).ptr, @as(linux.mode_t, 0o755) });
    const tool = try std.fmt.allocPrint(gpa, "{s}/tool.sh", .{real});
    defer gpa.free(tool);
    const tool_fd = try sys.openat(fsx.cwd, tool, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o755);
    try sys.writeAll(tool_fd, "#!/bin/sh\nexit 0\n");
    sys.close(tool_fd);
    const link = try std.fmt.allocPrint(gpa, "{s}/link", .{fixture.base});
    defer gpa.free(link);
    var target: [sys.path_max:0]u8 = undefined;
    _ = try sys.call(linux.symlinkat, .{ (try sys.z(&target, real)).ptr, fsx.cwd, (try sys.z(&zb, link)).ptr });

    var cwd_buf: [sys.path_max]u8 = undefined;
    const here = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const prefix = here.len + 1;
    try std.testing.expect(std.mem.startsWith(u8, link, here));
    try std.testing.expectEqual(@as(u8, '/'), link[here.len]);
    const rel_real = real[prefix..];
    const plain = (try which(gpa, "tool.sh", rel_real)).?;
    defer gpa.free(plain);
    try std.testing.expectEqualStrings(tool, plain);

    const rel = link[prefix..];
    const found = (try which(gpa, "tool.sh", rel)).?;
    defer gpa.free(found);
    const want = try std.fmt.allocPrint(gpa, "{s}/tool.sh", .{link});
    defer gpa.free(want);
    try std.testing.expectEqualStrings(want, found);
}

test "which names the file checked when .. crosses a symlink" {
    const gpa = std.testing.allocator;
    const fixture = try makeExecFixture(gpa, "which-dotdot");
    defer fixture.deinit(gpa);
    var zb: [sys.path_max:0]u8 = undefined;
    const far = try std.fmt.allocPrint(gpa, "{s}/far", .{fixture.base});
    defer gpa.free(far);
    _ = try sys.call(linux.mkdirat, .{ fsx.cwd, (try sys.z(&zb, far)).ptr, @as(linux.mode_t, 0o755) });
    const nested = try std.fmt.allocPrint(gpa, "{s}/nested", .{far});
    defer gpa.free(nested);
    _ = try sys.call(linux.mkdirat, .{ fsx.cwd, (try sys.z(&zb, nested)).ptr, @as(linux.mode_t, 0o755) });
    const tool = try std.fmt.allocPrint(gpa, "{s}/tool.sh", .{far});
    defer gpa.free(tool);
    const tool_fd = try sys.openat(fsx.cwd, tool, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o755);
    try sys.writeAll(tool_fd, "#!/bin/sh\nexit 0\n");
    sys.close(tool_fd);
    const farlink = try std.fmt.allocPrint(gpa, "{s}/farlink", .{fixture.base});
    defer gpa.free(farlink);
    var target: [sys.path_max:0]u8 = undefined;
    _ = try sys.call(linux.symlinkat, .{ (try sys.z(&target, "far/nested")).ptr, fsx.cwd, (try sys.z(&zb, farlink)).ptr });

    var cwd_buf: [sys.path_max]u8 = undefined;
    const here = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const prefix = here.len + 1;
    const rel_base = fixture.base[prefix..];

    const through = try std.fmt.allocPrint(gpa, "{s}/farlink/..", .{rel_base});
    defer gpa.free(through);
    const found = (try which(gpa, "tool.sh", through)).?;
    defer gpa.free(found);
    const want = try std.fmt.allocPrint(gpa, "{s}/farlink/../tool.sh", .{fixture.base});
    defer gpa.free(want);
    try std.testing.expectEqualStrings(want, found);
    const found_st = try fsx.statAt(fsx.cwd, found, true);
    const tool_st = try fsx.statAt(fsx.cwd, tool, true);
    try std.testing.expectEqual(tool_st.dev, found_st.dev);
    try std.testing.expectEqual(tool_st.ino, found_st.ino);
    try std.testing.expect(!std.mem.eql(u8, found, fixture.exe_path));

    const inside = try std.fmt.allocPrint(gpa, "{s}/far/nested/..", .{rel_base});
    defer gpa.free(inside);
    const collapsed = (try which(gpa, "tool.sh", inside)).?;
    defer gpa.free(collapsed);
    try std.testing.expectEqualStrings(tool, collapsed);
}

test "which, groupAlive, and run cover error and boundary paths" {
    const gpa = std.testing.allocator;
    try std.testing.expectEqual(@as(?[]u8, null), try which(gpa, "", "/bin:/usr/bin"));
    try std.testing.expectEqual(@as(?[]u8, null), try which(gpa, "a/b", "/bin:/usr/bin"));
    try std.testing.expectEqual(@as(?[]u8, null), try which(gpa, "no-such-zig-common-tool", "/bin:/usr/bin"));

    const fixture = try makeExecFixture(gpa, "which-err");
    defer fixture.deinit(gpa);
    const dir = try fsx.openDir(fsx.cwd, fixture.base, false);
    defer sys.close(dir);
    _ = linux.mkdirat(dir, "sub", 0o755);

    try std.testing.expectEqual(@as(?[]u8, null), try which(gpa, "sub", fixture.base));
    try std.testing.expectEqual(@as(?[]u8, null), try which(gpa, "plain.txt", fixture.base));
    const found = (try which(gpa, "tool.sh", fixture.base)).?;
    defer gpa.free(found);
    try std.testing.expectEqualStrings(fixture.exe_path, found);

    try std.testing.expect(!groupAlive(2_000_000_000));
    killGroup(0, .TERM);
    stopGroup(0);

    try std.testing.expectError(error.InvalidArgument, run(gpa, "/bin/\x00sh", &.{"sh"}, no_env, .{}));
    try std.testing.expectError(error.InvalidArgument, run(gpa, "/bin/sh", &.{ "sh", "bad\x00arg" }, no_env, .{}));
    try std.testing.expectError(error.StreamTooLong, run(gpa, "/bin/sh", &.{ "sh", "-c", "printf 12345678" }, no_env, .{ .stdout_limit = 4 }));
    try std.testing.expectError(error.NotFound, run(gpa, "/no/such/zig-common-exe", &.{"x"}, no_env, .{ .exec_error = true }));
}

test "pidfd wakes end_with_leader and closeAboveStdioFallback closes leaked fds" {
    const gpa = std.testing.allocator;
    defer test_force_no_pidfd = false;
    for ([_]bool{ false, true }) |no_pidfd| {
        test_force_no_pidfd = no_pidfd;
        var res = try run(gpa, "/bin/sh", &.{ "sh", "-c", "sleep 30 & printf hi" }, no_env, .{
            .new_session = true,
            .end_with_leader = true,
            .timeout_ms = 5_000,
        });
        defer res.deinit(gpa);
        try std.testing.expectEqual(Term{ .exited = 0 }, res.term);
        try std.testing.expectEqualStrings("hi", res.stdout);
    }

    // Exercise closeAboveStdioFallback in a forked child with a leaked pipe fd.
    var p1: [2]sys.fd_t = undefined;
    var p2: [2]sys.fd_t = undefined;
    _ = try sys.call(linux.pipe2, .{ &p1, linux.O{} });
    defer {
        sys.close(p1[0]);
        sys.close(p1[1]);
    }
    _ = try sys.call(linux.pipe2, .{ &p2, linux.O{} });
    defer {
        sys.close(p2[0]);
        sys.close(p2[1]);
    }
    const rc = try sys.call(linux.fork, .{});
    if (rc == 0) {
        closeAboveStdioFallback(p2[1]);
        const leaked_open = linux.errno(linux.fcntl(p1[1], linux.F.GETFD, 0)) == .SUCCESS;
        const kept_open = linux.errno(linux.fcntl(p2[1], linux.F.GETFD, 0)) == .SUCCESS;
        linux.exit_group(if (!leaked_open and kept_open) 0 else 1);
    }
    const child_pid: linux.pid_t = @intCast(rc);
    const term = try reap(child_pid);
    try std.testing.expectEqual(Term{ .exited = 0 }, term);
}

test "run redirects stdout_fd and stderr_fd directly to open files without a shell" {
    const gpa = std.testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "proc-fd-redir");
    defer scratch.deinit();

    const out_fd = try sys.openat(scratch.fd, "out.txt", .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true }, 0o644);
    defer sys.close(out_fd);
    const err_fd = try sys.openat(scratch.fd, "err.txt", .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true }, 0o644);
    defer sys.close(err_fd);

    const res = try run(gpa, "/bin/sh", &.{ "sh", "-c", "printf hello-out; printf hello-err >&2" }, no_env, .{
        .stdout_fd = out_fd,
        .stderr_fd = err_fd,
    });
    defer res.deinit(gpa);
    try std.testing.expectEqual(Term{ .exited = 0 }, res.term);
    try std.testing.expectEqualStrings("", res.stdout);
    try std.testing.expectEqualStrings("", res.stderr);

    // Caller retains ownership of out_fd/err_fd and can seek + read back.
    _ = try fsx.seek(out_fd, 0, linux.SEEK.SET);
    _ = try fsx.seek(err_fd, 0, linux.SEEK.SET);
    const got_out = try fsx.readAll(gpa, out_fd, 64);
    defer gpa.free(got_out);
    const got_err = try fsx.readAll(gpa, err_fd, 64);
    defer gpa.free(got_err);
    try std.testing.expectEqualStrings("hello-out", got_out);
    try std.testing.expectEqualStrings("hello-err", got_err);

    try std.testing.expectError(error.InvalidArgument, run(gpa, "/bin/true", &.{"true"}, no_env, .{ .stdout_fd = -1 }));
    try std.testing.expectError(error.InvalidArgument, run(gpa, "/bin/true", &.{"true"}, no_env, .{ .stderr_fd = -2 }));
}
