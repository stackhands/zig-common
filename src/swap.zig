//! Crash-aware exchange of two sibling directories: `renameat2(RENAME_EXCHANGE)`,
//! or, where the filesystem refuses rename flags, three ordinary renames
//! through a hold name. A failure before a rename starts restores the original
//! names. Once a rename or an exchange has landed, a failed close or flush
//! keeps the new names and stops for intervention. `recoverInterrupted` repairs
//! a fallback that a crash stopped half way.
//! A sibling `<staged>.swap-intent` and `staged/.swap-generation` make a
//! landed swap idempotent: a retry that finds the generation already at
//! `live` does not exchange again.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const fsx = @import("fsx.zig");
const atomic = @import("atomic.zig");
const pytext = @import("pytext.zig");
const relocate = @import("relocate.zig");
const Allocator = std.mem.Allocator;

/// The suffix of the hold name, `<staged>.fallback-old`, at which the
/// three-rename fallback keeps the live tree between its renames.
pub const fallback_hold_suffix = ".fallback-old";
const swap_generation_name = ".swap-generation";
const swap_intent_suffix = ".swap-intent";

/// How a swap was made: one `renameat2 RENAME_EXCHANGE`, or three renames.
pub const Method = enum { @"renameat2-exchange", @"rename-fallback" };

/// Why a swap stopped; set before an error is returned.
pub const Why = struct { msg: []const u8 = "" };

/// Refused: the two paths are not sibling real directories. Failed: the
/// exchange or a rename failed before it landed, and the names are as
/// they were. NeedsIntervention: a rename or an exchange landed and its
/// close or flush failed, or the names could not be recovered.
pub const Error = error{ Refused, NeedsIntervention, Failed };

/// An opened parent directory descriptor paired with its final component name.
pub const PinnedParent = struct {
    fd: sys.fd_t,
    name: []const u8,
};

/// Path-pinning callbacks allowing callers (such as `eb-staged-rebuild`) to
/// control which prefix components allow symlinks above a protected root.
/// The defaults refuse every symlink component from `/`.
pub const PinOps = struct {
    pin_parent: *const fn (path: []const u8) sys.Error!PinnedParent = defaultPinParent,
    open_pinned_dir: *const fn (path: []const u8) sys.Error!sys.fd_t = defaultOpenPinnedDir,
};

var active_pin_ops: PinOps = .{};
/// One parent descriptor for the whole swap, or -1 when each call pins itself.
var bound_parent: sys.fd_t = -1;
var swap_stamp: u32 = 0;
var noreplace_dev: u64 = 0;
var noreplace_known = false;
var noreplace_ok = false;

/// Configure the path-pinning policy used by `swapDirectories` and `recoverInterrupted`.
pub fn setPinOps(p: PinOps) void {
    active_pin_ops = p;
}

/// Reset path pinning to the strict no-symlink default.
pub fn resetPinOps() void {
    active_pin_ops = .{};
}

fn defaultOpenPinnedDir(path: []const u8) sys.Error!sys.fd_t {
    if (path.len == 0) return error.NotFound;
    if (std.mem.eql(u8, path, "/")) return fsx.openDir(fsx.cwd, "/", false);
    if (path[0] != '/') return error.NotDir;
    const root_fd = try fsx.openDir(fsx.cwd, "/", false);
    defer sys.close(root_fd);
    return relocate.openDirComponents(root_fd, path[1..]) catch |err| switch (err) {
        error.Outside => error.NotDir,
        else => |e| e,
    };
}

fn defaultPinParent(path: []const u8) sys.Error!PinnedParent {
    if (path.len < 2 or path[0] != '/') return error.NotDir;
    const trimmed = std.mem.trimEnd(u8, path, "/");
    if (trimmed.len < 2) return error.NotDir;
    const slash = std.mem.lastIndexOfScalar(u8, trimmed, '/') orelse return error.NotDir;
    const parent_path = if (slash == 0) "/" else trimmed[0..slash];
    const name = trimmed[slash + 1 ..];
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.NotDir;
    const fd = try defaultOpenPinnedDir(parent_path);
    return .{ .fd = fd, .name = name };
}

fn fail(a: Allocator, why: *Why, comptime kind: Error, comptime f: []const u8, args: anytype) Error {
    why.msg = a.print(f, args) catch "swap failed";
    return kind;
}

fn injectedText(a: Allocator, step: []const u8) []const u8 {
    return a.print("[Errno 5] injected failure at {s}", .{step}) catch "swap failed";
}

fn injected(a: Allocator, why: *Why, step: []const u8) Error {
    why.msg = injectedText(a, step);
    return error.Failed;
}

fn nextSwapStamp() u32 {
    swap_stamp += 1;
    return swap_stamp;
}

fn baseName(path: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, path, "/");
    if (trimmed.len == 0) return path;
    const slash = std.mem.lastIndexOfScalar(u8, trimmed, '/') orelse return trimmed;
    return trimmed[slash + 1 ..];
}

