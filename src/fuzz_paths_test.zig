//! Fuzz tests for path normalization, directory-entry decoding, and the
//! descriptor-relative opens that keep a walk beneath its root.
const std = @import("std");
const linux = std.os.linux;
const testing = std.testing;
const Smith = testing.Smith;
const corpus = @import("fuzz_corpus.zig");
const fsx = @import("fsx.zig");
const sys = @import("sys.zig");
const anchor = @import("anchor.zig");
const relocate = @import("relocate.zig");
const state = @import("state.zig");
const dirseal = @import("dirseal.zig");
const env = @import("env.zig");
const test_support = @import("test_support.zig");

const max_path = 512;

const path_seeds = [_][]const u8{
    corpus.seed("path-rel.txt"),
    corpus.seed("path-double.txt"),
    corpus.seed("path-escape.txt"),
    corpus.seed("path-child.txt"),
    corpus.seed("path-link.txt"),
    corpus.seed("path-root.txt"),
    corpus.seed("path-nul.bin"),
    corpus.seed("empty.bin"),
};

const dirent_seeds = [_][]const u8{
    corpus.seed("dirent-two.bin"),
    corpus.seed("dirent-bad.bin"),
    corpus.seed("empty.bin"),
};

/// The path `input` spells over the alphabet `a b . /`, so a fuzz input
/// names components of the scratch tree more often than raw bytes do.
fn spell(input: []const u8, out: *[max_path]u8) []const u8 {
    const alphabet = "ab./";
    for (input, 0..) |c, i| out[i] = alphabet[c % alphabet.len];
    return out[0..input.len];
}

fn normReference(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    var lead: usize = 0;
    while (lead < path.len and path[lead] == '/') lead += 1;
    const prefix: []const u8 = if (lead == 0) "" else if (lead == 2) "//" else "/";
    var stack: std.ArrayList([]const u8) = .empty;
    defer stack.deinit(gpa);
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (stack.items.len > 0 and !std.mem.eql(u8, stack.items[stack.items.len - 1], "..")) {
                _ = stack.pop();
                continue;
            }
            if (lead > 0) continue;
        }
        try stack.append(gpa, part);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, prefix);
    for (stack.items, 0..) |part, i| {
        if (i > 0) try out.append(gpa, '/');
        try out.appendSlice(gpa, part);
    }
    if (out.items.len == 0) try out.append(gpa, '.');
    return out.toOwnedSlice(gpa);
}

fn checkNorm(gpa: std.mem.Allocator, path: []const u8) !void {
    const norm = try fsx.normPath(gpa, path);
    defer gpa.free(norm);
    const want = try normReference(gpa, path);
    defer gpa.free(want);
    try testing.expectEqualStrings(want, norm);
    const twice = try fsx.normPath(gpa, norm);
    defer gpa.free(twice);
    try testing.expectEqualStrings(norm, twice);

    const abs = try fsx.absPath(gpa, path);
    defer gpa.free(abs);
    try testing.expect(abs.len > 0 and abs[0] == '/');
    const abs_norm = try fsx.normPath(gpa, abs);
    defer gpa.free(abs_norm);
    try testing.expectEqualStrings(abs, abs_norm);
    if (path.len > 0 and path[0] == '/') try testing.expectEqualStrings(norm, abs);
}

fn fuzzNormPath(_: void, smith: *Smith) anyerror!void {
    const gpa = testing.allocator;
    var buf: [max_path]u8 = undefined;
    const n = smith.slice(&buf);
    const raw = buf[0..n];
    try checkNorm(gpa, raw);
    var spelled_buf: [max_path]u8 = undefined;
    try checkNorm(gpa, spell(raw, &spelled_buf));

    const beside = try fsx.tempBeside(gpa, raw, "1.ab");
    defer gpa.free(beside);
    try testing.expect(std.mem.endsWith(u8, beside, ".tmp"));
    var tmp_buf: [sys.path_max]u8 = undefined;
    const tmp = try fsx.tmpName(raw, &tmp_buf);
    try testing.expect(std.mem.endsWith(u8, tmp, ".tmp"));

    if (env.validName(raw)) {
        try testing.expect(raw.len > 0 and std.mem.findScalar(u8, raw, '=') == null);
    }

    var why: []const u8 = "";
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    _ = relocate.prefixPair(arena_state.allocator(), raw, "/live/tree", &why) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {},
    };
    _ = relocate.isPycachePath(raw);
}

