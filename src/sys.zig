//! Linux system calls with errno mapped to a Zig error set. The standard
//! library's `std.os.linux` returns raw `usize` results; every call here
//! retries on EINTR and returns a named error otherwise.
const std = @import("std");
const linux = std.os.linux;

/// A file descriptor, as `std.os.linux.fd_t`.
pub const fd_t = linux.fd_t;
/// The open(2) flags, as `std.os.linux.O`. `openat` adds `CLOEXEC` to
/// every set it is given.
pub const O = linux.O;
/// The constants of the `*at` calls, as `std.os.linux.AT`: `AT.FDCWD`,
/// `AT.REMOVEDIR`, `AT.SYMLINK_NOFOLLOW` and the rest.
pub const AT = linux.AT;
/// The size of a path buffer, NUL included: Linux's `PATH_MAX`. `z` refuses
/// a path of this many bytes or more with `error.NameTooLong`.
pub const path_max = 4096;

/// The error a failed call returns, named for its errno. Several errnos
/// share one error, and `last_errno` keeps the errno itself:
///
/// - `AccessDenied`: EACCES and EPERM
/// - `NoSpace`: ENOSPC and EDQUOT
/// - `Busy`: EBUSY and ETXTBSY
/// - `InvalidArgument`: EINVAL and EBADF
/// - `Unsupported`: EOPNOTSUPP and ENOSYS
/// - `NotRegularFile`: no one errno; returned by higher-level checks
/// - `Unexpected`: any errno not named here
///
/// Each other error has one errno: `NotFound` ENOENT, `Exists` EEXIST,
/// `SymLink` ELOOP, `NotDir` ENOTDIR, `IsDir` EISDIR, `NotEmpty` ENOTEMPTY,
/// `CrossDevice` EXDEV, `NameTooLong` ENAMETOOLONG, `TooManyLinks` EMLINK,
/// `ReadOnly` EROFS, `NoData` ENODATA, `Range` ERANGE, `NoChild` ECHILD and
/// `NoProcess` ESRCH. EINTR is not an error: `call` retries it, and
/// `result` returns null for it.
pub const Error = error{
    NotFound,
    Exists,
    AccessDenied,
    SymLink,
    NotDir,
    IsDir,
    NotEmpty,
    NoSpace,
    Busy,
    CrossDevice,
    InvalidArgument,
    NameTooLong,
    TooManyLinks,
    ReadOnly,
    Unsupported,
    NotRegularFile,
    NoData,
    Range,
    NoChild,
    NoProcess,
    Unexpected,
};

/// The errno of the last call that failed through this module, on this
/// thread. Several errnos share one error (EPERM and EACCES are
/// AccessDenied, as both are Python's PermissionError; EDQUOT is NoSpace;
/// anything unlisted is Unexpected), and `describe` reads this to print the
/// errno the kernel gave. Read it before making another call.
pub threadlocal var last_errno: linux.E = .SUCCESS;

