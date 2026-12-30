//! Tests that run the built stackhands program against a stand-in tool.
const std = @import("std");
const linux = std.os.linux;
const testing = std.testing;
const paths = @import("frontdoor_paths");
const door = @import("frontdoor.zig");
const env = @import("env.zig");
const fsx = @import("fsx.zig");
const proc = @import("proc.zig");
const sys = @import("sys.zig");
const test_support = @import("test_support.zig");

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    dir: test_support.ScratchDir,
    bin: []const u8,
    double: []const u8,
    envp: proc.Envp,

    fn init(f: *Fixture, tag: []const u8) !void {
        f.arena = std.heap.ArenaAllocator.init(testing.allocator);
        errdefer f.arena.deinit();
        const a = f.arena.allocator();
        f.dir = try test_support.ScratchDir.init(testing.allocator, tag);
        errdefer f.dir.deinit();
        f.bin = try fsx.absPath(a, paths.bin);
        f.double = try fsx.absPath(a, paths.double);
        var b = env.Builder.init(a);
        try b.set("PATH", f.dir.path);
        try b.set(door.dropped_variable, "1");
        f.envp = try b.envp();
    }

    fn deinit(f: *Fixture) void {
        f.dir.deinit();
        f.arena.deinit();
    }

    fn link(f: *Fixture, target: []const u8, name: []const u8) !void {
        var t: [sys.path_max:0]u8 = undefined;
        var n: [sys.path_max:0]u8 = undefined;
        _ = try sys.call(linux.symlinkat, .{ (try sys.z(&t, target)).ptr, f.dir.fd, (try sys.z(&n, name)).ptr });
    }

    fn run(f: *Fixture, args: []const []const u8, input: ?[]const u8) !proc.Result {
        const a = f.arena.allocator();
        const argv = try std.mem.concat(a, []const u8, &.{ &.{door.program}, args });
        return proc.run(a, f.bin, argv, f.envp, .{ .stdin = input, .stderr_limit = 4096, .timeout_ms = 20_000 });
    }
};

test "dispatch passes argv, stdio, environment and status through" {
    var f: Fixture = undefined;
    try f.init("door-run");
    defer f.deinit();
    for (door.tools) |t| {
        try f.link(f.double, t);
        const r = try f.run(&.{ t, "echo", "", "a b", "--help" }, "input\n");
        try testing.expectEqual(proc.Term{ .exited = 0 }, r.term);
        const want = try f.arena.allocator().print("[{s}][echo][][a b][--help]\nextend=1\ninput\n", .{t});
        try testing.expectEqualStrings(want, r.stdout);
        try testing.expectEqualStrings("double stderr\n", r.stderr);
    }
    try testing.expectEqual(proc.Term{ .exited = 42 }, (try f.run(&.{ "eb-local", "exit" }, null)).term);
    try testing.expectEqual(proc.Term{ .signaled = 9 }, (try f.run(&.{ "eb-local", "kill" }, null)).term);
}

test "dispatch refuses unknown and missing tools" {
    var f: Fixture = undefined;
    try f.init("door-refuse");
    defer f.deinit();
    try testing.expectEqual(proc.Term{ .exited = 2 }, (try f.run(&.{}, null)).term);
    try testing.expectEqual(proc.Term{ .exited = 2 }, (try f.run(&.{"sh"}, null)).term);
    try testing.expectEqual(proc.Term{ .exited = 127 }, (try f.run(&.{"eb-local"}, null)).term);
    try f.link(f.bin, "eb-pipeline");
    try testing.expectEqual(proc.Term{ .exited = 127 }, (try f.run(&.{"eb-pipeline"}, null)).term);
    const fd = try sys.openat(f.dir.fd, "eb-keep-logs", .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o755);
    try sys.writeAll(fd, "not a program\n");
    sys.close(fd);
    try testing.expectEqual(proc.Term{ .exited = 126 }, (try f.run(&.{"eb-keep-logs"}, null)).term);
    try testing.expectEqualStrings("stackhands 0.1.0\n", (try f.run(&.{"--version"}, null)).stdout);
    try testing.expectEqual(proc.Term{ .exited = 0 }, (try f.run(&.{"--help"}, null)).term);
}

test "dispatch keeps ignored and blocked signals and the stack limit" {
    var f: Fixture = undefined;
    try f.init("door-state");
    defer f.deinit();
    try f.link(f.double, "eb-local");
    const pid: isize = @bitCast(linux.fork());
    if (pid < 0) return error.Unexpected;
    if (pid == 0) {
        const ign: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.IGN }, .mask = linux.sigemptyset(), .flags = 0 };
        _ = linux.sigaction(.SEGV, &ign, null);
        _ = linux.sigaction(.USR1, &ign, null);
        var mask = linux.sigemptyset();
        linux.sigaddset(&mask, .USR2);
        _ = linux.sigprocmask(linux.SIG.BLOCK, &mask, null);
        var lim: linux.rlimit = undefined;
        _ = linux.getrlimit(.STACK, &lim);
        lim.cur = 4 << 20;
        _ = linux.setrlimit(.STACK, &lim);
        _ = door.exec(std.heap.page_allocator, f.bin, &.{ "stackhands", "eb-local", "state" }, f.envp) catch linux.exit_group(94);
        linux.exit_group(95);
    }
    var status: i32 = 0;
    while (linux.errno(linux.wait4(@intCast(pid), &status, 0, null)) == .INTR) {}
    try testing.expectEqual(@as(i32, 0), status);
}

test "mcp serves an allowlisted call over stdio" {
    var f: Fixture = undefined;
    try f.init("door-mcp");
    defer f.deinit();
    try f.link(f.double, "eb-local");
    const input =
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{}}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"eb-local_readiness\",\"arguments\":{}}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"eb-local_clean\"}}\n";
    const r = try f.run(&.{"mcp"}, input);
    try testing.expectEqual(proc.Term{ .exited = 0 }, r.term);
    try testing.expectEqualStrings("", r.stderr);
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, r.stdout, "\n"));
    try testing.expect(std.mem.find(u8, r.stdout, "\"text\":\"[eb-local][readiness]\\nextend=unset\\ndouble stderr\\n\"") != null);
    try testing.expect(std.mem.find(u8, r.stdout, "unknown tool") != null);
    try testing.expectEqual(proc.Term{ .exited = 1 }, (try f.run(&.{"mcp"}, "{")).term);
}