test "fuzz normPath and absPath agree with a reference and are idempotent" {
    try testing.fuzz({}, fuzzNormPath, .{ .corpus = &path_seeds });
}

fn fuzzDirent(_: void, smith: *Smith) anyerror!void {
    var buf: [max_path]u8 = undefined;
    const len = smith.slice(&buf);
    const bytes = buf[0..len];
    var off: usize = 0;
    var records: usize = 0;
    while (off < len) {
        const rec = fsx.direntAt(bytes, off, len) catch break;
        try testing.expect(rec.next > off and rec.next <= len);
        try testing.expect(std.mem.findScalar(u8, rec.name, 0) == null);
        try testing.expect(rec.name.len < rec.next - off);
        off = rec.next;
        records += 1;
    }
    try testing.expect(records <= len);
    const start = smith.valueRangeAtMost(u16, 0, @intCast(len + 1));
    const filled = smith.valueRangeAtMost(u16, 0, @intCast(len + 1));
    if (fsx.direntAt(bytes, start, filled)) |rec| {
        try testing.expect(filled <= len and start < rec.next and rec.next <= filled);
    } else |err| try testing.expectEqual(error.Unexpected, err);
}

test "fuzz direntAt decodes records that stay inside the buffer" {
    try testing.fuzz({}, fuzzDirent, .{ .corpus = &dirent_seeds });
}

const Tree = struct {
    scratch: test_support.ScratchDir,
    root: []const u8,

    fn init(gpa: std.mem.Allocator, tag: []const u8, root_buf: *[sys.path_max]u8) !Tree {
        const scratch = try test_support.ScratchDir.init(gpa, tag);
        errdefer scratch.deinit();
        const dir = scratch.fd;
        try fsx.writeNewAtomic(dir, "a", "alpha", 0o600);
        var zb: [sys.path_max:0]u8 = undefined;
        _ = try sys.call(linux.mkdirat, .{ dir, (try sys.z(&zb, "d")).ptr, @as(linux.mode_t, 0o700) });
        try fsx.writeNewAtomic(dir, "d/b", "bravo", 0o600);
        _ = try sys.call(linux.symlinkat, .{ "..", dir, (try sys.z(&zb, "link")).ptr });
        const root = try fsx.realpathFd(dir, root_buf);
        return .{ .scratch = scratch, .root = root };
    }

    fn deinit(t: Tree) void {
        t.scratch.deinit();
    }

    fn holds(t: Tree, fd: fsx.fd_t) !void {
        var buf: [sys.path_max]u8 = undefined;
        const real = try fsx.realpathFd(fd, &buf);
        if (std.mem.eql(u8, real, t.root)) return;
        try testing.expect(std.mem.startsWith(u8, real, t.root) and real[t.root.len] == '/');
    }
};

/// True when `rel` stays under the directory it is opened against.
/// An absolute path ignores that directory.
/// A NUL byte, a `..` that leaves the directory, and `link` are refused.
/// `link` is the scratch symlink to `..`.
fn staysRelative(rel: []const u8) bool {
    if (std.mem.indexOfScalar(u8, rel, 0) != null) return false;
    if (rel.len > 0 and rel[0] == '/') return false;
    var depth: usize = 0;
    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (depth == 0) return false;
            depth -= 1;
        } else {
            if (std.mem.eql(u8, part, "link")) return false;
            depth += 1;
        }
    }
    return true;
}

/// True when `root/rel` normalizes to `root` or to a path inside it.
/// A NUL byte and a `..` that leaves `root` are refused.
/// `link` is the scratch symlink to `..`, so it is refused.
fn joinsInside(root: []const u8, rel: []const u8) bool {
    if (std.mem.indexOfScalar(u8, rel, 0) != null) return false;
    var base: usize = 0;
    var root_it = std.mem.splitScalar(u8, root, '/');
    while (root_it.next()) |part| {
        if (part.len != 0) base += 1;
    }
    var depth = base;
    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (depth <= base) return false;
            depth -= 1;
        } else {
            if (std.mem.eql(u8, part, "link")) return false;
            depth += 1;
        }
    }
    return true;
}

