//! JSON as the Python tools these programs replace read and wrote it.
//! `parse` reads one document into `Value`s, keeping strings and numbers
//! as their JSON text until a codec or `toPy` decodes them. The two string
//! codecs are the encodings those tools used:
//! - cache (`decodeCache`, `writeCacheString`): json.dumps(ensure_ascii=True)
//!   of text decoded with surrogateescape, so a byte that is not UTF-8 is a
//!   lone \udcXX;
//! - wire (`decodeWire`, `writeWireString`): one character per byte
//!   (latin-1), so every byte is \u00XX or itself.
//! `toPy` turns a document into `Py` values, strings as cache text, and
//! `dumps` writes `Py` values as json.dumps(indent=N, sort_keys=...) does,
//! byte for byte, float repr included.
const std = @import("std");
const text = @import("pytext.zig");

const Allocator = std.mem.Allocator;

/// One parsed JSON value. Strings and numbers are their JSON text, sliced
/// from the text given to `parse`, which must outlive the value; the codecs
/// and `toPy` decode them. Arrays and objects are allocated from the arena
/// given to `parse`.
pub const Value = union(enum) {
    null,
    bool: bool,
    /// The number's JSON text.
    number: []const u8,
    /// The string's JSON text between the quotes, escapes not yet decoded.
    string: []const u8,
    array: []const Value,
    /// Members in order; a later duplicate key wins, as json.loads keeps it.
    object: []const Member,

    /// The value of `key` in an object, or null when `v` is not an object
    /// or has no such key. A key that appears twice gives its last value,
    /// as json.loads does. A stored key is compared with its escapes
    /// decoded, so `"\u006bind"` matches `kind`.
    pub fn get(v: Value, key: []const u8) ?Value {
        if (v != .object) return null;
        var found: ?Value = null;
        for (v.object) |m| {
            if (keyEql(m.key, key)) found = m.value;
        }
        return found;
    }
};

/// One member of an object: the key's JSON text between the quotes, escapes
/// not yet decoded, and its value.
pub const Member = struct { key: []const u8, value: Value };

/// A raw JSON key equals `want` (UTF-8 or surrogateescape cache bytes) once
/// its escapes and UTF-16 surrogate pairs are decoded.
fn keyEql(raw: []const u8, want: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (i < raw.len) {
        var cp: u21 = undefined;
        if (raw[i] != '\\') {
            const ch = text.nextChar(raw[i..]);
            cp = ch.cp orelse return false;
            i += ch.len;
        } else {
            if (i + 1 >= raw.len) return false;
            const e = raw[i + 1];
            i += 2;
            if (e == 'u') {
                cp = hex4(raw, i) catch return false;
                i += 4;
                if (cp >= 0xD800 and cp <= 0xDBFF and i + 6 <= raw.len and raw[i] == '\\' and raw[i + 1] == 'u') {
                    const lo = hex4(raw, i + 2) catch return false;
                    if (lo >= 0xDC00 and lo <= 0xDFFF) {
                        cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                        i += 6;
                    }
                }
            } else {
                cp = switch (e) {
                    '"' => '"',
                    '\\' => '\\',
                    '/' => '/',
                    'b' => 0x08,
                    'f' => 0x0c,
                    'n' => '\n',
                    'r' => '\r',
                    't' => '\t',
                    else => return false,
                };
            }
        }
        if (j >= want.len) return false;
        const wch = text.nextChar(want[j..]);
        const wcp: u21 = wch.cp orelse (0xDC00 + @as(u21, want[j]));
        if (cp != wcp) return false;
        j += wch.len;
    }
    return j == want.len;
}

