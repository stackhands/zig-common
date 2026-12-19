//! A directory tree opened once, then used only through that descriptor.
//! The lexical path is kept for messages and for child processes. After
//! `open` returns, a syscall on the tree names one component under a
//! descriptor that was opened from the root.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const sys = @import("sys.zig");
const fsx = @import("fsx.zig");
const atomic = @import("atomic.zig");

const Allocator = std.mem.Allocator;

/// A file descriptor, as `sys.fd_t`.
pub const fd_t = sys.fd_t;

/// Device and inode. A descriptor and a directory entry are the same file
/// when both fields match.
pub const Id = struct {
    dev: u64,
    ino: u64,

    /// True when the device and the inode are the same.
    pub fn eql(a: Id, b: Id) bool {
        return a.dev == b.dev and a.ino == b.ino;
    }
};

/// Device and inode of `st`.
pub fn idOf(st: fsx.Stat) Id {
    return .{ .dev = st.dev, .ino = st.ino };
}

/// What a directory entry is, immediately before a rename.
pub const Slot = union(enum) {
    absent,
    present: Id,

    /// True when both are absent, or both name the same file.
    pub fn eql(a: Slot, b: Slot) bool {
        if (a == .absent and b == .absent) return true;
        if (a == .present and b == .present) return a.present.eql(b.present);
        return false;
    }
};

/// `Changed` means a name moved before the call finished. `Torn` means
/// a rename returned and the inodes were not the ones recorded.
/// Other errors are `atomic.Error`.
pub const Error = error{ Changed, Torn } || atomic.Error;

const replaceable = builtin.is_test or @import("zig_common_options").test_ops;

/// What a test build makes `openat2` return. `eacces` and `eio` are not
/// fallbacks. A release build has no hook.
pub const Openat2Hook = enum { real, enosys, einval, eopnotsupp, eperm, eacces, eio };

threadlocal var openat2_hook: if (replaceable) Openat2Hook else void = if (replaceable) .real else {};

/// Set what a test build makes `openat2` return. A release build ignores `hook`.
pub fn setOpenat2Hook(hook: Openat2Hook) void {
    if (comptime !replaceable) return;
    openat2_hook = hook;
}

fn forcedHook() Openat2Hook {
    if (comptime !replaceable) return .real;
    return openat2_hook;
}

/// What a test build makes `renameat2` return. `InvalidArgument` is `EINVAL`
/// and `EBADF`. A release build has no hook.
pub const RenameHook = enum { real, einval, enosys, eopnotsupp, ebadf };

threadlocal var rename_hook: if (replaceable) RenameHook else void = if (replaceable) .real else {};

const NameHook = *const fn (fd_t, []const u8) void;
threadlocal var before_commit_hook: if (replaceable) ?NameHook else void = if (replaceable) null else {};
threadlocal var planted_buf: [255]u8 = undefined;
threadlocal var planted_len: usize = 0;
threadlocal var after_exchange_hook: if (replaceable) ?NameHook else void = if (replaceable) null else {};
threadlocal var after_noreplace_hook: if (replaceable) ?NameHook else void = if (replaceable) null else {};

const FstatHook = *const fn (fd_t) sys.Error!void;
threadlocal var fstat_hook: if (replaceable) ?FstatHook else void = if (replaceable) null else {};

/// Set what a test build makes `renameat2` return. A release build ignores `hook`.
pub fn setRenameHook(hook: RenameHook) void {
    if (comptime !replaceable) return;
    rename_hook = hook;
}

/// A test runs this after the destination slot is rechecked and before the
/// kind check that decides whether `commitRename` may run.
pub fn setBeforeCommit(hook: ?NameHook) void {
    if (comptime !replaceable) return;
    before_commit_hook = hook;
}

/// A test runs this after `RENAME_EXCHANGE` returns and before the inode
/// check. A release build has no hook.
pub fn setAfterExchange(hook: ?NameHook) void {
    if (comptime !replaceable) return;
    after_exchange_hook = hook;
}

/// A test runs this after `RENAME_NOREPLACE` returns and before the inode
/// check, in `commitRename` and in noreplace undo. A release build has no hook.
pub fn setAfterNoreplace(hook: ?NameHook) void {
    if (comptime !replaceable) return;
    after_noreplace_hook = hook;
}

/// A test runs this instead of `fstat` on a directory `open` has just
/// walked into. A release build has no hook.
pub fn setFstatHook(hook: ?FstatHook) void {
    if (comptime !replaceable) return;
    fstat_hook = hook;
}

fn forcedRename() RenameHook {
    if (comptime !replaceable) return .real;
    return rename_hook;
}

const resolve_flags: u64 = 0x02 | 0x04 | 0x08;

const OpenHow = extern struct {
    flags: u64,
    mode: u64,
    resolve: u64,
};

/// Options for `open`. `create` makes missing directories on the way.
pub const OpenOptions = struct {
    /// Create missing directories on the way to the root. A symlink is
    /// still refused, and a file where a directory is required is `Exists`
    /// or `NotDir`.
    create: bool = false,
};

/// One trusted root. `lexical` is the absolute path recorded at `open`.
pub const Root = struct {
    a: Allocator,
    fd: fd_t,
    id: Id,
    lexical: []u8,
    /// Inodes of the directories above this root, root of the filesystem
    /// first, this root not included. The filesystem root's own list is
    /// empty. Recorded when the directory is opened.
    ancestors: []Id,

    /// Close the descriptor and free the path and the ancestor list.
    pub fn deinit(self: *Root) void {
        sys.close(self.fd);
        self.a.free(self.lexical);
        self.a.free(self.ancestors);
        self.* = undefined;
    }
};

fn changed(a: Allocator, why: *atomic.Why, path: []const u8) Error {
    why.msg = a.print("{s} changed before it was replaced", .{path}) catch return error.OutOfMemory;
    return error.Changed;
}

fn notePath(a: Allocator, note: *[]u8, path: []const u8) void {
    if (note.len != 0) a.free(note.*);
    note.* = a.dupe(u8, path) catch "";
}

fn onlySlashes(path: []const u8) bool {
    if (path.len == 0) return false;
    for (path) |c| if (c != '/') return false;
    return true;
}

fn oneComponent(name: []const u8) sys.Error!void {
    if (name.len == 0) return error.InvalidArgument;
    if (name.len > 255) return error.NameTooLong;
    if (std.mem.indexOfScalar(u8, name, 0) != null) return error.InvalidArgument;
    if (std.mem.indexOfScalar(u8, name, '/') != null) return error.InvalidArgument;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.InvalidArgument;
}