/// The text glibc's strerror, and so Python's os.strerror, gives for `e`;
/// null for an errno it does not name.
pub fn errnoText(e: linux.E) ?[]const u8 {
    return switch (e) {
        .SUCCESS => "Success",
        .PERM => "Operation not permitted",
        .NOENT => "No such file or directory",
        .SRCH => "No such process",
        .INTR => "Interrupted system call",
        .IO => "Input/output error",
        .NXIO => "No such device or address",
        .@"2BIG" => "Argument list too long",
        .NOEXEC => "Exec format error",
        .BADF => "Bad file descriptor",
        .CHILD => "No child processes",
        .AGAIN => "Resource temporarily unavailable",
        .NOMEM => "Cannot allocate memory",
        .ACCES => "Permission denied",
        .FAULT => "Bad address",
        .NOTBLK => "Block device required",
        .BUSY => "Device or resource busy",
        .EXIST => "File exists",
        .XDEV => "Invalid cross-device link",
        .NODEV => "No such device",
        .NOTDIR => "Not a directory",
        .ISDIR => "Is a directory",
        .INVAL => "Invalid argument",
        .NFILE => "Too many open files in system",
        .MFILE => "Too many open files",
        .NOTTY => "Inappropriate ioctl for device",
        .TXTBSY => "Text file busy",
        .FBIG => "File too large",
        .NOSPC => "No space left on device",
        .SPIPE => "Illegal seek",
        .ROFS => "Read-only file system",
        .MLINK => "Too many links",
        .PIPE => "Broken pipe",
        .DOM => "Numerical argument out of domain",
        .RANGE => "Numerical result out of range",
        .DEADLK => "Resource deadlock avoided",
        .NAMETOOLONG => "File name too long",
        .NOLCK => "No locks available",
        .NOSYS => "Function not implemented",
        .NOTEMPTY => "Directory not empty",
        .LOOP => "Too many levels of symbolic links",
        .NOMSG => "No message of desired type",
        .IDRM => "Identifier removed",
        .CHRNG => "Channel number out of range",
        .L2NSYNC => "Level 2 not synchronized",
        .L3HLT => "Level 3 halted",
        .L3RST => "Level 3 reset",
        .LNRNG => "Link number out of range",
        .UNATCH => "Protocol driver not attached",
        .NOCSI => "No CSI structure available",
        .L2HLT => "Level 2 halted",
        .BADE => "Invalid exchange",
        .BADR => "Invalid request descriptor",
        .XFULL => "Exchange full",
        .NOANO => "No anode",
        .BADRQC => "Invalid request code",
        .BADSLT => "Invalid slot",
        .BFONT => "Bad font file format",
        .NOSTR => "Device not a stream",
        .NODATA => "No data available",
        .TIME => "Timer expired",
        .NOSR => "Out of streams resources",
        .NONET => "Machine is not on the network",
        .NOPKG => "Package not installed",
        .REMOTE => "Object is remote",
        .NOLINK => "Link has been severed",
        .ADV => "Advertise error",
        .SRMNT => "Srmount error",
        .COMM => "Communication error on send",
        .PROTO => "Protocol error",
        .MULTIHOP => "Multihop attempted",
        .DOTDOT => "RFS specific error",
        .BADMSG => "Bad message",
        .OVERFLOW => "Value too large for defined data type",
        .NOTUNIQ => "Name not unique on network",
        .BADFD => "File descriptor in bad state",
        .REMCHG => "Remote address changed",
        .LIBACC => "Can not access a needed shared library",
        .LIBBAD => "Accessing a corrupted shared library",
        .LIBSCN => ".lib section in a.out corrupted",
        .LIBMAX => "Attempting to link in too many shared libraries",
        .LIBEXEC => "Cannot exec a shared library directly",
        .ILSEQ => "Invalid or incomplete multibyte or wide character",
        .RESTART => "Interrupted system call should be restarted",
        .STRPIPE => "Streams pipe error",
        .USERS => "Too many users",
        .NOTSOCK => "Socket operation on non-socket",
        .DESTADDRREQ => "Destination address required",
        .MSGSIZE => "Message too long",
        .PROTOTYPE => "Protocol wrong type for socket",
        .NOPROTOOPT => "Protocol not available",
        .PROTONOSUPPORT => "Protocol not supported",
        .SOCKTNOSUPPORT => "Socket type not supported",
        .OPNOTSUPP => "Operation not supported",
        .PFNOSUPPORT => "Protocol family not supported",
        .AFNOSUPPORT => "Address family not supported by protocol",
        .ADDRINUSE => "Address already in use",
        .ADDRNOTAVAIL => "Cannot assign requested address",
        .NETDOWN => "Network is down",
        .NETUNREACH => "Network is unreachable",
        .NETRESET => "Network dropped connection on reset",
        .CONNABORTED => "Software caused connection abort",
        .CONNRESET => "Connection reset by peer",
        .NOBUFS => "No buffer space available",
        .ISCONN => "Transport endpoint is already connected",
        .NOTCONN => "Transport endpoint is not connected",
        .SHUTDOWN => "Cannot send after transport endpoint shutdown",
        .TOOMANYREFS => "Too many references: cannot splice",
        .TIMEDOUT => "Connection timed out",
        .CONNREFUSED => "Connection refused",
        .HOSTDOWN => "Host is down",
        .HOSTUNREACH => "No route to host",
        .ALREADY => "Operation already in progress",
        .INPROGRESS => "Operation now in progress",
        .STALE => "Stale file handle",
        .UCLEAN => "Structure needs cleaning",
        .NOTNAM => "Not a XENIX named type file",
        .NAVAIL => "No XENIX semaphores available",
        .ISNAM => "Is a named type file",
        .REMOTEIO => "Remote I/O error",
        .DQUOT => "Disk quota exceeded",
        .NOMEDIUM => "No medium found",
        .MEDIUMTYPE => "Wrong medium type",
        .CANCELED => "Operation canceled",
        .NOKEY => "Required key not available",
        .KEYEXPIRED => "Key has expired",
        .KEYREVOKED => "Key has been revoked",
        .KEYREJECTED => "Key was rejected by service",
        .OWNERDEAD => "Owner died",
        .NOTRECOVERABLE => "State not recoverable",
        .RFKILL => "Operation not possible due to RF-kill",
        .HWPOISON => "Memory page has hardware error",
        else => null,
    };
}