fn isHex(s: []const u8) bool {
    if (s.len != 4) return false;
    for (s) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

/// The four hex digits of a \u escape at `raw[i..]`; parseInt alone would
/// also take a sign.
fn hex4(raw: []const u8, i: usize) error{Encoding}!u16 {
    if (i + 4 > raw.len or !isHex(raw[i .. i + 4])) return error.Encoding;
    return std.fmt.parseInt(u16, raw[i .. i + 4], 16) catch unreachable;
}

/// The errors of `parse`: `error.Syntax` for text that is not one JSON
/// document nested at most `max_depth` deep, or `error.OutOfMemory`.
pub const ParseError = Allocator.Error || error{Syntax};

/// Arrays and objects nest at most this deep. The parser recurses once per
/// level, so the bound keeps its stack use fixed.
pub const max_depth = 32;

const Parser = struct {
    s: []const u8,
    i: usize = 0,
    arena: Allocator,

    fn ws(p: *Parser) void {
        while (p.i < p.s.len and (p.s[p.i] == ' ' or p.s[p.i] == '\t' or p.s[p.i] == '\n' or p.s[p.i] == '\r')) p.i += 1;
    }

    fn lit(p: *Parser, l: []const u8) bool {
        if (std.mem.startsWith(u8, p.s[p.i..], l)) {
            p.i += l.len;
            return true;
        }
        return false;
    }

    /// A value inside `depth` arrays and objects.
    fn value(p: *Parser, depth: usize) ParseError!Value {
        p.ws();
        if (p.i >= p.s.len) return error.Syntax;
        switch (p.s[p.i]) {
            'n' => return if (p.lit("null")) .null else error.Syntax,
            't' => return if (p.lit("true")) .{ .bool = true } else error.Syntax,
            'f' => return if (p.lit("false")) .{ .bool = false } else error.Syntax,
            '"' => return .{ .string = try p.string() },
            '[' => {
                if (depth >= max_depth) return error.Syntax;
                p.i += 1;
                var items: std.ArrayList(Value) = .empty;
                p.ws();
                if (p.i < p.s.len and p.s[p.i] == ']') {
                    p.i += 1;
                    return .{ .array = &.{} };
                }
                while (true) {
                    try items.append(p.arena, try p.value(depth + 1));
                    p.ws();
                    if (p.i >= p.s.len) return error.Syntax;
                    if (p.s[p.i] == ',') {
                        p.i += 1;
                        continue;
                    }
                    if (p.s[p.i] == ']') {
                        p.i += 1;
                        return .{ .array = items.items };
                    }
                    return error.Syntax;
                }
            },
            '{' => {
                if (depth >= max_depth) return error.Syntax;
                p.i += 1;
                var members: std.ArrayList(Member) = .empty;
                p.ws();
                if (p.i < p.s.len and p.s[p.i] == '}') {
                    p.i += 1;
                    return .{ .object = &.{} };
                }
                while (true) {
                    p.ws();
                    if (p.i >= p.s.len or p.s[p.i] != '"') return error.Syntax;
                    const key = try p.string();
                    p.ws();
                    if (p.i >= p.s.len or p.s[p.i] != ':') return error.Syntax;
                    p.i += 1;
                    const v = try p.value(depth + 1);
                    try members.append(p.arena, .{ .key = key, .value = v });
                    p.ws();
                    if (p.i >= p.s.len) return error.Syntax;
                    if (p.s[p.i] == ',') {
                        p.i += 1;
                        continue;
                    }
                    if (p.s[p.i] == '}') {
                        p.i += 1;
                        return .{ .object = members.items };
                    }
                    return error.Syntax;
                }
            },
            '-', '0'...'9' => {
                const start = p.i;
                if (p.s[p.i] == '-') p.i += 1;
                const digits = p.i;
                while (p.i < p.s.len and std.ascii.isDigit(p.s[p.i])) p.i += 1;
                if (p.i == digits) return error.Syntax;
                // JSON has no leading zeros: 0 alone, or 1-9 then digits.
                if (p.s[digits] == '0' and p.i - digits > 1) return error.Syntax;
                if (p.i < p.s.len and p.s[p.i] == '.') {
                    p.i += 1;
                    const f = p.i;
                    while (p.i < p.s.len and std.ascii.isDigit(p.s[p.i])) p.i += 1;
                    if (p.i == f) return error.Syntax;
                }
                if (p.i < p.s.len and (p.s[p.i] == 'e' or p.s[p.i] == 'E')) {
                    p.i += 1;
                    if (p.i < p.s.len and (p.s[p.i] == '+' or p.s[p.i] == '-')) p.i += 1;
                    const e = p.i;
                    while (p.i < p.s.len and std.ascii.isDigit(p.s[p.i])) p.i += 1;
                    if (p.i == e) return error.Syntax;
                }
                return .{ .number = p.s[start..p.i] };
            },
            else => return error.Syntax,
        }
    }

    /// The raw text of a string; escapes are checked for shape here.
    fn string(p: *Parser) ParseError![]const u8 {
        p.i += 1;
        const start = p.i;
        while (p.i < p.s.len) {
            const c = p.s[p.i];
            if (c == '"') {
                const raw = p.s[start..p.i];
                p.i += 1;
                return raw;
            }
            if (c < 0x20) return error.Syntax;
            if (c == '\\') {
                if (p.i + 1 >= p.s.len) return error.Syntax;
                switch (p.s[p.i + 1]) {
                    '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => p.i += 2,
                    'u' => {
                        if (p.i + 6 > p.s.len) return error.Syntax;
                        if (!isHex(p.s[p.i + 2 .. p.i + 6])) return error.Syntax;
                        p.i += 6;
                    },
                    else => return error.Syntax,
                }
                continue;
            }
            p.i += 1;
        }
        return error.Syntax;
    }
};

/// Parse one JSON document; all memory comes from `arena`. Arrays and
/// objects nested more than `max_depth` (32) deep are `error.Syntax`,
/// though json.loads reads them.
pub fn parse(arena: Allocator, s: []const u8) ParseError!Value {
    var p: Parser = .{ .s = s, .arena = arena };
    const v = try p.value(0);
    p.ws();
    if (p.i != s.len) return error.Syntax;
    return v;
}

/// The errors of the decoders and `toPy`: `error.Encoding` for a string
/// or number the codec cannot represent, or `error.OutOfMemory`.
pub const DecodeError = Allocator.Error || error{Encoding};

/// Code points of a raw JSON string, surrogate pairs joined; a lone
/// surrogate is returned as itself. An escape json.loads refuses (cut off,
/// unknown, or \u without four hex digits) is an error.
fn codePoints(arena: Allocator, raw: []const u8) DecodeError![]u21 {
    var out: std.ArrayList(u21) = .empty;
    errdefer out.deinit(arena);
    var i: usize = 0;
    while (i < raw.len) {
        const c = raw[i];
        if (c != '\\') {
            const ch = text.nextChar(raw[i..]);
            const cp = ch.cp orelse return error.Encoding; // json.loads takes text
            try out.append(arena, cp);
            i += ch.len;
            continue;
        }
        if (i + 1 >= raw.len) return error.Encoding;
        const e = raw[i + 1];
        i += 2;
        const simple: ?u21 = switch (e) {
            '"' => '"',
            '\\' => '\\',
            '/' => '/',
            'b' => 0x08,
            'f' => 0x0c,
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            'u' => null,
            else => return error.Encoding,
        };
        if (simple) |s| {
            try out.append(arena, s);
            continue;
        }
        var cp: u21 = try hex4(raw, i);
        i += 4;
        if (cp >= 0xD800 and cp <= 0xDBFF and i + 6 <= raw.len and raw[i] == '\\' and raw[i + 1] == 'u') {
            const lo = try hex4(raw, i + 2);
            if (lo >= 0xDC00 and lo <= 0xDFFF) {
                cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                i += 6;
            }
        }
        try out.append(arena, cp);
    }
    return out.toOwnedSlice(arena);
}

/// Cache text: code points as UTF-8, a lone surrogate U+DC80..U+DCFF as the
/// byte it escapes; any other lone surrogate cannot be written to the
/// environment and is an error.
pub fn decodeCache(arena: Allocator, raw: []const u8) DecodeError![]u8 {
    const cps = try codePoints(arena, raw);
    defer arena.free(cps);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(arena);
    for (cps) |cp| {
        if (cp >= 0xDC80 and cp <= 0xDCFF) {
            try out.append(arena, @intCast(cp - 0xDC00));
        } else if (cp >= 0xD800 and cp <= 0xDFFF) {
            return error.Encoding;
        } else {
            var b: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &b) catch return error.Encoding;
            try out.appendSlice(arena, b[0..n]);
        }
    }
    return out.toOwnedSlice(arena);
}

