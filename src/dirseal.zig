//! A directory that is not owner-writable is made so for one rewrite or
//! rename. On a filesystem where chmod replaces an access list, the mode
//! put back afterwards does not put the list back. The mode and the lists
//! are written to a journal beside the directory before the write bit is
//! added, and the directory is flushed only after both are restored.
//!
//! The journal of directory `NAME` is `.NAME.ebsr-seal` in its parent,
//! created with mode 0600. It records that directory's device and inode.
//! A journal is read back only when it is a regular file, not reached
//! through a symlink, owned by the effective user, with one hard link and
//! no write bit for group or others, and only the permission bits (07777)
//! of its mode are restored, and only onto the inode it recorded. Any other
//! file of that name, or the right file aimed at a different directory, is
//! neither applied nor removed: the call returns `error.Refused` and names
//! it, because a user with write access to the parent could otherwise grant
//! themselves access to the directory.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const fsx = @import("fsx.zig");
const atomic = @import("atomic.zig");
const pytext = @import("pytext.zig");
const Allocator = std.mem.Allocator;

/// Refused, with the reason in the caller's `why`, or out of memory.
pub const Error = error{ Refused, OutOfMemory };

const default_acl = "system.posix_acl_default";

/// When a seal's journal and directory are flushed. `each` flushes them
/// as the seal is armed and committed, so a crash leaves a journal that
/// restores the directory. `deferred` skips those flushes for a private
/// tree that its caller flushes once before anyone else can see it.
pub const Flush = enum { each, deferred };

/// The mode and access lists recorded before a directory was made
/// owner-writable. `name` is the journal's basename in the parent.
pub const Ticket = struct {
    mode: u32,
    acls: atomic.Acls,
    name: []const u8,
    a: Allocator,
    live: bool = true,
    flush: Flush = .each,

    /// Free the lists and the journal name. The journal file stays.
    pub fn deinit(self: *Ticket) void {
        if (!self.live) return;
        self.live = false;
        self.acls.deinit(self.a);
        if (self.name.len > 0) self.a.free(self.name);
        self.name = "";
    }
};

/// Open a directory without following its final component, supporting paths
/// longer than `PATH_MAX` by walking components from `/` or `.`.
pub fn openDirLong(path: []const u8, follow_last: bool) sys.Error!sys.fd_t {
    if (path.len == 0) return error.NotFound;
    if (std.mem.eql(u8, path, "/")) return fsx.openDir(fsx.cwd, "/", false);
    if (path.len < sys.path_max) return fsx.openDir(fsx.cwd, path, follow_last);
    const absolute = path[0] == '/';
    var fd = try fsx.openDir(fsx.cwd, if (absolute) "/" else ".", false);
    errdefer sys.close(fd);
    var i: usize = if (absolute) 1 else 0;
    while (i < path.len) {
        while (i < path.len and path[i] == '/') i += 1;
        if (i >= path.len) break;
        const start = i;
        while (i < path.len and path[i] != '/') i += 1;
        const comp = path[start..i];
        if (comp.len == 0 or std.mem.eql(u8, comp, ".")) continue;
        var j = i;
        while (j < path.len and path[j] == '/') j += 1;
        const last = j >= path.len;
        const next = try fsx.openDir(fd, comp, follow_last or !last);
        sys.close(fd);
        fd = next;
    }
    return fd;
}

/// `fd` is the directory, opened by the caller, and `parent` is the
/// directory that holds it. Both stay open. Null when `fd` is already
/// owner-writable and no journal names it.
pub fn arm(a: Allocator, fd: sys.fd_t, parent: sys.fd_t, name: []const u8, path: []const u8, why: *[]const u8) Error!?Ticket {
    return armWith(a, fd, parent, name, path, .each, why);
}

/// `arm`, flushing the journal and the directories as `flush` says. The
/// ticket carries `flush` to `commit`.
pub fn armWith(a: Allocator, fd: sys.fd_t, parent: sys.fd_t, name: []const u8, path: []const u8, flush: Flush, why: *[]const u8) Error!?Ticket {
    if (escapes(name)) {
        why.* = "a seal name escapes its directory";
        return error.Refused;
    }
    const info = fsx.fstat(fd) catch |err| return osFail(a, err, path, why);
    if (!info.isDir()) {
        why.* = "a sealed directory is not a directory";
        return error.Refused;
    }
    if (try load(a, parent, name, path, fd, why)) |loaded| {
        var got = loaded;
        got.flush = flush;
        if (info.perm() & 0o200 == 0) {
            const parent_path = std.fs.path.dirname(path) orelse "/";
            _ = restoreOwnJournal(a, parent, parent_path, why) catch |err| {
                var drop = got;
                drop.deinit();
                return err;
            };
            flushAt(a, flush, parent, parent_path, why) catch |err| {
                var drop = got;
                drop.deinit();
                return err;
            };
            chmodAt(a, fd, info.perm() | 0o300, path, why) catch |err| {
                var drop = got;
                drop.deinit();
                return err;
            };
        }
        return got;
    }
    if (info.perm() & 0o200 != 0) return null;
    try requireNamedInode(a, parent, name, path, info, why);
    const acls = readDirectory(a, fd, path, why) catch |err| return err;
    const body = formatSeal(a, info.perm(), info.dev, info.ino, acls) catch |err| {
        acls.deinit(a);
        return err;
    };
    defer a.free(body);
    const journal = sealFileName(a, name) catch |err| {
        acls.deinit(a);
        return err;
    };
    var held = prepareParent(a, parent, path, why) catch |err| {
        acls.deinit(a);
        a.free(journal);
        return err;
    };
    writeJournal(a, parent, journal, body, held == null, flush, path, why) catch |err| {
        acls.deinit(a);
        a.free(journal);
        if (held) |*h| h.release(why) catch {};
        return err;
    };
    if (held) |*h| h.release(why) catch |err| {
        acls.deinit(a);
        a.free(journal);
        unlinkAt(parent, journal);
        return err;
    };
    chmodAt(a, fd, info.perm() | 0o300, path, why) catch |err| {
        acls.deinit(a);
        unlinkAt(parent, journal);
        a.free(journal);
        return err;
    };
    return .{ .mode = info.perm(), .acls = acls, .name = journal, .a = a, .flush = flush };
}

/// Write `acls` onto `fd` without changing its mode.
pub fn writeListsBack(a: Allocator, fd: sys.fd_t, acls: atomic.Acls, path: []const u8, why: *[]const u8) Error!void {
    return writeLists(a, fd, acls, path, why);
}

/// Flush `fd` through the access-list operations a test can replace.
pub fn syncFd(fd: sys.fd_t, path: []const u8, why: *[]const u8) Error!void {
    return fsyncAt(std.heap.page_allocator, fd, path, why);
}

/// Put the mode back, then write the recorded lists where they differ.
/// The mode goes first: on GPFS and NFSv4 an unlisted ACL is a view
/// derived from the mode, and comparing it under the temporary writable
/// mode would write it as a stored ACL that cannot be removed again. A
/// list write that recomputes the mode (a POSIX mask) gets the mode put
/// back and the lists written once more.
pub fn restore(a: Allocator, fd: sys.fd_t, ticket: *Ticket, path: []const u8, why: *[]const u8) Error!void {
    try chmodAt(a, fd, ticket.mode, path, why);
    try writeLists(a, fd, ticket.acls, path, why);
    var st = fsx.fstat(fd) catch |err| return osFail(a, err, path, why);
    if (st.perm() != ticket.mode) {
        try chmodAt(a, fd, ticket.mode, path, why);
        try writeLists(a, fd, ticket.acls, path, why);
        st = fsx.fstat(fd) catch |err| return osFail(a, err, path, why);
    }
    if (st.perm() != ticket.mode) {
        why.* = "the mode of a sealed directory did not round-trip";
        return error.Refused;
    }
}

/// Restore `ticket`, flush `fd`, and remove the journal from `parent`.
/// A failed flush leaves the journal. `ticket` is freed on every path.
pub fn commit(a: Allocator, fd: sys.fd_t, parent: sys.fd_t, ticket: *Ticket, path: []const u8, why: *[]const u8) Error!void {
    defer ticket.deinit();
    try restore(a, fd, ticket, path, why);
    try flushAt(a, ticket.flush, fd, path, why);
    const parent_path = std.fs.path.dirname(path) orelse "/";
    try dropJournal(a, parent, parent_path, ticket.name, ticket.flush, why);
}

/// Open `path` without following its final component. Null when the
/// directory is already owner-writable and has no journal. The hold owns
/// both descriptors.
pub const Hold = struct {
    fd: sys.fd_t,
    parent: sys.fd_t,
    ticket: Ticket,
    a: Allocator,

    /// Restore the mode and access lists, flush the directory, drop the
    /// journal, and close both descriptors.
    pub fn finish(self: *Hold, path: []const u8, why: *[]const u8) Error!void {
        defer self.abandon();
        try commit(self.a, self.fd, self.parent, &self.ticket, path, why);
    }

    /// Close both descriptors and free the ticket. The journal file stays.
    pub fn abandon(self: *Hold) void {
        self.ticket.deinit();
        if (self.fd >= 0) sys.close(self.fd);
        self.fd = -1;
        if (self.parent >= 0) sys.close(self.parent);
        self.parent = -1;
    }
};

