//! Direct, shell-free Lmod invocation via `<lmod> python <op> ...` and
//! `<lmod> --terse avail`.
//!
//! Lmod's `python` output mode emits structured `os.environ["K"] = "V"` and
//! `del os.environ["K"]` statements with Lua `%q` string escaping. Parsing
//! that output directly in Zig avoids spawning `/bin/sh` or `bash`, writing
//! temporary `apply.sh` / `fragment.sh` files, or running `eval`/`source`
//! on module output.
const std = @import("std");
const env_mod = @import("env.zig");
const fsx = @import("fsx.zig");
const proc = @import("proc.zig");

const Allocator = std.mem.Allocator;

/// One environment variable mutation emitted by `lmod python <op>`.
pub const Change = struct {
    name: []const u8,
    /// `null` means `del os.environ[name]` (unset).
    value: ?[]const u8,
};

/// Result of running a single Lmod operation via `runOp`.
pub const OpResult = struct {
    term: proc.Term,
    /// Parsed environment mutations from stdout, in emission order.
    changes: []Change,
    /// Captured stderr (diagnostic messages or terse output).
    stderr: []u8,
    /// True if the process exited non-zero OR emitted `__LMOD_LAST_ERROR`
    /// with a non-empty value (or any set value).
    failed: bool,

    pub fn deinit(r: OpResult, gpa: Allocator) void {
        for (r.changes) |c| {
            gpa.free(c.name);
            if (c.value) |v| gpa.free(v);
        }
        gpa.free(r.changes);
        gpa.free(r.stderr);
    }
};

pub const RunOptions = struct {
    stdout_limit: usize = 16 << 20,
    stderr_limit: usize = 256 << 10,
    timeout_ms: ?u32 = 300_000,
};

fn quoted(a: Allocator, text: []const u8, pos: *usize) Allocator.Error!?[]u8 {
    if (pos.* >= text.len) return null;
    const q = text[pos.*];
    if (q != '"' and q != '\'') return null;
    var out: std.ArrayList(u8) = .empty;
    // `null` is not an error. `toOwnedSlice` empties the list before returning.
    defer out.deinit(a);
    var i = pos.* + 1;
    while (i < text.len) : (i += 1) {
        const ch = text[i];
        if (ch == '\\') {
            i += 1;
            if (i >= text.len) return null;
            if (std.ascii.isDigit(text[i])) {
                // Lua %q emits decimal byte escapes (\9, \009, etc.), up to 3 digits.
                var v: u16 = 0;
                var n: usize = 0;
                while (n < 3 and i < text.len and std.ascii.isDigit(text[i])) : (n += 1) {
                    v = v * 10 + (text[i] - '0');
                    i += 1;
                }
                if (v > 255) return null;
                i -= 1;
                try out.append(a, @intCast(v));
            } else {
                try out.append(a, switch (text[i]) {
                    'a' => 0x07,
                    'b' => 0x08,
                    'f' => 0x0c,
                    'n' => '\n',
                    'r' => '\r',
                    't' => '\t',
                    'v' => 0x0b,
                    else => text[i],
                });
            }
        } else if (ch == q) {
            pos.* = i + 1;
            return try out.toOwnedSlice(a);
        } else {
            try out.append(a, ch);
        }
    }
    return null;
}

fn skipSpaces(text: []const u8, pos: *usize) void {
    while (pos.* < text.len and (text[pos.*] == ' ' or text[pos.*] == '\t')) pos.* += 1;
}

fn expect(text: []const u8, pos: *usize, word: []const u8) bool {
    if (!std.mem.startsWith(u8, text[pos.*..], word)) return false;
    pos.* += word.len;
    return true;
}

/// Parse the environment variable changes in `lmod python` stdout, in order.
/// Unrecognized statements (e.g., `import os`, `os.chdir(...)`, comments)
/// are skipped up to the end of their line.
pub fn parsePython(a: Allocator, text: []const u8) Allocator.Error![]Change {
    var out: std.ArrayList(Change) = .empty;
    errdefer {
        for (out.items) |c| {
            a.free(c.name);
            if (c.value) |v| a.free(v);
        }
        out.deinit(a);
    }
    var pos: usize = 0;
    while (pos < text.len) {
        const line_start = pos;
        const del = expect(text, &pos, "del os.environ[");
        const set = !del and expect(text, &pos, "os.environ[");
        parsed: {
            if (!del and !set) break :parsed;
            const name = (try quoted(a, text, &pos)) orelse break :parsed;
            errdefer a.free(name);
            if (!expect(text, &pos, "]")) {
                a.free(name);
                break :parsed;
            }
            if (del) {
                try out.append(a, .{ .name = name, .value = null });
            } else {
                skipSpaces(text, &pos);
                if (!expect(text, &pos, "=")) {
                    a.free(name);
                    break :parsed;
                }
                skipSpaces(text, &pos);
                const value = (try quoted(a, text, &pos)) orelse {
                    a.free(name);
                    break :parsed;
                };
                errdefer a.free(value);
                try out.append(a, .{ .name = name, .value = value });
            }
        }
        if (pos == line_start or (pos < text.len and text[pos] != '\n' and text[pos] != ';')) {
            pos = if (std.mem.indexOfScalarPos(u8, text, pos, '\n')) |nl| nl + 1 else text.len;
        } else {
            while (pos < text.len and (text[pos] == ';' or text[pos] == '\n')) pos += 1;
        }
    }
    return out.toOwnedSlice(a);
}