fn dupFd(fd: fd_t) sys.Error!fd_t {
    // A new open file description. `F_DUPFD` would share the directory
    // offset, and `DirIter.init` would rewind the caller's descriptor.
    return sys.openat(fd, ".", .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
}

fn openSlash() sys.Error!fd_t {
    return sys.openat(linux.AT.FDCWD, "/", .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
}

fn errnoOf(rc: usize) linux.E {
    return linux.errno(rc);
}

fn rawErrno(e: linux.E) usize {
    return @bitCast(-@as(isize, @intCast(@backingInt(e))));
}

fn openat2Once(parent: fd_t, name: [:0]const u8) usize {
    const how = OpenHow{
        .flags = @as(u32, @bitCast(linux.O{
            .DIRECTORY = true,
            .CLOEXEC = true,
            .NOFOLLOW = true,
        })),
        .mode = 0,
        .resolve = resolve_flags,
    };
    const hook = forcedHook();
    if (hook != .real) {
        return switch (hook) {
            .real => unreachable,
            .enosys => rawErrno(.NOSYS),
            .einval => rawErrno(.INVAL),
            .eopnotsupp => rawErrno(.OPNOTSUPP),
            .eperm => rawErrno(.PERM),
            .eacces => rawErrno(.ACCES),
            .eio => rawErrno(.IO),
        };
    }
    // `syscall_arg_t` is `u32` on i386. A `u64` fd does not type-check there.
    const fd_arg: linux.syscall_arg_t = @as(u32, @bitCast(parent));
    return linux.syscall4(
        .openat2,
        fd_arg,
        @intFromPtr(name.ptr),
        @intFromPtr(&how),
        @sizeOf(OpenHow),
    );
}

const Leaf = union(enum) { fd: fd_t, fallback, err: sys.Error };

fn openat2Dir(parent: fd_t, name: []const u8) Error!Leaf {
    var buf: [sys.path_max:0]u8 = undefined;
    const zname = try sys.z(&buf, name);
    while (true) {
        const rc = openat2Once(parent, zname);
        const e = errnoOf(rc);
        if (e == .INTR) continue;
        if (e == .SUCCESS) return .{ .fd = @intCast(rc) };
        switch (e) {
            .NOSYS, .INVAL, .OPNOTSUPP, .PERM => return .fallback,
            else => {
                sys.last_errno = e;
                if (try sys.result(rc)) |_| unreachable;
                return .fallback;
            },
        }
    }
}

fn verifyChild(parent: fd_t, name: []const u8, fd: fd_t) Error!fd_t {
    errdefer sys.close(fd);
    const opened = try fsx.fstat(fd);
    if (!opened.isDir()) return error.NotDir;
    const named = try fsx.statAt(parent, name, false);
    if (named.isLink()) return error.SymLink;
    if (!named.isDir()) return error.NotDir;
    if (opened.dev != named.dev or opened.ino != named.ino) return error.Changed;
    return fd;
}

fn openChecked(parent: fd_t, name: []const u8) Error!fd_t {
    const fd = try sys.openat(parent, name, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
    return verifyChild(parent, name, fd);
}

fn mkdirOne(parent: fd_t, name: []const u8) Error!void {
    var buf: [sys.path_max:0]u8 = undefined;
    _ = sys.call(linux.mkdirat, .{ parent, (try sys.z(&buf, name)).ptr, @as(linux.mode_t, 0o755) }) catch |err| switch (err) {
        error.Exists => {
            const st = try fsx.statAt(parent, name, false);
            if (st.isLink()) return error.SymLink;
            if (!st.isDir()) return error.Exists;
            return;
        },
        else => return err,
    };
}

fn openChild(parent: fd_t, name: []const u8, create: bool) Error!fd_t {
    if (fsx.statAt(parent, name, false)) |st| {
        if (st.isLink()) return error.SymLink;
        if (!st.isDir()) return error.NotDir;
    } else |err| switch (err) {
        error.NotFound => {
            if (!create) return error.NotFound;
            try mkdirOne(parent, name);
        },
        else => return err,
    }
    if (create) {
        // A name that appeared as a symlink after the stat is refused by
        // O_NOFOLLOW, and verifyChild refuses an inode that no longer matches.
    }
    return openLeaf(parent, name);
}

fn openLeaf(parent: fd_t, name: []const u8) Error!fd_t {
    switch (try openat2Dir(parent, name)) {
        .fd => |fd| return verifyChild(parent, name, fd),
        .fallback => return openChecked(parent, name),
        .err => |err| return err,
    }
}

/// Open `path` as a root. `note` receives the component path when the open
/// fails on a symlink or another named component, and is empty otherwise.
/// The caller frees `note` when it is not empty.
pub fn open(a: Allocator, path: []const u8, opts: OpenOptions, note: *[]u8) Error!Root {
    var lexical = fsx.absPath(a, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |e| return e,
    };
    errdefer a.free(lexical);
    if (lexical.len == 0 or lexical[0] != '/' or lexical.len >= sys.path_max) return error.NameTooLong;
    // normPath keeps a pair of leading slashes, so "//" and "//tmp/.." stay
    // "//". A path of only slashes is the filesystem root, as "/" is.
    if (onlySlashes(lexical) and lexical.len != 1) {
        const one = try a.dupe(u8, "/");
        a.free(lexical);
        lexical = one;
    }
    var dir = try openSlash();
    errdefer sys.close(dir);
    if (lexical.len == 1) {
        return .{
            .a = a,
            .fd = dir,
            .id = idOf(try fsx.fstat(dir)),
            .lexical = lexical,
            .ancestors = try a.alloc(Id, 0),
        };
    }
    var ancestors: std.ArrayList(Id) = .empty;
    errdefer ancestors.deinit(a);
    ancestors.append(a, idOf(try fsx.fstat(dir))) catch |err| return err;
    var i: usize = 0;
    while (i < lexical.len and lexical[i] == '/') i += 1;
    while (i < lexical.len) {
        const start = i;
        while (i < lexical.len and lexical[i] != '/') i += 1;
        const name = lexical[start..i];
        while (i < lexical.len and lexical[i] == '/') i += 1;
        const last = i >= lexical.len;
        oneComponent(name) catch |err| {
            notePath(a, note, lexical[0 .. start + name.len]);
            return err;
        };
        const next = openChild(dir, name, opts.create) catch |err| {
            notePath(a, note, lexical[0 .. start + name.len]);
            return err;
        };
        if (comptime replaceable) if (fstat_hook) |hook| hook(next) catch |err| {
            // `errdefer` still closes `dir`, the parent. Close `next`
            // here and do not arm a second close: once `dir = next`,
            // that `errdefer` owns it, and another would close it twice.
            sys.close(next);
            return err;
        };
        const id = idOf(fsx.fstat(next) catch |err| {
            sys.close(next);
            return err;
        });
        sys.close(dir);
        dir = next;
        if (last) {
            return .{
                .a = a,
                .fd = dir,
                .id = id,
                .lexical = lexical,
                .ancestors = try ancestors.toOwnedSlice(a),
            };
        }
        ancestors.append(a, id) catch |err| return err;
    }
    return error.InvalidArgument;
}

/// The entry `dir/name`, or `absent` when the name is not there. A symlink
/// is `present` with the link's own inode. The name is one component.
pub fn slotAt(dir: fd_t, name: []const u8) Error!Slot {
    try oneComponent(name);
    const st = fsx.statAt(dir, name, false) catch |err| switch (err) {
        error.NotFound => return .absent,
        else => return err,
    };
    return .{ .present = idOf(st) };
}

/// Stat `dir/name` without following a symlink. The name is one component.
pub fn statAt(dir: fd_t, name: []const u8) Error!fsx.Stat {
    try oneComponent(name);
    return fsx.statAt(dir, name, false);
}

/// Compare `dir/name` with `want`. `Changed` leaves the name alone.
pub fn requireSlot(dir: fd_t, name: []const u8, want: Slot) Error!void {
    if (!(try slotAt(dir, name)).eql(want)) return error.Changed;
}

/// `fsync` the directory descriptor.
pub fn fsyncDir(dir: fd_t) sys.Error!void {
    try sys.fsync(dir);
}

/// Set the mode of the directory or file `dir/name`. `fchmodat2` with
/// `AT_SYMLINK_NOFOLLOW` does not open the inode, so a fifo does not block
/// and mode 0200 or 000 still changes. `ENOSYS`, or `EINVAL` from a kernel
/// that rejects the flag, opens `O_PATH|O_NOFOLLOW`, rejects a symlink, then
/// opens `O_NOFOLLOW|O_NONBLOCK` for read and, on `EACCES`, for write. That
/// descriptor is `fchmod`'d only when its device and inode match the
/// `O_PATH` descriptor. `fchmod` through `/proc/self/fd` is not used.
pub fn fchmodAt(dir: fd_t, name: []const u8, mode: u32) Error!void {
    try oneComponent(name);
    var zb: [sys.path_max:0]u8 = undefined;
    if (sys.call(linux.fchmodat2, .{
        dir,
        (try sys.z(&zb, name)).ptr,
        @as(linux.mode_t, @intCast(mode)),
        linux.AT.SYMLINK_NOFOLLOW,
    })) |_| {
        return;
    } else |err| switch (err) {
        error.Unsupported => switch (sys.last_errno) {
            .NOSYS => return fchmodAtOpen(dir, name, mode),
            .OPNOTSUPP => {
                const st = statAt(dir, name) catch return err;
                if (st.isLink()) return error.SymLink;
                return err;
            },
            else => return err,
        },
        error.InvalidArgument => {
            if (sys.last_errno == .INVAL) return fchmodAtOpen(dir, name, mode);
            return err;
        },
        else => return err,
    }
}

fn fchmodAtOpen(dir: fd_t, name: []const u8, mode: u32) Error!void {
    const path_fd = sys.openat(dir, name, .{ .PATH = true, .NOFOLLOW = true }, 0) catch |err| switch (err) {
        error.SymLink => return error.SymLink,
        else => return err,
    };
    defer sys.close(path_fd);
    const ident = try fsx.fstat(path_fd);
    if (ident.isLink()) return error.SymLink;
    const fd = try openChmod(dir, name);
    defer sys.close(fd);
    const got = try fsx.fstat(fd);
    if (!(idOf(ident).eql(idOf(got)))) return error.Changed;
    try sys.fchmod(fd, @intCast(mode));
}

fn openChmod(dir: fd_t, name: []const u8) sys.Error!fd_t {
    if (sys.openat(dir, name, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true }, 0)) |fd| {
        return fd;
    } else |err| switch (err) {
        error.AccessDenied => {
            if (sys.last_errno != .ACCES) return err;
            return sys.openat(dir, name, .{ .ACCMODE = .WRONLY, .NOFOLLOW = true, .NONBLOCK = true }, 0);
        },
        else => return err,
    }
}

/// The target of the symlink `dir/name`. The caller frees the result.
pub fn readLink(a: Allocator, dir: fd_t, name: []const u8) Error![]u8 {
    try oneComponent(name);
    var buf: [sys.path_max]u8 = undefined;
    var zb: [sys.path_max:0]u8 = undefined;
    const n = try sys.call(linux.readlinkat, .{ dir, (try sys.z(&zb, name)).ptr, &buf, buf.len });
    if (n >= buf.len) return error.NameTooLong;
    return a.dupe(u8, buf[0..n]);
}

/// Create the symlink `dir/name` pointing at `target`.
pub fn symlinkAt(dir: fd_t, target: []const u8, name: []const u8) Error!void {
    try oneComponent(name);
    if (target.len >= sys.path_max) return error.NameTooLong;
    var zt: [sys.path_max:0]u8 = undefined;
    var zn: [sys.path_max:0]u8 = undefined;
    _ = try sys.call(linux.symlinkat, .{ (try sys.z(&zt, target)).ptr, dir, (try sys.z(&zn, name)).ptr });
}

/// Create the directory `dir/name`. The name is one component.
pub fn mkdirAt(dir: fd_t, name: []const u8) Error!void {
    try oneComponent(name);
    try mkdirOne(dir, name);
}

/// Remove `dir/name` when its slot is still `want`. `directory` passes `AT_REMOVEDIR`.
pub fn unlinkAt(dir: fd_t, name: []const u8, want: Slot, directory: bool) Error!void {
    try requireSlot(dir, name, want);
    const flags: u32 = if (directory) linux.AT.REMOVEDIR else 0;
    try sys.unlinkat(dir, name, flags);
}

const Parent = struct {
    dir: fd_t,
    /// Points into the relative path passed to `parentOf`.
    name: []const u8,
};

/// The parent descriptor of `rel` and its final component. Intermediate
/// directories are created when `create` is set. `rel` must outlive `name`.
pub fn parentOf(root: *Root, rel: []const u8, create: bool) Error!Parent {
    var fd = try dupFd(root.fd);
    errdefer sys.close(fd);
    var rest = rel;
    while (rest.len > 0 and rest[0] == '/') rest = rest[1..];
    if (rest.len == 0) return error.InvalidArgument;
    while (true) {
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse {
            try oneComponent(rest);
            return .{ .dir = fd, .name = rest };
        };
        const comp = rest[0..slash];
        try oneComponent(comp);
        var next_rel = rest[slash + 1 ..];
        while (next_rel.len > 0 and next_rel[0] == '/') next_rel = next_rel[1..];
        if (next_rel.len == 0) return .{ .dir = fd, .name = comp };
        const next = try openChild(fd, comp, create);
        sys.close(fd);
        fd = next;
        rest = next_rel;
    }
}

fn renameFlag(src_dir: fd_t, src_name: []const u8, dst_dir: fd_t, dst_name: []const u8, flags: linux.RENAME) sys.Error!void {
    const hook = forcedRename();
    if (hook != .real) {
        const e: linux.E = switch (hook) {
            .real => unreachable,
            .einval => .INVAL,
            .enosys => .NOSYS,
            .eopnotsupp => .OPNOTSUPP,
            .ebadf => .BADF,
        };
        sys.last_errno = e;
        return switch (e) {
            .INVAL, .BADF => error.InvalidArgument,
            else => error.Unsupported,
        };
    }
    var za: [sys.path_max:0]u8 = undefined;
    var zb: [sys.path_max:0]u8 = undefined;
    _ = try sys.call(linux.renameat2, .{
        src_dir,
        (try sys.z(&za, src_name)).ptr,
        dst_dir,
        (try sys.z(&zb, dst_name)).ptr,
        flags,
    });
}

/// `noreplace` requires an absent destination. `exchange` swaps two names that exist.
pub const How = enum { noreplace, exchange };

/// A rename that has landed. The directory descriptors are duplicates and
/// belong to the log.
pub const Landed = struct {
    src_dir: fd_t,
    src_name: []u8,
    dst_dir: fd_t,
    dst_name: []u8,
    moved: Id,
    src_after: Slot,
    how: How,
};

/// Landed renames, undone last first.
pub const Log = struct {
    a: Allocator,
    items: std.ArrayList(Landed) = .empty,

    /// An empty log. `a` frees the recorded names.
    pub fn init(a: Allocator) Log {
        return .{ .a = a };
    }

    /// Free recorded names and close their directory descriptors.
    pub fn deinit(self: *Log) void {
        for (self.items.items) |item| destroy(self.a, item);
        self.items.deinit(self.a);
    }

    /// Put landed renames back, last first. A name whose inode is not the
    /// recorded one is left in place and this returns `Changed`. A noreplace
    /// or exchange whose syscall landed a different inode returns `Torn`
    /// and is left on the log.
    pub fn undo(self: *Log) Error!void {
        while (self.items.items.len > 0) {
            const item = self.items.items[self.items.items.len - 1];
            try undoOne(item);
            destroy(self.a, self.items.pop().?);
        }
    }
};

fn destroy(a: Allocator, item: Landed) void {
    sys.close(item.src_dir);
    sys.close(item.dst_dir);
    a.free(item.src_name);
    a.free(item.dst_name);
}

fn undoOne(item: Landed) Error!void {
    const at_dst = try slotAt(item.dst_dir, item.dst_name);
    switch (at_dst) {
        .present => |id| if (!id.eql(item.moved)) return error.Changed,
        .absent => return error.Changed,
    }
    const at_src = try slotAt(item.src_dir, item.src_name);
    if (!at_src.eql(item.src_after)) return error.Changed;
    switch (item.how) {
        .noreplace => {
            try renameFlag(item.dst_dir, item.dst_name, item.src_dir, item.src_name, .{ .NOREPLACE = true });
            if (comptime replaceable) if (after_noreplace_hook) |hook| hook(item.src_dir, item.src_name);
            // Success only means `src` was absent. The inode that moved has
            // to be the one recorded, or a retry would have nothing to undo.
            const back = try slotAt(item.src_dir, item.src_name);
            switch (back) {
                .present => |id| if (!id.eql(item.moved)) return error.Torn,
                .absent => return error.Torn,
            }
            const restored = try slotAt(item.dst_dir, item.dst_name);
            if (!restored.eql(item.src_after)) return error.Torn;
        },
        .exchange => {
            try renameFlag(item.dst_dir, item.dst_name, item.src_dir, item.src_name, .{ .EXCHANGE = true });
            if (comptime replaceable) if (after_exchange_hook) |hook| hook(item.dst_dir, item.dst_name);
            const back = try slotAt(item.src_dir, item.src_name);
            switch (back) {
                .present => |id| if (!id.eql(item.moved)) return error.Torn,
                .absent => return error.Torn,
            }
            const restored = try slotAt(item.dst_dir, item.dst_name);
            if (!restored.eql(item.src_after)) return error.Torn;
        },
    }
}

const Pending = struct {
    src_dir: fd_t,
    src_name: []u8,
    dst_dir: fd_t,
    dst_name: []u8,
};

/// Descriptors, name copies and one free log slot, taken before `renameat2`.
/// `null` when the caller is not recording. A failure here is before the
/// rename, so `Log.undo` has nothing it cannot reverse.
fn reserveRename(a: Allocator, log: ?*Log, src_dir: fd_t, src_name: []const u8, dst_dir: fd_t, dst_name: []const u8) Error!?Pending {
    const rec = log orelse return null;
    const src = try dupFd(src_dir);
    errdefer sys.close(src);
    const dst = try dupFd(dst_dir);
    errdefer sys.close(dst);
    const src_copy = try a.dupe(u8, src_name);
    errdefer a.free(src_copy);
    const dst_copy = try a.dupe(u8, dst_name);
    errdefer a.free(dst_copy);
    try rec.items.ensureUnusedCapacity(a, 1);
    return .{
        .src_dir = src,
        .src_name = src_copy,
        .dst_dir = dst,
        .dst_name = dst_copy,
    };
}

fn releaseRename(a: Allocator, pending: Pending) void {
    sys.close(pending.src_dir);
    sys.close(pending.dst_dir);
    a.free(pending.src_name);
    a.free(pending.dst_name);
}

fn landRename(log: *Log, pending: Pending, moved: Id, src_after: Slot, how: How) void {
    log.items.appendAssumeCapacity(.{
        .src_dir = pending.src_dir,
        .src_name = pending.src_name,
        .dst_dir = pending.dst_dir,
        .dst_name = pending.dst_name,
        .moved = moved,
        .src_after = src_after,
        .how = how,
    });
}

/// Rename one component onto another. The source inode and the destination
/// slot are compared immediately before the syscall. `log` records a rename
/// that landed. The descriptors, names and log slot are reserved before
/// `renameat2`; the record is appended with no further allocation once the
/// rename has landed, and released when the rename fails.
pub fn commitRename(
    a: Allocator,
    src_dir: fd_t,
    src_name: []const u8,
    src_id: Id,
    dst_dir: fd_t,
    dst_name: []const u8,
    dst_slot: Slot,
    how: How,
    log: ?*Log,
) Error!void {
    try oneComponent(src_name);
    try oneComponent(dst_name);
    const src_now = try slotAt(src_dir, src_name);
    switch (src_now) {
        .present => |id| if (!id.eql(src_id)) return error.Changed,
        .absent => return error.Changed,
    }
    const dst_now = try slotAt(dst_dir, dst_name);
    if (!dst_now.eql(dst_slot)) return error.Changed;
    // An error after the record is appended drops it again. Allocation
    // cannot fail in that window: the slot was reserved above the syscall.
    var logged = false;
    errdefer if (logged) destroy(a, log.?.items.pop().?);
    switch (how) {
        .noreplace => {
            if (dst_slot != .absent) return error.InvalidArgument;
            var hold = try reserveRename(a, log, src_dir, src_name, dst_dir, dst_name);
            errdefer if (hold) |held| releaseRename(a, held);
            renameFlag(src_dir, src_name, dst_dir, dst_name, .{ .NOREPLACE = true }) catch |err| switch (err) {
                error.Exists => return error.Changed,
                // A recheck and then `renameat` still races, and
                // `InvalidArgument` is also `EBADF`. `nfs_rename` returns
                // `EINVAL` for every flag. Fail closed: do not plain-rename.
                error.InvalidArgument, error.Unsupported => {
                    // `slotAt` overwrites `last_errno`. Keep the rename's
                    // errno so a caller can tell `EINVAL` from `ENOSYS`.
                    const saved = sys.last_errno;
                    defer sys.last_errno = saved;
                    const src_again = try slotAt(src_dir, src_name);
                    switch (src_again) {
                        .present => |id| if (!id.eql(src_id)) return error.Changed,
                        .absent => return error.Changed,
                    }
                    const again = try slotAt(dst_dir, dst_name);
                    if (again != .absent) return error.Changed;
                    return err;
                },
                else => return err,
            };
            if (comptime replaceable) if (after_noreplace_hook) |hook| hook(dst_dir, dst_name);
            // `RENAME_NOREPLACE` does not name an inode. A directory entry
            // swapped onto the destination still returns 0; do not record
            // that as `src_id` landing.
            const landed_dst = try slotAt(dst_dir, dst_name);
            switch (landed_dst) {
                .present => |id| if (!id.eql(src_id)) return error.Torn,
                .absent => return error.Torn,
            }
            if (hold) |held| {
                landRename(log.?, held, src_id, .absent, .noreplace);
                hold = null;
                logged = true;
            }
        },
        .exchange => {
            const old = switch (dst_slot) {
                .present => |id| id,
                .absent => return error.InvalidArgument,
            };
            var hold = try reserveRename(a, log, src_dir, src_name, dst_dir, dst_name);
            errdefer if (hold) |held| releaseRename(a, held);
            renameFlag(src_dir, src_name, dst_dir, dst_name, .{ .EXCHANGE = true }) catch |err| switch (err) {
                error.InvalidArgument, error.Unsupported => {
                    const saved = sys.last_errno;
                    defer sys.last_errno = saved;
                    const src_again = try slotAt(src_dir, src_name);
                    const dst_again = try slotAt(dst_dir, dst_name);
                    switch (src_again) {
                        .present => |id| if (!id.eql(src_id)) return error.Changed,
                        .absent => return error.Changed,
                    }
                    switch (dst_again) {
                        // The previous inode is still here. A plain `renameat`
                        // would drop it. Return `Unsupported` and leave it.
                        .present => |id| {
                            if (!id.eql(old)) return error.Changed;
                            return error.Unsupported;
                        },
                        // Gone already. A plain `renameat` would still race.
                        .absent => return err,
                    }
                },
                else => return err,
            };
            if (hold) |held| {
                landRename(log.?, held, src_id, dst_slot, .exchange);
                hold = null;
                logged = true;
            }
            if (comptime replaceable) if (after_exchange_hook) |hook| hook(src_dir, src_name);
            const dst_after = try slotAt(dst_dir, dst_name);
            const src_after = try slotAt(src_dir, src_name);
            const ok = switch (dst_after) {
                .present => |id| id.eql(src_id),
                .absent => false,
            } and switch (src_after) {
                .present => |id| id.eql(old),
                .absent => false,
            };
            // A file planted on the temporary name stays there. Exchanging
            // again would move it onto the destination. The checks above
            // return `Changed` when a slot differs before `renameat2`.
            // `undoOne` returns `Torn` when the exchange back does not
            // restore the recorded inodes.
            if (!ok) return error.Torn;
        },
    }
}

fn discardTemp(dir: fd_t, name: []const u8, created: Id) void {
    const saved = sys.last_errno;
    defer sys.last_errno = saved;
    const cur = slotAt(dir, name) catch return;
    switch (cur) {
        .present => |id| if (id.eql(created)) sys.unlinkat(dir, name, 0) catch {},
        .absent => {},
    }
}

/// True when the rename must stop. `O_PATH|O_NOFOLLOW` opens `name`, and
/// statx on that descriptor reports type and identity without read
/// permission, so mode 0200 or 000 is still classified. A symlink is not
/// followed. An inode other than `slot`, or a file that is not regular,
/// is refused. `NotFound` is false, including when `slot` was present:
/// the rename's own recheck reports that change.
fn nonRegular(dir: fd_t, name: []const u8, slot: Slot) Error!bool {
    const fd = sys.openat(dir, name, .{ .PATH = true, .NOFOLLOW = true }, 0) catch |err| switch (err) {
        error.NotFound => return false,
        error.SymLink => return true,
        else => |e| return e,
    };
    defer sys.close(fd);
    const st = try fsx.fstat(fd);
    switch (slot) {
        .present => |id| if (!idOf(st).eql(id)) return true,
        .absent => return true,
    }
    return !st.isReg();
}

/// One path component for `writeAt`'s temporary file. The tag comes from
/// `fsx.tempTag`, the same pid and random bytes `state.writePrivate` uses.
/// `fsx.tempBeside` keeps the component inside `NAME_MAX`: the destination
/// is part of the name when that fits, and a short name when a 255-byte
/// destination would not. The result can equal `name` when that short
/// form collides with the destination; the caller draws another tag.
/// The caller frees the result.
fn tempComponent(a: Allocator, name: []const u8) (Allocator.Error || sys.Error)![]u8 {
    const tag = try fsx.tempTag(a);
    defer a.free(tag);
    const beside = try fsx.tempBeside(a, name, tag);
    defer a.free(beside);
    return a.dupe(u8, std.fs.path.basename(beside));
}

const Exclusive = struct { name: []u8, fd: fd_t };

/// Create one temporary file in `dir` with `O_EXCL`. The name is not
/// `dest`. A name that already exists is left alone and another is tried.
fn openExclusive(a: Allocator, dir: fd_t, dest: []const u8, why: *atomic.Why) Error!Exclusive {
    const flags: sys.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true };
    var attempt: u8 = 0;
    while (attempt < 16) : (attempt += 1) {
        const candidate = try tempComponent(a, dest);
        if (std.mem.eql(u8, candidate, dest)) {
            a.free(candidate);
            continue;
        }
        var zb: [sys.path_max:0]u8 = undefined;
        const ztmp = sys.z(&zb, candidate) catch |err| {
            a.free(candidate);
            return err;
        };
        const rc = atomic.op(atomic.ops.openat, .{ dir, ztmp.ptr, flags, @as(linux.mode_t, 0o600) }) catch |err| switch (err) {
            error.Exists => {
                a.free(candidate);
                continue;
            },
            else => {
                const failed = atomic.failOs(a, why, err, candidate, null);
                a.free(candidate);
                return failed;
            },
        };
        return .{ .name = candidate, .fd = @intCast(rc) };
    }
    return atomic.failOs(a, why, error.Exists, dest, null);
}

/// Replace `dir/name` with `data`. The temporary file is created in `dir`
/// with `O_EXCL|O_NOFOLLOW`, under a name this call has not used before
/// and that is not `name`. `label` is the path named in a refusal.
pub fn writeAt(
    a: Allocator,
    dir: fd_t,
    name: []const u8,
    data: []const u8,
    metadata: ?atomic.Metadata,
    opts: atomic.WriteOptions,
    label: []const u8,
    why: *atomic.Why,
) Error!void {
    try oneComponent(name);
    sys.last_errno = .SUCCESS;
    const dest = try slotAt(dir, name);
    if (dest == .present) {
        const st = try statAt(dir, name);
        if (st.isLink()) {
            why.msg = a.print("refusing to replace a symlink: {s}", .{label}) catch return error.OutOfMemory;
            return error.Refused;
        }
        // A directory, fifo, socket or device is not exchanged.
        if (!st.isReg()) return changed(a, why, label);
    }
    // The file whose mode is copied with no chown to its owner: set when
    // neither `opts.mode` nor `metadata` gives the mode.
    var mode_from: ?fsx.Stat = null;
    const wanted: u32 = opts.mode orelse blk: {
        if (metadata) |m| break :blk m.info.perm();
        if (dest == .present) mode_from = try statAt(dir, name);
        break :blk atomic.createMode(mode_from);
    };
    {
        const step = try a.print("{s}.write", .{opts.step});
        defer a.free(step);
        if (opts.faults.fails(step)) return atomic.injected(a, why, step);
    }
    const again = try slotAt(dir, name);
    if (!again.eql(dest)) return changed(a, why, label);
    if (metadata != null) {
        const early = opts.metadata_at;
        if (early != null or dest == .present) {
            // An absolute path, `..`, or a slash would ignore the metadata
            // directory. Reject it before a temporary file is created.
            const early_name = if (early) |slot| slot.name else name;
            try oneComponent(early_name);
        }
    }
    const excl = try openExclusive(a, dir, name, why);
    const tmp = excl.name;
    defer a.free(tmp);
    const fd = excl.fd;
    const created_st = fsx.fstat(fd) catch |err| {
        // The inode of this descriptor is unknown. Leave the name in
        // place: unlinking it could remove a different file that replaced
        // the one this call created. `closeDiscarded` keeps the errno.
        const failed = atomic.failOs(a, why, err, null, null);
        atomic.closeDiscarded(fd);
        return failed;
    };
    const created = idOf(created_st);
    // The new file belongs to this process. A set-id bit of a replaced file
    // that another user or group owns is not carried over to it.
    const mode: u32 = if (mode_from) |from| fsx.setIdSafeMode(wanted, from, created_st) else wanted;
    atomic.ops.created(fd);
    var open_fd = true;
    var renamed = false;
    // Closed after `discardTemp` (defers run last-in, first-out) so this
    // inode cannot be reused while the temp name is cleaned up, and held
    // through `commitRename`'s noreplace check.
    var pinned: ?fd_t = null;
    defer if (pinned) |p| sys.close(p);
    errdefer if (!renamed) discardTemp(dir, tmp, created);
    defer if (open_fd) atomic.closeDiscarded(fd);
    atomic.writeTemp(fd, data) catch |err| return atomic.failOs(a, why, err, null, null);
    {
        var inner: atomic.Why = .{};
        defer inner.deinit(a);
        atomic.restoreMetadata(a, fd, metadata, mode, &inner) catch |err| {
            why.msg = a.print("cannot preserve access metadata for {s}: {s}", .{ label, if (err == error.Refused) inner.msg else atomic.describe(err) }) catch return error.OutOfMemory;
            return error.Refused;
        };
    }
    {
        const step = try a.print("{s}.fsync", .{opts.step});
        defer a.free(step);
        if (opts.faults.fails(step)) return atomic.injected(a, why, step);
    }
    _ = atomic.op(atomic.ops.fsync, .{fd}) catch |err| return atomic.failOs(a, why, err, null, null);
    const pin = sys.openat(dir, tmp, .{ .PATH = true, .NOFOLLOW = true, .CLOEXEC = true }, 0) catch |err| switch (err) {
        error.NotFound, error.SymLink => return changed(a, why, label),
        else => return atomic.failOs(a, why, err, null, null),
    };
    const pin_st = fsx.fstat(pin) catch |err| {
        sys.close(pin);
        return atomic.failOs(a, why, err, null, null);
    };
    if (pin_st.isLink() or !idOf(pin_st).eql(created)) {
        sys.close(pin);
        return changed(a, why, label);
    }
    pinned = pin;
    open_fd = false;
    atomic.closeTemp(fd) catch |err| return atomic.failOs(a, why, err, null, null);
    if (metadata) |m| {
        const at = opts.metadata_at;
        const check_dir = if (at) |slot| slot.dir else dir;
        const check_name = if (at) |slot| slot.name else name;
        const check_label = if (at) |slot| slot.label else label;
        if (at != null or dest == .present) {
            const cur_fd = sys.openat(check_dir, check_name, .{ .NOFOLLOW = true, .NONBLOCK = true }, 0) catch |err| return atomic.failOs(a, why, err, check_label, null);
            defer sys.close(cur_fd);
            var inner: atomic.Why = .{};
            defer inner.deinit(a);
            const current = atomic.readMetadataFd(a, cur_fd, check_label, &inner) catch |err| {
                why.msg = a.print("cannot recheck access metadata for {s}: {s}", .{ check_label, if (err == error.Refused) inner.msg else atomic.describe(err) }) catch return error.OutOfMemory;
                return error.Refused;
            };
            defer current.deinit(a);
            if (!atomic.sameMetadata(current, m)) {
                why.msg = a.print("access metadata of {s} changed before {s} was replaced", .{ check_label, label }) catch return error.OutOfMemory;
                return error.Refused;
            }
        }
    }
    {
        const step = try a.print("{s}.rename", .{opts.step});
        defer a.free(step);
        if (opts.faults.fails(step)) return atomic.injected(a, why, step);
    }
    const before = try slotAt(dir, name);
    if (!before.eql(dest)) return changed(a, why, label);
    if (comptime replaceable) if (before_commit_hook) |hook| hook(dir, name);
    // Type and identity are read from an O_PATH descriptor, immediately
    // before the rename. A fifo, directory, symlink, or a different inode
    // that appeared in this window is left where it is.
    if (try nonRegular(dir, name, before)) return changed(a, why, label);
    const how: How = if (dest == .absent) .noreplace else .exchange;
    commitRename(a, dir, tmp, created, dir, name, dest, how, null) catch |err| switch (err) {
        // `Torn` is a post-rename mismatch. When the destination inode
        // is already the file this call created, the write landed: return
        // success and leave a name planted on the temporary. Any other
        // `Torn` is `Changed`. Do not rename again.
        error.Torn => {
            const now = slotAt(dir, name) catch return changed(a, why, label);
            switch (now) {
                .present => |id| if (id.eql(created)) {
                    renamed = true;
                    sys.fsync(dir) catch |fserr| return atomic.failOs(a, why, fserr, null, null);
                    return;
                },
                .absent => {},
            }
            return changed(a, why, label);
        },
        error.Changed => return changed(a, why, label),
        else => |e| return atomic.failOs(a, why, mapSys(e), tmp, label),
    };
    renamed = true;
    if (how == .exchange) discardTemp(dir, tmp, switch (dest) {
        .present => |id| id,
        .absent => created,
    });
    sys.fsync(dir) catch |err| return atomic.failOs(a, why, err, null, null);
}

fn mapSys(err: Error) sys.Error {
    return switch (err) {
        error.Changed, error.Torn, error.Refused, error.OutOfMemory => error.Unexpected,
        else => |e| e,
    };
}

/// What `list` reports for one name.
pub const Kind = enum { dir, file, symlink, other };

/// One name from `list`, and what that name is. The caller frees `name`.
pub const Entry = struct {
    name: []u8,
    kind: Kind,
};

fn kindOf(dir: fd_t, name: []const u8, hinted: u8) Error!Kind {
    if (hinted == linux.DT.UNKNOWN) {
        const st = try statAt(dir, name);
        if (st.isDir()) return .dir;
        if (st.isReg()) return .file;
        if (st.isLink()) return .symlink;
        return .other;
    }
    return switch (hinted) {
        linux.DT.DIR => .dir,
        linux.DT.REG => .file,
        linux.DT.LNK => .symlink,
        else => .other,
    };
}

/// Names in `dir`, from `getdents64` on a duplicate of `dir`. `.` and `..`
/// are omitted. An error from the directory is returned, not an empty list.
/// `getdents64` is the kernel call behind `fdopendir`; this library does
/// not link libc.
pub fn list(a: Allocator, dir: fd_t) Error![]Entry {
    const copy = try dupFd(dir);
    defer sys.close(copy);
    var it = try fsx.DirIter.init(a, copy);
    defer it.deinit(a);
    var out: std.ArrayList(Entry) = .empty;
    errdefer {
        for (out.items) |item| a.free(item.name);
        out.deinit(a);
    }
    while (try it.next()) |e| {
        const kind = try kindOf(dir, e.name, e.type);
        try out.append(a, .{ .name = try a.dupe(u8, e.name), .kind = kind });
    }
    return out.toOwnedSlice(a);
}

/// Open `rel` under `root` for reading, one component at a time. The caller
/// closes the descriptor. The final component is not followed.
pub fn openRead(root: *Root, rel: []const u8) Error!fd_t {
    const parent = try parentOf(root, rel, false);
    defer sys.close(parent.dir);
    return sys.openat(parent.dir, parent.name, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true }, 0);
}

