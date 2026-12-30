//! Tests of the dispatcher, the framing and the Model Context Protocol
//! session in src/frontdoor.zig.
const std = @import("std");
const testing = std.testing;
const door = @import("frontdoor.zig");
const env = @import("env.zig");
const proc = @import("proc.zig");
const sys = @import("sys.zig");
const test_support = @import("test_support.zig");

const Allocator = std.mem.Allocator;

const Fake = struct {
    calls: usize = 0,
    last: ?*const door.Entry = null,
    outcome: ?door.Outcome = null,

    pub fn run(f: *Fake, a: Allocator, entry: *const door.Entry) Allocator.Error!door.Outcome {
        f.calls += 1;
        f.last = entry;
        if (f.outcome) |o| return o;
        return .{ .done = .{ .term = .{ .exited = 0 }, .stdout = try a.dupe(u8, "out\n"), .stderr = try a.dupe(u8, "") } };
    }
};

fn ask(s: *door.Session, a: Allocator, line: []const u8, runner: anytype) ![]const u8 {
    return (try s.handle(a, .{ .line = line }, runner)) orelse error.NoReply;
}

fn expectHas(text: []const u8, part: []const u8) !void {
    if (std.mem.find(u8, text, part) == null) {
        std.debug.print("missing {s} in {s}\n", .{ part, text });
        return error.TestUnexpectedResult;
    }
}

const init_line = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{}}}";

fn callLine(a: Allocator, name: []const u8, extra: []const u8) ![]const u8 {
    return a.print("{{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{{\"name\":\"{s}\"{s}}}}}", .{ name, extra });
}

test "parseCommand keeps the tool and every argument after it" {
    const args = [_][]const u8{ "eb-local", "", "--help", "a b", "--" };
    const cmd = door.parseCommand(&args);
    try testing.expectEqual(args.len, cmd.run.len);
    for (args, cmd.run) |want, got| try testing.expectEqualStrings(want, got);
    for (door.tools) |t| try testing.expect(door.parseCommand(&.{t}) == .run);
    try testing.expect(door.parseCommand(&.{}) == .missing);
    try testing.expect(door.parseCommand(&.{"--help"}) == .help);
    try testing.expect(door.parseCommand(&.{"-h"}) == .help);
    try testing.expect(door.parseCommand(&.{"--version"}) == .version);
    try testing.expect(door.parseCommand(&.{"mcp"}) == .mcp);
    try testing.expect(door.parseCommand(&.{ "mcp", "x" }) == .unknown);
    for ([_][]const u8{ "", "sh", "eb-stack", "/usr/bin/eb-local", "./eb-local", "EB-LOCAL", "eb-local " }) |w|
        try testing.expect(door.parseCommand(&.{w}) == .unknown);
}

test "absolutePath keeps only absolute entries and locate refuses an unknown tool" {
    const gpa = testing.allocator;
    const kept = try door.absolutePath(gpa, ":.:bin:/usr/bin::./x:/opt/bin:");
    defer gpa.free(kept);
    try testing.expectEqualStrings("/usr/bin:/opt/bin", kept);
    try testing.expect((try door.locate(gpa, "eb-local", null)) == null);
    try testing.expect((try door.locate(gpa, "sh", "/bin:/usr/bin")) == null);
    try testing.expectEqual(@as(u8, 127), door.execFailure(.NOENT));
    try testing.expectEqual(@as(u8, 126), door.execFailure(.NOEXEC));
}

test "every allowlist entry has a unique name and every tool has an entry" {
    for (door.allowlist, 0..) |e, i| {
        try testing.expect(door.knownTool(e.argv[0]));
        try testing.expect(e.argv.len >= 2);
        try testing.expect(std.mem.startsWith(u8, e.name, e.argv[0]));
        try testing.expectEqual(&door.allowlist[i], door.lookup(e.name).?);
    }
    for (door.tools) |t| {
        var seen = false;
        for (door.allowlist) |e| seen = seen or std.mem.eql(u8, e.argv[0], t);
        try testing.expect(seen);
    }
    try testing.expect(door.lookup("eb-pipeline_run") == null);
}