fn dupDir(fd: sys.fd_t) sys.Error!sys.fd_t {
    return sys.openat(fd, ".", .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
}

fn lstatKind(path: []const u8) []const u8 {
    if (bound_parent >= 0) return kindAt(bound_parent, baseName(path));
    const st = fsx.statAt(fsx.cwd, path, false) catch |err| {
        if (err == error.NotFound) return "missing";
        return "error";
    };
    if (st.isLink()) return "symlink";
    if (st.isDir()) return "dir";
    if (st.isReg()) return "file";
    return "other";
}

fn osErrorText(a: Allocator, err: anyerror, path: []const u8) []const u8 {
    return pytext.osError(a, err, path) catch "swap failed";
}

fn errnoPathText(a: Allocator, e: linux.E, path: []const u8) []const u8 {
    return pytext.osErrorErrno(a, e, path) catch "swap failed";
}

/// The calls a swap makes. Replaceable in a `replaceable` build (tests or
/// `-Dtest-ops`); constant real calls in any other build.
pub const Ops = struct {
    exchange: *const fn (first: [:0]const u8, second: [:0]const u8) linux.E = realExchange,
    rename: *const fn (from: []const u8, to: []const u8) sys.Error!void = realRename,
    sync_dir: *const fn (path: []const u8) sys.Error!void = fsyncPinned,
};

var test_ops: Ops = .{};
const real_ops: Ops = .{};
/// The calls in use: replaceable in a test build, real calls otherwise.
pub const ops = if (atomic.replaceable) &test_ops else &real_ops;

fn pinnedParent(path: []const u8) sys.Error!PinnedParent {
    if (bound_parent >= 0) {
        const fd = try dupDir(bound_parent);
        return .{ .fd = fd, .name = baseName(path) };
    }
    return active_pin_ops.pin_parent(path);
}

fn exchangePinErrno() linux.E {
    const e = sys.last_errno;
    if (e == .SUCCESS or e == .INVAL or e == .NOSYS or e == .OPNOTSUPP) return .NOTDIR;
    return e;
}

/// Landed-operation fault kinds for test builds.
pub const LandedFault = enum { none, exchange_fsync, exchange_close, rename_fsync, rename_close };
var landed_fault: LandedFault = .none;
var landed_fault_rename: usize = 0;
var rename_n: usize = 0;
var landed_needs_intervention: bool = false;
var landed_stop: bool = false;

pub fn landedStop() bool {
    return landed_stop;
}

pub fn clearLandedStop() void {
    landed_stop = false;
}

fn markLanded() void {
    landed_needs_intervention = true;
    landed_stop = true;
}

const HeldKind = enum { exchange, rename };
const Held = struct {
    left: sys.fd_t,
    right: sys.fd_t,
    kind: HeldKind,
    from: []const u8,
    to: []const u8,
};
var held: ?Held = null;

fn errnoToError(e: linux.E) sys.Error {
    const raw: usize = @bitCast(-@as(isize, @backingInt(e)));
    _ = sys.result(raw) catch |err| return err;
    return error.Unexpected;
}

fn landedFsyncFault() bool {
    if (comptime !atomic.replaceable) return false;
    switch (landed_fault) {
        .exchange_fsync => {
            landed_fault = .none;
            return true;
        },
        .rename_fsync => {
            if (landed_fault_rename != 0 and rename_n != landed_fault_rename) return false;
            landed_fault = .none;
            return true;
        },
        else => return false,
    }
}

fn landedCloseFault() bool {
    if (comptime !atomic.replaceable) return false;
    switch (landed_fault) {
        .exchange_close => {
            landed_fault = .none;
            return true;
        },
        .rename_close => {
            if (landed_fault_rename != 0 and rename_n != landed_fault_rename) return false;
            landed_fault = .none;
            return true;
        },
        else => return false,
    }
}

fn fsyncErrno(fd: sys.fd_t) linux.E {
    if (comptime atomic.replaceable) {
        if (landedFsyncFault()) {
            sys.last_errno = .IO;
            return .IO;
        }
    }
    sys.fsync(fd) catch return sys.last_errno;
    return .SUCCESS;
}

fn closeQuiet(fd: sys.fd_t) void {
    relocate.closeChecked(fd) catch {};
}

fn closeOne(fd: sys.fd_t) sys.Error!void {
    if (comptime atomic.replaceable) {
        if (landedCloseFault()) {
            sys.close(fd);
            return errnoToError(.IO);
        }
    }
    return relocate.closeChecked(fd);
}

fn closePair(left: sys.fd_t, right: sys.fd_t) sys.Error!void {
    const first = closeOne(left);
    const second = closeOne(right);
    first catch |err| return err;
    return second;
}

fn dropHeld() void {
    const h = held orelse return;
    held = null;
    closeQuiet(h.left);
    closeQuiet(h.right);
}

fn releaseHeld() sys.Error!void {
    const h = held orelse return;
    held = null;
    closeOne(h.left) catch |err| {
        closeQuiet(h.right);
        markLanded();
        return err;
    };
    closeOne(h.right) catch |err| {
        markLanded();
        return err;
    };
}

fn sealExchanged(left: sys.fd_t, right: sys.fd_t) linux.E {
    const e1 = fsyncErrno(left);
    const e2 = fsyncErrno(right);
    if (e1 != .SUCCESS or e2 != .SUCCESS) {
        const flush_err: linux.E = if (e1 != .SUCCESS) e1 else e2;
        closeQuiet(left);
        closeQuiet(right);
        markLanded();
        return flush_err;
    }
    held = .{ .left = left, .right = right, .kind = .exchange, .from = "", .to = "" };
    return .SUCCESS;
}

/// Real `renameat2(RENAME_EXCHANGE)` on pinned parent descriptors.
pub fn realExchange(first: [:0]const u8, second: [:0]const u8) linux.E {
    const left = pinnedParent(first) catch return exchangePinErrno();
    const right = pinnedParent(second) catch {
        sys.close(left.fd);
        return exchangePinErrno();
    };
    var za: [sys.path_max:0]u8 = undefined;
    var zb: [sys.path_max:0]u8 = undefined;
    const x = sys.z(&za, left.name) catch {
        sys.close(left.fd);
        sys.close(right.fd);
        return .NAMETOOLONG;
    };
    const y = sys.z(&zb, right.name) catch {
        sys.close(left.fd);
        sys.close(right.fd);
        return .NAMETOOLONG;
    };
    const same = parentsSame(left.fd, right.fd);
    if (same != .SUCCESS) {
        sys.close(left.fd);
        sys.close(right.fd);
        return same;
    }
    const left_dir = componentDirErrno(left.fd, left.name);
    if (left_dir != .SUCCESS) {
        sys.close(left.fd);
        sys.close(right.fd);
        return left_dir;
    }
    const right_dir = componentDirErrno(right.fd, right.name);
    if (right_dir != .SUCCESS) {
        sys.close(left.fd);
        sys.close(right.fd);
        return right_dir;
    }
    const rc = linux.errno(linux.renameat2(left.fd, x.ptr, right.fd, y.ptr, .{ .EXCHANGE = true }));
    if (rc != .SUCCESS) {
        sys.close(left.fd);
        sys.close(right.fd);
        return rc;
    }
    return sealExchanged(left.fd, right.fd);
}

/// Real single-step rename using `RENAME_NOREPLACE`. A plain `renameat` is
/// used only when a same-filesystem probe shows the flag is unsupported and
/// `fstatat` shows the destination is absent.
pub fn realRename(from: []const u8, to: []const u8) sys.Error!void {
    try releaseHeld();
    const src = try pinnedParent(from);
    const dst = pinnedParent(to) catch |err| {
        closeQuiet(src.fd);
        return err;
    };
    var za: [sys.path_max:0]u8 = undefined;
    var zb: [sys.path_max:0]u8 = undefined;
    const oldp = sys.z(&za, src.name) catch |err| {
        closeQuiet(src.fd);
        closeQuiet(dst.fd);
        return err;
    };
    const newp = sys.z(&zb, dst.name) catch |err| {
        closeQuiet(src.fd);
        closeQuiet(dst.fd);
        return err;
    };
    const same = parentsSame(src.fd, dst.fd);
    if (same != .SUCCESS) {
        closeQuiet(src.fd);
        closeQuiet(dst.fd);
        return errnoToError(same);
    }
    const src_dir = componentDirErrno(src.fd, src.name);
    if (src_dir != .SUCCESS) {
        closeQuiet(src.fd);
        closeQuiet(dst.fd);
        return errnoToError(src_dir);
    }
    _ = sys.call(linux.renameat2, .{
        src.fd,
        oldp.ptr,
        dst.fd,
        newp.ptr,
        linux.RENAME{ .NOREPLACE = true },
    }) catch |err| switch (err) {
        error.InvalidArgument, error.Unsupported => {
            const exists = nameExists(dst.fd, dst.name) catch |stat_err| {
                closeQuiet(src.fd);
                closeQuiet(dst.fd);
                return stat_err;
            };
            if (exists) {
                closeQuiet(src.fd);
                closeQuiet(dst.fd);
                return errnoToError(.EXIST);
            }
            const supported = noreplaceSupported(dst.fd) catch |probe_err| {
                closeQuiet(src.fd);
                closeQuiet(dst.fd);
                return probe_err;
            };
            if (supported) {
                closeQuiet(src.fd);
                closeQuiet(dst.fd);
                return err;
            }
            const raced = nameExists(dst.fd, dst.name) catch |stat_err| {
                closeQuiet(src.fd);
                closeQuiet(dst.fd);
                return stat_err;
            };
            if (raced) {
                closeQuiet(src.fd);
                closeQuiet(dst.fd);
                return errnoToError(.EXIST);
            }
            sys.renameat(src.fd, src.name, dst.fd, dst.name) catch |rename_err| {
                closeQuiet(src.fd);
                closeQuiet(dst.fd);
                return rename_err;
            };
        },
        else => {
            closeQuiet(src.fd);
            closeQuiet(dst.fd);
            return err;
        },
    };
    rename_n += 1;
    const e1 = fsyncErrno(src.fd);
    const e2 = fsyncErrno(dst.fd);
    if (e1 != .SUCCESS or e2 != .SUCCESS) {
        closeQuiet(src.fd);
        closeQuiet(dst.fd);
        markLanded();
        return errnoToError(if (e1 != .SUCCESS) e1 else e2);
    }
    held = .{ .left = src.fd, .right = dst.fd, .kind = .rename, .from = from, .to = to };
}

/// Flush the pinned parent descriptors held from the latest rename/exchange,
/// or pin `path` directly and flush it.
pub fn fsyncPinned(path: []const u8) sys.Error!void {
    const h = held orelse {
        if (bound_parent >= 0) {
            const fd = try dupDir(bound_parent);
            return relocate.fsyncCloseFd(fd);
        }
        const fd = try active_pin_ops.open_pinned_dir(path);
        return relocate.fsyncCloseFd(fd);
    };
    held = null;
    const e1 = fsyncErrno(h.left);
    const e2 = fsyncErrno(h.right);
    const close_err: ?sys.Error = if (closePair(h.left, h.right)) null else |err| err;
    if (e1 != .SUCCESS or e2 != .SUCCESS or close_err != null) markLanded();
    if (e1 != .SUCCESS) return errnoToError(e1);
    if (e2 != .SUCCESS) return errnoToError(e2);
    if (close_err) |err| return err;
}

fn renamePath(a: Allocator, from: []const u8, to: []const u8, why: *Why) Error!void {
    const kind = lstatKind(to);
    if (std.mem.eql(u8, kind, "error"))
        return fail(a, why, error.NeedsIntervention, "cannot inspect swap destination {s}", .{to});
    if (!std.mem.eql(u8, kind, "missing"))
        return fail(a, why, error.Failed, "refusing to replace an existing path: {s}", .{to});
    landed_needs_intervention = false;
    ops.rename(from, to) catch |err| {
        if (landed_needs_intervention) return fail(a, why, error.NeedsIntervention, "rename landed but its close or flush failed for {s}: {s}", .{ from, osErrorText(a, err, from) });
        return fail(a, why, error.Failed, "{s}", .{osErrorText(a, err, from)});
    };
}

fn syncParent(a: Allocator, live: []const u8, why: *Why) Error!void {
    const parent = std.fs.path.dirname(live) orelse "/";
    const sealed = held != null;
    if (held != null and ops.sync_dir != fsyncPinned) dropHeld();
    landed_needs_intervention = false;
    ops.sync_dir(parent) catch |err| {
        if (landed_needs_intervention or sealed) {
            landed_stop = true;
            if (landed_needs_intervention) return fail(a, why, error.NeedsIntervention, "swap landed but its close or flush failed for {s}: {s}", .{ live, osErrorText(a, err, parent) });
            return fail(a, why, error.NeedsIntervention, "{s}", .{osErrorText(a, err, parent)});
        }
        return fail(a, why, error.Failed, "{s}", .{osErrorText(a, err, parent)});
    };
}

const Fallback = enum { none, aside, swapped };

fn fallbackState(live: []const u8, staged: []const u8, hold: []const u8) Fallback {
    const lk = lstatKind(live);
    const sk = lstatKind(staged);
    const hk = lstatKind(hold);
    if (!std.mem.eql(u8, hk, "dir")) return .none;
    if (std.mem.eql(u8, lk, "missing") and std.mem.eql(u8, sk, "dir")) return .aside;
    if (std.mem.eql(u8, lk, "dir") and std.mem.eql(u8, sk, "missing")) return .swapped;
    return .none;
}

fn restoreFallback(a: Allocator, live: []const u8, staged: []const u8, hold: []const u8, why: *Why) Error!void {
    const hk = lstatKind(hold);
    if (std.mem.eql(u8, hk, "missing")) return;
    switch (fallbackState(live, staged, hold)) {
        .aside => try renamePath(a, hold, live, why),
        .swapped => {
            try renamePath(a, live, staged, why);
            try renamePath(a, hold, live, why);
        },
        .none => {
            if (!std.mem.eql(u8, hk, "dir")) return fail(a, why, error.NeedsIntervention, "fallback recovery path is not a directory: {s}", .{hold});
            return fail(a, why, error.NeedsIntervention, "cannot recover interrupted fallback swap: live={s}, staged={s}, hold={s}", .{ lstatKind(live), lstatKind(staged), hk });
        },
    }
    try syncParent(a, live, why);
}

/// Restore an interrupted three-rename fallback swap, if any.
pub fn recoverInterrupted(a: Allocator, live_in: []const u8, staged_in: []const u8, why: *Why) Error!void {
    defer dropHeld();
    const live = fsx.absPath(a, live_in) catch return fail(a, why, error.Failed, "cannot resolve {s}", .{live_in});
    const staged = fsx.absPath(a, staged_in) catch return fail(a, why, error.Failed, "cannot resolve {s}", .{staged_in});
    const hold = a.print("{s}" ++ fallback_hold_suffix, .{staged}) catch return error.Failed;
    const bound_here = bound_parent < 0;
    if (bound_here) {
        bindSiblingParent(live, staged) catch |err|
            return fail(a, why, error.NeedsIntervention, "cannot pin the swap parent of {s}: {s}", .{ live, osErrorText(a, err, live) });
    }
    defer if (bound_here) unbindParent();
    if (statKindError(live) or statKindError(staged) or statKindError(hold))
        return fail(a, why, error.NeedsIntervention, "cannot inspect swap paths for {s}", .{live});
    const state = fallbackState(live, staged, hold);
    if (state == .none and std.mem.eql(u8, lstatKind(hold), "dir"))
        return fail(a, why, error.NeedsIntervention, "cannot recover interrupted fallback swap: live={s}, staged={s}, hold={s}", .{ lstatKind(live), lstatKind(staged), lstatKind(hold) });
    if (state == .none and std.mem.eql(u8, lstatKind(live), "dir") and std.mem.eql(u8, lstatKind(staged), "dir")) return;
    try restoreFallback(a, live, staged, hold, why);
    if (state == .none) return;
    if (!std.mem.eql(u8, lstatKind(hold), "missing")) return fail(a, why, error.NeedsIntervention, "fallback recovery left its hold path behind: {s}", .{hold});
}

fn exchange(first: []const u8, second: []const u8) linux.E {
    var za: [sys.path_max:0]u8 = undefined;
    var zb: [sys.path_max:0]u8 = undefined;
    const x = sys.z(&za, first) catch return .NAMETOOLONG;
    const y = sys.z(&zb, second) catch return .NAMETOOLONG;
    landed_needs_intervention = false;
    return ops.exchange(x, y);
}

fn strerror(e: linux.E) []const u8 {
    return sys.errnoText(e) orelse @tagName(e);
}

fn exchangeFailure(a: Allocator, e: linux.E, live: []const u8) []const u8 {
    const base = a.print("[Errno {d}] renameat2(RENAME_EXCHANGE): {s}", .{ @backingInt(e), strerror(e) }) catch "swap failed";
    if (e != .NOSPC and e != .ROFS and e != .DQUOT) return base;
    const described = errnoPathText(a, e, live);
    const close = std.mem.indexOf(u8, described, "] ") orelse return base;
    return a.print(
        "{s}] renameat2(RENAME_EXCHANGE): {s}",
        .{ described[0..close], described[close + 2 ..] },
    ) catch base;
}

fn statKindError(path: []const u8) bool {
    return std.mem.eql(u8, lstatKind(path), "error");
}

fn unbindParent() void {
    if (bound_parent >= 0) sys.close(bound_parent);
    bound_parent = -1;
}

fn bindSiblingParent(live: []const u8, staged: []const u8) sys.Error!void {
    if (bound_parent >= 0) return;
    const left = try active_pin_ops.pin_parent(live);
    const right = active_pin_ops.pin_parent(staged) catch |err| {
        sys.close(left.fd);
        return err;
    };
    const ls = fsx.fstat(left.fd) catch |err| {
        sys.close(left.fd);
        sys.close(right.fd);
        return err;
    };
    const rs = fsx.fstat(right.fd) catch |err| {
        sys.close(left.fd);
        sys.close(right.fd);
        return err;
    };
    sys.close(right.fd);
    if (ls.dev != rs.dev or ls.ino != rs.ino) {
        sys.close(left.fd);
        return error.NotDir;
    }
    bound_parent = left.fd;
}

fn kindAt(parent: sys.fd_t, name: []const u8) []const u8 {
    const flags: u32 = linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT | linux.AT.STATX_DONT_SYNC;
    const st = fsx.statAtFlags(parent, name, flags, fsx.type_statx_mask) catch |err| {
        if (err == error.NotFound) return "missing";
        return "error";
    };
    if (st.isLink()) return "symlink";
    if (st.isDir()) return "dir";
    if (st.isReg()) return "file";
    return "other";
}

fn parentsSame(left: sys.fd_t, right: sys.fd_t) linux.E {
    const ls = fsx.fstat(left) catch return .IO;
    const rs = fsx.fstat(right) catch return .IO;
    if (ls.dev != rs.dev or ls.ino != rs.ino) return .XDEV;
    return .SUCCESS;
}

fn componentDirErrno(parent: sys.fd_t, name: []const u8) linux.E {
    const flags: u32 = linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT | linux.AT.STATX_DONT_SYNC;
    const st = fsx.statAtFlags(parent, name, flags, fsx.type_statx_mask) catch |err| {
        if (err == error.NotFound) return .NOENT;
        return .IO;
    };
    if (st.isLink() or !st.isDir()) return .NOTDIR;
    return .SUCCESS;
}

fn nameExists(parent: sys.fd_t, name: []const u8) sys.Error!bool {
    const flags: u32 = linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT | linux.AT.STATX_DONT_SYNC;
    _ = fsx.statAtFlags(parent, name, flags, fsx.type_statx_mask) catch |err| {
        if (err == error.NotFound) return false;
        return err;
    };
    return true;
}

fn fillRandom(buf: []u8) bool {
    return if (sys.call(linux.getrandom, .{ buf.ptr, buf.len, @as(u32, 0) })) |_| true else |_| false;
}

fn hexEncode(dst: []u8, src: []const u8) void {
    const digits = "0123456789abcdef";
    for (src, 0..) |byte, i| {
        dst[i * 2] = digits[byte >> 4];
        dst[i * 2 + 1] = digits[byte & 0xf];
    }
}

fn methodTag(method: Method) []const u8 {
    return switch (method) {
        .@"renameat2-exchange" => "exchange",
        .@"rename-fallback" => "fallback",
    };
}

fn writeNamedAtomic(a: Allocator, parent: sys.fd_t, name: []const u8, body: []const u8, why: *Why) Error!void {
    const tmp = std.fmt.allocPrint(a, ".{s}.{d}.{d}.tmp", .{ name, linux.getpid(), nextSwapStamp() }) catch return error.Failed;
    defer a.free(tmp);
    const fd = sys.openat(parent, tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true }, 0o600) catch |err|
        return fail(a, why, error.Failed, "cannot create {s}: {s}", .{ name, osErrorText(a, err, name) });
    var open = true;
    var renamed = false;
    errdefer if (open) sys.close(fd);
    errdefer if (!renamed) sys.unlinkat(parent, tmp, 0) catch {};
    sys.writeAll(fd, body) catch |err| return fail(a, why, error.Failed, "cannot write {s}: {s}", .{ name, osErrorText(a, err, name) });
    sys.fsync(fd) catch |err| return fail(a, why, error.Failed, "cannot flush {s}: {s}", .{ name, osErrorText(a, err, name) });
    open = false;
    sys.close(fd);
    sys.renameat(parent, tmp, parent, name) catch |err| return fail(a, why, error.Failed, "cannot publish {s}: {s}", .{ name, osErrorText(a, err, name) });
    renamed = true;
    sys.fsync(parent) catch |err| return fail(a, why, error.NeedsIntervention, "cannot flush the directory of {s}: {s}", .{ name, osErrorText(a, err, name) });
}

