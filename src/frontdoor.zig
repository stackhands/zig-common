//! The dispatcher and the stdio Model Context Protocol server behind the
//! stackhands program.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const fsx = @import("fsx.zig");
const proc = @import("proc.zig");
const env = @import("env.zig");
const json = @import("json.zig");
const pytext = @import("pytext.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

/// The name of the program.
pub const program = "stackhands";
/// The version that --version and the initialize result report.
pub const version = "0.1.0";

/// The programs that dispatch accepts, in the order --help lists them.
pub const tools = [_][]const u8{
    "eb-local",
    "eb-pipeline",
    "eb-staged-rebuild",
    "eessi-arch-guard",
    "eb-keep-logs",
};

/// What a command line asks for.
pub const Command = union(enum) {
    /// No argument was given.
    missing,
    help,
    version,
    mcp,
    /// The tool name followed by the arguments for that tool.
    run: []const []const u8,
    /// The first argument when it is refused, including mcp with further arguments.
    unknown: []const u8,
};

/// True when name is exactly one of tools.
pub fn knownTool(name: []const u8) bool {
    for (tools) |t| if (std.mem.eql(u8, t, name)) return true;
    return false;
}

/// Read the arguments after the program name.
pub fn parseCommand(args: []const []const u8) Command {
    if (args.len == 0) return .missing;
    const first = args[0];
    if (knownTool(first)) return .{ .run = args };
    if (std.mem.eql(u8, first, "-h") or std.mem.eql(u8, first, "--help")) return .help;
    if (std.mem.eql(u8, first, "--version")) return .version;
    if (std.mem.eql(u8, first, "mcp") and args.len == 1) return .mcp;
    return .{ .unknown = first };
}

/// The entries of path_env that start with /, joined by colons.
pub fn absolutePath(gpa: Allocator, path_env: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        if (dir.len == 0 or dir[0] != '/') continue;
        if (out.items.len != 0) try out.append(gpa, ':');
        try out.appendSlice(gpa, dir);
    }
    return out.toOwnedSlice(gpa);
}

/// The path of the first executable file named tool in the absolute
/// entries of path_env, skipping the running program itself.
pub fn locate(gpa: Allocator, tool: []const u8, path_env: ?[]const u8) Allocator.Error!?[]u8 {
    if (!knownTool(tool)) return null;
    const path = try absolutePath(gpa, path_env orelse return null);
    defer gpa.free(path);
    const self = fsx.statAt(fsx.cwd, "/proc/self/exe", true) catch null;
    var it = std.mem.splitScalar(u8, path, ':');
    while (it.next()) |dir| {
        const found = (try proc.which(gpa, tool, dir)) orelse continue;
        if (self) |s| {
            if (fsx.statAt(fsx.cwd, found, true)) |st| {
                if (st.dev == s.dev and st.ino == s.ino) {
                    gpa.free(found);
                    continue;
                }
            } else |_| {}
        }
        return found;
    }
    return null;
}

/// Replace this process with exe, returning the errno of `execve` when
/// that fails.
pub fn exec(gpa: Allocator, exe: []const u8, argv: []const []const u8, envp: proc.Envp) Allocator.Error!linux.E {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const zexe = try a.dupeSentinel(u8, exe, 0);
    const zargv = try a.allocSentinel(?[*:0]const u8, argv.len, null);
    for (argv, 0..) |arg, i| zargv[i] = (try a.dupeSentinel(u8, arg, 0)).ptr;
    return linux.errno(linux.execve(zexe.ptr, zargv.ptr, envp));
}

/// The exit status after a failed `execve`: 127 for ENOENT and 126
/// otherwise.
pub fn execFailure(e: linux.E) u8 {
    return if (e == .NOENT) 127 else 126;
}

/// One command that tools/call may run. argv is fixed and starts with the
/// tool name.
pub const Entry = struct {
    name: []const u8,
    argv: []const []const u8,
    description: []const u8,
};

