//! Pure-Zig TOML 1.0 parser (RFC 8259 / TOML v1.0.0) with line/column
//! diagnostics, arena-allocated AST, and Python `tomllib` parity.
const std = @import("std");

const Allocator = std.mem.Allocator;

/// Maximum nesting depth. Header and dotted tables are capped at
/// `max_depth`. Nested arrays and inline tables share a separate cap of
/// `max_depth`.
pub const max_depth: usize = 64;

/// Parse errors returned by `parse`.
pub const Error = Allocator.Error || error{Syntax};

/// Optional human-readable location and message for a syntax error.
pub const Diagnostic = struct {
    line: usize = 1,
    col: usize = 1,
    msg: []const u8 = "",
};

/// TOML 1.0 local date (`YYYY-MM-DD`).
pub const Date = struct {
    year: u16,
    month: u8,
    day: u8,
};

/// TOML 1.0 local time (`HH:MM:SS[.fffffffff]`).
pub const Time = struct {
    hour: u8,
    minute: u8,
    second: u8,
    nanosecond: u32 = 0,
};

/// TOML 1.0 local date-time (`YYYY-MM-DDTHH:MM:SS[.fffffffff]`).
pub const DateTime = struct {
    date: Date,
    time: Time,
};

/// TOML 1.0 offset date-time (`YYYY-MM-DDTHH:MM:SS[.fffffffff](Z|±HH:MM)`).
pub const OffsetDateTime = struct {
    date: Date,
    time: Time,
    /// Offset from UTC in minutes (`-1439..=1439`), `0` for `Z` / `+00:00`.
    offset_minutes: i16,
};

/// One TOML value. All slices are owned by the arena passed to `parse`.
pub const Value = union(enum) {
    string: []const u8,
    integer: i64,
    float: f64,
    boolean: bool,
    offset_datetime: OffsetDateTime,
    local_datetime: DateTime,
    local_date: Date,
    local_time: Time,
    array: []const Value,
    table: Table,

    pub fn asString(self: Value) ?[]const u8 {
        return switch (self) {
            .string => |s| s,
            else => null,
        };
    }

    pub fn asInt(self: Value) ?i64 {
        return switch (self) {
            .integer => |n| n,
            else => null,
        };
    }

    pub fn asFloat(self: Value) ?f64 {
        return switch (self) {
            .float => |f| f,
            else => null,
        };
    }

    pub fn asBool(self: Value) ?bool {
        return switch (self) {
            .boolean => |b| b,
            else => null,
        };
    }

    pub fn asArray(self: Value) ?[]const Value {
        return switch (self) {
            .array => |a| a,
            else => null,
        };
    }

    pub fn asTable(self: Value) ?Table {
        return switch (self) {
            .table => |t| t,
            else => null,
        };
    }
};

/// One key/value entry inside a TOML table.
pub const Entry = struct {
    key: []const u8,
    value: Value,
};

/// An ordered TOML table (preserves key insertion order).
pub const Table = struct {
    entries: []const Entry = &.{},

    pub fn get(self: Table, key: []const u8) ?Value {
        for (self.entries) |e| {
            if (std.mem.eql(u8, e.key, key)) return e.value;
        }
        return null;
    }

    pub fn getTable(self: Table, key: []const u8) ?Table {
        const v = self.get(key) orelse return null;
        return v.asTable();
    }

    pub fn getString(self: Table, key: []const u8) ?[]const u8 {
        const v = self.get(key) orelse return null;
        return v.asString();
    }

    pub fn getInt(self: Table, key: []const u8) ?i64 {
        const v = self.get(key) orelse return null;
        return v.asInt();
    }

    pub fn getFloat(self: Table, key: []const u8) ?f64 {
        const v = self.get(key) orelse return null;
        return v.asFloat();
    }

    pub fn getBool(self: Table, key: []const u8) ?bool {
        const v = self.get(key) orelse return null;
        return v.asBool();
    }

    pub fn getArray(self: Table, key: []const u8) ?[]const Value {
        const v = self.get(key) orelse return null;
        return v.asArray();
    }
};

/// Parse one TOML 1.0 document into a root `Table`. All returned memory is
/// allocated from `arena`. When `diag` is non-null and `error.Syntax` is
/// returned, `diag.*` holds the 1-based line/column and error description.
pub fn parse(arena: Allocator, input: []const u8, diag: ?*Diagnostic) Error!Table {
    if (!std.unicode.utf8ValidateSlice(input)) {
        if (diag) |d| d.* = .{ .line = 1, .col = 1, .msg = "invalid UTF-8" };
        return error.Syntax;
    }

    var p = Parser{
        .arena = arena,
        .src = input,
        .diag = diag,
    };
    const root = try p.newNode(.explicit, 0);
    try p.parseDocument(root);
    return p.materializeTable(root, 0, 0);
}

// ---- Internal mutable builder AST -----------------------------------------

const TableKind = enum {
    /// Implicit super-table created by `[a.b]`; `[a]` may still open it once.
    implicit,
    /// Explicitly opened via `[a]` or `[[a]]`.
    explicit,
    /// Created implicitly via dotted key `a.b = 1`; `[a]` may NOT reopen it,
    /// and a later sibling dotted key inside the SAME table header may add to it,
    /// while a different table header cannot.
    dotted,
    /// Inline table `{ ... }`: sealed immediately when closed, immutable.
    inline_sealed,
};

const MutNode = union(enum) {
    scalar: Value,
    static_array: std.ArrayList(*MutNode),
    table_array: std.ArrayList(*MutTable),
    table: *MutTable,
};

const MutEntry = struct {
    key: []const u8,
    node: *MutNode,
};