/// Wire text: every code point must be at most U+00FF and is one byte.
pub fn decodeWire(arena: Allocator, raw: []const u8) DecodeError![]u8 {
    const cps = try codePoints(arena, raw);
    defer arena.free(cps);
    const out = try arena.alloc(u8, cps.len);
    errdefer arena.free(out);
    for (cps, 0..) |cp, i| {
        if (cp > 0xFF) return error.Encoding;
        out[i] = @intCast(cp);
    }
    return out;
}

fn writeEscapedCpTo(w: *std.Io.Writer, cp: u21) std.Io.Writer.Error!void {
    switch (cp) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        0x08 => try w.writeAll("\\b"),
        0x0c => try w.writeAll("\\f"),
        ' '...'!', '#'...'[', ']'...'~' => try w.writeByte(@intCast(cp)),
        else => {
            var b: [12]u8 = undefined;
            if (cp >= 0x10000) {
                const v = cp - 0x10000;
                const s = std.mem.print(&b, "\\u{x:0>4}\\u{x:0>4}", .{ 0xD800 + (v >> 10), 0xDC00 + (v & 0x3FF) }) catch unreachable;
                try w.writeAll(s);
            } else {
                const s = std.mem.print(&b, "\\u{x:0>4}", .{cp}) catch unreachable;
                try w.writeAll(s);
            }
        },
    }
}

/// A JSON string of `bytes` as the Python guard wrote cache text, written to
/// `w` without allocating.
pub fn writeCacheStringTo(w: *std.Io.Writer, bytes: []const u8) std.Io.Writer.Error!void {
    try w.writeByte('"');
    var i: usize = 0;
    while (i < bytes.len) {
        const ch = text.nextChar(bytes[i..]);
        if (ch.cp) |cp| try writeEscapedCpTo(w, cp) else try writeEscapedCpTo(w, 0xDC00 + @as(u21, bytes[i]));
        i += ch.len;
    }
    try w.writeByte('"');
}

/// A JSON string of `bytes` as the Python guard wrote cache text.
pub fn writeCacheString(out: *std.ArrayList(u8), gpa: Allocator, bytes: []const u8) Allocator.Error!void {
    var aw: std.Io.Writer.Allocating = .fromArrayList(gpa, out);
    defer out.* = aw.toArrayList();
    writeCacheStringTo(&aw.writer, bytes) catch return error.OutOfMemory;
}

