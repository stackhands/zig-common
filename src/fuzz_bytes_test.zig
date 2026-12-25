//! Fuzz tests for gzip, the `.licensed-logs` list, and the byte decoders
//! and parsers: TOML, Python text, inventory documents, Lmod output,
//! timestamps and byte search.
const std = @import("std");
const testing = std.testing;
const Smith = testing.Smith;
const flate = std.compress.flate;
const corpus = @import("fuzz_corpus.zig");
const logs = @import("logs.zig");
const fsx = @import("fsx.zig");
const sys = @import("sys.zig");
const toml = @import("toml.zig");
const pytext = @import("pytext.zig");
const inventory = @import("inventory.zig");
const lmod = @import("lmod.zig");
const time = @import("time.zig");
const simd = @import("simd.zig");
const argparse = @import("argparse.zig");
const test_support = @import("test_support.zig");

const max_input = 2048;
const gunzip_limit = 1 << 20;

const gzip_seeds = [_][]const u8{
    corpus.seed("gzip-hello.gz"),
    corpus.seed("gzip-empty.gz"),
    corpus.seed("gzip-two-members.gz"),
    corpus.seed("gzip-padded.gz"),
    corpus.seed("gzip-truncated.gz"),
    corpus.seed("gzip-plain.txt"),
    corpus.seed("empty.bin"),
};

const text_seeds = [_][]const u8{
    corpus.seed("text-mixed.bin"),
    corpus.seed("text-quote.bin"),
    corpus.seed("list-two.txt"),
    corpus.seed("rfc3339.txt"),
    corpus.seed("hex16.txt"),
    corpus.seed("empty.bin"),
};

const document_seeds = [_][]const u8{
    corpus.seed("toml-basic.toml"),
    corpus.seed("inventory.json"),
    corpus.seed("modulerc.lua"),
    corpus.seed("only-list.txt"),
    corpus.seed("targets.toml"),
    corpus.seed("lmod.txt"),
    corpus.seed("empty.bin"),
};

fn compress(gpa: std.mem.Allocator, plain: []const u8) ![]u8 {
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    var aw: std.Io.Writer.Allocating = try .initCapacity(gpa, 64);
    errdefer aw.deinit();
    var c = try flate.Compress.init(&aw.writer, window, .gzip, .default);
    try c.writer.writeAll(plain);
    try c.finish();
    return aw.toOwnedSlice();
}

fn fuzzGunzip(_: void, smith: *Smith) anyerror!void {
    const gpa = testing.allocator;
    var buf: [max_input]u8 = undefined;
    const n = smith.slice(&buf);
    const raw = buf[0..n];
    const got = logs.gunzip(gpa, raw, gunzip_limit) catch |err| switch (err) {
        error.BadGzip, error.StreamTooLong => return,
        error.OutOfMemory => return err,
    };
    defer gpa.free(got);
    try testing.expect(got.len < gunzip_limit);
    const again = try compress(gpa, got);
    defer gpa.free(again);
    const back = try logs.gunzip(gpa, again, gunzip_limit);
    defer gpa.free(back);
    try testing.expectEqualSlices(u8, got, back);
}

test "fuzz gunzip accepts only gzip and decodes it again after recompression" {
    try testing.fuzz({}, fuzzGunzip, .{ .corpus = &gzip_seeds });
}

fn fuzzGzipRoundTrip(_: void, smith: *Smith) anyerror!void {
    const gpa = testing.allocator;
    var buf: [max_input]u8 = undefined;
    const n = smith.slice(&buf);
    const plain = buf[0..n];
    const packed_bytes = try compress(gpa, plain);
    defer gpa.free(packed_bytes);
    const back = try logs.gunzip(gpa, packed_bytes, gunzip_limit);
    defer gpa.free(back);
    try testing.expectEqualSlices(u8, plain, back);
    try testing.expectError(error.StreamTooLong, logs.gunzip(gpa, packed_bytes, plain.len));
}

test "fuzz gunzip returns the bytes that were compressed" {
    try testing.fuzz({}, fuzzGzipRoundTrip, .{ .corpus = &text_seeds });
}

fn readFile(gpa: std.mem.Allocator, dir: fsx.fd_t, name: []const u8) ![]u8 {
    const opened = try fsx.openRegular(dir, name, false);
    defer sys.close(opened.fd);
    return fsx.readAll(gpa, opened.fd, gunzip_limit);
}