/// When `path` is not owner-writable, or a journal names it, hold it.
pub fn holdDirectory(a: Allocator, path: []const u8, why: *[]const u8) Error!?Hold {
    const up = parentOf(path) orelse {
        why.* = "a sealed directory has no parent";
        return error.Refused;
    };
    if (escapes(up.name)) {
        why.* = "a seal name escapes its directory";
        return error.Refused;
    }
    const fd = openNoFollow(path) catch |err| return osFail(a, err, path, why);
    const parent = openNoFollow(up.dir) catch |err| {
        sys.close(fd);
        return osFail(a, err, up.dir, why);
    };
    const ticket = arm(a, fd, parent, up.name, path, why) catch |err| {
        sys.close(fd);
        sys.close(parent);
        return err;
    };
    if (ticket) |got| return .{ .fd = fd, .parent = parent, .ticket = got, .a = a };
    sys.close(fd);
    sys.close(parent);
    return null;
}

/// Replace the file `path` inside `dir`, preserving an existing file's
/// access lists, and do not flush `dir`. The caller flushes `dir` after
/// its own lists are restored.
pub fn writeHeld(a: Allocator, dir: sys.fd_t, path: []const u8, data: []const u8, step: []const u8, faults: atomic.Faults, why: *[]const u8) Error!void {
    const base = std.fs.path.basename(path);
    if (escapes(base)) {
        why.* = "a seal name escapes its directory";
        return error.Refused;
    }
    var meta: ?atomic.Metadata = null;
    var opened_perm: ?u32 = null;
    defer if (meta) |m| m.deinit(a);
    // NONBLOCK: a FIFO of that name does not hold the open.
    // NOCTTY: the open does not acquire a controlling terminal.
    if (sys.openat(dir, base, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true, .NOCTTY = true }, 0)) |src| {
        defer sys.close(src);
        const info = fsx.fstat(src) catch |err| return osFail(a, err, path, why);
        if (info.isLink()) {
            why.* = try a.print("refusing to replace a symlink: {s}", .{path});
            return error.Refused;
        }
        // A path stat can name a different inode than this descriptor.
        opened_perm = info.perm();
        if (info.isReg()) {
            var inner: atomic.Why = .{};
            const acls = atomic.readAcls(a, src, &inner) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                why.* = if (inner.msg.len > 0) inner.msg else "cannot read access metadata";
                if (inner.msg.len == 0) inner.deinit(a);
                return error.Refused;
            };
            inner.deinit(a);
            meta = .{ .info = info, .acls = acls };
        }
    } else |err| switch (err) {
        error.NotFound => {},
        else => return osFail(a, err, path, why),
    }
    const mode: u32 = opened_perm orelse atomic.fileMode(path);
    const tmp = std.fmt.allocPrint(a, ".{s}.{d}.{d}.held", .{ base, linux.getpid(), nextStamp() }) catch return error.OutOfMemory;
    defer a.free(tmp);
    const write_step = std.fmt.allocPrint(a, "{s}.write", .{step}) catch return error.OutOfMemory;
    defer a.free(write_step);
    if (faults.fails(write_step)) return injected(a, write_step, why);
    const fd = sys.openat(dir, tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true }, 0o600) catch |err| return osFail(a, err, path, why);
    atomic.ops.created(fd);
    var open = true;
    var renamed = false;
    defer if (open) sys.close(fd);
    errdefer if (!renamed) unlinkAt(dir, tmp);
    // write(2) clears the set-user-ID bit, and clears the set-group-ID bit
    // when the group-execute bit is set, unless the process holds CAP_FSETID.
    sys.writeAll(fd, data) catch |err| return osFail(a, err, path, why);
    if (meta) |m| {
        try restoreFile(a, fd, m, path, why);
    } else {
        sys.fchmod(fd, @intCast(mode)) catch |err| return osFail(a, err, path, why);
    }
    const sync_step = std.fmt.allocPrint(a, "{s}.fsync", .{step}) catch return error.OutOfMemory;
    defer a.free(sync_step);
    if (faults.fails(sync_step)) return injected(a, sync_step, why);
    try fsyncAt(a, fd, path, why);
    open = false;
    closeOnce(fd) catch |err| return osFail(a, err, path, why);
    const rename_step = std.fmt.allocPrint(a, "{s}.rename", .{step}) catch return error.OutOfMemory;
    defer a.free(rename_step);
    if (faults.fails(rename_step)) return injected(a, rename_step, why);
    sys.renameat(dir, tmp, dir, base) catch |err| return osFail(a, err, path, why);
    renamed = true;
}

/// Apply the journal `parent` holds for `name` onto `fd`, and flush `fd`.
/// The journal stays. False when there is no journal.
pub fn restoreNamed(a: Allocator, fd: sys.fd_t, parent: sys.fd_t, name: []const u8, path: []const u8, why: *[]const u8) Error!bool {
    var ticket = (try load(a, parent, name, path, fd, why)) orelse return false;
    defer ticket.deinit();
    const st = fsx.fstat(fd) catch |err| return osFail(a, err, path, why);
    if (st.perm() & 0o200 == 0) try chmodAt(a, fd, st.perm() | 0o300, path, why);
    try restore(a, fd, &ticket, path, why);
    try fsyncAt(a, fd, path, why);
    return true;
}

/// Unlink the journal of `name` from `parent` and flush `parent` once its
/// own lists, when it has a journal, are restored.
pub fn dropNamed(a: Allocator, parent: sys.fd_t, name: []const u8, parent_path: []const u8, why: *[]const u8) Error!void {
    const journal = try sealFileName(a, name);
    defer a.free(journal);
    try dropJournal(a, parent, parent_path, journal, .each, why);
}

/// Flush `fd`. When a journal names `path`, restore that journal first.
pub fn flushRestored(a: Allocator, fd: sys.fd_t, path: []const u8, why: *[]const u8) Error!void {
    const up = parentOf(path) orelse return fsyncAt(a, fd, path, why);
    const parent = openNoFollow(up.dir) catch |err| return osFail(a, err, up.dir, why);
    defer sys.close(parent);
    if (try load(a, parent, up.name, path, fd, why)) |got| {
        var ticket = got;
        const st = fsx.fstat(fd) catch |err| {
            ticket.deinit();
            return osFail(a, err, path, why);
        };
        if (st.perm() & 0o200 == 0) {
            _ = restoreOwnJournal(a, parent, up.dir, why) catch |err| {
                ticket.deinit();
                return err;
            };
            fsyncAt(a, parent, up.dir, why) catch |err| {
                ticket.deinit();
                return err;
            };
            chmodAt(a, fd, st.perm() | 0o300, path, why) catch |err| {
                ticket.deinit();
                return err;
            };
        }
        return commit(a, fd, parent, &ticket, path, why);
    }
    try fsyncAt(a, fd, path, why);
}

/// Restore every journal under `root`, deepest first, then the journal of
/// `root` itself. A seal named `.` or `..` is refused. A final symlink is
/// not followed.
pub fn finishTree(a: Allocator, root: []const u8, why: *[]const u8) Error!void {
    const fd = openNoFollow(root) catch |err| return osFail(a, err, root, why);
    defer sys.close(fd);
    var found: std.ArrayList([]const u8) = .empty;
    defer {
        for (found.items) |p| a.free(p);
        found.deinit(a);
    }
    const dir_buf = a.alignedAlloc(u8, .@"8", 64 * 1024) catch return error.OutOfMemory;
    defer a.free(dir_buf);
    var first_err: ?Error = null;
    try collect(a, fd, dir_buf, root, &found, &first_err, why);
    var first_why: []const u8 = if (first_err != null) why.* else "";
    std.mem.sort([]const u8, found.items, {}, deeper);
    for (found.items) |p| {
        var one: []const u8 = "";
        finishPath(a, p, &one) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (first_err == null) {
                first_err = err;
                first_why = one;
            }
            continue;
        };
    }
    var root_why: []const u8 = "";
    finishPath(a, root, &root_why) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (first_err == null) {
            first_err = err;
            first_why = root_why;
        }
    };
    if (first_err) |err| {
        why.* = first_why;
        return err;
    }
}

/// Restore the journal of `path` when one is present, and flush `path`.
pub fn finishPath(a: Allocator, path: []const u8, why: *[]const u8) Error!void {
    const up = parentOf(path) orelse return;
    if (escapes(up.name)) {
        why.* = "a seal name escapes its directory";
        return error.Refused;
    }
    const fd = openNoFollow(path) catch |err| return osFail(a, err, path, why);
    defer sys.close(fd);
    const parent = openNoFollow(up.dir) catch |err| return osFail(a, err, up.dir, why);
    defer sys.close(parent);
    const applied = try restoreNamed(a, fd, parent, up.name, path, why);
    if (applied) try dropNamed(a, parent, up.name, up.dir, why);
}

fn deeper(_: void, left: []const u8, right: []const u8) bool {
    if (left.len != right.len) return left.len > right.len;
    return std.mem.order(u8, left, right) == .lt;
}