test "the framer splits lines across chunks and drops a long line" {
    const gpa = testing.allocator;
    var f: door.Framer = .{ .limit = 4 };
    defer f.deinit(gpa);
    var used: usize = 0;
    try testing.expect((try f.next(gpa, "ab", &used)) == null);
    try testing.expectEqual(@as(usize, 2), used);
    try testing.expect(f.pending());
    try testing.expectEqualStrings("abcd", (try f.next(gpa, "cd\nrest", &used)).?.line);
    try testing.expectEqual(@as(usize, 3), used);
    try testing.expect(!f.pending());
    try testing.expect((try f.next(gpa, "abcde", &used)) == null);
    try testing.expectEqual(@as(usize, 0), f.buf.items.len);
    try testing.expect(f.pending());
    try testing.expect((try f.next(gpa, "fg\n", &used)).? == .too_long);
    try testing.expect((try f.next(gpa, "abcde\n", &used)).? == .too_long);
    try testing.expectEqualStrings("", (try f.next(gpa, "\n", &used)).?.line);
}

test "initialize opens the session once and notifications get no reply" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: door.Session = .{};
    var fake: Fake = .{};
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":\"p\",\"result\":{}}\n", try ask(&s, a, "{\"jsonrpc\":\"2.0\",\"id\":\"p\",\"method\":\"ping\"}", &fake));
    try expectHas(try ask(&s, a, try callLine(a, "eb-pipeline_schema", ""), &fake), "\"code\":-32002");
    try expectHas(try ask(&s, a, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\"}", &fake), "\"code\":-32602");
    try testing.expect(!s.initialized);
    try expectHas(try ask(&s, a, init_line, &fake), "\"protocolVersion\":\"2025-06-18\"");
    try expectHas(try ask(&s, a, init_line, &fake), "\"code\":-32600");
    try testing.expectEqualStrings("2025-11-25", door.negotiate("1999-01-01"));
    try testing.expect((try s.handle(a, .{ .line = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}" }, &fake)) == null);
    try testing.expect((try s.handle(a, .{ .line = "{\"jsonrpc\":\"2.0\",\"method\":\"tools/call\",\"params\":{\"name\":\"eb-pipeline_schema\"}}" }, &fake)) == null);
    try testing.expect((try s.handle(a, .{ .line = " \r" }, &fake)) == null);
    try testing.expectEqual(@as(usize, 0), fake.calls);
}

test "malformed messages get a JSON-RPC error" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: door.Session = .{ .initialized = true };
    var fake: Fake = .{};
    const cases = [_][2][]const u8{
        .{ "{", "-32700" },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"id\":2,\"method\":\"ping\"}", "-32700" },
        .{ "[]", "-32600" },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"ping\"}", "-32600" },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1.5,\"method\":\"ping\"}", "-32600" },
        .{ "{\"jsonrpc\":\"1.0\",\"id\":1,\"method\":\"ping\"}", "-32600" },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1}", "-32600" },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"resources/list\"}", "-32601" },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":[]}", "-32602" },
    };
    for (cases) |c| try expectHas(try ask(&s, a, c[0], &fake), c[1]);
    try expectHas((try s.handle(a, .too_long, &fake)).?, "\"id\":null,\"error\":{\"code\":-32600");
    const long = try a.alloc(u8, door.max_message + 1);
    @memset(long, ' ');
    try expectHas(try ask(&s, a, long, &fake), "message exceeds the size limit");
    try testing.expectEqual(@as(usize, 0), fake.calls);
}

test "tools/list names every allowlist entry" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: door.Session = .{ .initialized = true };
    var fake: Fake = .{};
    const reply = try ask(&s, a, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}", &fake);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, reply, .{});
    const listed = v.object.get("result").?.object.get("tools").?.array.items;
    try testing.expectEqual(door.allowlist.len, listed.len);
    for (door.allowlist, listed) |e, l| try testing.expectEqualStrings(e.name, l.object.get("name").?.string);
}

