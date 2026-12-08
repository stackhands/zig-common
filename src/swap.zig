//! Crash-aware exchange of two sibling directories: `renameat2(RENAME_EXCHANGE)`,
//! or, where the filesystem refuses rename flags, three ordinary renames
//! through a hold name. A failure before a rename starts restores the original
//! names. Once a rename or an exchange has landed, a failed close or flush
//! keeps the new names and stops for intervention. `recoverInterrupted` repairs
//! a fallback that a crash stopped half way.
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

fn lstatKind(path: []const u8) []const u8 {
    const st = fsx.statAt(fsx.cwd, path, false) catch return "missing";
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
    const rc = linux.errno(linux.renameat2(left.fd, x.ptr, right.fd, y.ptr, .{ .EXCHANGE = true }));
    if (rc != .SUCCESS) {
        sys.close(left.fd);
        sys.close(right.fd);
        return rc;
    }
    return sealExchanged(left.fd, right.fd);
}

/// Real single-step rename using `RENAME_NOREPLACE` (falling back to `renameat`
/// where the kernel/filesystem refuses the flag).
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
    _ = sys.call(linux.renameat2, .{
        src.fd,
        oldp.ptr,
        dst.fd,
        newp.ptr,
        linux.RENAME{ .NOREPLACE = true },
    }) catch |err| switch (err) {
        error.InvalidArgument, error.Unsupported => {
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
    if (!std.mem.eql(u8, lstatKind(to), "missing"))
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
    const state = fallbackState(live, staged, hold);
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
    rename_n = 0;
    landed_stop = false;
    const live = fsx.absPath(a, live_in) catch return fail(a, why, error.Failed, "cannot resolve {s}", .{live_in});
    const staged = fsx.absPath(a, staged_in) catch return fail(a, why, error.Failed, "cannot resolve {s}", .{staged_in});
    try recoverInterrupted(a, live, staged, why);
    if (!std.mem.eql(u8, std.fs.path.dirname(live) orelse "", std.fs.path.dirname(staged) orelse ""))
        return fail(a, why, error.Refused, "the live and staged directories must be siblings", .{});
    for ([_][2][]const u8{ .{ "live", live }, .{ "staged", staged } }) |pair| {
        const k = lstatKind(pair[1]);
        if (!std.mem.eql(u8, k, "dir")) return fail(a, why, error.Refused, "{s} swap path is {s}, not a real directory: {s}", .{ pair[0], k, pair[1] });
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
            return .@"renameat2-exchange";
        }
        if (e != .INVAL and e != .NOSYS and e != .OPNOTSUPP)
            return fail(a, why, error.Failed, "{s}", .{exchangeFailure(a, e, live)});
        if (!allow_fallback)
            return fail(a, why, error.Failed, "{s}", .{exchangeFailure(a, e, live)});
    }
    if (!allow_fallback)
        return fail(a, why, error.Failed, "RENAME_EXCHANGE is required", .{});
    const hold = a.print("{s}" ++ fallback_hold_suffix, .{staged}) catch return error.Failed;
    if (!std.mem.eql(u8, lstatKind(hold), "missing")) try recoverInterrupted(a, live, staged, why);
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
        return .@"rename-fallback";
    }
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