fn writeGeneration(a: Allocator, staged: []const u8, nonce: []const u8, why: *Why) Error!void {
    const pin = pinnedParent(staged) catch |err|
        return fail(a, why, error.Failed, "cannot pin {s}: {s}", .{ staged, osErrorText(a, err, staged) });
    defer sys.close(pin.fd);
    const dirfd = sys.openat(pin.fd, pin.name, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0) catch |err|
        return fail(a, why, error.Failed, "cannot open {s}: {s}", .{ staged, osErrorText(a, err, staged) });
    defer sys.close(dirfd);
    const info = fsx.fstat(dirfd) catch |err|
        return fail(a, why, error.Failed, "cannot stat {s}: {s}", .{ staged, osErrorText(a, err, staged) });
    if (info.isLink() or !info.isDir()) return fail(a, why, error.Refused, "staged swap path is not a real directory: {s}", .{staged});
    const mode = info.perm();
    var changed = mode & 0o200 == 0;
    if (changed) sys.fchmod(dirfd, @intCast(mode | 0o200)) catch |err|
        return fail(a, why, error.Failed, "cannot make {s} writable for its swap generation: {s}", .{ staged, osErrorText(a, err, staged) });
    defer if (changed) sys.fchmod(dirfd, @intCast(mode)) catch {};
    var body: [33]u8 = undefined;
    @memcpy(body[0..32], nonce);
    body[32] = '\n';
    try writeNamedAtomic(a, dirfd, swap_generation_name, &body, why);
    if (changed) {
        sys.fchmod(dirfd, @intCast(mode)) catch |err|
            return fail(a, why, error.Failed, "cannot restore the mode of {s}: {s}", .{ staged, osErrorText(a, err, staged) });
        changed = false;
    }
    sys.fsync(dirfd) catch |err|
        return fail(a, why, error.Failed, "cannot flush {s}: {s}", .{ staged, osErrorText(a, err, staged) });
}