/// Python's str() of the OSError for `err`, "[Errno N] text", from the
/// errno of the last failed call when that errno maps to `err`; otherwise
/// the usual errno for `err`.
pub fn describe(err: Error) []const u8 {
    // EINTR is a real result of close: the descriptor is already gone.
    const recorded = last_errno != .SUCCESS and errorFor(last_errno) == err;
    if (err == error.NotRegularFile) return "not a regular file";
    const e: linux.E = if (recorded) last_errno else switch (err) {
        error.NotFound => .NOENT,
        error.Exists => .EXIST,
        error.AccessDenied => .ACCES,
        error.SymLink => .LOOP,
        error.NotDir => .NOTDIR,
        error.IsDir => .ISDIR,
        error.NotEmpty => .NOTEMPTY,
        error.NoSpace => .NOSPC,
        error.Busy => .BUSY,
        error.CrossDevice => .XDEV,
        error.InvalidArgument => .INVAL,
        error.NameTooLong => .NAMETOOLONG,
        error.TooManyLinks => .MLINK,
        error.ReadOnly => .ROFS,
        error.Unsupported => .OPNOTSUPP,
        error.NotRegularFile => unreachable,
        error.NoData => .NODATA,
        error.Range => .RANGE,
        error.NoChild => .CHILD,
        error.NoProcess => .SRCH,
        error.Unexpected => .IO,
    };
    return describeErrno(e);
}

/// `err` as a `sys.Error` when it is one; null for any other error.
pub fn asError(err: anyerror) ?Error {
    inline for (@typeInfo(Error).error_set.error_names.?) |name| {
        if (std.mem.eql(u8, @errorName(err), name)) return @errorCast(err);
    }
    return null;
}

/// "[Errno N] text" for one errno, as Python prints an OSError: a static
/// string for every errno Linux names, so it stays valid however many are
/// taken. Only an errno Linux does not name is formatted into a
/// thread-local buffer.
pub fn describeErrno(e: linux.E) []const u8 {
    const info = @typeInfo(linux.E).@"enum";
    @setEvalBranchQuota(info.field_names.len * 1000);
    inline for (info.field_values) |value| {
        if (@backingInt(e) == value) return comptime describeNamed(@fromBackingInt(value));
    }
    const S = struct {
        threadlocal var buf: [48]u8 = undefined;
    };
    return std.mem.print(&S.buf, "[Errno {d}] Unknown error {d}", .{ @backingInt(e), @backingInt(e) }) catch "[Errno ?] Unknown error";
}

fn describeNamed(comptime e: linux.E) []const u8 {
    return if (errnoText(e)) |text|
        std.fmt.comptimePrint("[Errno {d}] {s}", .{ @backingInt(e), text })
    else
        std.fmt.comptimePrint("[Errno {d}] Unknown error {d}", .{ @backingInt(e), @backingInt(e) });
}

/// The strerror text for `e`, or `"Unknown error N"` when `errnoText` does
/// not name it, matching glibc's `strerror` and Python's `os.strerror`.
pub fn strerror(e: linux.E) []const u8 {
    if (errnoText(e)) |text| return text;
    const S = struct {
        threadlocal var buf: [32]u8 = undefined;
    };
    return std.mem.print(&S.buf, "Unknown error {d}", .{@backingInt(e)}) catch "Unknown error";
}

/// Map a raw result. EINTR is returned as `null` so callers can retry.
fn map(rc: usize) Error!?usize {
    const e = linux.errno(rc);
    if (e == .SUCCESS) return rc;
    if (e == .INTR) return null;
    last_errno = e;
    return errorFor(e);
}