/// Apply parsed Lmod changes to an `env.Builder`. Returns true if any change
/// set `__LMOD_LAST_ERROR` (or `_ModuleTable_`-incompatible error signal).
pub fn applyChanges(builder: *env_mod.Builder, changes: []const Change) Allocator.Error!bool {
    var has_error = false;
    for (changes) |c| {
        if (std.mem.eql(u8, c.name, "__LMOD_LAST_ERROR") and c.value != null) {
            has_error = true;
        }
        if (c.value) |v| {
            try builder.set(c.name, v);
        } else {
            builder.unset(c.name);
        }
    }
    return has_error;
}

/// Locate the Lmod executable from `LMOD_CMD`, `LMOD_DIR`, standard site
/// paths, or `PATH`. Returns an owned absolute path, or `null` if not found.
pub fn findCmd(gpa: Allocator, e: env_mod.Env) Allocator.Error!?[]u8 {
    if (e.get("LMOD_CMD")) |cmd| {
        if (cmd.len > 0) {
            if (try proc.resolveExecutable(gpa, cmd, e.get("PATH"))) |resolved| {
                return resolved;
            }
        }
    }
    if (e.get("LMOD_DIR")) |dir| {
        if (dir.len > 0) {
            const candidate = try std.fmt.allocPrint(gpa, "{s}/lmod", .{dir});
            defer gpa.free(candidate);
            if (try proc.resolveExecutable(gpa, candidate, null)) |resolved| {
                return resolved;
            }
        }
    }
    const candidates = [_][]const u8{
        "/usr/share/lmod/lmod/libexec/lmod",
        "/usr/libexec/lmod",
    };
    for (candidates) |cand| {
        if (fsx.statAt(fsx.cwd, cand, true)) |st| {
            if (st.isReg() and (st.mode & 0o111) != 0) {
                return try gpa.dupe(u8, cand);
            }
        } else |_| {}
    }
    return proc.resolveExecutable(gpa, "lmod", e.get("PATH"));
}

/// Invoke `<lmod_cmd> python <subcmd> <args...>` directly via `proc.run`
/// (zero shell) and return parsed environment mutations plus stderr.
/// Does NOT mutate `builder`; call `applyChanges` if desired.
pub fn runOp(
    gpa: Allocator,
    lmod_cmd: []const u8,
    envp: proc.Envp,
    subcmd: []const u8,
    args: []const []const u8,
    opts: RunOptions,
) proc.Error!OpResult {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.ensureTotalCapacity(gpa, 3 + args.len);
    argv.appendAssumeCapacity(lmod_cmd);
    argv.appendAssumeCapacity("python");
    argv.appendAssumeCapacity(subcmd);
    argv.appendSliceAssumeCapacity(args);

    const r = try proc.run(gpa, lmod_cmd, argv.items, envp, .{
        .stdout_limit = opts.stdout_limit,
        .stderr_limit = opts.stderr_limit,
        .timeout_ms = opts.timeout_ms,
        .exec_error = true,
    });
    defer gpa.free(r.stdout);
    errdefer gpa.free(r.stderr);

    const changes = try parsePython(gpa, r.stdout);
    var has_err = r.term.code() != 0;
    for (changes) |c| {
        if (std.mem.eql(u8, c.name, "__LMOD_LAST_ERROR") and c.value != null) {
            has_err = true;
        }
    }
    return .{
        .term = r.term,
        .changes = changes,
        .stderr = r.stderr,
        .failed = has_err,
    };
}

/// Run `<lmod_cmd> python <subcmd> <args...>` and apply the resulting
/// environment mutations directly to `builder`.
pub fn applyOp(
    gpa: Allocator,
    lmod_cmd: []const u8,
    builder: *env_mod.Builder,
    subcmd: []const u8,
    args: []const []const u8,
    opts: RunOptions,
) proc.Error!OpResult {
    const envp = try builder.envp();
    const res = try runOp(gpa, lmod_cmd, envp, subcmd, args, opts);
    _ = try applyChanges(builder, res.changes);
    return res;
}

