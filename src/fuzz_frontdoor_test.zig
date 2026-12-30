//! Fuzz tests for the dispatcher, the framing and the JSON-RPC handling in
//! src/frontdoor.zig.
const std = @import("std");
const testing = std.testing;
const Smith = testing.Smith;
const corpus = @import("fuzz_corpus.zig");
const door = @import("frontdoor.zig");
const json = @import("json.zig");

const Allocator = std.mem.Allocator;
const max_input = 2048;

const expected_tools = [_][]const u8{ "eb-local", "eb-pipeline", "eb-staged-rebuild", "eessi-arch-guard", "eb-keep-logs" };
const expected_calls = [_][2][]const u8{
    .{ "eb-local_readiness", "eb-local readiness" },
    .{ "eb-local_profiles", "eb-local profiles" },
    .{ "eb-pipeline_schema", "eb-pipeline schema" },
    .{ "eb-pipeline_targets", "eb-pipeline targets" },
    .{ "eb-staged-rebuild_status", "eb-staged-rebuild status" },
    .{ "eb-staged-rebuild_list", "eb-staged-rebuild list" },
    .{ "eessi-arch-guard_check-mount", "eessi-arch-guard --check-mount" },
    .{ "eessi-arch-guard_check-config", "eessi-arch-guard --check-config" },
    .{ "eb-keep-logs_why", "eb-keep-logs why --latest" },
    .{ "eb-keep-logs_failures", "eb-keep-logs failures" },
};

const dispatch_seeds = [_][]const u8{
    corpus.entry(&.{ "eb-local", "list\x00--json\x00" }),
    corpus.entry(&.{ "eb-pipeline", "" }),
    corpus.entry(&.{ "mcp", "" }),
    corpus.entry(&.{ "mcp", "extra" }),
    corpus.entry(&.{ "--help", "eb-local" }),
    corpus.entry(&.{ "/bin/sh", "-c\x00true" }),
    corpus.entry(&.{ "eb-keep-logs", "/usr/bin:.:/opt::bin" }),
};

const rpc_seeds = blk: {
    @setEvalBranchQuota(100_000);
    break :blk [_][]const u8{
        corpus.entry(&.{"{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{}}}\n{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}\n"}),
        corpus.entry(&.{"{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"eb-pipeline_schema\",\"arguments\":{}}}\n"}),
        corpus.entry(&.{"{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"method\":\"tools/call\",\"params\":{\"name\":\"eb-keep-logs_why\",\"arguments\":{\"root\":\"/\"}}}\n"}),
        corpus.entry(&.{"{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"eb-pipeline_run\"}}\n"}),
        corpus.entry(&.{"{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"eb-local_readiness\",\"_meta\":{\"progressToken\":1}}}\n"}),
        corpus.entry(&.{"{\"jsonrpc\":\"2.0\",\"id\":12345678901234567890,\"method\":\"ping\"}\n[{\"jsonrpc\":\"2.0\"}]\n{\"id\":1,\"id\":2}\n"}),
        corpus.entry(&.{"{\"jsonrpc\":\"2.0\",\"id\":\"\\u00e9\\n\",\"method\":\"tools/call\",\"params\":{\"name\":\"eessi-arch-guard_check-mount\"}}\nxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n"}),
    };
};

fn fuzzDispatch(_: void, smith: *Smith) anyerror!void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var first_buf: [64]u8 = undefined;
    const first = first_buf[0..smith.slice(&first_buf)];
    var rest_buf: [256]u8 = undefined;
    const rest = rest_buf[0..smith.slice(&rest_buf)];
    var args: std.ArrayList([]const u8) = .empty;
    try args.append(a, first);
    if (rest.len != 0) {
        var it = std.mem.splitScalar(u8, rest, 0);
        while (it.next()) |arg| try args.append(a, arg);
    }
    var known = false;
    for (expected_tools) |t| known = known or std.mem.eql(u8, t, first);
    switch (door.parseCommand(args.items)) {
        .run => |argv| {
            try testing.expect(known);
            try testing.expectEqual(args.items.len, argv.len);
            for (args.items, argv) |want, got| try testing.expectEqualStrings(want, got);
        },
        .mcp => try testing.expect(std.mem.eql(u8, first, "mcp") and args.items.len == 1),
        .missing => return error.TestUnexpectedResult,
        .help, .version, .unknown => try testing.expect(!known),
    }
    const kept = try door.absolutePath(a, rest);
    if (kept.len != 0) {
        var it = std.mem.splitScalar(u8, kept, ':');
        while (it.next()) |dir| try testing.expect(dir.len != 0 and dir[0] == '/');
    }
}

test "fuzz dispatch selects only a known tool and keeps its arguments" {
    try testing.fuzz({}, fuzzDispatch, .{ .corpus = &dispatch_seeds });
}