fn storeIntent(a: Allocator, staged: []const u8, method: Method, nonce: []const u8, why: *Why) Error!void {
    const path = std.fmt.allocPrint(a, "{s}" ++ swap_intent_suffix, .{staged}) catch return error.Failed;
    defer a.free(path);
    const pin = pinnedParent(path) catch |err|
        return fail(a, why, error.Failed, "cannot pin swap intent {s}: {s}", .{ path, osErrorText(a, err, path) });
    defer sys.close(pin.fd);
    const body = std.fmt.allocPrint(a, "{s}\n{s}\n", .{ methodTag(method), nonce }) catch return error.Failed;
    defer a.free(body);
    try writeNamedAtomic(a, pin.fd, pin.name, body, why);
}

fn armIntent(a: Allocator, staged: []const u8, method: Method, why: *Why) Error![]u8 {
    var raw: [16]u8 = undefined;
    if (!fillRandom(&raw)) return fail(a, why, error.Failed, "cannot draw a swap generation for {s}", .{staged});
    var hex: [32]u8 = undefined;
    hexEncode(&hex, &raw);
    const nonce = a.dupe(u8, hex[0..]) catch return error.Failed;
    errdefer a.free(nonce);
    try writeGeneration(a, staged, nonce, why);
    try storeIntent(a, staged, method, nonce, why);
    return nonce;
}