/// Run `<lmod_cmd> --terse avail [args...]` directly without a shell.
/// Note: Lmod writes `avail` output to stderr (not stdout), so callers
/// typically inspect `result.stderr` (or both).
pub fn terseAvail(
    gpa: Allocator,
    lmod_cmd: []const u8,
    envp: proc.Envp,
    args: []const []const u8,
    opts: RunOptions,
) proc.Error!proc.Result {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.ensureTotalCapacity(gpa, 4 + args.len);
    argv.appendAssumeCapacity(lmod_cmd);
    argv.appendAssumeCapacity("bash");
    argv.appendAssumeCapacity("--terse");
    argv.appendAssumeCapacity("avail");
    argv.appendSliceAssumeCapacity(args);

    return proc.run(gpa, lmod_cmd, argv.items, envp, .{
        .stdout_limit = opts.stdout_limit,
        .stderr_limit = opts.stderr_limit,
        .timeout_ms = opts.timeout_ms,
        .exec_error = true,
    });
}

test "parsePython reads sets, removals, and Lua %q escapes" {
    const gpa = std.testing.allocator;
    const text =
        \\import os
        \\os.environ["EBROOTGCC"] = "/cvmfs/r/versions/v/software/GCC/15.2.0";
        \\del os.environ["OLD"];
        \\os.environ['Q'] = 'say \'hi\'';
        \\os.environ["__LMOD_LAST_ERROR"] = "two\
        \\lines";
        \\garbage
        \\os.environ["LAST"] = "x";
        \\os.environ["CTL"] = "a\9b\0091\r\\";
        \\
    ;
    const got = try parsePython(gpa, text);
    defer {
        for (got) |c| {
            gpa.free(c.name);
            if (c.value) |v| gpa.free(v);
        }
        gpa.free(got);
    }
    try std.testing.expectEqual(@as(usize, 6), got.len);
    try std.testing.expectEqualStrings("EBROOTGCC", got[0].name);
    try std.testing.expectEqualStrings("/cvmfs/r/versions/v/software/GCC/15.2.0", got[0].value.?);
    try std.testing.expectEqualStrings("OLD", got[1].name);
    try std.testing.expect(got[1].value == null);
    try std.testing.expectEqualStrings("say 'hi'", got[2].value.?);
    try std.testing.expectEqualStrings("two\nlines", got[3].value.?);
    try std.testing.expectEqualStrings("LAST", got[4].name);
    try std.testing.expectEqualStrings("a\tb\t1\r\\", got[5].value.?);
}

test "parsePython frees a quote it cannot finish" {
    const gpa = std.testing.allocator;
    const rejected = [_][]const u8{
        "del os.environ[\"H",
        "os.environ[\"PATH\"] = \"/bin",
        "os.environ[\"A\"] = \"\\",
        "os.environ[\"N\"] = \"\\999\"",
        "os.environ[\"\\999\"] = \"x\"",
    };
    for (rejected) |text| {
        const got = try parsePython(gpa, text);
        defer {
            for (got) |c| {
                gpa.free(c.name);
                if (c.value) |v| gpa.free(v);
            }
            gpa.free(got);
        }
        try std.testing.expectEqual(@as(usize, 0), got.len);
    }
    const kept = try parsePython(gpa, "os.environ[\"PATH\"] = \"/bin\"\ndel os.environ[\"HO");
    defer {
        for (kept) |c| {
            gpa.free(c.name);
            if (c.value) |v| gpa.free(v);
        }
        gpa.free(kept);
    }
    try std.testing.expectEqual(@as(usize, 1), kept.len);
    try std.testing.expectEqualStrings("PATH", kept[0].name);
    try std.testing.expectEqualStrings("/bin", kept[0].value.?);
}

test "applyChanges mutates env.Builder and flags __LMOD_LAST_ERROR" {
    const gpa = std.testing.allocator;
    var b = env_mod.Builder.init(gpa);
    defer b.deinit();
    try b.set("OLD", "1");
    try b.set("KEEP", "yes");

    const changes = try parsePython(gpa,
        \\os.environ["NEW"] = "val";
        \\del os.environ["OLD"];
        \\
    );
    defer {
        for (changes) |c| {
            gpa.free(c.name);
            if (c.value) |v| gpa.free(v);
        }
        gpa.free(changes);
    }
    try std.testing.expect(!try applyChanges(&b, changes));
    try std.testing.expectEqualStrings("val", b.get("NEW").?);
    try std.testing.expect(b.get("OLD") == null);
    try std.testing.expectEqualStrings("yes", b.get("KEEP").?);

    const err_changes = try parsePython(gpa, "os.environ[\"__LMOD_LAST_ERROR\"] = \"not found\";\n");
    defer {
        for (err_changes) |c| {
            gpa.free(c.name);
            if (c.value) |v| gpa.free(v);
        }
        gpa.free(err_changes);
    }
    try std.testing.expect(try applyChanges(&b, err_changes));
}