/// Every command that tools/call may run.
pub const allowlist = [_]Entry{
    .{
        .name = "eb-local_readiness",
        .argv = &.{ "eb-local", "readiness" },
        .description = "Check the EESSI client mount and local-module precedence on MODULEPATH.",
    },
    .{
        .name = "eb-local_profiles",
        .argv = &.{ "eb-local", "profiles" },
        .description = "List the profiles that the eb-local configuration files define.",
    },
    .{
        .name = "eb-pipeline_schema",
        .argv = &.{ "eb-pipeline", "schema" },
        .description = "Print the reference of the eb-pipeline site file.",
    },
    .{
        .name = "eb-pipeline_targets",
        .argv = &.{ "eb-pipeline", "targets" },
        .description = "List the targets of the site file that EB_PIPELINE_SITE names.",
    },
    .{
        .name = "eb-staged-rebuild_status",
        .argv = &.{ "eb-staged-rebuild", "status" },
        .description = "Print the journals of the state root that EB_STAGED_REBUILD_STATE_ROOT names.",
    },
    .{
        .name = "eb-staged-rebuild_list",
        .argv = &.{ "eb-staged-rebuild", "list" },
        .description = "List the installations named in the journals under EB_STAGED_REBUILD_STATE_ROOT and their generations still on disk.",
    },
    .{
        .name = "eessi-arch-guard_check-mount",
        .argv = &.{ "eessi-arch-guard", "--check-mount" },
        .description = "Say whether the EESSI repository is on a CernVM-FS mount and whether the site module path precedes the EESSI module path on MODULEPATH.",
    },
    .{
        .name = "eessi-arch-guard_check-config",
        .argv = &.{ "eessi-arch-guard", "--check-config" },
        .description = "Report the lines of the eessi-arch-guard configuration that the guard or the site package ignores or refuses.",
    },
    .{
        .name = "eb-keep-logs_why",
        .argv = &.{ "eb-keep-logs", "why", "--latest" },
        .description = "Say why the builds in the newest run under the working directory failed.",
    },
    .{
        .name = "eb-keep-logs_failures",
        .argv = &.{ "eb-keep-logs", "failures" },
        .description = "List the failed builds in the runs under the working directory.",
    },
};

/// The allowlist entry named exactly name.
pub fn lookup(name: []const u8) ?*const Entry {
    for (&allowlist) |*e| if (std.mem.eql(u8, e.name, name)) return e;
    return null;
}

/// The variable that Runner leaves out of a child's environment, because a
/// value other than empty or 0 turns every eb-local argument into an
/// EasyBuild argument.
pub const dropped_variable = "EB_LOCAL_EESSI_EXTEND";

/// envp without any entry for dropped_variable.
pub fn childEnv(a: Allocator, envp: proc.Envp) Allocator.Error!proc.Envp {
    const entries = env.Env.fromEnvp(envp).entries;
    const block = try a.allocSentinel(?[*:0]const u8, entries.len, null);
    var n: usize = 0;
    for (entries) |p| {
        if (std.mem.startsWith(u8, std.mem.span(p), dropped_variable ++ "=")) continue;
        block[n] = p;
        n += 1;
    }
    block[n] = null;
    return block.ptr;
}

/// The longest JSON-RPC message in bytes, without its line feed.
pub const max_message: usize = 64 * 1024;

/// One framed message.
pub const Frame = union(enum) {
    line: []const u8,
    too_long,
};