const Intent = struct { method: Method, nonce: []u8 };

fn loadIntent(a: Allocator, staged: []const u8, why: *Why) Error!?Intent {
    const path = std.fmt.allocPrint(a, "{s}" ++ swap_intent_suffix, .{staged}) catch return error.Failed;
    defer a.free(path);
    const pin = pinnedParent(path) catch |err|
        return fail(a, why, error.NeedsIntervention, "cannot pin swap intent {s}: {s}", .{ path, osErrorText(a, err, path) });
    defer sys.close(pin.fd);
    const fd = sys.openat(pin.fd, pin.name, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, 0) catch |err| switch (err) {
        error.NotFound => return null,
        else => return fail(a, why, error.NeedsIntervention, "cannot read swap intent {s}: {s}", .{ path, osErrorText(a, err, path) }),
    };
    defer sys.close(fd);
    const st = fsx.fstat(fd) catch |err|
        return fail(a, why, error.NeedsIntervention, "cannot stat swap intent {s}: {s}", .{ path, osErrorText(a, err, path) });
    if (st.isLink() or !st.isReg()) return fail(a, why, error.NeedsIntervention, "swap intent is not a regular file: {s}", .{path});
    const text = fsx.readAll(a, fd, 256) catch |err|
        return fail(a, why, error.NeedsIntervention, "cannot read swap intent {s}: {s}", .{ path, osErrorText(a, err, path) });
    defer a.free(text);
    const trimmed = std.mem.trim(u8, text, " \r\n");
    var lines = std.mem.splitScalar(u8, trimmed, '\n');
    const method_text = std.mem.trim(u8, lines.next() orelse "", " \r");
    const nonce_text = std.mem.trim(u8, lines.next() orelse "", " \r");
    if (nonce_text.len != 32) return fail(a, why, error.NeedsIntervention, "unreadable swap intent for {s}", .{staged});
    const method: Method = if (std.mem.eql(u8, method_text, "exchange"))
        .@"renameat2-exchange"
    else if (std.mem.eql(u8, method_text, "fallback"))
        .@"rename-fallback"
    else
        return fail(a, why, error.NeedsIntervention, "unreadable swap intent for {s}", .{staged});
    const nonce = a.dupe(u8, nonce_text) catch return error.Failed;
    return .{ .method = method, .nonce = nonce };
}