const MutTable = struct {
    kind: TableKind,
    entries: std.ArrayList(MutEntry) = .empty,
    /// Tables opened via dotted keys within this header (sealed when header changes).
    dotted_sealed: bool = false,
    /// Depth from the root table. `0` is the root; children stop at `max_depth`.
    depth: usize = 0,

    fn find(self: *MutTable, key: []const u8) ?*MutNode {
        for (self.entries.items) |e| {
            if (std.mem.eql(u8, e.key, key)) return e.node;
        }
        return null;
    }
};

const Parser = struct {
    arena: Allocator,
    src: []const u8,
    pos: usize = 0,
    line: usize = 1,
    col: usize = 1,
    diag: ?*Diagnostic,
    /// Dotted tables created under the current `[table]` header; sealed once
    /// a new header starts.
    open_dotted: std.ArrayList(*MutTable) = .empty,

    fn fail(self: *Parser, msg: []const u8) Error {
        if (self.diag) |d| {
            d.* = .{ .line = self.line, .col = self.col, .msg = msg };
        }
        return error.Syntax;
    }

    fn newNode(self: *Parser, kind: TableKind, depth: usize) Error!*MutTable {
        if (depth > max_depth) return self.fail("nesting depth limit exceeded");
        const t = try self.arena.create(MutTable);
        t.* = .{ .kind = kind, .depth = depth };
        return t;
    }

    fn wrapTable(self: *Parser, t: *MutTable) Allocator.Error!*MutNode {
        const n = try self.arena.create(MutNode);
        n.* = .{ .table = t };
        return n;
    }

    fn wrapScalar(self: *Parser, v: Value) Allocator.Error!*MutNode {
        const n = try self.arena.create(MutNode);
        n.* = .{ .scalar = v };
        return n;
    }

    fn eof(self: *const Parser) bool {
        return self.pos >= self.src.len;
    }

    fn peek(self: *const Parser) ?u8 {
        if (self.pos >= self.src.len) return null;
        return self.src[self.pos];
    }

    fn peekAt(self: *const Parser, offset: usize) ?u8 {
        if (self.pos + offset >= self.src.len) return null;
        return self.src[self.pos + offset];
    }

    fn advanceByte(self: *Parser) u8 {
        const c = self.src[self.pos];
        self.pos += 1;
        if (c == '\n') {
            self.line += 1;
            self.col = 1;
        } else {
            self.col += 1;
        }
        return c;
    }

    fn skipWs(self: *Parser) void {
        while (self.peek()) |c| {
            if (c == ' ' or c == '\t') {
                _ = self.advanceByte();
            } else break;
        }
    }

    fn skipComment(self: *Parser) Error!void {
        if (self.peek() != '#') return;
        _ = self.advanceByte();
        while (self.peek()) |c| {
            if (c == '\n') break;
            if (c == '\r') {
                if (self.peekAt(1) == '\n') break;
                return self.fail("bare carriage return in comment");
            }
            if ((c <= 0x08) or (c >= 0x0A and c <= 0x1F) or c == 0x7F) {
                return self.fail("invalid control character in comment");
            }
            _ = self.advanceByte();
        }
    }

    fn skipNewline(self: *Parser) Error!bool {
        if (self.peek() == '\n') {
            _ = self.advanceByte();
            return true;
        }
        if (self.peek() == '\r') {
            if (self.peekAt(1) == '\n') {
                _ = self.advanceByte();
                _ = self.advanceByte();
                return true;
            }
            return self.fail("bare carriage return");
        }
        return false;
    }

    fn skipWsAndNewlines(self: *Parser) Error!void {
        while (true) {
            self.skipWs();
            if (self.peek() == '#') {
                try self.skipComment();
                continue;
            }
            if (try self.skipNewline()) continue;
            break;
        }
    }

    fn expectLineEnd(self: *Parser) Error!void {
        self.skipWs();
        if (self.peek() == '#') try self.skipComment();
        if (self.eof()) return;
        if (try self.skipNewline()) return;
        return self.fail("expected newline or end of input");
    }

    fn sealOpenDotted(self: *Parser) void {
        for (self.open_dotted.items) |t| {
            t.dotted_sealed = true;
        }
        self.open_dotted.clearRetainingCapacity();
    }

    fn parseDocument(self: *Parser, root: *MutTable) Error!void {
        var current = root;
        while (true) {
            try self.skipWsAndNewlines();
            if (self.eof()) break;

            if (self.peek() == '[') {
                self.sealOpenDotted();
                if (self.peekAt(1) == '[') {
                    _ = self.advanceByte();
                    _ = self.advanceByte();
                    self.skipWs();
                    const path = try self.parseDottedKey();
                    self.skipWs();
                    if (self.peek() != ']' or self.peekAt(1) != ']') {
                        return self.fail("expected `]]` to close array table header");
                    }
                    _ = self.advanceByte();
                    _ = self.advanceByte();
                    try self.expectLineEnd();
                    current = try self.openArrayTable(root, path);
                } else {
                    _ = self.advanceByte();
                    self.skipWs();
                    const path = try self.parseDottedKey();
                    self.skipWs();
                    if (self.peek() != ']') {
                        return self.fail("expected `]` to close table header");
                    }
                    _ = self.advanceByte();
                    try self.expectLineEnd();
                    current = try self.openStdTable(root, path);
                }
            } else {
                try self.parseKeyValue(current, 0);
                try self.expectLineEnd();
            }
        }
    }

    fn openStdTable(self: *Parser, root: *MutTable, path: []const []const u8) Error!*MutTable {
        if (path.len > max_depth) return self.fail("nesting depth limit exceeded");
        var cur = root;
        for (path[0 .. path.len - 1]) |seg| {
            if (cur.find(seg)) |existing| {
                switch (existing.*) {
                    .table => |t| {
                        if (t.kind == .inline_sealed) return self.fail("cannot extend inline table");
                        cur = t;
                    },
                    .table_array => |arr| {
                        cur = arr.items[arr.items.len - 1];
                    },
                    else => return self.fail("cannot redefine key as table"),
                }
            } else {
                const sub = try self.newNode(.implicit, cur.depth + 1);
                try cur.entries.append(self.arena, .{ .key = seg, .node = try self.wrapTable(sub) });
                cur = sub;
            }
        }

        const last = path[path.len - 1];
        if (cur.find(last)) |existing| {
            switch (existing.*) {
                .table => |t| {
                    if (t.kind != .implicit) return self.fail("duplicate table definition");
                    t.kind = .explicit;
                    return t;
                },
                else => return self.fail("duplicate key or table"),
            }
        }
        const leaf = try self.newNode(.explicit, cur.depth + 1);
        try cur.entries.append(self.arena, .{ .key = last, .node = try self.wrapTable(leaf) });
        return leaf;
    }

    fn openArrayTable(self: *Parser, root: *MutTable, path: []const []const u8) Error!*MutTable {
        if (path.len > max_depth) return self.fail("nesting depth limit exceeded");
        var cur = root;
        for (path[0 .. path.len - 1]) |seg| {
            if (cur.find(seg)) |existing| {
                switch (existing.*) {
                    .table => |t| {
                        if (t.kind == .inline_sealed) return self.fail("cannot extend inline table");
                        cur = t;
                    },
                    .table_array => |arr| {
                        cur = arr.items[arr.items.len - 1];
                    },
                    else => return self.fail("cannot traverse non-table in array table header"),
                }
            } else {
                const sub = try self.newNode(.implicit, cur.depth + 1);
                try cur.entries.append(self.arena, .{ .key = seg, .node = try self.wrapTable(sub) });
                cur = sub;
            }
        }

        const last = path[path.len - 1];
        const elem = try self.newNode(.explicit, cur.depth + 1);
        if (cur.find(last)) |existing| {
            switch (existing.*) {
                .table_array => |*arr| {
                    try arr.append(self.arena, elem);
                    return elem;
                },
                else => return self.fail("cannot redefine key or static array as array of tables"),
            }
        }
        const node = try self.arena.create(MutNode);
        node.* = .{ .table_array = .empty };
        try node.table_array.append(self.arena, elem);
        try cur.entries.append(self.arena, .{ .key = last, .node = node });
        return elem;
    }

    fn parseKeyValue(self: *Parser, target: *MutTable, depth: usize) Error!void {
        const path = try self.parseDottedKey();
        self.skipWs();
        if (self.peek() != '=') return self.fail("expected `=` after key");
        _ = self.advanceByte();
        self.skipWs();
        const prefix = path.len - 1;
        // A huge `prefix` must not underflow `max_depth - prefix`.
        if (prefix > max_depth or target.depth > max_depth - prefix) {
            return self.fail("nesting depth limit exceeded");
        }
        const val = try self.parseValue(depth, target.depth + prefix);

        var cur = target;
        for (path[0 .. path.len - 1]) |seg| {
            if (cur.find(seg)) |existing| {
                switch (existing.*) {
                    .table => |t| {
                        if (t.kind == .inline_sealed) return self.fail("cannot extend inline table");
                        if (t.kind == .explicit) return self.fail("cannot extend explicit table via dotted key");
                        if (t.kind == .dotted and t.dotted_sealed) return self.fail("cannot reopen dotted table from another header");
                        cur = t;
                    },
                    else => return self.fail("cannot use non-table as dotted key prefix"),
                }
            } else {
                const sub = try self.newNode(.dotted, cur.depth + 1);
                try self.open_dotted.append(self.arena, sub);
                try cur.entries.append(self.arena, .{ .key = seg, .node = try self.wrapTable(sub) });
                cur = sub;
            }
        }
        const leaf = path[path.len - 1];
        if (cur.find(leaf) != null) return self.fail("duplicate key");
        try cur.entries.append(self.arena, .{ .key = leaf, .node = val });
    }

    fn parseDottedKey(self: *Parser) Error![]const []const u8 {
        var parts: std.ArrayList([]const u8) = .empty;
        while (true) {
            try parts.append(self.arena, try self.parseSimpleKey());
            self.skipWs();
            if (self.peek() == '.') {
                _ = self.advanceByte();
                self.skipWs();
                continue;
            }
            break;
        }
        return parts.items;
    }

    fn parseSimpleKey(self: *Parser) Error![]const u8 {
        const c = self.peek() orelse return self.fail("expected key");
        if (c == '"') {
            if (self.peekAt(1) == '"' and self.peekAt(2) == '"') {
                return self.fail("multiline strings are not allowed as keys");
            }
            return self.parseBasicString();
        }
        if (c == '\'') {
            if (self.peekAt(1) == '\'' and self.peekAt(2) == '\'') {
                return self.fail("multiline literal strings are not allowed as keys");
            }
            return self.parseLiteralString();
        }
        const start = self.pos;
        while (self.peek()) |ch| {
            if (std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-') {
                _ = self.advanceByte();
            } else break;
        }
        if (self.pos == start) return self.fail("expected key");
        return try self.arena.dupe(u8, self.src[start..self.pos]);
    }

    fn parseValue(self: *Parser, depth: usize, parent_depth: usize) Error!*MutNode {
        const c = self.peek() orelse return self.fail("expected value");
        switch (c) {
            '"' => {
                if (self.peekAt(1) == '"' and self.peekAt(2) == '"') {
                    return self.wrapScalar(.{ .string = try self.parseMultilineBasicString() });
                }
                return self.wrapScalar(.{ .string = try self.parseBasicString() });
            },
            '\'' => {
                if (self.peekAt(1) == '\'' and self.peekAt(2) == '\'') {
                    return self.wrapScalar(.{ .string = try self.parseMultilineLiteralString() });
                }
                return self.wrapScalar(.{ .string = try self.parseLiteralString() });
            },
            '[' => return self.parseArray(depth, parent_depth),
            '{' => return self.parseInlineTable(depth, parent_depth),
            't' => {
                if (self.matchKeyword("true")) return self.wrapScalar(.{ .boolean = true });
                return self.fail("invalid value");
            },
            'f' => {
                if (self.matchKeyword("false")) return self.wrapScalar(.{ .boolean = false });
                return self.fail("invalid value");
            },
            else => return self.wrapScalar(try self.parseNumberOrDateTime()),
        }
    }

    fn matchKeyword(self: *Parser, kw: []const u8) bool {
        if (!std.mem.startsWith(u8, self.src[self.pos..], kw)) return false;
        const after = self.pos + kw.len;
        if (after < self.src.len) {
            const next = self.src[after];
            if (std.ascii.isAlphanumeric(next) or next == '_' or next == '-') return false;
        }
        for (0..kw.len) |_| _ = self.advanceByte();
        return true;
    }

    fn parseArray(self: *Parser, depth: usize, parent_depth: usize) Error!*MutNode {
        if (depth >= max_depth) return self.fail("nesting depth limit exceeded");
        _ = self.advanceByte(); // '['
        const node = try self.arena.create(MutNode);
        node.* = .{ .static_array = .empty };

        while (true) {
            try self.skipWsAndNewlines();
            if (self.peek() == ']') {
                _ = self.advanceByte();
                return node;
            }
            const elem = try self.parseValue(depth + 1, parent_depth);
            try node.static_array.append(self.arena, elem);
            try self.skipWsAndNewlines();
            if (self.peek() == ',') {
                _ = self.advanceByte();
                continue;
            }
            if (self.peek() == ']') {
                _ = self.advanceByte();
                return node;
            }
            return self.fail("expected `,` or `]` in array");
        }
    }

    fn parseInlineTable(self: *Parser, depth: usize, parent_depth: usize) Error!*MutNode {
        if (depth >= max_depth) return self.fail("nesting depth limit exceeded");
        _ = self.advanceByte(); // '{'
        const tbl = try self.newNode(.explicit, parent_depth + 1);
        const saved_dotted_len = self.open_dotted.items.len;

        self.skipWs();
        if (self.peek() == '}') {
            _ = self.advanceByte();
            tbl.kind = .inline_sealed;
            return self.wrapTable(tbl);
        }

        while (true) {
            self.skipWs();
            if (self.peek() == '\n' or self.peek() == '\r') {
                return self.fail("newlines are not allowed inside inline tables");
            }
            try self.parseKeyValue(tbl, depth + 1);
            self.skipWs();
            if (self.peek() == ',') {
                _ = self.advanceByte();
                self.skipWs();
                if (self.peek() == '}') {
                    return self.fail("trailing comma is not allowed in inline tables");
                }
                continue;
            }
            if (self.peek() == '}') {
                _ = self.advanceByte();
                break;
            }
            return self.fail("expected `,` or `}` in inline table");
        }

        // Seal any dotted tables created inside this inline table too.
        for (self.open_dotted.items[saved_dotted_len..]) |sub| {
            sub.kind = .inline_sealed;
        }
        self.open_dotted.shrinkRetainingCapacity(saved_dotted_len);
        tbl.kind = .inline_sealed;
        return self.wrapTable(tbl);
    }

    fn parseBasicString(self: *Parser) Error![]const u8 {
        _ = self.advanceByte(); // opening '"'
        var out: std.ArrayList(u8) = .empty;
        while (self.peek()) |c| {
            if (c == '"') {
                _ = self.advanceByte();
                return out.items;
            }
            if (c == '\n' or c == '\r') return self.fail("unterminated basic string");
            if (c == '\\') {
                _ = self.advanceByte();
                try self.parseEscape(&out);
                continue;
            }
            if ((c <= 0x08) or (c >= 0x0A and c <= 0x1F) or c == 0x7F) {
                return self.fail("invalid control character in basic string");
            }
            try out.append(self.arena, self.advanceByte());
        }
        return self.fail("unterminated basic string");
    }

    fn parseMultilineBasicString(self: *Parser) Error![]const u8 {
        _ = self.advanceByte();
        _ = self.advanceByte();
        _ = self.advanceByte();
        _ = try self.skipNewline();

        var out: std.ArrayList(u8) = .empty;
        while (!self.eof()) {
            const c = self.peek().?;
            if (c == '"') {
                var quotes: usize = 0;
                while (self.peekAt(quotes) == '"') quotes += 1;
                if (quotes >= 3) {
                    if (quotes > 5) return self.fail("too many consecutive quotes in multiline basic string");
                    for (0..quotes) |_| _ = self.advanceByte();
                    const extra = quotes - 3;
                    for (0..extra) |_| try out.append(self.arena, '"');
                    return out.items;
                }
                try out.append(self.arena, self.advanceByte());
                continue;
            }
            if (c == '\\') {
                _ = self.advanceByte();
                // Line-ending backslash: backslash followed by optional spaces/tabs and a newline.
                var look: usize = 0;
                while (self.peekAt(look)) |lc| {
                    if (lc == ' ' or lc == '\t') {
                        look += 1;
                    } else break;
                }
                const after = self.peekAt(look);
                if (after == '\n' or (after == '\r' and self.peekAt(look + 1) == '\n')) {
                    for (0..look) |_| _ = self.advanceByte();
                    _ = try self.skipNewline();
                    while (self.peek()) |wc| {
                        if (wc == ' ' or wc == '\t' or wc == '\n') {
                            _ = self.advanceByte();
                        } else if (wc == '\r' and self.peekAt(1) == '\n') {
                            _ = self.advanceByte();
                            _ = self.advanceByte();
                        } else break;
                    }
                    continue;
                }
                try self.parseEscape(&out);
                continue;
            }
            if (c == '\r') {
                if (self.peekAt(1) == '\n') {
                    _ = self.advanceByte();
                    _ = self.advanceByte();
                    try out.append(self.arena, '\n');
                    continue;
                }
                return self.fail("bare carriage return in multiline basic string");
            }
            if (c == '\n') {
                try out.append(self.arena, self.advanceByte());
                continue;
            }
            if ((c <= 0x08) or (c >= 0x0B and c <= 0x1F) or c == 0x7F) {
                return self.fail("invalid control character in multiline basic string");
            }
            try out.append(self.arena, self.advanceByte());
        }
        return self.fail("unterminated multiline basic string");
    }

    fn parseEscape(self: *Parser, out: *std.ArrayList(u8)) Error!void {
        const esc = self.peek() orelse return self.fail("unterminated escape sequence");
        _ = self.advanceByte();
        switch (esc) {
            'b' => try out.append(self.arena, 0x08),
            't' => try out.append(self.arena, '\t'),
            'n' => try out.append(self.arena, '\n'),
            'f' => try out.append(self.arena, 0x0C),
            'r' => try out.append(self.arena, '\r'),
            '"' => try out.append(self.arena, '"'),
            '\\' => try out.append(self.arena, '\\'),
            'u' => try self.parseUnicodeEscape(out, 4),
            'U' => try self.parseUnicodeEscape(out, 8),
            else => return self.fail("invalid escape sequence"),
        }
    }

    fn parseUnicodeEscape(self: *Parser, out: *std.ArrayList(u8), count: usize) Error!void {
        var val: u32 = 0;
        for (0..count) |_| {
            const c = self.peek() orelse return self.fail("truncated unicode escape");
            const digit: u32 = switch (c) {
                '0'...'9' => c - '0',
                'a'...'f' => c - 'a' + 10,
                'A'...'F' => c - 'A' + 10,
                else => return self.fail("invalid hex digit in unicode escape"),
            };
            _ = self.advanceByte();
            val = (val << 4) | digit;
        }
        if (val > 0x10FFFF or (val >= 0xD800 and val <= 0xDFFF)) {
            return self.fail("invalid Unicode scalar value");
        }
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(@intCast(val), &buf) catch return self.fail("invalid Unicode scalar value");
        try out.appendSlice(self.arena, buf[0..n]);
    }

    fn parseLiteralString(self: *Parser) Error![]const u8 {
        _ = self.advanceByte(); // opening '\''
        const start = self.pos;
        while (self.peek()) |c| {
            if (c == '\'') {
                const slice = self.src[start..self.pos];
                _ = self.advanceByte();
                return try self.arena.dupe(u8, slice);
            }
            if (c == '\n' or c == '\r') return self.fail("unterminated literal string");
            if ((c <= 0x08) or (c >= 0x0A and c <= 0x1F) or c == 0x7F) {
                return self.fail("invalid control character in literal string");
            }
            _ = self.advanceByte();
        }
        return self.fail("unterminated literal string");
    }

    fn parseMultilineLiteralString(self: *Parser) Error![]const u8 {
        _ = self.advanceByte();
        _ = self.advanceByte();
        _ = self.advanceByte();
        _ = try self.skipNewline();

        var out: std.ArrayList(u8) = .empty;
        while (!self.eof()) {
            const c = self.peek().?;
            if (c == '\'') {
                var quotes: usize = 0;
                while (self.peekAt(quotes) == '\'') quotes += 1;
                if (quotes >= 3) {
                    if (quotes > 5) return self.fail("too many consecutive quotes in multiline literal string");
                    for (0..quotes) |_| _ = self.advanceByte();
                    const extra = quotes - 3;
                    for (0..extra) |_| try out.append(self.arena, '\'');
                    return out.items;
                }
                try out.append(self.arena, self.advanceByte());
                continue;
            }
            if (c == '\r') {
                if (self.peekAt(1) == '\n') {
                    _ = self.advanceByte();
                    _ = self.advanceByte();
                    try out.append(self.arena, '\n');
                    continue;
                }
                return self.fail("bare carriage return in multiline literal string");
            }
            if (c == '\n') {
                try out.append(self.arena, self.advanceByte());
                continue;
            }
            if ((c <= 0x08) or (c >= 0x0B and c <= 0x1F) or c == 0x7F) {
                return self.fail("invalid control character in multiline literal string");
            }
            try out.append(self.arena, self.advanceByte());
        }
        return self.fail("unterminated multiline literal string");
    }

    fn isValueDelim(c: u8) bool {
        return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == '#' or c == ',' or c == ']' or c == '}';
    }

    fn parseNumberOrDateTime(self: *Parser) Error!Value {
        const start = self.pos;
        // Scan raw token; allow a single space between date and time (`YYYY-MM-DD HH:MM:SS`).
        while (self.peek()) |c| {
            if (isValueDelim(c)) {
                if (c == ' ' and self.pos - start == 10 and looksLikeDate(self.src[start..self.pos])) {
                    if (self.peekAt(1)) |n1| {
                        if (std.ascii.isDigit(n1)) {
                            _ = self.advanceByte();
                            continue;
                        }
                    }
                }
                break;
            }
            _ = self.advanceByte();
        }
        const tok = self.src[start..self.pos];
        if (tok.len == 0) return self.fail("expected value");

        // Special floats.
        if (std.mem.eql(u8, tok, "inf") or std.mem.eql(u8, tok, "+inf")) return .{ .float = std.math.inf(f64) };
        if (std.mem.eql(u8, tok, "-inf")) return .{ .float = -std.math.inf(f64) };
        if (std.mem.eql(u8, tok, "nan") or std.mem.eql(u8, tok, "+nan") or std.mem.eql(u8, tok, "-nan")) {
            return .{ .float = std.math.nan(f64) };
        }

        // Date / time forms.
        if (tok.len >= 8 and tok[2] == ':' and tok[5] == ':') {
            return .{ .local_time = try self.parseTime(tok) };
        }
        if (tok.len >= 10 and looksLikeDate(tok[0..10])) {
            return self.parseDateOrDateTime(tok);
        }

        // Prefixed integers (0x, 0o, 0b).
        if (tok.len >= 2 and tok[0] == '0' and (tok[1] == 'x' or tok[1] == 'o' or tok[1] == 'b')) {
            return .{ .integer = try self.parseRadixInt(tok) };
        }

        // Float vs decimal integer.
        if (std.mem.indexOfAny(u8, tok, ".eE") != null) {
            return .{ .float = try self.parseFloat(tok) };
        }
        return .{ .integer = try self.parseDecInt(tok) };
    }

    fn parseRadixInt(self: *Parser, tok: []const u8) Error!i64 {
        const base: u8 = switch (tok[1]) {
            'x' => 16,
            'o' => 8,
            'b' => 2,
            else => unreachable,
        };
        const digits = tok[2..];
        if (digits.len == 0) return self.fail("empty prefixed integer");
        var clean: [128]u8 = undefined;
        var n: usize = 0;
        var prev_us = true;
        for (digits) |c| {
            if (c == '_') {
                if (prev_us) return self.fail("invalid underscore in integer");
                prev_us = true;
                continue;
            }
            const valid = switch (base) {
                16 => std.ascii.isHex(c),
                8 => c >= '0' and c <= '7',
                2 => c == '0' or c == '1',
                else => unreachable,
            };
            if (!valid) return self.fail("invalid digit in prefixed integer");
            prev_us = false;
            if (n >= clean.len) return self.fail("integer overflow");
            clean[n] = c;
            n += 1;
        }
        if (prev_us or n == 0) return self.fail("trailing underscore in integer");
        return std.fmt.parseInt(i64, clean[0..n], base) catch return self.fail("integer overflow");
    }

    fn parseDecInt(self: *Parser, tok: []const u8) Error!i64 {
        var i: usize = 0;
        var neg = false;
        if (tok[0] == '+' or tok[0] == '-') {
            neg = tok[0] == '-';
            i = 1;
        }
        const digits = tok[i..];
        if (digits.len == 0) return self.fail("invalid integer");
        if (digits[0] == '0' and digits.len > 1) return self.fail("leading zero not allowed in integer");

        var clean: [64]u8 = undefined;
        var n: usize = 0;
        if (neg) {
            clean[0] = '-';
            n = 1;
        }
        var prev_us = true;
        for (digits) |c| {
            if (c == '_') {
                if (prev_us) return self.fail("invalid underscore in integer");
                prev_us = true;
                continue;
            }
            if (!std.ascii.isDigit(c)) return self.fail("invalid integer");
            prev_us = false;
            if (n >= clean.len) return self.fail("integer overflow");
            clean[n] = c;
            n += 1;
        }
        if (prev_us) return self.fail("trailing underscore in integer");
        return std.fmt.parseInt(i64, clean[0..n], 10) catch return self.fail("integer overflow");
    }

    fn parseFloat(self: *Parser, tok: []const u8) Error!f64 {
        // Validate TOML 1.0 float grammar strictly before parsing.
        var i: usize = 0;
        if (tok[i] == '+' or tok[i] == '-') i += 1;
        if (i >= tok.len) return self.fail("invalid float");

        const int_start = i;
        if (!std.ascii.isDigit(tok[i])) return self.fail("invalid float");
        if (tok[i] == '0' and i + 1 < tok.len and tok[i + 1] != '.' and tok[i + 1] != 'e' and tok[i + 1] != 'E') {
            return self.fail("leading zero not allowed in float");
        }
        var prev_us = false;
        while (i < tok.len) : (i += 1) {
            const c = tok[i];
            if (c == '_') {
                if (prev_us or i == int_start) return self.fail("invalid underscore in float");
                prev_us = true;
            } else if (std.ascii.isDigit(c)) {
                prev_us = false;
            } else break;
        }
        if (prev_us) return self.fail("invalid underscore in float");

        var saw_dot_or_exp = false;
        if (i < tok.len and tok[i] == '.') {
            saw_dot_or_exp = true;
            i += 1;
            const frac_start = i;
            prev_us = false;
            while (i < tok.len) : (i += 1) {
                const c = tok[i];
                if (c == '_') {
                    if (prev_us or i == frac_start) return self.fail("invalid underscore in float fraction");
                    prev_us = true;
                } else if (std.ascii.isDigit(c)) {
                    prev_us = false;
                } else break;
            }
            if (i == frac_start or prev_us) return self.fail("invalid float fraction");
        }

        if (i < tok.len and (tok[i] == 'e' or tok[i] == 'E')) {
            saw_dot_or_exp = true;
            i += 1;
            if (i < tok.len and (tok[i] == '+' or tok[i] == '-')) i += 1;
            const exp_start = i;
            prev_us = false;
            while (i < tok.len) : (i += 1) {
                const c = tok[i];
                if (c == '_') {
                    if (prev_us or i == exp_start) return self.fail("invalid underscore in float exponent");
                    prev_us = true;
                } else if (std.ascii.isDigit(c)) {
                    prev_us = false;
                } else break;
            }
            if (i == exp_start or prev_us) return self.fail("invalid float exponent");
        }

        if (!saw_dot_or_exp or i != tok.len) return self.fail("invalid float");

        var clean: std.ArrayList(u8) = .empty;
        for (tok) |c| {
            if (c != '_') try clean.append(self.arena, c);
        }
        return std.fmt.parseFloat(f64, clean.items) catch return self.fail("invalid float");
    }

    fn parseDateOrDateTime(self: *Parser, tok: []const u8) Error!Value {
        const date = try self.parseDate(tok[0..10]);
        if (tok.len == 10) return .{ .local_date = date };
        const sep = tok[10];
        if (sep != 'T' and sep != 't' and sep != ' ') return self.fail("invalid date-time separator");
        const rest = tok[11..];

        // Check for timezone suffix (Z/z or ±HH:MM).
        if (rest.len == 0) return self.fail("missing time in date-time");
        if (rest[rest.len - 1] == 'Z' or rest[rest.len - 1] == 'z') {
            const t = try self.parseTime(rest[0 .. rest.len - 1]);
            return .{ .offset_datetime = .{ .date = date, .time = t, .offset_minutes = 0 } };
        }
        if (std.mem.indexOfAny(u8, rest, "+-")) |off_pos| {
            const t = try self.parseTime(rest[0..off_pos]);
            const off = try self.parseOffset(rest[off_pos..]);
            return .{ .offset_datetime = .{ .date = date, .time = t, .offset_minutes = off } };
        }
        const t = try self.parseTime(rest);
        return .{ .local_datetime = .{ .date = date, .time = t } };
    }

    fn parseDate(self: *Parser, s: []const u8) Error!Date {
        if (s.len != 10 or s[4] != '-' or s[7] != '-') return self.fail("invalid date");
        const year = parseDigits(u16, s[0..4]) orelse return self.fail("invalid year");
        const month = parseDigits(u8, s[5..7]) orelse return self.fail("invalid month");
        const day = parseDigits(u8, s[8..10]) orelse return self.fail("invalid day");
        if (month < 1 or month > 12) return self.fail("month out of range");
        const max_day: u8 = switch (month) {
            1, 3, 5, 7, 8, 10, 12 => 31,
            4, 6, 9, 11 => 30,
            2 => if ((year % 4 == 0 and year % 100 != 0) or (year % 400 == 0)) 29 else 28,
            else => unreachable,
        };
        if (day < 1 or day > max_day) return self.fail("day out of range");
        return .{ .year = year, .month = month, .day = day };
    }

    fn parseTime(self: *Parser, s: []const u8) Error!Time {
        if (s.len < 8 or s[2] != ':' or s[5] != ':') return self.fail("invalid time");
        const hour = parseDigits(u8, s[0..2]) orelse return self.fail("invalid hour");
        const minute = parseDigits(u8, s[3..5]) orelse return self.fail("invalid minute");
        const second = parseDigits(u8, s[6..8]) orelse return self.fail("invalid second");
        if (hour > 23 or minute > 59 or second > 59) return self.fail("time field out of range");

        var ns: u32 = 0;
        if (s.len > 8) {
            if (s[8] != '.' or s.len == 9) return self.fail("invalid fractional seconds");
            const frac = s[9..];
            for (frac) |c| if (!std.ascii.isDigit(c)) return self.fail("invalid fractional seconds");
            var scale: u32 = 100_000_000;
            for (frac[0..@min(frac.len, 9)]) |c| {
                ns += @as(u32, c - '0') * scale;
                scale /= 10;
            }
        }
        return .{ .hour = hour, .minute = minute, .second = second, .nanosecond = ns };
    }

    fn parseOffset(self: *Parser, s: []const u8) Error!i16 {
        if (s.len != 6 or (s[0] != '+' and s[0] != '-') or s[3] != ':') {
            return self.fail("invalid timezone offset");
        }
        const h = parseDigits(u8, s[1..3]) orelse return self.fail("invalid offset hour");
        const m = parseDigits(u8, s[4..6]) orelse return self.fail("invalid offset minute");
        if (h > 23 or m > 59) return self.fail("timezone offset out of range");
        const total: i16 = @as(i16, h) * 60 + @as(i16, m);
        return if (s[0] == '-') -total else total;
    }

    fn materializeTable(self: *Parser, tbl: *const MutTable, table_depth: usize, array_depth: usize) Error!Table {
        if (table_depth > max_depth) return self.fail("nesting depth limit exceeded");
        const entries = try self.arena.alloc(Entry, tbl.entries.items.len);
        for (tbl.entries.items, 0..) |e, i| {
            entries[i] = .{
                .key = e.key,
                .value = try self.materializeNode(e.node, table_depth, array_depth),
            };
        }
        return .{ .entries = entries };
    }

    fn materializeNode(self: *Parser, node: *const MutNode, table_depth: usize, array_depth: usize) Error!Value {
        return switch (node.*) {
            .scalar => |v| v,
            .table => |t| .{ .table = try self.materializeTable(t, table_depth + 1, array_depth) },
            .static_array => |arr| blk: {
                if (array_depth >= max_depth) return self.fail("nesting depth limit exceeded");
                const items = try self.arena.alloc(Value, arr.items.len);
                for (arr.items, 0..) |elem, i| {
                    items[i] = try self.materializeNode(elem, table_depth, array_depth + 1);
                }
                break :blk .{ .array = items };
            },
            .table_array => |arr| blk: {
                const items = try self.arena.alloc(Value, arr.items.len);
                for (arr.items, 0..) |t, i| {
                    items[i] = .{ .table = try self.materializeTable(t, table_depth + 1, array_depth) };
                }
                break :blk .{ .array = items };
            },
        };
    }
};