fn collect(a: Allocator, fd: sys.fd_t, dir_buf: []align(8) u8, dir_path: []const u8, found: *std.ArrayList([]const u8), first_err: *?Error, why: *[]const u8) Error!void {
    var subs: std.ArrayList([]const u8) = .empty;
    defer {
        for (subs.items) |p| a.free(p);
        subs.deinit(a);
    }
    {
        var it = fsx.DirIter.initBorrowed(fd, dir_buf);
        while (true) {
            const entry = it.next() catch |err| return osFail(a, err, dir_path, why);
            const item = entry orelse break;
            if (item.name.len == 0 or std.mem.eql(u8, item.name, ".") or std.mem.eql(u8, item.name, "..")) continue;
            if (sealedBase(item.name)) |base| {
                if (escapes(base)) {
                    if (first_err.* == null) {
                        why.* = "a seal name escapes its directory";
                        first_err.* = error.Refused;
                    }
                    continue;
                }
                const flags: u32 = linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT | linux.AT.STATX_DONT_SYNC;
                const st = fsx.statAtFlags(fd, base, flags, fsx.type_statx_mask) catch |err| {
                    if (err == error.NotFound) continue;
                    if (first_err.* == null) {
                        const child = std.fs.path.join(a, &.{ dir_path, base }) catch return error.OutOfMemory;
                        defer a.free(child);
                        const ferr = osFail(a, err, child, why);
                        if (ferr == error.OutOfMemory) return error.OutOfMemory;
                        first_err.* = ferr;
                    }
                    continue;
                };
                if (st.isLink() or !st.isDir()) continue;
                const child = std.fs.path.join(a, &.{ dir_path, base }) catch return error.OutOfMemory;
                found.append(a, child) catch return error.OutOfMemory;
                continue;
            }
            // Skip non-directories immediately when getdents64 reports d_type,
            // avoiding O(files) statx RPCs on GPFS/Lustre/NFS during finishTree.
            const is_dir = switch (item.type) {
                fsx.DT.DIR => true,
                fsx.DT.REG, fsx.DT.LNK, fsx.DT.FIFO, fsx.DT.CHR, fsx.DT.BLK, fsx.DT.SOCK => false,
                else => blk: {
                    const flags: u32 = linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT | linux.AT.STATX_DONT_SYNC;
                    const st = fsx.statAtFlags(fd, item.name, flags, fsx.type_statx_mask) catch |err| {
                        if (err == error.NotFound) continue;
                        const child = std.fs.path.join(a, &.{ dir_path, item.name }) catch return error.OutOfMemory;
                        defer a.free(child);
                        return osFail(a, err, child, why);
                    };
                    break :blk st.isDir() and !st.isLink();
                },
            };
            if (!is_dir) continue;
            const child = std.fs.path.join(a, &.{ dir_path, item.name }) catch return error.OutOfMemory;
            subs.append(a, child) catch return error.OutOfMemory;
        }
    }
    for (subs.items) |child| {
        const sub = openAt(fd, child) catch |err| return osFail(a, err, child, why);
        defer sys.close(sub);
        try collect(a, sub, dir_buf, child, found, first_err, why);
    }
}

fn openAt(dir: sys.fd_t, path: []const u8) sys.Error!sys.fd_t {
    const base = std.fs.path.basename(path);
    return sys.openat(dir, base, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
}

const ParentHold = struct {
    a: Allocator,
    parent_fd: sys.fd_t,
    gfd: sys.fd_t,
    ticket: Ticket,
    path: []const u8,

    fn release(self: *ParentHold, why: *[]const u8) Error!void {
        defer {
            self.ticket.deinit();
            if (self.gfd >= 0) sys.close(self.gfd);
            self.gfd = -1;
        }
        try commit(self.a, self.parent_fd, self.gfd, &self.ticket, self.path, why);
    }
};

fn prepareParent(a: Allocator, parent_fd: sys.fd_t, child_path: []const u8, why: *[]const u8) Error!?ParentHold {
    const parent = parentOf(child_path) orelse return null;
    const st = fsx.fstat(parent_fd) catch |err| return osFail(a, err, parent.dir, why);
    const up = parentOf(parent.dir) orelse {
        if (st.perm() & 0o200 == 0) {
            why.* = "a sealed directory has no parent";
            return error.Refused;
        }
        return null;
    };
    if (st.perm() & 0o200 != 0) return null;
    const gfd = openNoFollow(up.dir) catch |err| return osFail(a, err, up.dir, why);
    const ticket = arm(a, parent_fd, gfd, up.name, parent.dir, why) catch |err| {
        sys.close(gfd);
        return err;
    };
    if (ticket == null) {
        sys.close(gfd);
        return null;
    }
    return .{
        .a = a,
        .parent_fd = parent_fd,
        .gfd = gfd,
        .ticket = ticket.?,
        .path = parent.dir,
    };
}

fn refuseUnbound(why: *[]const u8) Error {
    why.* = "a seal journal does not name this directory";
    return error.Refused;
}

/// `parent`/`name` must still be the directory inode `expect` came from.
fn requireNamedInode(a: Allocator, parent: sys.fd_t, name: []const u8, path: []const u8, expect: fsx.Stat, why: *[]const u8) Error!void {
    if (escapes(name)) {
        why.* = "a seal name escapes its directory";
        return error.Refused;
    }
    const opened = sys.openat(parent, name, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0) catch |err| return osFail(a, err, path, why);
    defer sys.close(opened);
    const named = fsx.fstat(opened) catch |err| return osFail(a, err, path, why);
    if (named.isLink() or !named.isDir() or named.dev != expect.dev or named.ino != expect.ino) return refuseUnbound(why);
}

fn requireBound(a: Allocator, dir_fd: sys.fd_t, parent: sys.fd_t, name: []const u8, path: []const u8, dev: u64, ino: u64, why: *[]const u8) Error!void {
    const st = fsx.fstat(dir_fd) catch |err| return osFail(a, err, path, why);
    if (st.isLink() or !st.isDir() or st.dev != dev or st.ino != ino) return refuseUnbound(why);
    try requireNamedInode(a, parent, name, path, st, why);
}

fn load(a: Allocator, parent: sys.fd_t, name: []const u8, path: []const u8, dir_fd: sys.fd_t, why: *[]const u8) Error!?Ticket {
    const journal = try sealFileName(a, name);
    // NONBLOCK: a FIFO of that name does not hold the open.
    const fd = sys.openat(parent, journal, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true }, 0) catch |err| switch (err) {
        error.NotFound => {
            a.free(journal);
            return null;
        },
        else => |e| {
            a.free(journal);
            return osFail(a, e, path, why);
        },
    };
    defer sys.close(fd);
    const st = fsx.fstat(fd) catch |err| {
        a.free(journal);
        return osFail(a, err, path, why);
    };
    if (journalRefusal(st, linux.geteuid())) |reason| {
        defer a.free(journal);
        why.* = std.fmt.allocPrint(a, "the journal {s} beside {s} is not a seal this user wrote ({s}); it is left in place and not applied: check it and remove it", .{ journal, path, reason }) catch return error.OutOfMemory;
        return error.Refused;
    }
    const text = fsx.readAll(a, fd, 1 << 20) catch |err| {
        a.free(journal);
        return osFail(a, err, path, why);
    };
    defer a.free(text);
    const parsed = parseSeal(a, text, why) catch |err| {
        a.free(journal);
        return err;
    };
    requireBound(a, dir_fd, parent, name, path, parsed.dev, parsed.ino, why) catch |err| {
        parsed.acls.deinit(a);
        a.free(journal);
        return err;
    };
    return .{ .mode = parsed.mode, .acls = parsed.acls, .name = journal, .a = a };
}

/// Why a journal is not honoured, or null when it is. The journal sits in
/// the parent of the directory it names, and its content becomes that
/// directory's mode and access lists. Someone else with write access to the
/// parent can put a file of that name there, so a journal counts only when
/// it is what `writeJournal` leaves: a regular file of the effective user,
/// with one link, that neither group nor others can write.
fn journalRefusal(st: fsx.Stat, euid: linux.uid_t) ?[]const u8 {
    if (!st.isReg()) return "it is not a regular file";
    if (st.uid != euid) return "another user owns it";
    if (st.nlink != 1) return "it has more than one hard link";
    if (st.perm() & 0o022 != 0) return "group or others can write it";
    return null;
}

fn formatSeal(a: Allocator, mode: u32, dev: u64, ino: u64, acls: atomic.Acls) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.print(a, "ebsr-seal 2\nmode {d}\ndev {d}\nino {d}\n", .{ mode, dev, ino });
    const hexdigits = "0123456789abcdef";
    for (acls.present, 0..) |present, i| {
        if (present) |value| {
            try out.print(a, "{d} ", .{i});
            for (value) |byte| {
                try out.append(a, hexdigits[byte >> 4]);
                try out.append(a, hexdigits[byte & 0xf]);
            }
            try out.append(a, '\n');
        } else try out.print(a, "{d} -\n", .{i});
    }
    return out.toOwnedSlice(a) catch return error.OutOfMemory;
}

