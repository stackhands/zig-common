//! Stand-in for a tool in the tests of the stackhands program.
const std = @import("std");
const linux = std.os.linux;
const cli = @import("cli.zig");
const env = @import("env.zig");
const sys = @import("sys.zig");

/// Leave inherited signal dispositions and the signal stack alone, so a dispatch test can observe them.
pub const std_options: std.Options = .{ .enable_segfault_handler = false, .signal_stack_size = null };

fn ignored(sig: linux.SIG) bool {
    var cur: linux.Sigaction = undefined;
    _ = linux.sigaction(sig, null, &cur);
    return cur.handler.handler == linux.SIG.IGN;
}

/// Act as the first argument selects. Any other argument echoes argv, one
/// variable and stdin.
pub fn main(init: std.process.Init.Minimal) u8 {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const a = arena_state.allocator();
    const all = init.args.toSlice(a) catch return 99;
    const mode: []const u8 = if (all.len > 1) all[1] else "";
    if (std.mem.eql(u8, mode, "exit")) return 42;
    if (std.mem.eql(u8, mode, "kill")) {
        _ = linux.kill(linux.getpid(), .KILL);
        return 98;
    }
    if (std.mem.eql(u8, mode, "state")) {
        var mask = linux.sigemptyset();
        _ = linux.sigprocmask(linux.SIG.BLOCK, null, &mask);
        var lim: linux.rlimit = undefined;
        _ = linux.getrlimit(.STACK, &lim);
        const ok = ignored(.SEGV) and ignored(.USR1) and linux.sigismember(&mask, .USR2) and lim.cur == 4 << 20;
        return if (ok) 0 else 97;
    }
    for (all) |arg| cli.print(1, "[{s}]", .{arg});
    cli.put(1, "\n");
    const e = env.Env.fromEnvp(init.environ.block.slice.ptr);
    cli.print(1, "extend={s}\n", .{e.get("EB_LOCAL_EESSI_EXTEND") orelse "unset"});
    var buf: [256]u8 = undefined;
    while (true) {
        const n = sys.read(0, &buf) catch return 96;
        if (n == 0) break;
        cli.put(1, buf[0..n]);
    }
    cli.put(2, "double stderr\n");
    return 0;
}