/// The error a failure errno maps to.
fn errorFor(e: linux.E) Error {
    return switch (e) {
        .NOENT => error.NotFound,
        .EXIST => error.Exists,
        .ACCES, .PERM => error.AccessDenied,
        .LOOP => error.SymLink,
        .NOTDIR => error.NotDir,
        .ISDIR => error.IsDir,
        .NOTEMPTY => error.NotEmpty,
        .NOSPC, .DQUOT => error.NoSpace,
        .BUSY, .TXTBSY => error.Busy,
        .XDEV => error.CrossDevice,
        .INVAL, .BADF => error.InvalidArgument,
        .NAMETOOLONG => error.NameTooLong,
        .MLINK => error.TooManyLinks,
        .ROFS => error.ReadOnly,
        .OPNOTSUPP, .NOSYS => error.Unsupported,
        .NODATA => error.NoData,
        .RANGE => error.Range,
        .CHILD => error.NoChild,
        .SRCH => error.NoProcess,
        else => error.Unexpected,
    };
}

/// The result of a raw system call: its value, `null` for EINTR (retry), or
/// the error.
pub fn result(rc: usize) Error!?usize {
    return map(rc);
}

/// Record `e` in `last_errno` and return the corresponding `Error`.
pub fn failErrno(e: linux.E) Error {
    last_errno = e;
    return errorFor(e);
}

/// Run `f` until it does not fail with EINTR.
pub inline fn call(comptime f: anytype, args: anytype) Error!usize {
    while (true) {
        if (try map(@call(.auto, f, args))) |rc| return rc;
    }
}

/// A NUL-terminated copy of `s` in `buf`. Paths with a NUL byte are refused.
pub fn z(buf: *[path_max:0]u8, s: []const u8) Error![:0]const u8 {
    if (s.len >= path_max) return error.NameTooLong;
    if (std.mem.findScalar(u8, s, 0) != null) return error.InvalidArgument;
    @memcpy(buf[0..s.len], s);
    buf[s.len] = 0;
    return buf[0..s.len :0];
}

/// openat(2) of `path` relative to `dir`, with `CLOEXEC` added to `flags`;
/// `mode` applies when `flags` creates the file. Returns the new
/// descriptor, which the caller closes. A path with a NUL byte is
/// `error.InvalidArgument`, one of `path_max` bytes or more
/// `error.NameTooLong`.
pub fn openat(dir: fd_t, path: []const u8, flags: O, mode: linux.mode_t) Error!fd_t {
    var buf: [path_max:0]u8 = undefined;
    var f = flags;
    f.CLOEXEC = true;
    const rc = try call(linux.openat, .{ dir, (try z(&buf, path)).ptr, f, mode });
    return @intCast(rc);
}

/// close(2). Linux releases `fd` even when this fails, including on EINTR,
/// so the caller must not close that number again. A deferred writeback
/// error (NFS, Lustre, GPFS: EIO, ENOSPC, EDQUOT) is stored in `last_errno`
/// and returned by `closeReport`. This function stays void so existing
/// callers keep compiling. It is not retried.
pub fn close(fd: fd_t) void {
    closeReport(fd) catch {};
}

/// close(2) that reports a writeback error. The descriptor is already released.
pub fn closeReport(fd: fd_t) Error!void {
    const e = linux.errno(linux.close(fd));
    if (e == .SUCCESS) return;
    last_errno = e;
    return errorFor(e);
}

/// Move an open descriptor out of the standard-stream slots 0, 1 and 2.
/// A descriptor already at 3 or above is returned unchanged; one in 0..2
/// is duplicated to 3 or above with `FD_CLOEXEC` set and closed at its
/// original slot. If the duplicate fails, the original is left open. If
/// closing the original reports a writeback error, the duplicate is closed
/// too and that error is returned: the low number is already released.
pub fn keepAboveStdio(fd: fd_t) Error!fd_t {
    if (fd >= 3) return fd;
    const moved = try call(linux.fcntl, .{ fd, linux.F.DUPFD_CLOEXEC, @as(usize, 3) });
    closeReport(fd) catch |err| {
        _ = linux.close(@intCast(moved));
        return err;
    };
    return @intCast(moved);
}

/// read(2) into `buf`: the number of bytes read, 0 at the end of the file.
pub fn read(fd: fd_t, buf: []u8) Error!usize {
    return call(linux.read, .{ fd, buf.ptr, buf.len });
}

