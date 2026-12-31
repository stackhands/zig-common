//! Fuzz tests for the mount table parser and the device path lookup in
//! src/mountinfo.zig.
const std = @import("std");
const testing = std.testing;
const Smith = testing.Smith;
const corpus = @import("fuzz_corpus.zig");
const mountinfo = @import("mountinfo.zig");

const Allocator = std.mem.Allocator;
const max_table = 1024;
const max_path = 128;

fn octalValue(c: u8) ?u16 {
    return switch (c) {
        '0'...'7' => c - '0',
        else => null,
    };
}

fn escapeAt(s: []const u8, i: usize) ?u8 {
    if (s.len - i < 4 or s[i] != '\\') return null;
    var value: u16 = 0;
    for (s[i + 1 .. i + 4]) |c| value = value * 8 + (octalValue(c) orelse return null);
    return if (value <= 0xff) @intCast(value) else null;
}

fn unescapeReference(a: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (escapeAt(s, i)) |byte| {
            try out.append(a, byte);
            i += 4;
        } else {
            try out.append(a, s[i]);
            i += 1;
        }
    }
    return out.items;
}

fn words(a: Allocator, s: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, s, ' ');
    while (it.next()) |w| if (w.len != 0) try out.append(a, w);
    return out.items;
}

const Row = struct { device: []const u8, root: []const u8, target: []const u8, super_options: ?[]const u8 };

fn rowsReference(a: Allocator, text: []const u8) ![]const Row {
    var out: std.ArrayList(Row) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var halves = std.mem.splitSequence(u8, line, " - ");
        const left = halves.first();
        if (left.len == line.len) continue;
        const head = try words(a, left);
        const tail = try words(a, halves.rest());
        if (head.len < 5 or tail.len < 2) continue;
        try out.append(a, .{
            .device = head[2],
            .root = try unescapeReference(a, head[3]),
            .target = try unescapeReference(a, head[4]),
            .super_options = if (tail.len >= 3) tail[2] else null,
        });
    }
    return out.items;
}

fn partsReference(a: Allocator, path: []const u8) !?[]const []const u8 {
    if (!std.mem.startsWith(u8, path, "/")) return null;
    var stack: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            _ = stack.pop();
        } else {
            try stack.append(a, part);
        }
    }
    return stack.items;
}

fn covers(target: []const []const u8, path: []const []const u8) bool {
    if (target.len > path.len) return false;
    for (target, path[0..target.len]) |t, p| if (!std.mem.eql(u8, t, p)) return false;
    return true;
}

fn checkLookup(a: Allocator, list: []const mountinfo.Entry, path: []const u8) !void {
    const got = try mountinfo.devicePath(a, list, path);
    const parts = (try partsReference(a, path)) orelse return testing.expect(got == null);
    var best: ?usize = null;
    var depth: usize = 0;
    for (list, 0..) |e, i| {
        const target = (try partsReference(a, e.target)) orelse continue;
        if (!covers(target, parts)) continue;
        if (best == null or target.len >= depth) {
            best = i;
            depth = target.len;
        }
    }
    const index = best orelse return testing.expect(got == null);
    const found = got orelse return error.TestUnexpectedResult;
    const want = list[index];
    try testing.expectEqual(want.mount_id, found.mount.mount_id);
    try testing.expectEqualStrings(want.device, found.mount.device);
    try testing.expectEqualStrings(want.root, found.mount.root);
    try testing.expectEqualStrings(want.target, found.mount.target);
    if (want.super_options) |ws| {
        try testing.expectEqualStrings(ws, found.mount.super_options orelse return error.TestUnexpectedResult);
    } else {
        try testing.expect(found.mount.super_options == null);
    }
    var end = want.root.len;
    while (end > 0 and want.root[end - 1] == '/') end -= 1;
    var expected: std.ArrayList(u8) = .empty;
    try expected.appendSlice(a, want.root[0..end]);
    for (parts[depth..]) |part| {
        try expected.append(a, '/');
        try expected.appendSlice(a, part);
    }
    try testing.expectEqualStrings(if (expected.items.len == 0) "/" else expected.items, found.path);
}

fn checkTable(a: Allocator, table: []const u8, path: []const u8) !void {
    try testing.expectEqualStrings(try unescapeReference(a, table), try mountinfo.unescape(a, table));
    const list = try mountinfo.entries(a, table);
    const rows = try rowsReference(a, table);
    try testing.expectEqual(rows.len, list.len);
    for (rows, list) |row, e| {
        try testing.expectEqualStrings(row.device, e.device);
        try testing.expectEqualStrings(row.root, e.root);
        try testing.expectEqualStrings(row.target, e.target);
        if (row.super_options) |rs| {
            try testing.expectEqualStrings(rs, e.super_options orelse return error.TestUnexpectedResult);
        } else {
            try testing.expect(e.super_options == null);
        }
    }
    try checkLookup(a, list, path);
}

fn fuzzTable(_: void, smith: *Smith) anyerror!void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var table_buf: [max_table]u8 = undefined;
    const table = table_buf[0..smith.slice(&table_buf)];
    var path_buf: [max_path]u8 = undefined;
    const path = path_buf[0..smith.slice(&path_buf)];
    try checkTable(arena.allocator(), table, path);
}

const sample_table = "22 1 8:1 / / rw,relatime shared:1 - ext4 /dev/sda1 rw\n" ++
    "40 22 0:52 /data /apps rw - nfs4 server:/export rw\n" ++
    "41 40 0:52 /data/my\\040tree /apps/my\\040tree rw - nfs4 server:/export rw\n" ++
    "42 40 0:60 /top /apps rw - tmpfs tmpfs rw\n";