/// Splits a byte stream into lines of at most limit bytes. The bytes of a
/// longer line are dropped up to its line feed.
pub const Framer = struct {
    limit: usize = max_message,
    buf: std.ArrayList(u8) = .empty,
    /// The last finished line. `clearRetainingCapacity` overwrites the
    /// bytes it clears, so the line moves here and stays until the next call.
    held: std.ArrayList(u8) = .empty,
    dropping: bool = false,

    /// Free the buffers.
    pub fn deinit(f: *Framer, gpa: Allocator) void {
        f.buf.deinit(gpa);
        f.held.deinit(gpa);
    }

    /// True when bytes after the last line feed are pending.
    pub fn pending(f: *const Framer) bool {
        return f.dropping or f.buf.items.len != 0;
    }

    /// Consume bytes from input up to and including the next line feed.
    /// used is set to the number of bytes consumed. A returned line is
    /// valid until the next call.
    pub fn next(f: *Framer, gpa: Allocator, input: []const u8, used: *usize) Allocator.Error!?Frame {
        const end = std.mem.findScalar(u8, input, '\n');
        const part = input[0 .. end orelse input.len];
        used.* = if (end) |e| e + 1 else input.len;
        if (!f.dropping) {
            if (part.len > f.limit - f.buf.items.len) {
                f.dropping = true;
                f.buf.clearRetainingCapacity();
            } else {
                try f.buf.appendSlice(gpa, part);
            }
        }
        if (end == null) return null;
        if (f.dropping) {
            f.dropping = false;
            return .too_long;
        }
        f.held.clearRetainingCapacity();
        const List = std.ArrayList(u8);
        std.mem.swap(List, &f.buf, &f.held);
        return .{ .line = f.held.items };
    }
};

/// The bounds on one command that tools/call runs.
pub const Limits = struct {
    stdout: usize = 1 << 20,
    stderr: usize = 64 * 1024,
    timeout_ms: u32 = 30_000,
    grace_ms: u32 = 2_000,
};

/// How one command ended.
pub const Outcome = union(enum) {
    done: proc.Result,
    not_found,
    too_long,
    timed_out,
    failed: []const u8,
};