/// A JSON string of `bytes` as wire text: one code point per byte.
pub fn writeWireString(out: *std.ArrayList(u8), gpa: Allocator, bytes: []const u8) Allocator.Error!void {
    var aw: std.Io.Writer.Allocating = .fromArrayList(gpa, out);
    defer out.* = aw.toArrayList();
    aw.writer.writeByte('"') catch return error.OutOfMemory;
    for (bytes) |b| writeEscapedCpTo(&aw.writer, b) catch return error.OutOfMemory;
    aw.writer.writeByte('"') catch return error.OutOfMemory;
}

test "cache strings round-trip bytes that are not UTF-8" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var out: std.ArrayList(u8) = .empty;
    try writeCacheString(&out, a, "a\"\xff\u{e9}\u{1F600}\n\x7f");
    try std.testing.expectEqualStrings("\"a\\\"\\udcff\\u00e9\\ud83d\\ude00\\n\\u007f\"", out.items);
    const v = try parse(a, out.items);
    try std.testing.expectEqualStrings("a\"\xff\u{e9}\u{1F600}\n\x7f", try decodeCache(a, v.string));
    try std.testing.expectError(error.Encoding, decodeCache(a, "\\ud800"));
    // A truncated escape is an encoding error. It must not panic, and the
    // bytes allocated before the error are freed when the caller did not
    // pass an arena.
    try std.testing.expectError(error.Encoding, decodeCache(std.testing.allocator, "a\\"));
    try std.testing.expectError(error.Encoding, decodeCache(std.testing.allocator, "\\u12"));
    const broken: Value = .{ .object = &.{.{ .key = "\\", .value = .null }} };
    try std.testing.expect(broken.get("x") == null);
}

test "wire strings are one byte per code point" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cases = [_]struct { in: []const u8, want: []const u8 }{
        .{ .in = "x\xff\xc3\xa9", .want = "\"x\\u00ff\\u00c3\\u00a9\"" },
        .{ .in = "\x00\x1fA", .want = "\"\\u0000\\u001fA\"" },
    };
    for (cases) |tc| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a);
        try writeWireString(&out, a, tc.in);
        try std.testing.expectEqualStrings(tc.want, out.items);
        const v = try parse(a, out.items);
        try std.testing.expectEqualStrings(tc.in, try decodeWire(a, v.string));
    }
    try std.testing.expectError(error.Encoding, decodeWire(a, "\\u0100"));
}

test "writeCacheStringTo matches writeCacheString over invalid, astral, and control bytes" {
    const gpa = std.testing.allocator;
    const sample = "a\"\xff\u{1F600}\n\x01";

    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    try writeCacheString(&list, gpa, sample);

    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeCacheStringTo(&w, sample);
    try std.testing.expectEqualStrings(list.items, buf[0..w.end]);
}

test "writeCacheStringTo reports WriteFailed for a 64-byte fixed writer" {
    const long = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try std.testing.expectError(error.WriteFailed, writeCacheStringTo(&w, long));
}

test "a truncated or malformed escape is an encoding error" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "abc\\", "\\u12", "\\ud83d\\ude0", "\\u+123", "\\x0041" }) |raw| {
        try std.testing.expectError(error.Encoding, decodeCache(gpa, raw));
        try std.testing.expectError(error.Encoding, decodeWire(gpa, raw));
    }
    const obj: Value = .{ .object = &.{.{ .key = "a\\", .value = .null }} };
    try std.testing.expect(obj.get("a") == null);
}

test "a later duplicate key keeps the first member's place" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // json.loads leaves the key where it first appeared and stores the
    // last value there. A key written with a \u escape is the same key.
    const plain = try toPy(a, try parse(a, "{\"b\": 1, \"a\": 2, \"b\": 3}"));
    try std.testing.expectEqualStrings("{\"b\": 3, \"a\": 2}", try dumpsCompact(a, plain, false));
    const escaped = try toPy(a, try parse(a, "{\"\\u0062\": 1, \"a\": 2, \"b\": 3}"));
    try std.testing.expectEqualStrings("{\"b\": 3, \"a\": 2}", try dumpsCompact(a, escaped, false));

    // The value the last member replaces is not decoded, and the kept
    // key stays ahead of the member that sat between the two copies.
    const dropped = try toPy(a, try parse(a, "{\"k\": \"\\ud800\", \"m\": 1, \"k\": \"kept\"}"));
    try std.testing.expectEqualStrings("{\"k\": \"kept\", \"m\": 1}", try dumpsCompact(a, dropped, false));
}

test "an earlier duplicate that cannot decode is dropped" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // json.loads keeps the last value of a duplicate key, so the
    // earlier member the last one replaces is never part of the result
    // and cannot fail the document
    const v = try parse(a, "{\"k\": \"\\ud800\", \"k\": \"kept\"}");
    const py = try toPy(a, v);
    try std.testing.expectEqual(@as(usize, 1), py.dict.len);
    try std.testing.expectEqualStrings("k", py.dict[0].key);
    try std.testing.expectEqualStrings("kept", py.dict[0].value.str);
}