const table_seeds = blk: {
    @setEvalBranchQuota(1_000_000);
    break :blk [_][]const u8{
        corpus.entry(&.{ sample_table, "/apps/my tree/lib" }),
        corpus.entry(&.{ sample_table, "/apps/../etc/hosts" }),
        corpus.entry(&.{ sample_table, "//etc/../apps/./x/" }),
        corpus.entry(&.{ sample_table, "/" }),
        corpus.entry(&.{ sample_table, "socket:[1234]" }),
        corpus.entry(&.{ "1 0 0:4 net:[4026531840] /run/netns/a rw - nsfs nsfs rw\n2 0 0:5 /gone//deleted /stale - tmpfs tmpfs\n", "/stale/x" }),
        corpus.entry(&.{ "1 0 0:7 /\\377 /r\xff rw - tmpfs tmpfs rw\n", "/r\xff/\xfe" }),
        corpus.entry(&.{ "1 0 0:8 / /a rw tmpfs tmpfs rw\n2 0 0:9 / /b rw - tmpfs\n3 0 0:10 / - tmpfs tmpfs\n", "/a" }),
        corpus.entry(&.{ "  1  0  8:2  /  /c  rw  -  ext4  /dev/sdb  - x\n", "/c/d" }),
        corpus.entry(&.{ "\\040\\134\\377\\400\\777\\08\\04\\\\040\\+40\\", "/" }),
        corpus.entry(&.{ "", "" }),
        corpus.entry(&.{ "1 0 8:1 /data/ / rw - ext4 /dev/sda1 rw\n2 0 8:2 /new/ / rw - ext4 /dev/sdb1 rw\n", "/" }),
        corpus.entry(&.{ "1 0 0:63 /\xff/ / rw - tmpfs tmpfs rw\n", "/../../\xfe" }),
    };
};

test "fuzz mount table entries and device paths agree with a reference" {
    try testing.fuzz({}, fuzzTable, .{ .corpus = &table_seeds });
}

const names = [_][]const u8{ "a", "b", "ab", ".", "..", "", "\xff", "c d" };
const roots = [_][]const u8{ "/", "/r", "/r/s", "/r/", "net:[1]", "/g//deleted" };

fn builtPath(a: Allocator, bytes: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (bytes) |b| {
        try out.append(a, '/');
        try out.appendSlice(a, names[b % names.len]);
    }
    if (out.items.len == 0) try out.append(a, '/');
    return out.items;
}

fn checkBuilt(a: Allocator, bytes: []const u8) !void {
    var list: std.ArrayList(mountinfo.Entry) = .empty;
    var i: usize = 0;
    while (i + 2 <= bytes.len and list.items.len < 8) {
        const control = bytes[i];
        const len = @min(@as(usize, control % 4), bytes.len - i - 2);
        try list.append(a, .{
            .mount_id = list.items.len + 1,
            .device = try a.print("0:{d}", .{bytes[i + 1] % 4}),
            .root = roots[control % roots.len],
            .target = try builtPath(a, bytes[i + 2 ..][0..len]),
            .options = null,
            .fstype = "tmpfs",
            .source = "tmpfs",
        });
        i += 2 + len;
        try checkLookup(a, list.items, try builtPath(a, bytes[i..][0..@min(5, bytes.len - i)]));
    }
    try checkLookup(a, list.items, try builtPath(a, bytes[i..]));
}

fn fuzzBuilt(_: void, smith: *Smith) anyerror!void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var buf: [64]u8 = undefined;
    try checkBuilt(arena.allocator(), buf[0..smith.slice(&buf)]);
}

const built_seeds = [_][]const u8{
    corpus.entry(&.{"\x00\x00\x01\x01\x00\x02\x02\x00\x01\x00\x01\x06"}),
    corpus.entry(&.{"\x05\x01\x00\x09\x02\x00\x00\x03\x04\x01"}),
    corpus.entry(&.{"\x0a\x03\x06\x07\x0f\x00\x06\x07\x05\x06\x07\x04\x02"}),
    corpus.entry(&.{"\x0e\x01\x02\x02\x11\x02\x02\x02\x04\x02"}),
    corpus.entry(&.{"\x04\x00"}),
};

test "fuzz device paths over built mount tables agree with a reference" {
    try testing.fuzz({}, fuzzBuilt, .{ .corpus = &built_seeds });
}

test "the mount table seeds fit their buffers and reach the lookup" {
    for (table_seeds) |framed| {
        var smith: Smith = .{ .in = framed };
        var table_buf: [max_table + 1]u8 = undefined;
        const table = table_buf[0..smith.slice(&table_buf)];
        var path_buf: [max_path + 1]u8 = undefined;
        const path = path_buf[0..smith.slice(&path_buf)];
        try testing.expect(table.len <= max_table and path.len <= max_path);
        try testing.expectEqual(@as(usize, 0), smith.in.?.len);
        var again: Smith = .{ .in = framed };
        try fuzzTable({}, &again);
    }
    for (built_seeds) |framed| {
        var smith: Smith = .{ .in = framed };
        var buf: [65]u8 = undefined;
        try testing.expect(smith.slice(&buf) <= 64);
        try testing.expectEqual(@as(usize, 0), smith.in.?.len);
        var again: Smith = .{ .in = framed };
        try fuzzBuilt({}, &again);
    }
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const list = try mountinfo.entries(a, sample_table);
    try testing.expectEqual(@as(usize, 4), list.len);
    const found = (try mountinfo.devicePath(a, list, "/apps/my tree/lib")).?;
    try testing.expectEqualStrings("0:52", found.mount.device);
    try testing.expectEqualStrings("/data/my tree/lib", found.path);
}