/// Runs an allowlist entry with the tool found on the PATH of envp.
pub const Runner = struct {
    envp: proc.Envp,
    limits: Limits = .{},
    pgid: ?*std.atomic.Value(i32) = null,

    /// Run entry. The output of a done outcome comes from a.
    pub fn run(r: *Runner, a: Allocator, entry: *const Entry) Allocator.Error!Outcome {
        const exe = (try locate(a, entry.argv[0], env.Env.fromEnvp(r.envp).get("PATH"))) orelse return .not_found;
        const res = proc.run(a, exe, entry.argv, try childEnv(a, r.envp), .{
            .stdout_limit = r.limits.stdout,
            .stdout_overflow = .fail,
            .stderr_limit = r.limits.stderr + 1,
            .timeout_ms = r.limits.timeout_ms,
            .grace_ms = r.limits.grace_ms,
            .new_session = true,
            .end_with_leader = true,
            .exec_error = true,
            .pgid_out = r.pgid,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => return .too_long,
            error.TimedOut => return .timed_out,
            else => return .{ .failed = @errorName(err) },
        };
        if (res.stderr.len > r.limits.stderr) return .too_long;
        return .{ .done = res };
    }
};

/// The protocol versions initialize accepts, newest first.
pub const protocol_versions = [_][]const u8{ "2025-11-25", "2025-06-18", "2024-11-05" };

/// The requested version when it is supported, otherwise the newest.
pub fn negotiate(requested: []const u8) []const u8 {
    for (protocol_versions) |v| if (std.mem.eql(u8, v, requested)) return v;
    return protocol_versions[0];
}

const parse_error = -32700;
const invalid_request = -32600;
const method_not_found = -32601;
const invalid_params = -32602;
const not_initialized = -32002;

const Out = struct {
    a: Allocator,
    buf: std.ArrayList(u8) = .empty,

    fn raw(o: *Out, s: []const u8) Allocator.Error!void {
        try o.buf.appendSlice(o.a, s);
    }

    fn str(o: *Out, s: []const u8) Allocator.Error!void {
        try json.writeCacheString(&o.buf, o.a, s);
    }

    fn int(o: *Out, n: i64) Allocator.Error!void {
        try o.buf.print(o.a, "{d}", .{n});
    }

    fn open(o: *Out, id: ?Value) Allocator.Error!void {
        try o.raw("{\"jsonrpc\":\"2.0\",\"id\":");
        if (id) |v| switch (v) {
            .string => |s| try o.str(s),
            .number_string => |s| try o.raw(s),
            else => try o.raw("null"),
        } else try o.raw("null");
    }

    fn result(o: *Out, id: Value) Allocator.Error!void {
        try o.open(id);
        try o.raw(",\"result\":");
    }

    fn close(o: *Out) Allocator.Error![]const u8 {
        try o.raw("}\n");
        return o.buf.items;
    }
};

fn errorReply(a: Allocator, id: ?Value, code: i64, message: []const u8) Allocator.Error![]const u8 {
    var o: Out = .{ .a = a };
    try o.open(id);
    try o.raw(",\"error\":{\"code\":");
    try o.int(code);
    try o.raw(",\"message\":");
    try o.str(message);
    try o.raw("}");
    return o.close();
}

fn textReply(a: Allocator, id: Value, text: []const u8, is_error: bool) Allocator.Error![]const u8 {
    var o: Out = .{ .a = a };
    try o.result(id);
    try o.raw("{\"content\":[{\"type\":\"text\",\"text\":");
    try o.str(try pytext.decodeReplace(a, text));
    try o.raw(if (is_error) "}],\"isError\":true}" else "}],\"isError\":false}");
    return o.close();
}

fn stringField(obj: ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn validId(v: Value) bool {
    return switch (v) {
        .string => true,
        .number_string => |s| std.json.isNumberFormattedLikeAnInteger(s),
        else => false,
    };
}

/// The state of one Model Context Protocol session.
pub const Session = struct {
    initialized: bool = false,

    /// Answer one frame. The reply is one line ending in a line feed, or
    /// null when the frame gets no reply. runner.run(a, entry) runs an
    /// allowlisted command. The reply comes from a.
    pub fn handle(s: *Session, a: Allocator, frame: Frame, runner: anytype) Allocator.Error!?[]const u8 {
        const line = switch (frame) {
            .too_long => return try errorReply(a, null, invalid_request, "message exceeds the size limit"),
            .line => |l| l,
        };
        if (line.len > max_message) return try errorReply(a, null, invalid_request, "message exceeds the size limit");
        if (std.mem.trim(u8, line, " \t\r").len == 0) return null;
        const msg = std.json.parseFromSliceLeaky(Value, a, line, .{ .parse_numbers = false }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return try errorReply(a, null, parse_error, "parse error"),
        };
        if (msg != .object) return try errorReply(a, null, invalid_request, "invalid request");
        const obj = msg.object;
        const id = obj.get("id");
        if (id) |v| if (!validId(v)) return try errorReply(a, null, invalid_request, "invalid request");
        const rpc = stringField(obj, "jsonrpc") orelse "";
        const method = stringField(obj, "method");
        if (!std.mem.eql(u8, rpc, "2.0") or method == null) return try errorReply(a, id, invalid_request, "invalid request");
        const rid = id orelse return null;
        const m = method.?;
        var params: ObjectMap = .empty;
        if (obj.get("params")) |p| {
            if (p != .object) return try errorReply(a, rid, invalid_params, "params must be an object");
            params = p.object;
        }

        if (std.mem.eql(u8, m, "ping")) {
            var o: Out = .{ .a = a };
            try o.result(rid);
            try o.raw("{}");
            return try o.close();
        }
        if (std.mem.eql(u8, m, "initialize")) {
            if (s.initialized) return try errorReply(a, rid, invalid_request, "already initialized");
            const requested = stringField(params, "protocolVersion") orelse
                return try errorReply(a, rid, invalid_params, "protocolVersion is required");
            s.initialized = true;
            var o: Out = .{ .a = a };
            try o.result(rid);
            try o.raw("{\"protocolVersion\":");
            try o.str(negotiate(requested));
            try o.raw(",\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"" ++ program ++ "\",\"version\":\"" ++ version ++ "\"}}");
            return try o.close();
        }
        const is_list = std.mem.eql(u8, m, "tools/list");
        const is_call = std.mem.eql(u8, m, "tools/call");
        if (!is_list and !is_call) return try errorReply(a, rid, method_not_found, "method not found");
        if (!s.initialized) return try errorReply(a, rid, not_initialized, "server not initialized");
        if (is_list) return try listReply(a, rid);
        return try callReply(a, rid, params, runner);
    }
};

fn listReply(a: Allocator, id: Value) Allocator.Error![]const u8 {
    var o: Out = .{ .a = a };
    try o.result(id);
    try o.raw("{\"tools\":[");
    for (allowlist, 0..) |e, i| {
        if (i != 0) try o.raw(",");
        try o.raw("{\"name\":");
        try o.str(e.name);
        try o.raw(",\"description\":");
        try o.str(e.description);
        try o.raw(",\"inputSchema\":{\"type\":\"object\",\"properties\":{},\"additionalProperties\":false},\"annotations\":{\"readOnlyHint\":true}}");
    }
    try o.raw("]}");
    return o.close();
}

fn callReply(a: Allocator, id: Value, params: ObjectMap, runner: anytype) Allocator.Error![]const u8 {
    for (params.keys()) |k| {
        if (!std.mem.eql(u8, k, "name") and !std.mem.eql(u8, k, "arguments") and !std.mem.eql(u8, k, "_meta"))
            return errorReply(a, id, invalid_params, "unknown parameter");
    }
    const name = stringField(params, "name") orelse return errorReply(a, id, invalid_params, "name is required");
    const entry = lookup(name) orelse return errorReply(a, id, invalid_params, "unknown tool");
    if (params.get("arguments")) |args| {
        if (args != .object) return errorReply(a, id, invalid_params, "arguments must be an object");
        if (args.object.count() != 0) return errorReply(a, id, invalid_params, "this tool takes no arguments");
    }
    const outcome: Outcome = try runner.run(a, entry);
    const tool = entry.argv[0];
    switch (outcome) {
        .done => |res| {
            const code = res.term.code();
            var text: std.ArrayList(u8) = .empty;
            try text.appendSlice(a, res.stdout);
            if (res.stderr.len != 0) {
                if (text.items.len != 0 and text.items[text.items.len - 1] != '\n') try text.append(a, '\n');
                try text.appendSlice(a, res.stderr);
            }
            if (code != 0) {
                if (text.items.len != 0 and text.items[text.items.len - 1] != '\n') try text.append(a, '\n');
                try text.print(a, "{s} exited with status {d}\n", .{ tool, code });
            }
            return textReply(a, id, text.items, code != 0);
        },
        .not_found => return textReply(a, id, try a.print("{s} was not found on PATH", .{tool}), true),
        .too_long => return textReply(a, id, try a.print("{s} wrote more output than the limit", .{tool}), true),
        .timed_out => return textReply(a, id, try a.print("{s} ran past the time limit", .{tool}), true),
        .failed => |why| return textReply(a, id, try a.print("cannot run {s} ({s})", .{ tool, why }), true),
    }
}

/// Serve frames from in_fd until end of file, writing replies to out_fd.
/// Returns 0 at a clean end of file and 1 on a read or write error, when
/// memory runs out, or when the input ends inside a line.
pub fn serve(gpa: Allocator, in_fd: sys.fd_t, out_fd: sys.fd_t, runner: anytype) u8 {
    var framer: Framer = .{};
    defer framer.deinit(gpa);
    var session: Session = .{};
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var chunk: [16 * 1024]u8 = undefined;
    while (true) {
        const n = sys.read(in_fd, &chunk) catch return 1;
        if (n == 0) return if (framer.pending()) 1 else 0;
        var rest: []const u8 = chunk[0..n];
        while (rest.len != 0) {
            var used: usize = 0;
            const frame = framer.next(gpa, rest, &used) catch return 1;
            rest = rest[used..];
            const f = frame orelse continue;
            _ = arena_state.reset(.free_all);
            const reply = (session.handle(arena_state.allocator(), f, runner) catch return 1) orelse continue;
            const saved = sys.ignorePipeSignal();
            defer saved.restore();
            sys.writeAll(out_fd, reply) catch return 1;
        }
    }
}