const Opened = struct { fd: fd_t, id: Id };

fn openFinal(fd: *fd_t, name: []const u8, create: bool) Error!Opened {
    const next = try openChild(fd.*, name, create);
    const st = fsx.fstat(next) catch |err| {
        sys.close(next);
        return err;
    };
    sys.close(fd.*);
    fd.* = next;
    return .{ .fd = next, .id = idOf(st) };
}

/// Walk `rel` from `root`. Ancestors copied from `root` gain `root` itself
/// and each directory opened before the last component. The caller closes
/// the returned descriptor and frees `ancestors` on error.
fn descend(root: *Root, rel: []const u8, create: bool, ancestors: *std.ArrayList(Id)) Error!Opened {
    try ancestors.appendSlice(root.a, root.ancestors);
    var fd = try dupFd(root.fd);
    errdefer sys.close(fd);
    if (rel.len == 0) return .{ .fd = fd, .id = idOf(try fsx.fstat(fd)) };
    var rest = rel;
    while (rest.len > 0 and rest[0] == '/') rest = rest[1..];
    if (rest.len == 0) return error.InvalidArgument;
    try ancestors.append(root.a, root.id);
    while (true) {
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse {
            try oneComponent(rest);
            return openFinal(&fd, rest, create);
        };
        const comp = rest[0..slash];
        try oneComponent(comp);
        var next_rel = rest[slash + 1 ..];
        while (next_rel.len > 0 and next_rel[0] == '/') next_rel = next_rel[1..];
        if (next_rel.len == 0) return openFinal(&fd, comp, create);
        const next = try openChild(fd, comp, create);
        const st = fsx.fstat(next) catch |err| {
            sys.close(next);
            return err;
        };
        sys.close(fd);
        fd = next;
        try ancestors.append(root.a, idOf(st));
        rest = next_rel;
    }
}