fn readGeneration(a: Allocator, dir_path: []const u8, why: *Why) Error!?[]u8 {
    const pin = pinnedParent(dir_path) catch |err|
        return fail(a, why, error.NeedsIntervention, "cannot pin {s}: {s}", .{ dir_path, osErrorText(a, err, dir_path) });
    defer sys.close(pin.fd);
    const dirfd = sys.openat(pin.fd, pin.name, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0) catch |err| switch (err) {
        error.NotFound => return null,
        else => return fail(a, why, error.NeedsIntervention, "cannot open {s}: {s}", .{ dir_path, osErrorText(a, err, dir_path) }),
    };
    defer sys.close(dirfd);
    const fd = sys.openat(dirfd, swap_generation_name, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, 0) catch |err| switch (err) {
        error.NotFound => return null,
        else => return fail(a, why, error.NeedsIntervention, "cannot read the swap generation in {s}: {s}", .{ dir_path, osErrorText(a, err, dir_path) }),
    };
    defer sys.close(fd);
    const st = fsx.fstat(fd) catch |err|
        return fail(a, why, error.NeedsIntervention, "cannot stat the swap generation in {s}: {s}", .{ dir_path, osErrorText(a, err, dir_path) });
    if (st.isLink() or !st.isReg()) return fail(a, why, error.NeedsIntervention, "swap generation is not a regular file in {s}", .{dir_path});
    return fsx.readAll(a, fd, 128) catch |err|
        return fail(a, why, error.NeedsIntervention, "cannot read the swap generation in {s}: {s}", .{ dir_path, osErrorText(a, err, dir_path) });
}

fn generationMatches(a: Allocator, dir_path: []const u8, nonce: []const u8, why: *Why) Error!bool {
    const text = (try readGeneration(a, dir_path, why)) orelse return false;
    defer a.free(text);
    return std.mem.eql(u8, std.mem.trim(u8, text, " \r\n"), nonce);
}

fn unlinkIntent(a: Allocator, staged: []const u8, why: *Why) Error!void {
    const path = std.fmt.allocPrint(a, "{s}" ++ swap_intent_suffix, .{staged}) catch return error.Failed;
    defer a.free(path);
    const pin = pinnedParent(path) catch |err|
        return fail(a, why, error.NeedsIntervention, "cannot pin swap intent {s}: {s}", .{ path, osErrorText(a, err, path) });
    defer sys.close(pin.fd);
    sys.unlinkat(pin.fd, pin.name, 0) catch |err| switch (err) {
        error.NotFound => {},
        else => return fail(a, why, error.NeedsIntervention, "cannot clear swap intent {s}: {s}", .{ path, osErrorText(a, err, path) }),
    };
    sys.fsync(pin.fd) catch |err|
        return fail(a, why, error.NeedsIntervention, "cannot flush swap intent {s}: {s}", .{ path, osErrorText(a, err, path) });
}

fn probeNoreplace(parent: sys.fd_t) sys.Error!bool {
    const stamp = nextSwapStamp();
    var na: [80]u8 = undefined;
    var nb: [80]u8 = undefined;
    const name_a = std.fmt.bufPrint(&na, ".swap-probe-a-{d}-{d}", .{ linux.getpid(), stamp }) catch return error.Unexpected;
    const name_b = std.fmt.bufPrint(&nb, ".swap-probe-b-{d}-{d}", .{ linux.getpid(), stamp }) catch return error.Unexpected;
    const fd = try sys.openat(parent, name_a, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true }, 0o600);
    sys.close(fd);
    var za: [sys.path_max:0]u8 = undefined;
    var zb: [sys.path_max:0]u8 = undefined;
    const za_s = sys.z(&za, name_a) catch {
        _ = sys.unlinkat(parent, name_a, 0) catch {};
        return error.Unexpected;
    };
    const zb_s = sys.z(&zb, name_b) catch {
        _ = sys.unlinkat(parent, name_a, 0) catch {};
        return error.Unexpected;
    };
    const rc = linux.errno(linux.renameat2(parent, za_s.ptr, parent, zb_s.ptr, .{ .NOREPLACE = true }));
    const supported = switch (rc) {
        .SUCCESS => true,
        .INVAL, .NOSYS, .OPNOTSUPP => false,
        else => {
            _ = sys.unlinkat(parent, name_a, 0) catch {};
            return errnoToError(rc);
        },
    };
    if (supported) {
        _ = sys.unlinkat(parent, name_b, 0) catch {};
    } else {
        _ = sys.unlinkat(parent, name_a, 0) catch {};
    }
    return supported;
}

