//! TOML 1.0 parity probe: reads a TOML document from stdin and emits a
//! canonical JSON representation on stdout (exit 0), or prints the parse error
//! on stderr (exit 1). `tests/test_toml_parity.py` compares every case against
//! Python's stdlib `tomllib`.
const std = @import("std");
const common = @import("zig_common");
const toml = common.toml;
const fsx = common.fsx;
const sys = common.sys;

const Allocator = std.mem.Allocator;

pub fn main() u8 {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const input = fsx.readAll(a, 0, 16 << 20) catch {
        common.cli.put(2, "read error\n");
        return 2;
    };

    var diag: toml.Diagnostic = .{};
    const root = toml.parse(a, input, &diag) catch |err| {
        common.cli.print(2, "parse error ({s}) at {d}:{d}: {s}\n", .{ @errorName(err), diag.line, diag.col, diag.msg });
        return 1;
    };

    var aw: std.Io.Writer.Allocating = .init(a);
    writeTable(&aw.writer, root) catch {
        common.cli.put(2, "format error\n");
        return 2;
    };
    aw.writer.writeByte('\n') catch return 2;
    sys.writeAll(1, aw.written()) catch return 2;
    return 0;
}

fn writeJsonString(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0x08 => try w.writeAll("\\b"),
            0x0c => try w.writeAll("\\f"),
            0x00...0x07, 0x0b, 0x0e...0x1f => try w.print("\\u{x:0>4}", .{c}),
            else => try w.writeByte(c),
        }
    }
    try w.writeByte('"');
}

fn writeTable(w: *std.Io.Writer, tbl: toml.Table) std.Io.Writer.Error!void {
    try w.writeByte('{');
    for (tbl.entries, 0..) |e, i| {
        if (i > 0) try w.writeByte(',');
        try writeJsonString(w, e.key);
        try w.writeByte(':');
        try writeValue(w, e.value);
    }
    try w.writeByte('}');
}

fn writeTimeFmt(w: *std.Io.Writer, t: toml.Time) !void {
    try w.print("{d:0>2}:{d:0>2}:{d:0>2}", .{ t.hour, t.minute, t.second });
    if (t.nanosecond > 0) {
        // Python `tomllib` keeps microsecond precision (`nanosecond / 1000`).
        const us = t.nanosecond / 1000;
        if (us > 0) try w.print(".{d:0>6}", .{us});
    }
}

fn writeValue(w: *std.Io.Writer, v: toml.Value) std.Io.Writer.Error!void {
    switch (v) {
        .string => |s| {
            try w.writeAll("{\"t\":\"str\",\"v\":");
            try writeJsonString(w, s);
            try w.writeByte('}');
        },
        .integer => |n| try w.print("{{\"t\":\"int\",\"v\":{d}}}", .{n}),
        .float => |f| {
            if (std.math.isNan(f)) {
                try w.writeAll("{\"t\":\"float\",\"v\":\"nan\"}");
            } else if (std.math.isPositiveInf(f)) {
                try w.writeAll("{\"t\":\"float\",\"v\":\"inf\"}");
            } else if (std.math.isNegativeInf(f)) {
                try w.writeAll("{\"t\":\"float\",\"v\":\"-inf\"}");
            } else {
                try w.print("{{\"t\":\"float\",\"v\":{d}}}", .{f});
            }
        },
        .boolean => |b| try w.print("{{\"t\":\"bool\",\"v\":{s}}}", .{if (b) "true" else "false"}),
        .local_date => |d| try w.print("{{\"t\":\"date\",\"v\":\"{d:0>4}-{d:0>2}-{d:0>2}\"}}", .{ d.year, d.month, d.day }),
        .local_time => |t| {
            try w.writeAll("{\"t\":\"time\",\"v\":\"");
            try writeTimeFmt(w, t);
            try w.writeAll("\"}");
        },
        .local_datetime => |dt| {
            try w.print("{{\"t\":\"datetime\",\"v\":\"{d:0>4}-{d:0>2}-{d:0>2}T", .{ dt.date.year, dt.date.month, dt.date.day });
            try writeTimeFmt(w, dt.time);
            try w.writeAll("\"}");
        },
        .offset_datetime => |odt| {
            try w.print("{{\"t\":\"offset_datetime\",\"v\":\"{d:0>4}-{d:0>2}-{d:0>2}T", .{ odt.date.year, odt.date.month, odt.date.day });
            try writeTimeFmt(w, odt.time);
            const sign: u8 = if (odt.offset_minutes < 0) '-' else '+';
            const abs_min: u16 = @abs(odt.offset_minutes);
            try w.print("{c}{d:0>2}:{d:0>2}\"}}", .{ sign, abs_min / 60, abs_min % 60 });
        },
        .array => |arr| {
            try w.writeByte('[');
            for (arr, 0..) |elem, i| {
                if (i > 0) try w.writeByte(',');
                try writeValue(w, elem);
            }
            try w.writeByte(']');
        },
        .table => |tbl| try writeTable(w, tbl),
    }
}