/// Thread signal mask saved around a write. SIGPIPE is blocked on this
/// thread so a closed pipe returns EPIPE instead of killing the process.
/// The process-wide disposition is not changed.
pub const PipeSignal = struct {
    /// Mask to put back. Meaningful when `ignored` is true.
    old: linux.sigset_t,
    /// True when this thread blocked SIGPIPE and `restore` must undo that.
    ignored: bool,

    /// Restore this thread's mask. A SIGPIPE queued while it was blocked,
    /// and not already blocked before, is consumed first. Unblocking would
    /// deliver it under the process disposition.
    pub fn restore(self: PipeSignal) void {
        if (!self.ignored) return;
        var old = self.old;
        if (!linux.sigismember(&old, .PIPE)) dropPendingPipe();
        _ = linux.sigprocmask(linux.SIG.SETMASK, &old, null);
    }
};

fn dropPendingPipe() void {
    var one = linux.sigemptyset();
    linux.sigaddset(&one, .PIPE);
    var zero = std.mem.zeroes(linux.timespec);
    while (true) {
        const rc = linux.syscall4(
            .rt_sigtimedwait,
            @intFromPtr(&one),
            0,
            @intFromPtr(&zero),
            linux.NSIG / 8,
        );
        if (linux.errno(rc) == .INTR) continue;
        return;
    }
}

/// Block SIGPIPE on this thread and return the previous mask. When the
/// call fails, `ignored` is false and `restore` changes nothing.
pub fn ignorePipeSignal() PipeSignal {
    var block = linux.sigemptyset();
    linux.sigaddset(&block, .PIPE);
    var old = linux.sigemptyset();
    const ignored = linux.errno(linux.sigprocmask(linux.SIG.BLOCK, &block, &old)) == .SUCCESS;
    return .{ .old = old, .ignored = ignored };
}

/// write(2) until all of `bytes` is written, going on after a short write.
/// EINTR is retried. EAGAIN waits until the descriptor is writable, so a
/// nonblocking pipe cannot stop after a short write. A closed pipe still
/// returns EPIPE. A write that returns 0 is `error.NoSpace`.
pub fn writeAll(fd: fd_t, bytes: []const u8) Error!void {
    var off: usize = 0;
    while (off < bytes.len) {
        const rc = linux.write(fd, bytes[off..].ptr, bytes.len - off);
        if (linux.errno(rc) == .AGAIN) {
            try waitWritable(fd);
            continue;
        }
        const n = try map(rc) orelse continue;
        if (n == 0) return error.NoSpace;
        off += n;
    }
}

fn waitWritable(fd: fd_t) Error!void {
    var pfds = [1]linux.pollfd{.{
        .fd = fd,
        .events = linux.POLL.OUT,
        .revents = 0,
    }};
    while (true) {
        const rc = linux.poll(&pfds, 1, -1);
        if (linux.errno(rc) == .INTR) continue;
        _ = try map(rc);
        return;
    }
}

/// fchmod(2): set the permission bits of an open file to `mode`.
pub fn fchmod(fd: fd_t, mode: linux.mode_t) Error!void {
    _ = try call(linux.fchmod, .{ fd, mode });
}

/// fchown(2): set the owner and group of an open file. Changing the owner
/// needs privilege, and is `error.AccessDenied` without it.
pub fn fchown(fd: fd_t, uid: linux.uid_t, gid: linux.gid_t) Error!void {
    _ = try call(linux.fchown, .{ fd, uid, gid });
}

/// fsync(2): return once the file's data and metadata are on stable
/// storage. For a directory, that includes the names in it.
pub fn fsync(fd: fd_t) Error!void {
    _ = try call(linux.fsync, .{fd});
}

/// syncfs(2): flush every file and directory of the filesystem holding `fd`.
pub fn syncfs(fd: fd_t) Error!void {
    _ = try call(linux.syncfs, .{fd});
}

/// unlinkat(2) of `path` relative to `dir`. `flags` is 0 for a file and
/// `AT.REMOVEDIR` for an empty directory.
pub fn unlinkat(dir: fd_t, path: []const u8, flags: u32) Error!void {
    var buf: [path_max:0]u8 = undefined;
    _ = try call(linux.unlinkat, .{ dir, (try z(&buf, path)).ptr, flags });
}

/// renameat(2): rename `old_dir/old` to `new_dir/new`, replacing `new` in
/// one step when it exists. Both must be on one file system, or it is
/// `error.CrossDevice`.
pub fn renameat(old_dir: fd_t, old: []const u8, new_dir: fd_t, new: []const u8) Error!void {
    var a: [path_max:0]u8 = undefined;
    var b: [path_max:0]u8 = undefined;
    _ = try call(linux.renameat, .{ old_dir, (try z(&a, old)).ptr, new_dir, (try z(&b, new)).ptr });
}