fn noreplaceSupported(parent: sys.fd_t) sys.Error!bool {
    const st = try fsx.fstat(parent);
    if (noreplace_known and noreplace_dev == st.dev) return noreplace_ok;
    const ok = try probeNoreplace(parent);
    noreplace_dev = st.dev;
    noreplace_known = true;
    noreplace_ok = ok;
    return ok;
}

/// Exchange two sibling real directories `live_in` and `staged_in`.
/// Afterwards `staged_in` holds the retired live tree.
pub fn swapDirectories(
    a: Allocator,
    live_in: []const u8,
    staged_in: []const u8,
    allow_exchange: bool,
    allow_fallback: bool,
    faults: atomic.Faults,
    step_prefix: []const u8,
    why: *Why,
) Error!Method {
    defer dropHeld();
    defer unbindParent();
    rename_n = 0;
    landed_stop = false;
    const live = fsx.absPath(a, live_in) catch return fail(a, why, error.Failed, "cannot resolve {s}", .{live_in});
    const staged = fsx.absPath(a, staged_in) catch return fail(a, why, error.Failed, "cannot resolve {s}", .{staged_in});
    if (!std.mem.eql(u8, std.fs.path.dirname(live) orelse "", std.fs.path.dirname(staged) orelse ""))
        return fail(a, why, error.Refused, "the live and staged directories must be siblings", .{});
    bindSiblingParent(live, staged) catch |err|
        return fail(a, why, error.NeedsIntervention, "cannot pin the swap parent of {s}: {s}", .{ live, osErrorText(a, err, live) });
    for ([_][2][]const u8{ .{ "live", live }, .{ "staged", staged } }) |pair| {
        const k = lstatKind(pair[1]);
        if (std.mem.eql(u8, k, "error")) return fail(a, why, error.NeedsIntervention, "cannot inspect {s} swap path: {s}", .{ pair[0], pair[1] });
        if (!std.mem.eql(u8, k, "dir")) return fail(a, why, error.Refused, "{s} swap path is {s}, not a real directory: {s}", .{ pair[0], k, pair[1] });
    }
    const hold = a.print("{s}" ++ fallback_hold_suffix, .{staged}) catch return error.Failed;
    if (statKindError(hold)) return fail(a, why, error.NeedsIntervention, "cannot inspect fallback hold {s}", .{hold});
    const existing = try loadIntent(a, staged, why);
    var empty_nonce: [0]u8 = .{};
    var nonce: []u8 = if (existing) |intent| intent.nonce else &empty_nonce;
    defer if (nonce.len > 0) a.free(nonce);
    try recoverInterrupted(a, live, staged, why);
    const hold_kind = lstatKind(hold);
    if (std.mem.eql(u8, hold_kind, "error") or std.mem.eql(u8, hold_kind, "dir"))
        return fail(a, why, error.NeedsIntervention, "refusing to swap while fallback hold exists: {s}", .{hold});
    if (existing) |intent| {
        const live_has = try generationMatches(a, live, nonce, why);
        const staged_has = try generationMatches(a, staged, nonce, why);
        if (live_has and staged_has) return fail(a, why, error.NeedsIntervention, "both swap trees carry the generation for {s}", .{live});
        if (live_has) {
            if (!std.mem.eql(u8, lstatKind(staged), "dir")) return fail(a, why, error.NeedsIntervention, "landed swap left a non-directory at {s}", .{staged});
            try syncParent(a, live, why);
            try unlinkIntent(a, staged, why);
            return intent.method;
        }
        if (!staged_has) return fail(a, why, error.NeedsIntervention, "swap generation does not match the staged tree {s}", .{staged});
    } else {
        if (!allow_exchange and !allow_fallback)
            return fail(a, why, error.Failed, "RENAME_EXCHANGE is required", .{});
        const planned: Method = if (allow_exchange) .@"renameat2-exchange" else .@"rename-fallback";
        nonce = try armIntent(a, staged, planned, why);
    }
    if (allow_exchange) {
        const before = a.print("{s}.exchange.before", .{step_prefix}) catch step_prefix;
        if (faults.fails(before)) return injected(a, why, before);
        const e = exchange(live, staged);
        if (landed_needs_intervention) {
            const text = a.print("[Errno {d}] renameat2(RENAME_EXCHANGE): {s}", .{ @backingInt(e), strerror(e) }) catch "swap failed";
            return fail(a, why, error.NeedsIntervention, "RENAME_EXCHANGE landed but its close or flush failed for {s}: {s}", .{ live, text });
        }
        if (e == .SUCCESS) {
            const after = a.print("{s}.exchange.after", .{step_prefix}) catch step_prefix;
            const sealed = held != null;
            const synced = if (faults.fails(after)) blk: {
                dropHeld();
                break :blk injected(a, why, after);
            } else syncParent(a, live, why);
            synced catch |err| {
                if (sealed or err == error.NeedsIntervention) {
                    landed_stop = true;
                    if (err == error.NeedsIntervention) return err;
                    return fail(a, why, error.NeedsIntervention, "{s}", .{why.msg});
                }
                return err;
            };
            try unlinkIntent(a, staged, why);
            return .@"renameat2-exchange";
        }
        if (e != .INVAL and e != .NOSYS and e != .OPNOTSUPP)
            return fail(a, why, error.Failed, "{s}", .{exchangeFailure(a, e, live)});
        if (!allow_fallback)
            return fail(a, why, error.Failed, "{s}", .{exchangeFailure(a, e, live)});
    }
    if (!allow_fallback)
        return fail(a, why, error.Failed, "RENAME_EXCHANGE is required", .{});
    try storeIntent(a, staged, .@"rename-fallback", nonce, why);
    if (!std.mem.eql(u8, lstatKind(hold), "missing")) try recoverInterrupted(a, live, staged, why);
    if (!std.mem.eql(u8, lstatKind(hold), "missing"))
        return fail(a, why, error.NeedsIntervention, "refusing to fall back while fallback hold exists: {s}", .{hold});
    fallback: {
        const live_to_hold = a.print("{s}.fallback.live-to-hold", .{step_prefix}) catch step_prefix;
        if (faults.fails(live_to_hold)) {
            why.msg = injectedText(a, live_to_hold);
            break :fallback;
        }
        renamePath(a, live, hold, why) catch |err| {
            if (err == error.NeedsIntervention) return err;
            break :fallback;
        };
        const staged_to_live = a.print("{s}.fallback.staged-to-live", .{step_prefix}) catch step_prefix;
        if (faults.fails(staged_to_live)) {
            why.msg = injectedText(a, staged_to_live);
            break :fallback;
        }
        renamePath(a, staged, live, why) catch |err| {
            if (err == error.NeedsIntervention) return err;
            break :fallback;
        };
        const hold_to_staged = a.print("{s}.fallback.hold-to-staged", .{step_prefix}) catch step_prefix;
        if (faults.fails(hold_to_staged)) {
            why.msg = injectedText(a, hold_to_staged);
            break :fallback;
        }
        renamePath(a, hold, staged, why) catch |err| {
            if (err == error.NeedsIntervention) return err;
            break :fallback;
        };
        try syncParent(a, live, why);
        try unlinkIntent(a, staged, why);
        return .@"rename-fallback";
    }
    if (statKindError(live) or statKindError(staged) or statKindError(hold))
        return fail(a, why, error.NeedsIntervention, "cannot inspect swap paths after a failed fallback for {s}", .{live});
    if (std.mem.eql(u8, lstatKind(hold), "dir"))
        return fail(a, why, error.NeedsIntervention, "cannot recover interrupted fallback swap: live={s}, staged={s}, hold={s}", .{ lstatKind(live), lstatKind(staged), lstatKind(hold) });
    if (std.mem.eql(u8, lstatKind(live), "dir") and std.mem.eql(u8, lstatKind(staged), "dir"))
        return error.Failed;
    const first = why.msg;
    var inner: Why = .{};
    restoreFallback(a, live, staged, hold, &inner) catch
        return fail(a, why, error.NeedsIntervention, "fallback swap failed and could not restore {s}: {s}", .{ live, inner.msg });
    why.msg = first;
    return error.Failed;
}