test "a raw byte in a dropped duplicate still refuses the document" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // the strict consumers decode the whole text before json.loads, so
    // the raw byte refuses the document even in the member the
    // duplicates rule drops
    const v = try parse(a, "{\"k\": \"kept\", \"d\": \"a\x80b\", \"d\": \"kept\"}");
    try std.testing.expectError(error.Encoding, toPy(a, v));

    // a lone surrogate escape in a dropped member stays dropped, as
    // json.loads keeps the last value and never carries it
    const v2 = try parse(a, "{\"k\": \"kept\", \"d\": \"\\ud800\", \"d\": \"kept\"}");
    const py2 = try toPy(a, v2);
    try std.testing.expectEqual(@as(usize, 2), py2.dict.len);

    // a raw byte in the key of an object nested in a dropped member
    // refuses the same way
    const v3 = try parse(a, "{\"d\": {\"a\x80\": 1}, \"d\": 1}");
    try std.testing.expectError(error.Encoding, toPy(a, v3));
}

test "parse objects, duplicates and nesting" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const v = try parse(a, " {\"v\": 1, \"k\": [true, null, -1.5e3], \"v\": 2} ");
    try std.testing.expectEqualStrings("2", v.get("v").?.number);
    try std.testing.expectEqual(@as(usize, 3), v.get("k").?.array.len);
    try std.testing.expectError(error.Syntax, parse(a, "{\"a\":1,}"));
    try std.testing.expectError(error.Syntax, parse(a, "{\"v\":01}"));
    try std.testing.expectError(error.Syntax, parse(a, "\"\\u+123\""));
    const e = try parse(a, "{\"\\u006bind\": \"x\"}");
    try std.testing.expect(e.get("kind") != null);
    try std.testing.expectError(error.Syntax, parse(a, "[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]"));
}

test "Value.get matches escaped UTF-8, surrogate pairs, and cache-escaped keys" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const v1 = try parse(a, "{\"\\u00e9\": 1, \"caf\\u00e9\": 2}");
    try std.testing.expectEqualStrings("1", v1.get("é").?.number);
    try std.testing.expectEqualStrings("2", v1.get("café").?.number);

    const v2 = try parse(a, "{\"\\uD83D\\uDE00\": 42}");
    try std.testing.expectEqualStrings("42", v2.get("😀").?.number);

    const v3 = try parse(a, "{\"café\": \"raw\"}");
    try std.testing.expectEqualStrings("raw", v3.get("café").?.string);

    const v4 = try parse(a, "{\"\\udce9\": \"byte\"}");
    try std.testing.expectEqualStrings("byte", v4.get("\xe9").?.string);
}

/// `inner` inside `n` arrays, or objects when `open` opens one.
fn nested(a: Allocator, n: usize, open: []const u8, inner: []const u8, close: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..n) |_| try out.appendSlice(a, open);
    try out.appendSlice(a, inner);
    for (0..n) |_| try out.appendSlice(a, close);
    return out.items;
}

test "arrays and objects nest at most 32 deep" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    _ = try parse(a, try nested(a, 32, "[", "1", "]"));
    _ = try parse(a, try nested(a, 31, "[", "[]", "]"));
    _ = try parse(a, try nested(a, 31, "{\"k\":", "{}", "}"));
    try std.testing.expectError(error.Syntax, parse(a, try nested(a, 33, "[", "1", "]")));
    try std.testing.expectError(error.Syntax, parse(a, try nested(a, 32, "[", "[]", "]")));
    try std.testing.expectError(error.Syntax, parse(a, try nested(a, 32, "{\"k\":", "{}", "}")));
}

// ---- Python values and json.dumps -----------------------------------------

/// A value as a Python program built it for json.dumps. Strings are byte
/// strings meant as Python text (surrogateescape for invalid bytes).
pub const Py = union(enum) {
    null,
    bool: bool,
    int: i64,
    float: f64,
    str: []const u8,
    list: []const Py,
    dict: []const Entry,

    /// One key and its value in a `Py.dict`. `dumps` writes them in this
    /// order unless it sorts the keys.
    pub const Entry = struct { key: []const u8, value: Py };

    /// `v` as a Python string.
    pub fn s(v: []const u8) Py {
        return .{ .str = v };
    }

    /// `v` as a Python string, or `null` (Python's None) when `v` is null.
    pub fn opt(v: ?[]const u8) Py {
        return if (v) |x| .{ .str = x } else .null;
    }
};