fn parseSeal(a: Allocator, text: []const u8, why: *[]const u8) Error!struct { mode: u32, dev: u64, ino: u64, acls: atomic.Acls } {
    var acls: atomic.Acls = .{};
    errdefer acls.deinit(a);
    var lines = std.mem.splitScalar(u8, text, '\n');
    if (!std.mem.eql(u8, lines.next() orelse "", "ebsr-seal 2")) {
        why.* = "a sealed directory journal is unreadable";
        return error.Refused;
    }
    const mode_line = lines.next() orelse "";
    const mode_text = if (std.mem.startsWith(u8, mode_line, "mode ")) mode_line["mode ".len..] else "";
    const mode = std.fmt.parseInt(u32, std.mem.trim(u8, mode_text, " \r"), 10) catch {
        why.* = "a sealed directory journal is unreadable";
        return error.Refused;
    };
    const dev_line = lines.next() orelse "";
    const dev_text = if (std.mem.startsWith(u8, dev_line, "dev ")) dev_line["dev ".len..] else "";
    const dev = std.fmt.parseInt(u64, std.mem.trim(u8, dev_text, " \r"), 10) catch {
        why.* = "a sealed directory journal is unreadable";
        return error.Refused;
    };
    const ino_line = lines.next() orelse "";
    const ino_text = if (std.mem.startsWith(u8, ino_line, "ino ")) ino_line["ino ".len..] else "";
    const ino = std.fmt.parseInt(u64, std.mem.trim(u8, ino_text, " \r"), 10) catch {
        why.* = "a sealed directory journal is unreadable";
        return error.Refused;
    };
    var seen = [_]bool{ false, false, false };
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var parts = std.mem.splitScalar(u8, line, ' ');
        const index_text = parts.next() orelse "";
        const hex = parts.next() orelse {
            why.* = "a sealed directory journal is unreadable";
            return error.Refused;
        };
        const index = std.fmt.parseInt(usize, index_text, 10) catch {
            why.* = "a sealed directory journal is unreadable";
            return error.Refused;
        };
        if (index >= atomic.acl_attributes.len or seen[index]) {
            why.* = "a sealed directory journal is unreadable";
            return error.Refused;
        }
        seen[index] = true;
        if (std.mem.eql(u8, hex, "-")) continue;
        if (hex.len % 2 != 0) {
            why.* = "a sealed directory journal is unreadable";
            return error.Refused;
        }
        const value = a.alloc(u8, hex.len / 2) catch return error.OutOfMemory;
        if (hex.len > 0) {
            _ = std.fmt.hexToBytes(value, hex) catch {
                a.free(value);
                why.* = "a sealed directory journal is unreadable";
                return error.Refused;
            };
        }
        acls.present[index] = value;
    }
    for (seen) |got| if (!got) {
        why.* = "a sealed directory journal is unreadable";
        return error.Refused;
    };
    // Permission bits only: a journal never carries file type bits to chmod.
    return .{ .mode = mode & 0o7777, .dev = dev, .ino = ino, .acls = acls };
}

fn writeJournal(a: Allocator, dir: sys.fd_t, name: []const u8, body: []const u8, sync_dir: bool, flush: Flush, path: []const u8, why: *[]const u8) Error!void {
    const tmp = std.fmt.allocPrint(a, ".{s}.{d}.{d}.tmp", .{ name, linux.getpid(), nextStamp() }) catch return error.OutOfMemory;
    defer a.free(tmp);
    const fd = sys.openat(dir, tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true }, 0o600) catch |err| return osFail(a, err, path, why);
    atomic.ops.created(fd);
    var open = true;
    defer if (open) sys.close(fd);
    errdefer unlinkAt(dir, tmp);
    sys.fchmod(fd, 0o600) catch |err| return osFail(a, err, path, why);
    sys.writeAll(fd, body) catch |err| return osFail(a, err, path, why);
    try flushAt(a, flush, fd, path, why);
    open = false;
    closeOnce(fd) catch |err| return osFail(a, err, path, why);
    sys.renameat(dir, tmp, dir, name) catch |err| return osFail(a, err, path, why);
    if (sync_dir) {
        const parent_path = std.fs.path.dirname(path) orelse "/";
        _ = try restoreOwnJournal(a, dir, parent_path, why);
        try flushAt(a, flush, dir, parent_path, why);
    }
}

/// Write the access list recorded for `parent_path` back onto `parent`.
/// The live mode is left as it is.
pub fn restoreOwnJournal(a: Allocator, parent: sys.fd_t, parent_path: []const u8, why: *[]const u8) Error!bool {
    const up = parentOf(parent_path) orelse return false;
    if (escapes(up.name)) {
        why.* = "a seal name escapes its directory";
        return error.Refused;
    }
    const gfd = openNoFollow(up.dir) catch |err| switch (err) {
        error.NotFound => return false,
        else => |e| return osFail(a, e, up.dir, why),
    };
    defer sys.close(gfd);
    var ticket = (try load(a, gfd, up.name, parent_path, parent, why)) orelse return false;
    defer ticket.deinit();
    const st = fsx.fstat(parent) catch |err| return osFail(a, err, parent_path, why);
    const mode = st.perm();
    if (mode & 0o200 == 0) {
        try chmodAt(a, parent, mode | 0o300, parent_path, why);
        writeLists(a, parent, ticket.acls, parent_path, why) catch |err| {
            var cleanup_why: []const u8 = "";
            chmodAt(a, parent, mode, parent_path, &cleanup_why) catch {};
            return err;
        };
        try chmodAt(a, parent, mode, parent_path, why);
    }
    const lists = try listsForLiveMode(a, ticket.acls, mode);
    defer if (posixAccessSlot()) |index| if (lists.present[index]) |bytes| {
        const original = ticket.acls.present[index];
        if (original == null or bytes.ptr != original.?.ptr) a.free(bytes);
    };
    try writeLists(a, parent, lists, parent_path, why);
    return true;
}

fn posixAccessSlot() ?usize {
    for (atomic.acl_attributes, 0..) |name, i| if (std.mem.eql(u8, name, "system.posix_acl_access")) return i;
    return null;
}

fn listsForLiveMode(a: Allocator, acls: atomic.Acls, mode: u32) Error!atomic.Acls {
    const index = posixAccessSlot() orelse return acls;
    const raw = acls.present[index] orelse return acls;
    for (acls.present[0..index]) |earlier| if (earlier != null) return acls;
    const fitted = a.dupe(u8, raw) catch return error.OutOfMemory;
    errdefer a.free(fitted);
    fitPosixClassBits(fitted, mode);
    var out = acls;
    out.present[index] = fitted;
    return out;
}

fn fitPosixClassBits(bytes: []u8, mode: u32) void {
    if (bytes.len < 4) return;
    if (std.mem.readInt(u32, bytes[0..4], .little) != 2) return;
    var has_mask = false;
    var off: usize = 4;
    while (off + 8 <= bytes.len) : (off += 8) {
        if (std.mem.readInt(u16, bytes[off..][0..2], .little) == 0x10) has_mask = true;
    }
    off = 4;
    while (off + 8 <= bytes.len) : (off += 8) {
        const tag = std.mem.readInt(u16, bytes[off..][0..2], .little);
        var perm: ?u16 = null;
        if (tag == 0x01) perm = @intCast((mode >> 6) & 7);
        if (tag == 0x10) perm = @intCast((mode >> 3) & 7);
        if (tag == 0x20) perm = @intCast(mode & 7);
        if (tag == 0x04 and !has_mask) perm = @intCast((mode >> 3) & 7);
        if (perm) |value| std.mem.writeInt(u16, bytes[off + 2 ..][0..2], value, .little);
    }
}

fn dropJournal(a: Allocator, parent: sys.fd_t, parent_path: []const u8, journal: []const u8, flush: Flush, why: *[]const u8) Error!void {
    sys.unlinkat(parent, journal, 0) catch |err| switch (err) {
        error.NotFound => {
            if (try restoreOwnJournal(a, parent, parent_path, why)) try flushAt(a, flush, parent, parent_path, why);
            return;
        },
        error.AccessDenied => return dropLocked(a, parent, parent_path, journal, flush, why),
        else => |e| return osFail(a, e, parent_path, why),
    };
    _ = try restoreOwnJournal(a, parent, parent_path, why);
    try flushAt(a, flush, parent, parent_path, why);
}

fn dropLocked(a: Allocator, parent: sys.fd_t, parent_path: []const u8, journal: []const u8, flush: Flush, why: *[]const u8) Error!void {
    const up = parentOf(parent_path) orelse {
        why.* = "a sealed directory has no parent";
        return error.Refused;
    };
    const gfd = openNoFollow(up.dir) catch |err| return osFail(a, err, up.dir, why);
    defer sys.close(gfd);
    var ticket = (try armWith(a, parent, gfd, up.name, parent_path, flush, why)) orelse {
        sys.unlinkat(parent, journal, 0) catch |err| switch (err) {
            error.NotFound => return,
            else => |e| return osFail(a, e, parent_path, why),
        };
        _ = try restoreOwnJournal(a, parent, parent_path, why);
        return flushAt(a, flush, parent, parent_path, why);
    };
    sys.unlinkat(parent, journal, 0) catch |err| switch (err) {
        error.NotFound => {},
        else => |e| {
            ticket.deinit();
            return osFail(a, e, parent_path, why);
        },
    };
    return commit(a, parent, gfd, &ticket, parent_path, why);
}