fn looksLikeDate(s: []const u8) bool {
    return s.len == 10 and
        std.ascii.isDigit(s[0]) and std.ascii.isDigit(s[1]) and
        std.ascii.isDigit(s[2]) and std.ascii.isDigit(s[3]) and
        s[4] == '-' and
        std.ascii.isDigit(s[5]) and std.ascii.isDigit(s[6]) and
        s[7] == '-' and
        std.ascii.isDigit(s[8]) and std.ascii.isDigit(s[9]);
}

fn parseDigits(comptime T: type, s: []const u8) ?T {
    for (s) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(T, s, 10) catch null;
}

// ---- Unit tests -----------------------------------------------------------

test "parse site.toml style document with tables, arrays of tables, dotted keys, and strings" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const doc =
        \\schema_version = 1
        \\kind = "site"
        \\
        \\[site]
        \\name = "eessi-test"
        \\
        \\[[targets]]
        \\name = "zen4"
        \\select.include = ["^GROMACS", "^FFTW"]
        \\env = { CC = "gcc", CXX = "g++" }
        \\
        \\[[targets]]
        \\name = "gpu"
        \\args = [
        \\  "--cuda-compute-capabilities=9.0", # trailing comment
        \\]
    ;

    var diag: Diagnostic = .{};
    const root = try parse(a, doc, &diag);
    try std.testing.expectEqual(@as(?i64, 1), root.getInt("schema_version"));
    try std.testing.expectEqualStrings("site", root.getString("kind").?);
    try std.testing.expectEqualStrings("eessi-test", root.getTable("site").?.getString("name").?);

    const targets = root.getArray("targets").?;
    try std.testing.expectEqual(@as(usize, 2), targets.len);
    const t0 = targets[0].asTable().?;
    try std.testing.expectEqualStrings("zen4", t0.getString("name").?);
    const inc = t0.getTable("select").?.getArray("include").?;
    try std.testing.expectEqual(@as(usize, 2), inc.len);
    try std.testing.expectEqualStrings("^GROMACS", inc[0].asString().?);
    try std.testing.expectEqualStrings("gcc", t0.getTable("env").?.getString("CC").?);
}