/// The raw bytes of a dropped member's value must still be valid
/// UTF-8, as the consumers decode the whole document strictly before
/// json.loads; escapes are ASCII and stay fine, so only a raw byte
/// that is not UTF-8 refuses here.
fn validateRawStrings(v: Value) error{Encoding}!void {
    switch (v) {
        .string => |raw| {
            var i: usize = 0;
            while (i < raw.len) {
                const ch = text.nextChar(raw[i..]);
                if (ch.cp == null) return error.Encoding;
                i += ch.len;
            }
        },
        .array => |items| for (items) |it| try validateRawStrings(it),
        .object => |members| for (members) |mem| {
            try validateRawStrings(.{ .string = mem.key });
            try validateRawStrings(mem.value);
        },
        else => {},
    }
}

/// A number as json.loads reads it: an int when the text has no fraction or
/// exponent, a float otherwise. An int that does not fit an i64, which
/// Python keeps exact, cannot be represented and is an error, not a
/// rounded float.
fn pyNumber(n: []const u8) error{Encoding}!Py {
    if (std.mem.findAny(u8, n, ".eE") != null) {
        return .{ .float = std.fmt.parseFloat(f64, n) catch return error.Encoding };
    }
    return .{ .int = std.fmt.parseInt(i64, n, 10) catch return error.Encoding };
}

/// The parsed document as Python values, strings decoded as cache text; an
/// integer past i64 is `error.Encoding`.
pub fn toPy(arena: Allocator, v: Value) DecodeError!Py {
    return switch (v) {
        .null => .null,
        .bool => |b| .{ .bool = b },
        .number => |n| try pyNumber(n),
        .string => |raw| .{ .str = try decodeCache(arena, raw) },
        .array => |items| blk: {
            const out = try arena.alloc(Py, items.len);
            for (items, 0..) |it, i| out[i] = try toPy(arena, it);
            break :blk .{ .list = out };
        },
        .object => |members| blk: {
            // A later duplicate key replaces the earlier one in its
            // place, as json.loads keeps the last value at the first
            // key's index. Keys match once escapes are decoded, so
            // "\u0062" is "b". The earlier member is never decoded, so
            // a value the document drops cannot fail it.
            const keys = try arena.alloc([]const u8, members.len);
            for (members, 0..) |mem, i| keys[i] = try decodeCache(arena, mem.key);

            var last_of: std.StringHashMapUnmanaged(usize) = .empty;
            for (0..members.len) |i| try last_of.put(arena, keys[i], i);

            var slot_of: std.StringHashMapUnmanaged(usize) = .empty;
            var entries: std.ArrayList(Py.Entry) = .empty;
            for (members, 0..) |mem, i| {
                const last = last_of.get(keys[i]).?;
                if (slot_of.get(keys[i])) |slot| {
                    if (i == last) {
                        entries.items[slot].value = try toPy(arena, mem.value);
                    } else {
                        // The strict consumers decode the whole text before
                        // json.loads, so a raw byte that is not UTF-8
                        // refuses the document even here; escapes stay
                        // fine, the value is only dropped, not carried.
                        try validateRawStrings(mem.value);
                    }
                } else {
                    const slot = entries.items.len;
                    try slot_of.put(arena, keys[i], slot);
                    if (i == last) {
                        try entries.append(arena, .{ .key = keys[i], .value = try toPy(arena, mem.value) });
                    } else {
                        try validateRawStrings(mem.value);
                        try entries.append(arena, .{ .key = keys[i], .value = .null });
                    }
                }
            }
            break :blk .{ .dict = entries.items };
        },
    };
}

fn lessKey(_: void, a: Py.Entry, b: Py.Entry) bool {
    return pyTextLess(a.key, b.key);
}

/// Python str ordering: by code point; an invalid byte is U+DC80..U+DCFF.
pub fn pyTextLess(a: []const u8, b: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        const ca = text.nextChar(a[i..]);
        const cb = text.nextChar(b[j..]);
        const pa: u21 = ca.cp orelse 0xDC00 + @as(u21, a[i]);
        const pb: u21 = cb.cp orelse 0xDC00 + @as(u21, b[j]);
        if (pa != pb) return pa < pb;
        i += ca.len;
        j += cb.len;
    }
    return a.len - i < b.len - j and i >= a.len;
}