fn writeLists(a: Allocator, fd: sys.fd_t, want: atomic.Acls, path: []const u8, why: *[]const u8) Error!void {
    const now = try readDirectory(a, fd, path, why);
    defer now.deinit(a);
    if (!now.eql(want)) {
        for (want.present, 0..) |present, i| if (present) |value| {
            const failed = xattrSet(fd, atomic.acl_attributes[i], value);
            if (failed != .SUCCESS) return osErrno(a, failed, path, why);
        };
    }
    for (0..atomic.acl_attributes.len) |_| {
        const present = try readDirectory(a, fd, path, why);
        defer present.deinit(a);
        var extra: ?usize = null;
        for (present.present, want.present, 0..) |have, wanted, i| if (have != null and wanted == null) {
            extra = i;
            break;
        };
        const i = extra orelse break;
        const failed = xattrRemove(fd, atomic.acl_attributes[i]);
        if (failed != .SUCCESS) return osErrno(a, failed, path, why);
    }
    const after = try readDirectory(a, fd, path, why);
    defer after.deinit(a);
    if (!after.eql(want)) {
        why.* = "the access list of a sealed directory did not round-trip";
        return error.Refused;
    }
}

fn restoreFile(a: Allocator, fd: sys.fd_t, meta: atomic.Metadata, path: []const u8, why: *[]const u8) Error!void {
    _ = path;
    while (true) {
        const e = linux.errno(atomic.ops.fchown(fd, meta.info.uid, meta.info.gid));
        if (e == .INTR) continue;
        if (e != .SUCCESS) {
            why.* = "cannot preserve ownership of a rewritten file";
            return error.Refused;
        }
        break;
    }
    while (true) {
        const e = linux.errno(atomic.ops.fchmod(fd, meta.info.perm()));
        if (e == .INTR) continue;
        if (e != .SUCCESS) {
            why.* = "cannot preserve the mode of a rewritten file";
            return error.Refused;
        }
        break;
    }
    try dropExtraAcls(a, fd, meta, true, why);

    var inner: atomic.Why = .{};
    const now = atomic.readAcls(a, fd, &inner) catch {
        why.* = if (inner.msg.len > 0) inner.msg else "cannot read access metadata";
        return error.Refused;
    };
    defer now.deinit(a);
    if (!now.eql(meta.acls)) {
        for (meta.acls.present, 0..) |present, i| if (present) |value| {
            while (true) {
                const e = linux.errno(atomic.ops.fsetxattr(fd, atomic.acl_attributes[i], value));
                if (e == .INTR) continue;
                if (e != .SUCCESS) {
                    why.* = "cannot preserve access control of a rewritten file";
                    return error.Refused;
                }
                break;
            }
        };
    }
    try dropExtraAcls(a, fd, meta, false, why);
    var check: atomic.Why = .{};
    const after = atomic.readAcls(a, fd, &check) catch {
        why.* = if (check.msg.len > 0) check.msg else "cannot preserve access control of a rewritten file";
        return error.Refused;
    };
    defer after.deinit(a);
    check.deinit(a);
    if (!after.eql(meta.acls)) {
        why.* = "cannot preserve access control of a rewritten file";
        return error.Refused;
    }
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
fn dropExtraAcls(a: Allocator, fd: sys.fd_t, meta: atomic.Metadata, only_listed: bool, why: *[]const u8) Error!void {
    var inner: atomic.Why = .{};
    for (0..atomic.acl_attributes.len) |_| {
        const present = atomic.readAcls(a, fd, &inner) catch {
            why.* = if (inner.msg.len > 0) inner.msg else "cannot read access metadata";
            return error.Refused;
        };
        defer present.deinit(a);
        const listed = if (only_listed) atomic.listedAcls(a, fd, &inner) catch {
            why.* = if (inner.msg.len > 0) inner.msg else "cannot read access metadata";
            return error.Refused;
        } else @as([atomic.acl_attributes.len]bool, @splat(true));
        var extra: ?usize = null;
        for (present.present, meta.acls.present, 0..) |have, wanted, i| if (have != null and wanted == null and listed[i]) {
            extra = i;
            break;
        };
        const i = extra orelse break;
        while (true) {
            const e = linux.errno(atomic.ops.fremovexattr(fd, atomic.acl_attributes[i]));
            if (e == .INTR) continue;
            if (e != .SUCCESS) {
                why.* = "cannot preserve access control of a rewritten file";
                return error.Refused;
            }
            break;
        }
    }
}

fn readDirectory(a: Allocator, fd: sys.fd_t, path: []const u8, why: *[]const u8) Error!atomic.Acls {
    const before = fsx.fstat(fd) catch |err| return osFail(a, err, path, why);
    const acls = try readOnce(a, fd, path, why);
    errdefer acls.deinit(a);
    const again = try readOnce(a, fd, path, why);
    defer again.deinit(a);
    const after = fsx.fstat(fd) catch |err| return osFail(a, err, path, why);
    if (!acls.eql(again) or !sameStat(before, after)) {
        why.* = "access metadata changed during inspection";
        return error.Refused;
    }
    return acls;
}

fn sameStat(x: fsx.Stat, y: fsx.Stat) bool {
    return x.dev == y.dev and x.ino == y.ino and x.uid == y.uid and x.gid == y.gid and x.mode == y.mode and x.ctime.sec == y.ctime.sec and x.ctime.nsec == y.ctime.nsec;
}

fn readOnce(a: Allocator, fd: sys.fd_t, path: []const u8, why: *[]const u8) Error!atomic.Acls {
    var buf: [64 * 1024]u8 = undefined;
    const n = while (true) {
        const rc = atomic.ops.flistxattr(fd, &buf);
        if (linux.errno(rc) == .INTR) continue;
        if (linux.errno(rc) != .SUCCESS) return osErrno(a, linux.errno(rc), path, why);
        break rc;
    };
    var listed = [_]bool{ false, false, false };
    var it = std.mem.splitScalar(u8, buf[0..n], 0);
    while (it.next()) |attr| {
        if (attr.len == 0 or std.mem.eql(u8, attr, default_acl)) continue;
        var known = false;
        for (atomic.acl_attributes, 0..) |acl, i| if (std.mem.eql(u8, acl, attr)) {
            listed[i] = true;
            known = true;
        };
        if (!known and std.mem.startsWith(u8, attr, "system.")) {
            why.* = try a.print("unsupported access-control attribute {s}", .{attr});
            return error.Refused;
        }
    }
    var acls: atomic.Acls = .{};
    errdefer acls.deinit(a);
    for (atomic.acl_attributes, 0..) |name, i| {
        const rc = xattrGet(fd, name, &buf);
        const e = linux.errno(rc);
        if (e == .SUCCESS) {
            // GPFS answers system.nfs4_acl for a directory with no stored
            // ACL, as a view of the mode, and does not list it. Recorded
            // and written back under another mode, that view would become
            // a stored ACL that GPFS then refuses to remove. The mode
            // carries it, so it is not part of the directory's lists.
            if (isNfs4(name) and !listed[i]) continue;
            acls.present[i] = a.dupe(u8, buf[0..rc]) catch return error.OutOfMemory;
            continue;
        }
        if (listed[i]) {
            if (e == .NODATA) {
                why.* = try a.print("{s} was listed but is no longer readable", .{name});
                return error.Refused;
            }
            return osErrno(a, e, path, why);
        }
        if (e == .NODATA or e == .OPNOTSUPP) continue;
        if (e == .INVAL and isNfs4(name) and listed[2]) continue;
        return osErrno(a, e, path, why);
    }
    return acls;
}

fn isNfs4(name: []const u8) bool {
    return std.mem.eql(u8, name, "system.gpfs_nfs4_acl") or std.mem.eql(u8, name, "system.nfs4_acl");
}

fn xattrGet(fd: sys.fd_t, name: [:0]const u8, buf: []u8) usize {
    while (true) {
        const rc = atomic.ops.fgetxattr(fd, name, buf);
        if (linux.errno(rc) != .INTR) return rc;
    }
}

fn xattrSet(fd: sys.fd_t, name: [:0]const u8, value: []const u8) linux.E {
    while (true) {
        const failed = linux.errno(atomic.ops.fsetxattr(fd, name, value));
        if (failed != .INTR) return failed;
    }
}

fn xattrRemove(fd: sys.fd_t, name: [:0]const u8) linux.E {
    while (true) {
        const failed = linux.errno(atomic.ops.fremovexattr(fd, name));
        if (failed != .INTR) return failed;
    }
}

fn chmodAt(a: Allocator, fd: sys.fd_t, mode: u32, path: []const u8, why: *[]const u8) Error!void {
    while (true) {
        const failed = linux.errno(atomic.ops.fchmod(fd, mode));
        if (failed == .INTR) continue;
        if (failed != .SUCCESS) return osErrno(a, failed, path, why);
        return;
    }
}

fn flushAt(a: Allocator, flush: Flush, fd: sys.fd_t, path: []const u8, why: *[]const u8) Error!void {
    if (flush == .deferred) return;
    return fsyncAt(a, fd, path, why);
}

fn fsyncAt(a: Allocator, fd: sys.fd_t, path: []const u8, why: *[]const u8) Error!void {
    while (true) {
        const failed = linux.errno(atomic.ops.fsync(fd));
        if (failed == .INTR) continue;
        if (failed != .SUCCESS) return osErrno(a, failed, path, why);
        return;
    }
}

fn closeOnce(fd: sys.fd_t) sys.Error!void {
    if (try sys.result(atomic.ops.close(fd))) |_| return;
}

fn unlinkAt(dir: sys.fd_t, name: []const u8) void {
    const saved = sys.last_errno;
    defer sys.last_errno = saved;
    sys.unlinkat(dir, name, 0) catch {};
}

fn sealFileName(a: Allocator, name: []const u8) Error![]u8 {
    return std.fmt.allocPrint(a, ".{s}.ebsr-seal", .{name}) catch error.OutOfMemory;
}

fn sealedBase(name: []const u8) ?[]const u8 {
    const suffix = ".ebsr-seal";
    if (name.len < suffix.len + 1 or name[0] != '.') return null;
    if (!std.mem.endsWith(u8, name, suffix)) return null;
    return name[1 .. name.len - suffix.len];
}

fn escapes(base: []const u8) bool {
    return base.len == 0 or std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..") or std.mem.indexOfScalar(u8, base, '/') != null;
}

const Part = struct { dir: []const u8, name: []const u8 };

fn parentOf(path: []const u8) ?Part {
    if (path.len == 0 or std.mem.eql(u8, path, "/")) return null;
    const trimmed = std.mem.trimEnd(u8, path, "/");
    if (trimmed.len == 0) return null;
    const slash = std.mem.lastIndexOfScalar(u8, trimmed, '/') orelse return .{ .dir = ".", .name = trimmed };
    if (slash == 0) return .{ .dir = "/", .name = trimmed[1..] };
    return .{ .dir = trimmed[0..slash], .name = trimmed[slash + 1 ..] };
}

fn openNoFollow(path: []const u8) sys.Error!sys.fd_t {
    return openDirLong(path, false);
}

fn osErrno(a: Allocator, e: linux.E, path: []const u8, why: *[]const u8) Error {
    why.* = pytext.osErrorErrno(a, e, path) catch return error.OutOfMemory;
    return error.Refused;
}

fn osFail(a: Allocator, err: anyerror, path: []const u8, why: *[]const u8) Error {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    why.* = pytext.osError(a, err, path) catch return error.OutOfMemory;
    return error.Refused;
}

var stamp_seq: u32 = 0;

fn nextStamp() u32 {
    stamp_seq += 1;
    return stamp_seq;
}

fn injected(a: Allocator, step: []const u8, why: *[]const u8) Error {
    why.* = std.fmt.allocPrint(a, "[Errno 5] injected failure at {s}", .{step}) catch return error.OutOfMemory;
    return error.Refused;
}

test "dirseal holds a read-only directory, writes inside it, and restores its mode" {
    if (linux.geteuid() == 0) return;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const root = try std.fmt.allocPrint(a, "{s}/.zig-cache/zig-common-dirseal-{d}", .{ cwd, linux.getpid() });
    const sub = try std.fmt.allocPrint(a, "{s}/locked", .{root});
    defer {
        var zb: [sys.path_max:0]u8 = undefined;
        if (sys.z(&zb, sub)) |z| _ = linux.fchmodat(fsx.cwd, z.ptr, 0o755) else |_| {}
        fsx.deleteTree(a, fsx.cwd, root) catch {};
    }
    try atomic.makedirs(sub);
    var zb: [sys.path_max:0]u8 = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fchmodat(fsx.cwd, (try sys.z(&zb, sub)).ptr, 0o555)));

    var why: []const u8 = "";
    var hold = (try holdDirectory(a, sub, &why)).?;
    const target = try std.fmt.allocPrint(a, "{s}/hello.txt", .{sub});
    try writeHeld(a, hold.fd, target, "sealed\n", "test", .{}, &why);
    try hold.finish(sub, &why);

    try std.testing.expectEqual(@as(u32, 0o555), (try fsx.statAt(fsx.cwd, sub, false)).perm());
    const f = try fsx.openRegular(fsx.cwd, target, false);
    defer sys.close(f.fd);
    try std.testing.expectEqualStrings("sealed\n", try fsx.readAll(a, f.fd, 64));
}