fn fuzzGzipInPlace(_: void, smith: *Smith) anyerror!void {
    const gpa = testing.allocator;
    var buf: [max_input]u8 = undefined;
    const n = smith.slice(&buf);
    const plain = buf[0..n];
    const scratch = try test_support.ScratchDir.init(gpa, "fuzz-gzip");
    defer scratch.deinit();
    const src = try sys.openat(scratch.fd, "run.log", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    {
        defer sys.close(src);
        try sys.writeAll(src, plain);
    }
    const io = std.Io.Threaded.global_single_threaded.io();
    try logs.gzipInPlace(gpa, io, scratch.fd, "run.log");
    try testing.expectError(error.NotFound, fsx.statAt(scratch.fd, "run.log", false));
    const archive = try readFile(gpa, scratch.fd, "run.log.gz");
    defer gpa.free(archive);
    try testing.expect(archive.len >= 18);
    try testing.expectEqualSlices(u8, &.{ 0x1f, 0x8b, 8 }, archive[0..3]);
    const back = try logs.gunzip(gpa, archive, gunzip_limit);
    defer gpa.free(back);
    try testing.expectEqualSlices(u8, plain, back);
}

test "fuzz gzipInPlace replaces a log with an archive of the same bytes" {
    try testing.fuzz({}, fuzzGzipInPlace, .{ .corpus = &text_seeds });
}

fn fuzzRenameInList(_: void, smith: *Smith) anyerror!void {
    const gpa = testing.allocator;
    var buf: [max_input]u8 = undefined;
    const n = smith.slice(&buf);
    const content = buf[0..n];
    var none: std.StringHashMapUnmanaged([]const u8) = .empty;
    try testing.expect((try logs.renameInList(gpa, content, &none)) == null);

    var renames: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer renames.deinit(gpa);
    const body = if (content.len > 0 and content[content.len - 1] == '\n') content[0 .. content.len - 1] else content;
    var it = std.mem.splitScalar(u8, body, '\n');
    const first = it.next() orelse "";
    try renames.put(gpa, first, "renamed.gz");
    const got = try logs.renameInList(gpa, content, &renames);
    if (content.len == 0) {
        try testing.expect(got == null);
        return;
    }
    const out = got orelse return error.TestUnexpectedResult;
    defer gpa.free(out);
    try testing.expect(out.len > 0 and out[out.len - 1] == '\n');
    var lines = std.mem.splitScalar(u8, out[0 .. out.len - 1], '\n');
    var want = std.mem.splitScalar(u8, body, '\n');
    while (want.next()) |line| {
        const seen = lines.next() orelse return error.TestUnexpectedResult;
        const expected = if (std.mem.eql(u8, line, first)) "renamed.gz" else line;
        try testing.expectEqualStrings(expected, seen);
    }
    try testing.expect(lines.next() == null);
}

test "fuzz renameInList rewrites exactly the listed lines" {
    try testing.fuzz({}, fuzzRenameInList, .{ .corpus = &text_seeds });
}

fn unquote(gpa: std.mem.Allocator, quoted: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < quoted.len) {
        if (quoted[i] == '\'') {
            const end = std.mem.findScalarPos(u8, quoted, i + 1, '\'') orelse return error.TestUnexpectedResult;
            try out.appendSlice(gpa, quoted[i + 1 .. end]);
            i = end + 1;
        } else if (std.mem.startsWith(u8, quoted[i..], "\"'\"")) {
            try out.append(gpa, '\'');
            i += 3;
        } else {
            try out.append(gpa, quoted[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(gpa);
}

fn fuzzPytext(_: void, smith: *Smith) anyerror!void {
    const gpa = testing.allocator;
    var buf: [max_input]u8 = undefined;
    const n = smith.slice(&buf);
    const s = buf[0..n];

    var at: usize = 0;
    while (at < s.len) {
        const ch = pytext.nextChar(s[at..]);
        try testing.expect(ch.len >= 1 and ch.len <= 4 and at + ch.len <= s.len);
        if (ch.cp == null) try testing.expectEqual(@as(u3, 1), ch.len);
        at += ch.len;
    }

    const decoded = try pytext.decodeReplace(gpa, s);
    defer gpa.free(decoded);
    try testing.expect(std.unicode.utf8ValidateSlice(decoded));
    if (std.unicode.utf8ValidateSlice(s)) try testing.expectEqualSlices(u8, s, decoded);

    const ascii = try pytext.decimalToAscii(gpa, s);
    defer gpa.free(ascii);
    try testing.expect(ascii.len <= s.len);

    const stripped = pytext.pyStrip(s);
    try testing.expect(stripped.len <= s.len);
    try testing.expectEqualSlices(u8, stripped, pytext.pyStrip(stripped));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const parts = try pytext.pySplit(arena_state.allocator(), s);
    for (parts) |p| try testing.expect(p.len > 0);

    const quoted = try pytext.shellQuote(gpa, s);
    defer gpa.free(quoted);
    const unquoted = try unquote(gpa, quoted);
    defer gpa.free(unquoted);
    try testing.expectEqualSlices(u8, s, unquoted);

    const shown = try pytext.reprStrAlloc(gpa, s);
    defer gpa.free(shown);
    try testing.expect(shown.len >= 2);
    try testing.expectEqual(shown[0], shown[shown.len - 1]);
    try testing.expect(std.unicode.utf8ValidateSlice(shown));

    const token = try argparse.reprToken(gpa, s);
    defer gpa.free(token);
    try testing.expectEqualSlices(u8, shown, token);
    inline for (.{ .py314, .never, .any }) |mode| {
        if (argparse.optionLike(s, mode)) try testing.expect(s.len > 0 and s[0] == '-');
    }
}

test "fuzz pytext decodes, strips and quotes any bytes" {
    try testing.fuzz({}, fuzzPytext, .{ .corpus = &text_seeds });
}

fn fuzzToml(_: void, smith: *Smith) anyerror!void {
    var buf: [max_input]u8 = undefined;
    const n = smith.slice(&buf);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var diag: toml.Diagnostic = .{};
    _ = toml.parse(arena_state.allocator(), buf[0..n], &diag) catch |err| switch (err) {
        error.Syntax => {
            try testing.expect(diag.line >= 1 and diag.col >= 1);
            return;
        },
        error.OutOfMemory => return err,
    };
    try testing.expect(std.unicode.utf8ValidateSlice(buf[0..n]));
}

test "fuzz toml parse reports a position for every syntax error" {
    try testing.fuzz({}, fuzzToml, .{ .corpus = &document_seeds });
}

fn globSame(a: u8, b: u8, case_sensitive: bool) bool {
    return if (case_sensitive) a == b else std.ascii.toLower(a) == std.ascii.toLower(b);
}

/// `*` matches any byte run and `?` matches one byte.
/// The rows are the pattern prefixes, so a run of stars stays linear in the two lengths.
fn globReference(pattern: []const u8, text: []const u8, case_sensitive: bool) bool {
    var prev: [13]bool = @splat(false);
    var curr: [13]bool = @splat(false);
    prev[0] = true;
    for (pattern) |p| {
        @memset(curr[0 .. text.len + 1], false);
        if (p == '*') curr[0] = prev[0];
        for (text, 0..) |t, j| {
            if (p == '*') {
                curr[j + 1] = curr[j] or prev[j + 1];
            } else if (p == '?' or globSame(p, t, case_sensitive)) {
                curr[j + 1] = prev[j];
            }
        }
        const done = prev;
        prev = curr;
        curr = done;
    }
    return prev[text.len];
}

fn fuzzInventory(_: void, smith: *Smith) anyerror!void {
    const gpa = testing.allocator;
    var buf: [max_input]u8 = undefined;
    const n = smith.slice(&buf);
    const s = buf[0..n];

    if (inventory.parseInventoryJson(gpa, s, "fuzz.json")) |parsed| {
        var inv = parsed;
        defer inv.deinit(gpa);
        const text = try inventory.serializeInventoryJson(gpa, &inv);
        defer gpa.free(text);
        var again = try inventory.parseInventoryJson(gpa, text, "fuzz.json");
        defer again.deinit(gpa);
        const text2 = try inventory.serializeInventoryJson(gpa, &again);
        defer gpa.free(text2);
        try testing.expectEqualStrings(text, text2);
    } else |err| if (err == error.OutOfMemory) return err;

    var aliases: std.ArrayList(inventory.ModuleAlias) = .empty;
    defer {
        for (aliases.items) |a| a.deinit(gpa);
        aliases.deinit(gpa);
    }
    try inventory.parseModulercLua(gpa, s, &aliases);

    var only = try inventory.parseOnlyList(gpa, s);
    defer {
        var keys = only.keyIterator();
        while (keys.next()) |k| gpa.free(k.*);
        only.deinit(gpa);
    }

    const targets = try inventory.parseTargetsToml(gpa, s);
    defer {
        for (targets) |t| t.deinit(gpa);
        gpa.free(targets);
    }

    const changes = try lmod.parsePython(gpa, s);
    defer {
        for (changes) |c| {
            gpa.free(c.name);
            if (c.value) |v| gpa.free(v);
        }
        gpa.free(changes);
    }

    if (inventory.isValidComponent(s)) {
        try testing.expect(s.len > 0 and s.len <= 128 and s[0] != '.');
        try testing.expect(std.mem.findScalar(u8, s, '/') == null);
    }

    if (inventory.decodeHex(16, s)) |bytes| {
        var hex: [32]u8 = undefined;
        const digits = "0123456789abcdef";
        for (bytes, 0..) |b, i| {
            hex[2 * i] = digits[b >> 4];
            hex[2 * i + 1] = digits[b & 0x0f];
        }
        const again = inventory.decodeHex(16, &hex) orelse return error.TestUnexpectedResult;
        try testing.expectEqualSlices(u8, &bytes, &again);
        try testing.expect(std.ascii.eqlIgnoreCase(&hex, s));
    } else if (s.len == 32) {
        var all_hex = true;
        for (s) |c| all_hex = all_hex and std.ascii.isHex(c);
        try testing.expect(!all_hex);
    }

    if (inventory.parseSigningKey(s)) |_| {} else |_| {}
    if (inventory.parsePublicKey(s)) |_| {} else |_| {}
    _ = inventory.parseRfc3339Utc(s);
}

test "fuzz inventory and Lmod parsers read any bytes" {
    try testing.fuzz({}, fuzzInventory, .{ .corpus = &document_seeds });
}

fn fuzzGlob(_: void, smith: *Smith) anyerror!void {
    var pbuf: [12]u8 = undefined;
    var tbuf: [12]u8 = undefined;
    const pn = smith.slice(&pbuf);
    const tn = smith.slice(&tbuf);
    const pattern = pbuf[0..pn];
    const text = tbuf[0..tn];
    inline for (.{ true, false }) |cs| {
        try testing.expectEqual(globReference(pattern, text, cs), inventory.globMatch(pattern, text, cs));
    }
    try testing.expect(inventory.globMatch("*", text, true));
}

test "fuzz globMatch agrees with a linear reference" {
    try testing.fuzz({}, fuzzGlob, .{ .corpus = &.{
        corpus.entry(&.{ "a*b", "axxb" }),
        corpus.entry(&.{ "?", "z" }),
        corpus.entry(&.{ "**", "" }),
        corpus.entry(&.{ "A*", "abc" }),
    } });
}

fn fuzzTime(_: void, smith: *Smith) anyerror!void {
    const days = smith.valueRangeAtMost(i64, -719_162, 2_932_896);
    const civil = time.civilFromDays(days);
    try testing.expect(civil.month >= 1 and civil.month <= 12);
    try testing.expect(civil.day >= 1 and civil.day <= time.daysInMonth(civil.year, civil.month));
    try testing.expectEqual(days, time.daysFromCivil(civil.year, civil.month, civil.day));

    const epoch = smith.valueRangeAtMost(i64, -62_135_596_800, 253_402_300_799);
    var buf: [20]u8 = undefined;
    const text = time.formatRfc3339Utc(&buf, epoch);
    try testing.expectEqual(@as(usize, 20), text.len);
    const parsed = inventory.parseRfc3339Utc(text) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(epoch, parsed);
}

test "fuzz civil dates and RFC 3339 text round trip" {
    try testing.fuzz({}, fuzzTime, .{});
}

fn fuzzSimd(_: void, smith: *Smith) anyerror!void {
    var buf: [max_input]u8 = undefined;
    const n = smith.slice(&buf);
    const hay = buf[0..n];
    const byte = smith.value(u8);
    try testing.expectEqual(std.mem.findScalar(u8, hay, byte), simd.findByte(hay, byte));
    try testing.expectEqual(std.mem.count(u8, hay, &.{byte}), simd.countByte(hay, byte));
    const start = smith.valueRangeAtMost(u16, 0, @intCast(n));
    const want = if (start >= n) null else if (std.mem.findScalar(u8, hay[start..], byte)) |k| start + k else null;
    try testing.expectEqual(want, simd.findBytePos(hay, start, byte));
}

test "fuzz simd byte search agrees with std.mem" {
    try testing.fuzz({}, fuzzSimd, .{ .corpus = &text_seeds });
}