/// repr(float): the shortest digits that round-trip; positional when the
/// decimal exponent is in [-4, 16), else d.ddde+XX with at least two
/// exponent digits.
fn writeFloat(out: *std.ArrayList(u8), gpa: Allocator, f: f64) Allocator.Error!void {
    if (std.math.isNan(f)) return out.appendSlice(gpa, "NaN");
    if (std.math.isInf(f)) return out.appendSlice(gpa, if (f > 0) "Infinity" else "-Infinity");
    var buf: [64]u8 = undefined;
    const sci = std.mem.print(&buf, "{e}", .{f}) catch unreachable;
    // sci is [-]D[.DDD]e[-]X
    const e_at = std.mem.findScalar(u8, sci, 'e').?;
    const exp = std.fmt.parseInt(i32, sci[e_at + 1 ..], 10) catch 0;
    const neg = sci[0] == '-';
    const mant = sci[@intFromBool(neg)..e_at];
    var digits: [32]u8 = undefined;
    var nd: usize = 0;
    for (mant) |c| if (c != '.') {
        digits[nd] = c;
        nd += 1;
    };
    if (neg) try out.append(gpa, '-');
    if (exp >= -4 and exp < 16) {
        if (exp < 0) {
            try out.appendSlice(gpa, "0.");
            try out.appendNTimes(gpa, '0', @intCast(-exp - 1));
            try out.appendSlice(gpa, digits[0..nd]);
        } else {
            const int_len: usize = @intCast(exp + 1);
            if (nd <= int_len) {
                try out.appendSlice(gpa, digits[0..nd]);
                try out.appendNTimes(gpa, '0', int_len - nd);
                try out.appendSlice(gpa, ".0");
            } else {
                try out.appendSlice(gpa, digits[0..int_len]);
                try out.append(gpa, '.');
                try out.appendSlice(gpa, digits[int_len..nd]);
            }
        }
    } else {
        try out.append(gpa, digits[0]);
        if (nd > 1) {
            try out.append(gpa, '.');
            try out.appendSlice(gpa, digits[1..nd]);
        }
        var eb: [8]u8 = undefined;
        const es = std.mem.print(&eb, "e{c}{d:0>2}", .{ @as(u8, if (exp < 0) '-' else '+'), @abs(exp) }) catch unreachable;
        try out.appendSlice(gpa, es);
    }
}

test "writeFloat is Python's repr" {
    const cases = [_]struct { f: f64, s: []const u8 }{
        .{ .f = 2.0, .s = "2.0" },
        .{ .f = 0.5, .s = "0.5" },
        .{ .f = 1794549600.123456, .s = "1794549600.123456" },
        .{ .f = 1e16, .s = "1e+16" },
        .{ .f = 1.5e-5, .s = "1.5e-05" },
        .{ .f = 0.0001, .s = "0.0001" },
        .{ .f = 123456789012345.6, .s = "123456789012345.6" },
        .{ .f = -0.25, .s = "-0.25" },
        .{ .f = 1e100, .s = "1e+100" },
    };
    for (cases) |c| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(std.testing.allocator);
        try writeFloat(&out, std.testing.allocator, c.f);
        try std.testing.expectEqualStrings(c.s, out.items);
    }
}

fn dumpsInner(out: *std.ArrayList(u8), gpa: Allocator, v: Py, indent: usize, level: usize, sort: bool) Allocator.Error!void {
    switch (v) {
        .null => try out.appendSlice(gpa, "null"),
        .bool => |b| try out.appendSlice(gpa, if (b) "true" else "false"),
        .int => |i| {
            var buf: [24]u8 = undefined;
            try out.appendSlice(gpa, std.mem.print(&buf, "{d}", .{i}) catch unreachable);
        },
        .float => |f| try writeFloat(out, gpa, f),
        .str => |s| try writeCacheString(out, gpa, s),
        .list => |items| {
            if (items.len == 0) return out.appendSlice(gpa, "[]");
            try out.append(gpa, '[');
            for (items, 0..) |it, i| {
                if (i > 0) try out.append(gpa, ',');
                try newline(out, gpa, indent, level + 1);
                try dumpsInner(out, gpa, it, indent, level + 1, sort);
            }
            try newline(out, gpa, indent, level);
            try out.append(gpa, ']');
        },
        .dict => |entries| {
            if (entries.len == 0) return out.appendSlice(gpa, "{}");
            const sorted = try gpa.dupe(Py.Entry, entries);
            defer gpa.free(sorted);
            if (sort) std.mem.sort(Py.Entry, sorted, {}, lessKey);
            try out.append(gpa, '{');
            for (sorted, 0..) |e, i| {
                if (i > 0) try out.append(gpa, ',');
                try newline(out, gpa, indent, level + 1);
                try writeCacheString(out, gpa, e.key);
                try out.appendSlice(gpa, ": ");
                try dumpsInner(out, gpa, e.value, indent, level + 1, sort);
            }
            try newline(out, gpa, indent, level);
            try out.append(gpa, '}');
        },
    }
}

fn newline(out: *std.ArrayList(u8), gpa: Allocator, indent: usize, level: usize) Allocator.Error!void {
    try out.append(gpa, '\n');
    try out.appendNTimes(gpa, ' ', indent * level);
}

/// json.dumps(v, indent=indent, sort_keys=sort), ensure_ascii as Python's
/// default.
pub fn dumps(gpa: Allocator, v: Py, indent: usize, sort: bool) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try dumpsInner(&out, gpa, v, indent, 0, sort);
    return out.toOwnedSlice(gpa);
}