/// The real user id of this process, getuid(2).
pub fn getuid() linux.uid_t {
    return linux.getuid();
}

/// The real group id of this process, getgid(2).
pub fn getgid() linux.gid_t {
    return linux.getgid();
}

/// The effective group id of this process, getegid(2).
pub fn getegid() linux.gid_t {
    return linux.getegid();
}

/// Supplementary group ids of this process, getgroups(2).
/// Returns the slice written into `out`, or `error.InvalidArgument` if `out`
/// is too small for the process's supplementary groups.
pub fn getgroups(out: []linux.gid_t) Error![]linux.gid_t {
    // size 0 asks for the count and does not write. Never form out[0..rc]
    // when that count is larger than out.
    const list: ?[*]linux.gid_t = if (out.len == 0) null else out.ptr;
    const rc = try call(linux.getgroups, .{ out.len, list });
    if (rc > out.len) return failErrno(.INVAL);
    return out[0..rc];
}

/// The number of supplementary groups of this process, getgroups(0, NULL).
pub fn getgroupsCount() Error!usize {
    return call(linux.getgroups, .{ @as(usize, 0), @as(?[*]linux.gid_t, null) });
}

test "describe prints the errno the kernel gave, as Python's OSError does" {
    _ = map(@bitCast(@as(isize, -@as(isize, @backingInt(linux.E.DQUOT))))) catch |err| {
        try std.testing.expectEqual(error.NoSpace, err);
        try std.testing.expectEqualStrings("[Errno 122] Disk quota exceeded", describe(err));
    };
    _ = map(@bitCast(@as(isize, -@as(isize, @backingInt(linux.E.PERM))))) catch |err| {
        try std.testing.expectEqualStrings("[Errno 1] Operation not permitted", describe(err));
    };
    _ = map(@bitCast(@as(isize, -@as(isize, @backingInt(linux.E.MFILE))))) catch |err| {
        try std.testing.expectEqual(error.Unexpected, err);
        try std.testing.expectEqualStrings("[Errno 24] Too many open files", describe(err));
    };
    // An error that the last errno does not map to gets its usual errno.
    try std.testing.expectEqualStrings("[Errno 2] No such file or directory", describe(error.NotFound));
    try std.testing.expectEqual(@as(?Error, null), asError(error.OutOfMemory));
    try std.testing.expectEqualStrings("[Errno 133] Memory page has hardware error", describeErrno(.HWPOISON));
    try std.testing.expectEqualStrings("[Errno 134] Unknown error 134", describeErrno(@fromBackingInt(@intCast(134))));
    try std.testing.expectEqualStrings("No such file or directory", strerror(.NOENT));
    try std.testing.expectEqualStrings("File name too long", strerror(.NAMETOOLONG));
}

test "strerror formats unnamed errno values instead of panicking" {
    var raw: u16 = 134;
    const unknown_134: linux.E = @fromBackingInt(raw);
    try std.testing.expectEqualStrings("Unknown error 134", strerror(unknown_134));
    raw = 999;
    const unknown_999: linux.E = @fromBackingInt(raw);
    try std.testing.expectEqualStrings("Unknown error 999", strerror(unknown_999));
}

test "errnoText names success, returns null for unknown errnos and sys wrappers surface expected errors" {
    try std.testing.expectEqualStrings("Success", errnoText(.SUCCESS).?);
    var raw: u16 = 134;
    try std.testing.expectEqual(@as(?[]const u8, null), errnoText(@fromBackingInt(raw)));
    raw = 999;
    try std.testing.expectEqual(@as(?[]const u8, null), errnoText(@fromBackingInt(raw)));
    try std.testing.expectEqualStrings("Operation not supported", errnoText(.OPNOTSUPP).?);

    var zb: [path_max:0]u8 = undefined;
    var too_long: [path_max]u8 = undefined;
    @memset(&too_long, 'a');
    try std.testing.expectError(error.NameTooLong, z(&zb, &too_long));
    try std.testing.expectError(error.InvalidArgument, z(&zb, "bad\x00path"));

    try std.testing.expectError(error.NotFound, openat(linux.AT.FDCWD, "/no/such/zig-common-path", .{}, 0));
    try std.testing.expectError(error.InvalidArgument, openat(linux.AT.FDCWD, "bad\x00path", .{}, 0));

    var rbuf: [16]u8 = undefined;
    try std.testing.expectError(error.InvalidArgument, read(-1, &rbuf));
    try std.testing.expectError(error.InvalidArgument, writeAll(-1, "x"));
    try std.testing.expectError(error.InvalidArgument, fchmod(-1, 0o600));
    try std.testing.expectError(error.InvalidArgument, fchown(-1, 0, 0));
    try std.testing.expectError(error.InvalidArgument, fsync(-1));
    try std.testing.expectError(error.NotFound, unlinkat(linux.AT.FDCWD, "/no/such/zig-common-path", 0));
    try std.testing.expectError(error.NotFound, renameat(linux.AT.FDCWD, "/no/such/zig-common-src", linux.AT.FDCWD, "/no/such/zig-common-dst"));

    if (openat(linux.AT.FDCWD, "/dev/full", .{ .ACCMODE = .WRONLY }, 0)) |full_fd| {
        defer close(full_fd);
        try std.testing.expectError(error.NoSpace, writeAll(full_fd, "x"));
    } else |_| {}
}