/// Arm a landed-operation fault in a `replaceable` build.
pub fn armLandedFault(fault: LandedFault, nth_rename: usize) void {
    landed_fault = fault;
    landed_fault_rename = nth_rename;
    rename_n = 0;
    landed_needs_intervention = false;
    landed_stop = false;
    dropHeld();
    if (comptime atomic.replaceable) ops.* = .{};
}

/// Fail the fsync of the Nth landed rename (1-based) in a `replaceable` build.
pub fn armLandedRenameFlush(nth: usize) void {
    armLandedFault(.rename_fsync, nth);
}

/// Clear any armed landed fault and drop held descriptors.
pub fn disarmLandedFault() void {
    armLandedFault(.none, 0);
}

test "swapDirectories exchanges sibling directories with both exchange and fallback" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const base = try a.print("{s}/.zig-cache/zig-common-swap-{d}", .{ cwd, linux.getpid() });
    defer fsx.deleteTree(a, fsx.cwd, base) catch {};
    const live = try a.print("{s}/live", .{base});
    const staged = try a.print("{s}/.live.new", .{base});
    try atomic.makedirs(try a.print("{s}/L", .{live}));
    try atomic.makedirs(try a.print("{s}/S", .{staged}));
    var why: Why = .{};
    for ([_]bool{ true, false }) |allow| {
        _ = try swapDirectories(a, live, staged, allow, true, .{}, "swap", &why);
        try std.testing.expectEqualStrings("dir", lstatKind(try a.print("{s}/S", .{live})));
        _ = try swapDirectories(a, live, staged, allow, true, .{}, "swap", &why);
        try std.testing.expectEqualStrings("dir", lstatKind(try a.print("{s}/L", .{live})));
    }
    try std.testing.expectError(error.Refused, swapDirectories(a, live, base, true, true, .{}, "swap", &why));
}

test "a landed swap is not exchanged again and a fallback hold blocks the swap" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const base = try a.print("{s}/.zig-cache/zig-common-swap-landed-{d}", .{ cwd, linux.getpid() });
    defer fsx.deleteTree(a, fsx.cwd, base) catch {};
    const live = try a.print("{s}/live", .{base});
    const staged = try a.print("{s}/staged", .{base});
    try atomic.makedirs(try a.print("{s}/L", .{live}));
    try atomic.makedirs(try a.print("{s}/S", .{staged}));
    var why: Why = .{};
    const nonce = "0123456789abcdef0123456789abcdef";
    try writeGeneration(a, live, nonce, &why);
    try storeIntent(a, staged, .@"renameat2-exchange", nonce, &why);
    try std.testing.expectEqual(Method.@"renameat2-exchange", try swapDirectories(a, live, staged, true, true, .{}, "swap", &why));
    try std.testing.expectEqualStrings("dir", lstatKind(try a.print("{s}/L", .{live})));
    try std.testing.expectEqualStrings("dir", lstatKind(try a.print("{s}/S", .{staged})));
    try std.testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, try a.print("{s}.swap-intent", .{staged}), false));

    const hold = try a.print("{s}.fallback-old", .{staged});
    try atomic.makedirs(hold);
    try std.testing.expectError(error.NeedsIntervention, swapDirectories(a, live, staged, true, true, .{}, "swap", &why));
    try std.testing.expectEqualStrings("dir", lstatKind(try a.print("{s}/L", .{live})));
    try std.testing.expectEqualStrings("dir", lstatKind(hold));
}
