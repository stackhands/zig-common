//! stackhands: runs one of five stackhands tools, or serves a fixed list of
//! their read-only commands over the Model Context Protocol on stdin and
//! stdout.
const std = @import("std");
const linux = std.os.linux;
const door = @import("frontdoor.zig");
const cli = @import("cli.zig");
const env = @import("env.zig");
const proc = @import("proc.zig");
const sys = @import("sys.zig");

/// Leave inherited signal dispositions alone.
/// A handler installed here would replace an inherited SIG_IGN, and `execve` would then reset those signals.
pub const std_options: std.Options = .{ .enable_segfault_handler = false, .signal_stack_size = null };

const help_text =
    \\Usage:
    \\  stackhands TOOL [ARGS...]
    \\  stackhands mcp
    \\  stackhands --help | --version
    \\
    \\TOOL is eb-local, eb-pipeline, eb-staged-rebuild, eessi-arch-guard or eb-keep-logs.
    \\mcp serves a fixed list of read-only commands over the Model Context Protocol on stdin and stdout.
    \\
;

var active_pgid = std.atomic.Value(i32).init(0);

fn onStop(sig: linux.SIG) callconv(.c) void {
    proc.killGroup(active_pgid.load(.seq_cst), .KILL);
    const dfl: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 };
    _ = linux.sigaction(sig, &dfl, null);
    _ = linux.kill(linux.getpid(), sig);
}

fn stopChildOnSignal() void {
    const act: linux.Sigaction = .{ .handler = .{ .handler = onStop }, .mask = linux.sigemptyset(), .flags = 0 };
    for ([_]linux.SIG{ .INT, .TERM, .HUP }) |sig| {
        var old: linux.Sigaction = undefined;
        _ = linux.sigaction(sig, null, &old);
        if (old.handler.handler != linux.SIG.IGN) _ = linux.sigaction(sig, &act, null);
    }
}

/// Dispatch to a tool or serve the Model Context Protocol.
pub fn main(init: std.process.Init.Minimal) u8 {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const all = init.args.toSlice(a) catch cli.die(door.program, "out of memory", .{});
    const args = a.alloc([]const u8, all.len -| 1) catch cli.die(door.program, "out of memory", .{});
    for (args, 0..) |*slot, i| slot.* = all[i + 1];
    const envp: proc.Envp = init.environ.block.slice.ptr;

    switch (door.parseCommand(args)) {
        .missing => {
            cli.put(2, help_text);
            return cli.usage_exit;
        },
        .help => return if (cli.writeOut(door.program, help_text)) 0 else 1,
        .version => return if (cli.writeOut(door.program, door.program ++ " " ++ door.version ++ "\n")) 0 else 1,
        .unknown => |word| {
            if (std.mem.eql(u8, word, "mcp")) cli.die(door.program, "mcp takes no arguments", .{});
            cli.die(door.program, "unknown tool '{s}'", .{word});
        },
        .mcp => {
            stopChildOnSignal();
            var runner: door.Runner = .{ .envp = envp, .pgid = &active_pgid };
            return door.serve(std.heap.page_allocator, 0, 1, &runner);
        },
        .run => |argv| {
            const path = env.Env.fromEnvp(envp).get("PATH");
            const exe = (door.locate(a, argv[0], path) catch cli.die(door.program, "out of memory", .{})) orelse {
                cli.err("stackhands: {s} was not found on PATH\n", .{argv[0]});
                return 127;
            };
            const e = door.exec(a, exe, argv, envp) catch cli.die(door.program, "out of memory", .{});
            cli.err("stackhands: cannot run {s} ({s})\n", .{ exe, sys.describeErrno(e) });
            return door.execFailure(e);
        },
    }
}