test "parse rejects TOML 1.0 violations" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const bad_cases = [_][]const u8{
        "a = 01\n",
        "a = 1__0\n",
        "a = .5\n",
        "a = 5.\n",
        "a = { b = 1, }\n",
        "a = {\n b = 1\n}\n",
        "a = { b = 1 }\na.c = 2\n",
        "a.b = 1\n[a]\nc = 2\n",
        "[a]\nb = 1\n[a]\nc = 2\n",
        "a = [1]\n[[a]]\nb = 1\n",
        "a = \"\\uD800\"\n",
        "d = 2025-02-29\n",
    };

    for (bad_cases) |src| {
        var diag: Diagnostic = .{};
        try std.testing.expectError(error.Syntax, parse(a, src, &diag));
        try std.testing.expect(diag.msg.len > 0);
    }
}

test "parse supports multiline strings, radix ints, floats, and RFC 3339 timestamps" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const doc =
        \\ml_basic = """
        \\hello \
        \\   world ""here"""""
        \\ml_lit = '''
        \\raw \n ''quotes'''''
        \\hex = 0xdead_beef
        \\oct = 0o755
        \\bin = 0b1010_0101
        \\flt = 1_000.5e-2
        \\odt = 2026-11-17T09:30:00.125+02:00
        \\ldt = 2026-11-17 09:30:00
        \\ld = 2024-02-29
        \\lt = 07:32:00.5
    ;

    const root = try parse(a, doc, null);
    try std.testing.expectEqualStrings("hello world \"\"here\"\"", root.getString("ml_basic").?);
    try std.testing.expectEqualStrings("raw \\n ''quotes''", root.getString("ml_lit").?);
    try std.testing.expectEqual(@as(?i64, 0xdeadbeef), root.getInt("hex"));
    try std.testing.expectEqual(@as(?i64, 0o755), root.getInt("oct"));
    try std.testing.expectEqual(@as(?i64, 0b10100101), root.getInt("bin"));
    try std.testing.expectApproxEqAbs(@as(f64, 10.005), root.getFloat("flt").?, 1e-12);
    const odt = root.get("odt").?.offset_datetime;
    try std.testing.expectEqual(@as(i16, 120), odt.offset_minutes);
    try std.testing.expectEqual(@as(u32, 125_000_000), odt.time.nanosecond);
    const ld = root.get("ld").?.local_date;
    try std.testing.expectEqual(@as(u8, 29), ld.day);
}