/// GPFS as measured on a cluster: with no stored ACL, `system.nfs4_acl`
/// answers a view derived from the mode and nothing is listed. Writing
/// that name stores an ACL, which is then listed as `system.gpfs_nfs4_acl`,
/// and removing it is refused with EPERM. With `inherit` set, a file made
/// under a directory's default ACL gets that POSIX access ACL: it is listed,
/// `system.nfs4_acl` then has no data, and removing it leaves the
/// mode-derived view.
pub const GpfsVirtual = struct {
    var keys: [16][2]u64 = undefined;
    var vals: [16][64]u8 = undefined;
    var lens: [16]usize = undefined;
    var count: usize = 0;
    pub var writes: usize = 0;
    pub var inherit: ?[]const u8 = null;
    var posix: [16][2]u64 = undefined;
    var posix_count: usize = 0;

    pub fn reset() void {
        count = 0;
        writes = 0;
        inherit = null;
        posix_count = 0;
    }
    pub fn install() void {
        atomic.ops.flistxattr = list;
        atomic.ops.fgetxattr = get;
        atomic.ops.fsetxattr = set;
        atomic.ops.fremovexattr = remove;
        atomic.ops.created = created;
    }
    fn findPosix(fd: sys.fd_t) ?usize {
        const k = key(fd);
        for (posix[0..posix_count], 0..) |have, i| if (have[0] == k[0] and have[1] == k[1]) return i;
        return null;
    }
    pub fn hasPosix(fd: sys.fd_t) bool {
        return findPosix(fd) != null;
    }
    fn created(fd: sys.fd_t) void {
        if (inherit == null) return;
        posix[posix_count] = key(fd);
        posix_count += 1;
    }

    fn fail(e: linux.E) usize {
        return @bitCast(-@as(isize, @backingInt(e)));
    }
    fn key(fd: sys.fd_t) [2]u64 {
        const st = fsx.fstat(fd) catch unreachable;
        return .{ st.dev, st.ino };
    }
    fn find(fd: sys.fd_t) ?usize {
        const k = key(fd);
        for (keys[0..count], 0..) |have, i| if (have[0] == k[0] and have[1] == k[1]) return i;
        return null;
    }
    fn copy(buf: []u8, bytes: []const u8) usize {
        @memcpy(buf[0..bytes.len], bytes);
        return bytes.len;
    }
    fn list(fd: sys.fd_t, buf: []u8) usize {
        var n: usize = 0;
        if (find(fd) != null) n += copy(buf[n..], "system.gpfs_nfs4_acl\x00");
        if (findPosix(fd) != null) n += copy(buf[n..], "system.posix_acl_access\x00");
        return n;
    }
    fn get(fd: sys.fd_t, name: [:0]const u8, buf: []u8) usize {
        const stored = find(fd);
        if (std.mem.eql(u8, name, "system.posix_acl_access")) {
            if (findPosix(fd) != null) return copy(buf, inherit.?);
            return fail(.NODATA);
        }
        if (std.mem.eql(u8, name, "system.nfs4_acl")) {
            if (stored) |i| return copy(buf, vals[i][0..lens[i]]);
            if (findPosix(fd) != null) return fail(.NODATA);
            const st = fsx.fstat(fd) catch unreachable;
            var tmp: [64]u8 = undefined;
            return copy(buf, std.mem.print(&tmp, "derived {o}", .{st.perm()}) catch unreachable);
        }
        if (stored) |i| return copy(buf, vals[i][0..lens[i]]);
        return fail(.NODATA);
    }
    fn set(fd: sys.fd_t, name: [:0]const u8, value: []const u8) usize {
        if (!std.mem.eql(u8, name, "system.nfs4_acl")) return fail(.OPNOTSUPP);
        writes += 1;
        const i = find(fd) orelse blk: {
            keys[count] = key(fd);
            count += 1;
            break :blk count - 1;
        };
        lens[i] = copy(&vals[i], value);
        return 0;
    }
    fn remove(fd: sys.fd_t, name: [:0]const u8) usize {
        if (std.mem.eql(u8, name, "system.posix_acl_access")) {
            const i = findPosix(fd) orelse return fail(.NODATA);
            posix[i] = posix[posix_count - 1];
            posix_count -= 1;
            return 0;
        }
        if (find(fd) != null) return fail(.PERM);
        return fail(.NODATA);
    }
};

test "a GPFS file rewritten under a default ACL keeps its mode-derived ACL unstored" {
    if (linux.geteuid() == 0) return;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const root = try std.fmt.allocPrint(a, "{s}/.zig-cache/zig-common-dirseal-gpfs-file-{d}", .{ cwd, linux.getpid() });
    const sub = try std.fmt.allocPrint(a, "{s}/locked", .{root});
    const target = try std.fmt.allocPrint(a, "{s}/hello.txt", .{sub});
    var zb: [sys.path_max:0]u8 = undefined;
    defer {
        if (sys.z(&zb, sub)) |z| _ = linux.fchmodat(fsx.cwd, z.ptr, 0o755) else |_| {}
        fsx.deleteTree(a, fsx.cwd, root) catch {};
    }
    try atomic.makedirs(sub);
    {
        const fd = try sys.openat(fsx.cwd, target, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o555);
        defer sys.close(fd);
        try sys.writeAll(fd, "old\n");
    }
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fchmodat(fsx.cwd, (try sys.z(&zb, sub)).ptr, 0o555)));

    const old = atomic.ops.*;
    defer atomic.ops.* = old;
    GpfsVirtual.reset();
    GpfsVirtual.inherit = "posix-default";
    GpfsVirtual.install();

    var why: []const u8 = "";
    var hold = (try holdDirectory(a, sub, &why)).?;
    writeHeld(a, hold.fd, target, "new\n", "test", .{}, &why) catch |err| {
        std.debug.print("writeHeld: {s}\n", .{why});
        return err;
    };
    try hold.finish(sub, &why);

    const f = try fsx.openRegular(fsx.cwd, target, false);
    defer sys.close(f.fd);
    try std.testing.expectEqualStrings("new\n", try fsx.readAll(a, f.fd, 64));
    try std.testing.expectEqual(@as(u32, 0o555), (try fsx.fstat(f.fd)).perm());
    try std.testing.expect(!GpfsVirtual.hasPosix(f.fd));
    try std.testing.expectEqual(@as(usize, 0), GpfsVirtual.writes);
}