fn walkBeneath(t: Tree, rel: []const u8) !void {
    const dir = t.scratch.fd;
    if (fsx.openBeneath(dir, rel, .{ .PATH = true }, 0, false)) |fd| {
        defer sys.close(fd);
        try t.holds(fd);
    } else |_| {}
    if (fsx.openBeneath(dir, rel, .{ .DIRECTORY = true }, 0, true)) |fd| {
        defer sys.close(fd);
        try t.holds(fd);
    } else |_| {}
    if (relocate.openDirComponents(dir, rel)) |fd| {
        defer sys.close(fd);
        try t.holds(fd);
    } else |_| {}
    if (!staysRelative(rel)) return;
    if (fsx.openRegular(dir, rel, false)) |opened| {
        defer sys.close(opened.fd);
        try t.holds(opened.fd);
    } else |_| {}
    if (fsx.openDir(dir, rel, false)) |fd| {
        defer sys.close(fd);
        try t.holds(fd);
    } else |_| {}
    if (state.openPrivate(dir, rel, false)) |maybe| {
        if (maybe) |fd| {
            defer sys.close(fd);
            try t.holds(fd);
        }
    } else |_| {}
    if (state.readPrivate(testing.allocator, dir, rel, 64)) |maybe| {
        if (maybe) |bytes| testing.allocator.free(bytes);
    } else |err| if (err == error.OutOfMemory) return err;
    _ = fsx.statAt(dir, rel, false) catch {};
    _ = fsx.isDir(dir, rel, true);
    _ = fsx.isFile(dir, rel, false);
}

fn fuzzBeneath(_: void, smith: *Smith) anyerror!void {
    const gpa = testing.allocator;
    var buf: [max_path]u8 = undefined;
    const n = smith.slice(&buf);
    const raw = buf[0..n];
    var root_buf: [sys.path_max]u8 = undefined;
    const before = try test_support.fdCount(gpa);
    {
        const t = try Tree.init(gpa, "fuzz-beneath", &root_buf);
        defer t.deinit();
        try walkBeneath(t, raw);
        var spelled_buf: [max_path]u8 = undefined;
        try walkBeneath(t, spell(raw, &spelled_buf));

        if (joinsInside(t.root, raw)) {
            const joined = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ t.root, raw });
            defer gpa.free(joined);
            _ = state.preflightRoot(joined) catch {};
            if (dirseal.openDirLong(joined, false)) |fd| {
                defer sys.close(fd);
                try t.holds(fd);
            } else |_| {}
            var real_buf: [sys.path_max]u8 = undefined;
            _ = fsx.realpath(fsx.cwd, joined, &real_buf) catch {};
        }
    }
    const after = try test_support.fdCount(gpa);
    try testing.expectEqual(before, after);
}

test "fuzz descriptor-relative opens stay beneath their root and close every descriptor" {
    try testing.fuzz({}, fuzzBeneath, .{ .corpus = &path_seeds });
}

fn walkAnchor(root: *anchor.Root, t: Tree, rel: []const u8) !void {
    if (anchor.parentOf(root, rel, false)) |parent| {
        defer sys.close(parent.dir);
        try t.holds(parent.dir);
        try testing.expect(parent.name.len > 0);
        try testing.expect(std.mem.findScalar(u8, parent.name, '/') == null);
    } else |_| {}
    if (anchor.openRead(root, rel)) |fd| {
        defer sys.close(fd);
        try t.holds(fd);
    } else |_| {}
    if (anchor.openDir(root, rel, false)) |fd| {
        defer sys.close(fd);
        try t.holds(fd);
    } else |_| {}
    if (anchor.child(root, rel, false)) |sub| {
        var c = sub;
        defer c.deinit();
        try t.holds(c.fd);
    } else |_| {}
    if (!staysRelative(rel)) return;
    _ = anchor.statAt(root.fd, rel) catch {};
    _ = anchor.slotAt(root.fd, rel) catch {};
    if (anchor.readLink(testing.allocator, root.fd, rel)) |target| {
        testing.allocator.free(target);
    } else |err| if (err == error.OutOfMemory) return err;
}

