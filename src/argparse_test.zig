const std = @import("std");
const argparse = @import("argparse.zig");

const probe_spec: argparse.CommandSpec = .{
    .prog = "demo probe",
    .usage = "usage: demo probe [-h] [--path PATH] [--json]\n",
    .help = "usage: demo probe [-h] [--path PATH] [--json]\n\noptions:\n  -h, --help\n",
    .options = &.{
        .{ .name = "path", .kind = .value },
        .{ .name = "json", .kind = .flag },
    },
};

const resolve_spec: argparse.CommandSpec = .{
    .prog = "demo resolve",
    .usage = "usage: demo resolve [-h] module\n",
    .help = "usage: demo resolve [-h] module\n",
    .positionals = &.{.{ .name = "module", .arity = .required_one }},
};

const status_spec: argparse.CommandSpec = .{
    .prog = "demo status",
    .usage = "usage: demo status [-h] --state-root STATE_ROOT [--json] [run_id]\n",
    .help = "usage: demo status [-h] --state-root STATE_ROOT [--json] [run_id]\n",
    .options = &.{
        .{ .name = "state-root", .kind = .value, .required = true },
        .{ .name = "json", .kind = .flag },
    },
    .positionals = &.{.{ .name = "run_id", .arity = .optional_one }},
};

const run_spec: argparse.CommandSpec = .{
    .prog = "demo run",
    .usage = "usage: demo run [-h] [--module MODULE] [--dry-run] ...\n",
    .help = "usage: demo run [-h] [--module MODULE] [--dry-run] ...\n",
    .options = &.{
        .{ .name = "module", .kind = .append },
        .{ .name = "dry-run", .kind = .flag },
    },
    .positionals = &.{.{ .name = "eb_args", .arity = .remainder }},
};

const top_spec: argparse.CommandSpec = .{
    .prog = "demo",
    .usage = "usage: demo [-h] [--version] {probe,resolve,status,run} ...\n",
    .help = "usage: demo [-h] [--version] {probe,resolve,status,run} ...\n",
    .version = "demo 1.0.0\n",
    .subcommands = &.{
        .{ .name = "probe", .command = &probe_spec },
        .{ .name = "resolve", .command = &resolve_spec },
        .{ .name = "status", .command = &status_spec },
        .{ .name = "run", .command = &run_spec },
    },
};

const short_spec: argparse.CommandSpec = .{
    .prog = "short",
    .usage = "usage: short [-h] [-a] [-b] [-o OUT] [pos]\n",
    .help = "usage: short [-h] [-a] [-b] [-o OUT] [pos]\n",
    .options = &.{
        .{ .name = "alpha", .short = 'a', .kind = .flag },
        .{ .name = "beta", .short = 'b', .kind = .flag },
        .{ .name = "out", .short = 'o', .kind = .value },
    },
    .positionals = &.{.{ .name = "pos", .arity = .optional_one }},
};

test "optionLike classifies negative numbers and spaced dash tokens under py314 and never" {
    try std.testing.expect(!argparse.optionLike("", .py314));
    try std.testing.expect(!argparse.optionLike("-", .py314));
    try std.testing.expect(!argparse.optionLike("-0", .py314));
    try std.testing.expect(!argparse.optionLike("-1", .py314));
    try std.testing.expect(!argparse.optionLike("-.5", .py314));
    try std.testing.expect(!argparse.optionLike("-1e3", .py314));
    try std.testing.expect(!argparse.optionLike("-foo bar", .py314));
    try std.testing.expect(!argparse.optionLike("--bogus=-a b", .py314));
    try std.testing.expect(argparse.optionLike("--", .py314));
    try std.testing.expect(argparse.optionLike("-a", .py314));
    try std.testing.expect(argparse.optionLike("-.a", .py314));
    try std.testing.expect(argparse.optionLike("--1", .py314));

    try std.testing.expect(!argparse.optionLike("", .never));
    try std.testing.expect(argparse.optionLike("-", .never));
    try std.testing.expect(argparse.optionLike("-5", .never));
    try std.testing.expect(argparse.optionLike("-.5", .never));
    try std.testing.expect(!argparse.optionLike("5", .never));
}

test "contract 1: abbreviations, prefix matching, and ambiguity order" {
    const gpa = std.testing.allocator;

    // Unique prefixes of --help and --version
    {
        var out = try argparse.parse(gpa, &top_spec, &.{"--he"});
        defer out.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), out.action_done.exit_code);
        try std.testing.expectEqualStrings(top_spec.help, out.action_done.stdout_text);
    }
    {
        var out = try argparse.parse(gpa, &top_spec, &.{"--ver"});
        defer out.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), out.action_done.exit_code);
        try std.testing.expectEqualStrings("demo 1.0.0\n", out.action_done.stdout_text);
    }
    // Ambiguous --= lists full raw token and --help first
    {
        var out = try argparse.parse(gpa, &top_spec, &.{"--=foo"});
        defer out.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 2), out.usage_error.exit_code);
        try std.testing.expectEqualStrings("ambiguous option: --=foo could match --help, --version", out.usage_error.message);
    }
    // Subcommand unique abbreviation
    {
        var out = try argparse.parse(gpa, &top_spec, &.{ "probe", "--p", "/tmp", "--j" });
        defer out.deinit(gpa);
        const sub = out.ok.subcommand().?;
        try std.testing.expectEqualStrings("/tmp", sub.value("path").?);
        try std.testing.expect(sub.seen("json"));
    }
}