fn dumpsCompactInner(out: *std.ArrayList(u8), gpa: Allocator, v: Py, sort: bool) Allocator.Error!void {
    switch (v) {
        .null => try out.appendSlice(gpa, "null"),
        .bool => |b| try out.appendSlice(gpa, if (b) "true" else "false"),
        .int => |i| {
            var buf: [24]u8 = undefined;
            try out.appendSlice(gpa, std.mem.print(&buf, "{d}", .{i}) catch unreachable);
        },
        .float => |f| try writeFloat(out, gpa, f),
        .str => |s| try writeCacheString(out, gpa, s),
        .list => |items| {
            try out.append(gpa, '[');
            for (items, 0..) |it, i| {
                if (i > 0) try out.appendSlice(gpa, ", ");
                try dumpsCompactInner(out, gpa, it, sort);
            }
            try out.append(gpa, ']');
        },
        .dict => |entries| {
            if (entries.len == 0) return out.appendSlice(gpa, "{}");
            const sorted = try gpa.dupe(Py.Entry, entries);
            defer gpa.free(sorted);
            if (sort) std.mem.sort(Py.Entry, sorted, {}, lessKey);
            try out.append(gpa, '{');
            for (sorted, 0..) |e, i| {
                if (i > 0) try out.appendSlice(gpa, ", ");
                try writeCacheString(out, gpa, e.key);
                try out.appendSlice(gpa, ": ");
                try dumpsCompactInner(out, gpa, e.value, sort);
            }
            try out.append(gpa, '}');
        },
    }
}

/// json.dumps(v, sort_keys=sort) with the separators of the default call,
/// one line and no indent, ensure_ascii as Python's default. The compact
/// form the tools print for the --json lines.
pub fn dumpsCompact(gpa: Allocator, v: Py, sort: bool) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try dumpsCompactInner(&out, gpa, v, sort);
    return out.toOwnedSlice(gpa);
}

test "dumpsCompact matches json.dumps with the default separators" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const v: Py = .{ .dict = &.{
        .{ .key = "b", .value = .{ .list = &.{ .{ .int = 1 }, .null, .{ .bool = true } } } },
        .{ .key = "a", .value = .{ .str = "\u{e9}\xff" } },
        .{ .key = "c", .value = .{ .dict = &.{} } },
        .{ .key = "d", .value = .{ .list = &.{} } },
        .{ .key = "e", .value = .{ .float = 2.0 } },
        .{ .key = "f", .value = .{ .str = "" } },
    } };
    const s = try dumpsCompact(a, v, true);
    try std.testing.expectEqualStrings(
        "{\"a\": \"\\u00e9\\udcff\", \"b\": [1, null, true], \"c\": {}, \"d\": [], \"e\": 2.0, \"f\": \"\"}",
        s,
    );
    const bare = try dumpsCompact(a, .{ .list = &.{} }, false);
    try std.testing.expectEqualStrings("[]", bare);
    const wrapped = try dumpsCompact(a, .{ .list = &.{.{ .dict = &.{.{ .key = "k", .value = .{ .str = "v" } }} }} }, false);
    try std.testing.expectEqualStrings("[{\"k\": \"v\"}]", wrapped);
}

test "dumps matches json.dumps(indent=2, sort_keys=True)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const v: Py = .{ .dict = &.{
        .{ .key = "b", .value = .{ .list = &.{ .{ .int = 1 }, .null, .{ .bool = true } } } },
        .{ .key = "a", .value = .{ .str = "\u{e9}\xff" } },
        .{ .key = "c", .value = .{ .dict = &.{} } },
        .{ .key = "d", .value = .{ .list = &.{} } },
        .{ .key = "e", .value = .{ .float = 2.0 } },
    } };
    const s = try dumps(a, v, 2, true);
    try std.testing.expectEqualStrings(
        "{\n  \"a\": \"\\u00e9\\udcff\",\n  \"b\": [\n    1,\n    null,\n    true\n  ],\n  \"c\": {},\n  \"d\": [],\n  \"e\": 2.0\n}",
        s,
    );
    const parsed = try toPy(a, try parse(a, s));
    try std.testing.expectEqualStrings(s, try dumps(a, parsed, 2, true));
}

test "an integer past i64 is an error, not a rounded float" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectError(error.Encoding, toPy(a, try parse(a, "18446744073709551616")));
    try std.testing.expectError(error.Encoding, toPy(a, try parse(a, "[-9223372036854775809]")));
    try std.testing.expectEqual(Py{ .int = std.math.minInt(i64) }, try toPy(a, try parse(a, "-9223372036854775808")));
    try std.testing.expectEqual(Py{ .float = 1e19 }, try toPy(a, try parse(a, "1e19")));
    try std.testing.expectEqual(Py{ .float = 3.0 }, try toPy(a, try parse(a, "3.0")));
}

test "fuzz json parse" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [512]u8 = undefined;
            const n = smith.slice(&buf);
            var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena_state.deinit();
            const parsed = parse(arena_state.allocator(), buf[0..n]) catch return;
            _ = toPy(arena_state.allocator(), parsed) catch {};
        }
    }.run, .{});
}