test "keepAboveStdio moves descriptors 0, 1 and 2 above 2 with close-on-exec" {
    const high_fd = try openat(linux.AT.FDCWD, "/dev/null", .{}, 0);
    defer close(high_fd);
    try std.testing.expect(high_fd >= 3);
    try std.testing.expectEqual(high_fd, try keepAboveStdio(high_fd));
    try std.testing.expectError(error.InvalidArgument, keepAboveStdio(-1));
    try std.testing.expectEqual(linux.E.BADF, last_errno);

    const pid: isize = @bitCast(linux.fork());
    if (pid == 0) {
        close(0);
        close(1);
        close(2);
        const a = openat(linux.AT.FDCWD, "/dev/null", .{}, 0) catch linux.exit_group(10);
        const b = openat(linux.AT.FDCWD, "/dev/null", .{}, 0) catch linux.exit_group(11);
        const c = openat(linux.AT.FDCWD, "/dev/null", .{}, 0) catch linux.exit_group(12);
        if (a != 0 or b != 1 or c != 2) linux.exit_group(13);

        for ([_]fd_t{ a, b, c }) |low| {
            const moved = keepAboveStdio(low) catch linux.exit_group(14);
            if (moved < 3) linux.exit_group(15);
            const flags = linux.fcntl(moved, linux.F.GETFD, 0);
            if (linux.errno(flags) != .SUCCESS or (flags & linux.FD_CLOEXEC) == 0) linux.exit_group(16);
            if (linux.errno(linux.fcntl(low, linux.F.GETFD, 0)) != .BADF) linux.exit_group(17);
            defer close(moved);
        }

        _ = keepAboveStdio(0) catch |err| {
            if (err != error.InvalidArgument or last_errno != .BADF) linux.exit_group(18);
            linux.exit_group(0);
        };
        linux.exit_group(19);
    }
    try std.testing.expect(pid > 0);
    var status: i32 = 0;
    _ = try call(linux.wait4, .{ @as(linux.pid_t, @intCast(pid)), &status, @as(u32, 0), @as(?*linux.rusage, null) });
    try std.testing.expectEqual(@as(i32, 0), status);
}