test "contract 2: --opt=value vs --opt value, ignored explicit arg, expected one argument" {
    const gpa = std.testing.allocator;

    {
        var out = try argparse.parse(gpa, &top_spec, &.{ "probe", "--path=-a b" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("-a b", out.ok.subcommand().?.value("path").?);
    }
    {
        var out = try argparse.parse(gpa, &top_spec, &.{ "probe", "--json=1" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("argument --json: ignored explicit argument '1'", out.usage_error.message);
    }
    {
        var out = try argparse.parse(gpa, &top_spec, &.{ "probe", "--help=1" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("argument -h/--help: ignored explicit argument '1'", out.usage_error.message);
    }
    {
        var out = try argparse.parse(gpa, &top_spec, &.{"--version=1"});
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("argument --version: ignored explicit argument '1'", out.usage_error.message);
    }
    {
        var out = try argparse.parse(gpa, &top_spec, &.{ "probe", "--path" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("argument --path: expected one argument", out.usage_error.message);
    }
    {
        var out = try argparse.parse(gpa, &top_spec, &.{ "probe", "--path", "--json" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("argument --path: expected one argument", out.usage_error.message);
    }
}

test "contract 3: short option clustering and -h clusters" {
    const gpa = std.testing.allocator;

    {
        var out = try argparse.parse(gpa, &short_spec, &.{ "-ab", "-o=val" });
        defer out.deinit(gpa);
        try std.testing.expect(out.ok.seen("alpha"));
        try std.testing.expect(out.ok.seen("beta"));
        try std.testing.expectEqualStrings("val", out.ok.value("out").?);
    }
    {
        var out = try argparse.parse(gpa, &short_spec, &.{"-ao=val"});
        defer out.deinit(gpa);
        try std.testing.expect(out.ok.seen("alpha"));
        try std.testing.expectEqualStrings("val", out.ok.value("out").?);
    }
    {
        var out = try argparse.parse(gpa, &short_spec, &.{"-aoval"});
        defer out.deinit(gpa);
        try std.testing.expect(out.ok.seen("alpha"));
        try std.testing.expectEqualStrings("val", out.ok.value("out").?);
    }
    {
        var out = try argparse.parse(gpa, &short_spec, &.{"-ab=1"});
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("argument -b/--beta: ignored explicit argument '1'", out.usage_error.message);
    }
    {
        var out = try argparse.parse(gpa, &short_spec, &.{"-azb"});
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("unrecognized arguments: -zb", out.usage_error.message);
    }
    {
        var out = try argparse.parse(gpa, &top_spec, &.{"-hh"});
        defer out.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), out.action_done.exit_code);
    }
    {
        var out = try argparse.parse(gpa, &top_spec, &.{"-hx"});
        defer out.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), out.action_done.exit_code);
    }
    {
        var out = try argparse.parse(gpa, &top_spec, &.{"-hh=1"});
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("argument -h/--help: ignored explicit argument '1'", out.usage_error.message);
    }
}

test "contract 4: double-dash termination at top level and subcommands" {
    const gpa = std.testing.allocator;

    {
        var out = try argparse.parse(gpa, &top_spec, &.{ "--", "probe" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("probe", out.ok.subcommand_name.?);
    }
    {
        var out = try argparse.parse(gpa, &top_spec, &.{ "--", "-h" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings(
            "argument command: invalid choice: '-h' (choose from 'probe', 'resolve', 'status', 'run')",
            out.usage_error.message,
        );
    }
    {
        var out = try argparse.parse(gpa, &top_spec, &.{ "resolve", "--", "--" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("--", out.ok.subcommand().?.positional(0).?);
    }
    {
        var out = try argparse.parse(gpa, &top_spec, &.{ "status", "--state-root", "/sr", "--", "--" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("--", out.ok.subcommand().?.positional(0).?);
    }
    {
        var out = try argparse.parse(gpa, &top_spec, &.{ "probe", "--" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("unrecognized arguments: --", out.usage_error.message);
    }
    {
        var out = try argparse.parse(gpa, &top_spec, &.{ "resolve", "a", "b", "--" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("unrecognized arguments: b --", out.usage_error.message);
    }
}

test "contract 5: negative numbers as values and space-containing unknown dash tokens" {
    const gpa = std.testing.allocator;

    {
        var out = try argparse.parse(gpa, &top_spec, &.{ "probe", "--path", "-1.5" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("-1.5", out.ok.subcommand().?.value("path").?);
    }
    {
        var out = try argparse.parse(gpa, &top_spec, &.{ "resolve", "--bogus=-a b" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("--bogus=-a b", out.ok.subcommand().?.positional(0).?);
    }
}

test "contract 7 and 8: argv-ordered leftovers, remainder unknowns, and exit-2 usage stderr" {
    const gpa = std.testing.allocator;

    {
        var out = try argparse.parse(gpa, &top_spec, &.{ "probe", "pos1", "--bogus", "pos2" });
        defer out.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 2), out.usage_error.exit_code);
        try std.testing.expectEqualStrings("unrecognized arguments: pos1 --bogus pos2", out.usage_error.message);
        const full = try out.usage_error.formatStderr(gpa);
        defer gpa.free(full);
        try std.testing.expect(std.mem.startsWith(u8, full, top_spec.usage));
        try std.testing.expect(std.mem.endsWith(u8, full, "demo: error: unrecognized arguments: pos1 --bogus pos2\n"));
    }
    {
        var out = try argparse.parse(gpa, &top_spec, &.{ "run", "--foo", "--bar", "--", "a.eb" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("unrecognized arguments: --foo --bar", out.usage_error.message);
    }
    {
        var out = try argparse.parse(gpa, &top_spec, &.{ "--bogus", "run", "-h" });
        defer out.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), out.action_done.exit_code);
        try std.testing.expectEqualStrings(run_spec.help, out.action_done.stdout_text);
    }
    {
        var out = try argparse.parse(gpa, &top_spec, &.{ "run", "--module", "m1", "--module=m2", "--", "a.eb", "--force" });
        defer out.deinit(gpa);
        const sub = out.ok.subcommand().?;
        try std.testing.expectEqual(@as(usize, 2), sub.values("module").len);
        try std.testing.expectEqualStrings("m1", sub.values("module")[0]);
        try std.testing.expectEqualStrings("m2", sub.values("module")[1]);
        try std.testing.expectEqual(@as(usize, 3), sub.remainder.len);
        try std.testing.expectEqualStrings("--", sub.remainder[0]);
        try std.testing.expectEqualStrings("a.eb", sub.remainder[1]);
    }
}

const prolog_spec: argparse.CommandSpec = .{
    .prog = "eessi-arch-guard",
    .usage = "usage: eessi-arch-guard [--shell] [--timeout SEC]\n",
    .help = "usage: eessi-arch-guard [--shell] [--timeout SEC]\n",
    .version = "0.2.0\n",
    .policy = .prolog_lenient,
    .options = &.{
        .{ .name = "shell", .kind = .flag },
        .{ .name = "strict", .kind = .flag },
        .{ .name = "timeout", .kind = .optional_value },
        .{ .name = "chain", .kind = .optional_value },
    },
};

test "contract 8 (prolog_lenient): exact names, optional_value, -- ignored, deferred help/version, never exit-2" {
    const gpa = std.testing.allocator;

    // Abbreviations and unknown flags are silently ignored; -- does not terminate scanning
    {
        var out = try argparse.parse(gpa, &prolog_spec, &.{ "--sh", "--bogus", "--", "--shell", "--shell=1", "-hh", "-h", "--version" });
        defer out.deinit(gpa);
        try std.testing.expect(out.ok.seen("shell"));
        try std.testing.expect(!out.ok.seen("strict"));
        try std.testing.expect(out.ok.help_requested);
        try std.testing.expect(out.ok.version_requested);
    }
    // optional_value yields "" when absent or followed by any '-' token (even -5), while --timeout=-5 binds "-5"
    {
        var out = try argparse.parse(gpa, &prolog_spec, &.{ "--timeout", "-5", "--chain" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("", out.ok.value("timeout").?);
        try std.testing.expectEqualStrings("", out.ok.value("chain").?);
    }
    {
        var out = try argparse.parse(gpa, &prolog_spec, &.{ "--timeout=-5", "--chain", "/etc/prolog" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("-5", out.ok.value("timeout").?);
        try std.testing.expectEqualStrings("/etc/prolog", out.ok.value("chain").?);
    }
    // Malformed / non-UTF-8 / ambiguous tokens never trigger usage_error under prolog_lenient
    {
        const nasty = [_][]const u8{ "--=", "--=foo", "--help=1", "--version=bad", "-h=1", "\xff\xfe", "--timeout", "--strict" };
        var out = try argparse.parse(gpa, &prolog_spec, &nasty);
        defer out.deinit(gpa);
        try std.testing.expect(out == .ok);
        try std.testing.expect(out.ok.seen("strict"));
        try std.testing.expectEqualStrings("", out.ok.value("timeout").?);
    }
}

const validated_spec: argparse.CommandSpec = .{
    .prog = "tool",
    .usage = "usage: tool [-h] [--state-root DIR] [-f FLOAT] [--grace-hours H] [--min-free-bytes N] [--backend {auto,squashfs,none}] [--tag TAG] [mode]\n",
    .help = "usage: tool\n",
    .options = &.{
        .{ .name = "state-root", .kind = .value, .required = true },
        .{ .name = "lock-timeout", .short = 'f', .kind = .value, .validate = argparse.types.pyFloat },
        .{ .name = "grace-hours", .kind = .value, .validate = argparse.types.nonNegativeFiniteFloat },
        .{ .name = "min-free-bytes", .kind = .value, .validate = argparse.types.boundedU64 },
        .{ .name = "backend", .kind = .value, .choices = &.{ "auto", "squashfs", "none" } },
        .{ .name = "color", .kind = .value, .validate = argparse.types.choice(&.{ "red", "blue" }) },
        .{ .name = "tag", .kind = .append, .validate = argparse.types.nonNegativeU128 },
    },
    .positionals = &.{
        .{ .name = "mode", .arity = .optional_one, .choices = &.{ "fast", "safe" } },
    },
};

test "contract 6: repeated flags, append order, and eager typed/choice validation" {
    const gpa = std.testing.allocator;

    // Repeated single-value keeps last; append keeps all in order.
    {
        var out = try argparse.parse(gpa, &validated_spec, &.{
            "--state-root",     "/a",
            "--state-root",     "/b",
            "--lock-timeout",   "1_0.5",
            "-f",               " 2.5 ",
            "--grace-hours",    "0",
            "--min-free-bytes", "-0",
            "--backend",        "auto",
            "--color",          "red",
            "--tag",            "10",
            "--tag",            "20",
            "fast",
        });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("/b", out.ok.value("state-root").?);
        try std.testing.expectEqualStrings(" 2.5 ", out.ok.value("lock-timeout").?);
        try std.testing.expectEqual(@as(usize, 2), out.ok.values("tag").len);
        try std.testing.expectEqualStrings("10", out.ok.values("tag")[0]);
        try std.testing.expectEqualStrings("20", out.ok.values("tag")[1]);
        try std.testing.expectEqualStrings("fast", out.ok.positional(0).?);
    }

    // Eager validation fires on the first bad occurrence even when a later valid
    // occurrence, a missing required option, or a trailing -h follows.
    {
        var out = try argparse.parse(gpa, &validated_spec, &.{ "--lock-timeout", "bad", "--lock-timeout", "2.0" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("argument -f/--lock-timeout: invalid float value: 'bad'", out.usage_error.message);
    }
    {
        var out = try argparse.parse(gpa, &validated_spec, &.{ "-fbad", "-h" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("argument -f/--lock-timeout: invalid float value: 'bad'", out.usage_error.message);
    }
    {
        var out = try argparse.parse(gpa, &validated_spec, &.{ "--backend", "bogus", "--backend", "auto" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("argument --backend: invalid choice: 'bogus' (choose from 'auto', 'squashfs', 'none')", out.usage_error.message);
    }
    {
        var out = try argparse.parse(gpa, &validated_spec, &.{ "--color", "green", "-h" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("argument --color: invalid choice: 'green' (choose from 'red', 'blue')", out.usage_error.message);
    }
    {
        var out = try argparse.parse(gpa, &validated_spec, &.{ "--grace-hours", "-1", "-h" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("argument --grace-hours: must be a finite number >= 0: '-1'", out.usage_error.message);
    }
    {
        var out = try argparse.parse(gpa, &validated_spec, &.{"--grace-hours=nan"});
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("argument --grace-hours: must be a finite number >= 0: 'nan'", out.usage_error.message);
    }
    {
        var out = try argparse.parse(gpa, &validated_spec, &.{"--min-free-bytes=-1"});
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("argument --min-free-bytes: must be >= 0: '-1'", out.usage_error.message);
    }
    {
        var out = try argparse.parse(gpa, &validated_spec, &.{"--min-free-bytes=18446744073709551616"});
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("argument --min-free-bytes: integer out of range: '18446744073709551616'", out.usage_error.message);
    }
    {
        var out = try argparse.parse(gpa, &validated_spec, &.{ "badmode", "-h" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("argument mode: invalid choice: 'badmode' (choose from 'fast', 'safe')", out.usage_error.message);
    }
    // Short -h before bad option in same cluster triggers help first (matching Python 3.14).
    {
        var out = try argparse.parse(gpa, &validated_spec, &.{"-hfbad"});
        defer out.deinit(gpa);
        try std.testing.expect(out == .action_done);
        try std.testing.expectEqual(@as(u8, 0), out.action_done.exit_code);
    }
}

test "types.parsePyFloat and types.parseNonNegativeU128 edge cases" {
    try std.testing.expectEqual(@as(?f64, 10.5), argparse.types.parsePyFloat("1_0.5"));
    try std.testing.expectEqual(@as(?f64, 0.5), argparse.types.parsePyFloat(" .5\u{00a0}"));
    try std.testing.expectEqual(@as(?f64, 5.0), argparse.types.parsePyFloat("5."));
    try std.testing.expect(std.math.isPositiveInf(argparse.types.parsePyFloat("+Infinity").?));
    try std.testing.expect(std.math.isNegativeInf(argparse.types.parsePyFloat("-inf").?));
    try std.testing.expect(std.math.isNan(argparse.types.parsePyFloat("-NaN").?));
    try std.testing.expectEqual(@as(?f64, null), argparse.types.parsePyFloat("0x1"));
    try std.testing.expectEqual(@as(?f64, null), argparse.types.parsePyFloat("1__0"));
    try std.testing.expectEqual(@as(?f64, null), argparse.types.parsePyFloat("_1"));
    try std.testing.expectEqual(@as(?f64, null), argparse.types.parsePyFloat("1_"));
    try std.testing.expectEqual(@as(?f64, null), argparse.types.parsePyFloat("1_.2"));
    try std.testing.expectEqual(@as(?f64, null), argparse.types.parsePyFloat("1._2"));
    try std.testing.expectEqual(@as(?f64, null), argparse.types.parsePyFloat("1e_2"));
    try std.testing.expectEqual(@as(?f64, null), argparse.types.parsePyFloat("."));
    try std.testing.expectEqual(@as(?f64, null), argparse.types.parsePyFloat(""));

    try std.testing.expectEqual(@as(u128, 0), try argparse.types.parseNonNegativeU128("-0"));
    try std.testing.expectEqual(@as(u128, 1000), try argparse.types.parseNonNegativeU128(" +1_000 "));
    try std.testing.expectError(error.BelowZero, argparse.types.parseNonNegativeU128("-1"));
    try std.testing.expectError(error.NotAnInteger, argparse.types.parseNonNegativeU128("1__0"));
    try std.testing.expectError(error.NotAnInteger, argparse.types.parseNonNegativeU128("abc"));

    // float() and int() keep U+001C..U+001F. str.strip() removes them, so a
    // padded zero must not become 0 or -0.
    try std.testing.expectEqual(@as(?f64, null), argparse.types.parsePyFloat("\x1c5"));
    try std.testing.expectEqual(@as(?f64, null), argparse.types.parsePyFloat("5\x1f"));
    try std.testing.expectEqual(@as(?f64, null), argparse.types.parsePyFloat("\x1f-0"));
    try std.testing.expectEqual(@as(?f64, null), argparse.types.parsePyFloat(" \x1e5"));
    try std.testing.expectEqual(@as(?f64, 5.0), argparse.types.parsePyFloat("\x0b5"));
    try std.testing.expect(std.math.signbit(argparse.types.parsePyFloat("\x0b-0").?));
    try std.testing.expectError(error.NotAnInteger, argparse.types.parseNonNegativeU128("\x1c0"));
    try std.testing.expectError(error.NotAnInteger, argparse.types.parseNonNegativeU128("\x1c-0"));
    try std.testing.expectError(error.NotAnInteger, argparse.types.parseNonNegativeU128("1\x1d"));
    try std.testing.expectEqual(@as(u128, 0), try argparse.types.parseNonNegativeU128("\x0b-0"));
    try std.testing.expectEqual(@as(u128, 0), try argparse.types.parseNonNegativeU128("\u{00a0}-0"));
}

test "an information separator does not pad a timeout or a byte count" {
    const gpa = std.testing.allocator;
    {
        var out = try argparse.parse(gpa, &validated_spec, &.{ "--grace-hours", "\x1f0" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("argument --grace-hours: invalid float value: '\\x1f0'", out.usage_error.message);
    }
    {
        var out = try argparse.parse(gpa, &validated_spec, &.{ "--lock-timeout", "\x1e-0" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("argument -f/--lock-timeout: invalid float value: '\\x1e-0'", out.usage_error.message);
    }
    {
        var out = try argparse.parse(gpa, &validated_spec, &.{ "--min-free-bytes", "\x1c0" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("argument --min-free-bytes: invalid integer value: '\\x1c0'", out.usage_error.message);
    }
}

test "parsePyFloat accepts an underscored value longer than 512 bytes" {
    // "1" + ("_0" * 520) + "e-400" is 1e120. Dropping the underscores
    // leaves 526 bytes, which the fixed scratch buffer used to refuse.
    var grouped: [1 + 520 * 2 + 5]u8 = undefined;
    grouped[0] = '1';
    var n: usize = 1;
    for (0..520) |_| {
        grouped[n] = '_';
        grouped[n + 1] = '0';
        n += 2;
    }
    @memcpy(grouped[n..][0.."e-400".len], "e-400");
    n += "e-400".len;

    var plain: [1 + 520 + 5]u8 = undefined;
    plain[0] = '1';
    @memset(plain[1 .. 1 + 520], '0');
    @memcpy(plain[1 + 520 ..][0.."e-400".len], "e-400");

    const want = argparse.types.parsePyFloat(plain[0 .. 1 + 520 + 5]) orelse return error.TestUnexpectedResult;
    const got = argparse.types.parsePyFloat(grouped[0..n]) orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(want, got);
}

fn withDigitUnderscores(dst: []u8, src: []const u8) usize {
    var n: usize = 0;
    var prev_digit = false;
    for (src) |c| {
        const digit = c >= '0' and c <= '9';
        if (digit and prev_digit) {
            dst[n] = '_';
            n += 1;
        }
        dst[n] = c;
        n += 1;
        prev_digit = digit;
    }
    return n;
}

test "parsePyFloat rounds a long underscored halfway value to even" {
    const head = "1.00000000000000011102230246251565404236316680908203125";
    var bare: [head.len + 900]u8 = undefined;
    @memcpy(bare[0..head.len], head);
    @memset(bare[head.len..], '0');

    var grouped: [bare.len * 2]u8 = undefined;
    const n = withDigitUnderscores(&grouped, &bare);
    try std.testing.expectEqual(@as(usize, 1907), n);
    const tie = argparse.types.parsePyFloat(grouped[0..n]) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 0x3ff0000000000000), @as(u64, @bitCast(tie)));

    bare[bare.len - 1] = '1';
    const n_above = withDigitUnderscores(&grouped, &bare);
    try std.testing.expectEqual(@as(usize, 1907), n_above);
    const above = argparse.types.parsePyFloat(grouped[0..n_above]) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 0x3ff0000000000001), @as(u64, @bitCast(above)));
}

test "differential regressions: registered short option with spaces and non-adjacent -- separator" {
    const gpa = std.testing.allocator;

    // When -f is registered, "-foo bar" is classified as an option token (matching -f),
    // so a preceding value option rejects it with "expected one argument", while
    // "-zoo bar" (unregistered -z, contains space) is accepted as a value.
    {
        var out = try argparse.parse(gpa, &validated_spec, &.{ "--state-root", "-foo bar" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("argument --state-root: expected one argument", out.usage_error.message);
    }
    {
        var out = try argparse.parse(gpa, &validated_spec, &.{ "--state-root", "-zoo bar" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("-zoo bar", out.ok.value("state-root").?);
    }

    // When an option intervenes between a consumed positional and "--", the separator
    // is not adjacent to the positional action and remains in unrecognized arguments.
    {
        var out = try argparse.parse(gpa, &top_spec, &.{ "status", "--state-root", "/s", "run1", "--json", "--", "--" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("unrecognized arguments: -- --", out.usage_error.message);
    }
}

test "variadic positional arities zero_or_more and one_or_more" {
    const gpa = std.testing.allocator;

    const star_spec: argparse.CommandSpec = .{
        .prog = "star",
        .usage = "usage: star [--json] [files ...]\n",
        .help = "usage: star\n",
        .options = &.{.{ .name = "json", .kind = .flag }},
        .positionals = &.{.{ .name = "files", .arity = .zero_or_more }},
    };
    const plus_spec: argparse.CommandSpec = .{
        .prog = "plus",
        .usage = "usage: plus [--json] first rest...\n",
        .help = "usage: plus\n",
        .options = &.{.{ .name = "json", .kind = .flag }},
        .positionals = &.{
            .{ .name = "first", .arity = .required_one },
            .{ .name = "rest", .arity = .one_or_more, .choices = &.{ "a", "b", "c" } },
        },
    };

    // zero_or_more accepts zero, one, or many intermixed with flags and --
    {
        var out = try argparse.parse(gpa, &star_spec, &.{});
        defer out.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 0), out.ok.positionals.len);
    }
    {
        var out = try argparse.parse(gpa, &star_spec, &.{ "f1", "--json", "f2", "--", "--flag" });
        defer out.deinit(gpa);
        try std.testing.expect(out.ok.seen("json"));
        try std.testing.expectEqual(@as(usize, 3), out.ok.positionals.len);
        try std.testing.expectEqualStrings("f1", out.ok.positionals[0]);
        try std.testing.expectEqualStrings("f2", out.ok.positionals[1]);
        try std.testing.expectEqualStrings("--flag", out.ok.positionals[2]);
    }
    {
        var out = try argparse.parse(gpa, &star_spec, &.{ "f1", "--json", "--" });
        defer out.deinit(gpa);
        try std.testing.expect(out.ok.seen("json"));
        try std.testing.expectEqual(@as(usize, 1), out.ok.positionals.len);
        try std.testing.expectEqualStrings("f1", out.ok.positionals[0]);
    }

    // required_one + one_or_more requires at least two positionals and validates choices on all variadic slots
    {
        var out = try argparse.parse(gpa, &plus_spec, &.{});
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("the following arguments are required: first, rest", out.usage_error.message);
    }
    {
        var out = try argparse.parse(gpa, &plus_spec, &.{"x"});
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("the following arguments are required: rest", out.usage_error.message);
    }
    {
        var out = try argparse.parse(gpa, &plus_spec, &.{ "x", "a", "--json", "c" });
        defer out.deinit(gpa);
        try std.testing.expect(out.ok.seen("json"));
        try std.testing.expectEqual(@as(usize, 3), out.ok.positionals.len);
        try std.testing.expectEqualStrings("x", out.ok.positionals[0]);
        try std.testing.expectEqualStrings("a", out.ok.positionals[1]);
        try std.testing.expectEqualStrings("c", out.ok.positionals[2]);
    }
    {
        var out = try argparse.parse(gpa, &plus_spec, &.{ "x", "a", "bad" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("argument rest: invalid choice: 'bad' (choose from 'a', 'b', 'c')", out.usage_error.message);
    }
}

test "UnknownMode.positional routes unknown dash tokens to positionals and rejects overflow" {
    const gpa = std.testing.allocator;

    const failed_spec: argparse.CommandSpec = .{
        .prog = "tool failed",
        .usage = "usage: tool failed [--syslog TARGET] STATUS NAME LOGDIR [TMP]\n",
        .help = "usage: tool failed\n",
        .add_help = false,
        .policy = .{
            .allow_abbrev = false,
            .unknown = .positional,
            .double_dash = .ignore,
            .negative_numbers = .never,
            .short_clusters = false,
        },
        .options = &.{
            .{ .name = "syslog", .kind = .value },
        },
        .positionals = &.{
            .{ .name = "STATUS", .arity = .required_one },
            .{ .name = "NAME", .arity = .required_one },
            .{ .name = "LOGDIR", .arity = .required_one },
            .{ .name = "TMP", .arity = .optional_one },
        },
    };

    // Unknown dash tokens like -1 and --bogus become positionals.
    {
        var out = try argparse.parse(gpa, &failed_spec, &.{ "-1", "Foo", "--bogus", "--syslog", "udp://127.0.0.1:514" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("udp://127.0.0.1:514", out.ok.value("syslog").?);
        try std.testing.expectEqual(@as(usize, 3), out.ok.positionals.len);
        try std.testing.expectEqualStrings("-1", out.ok.positionals[0]);
        try std.testing.expectEqualStrings("Foo", out.ok.positionals[1]);
        try std.testing.expectEqualStrings("--bogus", out.ok.positionals[2]);
    }
    // Positionals beyond the four declared slots are still rejected.
    {
        var out = try argparse.parse(gpa, &failed_spec, &.{ "1", "Foo", "dir", "tmp", "--extra" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("unrecognized arguments: --extra", out.usage_error.message);
    }
}

test "argparse: PositionalSpec.ignore_empty skips empty tokens only while slot is unfilled" {
    const gpa = std.testing.allocator;
    const spec: argparse.CommandSpec = .{
        .prog = "tool",
        .usage = "usage: tool FILE\n",
        .help = "usage: tool FILE\n",
        .add_help = false,
        .positionals = &.{
            .{ .name = "FILE", .arity = .required_one, .ignore_empty = true },
        },
    };
    {
        var out = try argparse.parse(gpa, &spec, &.{ "", "a.log" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("a.log", out.ok.positional(0).?);
    }
    {
        var out = try argparse.parse(gpa, &spec, &.{""});
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("the following arguments are required: FILE", out.usage_error.message);
    }
    {
        var out = try argparse.parse(gpa, &spec, &.{ "a.log", "" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("unrecognized arguments: ", out.usage_error.message);
    }
}

test "Policy.native_exact, NegativeNumberMode.any, and allow_empty/allow_dash_value" {
    const gpa = std.testing.allocator;

    try std.testing.expect(argparse.optionLike("-", .any));
    try std.testing.expect(argparse.optionLike("-5", .any));
    try std.testing.expect(!argparse.optionLike("5", .any));

    const rotate_spec: argparse.CommandSpec = .{
        .prog = "tool rotate",
        .usage = "usage: tool rotate\n",
        .help = "usage: tool rotate\n",
        .add_help = false,
        .policy = .native_exact,
        .options = &.{
            .{ .name = "dry-run", .kind = .flag },
            .{ .name = "compress-after", .kind = .value },
            .{ .name = "target", .kind = .value, .allow_empty = false },
            .{ .name = "module", .kind = .value, .allow_empty = false, .allow_dash_value = false },
        },
        .positionals = &.{.{ .name = "ROOT", .arity = .required_one }},
    };

    // NegativeNumberMode.any consumes any next token for value options (even -5 or --foo)
    // and allow_empty=true allows empty --compress-after=.
    {
        var out = try argparse.parse(gpa, &rotate_spec, &.{ "--compress-after", "-5", "--target", "-x", "logs" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("-5", out.ok.value("compress-after").?);
        try std.testing.expectEqualStrings("-x", out.ok.value("target").?);
        try std.testing.expectEqualStrings("logs", out.ok.positional(0).?);
    }
    {
        var out = try argparse.parse(gpa, &rotate_spec, &.{ "--compress-after=", "logs" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("", out.ok.value("compress-after").?);
    }

    // allow_empty=false rejects --target= and --target "" as missing value.
    {
        var out = try argparse.parse(gpa, &rotate_spec, &.{ "--target=", "logs" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("argument --target: expected one argument", out.usage_error.message);
    }
    {
        var out = try argparse.parse(gpa, &rotate_spec, &.{ "--target", "", "logs" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("argument --target: expected one argument", out.usage_error.message);
    }

    // allow_dash_value=false rejects both --module -x and --module=-x as missing value.
    {
        var out = try argparse.parse(gpa, &rotate_spec, &.{ "--module", "-x", "logs" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("argument --module: expected one argument", out.usage_error.message);
    }
    {
        var out = try argparse.parse(gpa, &rotate_spec, &.{ "--module=-x", "logs" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("argument --module: expected one argument", out.usage_error.message);
    }

    // flag_explicit_as_unknown treats --dry-run=1 (even with spaces) as unknown option,
    // and fail_fast / unknown_before_required report it before later errors or missing ROOT.
    {
        var out = try argparse.parse(gpa, &rotate_spec, &.{"--dry-run=1"});
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("unrecognized arguments: --dry-run=1", out.usage_error.message);
    }
    {
        var out = try argparse.parse(gpa, &rotate_spec, &.{"--dry-run=a b"});
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("unrecognized arguments: --dry-run=a b", out.usage_error.message);
    }
    {
        var out = try argparse.parse(gpa, &rotate_spec, &.{ "--bogus", "--target" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("unrecognized arguments: --bogus", out.usage_error.message);
    }
    {
        var out = try argparse.parse(gpa, &rotate_spec, &.{ "logs", "extra", "--target" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("unrecognized arguments: extra", out.usage_error.message);
    }
    // Missing required ROOT is reported when no unknown tokens are present.
    {
        var out = try argparse.parse(gpa, &rotate_spec, &.{"--dry-run"});
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("the following arguments are required: ROOT", out.usage_error.message);
    }
    // With fail_fast and immediate_exit, --bogus fails before --help; with prescan, --help wins.
    const help_native: argparse.CommandSpec = .{
        .prog = "tool why",
        .usage = "usage: tool why\n",
        .help = "why help\n",
        .version = "1.0\n",
        .policy = .native_exact,
        .positionals = &.{.{ .name = "RUN", .arity = .required_one }},
    };
    {
        var out = try argparse.parse(gpa, &help_native, &.{ "--bogus", "--help" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("unrecognized arguments: --bogus", out.usage_error.message);
    }
    {
        var out = try argparse.parse(gpa, &help_native, &.{"--help=1"});
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("unrecognized arguments: --help=1", out.usage_error.message);
    }
    {
        var out = try argparse.parse(gpa, &help_native, &.{"--version=1"});
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("unrecognized arguments: --version=1", out.usage_error.message);
    }
}

test "argparse: SpecialActionMode.prescan handles help and version before option errors" {
    const gpa = std.testing.allocator;
    var prescan_pol = argparse.Policy.native_exact;
    prescan_pol.special_action = .prescan;
    const spec: argparse.CommandSpec = .{
        .prog = "tool why",
        .usage = "usage: tool why\n",
        .help = "why help\n",
        .version = "1.2.3\n",
        .policy = prescan_pol,
        .options = &.{.{ .name = "target", .kind = .value }},
        .positionals = &.{.{ .name = "RUN", .arity = .required_one }},
    };
    {
        var out = try argparse.parse(gpa, &spec, &.{ "--bogus", "-h" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("why help\n", out.action_done.stdout_text);
    }
    {
        var out = try argparse.parse(gpa, &spec, &.{ "--target", "--help" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("why help\n", out.action_done.stdout_text);
    }
    {
        var out = try argparse.parse(gpa, &spec, &.{ "--bogus", "--version" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("1.2.3\n", out.action_done.stdout_text);
    }
}

test "argparse: mutually_exclusive rejects conflicting options in scan order" {
    const gpa = std.testing.allocator;
    const spec: argparse.CommandSpec = .{
        .prog = "tool usage",
        .usage = "usage: tool usage\n",
        .help = "usage help\n",
        .add_help = false,
        .policy = .native_exact,
        .options = &.{
            .{ .name = "unused", .kind = .flag },
            .{ .name = "active", .kind = .flag },
            .{ .name = "json", .kind = .flag },
        },
        .mutually_exclusive = &.{.{ .options = &.{ "unused", "active" } }},
        .positionals = &.{.{ .name = "FILE", .arity = .one_or_more }},
    };
    {
        var out = try argparse.parse(gpa, &spec, &.{ "--unused", "--active", "--bogus" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("argument --active: not allowed with argument --unused", out.usage_error.message);
    }
    {
        var out = try argparse.parse(gpa, &spec, &.{ "--active", "--unused", "a.log" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("argument --unused: not allowed with argument --active", out.usage_error.message);
    }
    {
        var out = try argparse.parse(gpa, &spec, &.{ "--bogus", "--unused", "--active" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("unrecognized arguments: --bogus", out.usage_error.message);
    }
    {
        var out = try argparse.parse(gpa, &spec, &.{ "--unused", "--json", "a.log" });
        defer out.deinit(gpa);
        try std.testing.expect(out.ok.seen("unused"));
        try std.testing.expect(!out.ok.seen("active"));
        try std.testing.expect(out.ok.seen("json"));
    }
}

test "UsageError.kind classifies all ten error kinds without leaks" {
    const gpa = std.testing.allocator;

    // 1. missing_subcommand
    {
        var out = try argparse.parse(gpa, &top_spec, &.{});
        defer out.deinit(gpa);
        try std.testing.expect(out.usage_error.kind == .missing_subcommand);
    }
    // 2. unknown_subcommand
    {
        var out = try argparse.parse(gpa, &top_spec, &.{"bogus"});
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("bogus", out.usage_error.kind.unknown_subcommand);
    }
    // 3. unknown_option (including synthetic short-cluster tail "-zb")
    {
        var out = try argparse.parse(gpa, &short_spec, &.{"-azb"});
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("-zb", out.usage_error.kind.unknown_option);
    }
    // 4. extra_positional (ordered before any later unknown option)
    {
        var out = try argparse.parse(gpa, &top_spec, &.{ "resolve", "a", "b", "--bogus" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("b", out.usage_error.kind.extra_positional);
    }
    // 5. missing_value (missing trailing arg)
    {
        var out = try argparse.parse(gpa, &top_spec, &.{ "probe", "--path" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("path", out.usage_error.kind.missing_value);
    }
    // 6. unexpected_value (long flag and short cluster)
    {
        var out = try argparse.parse(gpa, &top_spec, &.{ "probe", "--json=1" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("json", out.usage_error.kind.unexpected_value.option);
        try std.testing.expectEqualStrings("1", out.usage_error.kind.unexpected_value.value);
    }
    {
        var out = try argparse.parse(gpa, &short_spec, &.{"-ab=yes"});
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("beta", out.usage_error.kind.unexpected_value.option);
        try std.testing.expectEqualStrings("yes", out.usage_error.kind.unexpected_value.value);
    }
    // 7. ambiguous_option
    {
        var out = try argparse.parse(gpa, &top_spec, &.{"--=foo"});
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("--=foo", out.usage_error.kind.ambiguous_option);
    }
    // 8. missing_required (option and positional)
    {
        var out = try argparse.parse(gpa, &top_spec, &.{"status"});
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("state-root", out.usage_error.kind.missing_required);
    }
    {
        var out = try argparse.parse(gpa, &top_spec, &.{"resolve"});
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("module", out.usage_error.kind.missing_required);
    }
    // 9. invalid_value (option validator and positional choices)
    {
        var out = try argparse.parse(gpa, &validated_spec, &.{ "--lock-timeout", "bad" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("lock-timeout", out.usage_error.kind.invalid_value.name);
        try std.testing.expectEqualStrings("bad", out.usage_error.kind.invalid_value.value);
    }
    {
        var out = try argparse.parse(gpa, &validated_spec, &.{"badmode"});
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("mode", out.usage_error.kind.invalid_value.name);
        try std.testing.expectEqualStrings("badmode", out.usage_error.kind.invalid_value.value);
    }
    // 10. mutually_exclusive
    const mutex_spec: argparse.CommandSpec = .{
        .prog = "tool usage",
        .usage = "usage: tool usage\n",
        .help = "usage: tool usage\n",
        .add_help = false,
        .policy = .native_exact,
        .options = &.{
            .{ .name = "unused", .kind = .flag },
            .{ .name = "active", .kind = .flag },
        },
        .mutually_exclusive = &.{.{ .options = &.{ "unused", "active" } }},
    };
    {
        var out = try argparse.parse(gpa, &mutex_spec, &.{ "--unused", "--active" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("active", out.usage_error.kind.mutually_exclusive.option);
        try std.testing.expectEqualStrings("unused", out.usage_error.kind.mutually_exclusive.conflict);
    }
    // Top-level unknown option under native_exact reports unknown_option instead of missing_subcommand.
    const native_top: argparse.CommandSpec = .{
        .prog = "tool",
        .usage = "usage: tool\n",
        .help = "usage: tool\n",
        .policy = .native_exact,
        .subcommands = &.{.{ .name = "probe", .command = &probe_spec }},
    };
    {
        var out = try argparse.parse(gpa, &native_top, &.{"--bogus"});
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("--bogus", out.usage_error.kind.unknown_option);
    }
    {
        var out = try argparse.parse(gpa, &native_top, &.{});
        defer out.deinit(gpa);
        try std.testing.expect(out.usage_error.kind == .missing_subcommand);
    }
}

test "UsageError.deinit and freeing message directly do not leak under std.testing.allocator" {
    const gpa = std.testing.allocator;

    // Synthetic short-cluster tail freed via UsageError.deinit.
    {
        const out = try argparse.parse(gpa, &short_spec, &.{"-azb"});
        var uerr = out.usage_error;
        try std.testing.expectEqualStrings("-zb", uerr.kind.unknown_option);
        uerr.deinit(gpa);
    }
    // Synthetic short-cluster tail freed via fail_fast + UsageError.deinit.
    var ff_short = short_spec;
    ff_short.policy.fail_fast = true;
    {
        const out = try argparse.parse(gpa, &ff_short, &.{"-azb"});
        var uerr = out.usage_error;
        try std.testing.expectEqualStrings("-zb", uerr.kind.unknown_option);
        uerr.deinit(gpa);
    }
    // Caller freeing only UsageError.message still leaks nothing because token slices
    // alias message rather than a separate heap buffer.
    {
        const out = try argparse.parse(gpa, &short_spec, &.{"-azb"});
        try std.testing.expectEqualStrings("-zb", out.usage_error.kind.unknown_option);
        gpa.free(out.usage_error.message);
    }
    {
        const out = try argparse.parse(gpa, &ff_short, &.{"-azb"});
        try std.testing.expectEqualStrings("-zb", out.usage_error.kind.unknown_option);
        gpa.free(out.usage_error.message);
    }
}

test "-= is an abbreviated explicit value when abbreviations are enabled" {
    const gpa = std.testing.allocator;

    // Python 3.14 treats the prefix before '=' as the option string. For a
    // token such as `-=a` that prefix is `-`, which matches every option
    // string. Several matches are an ambiguous-option error (exit 2), and
    // that error is reported ahead of a missing required argument.
    {
        var out = try argparse.parse(gpa, &top_spec, &.{"-=a"});
        defer out.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 2), out.usage_error.exit_code);
        try std.testing.expectEqualStrings(
            "ambiguous option: -=a could match -h, --help, --version",
            out.usage_error.message,
        );
        try std.testing.expectEqualStrings("-=a", out.usage_error.kind.ambiguous_option);
    }
    {
        var out = try argparse.parse(gpa, &top_spec, &.{ "probe", "-=a" });
        defer out.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 2), out.usage_error.exit_code);
        try std.testing.expectEqualStrings(
            "ambiguous option: -=a could match -h, --help, --path, --json",
            out.usage_error.message,
        );
    }
    {
        const required_spec: argparse.CommandSpec = .{
            .prog = "tool",
            .usage = "usage: tool\n",
            .help = "usage: tool\n",
            .options = &.{.{ .name = "file", .short = 'f', .kind = .value, .required = true }},
        };
        var out = try argparse.parse(gpa, &required_spec, &.{"-=a"});
        defer out.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 2), out.usage_error.exit_code);
        try std.testing.expectEqualStrings(
            "ambiguous option: -=a could match -h, --help, -f, --file",
            out.usage_error.message,
        );
    }

    // One option string: the text after '=' is the explicit value, so
    // parse returns that value instead of an exit 2 usage error.
    const file_spec: argparse.CommandSpec = .{
        .prog = "tool",
        .usage = "usage: tool\n",
        .help = "usage: tool\n",
        .add_help = false,
        .options = &.{.{ .name = "file", .kind = .value }},
    };
    {
        var out = try argparse.parse(gpa, &file_spec, &.{"-=hello"});
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("hello", out.ok.value("file").?);
    }
    {
        var out = try argparse.parse(gpa, &file_spec, &.{"-="});
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("", out.ok.value("file").?);
    }
    {
        var out = try argparse.parse(gpa, &file_spec, &.{"-=--"});
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("--", out.ok.value("file").?);
    }
    {
        var out = try argparse.parse(gpa, &file_spec, &.{"-=a b"});
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("a b", out.ok.value("file").?);
    }
    {
        var out = try argparse.parse(gpa, &file_spec, &.{ "-=a", "--file=b", "-=c" });
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("c", out.ok.value("file").?);
    }

    const choice_spec: argparse.CommandSpec = .{
        .prog = "tool",
        .usage = "usage: tool\n",
        .help = "usage: tool\n",
        .add_help = false,
        .options = &.{.{ .name = "file", .kind = .value, .choices = &.{ "a", "b" } }},
    };
    {
        var out = try argparse.parse(gpa, &choice_spec, &.{"-=c"});
        defer out.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 2), out.usage_error.exit_code);
        try std.testing.expectEqualStrings(
            "argument --file: invalid choice: 'c' (choose from 'a', 'b')",
            out.usage_error.message,
        );
    }

    const flag_spec: argparse.CommandSpec = .{
        .prog = "tool",
        .usage = "usage: tool\n",
        .help = "usage: tool\n",
        .add_help = false,
        .options = &.{.{ .name = "json", .kind = .flag }},
    };
    {
        var out = try argparse.parse(gpa, &flag_spec, &.{"-=1"});
        defer out.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 2), out.usage_error.exit_code);
        try std.testing.expectEqualStrings(
            "argument --json: ignored explicit argument '1'",
            out.usage_error.message,
        );
    }
    {
        var out = try argparse.parse(gpa, &flag_spec, &.{"-="});
        defer out.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 2), out.usage_error.exit_code);
        try std.testing.expectEqualStrings(
            "argument --json: ignored explicit argument ''",
            out.usage_error.message,
        );
    }

    const append_spec: argparse.CommandSpec = .{
        .prog = "tool",
        .usage = "usage: tool\n",
        .help = "usage: tool\n",
        .add_help = false,
        .options = &.{.{ .name = "tag", .kind = .append }},
    };
    {
        var out = try argparse.parse(gpa, &append_spec, &.{ "-=a", "-=b", "-=c" });
        defer out.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 3), out.ok.values("tag").len);
        try std.testing.expectEqualStrings("a", out.ok.values("tag")[0]);
        try std.testing.expectEqualStrings("b", out.ok.values("tag")[1]);
        try std.testing.expectEqualStrings("c", out.ok.values("tag")[2]);
    }

    // Abbreviations off: `-=hello` stays an unrecognized option and exits 2.
    const exact_spec: argparse.CommandSpec = .{
        .prog = "tool",
        .usage = "usage: tool\n",
        .help = "usage: tool\n",
        .add_help = false,
        .policy = .{ .allow_abbrev = false },
        .options = &.{.{ .name = "file", .kind = .value }},
    };
    {
        var out = try argparse.parse(gpa, &exact_spec, &.{"-=hello"});
        defer out.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 2), out.usage_error.exit_code);
        try std.testing.expectEqualStrings("unrecognized arguments: -=hello", out.usage_error.message);
    }
}