const Recorder = struct {
    calls: usize = 0,
    name: []const u8 = "",
    output: []const u8,
    unlisted: bool = false,

    pub fn run(r: *Recorder, a: Allocator, entry: *const door.Entry) Allocator.Error!door.Outcome {
        r.calls += 1;
        r.name = entry.name;
        const joined = try std.mem.join(a, " ", entry.argv);
        var listed = false;
        for (expected_calls) |c| listed = listed or (std.mem.eql(u8, c[0], entry.name) and std.mem.eql(u8, c[1], joined));
        if (!listed) r.unlisted = true;
        return .{ .done = .{ .term = .{ .exited = @intCast(r.output.len % 2) }, .stdout = try a.dupe(u8, r.output), .stderr = try a.dupe(u8, "") } };
    }
};

fn checkReply(a: Allocator, reply: []const u8) !void {
    try testing.expect(reply.len > 1 and reply[reply.len - 1] == '\n');
    try testing.expect(std.mem.findScalar(u8, reply[0 .. reply.len - 1], '\n') == null);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, reply, .{ .parse_numbers = false });
    try testing.expect(v == .object);
    try testing.expect((v.object.get("result") != null) != (v.object.get("error") != null));
}

fn feed(a: Allocator, s: *door.Session, frame: door.Frame, r: *Recorder) !void {
    const before = r.calls;
    const was_open = s.initialized;
    const reply = try s.handle(a, frame, r);
    try testing.expect(!r.unlisted);
    if (r.calls != before) {
        try testing.expect(was_open and r.calls == before + 1 and reply != null);
        const req = try std.json.parseFromSliceLeaky(std.json.Value, a, frame.line, .{ .parse_numbers = false });
        try testing.expect(req.object.get("id") != null);
        try testing.expectEqualStrings("tools/call", req.object.get("method").?.string);
        const params = req.object.get("params").?.object;
        try testing.expectEqualStrings(r.name, params.get("name").?.string);
        if (params.get("arguments")) |args| try testing.expectEqual(@as(usize, 0), args.object.count());
    }
    if (reply) |text| try checkReply(a, text);
}

fn fuzzRpc(_: void, smith: *Smith) anyerror!void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [max_input]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];
    const limit = 512;
    const step = 1 + input.len % 97;
    var r: Recorder = .{ .output = input[0..@min(input.len, 64)] };
    var closed: door.Session = .{};
    var opened: door.Session = .{ .initialized = true };
    var f: door.Framer = .{ .limit = limit };
    var lines = std.mem.splitScalar(u8, input, '\n');
    var frames: usize = 0;
    var at: usize = 0;
    while (at < input.len) {
        var chunk: []const u8 = input[at..@min(input.len, at + step)];
        at += chunk.len;
        while (chunk.len != 0) {
            var used: usize = 0;
            const frame = try f.next(a, chunk, &used);
            try testing.expect(used != 0 and used <= chunk.len);
            try testing.expect(f.buf.items.len <= limit);
            chunk = chunk[used..];
            const got = frame orelse continue;
            frames += 1;
            const want = lines.next().?;
            switch (got) {
                .line => |l| try testing.expect(want.len <= limit and std.mem.eql(u8, want, l)),
                .too_long => try testing.expect(want.len > limit),
            }
            try feed(a, &closed, got, &r);
            try feed(a, &opened, got, &r);
        }
    }
    try testing.expectEqual(std.mem.count(u8, input, "\n"), frames);
    try testing.expectEqual(lines.rest().len != 0, f.pending());
}

test "fuzz framing and JSON-RPC handling run only allowlisted calls" {
    try testing.fuzz({}, fuzzRpc, .{ .corpus = &rpc_seeds });
}

fn fuzzCallName(_: void, smith: *Smith) anyerror!void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [64]u8 = undefined;
    const raw = buf[0..smith.slice(&buf)];
    var line: std.ArrayList(u8) = .empty;
    try line.appendSlice(a, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":");
    try json.writeWireString(&line, a, raw);
    try line.appendSlice(a, "}}");
    var listed = false;
    for (expected_calls) |c| listed = listed or std.mem.eql(u8, c[0], raw);
    var r: Recorder = .{ .output = raw };
    var s: door.Session = .{ .initialized = true };
    try feed(a, &s, .{ .line = line.items }, &r);
    try testing.expectEqual(@as(usize, if (listed) 1 else 0), r.calls);
}

const name_seeds = [_][]const u8{
    corpus.entry(&.{"eb-local_readiness"}),
    corpus.entry(&.{"eb-staged-rebuild_list"}),
    corpus.entry(&.{"eb-pipeline_run"}),
    corpus.entry(&.{"eb-pipeline_schema "}),
    corpus.entry(&.{"sh"}),
};

test "fuzz tools/call runs a name only when it is allowlisted" {
    try testing.fuzz({}, fuzzCallName, .{ .corpus = &name_seeds });
}