/// A directory under `root`, opened from `root`'s descriptor. Ancestors
/// already stored on `root` are not walked again. A multi-component `rel`
/// records each directory the walk opens. The caller `deinit`s the result.
pub fn child(root: *Root, rel: []const u8, create: bool) Error!Root {
    var ancestors: std.ArrayList(Id) = .empty;
    errdefer ancestors.deinit(root.a);
    const opened = try descend(root, rel, create, &ancestors);
    errdefer sys.close(opened.fd);
    const lexical = if (root.lexical.len > 0 and root.lexical[root.lexical.len - 1] == '/')
        try std.fmt.allocPrint(root.a, "{s}{s}", .{ root.lexical, rel })
    else
        try std.fmt.allocPrint(root.a, "{s}/{s}", .{ root.lexical, rel });
    errdefer root.a.free(lexical);
    return .{
        .a = root.a,
        .fd = opened.fd,
        .id = opened.id,
        .lexical = lexical,
        .ancestors = try ancestors.toOwnedSlice(root.a),
    };
}

/// Open `root.lexical` again and compare its inode with the one `open`
/// recorded. This is the check around a child process, not a way to do
/// work in the tree.
pub fn identical(root: *Root) Error!bool {
    var note: []u8 = "";
    var again = open(root.a, root.lexical, .{}, &note) catch |err| {
        if (note.len != 0) root.a.free(note);
        return err;
    };
    defer again.deinit();
    if (note.len != 0) root.a.free(note);
    return again.id.eql(root.id);
}

/// Open the directory `rel` under `root`. The caller closes it.
pub fn openDir(root: *Root, rel: []const u8, create: bool) Error!fd_t {
    if (rel.len == 0) return dupFd(root.fd);
    const parent = try parentOf(root, rel, create);
    defer sys.close(parent.dir);
    return openChild(parent.dir, parent.name, create);
}

/// Write `data` to `rel` under `root`, creating missing parent directories.
/// `why` holds the text when the call refuses the name.
pub fn write(root: *Root, rel: []const u8, data: []const u8, metadata: ?atomic.Metadata, opts: atomic.WriteOptions, why: *atomic.Why) Error!void {
    const parent = try parentOf(root, rel, true);
    defer sys.close(parent.dir);
    const label = try root.a.print("{s}/{s}", .{ root.lexical, rel });
    defer root.a.free(label);
    return writeAt(root.a, parent.dir, parent.name, data, metadata, opts, label, why);
}

fn baseJoin(a: Allocator, pid: linux.pid_t, name: []const u8) ![]u8 {
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    return std.fmt.allocPrint(a, "{s}/.zig-cache/anchor-{s}-{d}", .{ cwd, name, pid });
}

test "a root refuses a symlink and a planted destination" {
    const gpa = std.testing.allocator;
    const base = try baseJoin(gpa, linux.getpid(), "root");
    defer gpa.free(base);
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, base)).ptr, 0o700);
    defer fsx.deleteTree(gpa, fsx.cwd, base) catch {};
    var note: []u8 = "";
    var root = try open(gpa, base, .{}, &note);
    defer root.deinit();
    try needRenameFlags(root.fd);
    try std.testing.expect(root.ancestors.len > 0);

    var why: atomic.Why = .{};
    defer why.deinit(gpa);
    try write(&root, "leaf", "one\n", null, .{ .mode = 0o640 }, &why);
    const parent = try parentOf(&root, "leaf", false);
    defer sys.close(parent.dir);
    try std.testing.expectEqual(@as(u32, 0o640), (try statAt(parent.dir, "leaf")).perm());
    const fd = try openRead(&root, "leaf");
    defer sys.close(fd);
    const body = try fsx.readAll(gpa, fd, 32);
    defer gpa.free(body);
    try std.testing.expectEqualStrings("one\n", body);

    const victim = try std.fmt.allocPrint(gpa, "{s}/victim", .{base});
    defer gpa.free(victim);
    const vfd = try sys.openat(fsx.cwd, victim, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    try sys.writeAll(vfd, "SECRET");
    sys.close(vfd);
    try mkdirAt(root.fd, "sub");
    var sub = try child(&root, "sub", false);
    defer sub.deinit();
    try std.testing.expect(try identical(&root));
    try std.testing.expect(sub.id.eql(idOf(try statAt(root.fd, "sub"))));
    _ = linux.symlinkat("victim", root.fd, "link");
    const bad = try std.fmt.allocPrint(gpa, "{s}/link/x", .{base});
    defer gpa.free(bad);
    try std.testing.expectError(error.SymLink, open(gpa, bad, .{}, &note));
    if (note.len > 0) gpa.free(note);
    note = "";
    const check = try fsx.openRegular(fsx.cwd, victim, false);
    defer sys.close(check.fd);
    const secret = try fsx.readAll(gpa, check.fd, 32);
    defer gpa.free(secret);
    try std.testing.expectEqualStrings("SECRET", secret);

    try write(&root, "leaf", "two\n", null, .{}, &why);
    const planted = try sys.openat(root.fd, "other", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    try sys.writeAll(planted, "PLANT");
    sys.close(planted);
    const id = idOf(try statAt(root.fd, "leaf"));
    try std.testing.expectError(error.Changed, commitRename(gpa, root.fd, "leaf", id, root.fd, "other", .absent, .noreplace, null));
    const other = try fsx.openRegular(root.fd, "other", false);
    defer sys.close(other.fd);
    const plant = try fsx.readAll(gpa, other.fd, 32);
    defer gpa.free(plant);
    try std.testing.expectEqualStrings("PLANT", plant);
}

test "openat2 falls back only for the named errnos" {
    if (comptime !replaceable) return;
    const gpa = std.testing.allocator;
    const base = try baseJoin(gpa, linux.getpid(), "hook");
    defer gpa.free(base);
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, base)).ptr, 0o700);
    defer fsx.deleteTree(gpa, fsx.cwd, base) catch {};
    var note: []u8 = "";
    defer if (note.len > 0) gpa.free(note);
    setOpenat2Hook(.enosys);
    defer setOpenat2Hook(.real);
    var root = try open(gpa, base, .{}, &note);
    root.deinit();
    setOpenat2Hook(.eperm);
    root = try open(gpa, base, .{}, &note);
    root.deinit();
    setOpenat2Hook(.eacces);
    try std.testing.expectError(error.AccessDenied, open(gpa, base, .{}, &note));
    setOpenat2Hook(.eio);
    try std.testing.expectError(error.Unexpected, open(gpa, base, .{}, &note));
}