test "keepAboveStdio reports duplication failure when the descriptor table is full" {
    // A limit of 3 makes F_DUPFD with a minimum of 3 return EINVAL. The
    // soft limit stays above that, and the child fills every slot it
    // allows, so the failure is EMFILE. The limit is restored before
    // the child exits.
    const Child = struct {
        fn run() u8 {
            var saved: linux.rlimit = undefined;
            if (linux.errno(linux.getrlimit(.NOFILE, &saved)) != .SUCCESS) return 20;
            if (linux.errno(linux.fcntl(0, linux.F.GETFD, 0)) != .SUCCESS) {
                const fd = openat(linux.AT.FDCWD, "/dev/null", .{}, 0) catch return 21;
                if (fd != 0) {
                    if (linux.errno(linux.dup2(fd, 0)) != .SUCCESS) {
                        close(fd);
                        return 22;
                    }
                    close(fd);
                }
            }
            if (saved.max < 4) return 23;
            const cap = @min(saved.max, @as(linux.rlim_t, 8));
            const tightened: linux.rlimit = .{ .cur = cap, .max = saved.max };
            if (linux.errno(linux.setrlimit(.NOFILE, &tightened)) != .SUCCESS) return 24;
            defer _ = linux.setrlimit(.NOFILE, &saved);

            var extras: [16]fd_t = undefined;
            var n_extra: usize = 0;
            defer for (extras[0..n_extra]) |fd| close(fd);

            var hit = false;
            while (n_extra < extras.len) {
                const fd = openat(linux.AT.FDCWD, "/dev/null", .{}, 0) catch |err| {
                    if (err == error.Unexpected and last_errno == .MFILE) {
                        hit = true;
                        break;
                    }
                    return 25;
                };
                if (@as(linux.rlim_t, @intCast(fd)) >= cap) {
                    close(fd);
                    return 26;
                }
                extras[n_extra] = fd;
                n_extra += 1;
            }
            if (!hit) return 27;

            const low: fd_t = 0;
            if (keepAboveStdio(low)) |_| {
                return 28;
            } else |err| {
                // EMFILE is not its own error. The call reports it as
                // Unexpected, and last_errno keeps the kernel's value.
                if (err != error.Unexpected or last_errno != .MFILE) return 29;
                if (!std.mem.eql(u8, describe(err), "[Errno 24] Too many open files")) return 30;
            }
            // On error the original descriptor is left open.
            if (linux.errno(linux.fcntl(low, linux.F.GETFD, 0)) != .SUCCESS) return 31;

            if (linux.errno(linux.setrlimit(.NOFILE, &saved)) != .SUCCESS) return 32;
            var back: linux.rlimit = undefined;
            if (linux.errno(linux.getrlimit(.NOFILE, &back)) != .SUCCESS) return 33;
            if (back.cur != saved.cur or back.max != saved.max) return 34;
            return 0;
        }
    };

    const test_support = @import("test_support.zig");
    try test_support.expectChildPasses(Child.run);
}

test "getgroups does not slice past an empty buffer" {
    var none: [0]linux.gid_t = .{};
    const n = try getgroupsCount();
    if (n == 0) {
        const got = try getgroups(&none);
        try std.testing.expectEqual(@as(usize, 0), got.len);
        return;
    }
    try std.testing.expectError(error.InvalidArgument, getgroups(&none));
    var buf: [64]linux.gid_t = undefined;
    if (n > buf.len) return;
    const got = try getgroups(buf[0..n]);
    try std.testing.expectEqual(n, got.len);
    if (n > 1) try std.testing.expectError(error.InvalidArgument, getgroups(buf[0 .. n - 1]));
}

test "closeReport returns the errno and does not retry a bad descriptor" {
    try std.testing.expectError(error.InvalidArgument, closeReport(-1));
    try std.testing.expectEqual(linux.E.BADF, last_errno);
    close(-1);
    try std.testing.expectEqual(linux.E.BADF, last_errno);
}

test "ignorePipeSignal blocks SIGPIPE on this thread only" {
    var before: linux.Sigaction = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigaction(.PIPE, null, &before)));
    const saved = ignorePipeSignal();
    var during: linux.Sigaction = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigaction(.PIPE, null, &during)));
    saved.restore();
    var after: linux.Sigaction = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigaction(.PIPE, null, &after)));
    try std.testing.expectEqual(before.handler.handler, during.handler.handler);
    try std.testing.expectEqual(before.handler.handler, after.handler.handler);
}

test "writeAll finishes after EAGAIN on a nonblocking pipe" {
    var p: [2]fd_t = undefined;
    _ = try call(linux.pipe2, .{ &p, linux.O{ .CLOEXEC = true, .NONBLOCK = true } });
    defer close(p[0]);
    defer close(p[1]);
    var chunk: [4096]u8 = undefined;
    @memset(&chunk, 'a');
    while (true) {
        const rc = linux.write(p[1], &chunk, chunk.len);
        if (linux.errno(rc) == .AGAIN) break;
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    }
    const thr = try std.Thread.spawn(.{}, struct {
        fn drain(fd: fd_t) void {
            const ts: linux.timespec = .{ .sec = 0, .nsec = 20 * std.time.ns_per_ms };
            _ = linux.nanosleep(&ts, null);
            var buf: [4096]u8 = undefined;
            while (true) {
                const n = linux.read(fd, &buf, buf.len);
                if (linux.errno(n) != .SUCCESS or n == 0) break;
            }
        }
    }.drain, .{p[0]});
    try writeAll(p[1], "hello-after-eagain");
    thr.join();
}