test "bare keys and literal strings outlive the input buffer" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const src = try std.testing.allocator.dupe(u8, "name = 'alice'\n[fruit]\napple.color = \"red\"\n");
    defer std.testing.allocator.free(src);
    const root = try parse(a, src, null);
    @memset(src, 'X');

    try std.testing.expectEqualStrings("alice", root.getString("name").?);
    const fruit = root.getTable("fruit").?;
    try std.testing.expectEqualStrings("red", fruit.getTable("apple").?.getString("color").?);
}

test "spec-valid dotted subtables and implicit super-tables still parse" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const dotted_child =
        \\[fruit]
        \\apple.color = "red"
        \\
        \\[fruit.apple.texture]
        \\smooth = true
        \\
        \\[[apple.variety]]
        \\name = "red"
    ;
    const root = try parse(a, dotted_child, null);
    try std.testing.expect(root.getTable("fruit").?.getTable("apple").?.getTable("texture").?.get("smooth").?.boolean);

    const implicit =
        \\[a.b.c]
        \\x = 1
        \\[a]
        \\b.y = 2
    ;
    const promoted = try parse(a, implicit, null);
    try std.testing.expectEqual(@as(?i64, 2), promoted.getTable("a").?.getTable("b").?.getInt("y"));
}

test "table nesting past max_depth is a syntax error" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    // One more segment than `max_depth` tables (the leaf is a key, not a table).
    try buf.append(std.testing.allocator, 'a');
    for (0..max_depth + 1) |_| try buf.appendSlice(std.testing.allocator, ".a");
    try buf.appendSlice(std.testing.allocator, " = 1\n");

    var diag: Diagnostic = .{};
    try std.testing.expectError(error.Syntax, parse(a, buf.items, &diag));
    try std.testing.expectEqualStrings("nesting depth limit exceeded", diag.msg);

    buf.clearRetainingCapacity();
    try buf.append(std.testing.allocator, 'a');
    for (1..max_depth) |_| try buf.appendSlice(std.testing.allocator, ".a");
    try buf.appendSlice(std.testing.allocator, " = 1\n");
    const ok = try parse(a, buf.items, null);
    var cur = ok;
    for (0..max_depth - 1) |_| cur = cur.getTable("a").?;
    try std.testing.expectEqual(@as(?i64, 1), cur.getInt("a"));
}