test "a landed rename undoes onto the recorded inode" {
    const gpa = std.testing.allocator;
    const base = try baseJoin(gpa, linux.getpid(), "undo");
    defer gpa.free(base);
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, base)).ptr, 0o700);
    defer fsx.deleteTree(gpa, fsx.cwd, base) catch {};
    var note: []u8 = "";
    var root = try open(gpa, base, .{}, &note);
    defer root.deinit();
    try needRenameFlags(root.fd);
    var why: atomic.Why = .{};
    defer why.deinit(gpa);
    try write(&root, "src", "body\n", null, .{}, &why);
    var log = Log.init(gpa);
    defer log.deinit();
    const id = idOf(try statAt(root.fd, "src"));
    try commitRename(gpa, root.fd, "src", id, root.fd, "dst", .absent, .noreplace, &log);
    try std.testing.expect(try slotAt(root.fd, "src") == .absent);
    try log.undo();
    try std.testing.expect((try slotAt(root.fd, "src")).eql(.{ .present = id }));
    try std.testing.expect(try slotAt(root.fd, "dst") == .absent);

    try commitRename(gpa, root.fd, "src", id, root.fd, "dst", .absent, .noreplace, &log);
    const plant = try sys.openat(root.fd, "src", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    try sys.writeAll(plant, "PLANT");
    sys.close(plant);
    try std.testing.expectError(error.Changed, log.undo());
    const kept = try fsx.openRegular(root.fd, "src", false);
    defer sys.close(kept.fd);
    const kept_body = try fsx.readAll(gpa, kept.fd, 32);
    defer gpa.free(kept_body);
    try std.testing.expectEqualStrings("PLANT", kept_body);
    try std.testing.expect((try slotAt(root.fd, "dst")).eql(.{ .present = id }));
}

fn readFileAt(gpa: Allocator, dir: fd_t, name: []const u8) ![]u8 {
    const fd = try fsx.openRegular(dir, name, false);
    defer sys.close(fd.fd);
    return fsx.readAll(gpa, fd.fd, 64);
}

test "an injected EINVAL leaves a planted exchange destination in place" {
    if (comptime !replaceable) return;
    const gpa = std.testing.allocator;
    const base = try baseJoin(gpa, linux.getpid(), "ex-einval");
    defer gpa.free(base);
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, base)).ptr, 0o700);
    defer fsx.deleteTree(gpa, fsx.cwd, base) catch {};
    var note: []u8 = "";
    var root = try open(gpa, base, .{}, &note);
    defer root.deinit();
    const src = try sys.openat(root.fd, "src", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    try sys.writeAll(src, "NEW\n");
    sys.close(src);
    const dst = try sys.openat(root.fd, "dst", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    try sys.writeAll(dst, "PLANTED\n");
    sys.close(dst);
    const src_id = idOf(try statAt(root.fd, "src"));
    const dst_id = idOf(try statAt(root.fd, "dst"));
    setRenameHook(.einval);
    defer setRenameHook(.real);
    try std.testing.expectError(error.Unsupported, commitRename(gpa, root.fd, "src", src_id, root.fd, "dst", .{ .present = dst_id }, .exchange, null));
    setRenameHook(.eopnotsupp);
    try std.testing.expectError(error.Unsupported, commitRename(gpa, root.fd, "src", src_id, root.fd, "dst", .{ .present = dst_id }, .exchange, null));
    setRenameHook(.ebadf);
    try std.testing.expectError(error.Unsupported, commitRename(gpa, root.fd, "src", src_id, root.fd, "dst", .{ .present = dst_id }, .exchange, null));
    const planted = try readFileAt(gpa, root.fd, "dst");
    defer gpa.free(planted);
    try std.testing.expectEqualStrings("PLANTED\n", planted);
    const kept = try readFileAt(gpa, root.fd, "src");
    defer gpa.free(kept);
    try std.testing.expectEqualStrings("NEW\n", kept);
    try std.testing.expect((try slotAt(root.fd, "dst")).eql(.{ .present = dst_id }));
}

test "an injected EINVAL or EBADF does not plain-rename a noreplace" {
    if (comptime !replaceable) return;
    const gpa = std.testing.allocator;
    const base = try baseJoin(gpa, linux.getpid(), "nr-einval");
    defer gpa.free(base);
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, base)).ptr, 0o700);
    defer fsx.deleteTree(gpa, fsx.cwd, base) catch {};
    var note: []u8 = "";
    var root = try open(gpa, base, .{}, &note);
    defer root.deinit();
    const src = try sys.openat(root.fd, "src", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    try sys.writeAll(src, "NEW\n");
    sys.close(src);
    const src_id = idOf(try statAt(root.fd, "src"));
    setRenameHook(.einval);
    defer setRenameHook(.real);
    try std.testing.expectError(error.InvalidArgument, commitRename(gpa, root.fd, "src", src_id, root.fd, "dst", .absent, .noreplace, null));
    try std.testing.expect((try slotAt(root.fd, "src")).eql(.{ .present = src_id }));
    try std.testing.expect(try slotAt(root.fd, "dst") == .absent);
    setRenameHook(.ebadf);
    try std.testing.expectError(error.InvalidArgument, commitRename(gpa, root.fd, "src", src_id, root.fd, "dst", .absent, .noreplace, null));
    try std.testing.expect(try slotAt(root.fd, "dst") == .absent);
}

fn expectIds(got: []const Id, want: []const Id) !void {
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try std.testing.expect(w.eql(g));
}

/// Skips a test that needs `renameat2` flags the filesystem under `dir`
/// does not offer. GPFS and NFS return `EINVAL` for `RENAME_NOREPLACE` and
/// `RENAME_EXCHANGE`, and `writeAt` then refuses rather than plain-rename.
fn needRenameFlags(dir: fd_t) !void {
    var zb: [sys.path_max:0]u8 = undefined;
    for ([_][]const u8{ ".probe-a", ".probe-b" }) |name| {
        const fd = try sys.openat(dir, name, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600);
        sys.close(fd);
    }
    defer for ([_][]const u8{ ".probe-a", ".probe-b", ".probe-c" }) |name| {
        if (sys.z(&zb, name)) |z| _ = linux.unlinkat(dir, z.ptr, 0) else |_| {}
    };
    const exchange = linux.renameat2(dir, ".probe-a", dir, ".probe-b", .{ .EXCHANGE = true });
    const noreplace = linux.renameat2(dir, ".probe-a", dir, ".probe-c", .{ .NOREPLACE = true });
    for ([_]usize{ exchange, noreplace }) |rc| switch (linux.errno(rc)) {
        .SUCCESS => {},
        .INVAL, .OPNOTSUPP, .NOSYS => return error.SkipZigTest,
        else => _ = try sys.result(rc),
    };
}

fn scratch(gpa: Allocator, label: []const u8) !struct { base: []u8, root: Root } {
    const base = try baseJoin(gpa, linux.getpid(), label);
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, base)).ptr, 0o700);
    var note: []u8 = "";
    const root = try open(gpa, base, .{}, &note);
    return .{ .base = base, .root = root };
}