test "tools/call runs only allowlisted commands without arguments" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: door.Session = .{ .initialized = true };
    var fake: Fake = .{};
    try expectHas(try ask(&s, a, try callLine(a, "eb-pipeline_run", ""), &fake), "unknown tool");
    try expectHas(try ask(&s, a, try callLine(a, "eb-pipeline_schema", ",\"arguments\":{\"args\":[\"--out\",\"x\"]}"), &fake), "takes no arguments");
    try expectHas(try ask(&s, a, try callLine(a, "eb-pipeline_schema", ",\"arguments\":[]"), &fake), "arguments must be an object");
    try expectHas(try ask(&s, a, try callLine(a, "eb-pipeline_schema", ",\"argv\":[\"run\"]"), &fake), "unknown parameter");
    try testing.expectEqual(@as(usize, 0), fake.calls);
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"out\\n\"}],\"isError\":false}}\n",
        try ask(&s, a, try callLine(a, "eb-pipeline_schema", ",\"arguments\":{},\"_meta\":{}"), &fake),
    );
    try testing.expectEqual(@as(usize, 1), fake.calls);
    try testing.expectEqualStrings("schema", fake.last.?.argv[1]);
}

test "a failed command is a tool error" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: door.Session = .{ .initialized = true };
    var fake: Fake = .{ .outcome = .{ .done = .{ .term = .{ .exited = 2 }, .stdout = try a.dupe(u8, "o\xff"), .stderr = try a.dupe(u8, "e") } } };
    const line = try callLine(a, "eb-pipeline_targets", "");
    try expectHas(try ask(&s, a, line, &fake), "\"o\\ufffd\\ne\\neb-pipeline exited with status 2\\n\"}],\"isError\":true");
    const cases = [_]struct { o: door.Outcome, want: []const u8 }{
        .{ .o = .not_found, .want = "eb-pipeline was not found on PATH" },
        .{ .o = .too_long, .want = "eb-pipeline wrote more output than the limit" },
        .{ .o = .timed_out, .want = "eb-pipeline ran past the time limit" },
        .{ .o = .{ .failed = "AccessDenied" }, .want = "cannot run eb-pipeline (AccessDenied)" },
    };
    for (cases) |c| {
        fake.outcome = c.o;
        const reply = try ask(&s, a, line, &fake);
        try expectHas(reply, c.want);
        try expectHas(reply, "\"isError\":true");
    }
}

fn script(dir: test_support.ScratchDir, name: []const u8, body: []const u8) !void {
    const fd = try sys.openat(dir.fd, name, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o755);
    defer sys.close(fd);
    try sys.writeAll(fd, "#!/bin/sh\n");
    try sys.writeAll(fd, body);
}

test "the runner passes the fixed argv and enforces its limits" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try test_support.ScratchDir.init(testing.allocator, "frontdoor");
    defer dir.deinit();
    var b = env.Builder.init(testing.allocator);
    defer b.deinit();
    try b.set("PATH", dir.path);
    try b.set(door.dropped_variable, "1");
    try b.set("KEPT", "yes");
    var r: door.Runner = .{ .envp = try b.envp(), .limits = .{ .stdout = 64, .stderr = 8, .timeout_ms = 10_000, .grace_ms = 20 } };

    try testing.expect((try r.run(a, door.lookup("eb-local_readiness").?)) == .not_found);

    try script(dir, "eb-keep-logs", "echo \"$*|${EB_LOCAL_EESSI_EXTEND-unset}|$KEPT\"\nread x && exit 9\nexit 3\n");
    const ok = (try r.run(a, door.lookup("eb-keep-logs_why").?)).done;
    try testing.expectEqual(proc.Term{ .exited = 3 }, ok.term);
    try testing.expectEqualStrings("why --latest|unset|yes\n", ok.stdout);

    try script(dir, "eb-pipeline", "printf '%065d' 0\n");
    try testing.expect((try r.run(a, door.lookup("eb-pipeline_schema").?)) == .too_long);
    try script(dir, "eb-staged-rebuild", "printf '123456789' >&2\n");
    try testing.expect((try r.run(a, door.lookup("eb-staged-rebuild_list").?)) == .too_long);
    try script(dir, "eessi-arch-guard", "while :; do :; done\n");
    r.limits.timeout_ms = 100;
    try testing.expect((try r.run(a, door.lookup("eessi-arch-guard_check-mount").?)) == .timed_out);
}