test "dirseal restores a GPFS directory without storing its mode-derived ACL" {
    if (linux.geteuid() == 0) return;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const root = try std.fmt.allocPrint(a, "{s}/.zig-cache/zig-common-dirseal-gpfs-{d}", .{ cwd, linux.getpid() });
    const sub = try std.fmt.allocPrint(a, "{s}/locked", .{root});
    var zb: [sys.path_max:0]u8 = undefined;
    defer {
        if (sys.z(&zb, sub)) |z| _ = linux.fchmodat(fsx.cwd, z.ptr, 0o755) else |_| {}
        fsx.deleteTree(a, fsx.cwd, root) catch {};
    }
    try atomic.makedirs(sub);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fchmodat(fsx.cwd, (try sys.z(&zb, sub)).ptr, 0o555)));

    const old = atomic.ops.*;
    defer atomic.ops.* = old;
    GpfsVirtual.reset();
    GpfsVirtual.install();

    var why: []const u8 = "";
    var hold = (try holdDirectory(a, sub, &why)).?;
    const target = try std.fmt.allocPrint(a, "{s}/hello.txt", .{sub});
    try writeHeld(a, hold.fd, target, "sealed\n", "test", .{}, &why);
    hold.finish(sub, &why) catch |err| {
        std.debug.print("finish: {s}\n", .{why});
        return err;
    };

    try std.testing.expectEqual(@as(u32, 0o555), (try fsx.statAt(fsx.cwd, sub, false)).perm());
    try std.testing.expectEqual(@as(usize, 0), GpfsVirtual.writes);
}

test "a GPFS directory sealed while its sealed parent is held keeps no stored ACL" {
    if (linux.geteuid() == 0) return;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const root = try std.fmt.allocPrint(a, "{s}/.zig-cache/zig-common-dirseal-gpfs-nested-{d}", .{ cwd, linux.getpid() });
    const parent_path = try std.fmt.allocPrint(a, "{s}/lib", .{root});
    const child_path = try std.fmt.allocPrint(a, "{s}/lib/pkgconfig", .{root});
    var zb: [sys.path_max:0]u8 = undefined;
    defer {
        if (sys.z(&zb, child_path)) |z| _ = linux.fchmodat(fsx.cwd, z.ptr, 0o755) else |_| {}
        if (sys.z(&zb, parent_path)) |z| _ = linux.fchmodat(fsx.cwd, z.ptr, 0o755) else |_| {}
        fsx.deleteTree(a, fsx.cwd, root) catch {};
    }
    try atomic.makedirs(child_path);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fchmodat(fsx.cwd, (try sys.z(&zb, child_path)).ptr, 0o555)));
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fchmodat(fsx.cwd, (try sys.z(&zb, parent_path)).ptr, 0o555)));

    const old = atomic.ops.*;
    defer atomic.ops.* = old;
    GpfsVirtual.reset();
    GpfsVirtual.install();

    var why: []const u8 = "";
    const root_fd = try openDirLong(root, false);
    defer sys.close(root_fd);
    const parent_fd = try openDirLong(parent_path, false);
    defer sys.close(parent_fd);
    const child_fd = try openDirLong(child_path, false);
    defer sys.close(child_fd);

    // A deferred relocation holds lib writable while it seals pkgconfig:
    // pkgconfig's journal is written into lib, and lib's own journal is
    // put back on lib under lib's temporary writable mode.
    var parent_ticket = (try armWith(a, parent_fd, root_fd, "lib", parent_path, .deferred, &why)).?;
    var child_ticket = (armWith(a, child_fd, parent_fd, "pkgconfig", child_path, .deferred, &why) catch |err| {
        std.debug.print("arm child: {s}\n", .{why});
        return err;
    }).?;
    commit(a, child_fd, parent_fd, &child_ticket, child_path, &why) catch |err| {
        std.debug.print("commit child: {s}\n", .{why});
        return err;
    };
    commit(a, parent_fd, root_fd, &parent_ticket, parent_path, &why) catch |err| {
        std.debug.print("commit parent: {s}\n", .{why});
        return err;
    };

    try std.testing.expectEqual(@as(u32, 0o555), (try fsx.statAt(fsx.cwd, parent_path, false)).perm());
    try std.testing.expectEqual(@as(u32, 0o555), (try fsx.statAt(fsx.cwd, child_path, false)).perm());
    try std.testing.expectEqual(@as(usize, 0), GpfsVirtual.writes);
}

fn journalStat(uid: linux.uid_t, mode: u32, nlink: u32) fsx.Stat {
    const zero: fsx.Timestamp = .{ .sec = 0, .nsec = 0 };
    return .{ .mode = mode, .uid = uid, .gid = 100, .nlink = nlink, .size = 0, .atime = zero, .mtime = zero };
}

test "journalRefusal honours only a private single-link file of the effective user" {
    const reg = fsx.S.IFREG;
    try std.testing.expect(journalRefusal(journalStat(1000, reg | 0o600, 1), 1000) == null);
    try std.testing.expect(journalRefusal(journalStat(1000, reg | 0o644, 1), 1000) == null);
    try std.testing.expect(journalRefusal(journalStat(0, reg | 0o600, 1), 0) == null);
    // Another user's file, for an ordinary user and for root.
    try std.testing.expect(journalRefusal(journalStat(1001, reg | 0o600, 1), 1000) != null);
    try std.testing.expect(journalRefusal(journalStat(1001, reg | 0o600, 1), 0) != null);
    try std.testing.expect(journalRefusal(journalStat(1000, reg | 0o600, 2), 1000) != null);
    try std.testing.expect(journalRefusal(journalStat(1000, reg | 0o620, 1), 1000) != null);
    try std.testing.expect(journalRefusal(journalStat(1000, reg | 0o602, 1), 1000) != null);
    try std.testing.expect(journalRefusal(journalStat(1000, fsx.S.IFDIR | 0o700, 1), 1000) != null);
}

test "parseSeal keeps only the permission bits of a journal's mode" {
    var why: []const u8 = "";
    // 0o140777: file type bits above the permission bits.
    const parsed = try parseSeal(std.testing.allocator, "ebsr-seal 2\nmode 49663\ndev 7\nino 9\n0 -\n1 -\n2 -\n", &why);
    defer parsed.acls.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 0o777), parsed.mode);
    try std.testing.expectEqual(@as(u64, 7), parsed.dev);
    try std.testing.expectEqual(@as(u64, 9), parsed.ino);
}

const PlantedJournal = enum { group_writable, hard_linked, symlink };

test "a journal that is not a private file of this user is refused and left in place" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    var zb: [sys.path_max:0]u8 = undefined;
    var zo: [sys.path_max:0]u8 = undefined;
    for ([_]PlantedJournal{ .group_writable, .hard_linked, .symlink }) |case| {
        const root = try std.fmt.allocPrint(a, "{s}/.zig-cache/zig-common-dirseal-planted-{d}-{s}", .{ cwd, linux.getpid(), @tagName(case) });
        fsx.deleteTree(a, fsx.cwd, root) catch {};
        defer fsx.deleteTree(a, fsx.cwd, root) catch {};
        const sub = try std.fmt.allocPrint(a, "{s}/shared", .{root});
        try atomic.makedirs(sub);
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fchmodat(fsx.cwd, (try sys.z(&zb, sub)).ptr, 0o750)));
        // The journal asks for a world-writable directory.
        const body = "ebsr-seal 1\nmode 511\n0 -\n1 -\n2 -\n";
        const journal = try std.fmt.allocPrint(a, "{s}/.shared.ebsr-seal", .{root});
        const other = try std.fmt.allocPrint(a, "{s}/elsewhere", .{root});
        const written = if (case == .symlink) other else journal;
        {
            const fd = try sys.openat(fsx.cwd, written, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600);
            defer sys.close(fd);
            try sys.writeAll(fd, body);
            if (case == .group_writable) try sys.fchmod(fd, 0o660);
        }
        switch (case) {
            .group_writable => {},
            .hard_linked => _ = try sys.call(linux.linkat, .{ fsx.cwd, (try sys.z(&zo, journal)).ptr, fsx.cwd, (try sys.z(&zb, other)).ptr, @as(u32, 0) }),
            .symlink => _ = try sys.call(linux.symlinkat, .{ (try sys.z(&zo, other)).ptr, fsx.cwd, (try sys.z(&zb, journal)).ptr }),
        }

        var why: []const u8 = "";
        try std.testing.expectError(error.Refused, finishPath(a, sub, &why));
        try std.testing.expectError(error.Refused, finishTree(a, root, &why));
        try std.testing.expectEqual(@as(u32, 0o750), (try fsx.statAt(fsx.cwd, sub, false)).perm());
        _ = try fsx.statAt(fsx.cwd, journal, false);
    }
}