fn fuzzAnchor(_: void, smith: *Smith) anyerror!void {
    const gpa = testing.allocator;
    var buf: [max_path]u8 = undefined;
    const n = smith.slice(&buf);
    const raw = buf[0..n];
    var root_buf: [sys.path_max]u8 = undefined;
    const before = try test_support.fdCount(gpa);
    {
        const t = try Tree.init(gpa, "fuzz-anchor", &root_buf);
        defer t.deinit();
        var note: []u8 = &.{};
        var root = try anchor.open(gpa, t.root, .{}, &note);
        defer root.deinit();
        try walkAnchor(&root, t, raw);
        var spelled_buf: [max_path]u8 = undefined;
        try walkAnchor(&root, t, spell(raw, &spelled_buf));
        try testing.expect(try anchor.identical(&root));

        if (joinsInside(t.root, raw)) {
            const joined = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ t.root, raw });
            defer gpa.free(joined);
            var other_note: []u8 = &.{};
            if (anchor.open(gpa, joined, .{}, &other_note)) |other| {
                var o = other;
                defer o.deinit();
                try t.holds(o.fd);
            } else |_| {}
            if (other_note.len > 0) gpa.free(other_note);
        }
    }
    const after = try test_support.fdCount(gpa);
    try testing.expectEqual(before, after);
}

test "fuzz anchor walks stay beneath the root and close every descriptor" {
    try testing.fuzz({}, fuzzAnchor, .{ .corpus = &path_seeds });
}

fn fuzzDirIter(_: void, smith: *Smith) anyerror!void {
    const gpa = testing.allocator;
    var buf: [max_path]u8 = undefined;
    const n = smith.slice(&buf);
    var root_buf: [sys.path_max]u8 = undefined;
    const t = try Tree.init(gpa, "fuzz-iter", &root_buf);
    defer t.deinit();
    var spelled_buf: [max_path]u8 = undefined;
    const name = spell(buf[0..@min(n, 32)], &spelled_buf);
    if (name.len > 0 and std.mem.findScalar(u8, name, '/') == null and !std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..")) {
        fsx.writeNewAtomic(t.scratch.fd, name, buf[0..n], 0o600) catch {};
    }
    const listed = try anchor.list(gpa, t.scratch.fd);
    defer {
        for (listed) |e| gpa.free(e.name);
        gpa.free(listed);
    }
    var seen_a = false;
    for (listed) |e| {
        try testing.expect(!std.mem.eql(u8, e.name, ".") and !std.mem.eql(u8, e.name, ".."));
        if (std.mem.eql(u8, e.name, "a")) seen_a = true;
    }
    try testing.expect(seen_a);
    try testing.expect(listed.len >= 3);
}

test "fuzz anchor list names every entry of a directory" {
    try testing.fuzz({}, fuzzDirIter, .{ .corpus = &path_seeds });
}

test "path fuzz gates keep absolute and climbing paths out of unguarded opens" {
    try testing.expect(!staysRelative("/"));
    try testing.expect(!staysRelative("/etc/passwd"));
    try testing.expect(!staysRelative(".."));
    try testing.expect(!staysRelative("d/../.."));
    try testing.expect(!staysRelative("link"));
    try testing.expect(staysRelative("a"));
    try testing.expect(staysRelative("d/b"));
    try testing.expect(staysRelative("d/../a"));
    try testing.expect(!joinsInside("/scratch", ".."));
    try testing.expect(!joinsInside("/scratch", "../../../etc/passwd"));
    try testing.expect(!joinsInside("/scratch", "//a/../.."));
    try testing.expect(!joinsInside("/scratch", "link"));
    try testing.expect(joinsInside("/scratch", "/"));
    try testing.expect(joinsInside("/scratch", "d/b"));
}