test "a slot that differs before the rename is Changed" {
    const gpa = std.testing.allocator;
    var box = try scratch(gpa, "pre-rename");
    defer gpa.free(box.base);
    defer fsx.deleteTree(gpa, fsx.cwd, box.base) catch {};
    defer box.root.deinit();
    const src = try sys.openat(box.root.fd, "src", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    try sys.writeAll(src, "SRC\n");
    sys.close(src);
    const dst = try sys.openat(box.root.fd, "dst", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    try sys.writeAll(dst, "DST\n");
    sys.close(dst);
    const src_id = idOf(try statAt(box.root.fd, "src"));
    const dst_id = idOf(try statAt(box.root.fd, "dst"));
    // Allocate the replacement while `dst` still exists, so the kernel
    // cannot recycle that inode and hide the change.
    const other = try sys.openat(box.root.fd, "other", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    try sys.writeAll(other, "OTHER\n");
    sys.close(other);
    try sys.unlinkat(box.root.fd, "dst", 0);
    try sys.renameat(box.root.fd, "other", box.root.fd, "dst");
    try std.testing.expectError(error.Changed, commitRename(gpa, box.root.fd, "src", src_id, box.root.fd, "dst", .{ .present = dst_id }, .exchange, null));
    const kept = try readFileAt(gpa, box.root.fd, "dst");
    defer gpa.free(kept);
    try std.testing.expectEqualStrings("OTHER\n", kept);
    try std.testing.expect((try slotAt(box.root.fd, "src")).eql(.{ .present = src_id }));
}

test "a mismatched exchange is Torn and writeAt does not rename again" {
    if (comptime !replaceable) return;
    const gpa = std.testing.allocator;
    var box = try scratch(gpa, "torn-ex");
    defer gpa.free(box.base);
    defer fsx.deleteTree(gpa, fsx.cwd, box.base) catch {};
    defer box.root.deinit();
    try needRenameFlags(box.root.fd);
    const src = try sys.openat(box.root.fd, "src", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    try sys.writeAll(src, "SRC\n");
    sys.close(src);
    const dst = try sys.openat(box.root.fd, "dst", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    try sys.writeAll(dst, "DST\n");
    sys.close(dst);
    const src_id = idOf(try statAt(box.root.fd, "src"));
    const dst_id = idOf(try statAt(box.root.fd, "dst"));
    setAfterExchange(struct {
        fn plant(dir: fd_t, name: []const u8) void {
            const fd = sys.openat(dir, "planted-tmp", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true }, 0o644) catch return;
            sys.writeAll(fd, "PLANTED\n") catch {};
            sys.close(fd);
            sys.renameat(dir, "planted-tmp", dir, name) catch {};
        }
    }.plant);
    defer setAfterExchange(null);
    try std.testing.expectError(error.Torn, commitRename(gpa, box.root.fd, "src", src_id, box.root.fd, "dst", .{ .present = dst_id }, .exchange, null));
    const planted = try readFileAt(gpa, box.root.fd, "src");
    defer gpa.free(planted);
    try std.testing.expectEqualStrings("PLANTED\n", planted);
    const moved = try readFileAt(gpa, box.root.fd, "dst");
    defer gpa.free(moved);
    try std.testing.expectEqualStrings("SRC\n", moved);
}

test "a mismatched noreplace is Torn" {
    if (comptime !replaceable) return;
    const gpa = std.testing.allocator;
    var box = try scratch(gpa, "torn-nr");
    defer gpa.free(box.base);
    defer fsx.deleteTree(gpa, fsx.cwd, box.base) catch {};
    defer box.root.deinit();
    try needRenameFlags(box.root.fd);
    const src = try sys.openat(box.root.fd, "src", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    try sys.writeAll(src, "SRC\n");
    sys.close(src);
    const src_id = idOf(try statAt(box.root.fd, "src"));
    setAfterNoreplace(struct {
        fn plant(dir: fd_t, name: []const u8) void {
            const fd = sys.openat(dir, "planted-nr", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true }, 0o644) catch return;
            sys.writeAll(fd, "PLANTED\n") catch {};
            sys.close(fd);
            sys.renameat(dir, "planted-nr", dir, name) catch {};
        }
    }.plant);
    defer setAfterNoreplace(null);
    try std.testing.expectError(error.Torn, commitRename(gpa, box.root.fd, "src", src_id, box.root.fd, "dst", .absent, .noreplace, null));
    const planted = try readFileAt(gpa, box.root.fd, "dst");
    defer gpa.free(planted);
    try std.testing.expectEqualStrings("PLANTED\n", planted);
}

test "undo of a noreplace is Torn when the restored inode was swapped" {
    if (comptime !replaceable) return;
    const gpa = std.testing.allocator;
    var box = try scratch(gpa, "undo-nr");
    defer gpa.free(box.base);
    defer fsx.deleteTree(gpa, fsx.cwd, box.base) catch {};
    defer box.root.deinit();
    try needRenameFlags(box.root.fd);
    const src = try sys.openat(box.root.fd, "src", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    try sys.writeAll(src, "SRC\n");
    sys.close(src);
    const src_id = idOf(try statAt(box.root.fd, "src"));
    var log = Log.init(gpa);
    defer log.deinit();
    try commitRename(gpa, box.root.fd, "src", src_id, box.root.fd, "dst", .absent, .noreplace, &log);
    try std.testing.expectEqual(@as(usize, 1), log.items.items.len);
    setAfterNoreplace(struct {
        fn swap(dir: fd_t, name: []const u8) void {
            const fd = sys.openat(dir, "planted-undo-nr", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true }, 0o644) catch return;
            sys.writeAll(fd, "SWAPPED\n") catch {};
            sys.close(fd);
            sys.renameat(dir, "planted-undo-nr", dir, name) catch {};
        }
    }.swap);
    defer setAfterNoreplace(null);
    try std.testing.expectError(error.Torn, log.undo());
    try std.testing.expectEqual(@as(usize, 1), log.items.items.len);
    try std.testing.expectEqualStrings("src", log.items.items[0].src_name);
}

test "a mismatched exchange leaves a planted temporary name in place" {
    if (comptime !replaceable) return;
    const gpa = std.testing.allocator;
    var box = try scratch(gpa, "plant-tmp");
    defer gpa.free(box.base);
    defer fsx.deleteTree(gpa, fsx.cwd, box.base) catch {};
    defer box.root.deinit();
    try needRenameFlags(box.root.fd);
    const dst = try sys.openat(box.root.fd, "live.lua", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    try sys.writeAll(dst, "OLD\n");
    sys.close(dst);
    planted_len = 0;
    setAfterExchange(struct {
        fn plant(dir: fd_t, name: []const u8) void {
            // A new inode, allocated while the exchanged inode still exists,
            // then renamed onto the temporary name. Recreating in place can
            // reuse that inode and hide the plant.
            if (name.len <= planted_buf.len) {
                @memcpy(planted_buf[0..name.len], name);
                planted_len = name.len;
            }
            const fd = sys.openat(dir, "planted-tmp", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true }, 0o644) catch return;
            sys.writeAll(fd, "PLANTED\n") catch {};
            sys.close(fd);
            sys.renameat(dir, "planted-tmp", dir, name) catch {};
        }
    }.plant);
    defer setAfterExchange(null);
    var why: atomic.Why = .{};
    defer why.deinit(gpa);
    try writeAt(gpa, box.root.fd, "live.lua", "NEW\n", null, .{}, "live.lua", &why);
    const kept = try readFileAt(gpa, box.root.fd, "live.lua");
    defer gpa.free(kept);
    try std.testing.expectEqualStrings("NEW\n", kept);
    try std.testing.expect(planted_len != 0);
    const planted = try readFileAt(gpa, box.root.fd, planted_buf[0..planted_len]);
    defer gpa.free(planted);
    try std.testing.expectEqualStrings("PLANTED\n", planted);
}

test "a directory destination is not exchanged" {
    const gpa = std.testing.allocator;
    var box = try scratch(gpa, "dir-dest");
    defer gpa.free(box.base);
    defer fsx.deleteTree(gpa, fsx.cwd, box.base) catch {};
    defer box.root.deinit();
    try mkdirAt(box.root.fd, "live.lua");
    const inner = try sys.openat(box.root.fd, "live.lua/PLANTED", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    try sys.writeAll(inner, "PLANTED\n");
    sys.close(inner);
    var why: atomic.Why = .{};
    defer why.deinit(gpa);
    try std.testing.expectError(error.Changed, writeAt(gpa, box.root.fd, "live.lua", "NEW\n", null, .{}, "live.lua", &why));
    const kept = try readFileAt(gpa, box.root.fd, "live.lua/PLANTED");
    defer gpa.free(kept);
    try std.testing.expectEqualStrings("PLANTED\n", kept);
    const entries = try list(gpa, box.root.fd);
    defer {
        for (entries) |e| gpa.free(e.name);
        gpa.free(entries);
    }
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("live.lua", entries[0].name);
    try std.testing.expect((try statAt(box.root.fd, "live.lua")).isDir());
}

test "a fifo destination is not exchanged" {
    const gpa = std.testing.allocator;
    var box = try scratch(gpa, "fifo-dest");
    defer gpa.free(box.base);
    defer fsx.deleteTree(gpa, fsx.cwd, box.base) catch {};
    defer box.root.deinit();
    try std.testing.expect(linux.errno(linux.mknodat(box.root.fd, "live.lua", linux.S.IFIFO | 0o644, 0)) == .SUCCESS);
    var why: atomic.Why = .{};
    defer why.deinit(gpa);
    try std.testing.expectError(error.Changed, writeAt(gpa, box.root.fd, "live.lua", "NEW\n", null, .{}, "live.lua", &why));
    const st = try statAt(box.root.fd, "live.lua");
    try std.testing.expect(st.mode & linux.S.IFMT == linux.S.IFIFO);
    const entries = try list(gpa, box.root.fd);
    defer {
        for (entries) |e| gpa.free(e.name);
        gpa.free(entries);
    }
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("live.lua", entries[0].name);
}

test "a fifo planted immediately before the rename is not exchanged" {
    if (comptime !replaceable) return;
    const gpa = std.testing.allocator;
    var box = try scratch(gpa, "fifo-late");
    defer gpa.free(box.base);
    defer fsx.deleteTree(gpa, fsx.cwd, box.base) catch {};
    defer box.root.deinit();
    const dst = try sys.openat(box.root.fd, "live.lua", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    try sys.writeAll(dst, "OLD\n");
    sys.close(dst);
    setBeforeCommit(struct {
        fn plant(dir: fd_t, name: []const u8) void {
            var zb: [sys.path_max:0]u8 = undefined;
            const z = sys.z(&zb, name) catch return;
            sys.unlinkat(dir, name, 0) catch {};
            _ = linux.mknodat(dir, z.ptr, linux.S.IFIFO | 0o644, 0);
        }
    }.plant);
    defer setBeforeCommit(null);
    var why: atomic.Why = .{};
    defer why.deinit(gpa);
    try std.testing.expectError(error.Changed, writeAt(gpa, box.root.fd, "live.lua", "NEW\n", null, .{}, "live.lua", &why));
    const st = try statAt(box.root.fd, "live.lua");
    try std.testing.expect(st.mode & linux.S.IFMT == linux.S.IFIFO);
    try std.testing.expectError(error.NotRegularFile, readFileAt(gpa, box.root.fd, "live.lua"));
}

test "a directory lists its entries from the open descriptor" {
    const gpa = std.testing.allocator;
    const base = try baseJoin(gpa, linux.getpid(), "list");
    defer gpa.free(base);
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, base)).ptr, 0o700);
    defer fsx.deleteTree(gpa, fsx.cwd, base) catch {};
    var note: []u8 = "";
    var root = try open(gpa, base, .{ .create = true }, &note);
    defer root.deinit();
    try mkdirAt(root.fd, "child");
    const f = try sys.openat(root.fd, "f", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    sys.close(f);
    const entries = try list(gpa, root.fd);
    defer {
        for (entries) |e| gpa.free(e.name);
        gpa.free(entries);
    }
    try std.testing.expectEqual(@as(usize, 2), entries.len);
}

fn dirPos(fd: fd_t) u64 {
    if (@sizeOf(linux.syscall_arg_t) < 8) {
        var result: linux.off_t = 0;
        const rc = linux.llseek(fd, 0, &result, linux.SEEK.CUR);
        if (linux.errno(rc) != .SUCCESS) return std.math.maxInt(u64);
        return @bitCast(result);
    }
    return linux.lseek(fd, 0, linux.SEEK.CUR);
}

threadlocal var opened_name: [256]u8 = undefined;
threadlocal var opened_len: usize = 0;
threadlocal var opened_n: usize = 0;

fn noteOpened(path: [*:0]const u8) void {
    const zname = std.mem.sliceTo(path, 0);
    opened_n += 1;
    if (zname.len < opened_name.len) {
        @memcpy(opened_name[0..zname.len], zname);
        opened_len = zname.len;
    } else opened_len = 0;
}

fn closeOpened(dir: fd_t, path: [*:0]const u8, flags: sys.O, mode: linux.mode_t) usize {
    noteOpened(path);
    const rc = linux.openat(dir, path, flags, mode);
    if (linux.errno(rc) == .SUCCESS) sys.close(@intCast(rc));
    return rc;
}

fn recordOpen(dir: fd_t, path: [*:0]const u8, flags: sys.O, mode: linux.mode_t) usize {
    noteOpened(path);
    return linux.openat(dir, path, flags, mode);
}

fn expectFreshTemp(made: []const u8, dest: []const u8) !void {
    try std.testing.expect(made.len > 0 and made.len <= 255);
    try std.testing.expect(!std.mem.eql(u8, made, dest));
    try std.testing.expect(!std.mem.eql(u8, made, ".zig-common.new"));
    try std.testing.expect(std.mem.indexOfScalar(u8, made, '/') == null);
    try std.testing.expect(std.mem.endsWith(u8, made, ".tmp"));
}

test "an empty component name is InvalidArgument" {
    const gpa = std.testing.allocator;
    var box = try scratch(gpa, "empty-name");
    defer gpa.free(box.base);
    defer fsx.deleteTree(gpa, fsx.cwd, box.base) catch {};
    defer box.root.deinit();
    try std.testing.expectError(error.InvalidArgument, slotAt(box.root.fd, ""));
    try std.testing.expectError(error.InvalidArgument, statAt(box.root.fd, ""));
    try std.testing.expectError(error.InvalidArgument, mkdirAt(box.root.fd, ""));
    var why: atomic.Why = .{};
    defer why.deinit(gpa);
    try std.testing.expectError(error.InvalidArgument, writeAt(gpa, box.root.fd, "", "x", null, .{}, "", &why));
    var long: [256]u8 = undefined;
    @memset(&long, 'b');
    try std.testing.expectError(error.NameTooLong, slotAt(box.root.fd, &long));
}

test "open accepts the filesystem root" {
    const gpa = std.testing.allocator;
    const slash = try openSlash();
    defer sys.close(slash);
    const want = idOf(try fsx.fstat(slash));
    for ([_][]const u8{ "/", "/.", "/..", "//", "///", "//tmp/.." }) |spelling| {
        var note: []u8 = "";
        var root = try open(gpa, spelling, .{}, &note);
        defer root.deinit();
        defer if (note.len != 0) gpa.free(note);
        try std.testing.expectEqual(@as(usize, 0), root.ancestors.len);
        try std.testing.expect(root.id.eql(want));
        try std.testing.expectEqualStrings("/", root.lexical);
    }
}

test "open stores the filesystem root at the start of ancestors" {
    const gpa = std.testing.allocator;
    const slash_fd = try openSlash();
    defer sys.close(slash_fd);
    const slash_id = idOf(try fsx.fstat(slash_fd));
    var note: []u8 = "";
    defer if (note.len != 0) gpa.free(note);

    var fs = try open(gpa, "/", .{}, &note);
    defer fs.deinit();
    const proc_st = try statAt(fs.fd, "proc");
    try std.testing.expect(proc_st.isDir());
    var proc = try child(&fs, "proc", false);
    defer proc.deinit();
    var proc_open = try open(gpa, "/proc", .{}, &note);
    defer proc_open.deinit();
    try std.testing.expectEqual(@as(usize, 1), proc_open.ancestors.len);
    try std.testing.expect(proc_open.ancestors[0].eql(slash_id));
    try expectIds(proc.ancestors, proc_open.ancestors);
    try std.testing.expect(proc.id.eql(proc_open.id));
    try std.testing.expectEqualStrings("/proc", proc.lexical);

    var box = try scratch(gpa, "root-id");
    defer gpa.free(box.base);
    defer fsx.deleteTree(gpa, fsx.cwd, box.base) catch {};
    defer box.root.deinit();
    try std.testing.expect(box.root.ancestors[0].eql(slash_id));
}

test "child records every directory a multi-component path opens" {
    const gpa = std.testing.allocator;
    var note: []u8 = "";
    defer if (note.len != 0) gpa.free(note);
    var box = try scratch(gpa, "child-chain");
    defer gpa.free(box.base);
    defer fsx.deleteTree(gpa, fsx.cwd, box.base) catch {};
    defer box.root.deinit();

    var deep = try child(&box.root, "p/q/r", true);
    defer deep.deinit();
    const p_id = idOf(try statAt(box.root.fd, "p"));
    var pdir = try child(&box.root, "p", false);
    defer pdir.deinit();
    const q_id = idOf(try statAt(pdir.fd, "q"));
    var want: std.ArrayList(Id) = .empty;
    defer want.deinit(gpa);
    try want.appendSlice(gpa, box.root.ancestors);
    try want.append(gpa, box.root.id);
    try want.append(gpa, p_id);
    try want.append(gpa, q_id);
    try expectIds(deep.ancestors, want.items);
    const full = try std.fmt.allocPrint(gpa, "{s}/p/q/r", .{box.base});
    defer gpa.free(full);
    var opened = try open(gpa, full, .{}, &note);
    defer opened.deinit();
    try expectIds(deep.ancestors, opened.ancestors);
    try std.testing.expect(deep.id.eql(opened.id));
    try std.testing.expectEqualStrings(full, deep.lexical);
    try std.testing.expectEqualStrings(full, opened.lexical);
}

test "list leaves the caller's directory offset" {
    const gpa = std.testing.allocator;
    var box = try scratch(gpa, "list-off");
    defer gpa.free(box.base);
    defer fsx.deleteTree(gpa, fsx.cwd, box.base) catch {};
    defer box.root.deinit();
    var i: usize = 0;
    while (i < 40) : (i += 1) {
        var nb: [8]u8 = undefined;
        const nm = std.fmt.bufPrint(&nb, "f{d:0>2}", .{i}) catch unreachable;
        const f = try sys.openat(box.root.fd, nm, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
        sys.close(f);
    }
    // One small read leaves the offset mid-directory. A shared description
    // would be rewound by list and then read through to the end.
    var buf: [64]u8 align(8) = undefined;
    const n = try sys.call(linux.getdents64, .{ box.root.fd, &buf, @as(c_uint, @intCast(buf.len)) });
    try std.testing.expect(n > 0);
    const moved = dirPos(box.root.fd);
    const end_fd = try sys.openat(box.root.fd, ".", .{ .DIRECTORY = true }, 0);
    defer sys.close(end_fd);
    var big: [8192]u8 align(8) = undefined;
    while (try sys.call(linux.getdents64, .{ end_fd, &big, @as(c_uint, @intCast(big.len)) }) != 0) {}
    try std.testing.expect(moved != dirPos(end_fd));
    const entries = try list(gpa, box.root.fd);
    defer {
        for (entries) |e| gpa.free(e.name);
        gpa.free(entries);
    }
    try std.testing.expect(entries.len >= 40);
    try std.testing.expectEqual(moved, dirPos(box.root.fd));
}

test "a failed fstat while opening a child closes that descriptor" {
    if (comptime !replaceable) return;
    const gpa = std.testing.allocator;
    var box = try scratch(gpa, "fd-leak");
    defer gpa.free(box.base);
    defer fsx.deleteTree(gpa, fsx.cwd, box.base) catch {};
    defer box.root.deinit();
    setFstatHook(struct {
        fn fail(_: fd_t) sys.Error!void {
            return error.Unexpected;
        }
    }.fail);
    defer setFstatHook(null);
    const test_support = @import("test_support.zig");
    const before = try test_support.fdCount(gpa);
    var note: []u8 = "";
    try std.testing.expectError(error.Unexpected, open(gpa, box.base, .{}, &note));
    if (note.len != 0) gpa.free(note);
    try std.testing.expectEqual(before, try test_support.fdCount(gpa));
}

test "writeAt uses the metadata source mode when opts.mode is null" {
    const gpa = std.testing.allocator;
    var box = try scratch(gpa, "meta-mode");
    defer gpa.free(box.base);
    defer fsx.deleteTree(gpa, fsx.cwd, box.base) catch {};
    defer box.root.deinit();
    try needRenameFlags(box.root.fd);
    const meta = try sys.openat(box.root.fd, "meta", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    try sys.fchmod(meta, 0o700);
    sys.close(meta);
    const meta_fd = try sys.openat(box.root.fd, "meta", .{ .NOFOLLOW = true, .NONBLOCK = true }, 0);
    defer sys.close(meta_fd);
    var why: atomic.Why = .{};
    defer why.deinit(gpa);
    var inner: atomic.Why = .{};
    defer inner.deinit(gpa);
    const metadata = try atomic.readMetadataFd(gpa, meta_fd, "meta", &inner);
    defer metadata.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 0o700), metadata.info.perm());

    try writeAt(gpa, box.root.fd, "fresh", "new\n", metadata, .{}, "fresh", &why);
    try std.testing.expectEqual(@as(u32, 0o700), (try statAt(box.root.fd, "fresh")).perm());

    const live = try sys.openat(box.root.fd, "live", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    try sys.writeAll(live, "old\n");
    sys.close(live);
    try writeAt(gpa, box.root.fd, "live", "rep\n", metadata, .{
        .metadata_at = .{ .dir = box.root.fd, .name = "meta", .label = "meta" },
    }, "live", &why);
    try std.testing.expectEqual(@as(u32, 0o700), (try statAt(box.root.fd, "live")).perm());
    const body = try readFileAt(gpa, box.root.fd, "live");
    defer gpa.free(body);
    try std.testing.expectEqualStrings("rep\n", body);
}

test "a failed fstat leaves the temporary name and keeps its errno" {
    if (comptime !replaceable) return;
    const gpa = std.testing.allocator;
    var box = try scratch(gpa, "fstat-unlink");
    defer gpa.free(box.base);
    defer fsx.deleteTree(gpa, fsx.cwd, box.base) catch {};
    defer box.root.deinit();
    const old = atomic.ops.*;
    defer atomic.ops.* = old;
    atomic.ops.openat = closeOpened;
    var why: atomic.Why = .{};
    defer why.deinit(gpa);
    opened_n = 0;
    opened_len = 0;
    try std.testing.expectError(error.InvalidArgument, writeAt(gpa, box.root.fd, "live", "new\n", null, .{}, "live", &why));
    try std.testing.expectEqual(linux.E.BADF, sys.last_errno);
    try std.testing.expectEqualStrings("[Errno 9] Bad file descriptor", why.msg);
    try std.testing.expect(opened_len != 0);
    const left = try statAt(box.root.fd, opened_name[0..opened_len]);
    try std.testing.expect(left.isReg());
    try std.testing.expectError(error.NotFound, statAt(box.root.fd, "live"));
}

fn plantOverClosed(dir: fd_t, path: [*:0]const u8, flags: sys.O, mode: linux.mode_t) usize {
    noteOpened(path);
    const rc = linux.openat(dir, path, flags, mode);
    if (linux.errno(rc) != .SUCCESS) return rc;
    const repl = linux.openat(dir, "kept-body", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, 0o600);
    if (linux.errno(repl) == .SUCCESS) {
        const rfd: fd_t = @intCast(repl);
        sys.fchmod(rfd, 0o701) catch {};
        sys.writeAll(rfd, "KEEP\n") catch {};
        sys.close(rfd);
        _ = linux.renameat(dir, "kept-body", dir, path);
    }
    sys.close(@intCast(rc));
    return rc;
}

test "a failed fstat does not unlink a replaced temporary name" {
    if (comptime !replaceable) return;
    const gpa = std.testing.allocator;
    var box = try scratch(gpa, "fstat-keep");
    defer gpa.free(box.base);
    defer fsx.deleteTree(gpa, fsx.cwd, box.base) catch {};
    defer box.root.deinit();
    const old = atomic.ops.*;
    defer atomic.ops.* = old;
    atomic.ops.openat = plantOverClosed;
    var why: atomic.Why = .{};
    defer why.deinit(gpa);
    opened_n = 0;
    opened_len = 0;
    try std.testing.expectError(error.InvalidArgument, writeAt(gpa, box.root.fd, "live", "new\n", null, .{}, "live", &why));
    try std.testing.expectEqual(linux.E.BADF, sys.last_errno);
    try std.testing.expect(opened_len != 0);
    const kept = try readFileAt(gpa, box.root.fd, opened_name[0..opened_len]);
    defer gpa.free(kept);
    try std.testing.expectEqualStrings("KEEP\n", kept);
    try std.testing.expectEqual(@as(u32, 0o701), (try statAt(box.root.fd, opened_name[0..opened_len])).perm());
    try std.testing.expectError(error.NotFound, statAt(box.root.fd, "live"));
    try std.testing.expectError(error.NotFound, statAt(box.root.fd, "kept-body"));
}

test "undo of an exchange is Torn when the destination inode was swapped" {
    if (comptime !replaceable) return;
    const gpa = std.testing.allocator;
    var box = try scratch(gpa, "undo-swap");
    defer gpa.free(box.base);
    defer fsx.deleteTree(gpa, fsx.cwd, box.base) catch {};
    defer box.root.deinit();
    try needRenameFlags(box.root.fd);
    const src = try sys.openat(box.root.fd, "src", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    try sys.writeAll(src, "SRC\n");
    sys.close(src);
    const dst = try sys.openat(box.root.fd, "dst", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    try sys.writeAll(dst, "DST\n");
    sys.close(dst);
    const src_id = idOf(try statAt(box.root.fd, "src"));
    const dst_id = idOf(try statAt(box.root.fd, "dst"));
    var log = Log.init(gpa);
    defer log.deinit();
    try commitRename(gpa, box.root.fd, "src", src_id, box.root.fd, "dst", .{ .present = dst_id }, .exchange, &log);
    try std.testing.expectEqual(@as(usize, 1), log.items.items.len);
    setAfterExchange(struct {
        fn swap(dir: fd_t, name: []const u8) void {
            const fd = sys.openat(dir, "planted-undo", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true }, 0o644) catch return;
            sys.writeAll(fd, "SWAPPED\n") catch {};
            sys.close(fd);
            sys.renameat(dir, "planted-undo", dir, name) catch {};
        }
    }.swap);
    defer setAfterExchange(null);
    try std.testing.expectError(error.Torn, log.undo());
    try std.testing.expectEqual(@as(usize, 1), log.items.items.len);
    try std.testing.expectEqualStrings("src", log.items.items[0].src_name);
    try std.testing.expectEqualStrings("dst", log.items.items[0].dst_name);
}

test "writeAt accepts a 255-byte destination name" {
    if (comptime !replaceable) return;
    const gpa = std.testing.allocator;
    var box = try scratch(gpa, "name-255");
    defer gpa.free(box.base);
    defer fsx.deleteTree(gpa, fsx.cwd, box.base) catch {};
    defer box.root.deinit();
    try needRenameFlags(box.root.fd);
    var name: [255]u8 = undefined;
    @memset(&name, 'n');
    const dest = name[0..];
    var why: atomic.Why = .{};
    defer why.deinit(gpa);
    const old = atomic.ops.*;
    defer atomic.ops.* = old;
    atomic.ops.openat = recordOpen;
    opened_n = 0;
    opened_len = 0;
    try writeAt(gpa, box.root.fd, dest, "body\n", null, .{ .mode = 0o640 }, dest, &why);
    const body = try readFileAt(gpa, box.root.fd, dest);
    defer gpa.free(body);
    try std.testing.expectEqualStrings("body\n", body);
    try std.testing.expectEqual(@as(u32, 0o640), (try statAt(box.root.fd, dest)).perm());
    try std.testing.expectEqual(@as(usize, 1), opened_n);
    const first = try gpa.dupe(u8, opened_name[0..opened_len]);
    defer gpa.free(first);
    try expectFreshTemp(first, dest);
    try std.testing.expectError(error.NotFound, statAt(box.root.fd, first));
    try writeAt(gpa, box.root.fd, dest, "next\n", null, .{ .mode = 0o640 }, dest, &why);
    const replaced = try readFileAt(gpa, box.root.fd, dest);
    defer gpa.free(replaced);
    try std.testing.expectEqualStrings("next\n", replaced);
    try std.testing.expectEqual(@as(usize, 2), opened_n);
    const second = opened_name[0..opened_len];
    try expectFreshTemp(second, dest);
    try std.testing.expectError(error.NotFound, statAt(box.root.fd, second));
    try std.testing.expectError(error.NotFound, statAt(box.root.fd, first));
    const entries = try list(gpa, box.root.fd);
    defer {
        for (entries) |e| gpa.free(e.name);
        gpa.free(entries);
    }
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings(dest, entries[0].name);
}

test "writeAt leaves a pre-existing .zig-common.new byte for byte" {
    const gpa = std.testing.allocator;
    var box = try scratch(gpa, "keep-temp");
    defer gpa.free(box.base);
    defer fsx.deleteTree(gpa, fsx.cwd, box.base) catch {};
    defer box.root.deinit();
    try needRenameFlags(box.root.fd);
    const sibling = try sys.openat(box.root.fd, ".zig-common.new", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o640);
    try sys.writeAll(sibling, "keep-me\n");
    sys.close(sibling);
    const before = idOf(try statAt(box.root.fd, ".zig-common.new"));
    var why: atomic.Why = .{};
    defer why.deinit(gpa);
    try writeAt(gpa, box.root.fd, "live", "new\n", null, .{ .mode = 0o640 }, "live", &why);
    const kept = try readFileAt(gpa, box.root.fd, ".zig-common.new");
    defer gpa.free(kept);
    try std.testing.expectEqualStrings("keep-me\n", kept);
    try std.testing.expect((try slotAt(box.root.fd, ".zig-common.new")).eql(.{ .present = before }));
    const body = try readFileAt(gpa, box.root.fd, "live");
    defer gpa.free(body);
    try std.testing.expectEqualStrings("new\n", body);
}

test "writeAt of .zig-common.new lands the new bytes" {
    const gpa = std.testing.allocator;
    var box = try scratch(gpa, "temp-name-old");
    defer gpa.free(box.base);
    defer fsx.deleteTree(gpa, fsx.cwd, box.base) catch {};
    defer box.root.deinit();
    try needRenameFlags(box.root.fd);
    const existing = try sys.openat(box.root.fd, ".zig-common.new", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    try sys.writeAll(existing, "old\n");
    sys.close(existing);
    var why: atomic.Why = .{};
    defer why.deinit(gpa);
    try writeAt(gpa, box.root.fd, ".zig-common.new", "new\n", null, .{ .mode = 0o640 }, ".zig-common.new", &why);
    const replaced = try readFileAt(gpa, box.root.fd, ".zig-common.new");
    defer gpa.free(replaced);
    try std.testing.expectEqualStrings("new\n", replaced);
    try std.testing.expectEqual(@as(u32, 0o640), (try statAt(box.root.fd, ".zig-common.new")).perm());

    var fresh = try scratch(gpa, "temp-name-new");
    defer gpa.free(fresh.base);
    defer fsx.deleteTree(gpa, fsx.cwd, fresh.base) catch {};
    defer fresh.root.deinit();
    try writeAt(gpa, fresh.root.fd, ".zig-common.new", "created\n", null, .{ .mode = 0o640 }, ".zig-common.new", &why);
    const created = try readFileAt(gpa, fresh.root.fd, ".zig-common.new");
    defer gpa.free(created);
    try std.testing.expectEqualStrings("created\n", created);
    try std.testing.expectEqual(@as(u32, 0o640), (try statAt(fresh.root.fd, ".zig-common.new")).perm());
}

test "writeAt replaces a mode-0200 file and keeps mode 0200" {
    const gpa = std.testing.allocator;
    var box = try scratch(gpa, "mode-0200");
    defer gpa.free(box.base);
    defer fsx.deleteTree(gpa, fsx.cwd, box.base) catch {};
    defer box.root.deinit();
    try needRenameFlags(box.root.fd);
    const live = try sys.openat(box.root.fd, "live", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    try sys.writeAll(live, "old\n");
    try sys.fchmod(live, 0o200);
    sys.close(live);
    try std.testing.expectEqual(@as(u32, 0o200), (try statAt(box.root.fd, "live")).perm());
    var why: atomic.Why = .{};
    defer why.deinit(gpa);
    try writeAt(gpa, box.root.fd, "live", "new\n", null, .{ .mode = 0o200 }, "live", &why);
    const st = try statAt(box.root.fd, "live");
    try std.testing.expect(st.isReg());
    try std.testing.expectEqual(@as(u32, 0o200), st.perm());
    var zb: [sys.path_max:0]u8 = undefined;
    try std.testing.expect(linux.errno(linux.fchmodat(box.root.fd, (try sys.z(&zb, "live")).ptr, 0o644)) == .SUCCESS);
    const body = try readFileAt(gpa, box.root.fd, "live");
    defer gpa.free(body);
    try std.testing.expectEqualStrings("new\n", body);
}

test "writeAt rejects an absolute metadata name and leaves that file" {
    const gpa = std.testing.allocator;
    var box = try scratch(gpa, "meta-abs");
    defer gpa.free(box.base);
    defer fsx.deleteTree(gpa, fsx.cwd, box.base) catch {};
    defer box.root.deinit();
    const outside = try std.fmt.allocPrint(gpa, "{s}-out", .{box.base});
    defer gpa.free(outside);
    const ofd = try sys.openat(fsx.cwd, outside, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    try sys.writeAll(ofd, "OUTSIDE\n");
    try sys.fchmod(ofd, 0o701);
    sys.close(ofd);
    defer sys.unlinkat(fsx.cwd, outside, 0) catch {};
    const before = try fsx.statAt(fsx.cwd, outside, false);
    try std.testing.expectEqual(@as(u32, 0o701), before.perm());
    const meta_fd = try sys.openat(fsx.cwd, outside, .{ .NOFOLLOW = true, .NONBLOCK = true }, 0);
    defer sys.close(meta_fd);
    var inner: atomic.Why = .{};
    defer inner.deinit(gpa);
    const metadata = try atomic.readMetadataFd(gpa, meta_fd, "outside", &inner);
    defer metadata.deinit(gpa);
    var why: atomic.Why = .{};
    defer why.deinit(gpa);
    const escaped = [_][]const u8{ outside, "..", "out/side" };
    for (escaped) |name| {
        try std.testing.expectError(error.InvalidArgument, writeAt(gpa, box.root.fd, "live", "new\n", metadata, .{
            .metadata_at = .{ .dir = box.root.fd, .name = name, .label = "outside" },
        }, "live", &why));
    }
    const after = try fsx.statAt(fsx.cwd, outside, false);
    try std.testing.expect(idOf(before).eql(idOf(after)));
    try std.testing.expectEqual(@as(u32, 0o701), after.perm());
    try std.testing.expectEqual(before.size, after.size);
    const opened = try fsx.openRegular(fsx.cwd, outside, false);
    defer sys.close(opened.fd);
    const body = try fsx.readAll(gpa, opened.fd, 32);
    defer gpa.free(body);
    try std.testing.expectEqualStrings("OUTSIDE\n", body);
    try std.testing.expectError(error.NotFound, statAt(box.root.fd, "live"));
    const entries = try list(gpa, box.root.fd);
    defer {
        for (entries) |e| gpa.free(e.name);
        gpa.free(entries);
    }
    try std.testing.expectEqual(@as(usize, 0), entries.len);
}

test "fchmodAt changes a mode-0200 file" {
    const gpa = std.testing.allocator;
    var box = try scratch(gpa, "chmod-0200");
    defer gpa.free(box.base);
    defer fsx.deleteTree(gpa, fsx.cwd, box.base) catch {};
    defer box.root.deinit();
    const file = try sys.openat(box.root.fd, "live", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    try sys.fchmod(file, 0o200);
    sys.close(file);
    const before = try statAt(box.root.fd, "live");
    try std.testing.expectEqual(@as(u32, 0o200), before.perm());
    try fchmodAt(box.root.fd, "live", 0o640);
    const after = try statAt(box.root.fd, "live");
    try std.testing.expect(after.isReg());
    try std.testing.expect(idOf(before).eql(idOf(after)));
    try std.testing.expectEqual(@as(u32, 0o640), after.perm());

    _ = linux.symlinkat("live", box.root.fd, "link");
    try std.testing.expectError(error.SymLink, fchmodAt(box.root.fd, "link", 0o777));
    try std.testing.expectEqual(@as(u32, 0o640), (try statAt(box.root.fd, "live")).perm());
}

test "fchmodAt changes a fifo without blocking" {
    const gpa = std.testing.allocator;
    var box = try scratch(gpa, "chmod-fifo");
    defer gpa.free(box.base);
    defer fsx.deleteTree(gpa, fsx.cwd, box.base) catch {};
    defer box.root.deinit();
    try std.testing.expect(linux.errno(linux.mknodat(box.root.fd, "fifo", linux.S.IFIFO | 0o644, 0)) == .SUCCESS);
    const pid: isize = @bitCast(linux.fork());
    if (pid < 0) return error.Unexpected;
    if (pid == 0) {
        const rc = struct {
            fn run(dir: fd_t) u8 {
                fchmodAt(dir, "fifo", 0o600) catch return 2;
                const got = statAt(dir, "fifo") catch return 3;
                if (got.mode & linux.S.IFMT != linux.S.IFIFO) return 5;
                if (got.perm() != 0o600) return 4;
                return 0;
            }
        }.run(box.root.fd);
        linux.exit_group(rc);
    }
    var status: i32 = 0;
    var waits: u32 = 0;
    var finished = false;
    while (waits < 200) : (waits += 1) {
        const rc = linux.wait4(@intCast(pid), &status, linux.W.NOHANG, null);
        if (linux.errno(rc) == .SUCCESS and rc != 0) {
            finished = true;
            break;
        }
        var ts: linux.timespec = .{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
        _ = linux.nanosleep(&ts, null);
    }
    if (!finished) {
        _ = linux.kill(@intCast(pid), .KILL);
        while (linux.errno(linux.wait4(@intCast(pid), &status, 0, null)) == .INTR) {}
        return error.Timeout;
    }
    try std.testing.expect(linux.W.IFEXITED(@bitCast(status)));
    try std.testing.expectEqual(@as(u8, 0), linux.W.EXITSTATUS(@bitCast(status)));
    const st = try statAt(box.root.fd, "fifo");
    try std.testing.expect(st.mode & linux.S.IFMT == linux.S.IFIFO);
    try std.testing.expectEqual(@as(u32, 0o600), st.perm());
}

test "an allocation failure does not leave an unlogged rename" {
    const gpa = std.testing.allocator;
    var box = try scratch(gpa, "oom-rename");
    defer gpa.free(box.base);
    defer fsx.deleteTree(gpa, fsx.cwd, box.base) catch {};
    defer box.root.deinit();
    try needRenameFlags(box.root.fd);
    const src = try sys.openat(box.root.fd, "src", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    try sys.writeAll(src, "SRC\n");
    sys.close(src);
    const src_id = idOf(try statAt(box.root.fd, "src"));
    const test_support = @import("test_support.zig");
    for (0..4) |fail_index| {
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index });
        var log = Log.init(failing.allocator());
        defer log.deinit();
        const before = try test_support.fdCount(gpa);
        if (commitRename(failing.allocator(), box.root.fd, "src", src_id, box.root.fd, "dst", .absent, .noreplace, &log)) |_| {
            try std.testing.expectEqual(@as(usize, 1), log.items.items.len);
            try log.undo();
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try log.undo();
        }
        try std.testing.expect((try slotAt(box.root.fd, "src")).eql(.{ .present = src_id }));
        try std.testing.expect(try slotAt(box.root.fd, "dst") == .absent);
        const body = try readFileAt(gpa, box.root.fd, "src");
        defer gpa.free(body);
        try std.testing.expectEqualStrings("SRC\n", body);
        try std.testing.expectEqual(before, try test_support.fdCount(gpa));
    }
}

test "an allocation failure does not leave an unlogged exchange" {
    const gpa = std.testing.allocator;
    var box = try scratch(gpa, "oom-exchange");
    defer gpa.free(box.base);
    defer fsx.deleteTree(gpa, fsx.cwd, box.base) catch {};
    defer box.root.deinit();
    try needRenameFlags(box.root.fd);
    const src = try sys.openat(box.root.fd, "src", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    try sys.writeAll(src, "SRC\n");
    sys.close(src);
    const dst = try sys.openat(box.root.fd, "dst", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    try sys.writeAll(dst, "DST\n");
    sys.close(dst);
    const src_id = idOf(try statAt(box.root.fd, "src"));
    const dst_id = idOf(try statAt(box.root.fd, "dst"));
    const test_support = @import("test_support.zig");
    // Each index. Past the last allocation the exchange lands and undo restores it.
    for (0..8) |fail_index| {
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index });
        var log = Log.init(failing.allocator());
        defer log.deinit();
        const before = try test_support.fdCount(gpa);
        if (commitRename(failing.allocator(), box.root.fd, "src", src_id, box.root.fd, "dst", .{ .present = dst_id }, .exchange, &log)) |_| {
            try std.testing.expectEqual(@as(usize, 1), log.items.items.len);
            try log.undo();
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try log.undo();
        }
        try std.testing.expect((try slotAt(box.root.fd, "src")).eql(.{ .present = src_id }));
        try std.testing.expect((try slotAt(box.root.fd, "dst")).eql(.{ .present = dst_id }));
        const src_body = try readFileAt(gpa, box.root.fd, "src");
        defer gpa.free(src_body);
        try std.testing.expectEqualStrings("SRC\n", src_body);
        const dst_body = try readFileAt(gpa, box.root.fd, "dst");
        defer gpa.free(dst_body);
        try std.testing.expectEqualStrings("DST\n", dst_body);
        try std.testing.expectEqual(before, try test_support.fdCount(gpa));
    }
}

test "a bad metadata name creates no temporary" {
    if (comptime !replaceable) return;
    const gpa = std.testing.allocator;
    var box = try scratch(gpa, "meta-notemp");
    defer gpa.free(box.base);
    defer fsx.deleteTree(gpa, fsx.cwd, box.base) catch {};
    defer box.root.deinit();
    const meta = try sys.openat(box.root.fd, "meta", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    try sys.writeAll(meta, "meta\n");
    sys.close(meta);
    const meta_fd = try sys.openat(box.root.fd, "meta", .{ .NOFOLLOW = true, .NONBLOCK = true }, 0);
    defer sys.close(meta_fd);
    var inner: atomic.Why = .{};
    defer inner.deinit(gpa);
    const metadata = try atomic.readMetadataFd(gpa, meta_fd, "meta", &inner);
    defer metadata.deinit(gpa);
    const old = atomic.ops.*;
    defer atomic.ops.* = old;
    atomic.ops.openat = recordOpen;
    var why: atomic.Why = .{};
    defer why.deinit(gpa);
    opened_n = 0;
    opened_len = 0;
    try std.testing.expectError(error.InvalidArgument, writeAt(gpa, box.root.fd, "live", "new\n", metadata, .{
        .metadata_at = .{ .dir = box.root.fd, .name = "out/side", .label = "outside" },
    }, "live", &why));
    try std.testing.expectEqual(@as(usize, 0), opened_n);
    try std.testing.expectError(error.NotFound, statAt(box.root.fd, "live"));
    const entries = try list(gpa, box.root.fd);
    defer {
        for (entries) |e| gpa.free(e.name);
        gpa.free(entries);
    }
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("meta", entries[0].name);
}