test "a private journal of this user is applied and dropped" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const root = try std.fmt.allocPrint(a, "{s}/.zig-cache/zig-common-dirseal-own-{d}", .{ cwd, linux.getpid() });
    fsx.deleteTree(a, fsx.cwd, root) catch {};
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const sub = try std.fmt.allocPrint(a, "{s}/sealed", .{root});
    try atomic.makedirs(sub);
    const journal = try std.fmt.allocPrint(a, "{s}/.sealed.ebsr-seal", .{root});
    const dir_st = try fsx.statAt(fsx.cwd, sub, false);
    // 0o750, bound to this directory's inode.
    const body = try std.fmt.allocPrint(a, "ebsr-seal 2\nmode 488\ndev {d}\nino {d}\n0 -\n1 -\n2 -\n", .{ dir_st.dev, dir_st.ino });
    {
        const fd = try sys.openat(fsx.cwd, journal, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600);
        defer sys.close(fd);
        try sys.writeAll(fd, body);
    }
    var why: []const u8 = "";
    finishPath(a, sub, &why) catch |err| {
        std.debug.print("finish: {s}\n", .{why});
        return err;
    };
    try std.testing.expectEqual(@as(u32, 0o750), (try fsx.statAt(fsx.cwd, sub, false)).perm());
    try std.testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, journal, false));
}

fn writeSeal(dir: []const u8, name: []const u8, body: []const u8) !void {
    const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/{s}", .{ dir, name });
    defer std.testing.allocator.free(path);
    const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600);
    defer sys.close(fd);
    try sys.writeAll(fd, body);
}

test "a journal for another inode is refused and a missing sibling does not block the rest" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const root = try std.fmt.allocPrint(a, "{s}/.zig-cache/zig-common-dirseal-bind-{d}", .{ cwd, linux.getpid() });
    fsx.deleteTree(a, fsx.cwd, root) catch {};
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const good = try std.fmt.allocPrint(a, "{s}/good", .{root});
    const bad = try std.fmt.allocPrint(a, "{s}/bad", .{root});
    try atomic.makedirs(good);
    try atomic.makedirs(bad);
    var zb: [sys.path_max:0]u8 = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fchmodat(fsx.cwd, (try sys.z(&zb, good)).ptr, 0o700)));
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fchmodat(fsx.cwd, (try sys.z(&zb, bad)).ptr, 0o700)));
    const good_st = try fsx.statAt(fsx.cwd, good, false);
    const good_body = try std.fmt.allocPrint(a, "ebsr-seal 2\nmode 488\ndev {d}\nino {d}\n0 -\n1 -\n2 -\n", .{ good_st.dev, good_st.ino });
    try writeSeal(root, ".good.ebsr-seal", good_body);
    try writeSeal(root, ".bad.ebsr-seal", "ebsr-seal 2\nmode 511\ndev 0\nino 0\n0 -\n1 -\n2 -\n");
    try writeSeal(root, ".gone.ebsr-seal", "ebsr-seal 2\nmode 511\ndev 0\nino 0\n0 -\n1 -\n2 -\n");
    var why: []const u8 = "";
    try std.testing.expectError(error.Refused, finishTree(a, root, &why));
    try std.testing.expectEqual(@as(u32, 0o750), (try fsx.statAt(fsx.cwd, good, false)).perm());
    try std.testing.expectEqual(@as(u32, 0o700), (try fsx.statAt(fsx.cwd, bad, false)).perm());
    try std.testing.expect((try fsx.statAt(fsx.cwd, try std.fmt.allocPrint(a, "{s}/.bad.ebsr-seal", .{root}), false)).isReg());
    try std.testing.expectError(error.NotFound, fsx.statAt(fsx.cwd, try std.fmt.allocPrint(a, "{s}/.good.ebsr-seal", .{root}), false));
}

test "writeHeld replaces a FIFO without waiting for a writer" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const root = try std.fmt.allocPrint(a, "{s}/.zig-cache/zig-common-dirseal-fifo-{d}", .{ cwd, linux.getpid() });
    fsx.deleteTree(a, fsx.cwd, root) catch {};
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    try atomic.makedirs(root);
    const dir = try fsx.openDir(fsx.cwd, root, false);
    defer sys.close(dir);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mknodat(dir, "pipe", linux.S.IFIFO | 0o640, 0)));
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fchmodat(dir, "pipe", 0o640)));
    const before = try fsx.statAt(dir, "pipe", false);
    try std.testing.expect(before.mode & linux.S.IFMT == linux.S.IFIFO);
    try std.testing.expectEqual(@as(u32, 0o640), before.perm());
    const target = try std.fmt.allocPrint(a, "{s}/pipe", .{root});
    const pid: isize = @bitCast(linux.fork());
    if (pid < 0) return error.Unexpected;
    if (pid == 0) {
        var why: []const u8 = "";
        writeHeld(a, dir, target, "sealed\n", "test", .{}, &why) catch linux.exit_group(2);
        const st = fsx.statAt(dir, "pipe", false) catch linux.exit_group(3);
        if (!st.isReg()) linux.exit_group(4);
        if (st.perm() != 0o640) linux.exit_group(5);
        linux.exit_group(0);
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
    const f = try fsx.openRegular(dir, "pipe", false);
    defer sys.close(f.fd);
    try std.testing.expectEqual(@as(u32, 0o640), f.stat.perm());
    try std.testing.expectEqualStrings("sealed\n", try fsx.readAll(a, f.fd, 64));
}

test "writeHeld keeps the set-id mode of a replaced FIFO" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const root = try std.fmt.allocPrint(a, "{s}/.zig-cache/zig-common-dirseal-fifo-setid-{d}", .{ cwd, linux.getpid() });
    fsx.deleteTree(a, fsx.cwd, root) catch {};
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    try atomic.makedirs(root);
    const dir = try fsx.openDir(fsx.cwd, root, false);
    defer sys.close(dir);
    const target = try std.fmt.allocPrint(a, "{s}/pipe", .{root});
    inline for ([_]u32{ 0o4640, 0o2750 }) |want| {
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mknodat(dir, "pipe", linux.S.IFIFO | want, 0)));
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fchmodat(dir, "pipe", want)));
        const before = try fsx.statAt(dir, "pipe", false);
        try std.testing.expect(before.mode & linux.S.IFMT == linux.S.IFIFO);
        try std.testing.expectEqual(want, before.perm());
        const pid: isize = @bitCast(linux.fork());
        if (pid < 0) return error.Unexpected;
        if (pid == 0) {
            var why: []const u8 = "";
            writeHeld(a, dir, target, "sealed\n", "test", .{}, &why) catch linux.exit_group(2);
            const st = fsx.statAt(dir, "pipe", false) catch linux.exit_group(3);
            if (!st.isReg()) linux.exit_group(4);
            if (st.perm() != want) linux.exit_group(5);
            linux.exit_group(0);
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
        const f = try fsx.openRegular(dir, "pipe", false);
        defer sys.close(f.fd);
        try std.testing.expectEqual(want, f.stat.perm());
        try std.testing.expectEqualStrings("sealed\n", try fsx.readAll(a, f.fd, 64));
        unlinkAt(dir, "pipe");
    }
}

test "writeHeld leaves a mode 000 FIFO in place" {
    if (linux.geteuid() == 0) return;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const root = try std.fmt.allocPrint(a, "{s}/.zig-cache/zig-common-dirseal-fifo0-{d}", .{ cwd, linux.getpid() });
    fsx.deleteTree(a, fsx.cwd, root) catch {};
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    try atomic.makedirs(root);
    const dir = try fsx.openDir(fsx.cwd, root, false);
    defer sys.close(dir);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mknodat(dir, "pipe", linux.S.IFIFO, 0)));
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fchmodat(dir, "pipe", 0)));
    const before = try fsx.statAt(dir, "pipe", false);
    try std.testing.expect(before.mode & linux.S.IFMT == linux.S.IFIFO);
    try std.testing.expectEqual(@as(u32, 0), before.perm());
    const target = try std.fmt.allocPrint(a, "{s}/pipe", .{root});
    const pid: isize = @bitCast(linux.fork());
    if (pid < 0) return error.Unexpected;
    if (pid == 0) {
        var why: []const u8 = "";
        if (writeHeld(a, dir, target, "sealed\n", "test", .{}, &why)) |_| {
            linux.exit_group(2);
        } else |err| {
            if (err != error.Refused) linux.exit_group(3);
            if (std.mem.indexOf(u8, why, "[Errno 13] Permission denied") == null) linux.exit_group(6);
        }
        const st = fsx.statAt(dir, "pipe", false) catch linux.exit_group(4);
        if (st.mode & linux.S.IFMT != linux.S.IFIFO) linux.exit_group(5);
        if (st.perm() != 0) linux.exit_group(7);
        linux.exit_group(0);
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
    const after = try fsx.statAt(dir, "pipe", false);
    try std.testing.expect(after.mode & linux.S.IFMT == linux.S.IFIFO);
    try std.testing.expectEqual(@as(u32, 0), after.perm());
}
