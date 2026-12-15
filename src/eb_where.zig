//! `eb-where` — fast static Zig shard-inventory writer, verifier, and
//! cross-target module lookup engine (used standalone or accelerated behind
//! `eb-stack where` / `eb-stack stack inventory`).
const std = @import("std");
const linux = std.os.linux;
const zc = @import("zig_common");
const inv_mod = zc.inventory;
const fsx = zc.fsx;
const sys = zc.sys;
const cli = zc.cli;
const env_mod = zc.env;
const time_mod = zc.time;

const Allocator = std.mem.Allocator;
const version_str = "0.1.0";

const help_text =
    \\Usage:
    \\  eb-where emit    --target TARGET --shard SHARD --modules-dir DIR [--modules-dir DIR ...] --out-dir DIR [options]
    \\  eb-where query   <MODULE[/VERSION]> [--inventory-dir DIR] [options]
    \\  eb-where verify  [--inventory-dir DIR] [options]
    \\  eb-where targets [--inventory-dir DIR] [options]
    \\  eb-where <MODULE[/VERSION]> [--inventory-dir DIR] [options]
    \\
    \\Emit options:
    \\  --target NAME           Hardware target or `noarch` (required)
    \\  --shard NAME            Build shard identifier, e.g. `shard-01` or `full` (required)
    \\  --modules-dir DIR       Lmod module tree to scan; repeatable (required)
    \\  --out-dir DIR           Shared world-readable inventory root (required)
    \\  --scope arch|noarch     Override scope (default: `noarch` if target == noarch else `arch`)
    \\  --tree PATH             Logical tree path recorded in metadata (default: first --modules-dir)
    \\  --only-list FILE        Restrict emitted modules to names/versions in FILE
    \\  --key FILE              Ed25519 signing key (PKCS#8 PEM or 64-hex seed)
    \\  --generated-at RFC3339  Override UTC timestamp (default: now)
    \\  --producer STRING       Producer tag (default: eb-where/<version>)
    \\  --json                  Emit machine-readable summary JSON
    \\
    \\Query / Verify / Targets options:
    \\  --inventory-dir DIR     Shared inventory root (default: $EB_STACK_INVENTORY_DIR)
    \\  --public-key FILE       Trusted Ed25519 public key (SPKI PEM or 64-hex; default: $EB_STACK_INVENTORY_PUBKEY)
    \\  --require-signature     Refuse unsigned shard inventories
    \\  --target NAME           Restrict query to target(s); repeatable (`noarch` always included)
    \\  --targets-map FILE      Optional targets.toml mapping (default: <inventory-dir>/targets.toml if present)
    \\  --exact                 Case-sensitive exact module and version match
    \\  --contains              Substring match against module name or version
    \\  --verbose               Show shard, path, digest, and timestamp per target hit
    \\  --max-age-hours N       Warn/flag shards older than N hours
    \\  --json                  Emit machine-readable JSON
    \\  --tsv                   Emit tab-separated rows (query only)
    \\  --version               Print version and exit
    \\  -h, --help              Show this help
    \\
;

fn jsonWriteEscaped(out: *std.ArrayList(u8), gpa: Allocator, s: []const u8) !void {
    const hex = "0123456789abcdef";
    try out.append(gpa, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(gpa, "\\\""),
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '\x08' => try out.appendSlice(gpa, "\\b"),
            '\x0c' => try out.appendSlice(gpa, "\\f"),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            0x00...0x07, 0x0b, 0x0e...0x1f => {
                const esc = [_]u8{ '\\', 'u', '0', '0', hex[c >> 4], hex[c & 0x0f] };
                try out.appendSlice(gpa, &esc);
            },
            else => try out.append(gpa, c),
        }
    }
    try out.append(gpa, '"');
}

fn nextArg(args: []const []const u8, idx: *usize, flag: []const u8) ?[]const u8 {
    if (idx.* + 1 >= args.len) {
        cli.print(2, "eb-where: {s} requires a value\n", .{flag});
        return null;
    }
    idx.* += 1;
    return args[idx.*];
}

fn loadTargetsMap(gpa: Allocator, explicit: ?[]const u8, inv_dir: []const u8) ![]inv_mod.TargetInfo {
    var auto_buf: ?[]u8 = null;
    defer if (auto_buf) |b| gpa.free(b);

    const path = explicit orelse blk: {
        const trimmed = std.mem.trimEnd(u8, inv_dir, "/");
        auto_buf = try std.fmt.allocPrint(gpa, "{s}/targets.toml", .{trimmed});
        break :blk auto_buf.?;
    };

    const f = fsx.openRegular(fsx.cwd, path, true) catch |e| {
        if (explicit == null and e == error.NotFound) return &.{};
        return e;
    };
    defer sys.close(f.fd);
    const bytes = try fsx.readAll(gpa, f.fd, 1024 * 1024);
    defer gpa.free(bytes);
    return inv_mod.parseTargetsToml(gpa, bytes);
}

fn runEmit(gpa: Allocator, args: []const []const u8) u8 {
    var target: ?[]const u8 = null;
    var shard: ?[]const u8 = null;
    var out_dir: ?[]const u8 = null;
    var scope_opt: ?inv_mod.Scope = null;
    var tree_opt: ?[]const u8 = null;
    var only_list_path: ?[]const u8 = null;
    var key_path: ?[]const u8 = null;
    var generated_at: ?[]const u8 = null;
    var producer: []const u8 = "eb-where/" ++ version_str;
    var json_out = false;
    var modules_dirs: std.ArrayList([]const u8) = .empty;
    defer modules_dirs.deinit(gpa);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            cli.put(1, help_text);
            return 0;
        } else if (std.mem.eql(u8, a, "--target")) {
            target = nextArg(args, &i, a) orelse return 2;
        } else if (std.mem.eql(u8, a, "--shard")) {
            shard = nextArg(args, &i, a) orelse return 2;
        } else if (std.mem.eql(u8, a, "--modules-dir")) {
            const v = nextArg(args, &i, a) orelse return 2;
            modules_dirs.append(gpa, v) catch return 2;
        } else if (std.mem.eql(u8, a, "--out-dir")) {
            out_dir = nextArg(args, &i, a) orelse return 2;
        } else if (std.mem.eql(u8, a, "--scope")) {
            const v = nextArg(args, &i, a) orelse return 2;
            scope_opt = inv_mod.Scope.parse(v) orelse {
                cli.print(2, "eb-where: invalid --scope '{s}' (expected arch or noarch)\n", .{v});
                return 2;
            };
        } else if (std.mem.eql(u8, a, "--tree")) {
            tree_opt = nextArg(args, &i, a) orelse return 2;
        } else if (std.mem.eql(u8, a, "--only-list")) {
            only_list_path = nextArg(args, &i, a) orelse return 2;
        } else if (std.mem.eql(u8, a, "--key")) {
            key_path = nextArg(args, &i, a) orelse return 2;
        } else if (std.mem.eql(u8, a, "--generated-at")) {
            generated_at = nextArg(args, &i, a) orelse return 2;
        } else if (std.mem.eql(u8, a, "--producer")) {
            producer = nextArg(args, &i, a) orelse return 2;
        } else if (std.mem.eql(u8, a, "--json")) {
            json_out = true;
        } else {
            cli.print(2, "eb-where emit: unexpected argument '{s}'\n", .{a});
            return 2;
        }
    }

    if (target == null or shard == null or out_dir == null or modules_dirs.items.len == 0) {
        cli.put(2, "eb-where emit: --target, --shard, --out-dir, and at least one --modules-dir are required\n");
        return 2;
    }

    var only_map: ?std.StringHashMapUnmanaged(void) = null;
    defer if (only_map) |*m| {
        var it = m.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        m.deinit(gpa);
    };
    if (only_list_path) |p| {
        const rf = fsx.openRegular(fsx.cwd, p, true) catch |e| {
            cli.print(2, "eb-where emit: cannot read --only-list '{s}': {s}\n", .{ p, @errorName(e) });
            return 2;
        };
        defer sys.close(rf.fd);
        const bytes = fsx.readAll(gpa, rf.fd, 16 * 1024 * 1024) catch |e| {
            cli.print(2, "eb-where emit: cannot read --only-list '{s}': {s}\n", .{ p, @errorName(e) });
            return 2;
        };
        defer gpa.free(bytes);
        only_map = inv_mod.parseOnlyList(gpa, bytes) catch return 2;
    }

    var kp_opt: ?std.crypto.sign.Ed25519.KeyPair = null;
    if (key_path) |kp| {
        kp_opt = inv_mod.readSigningKeyFile(gpa, kp, out_dir.?) catch |e| {
            cli.print(2, "eb-where emit: signing key '{s}' rejected: {s}\n", .{ kp, @errorName(e) });
            return 2;
        };
    }

    const t0 = time_mod.monotonicMs();
    var inv = inv_mod.scanModulesDirs(gpa, modules_dirs.items, .{
        .target = target.?,
        .shard = shard.?,
        .scope = scope_opt,
        .tree = tree_opt,
        .generated_at = generated_at,
        .producer = producer,
        .only_filter = if (only_map) |*m| m else null,
    }) catch |e| {
        cli.print(2, "eb-where emit: scan failed: {s}\n", .{@errorName(e)});
        return 2;
    };
    defer inv.deinit(gpa);

    if (kp_opt) |kp| {
        inv_mod.signInventory(gpa, &inv, kp) catch |e| {
            cli.print(2, "eb-where emit: sign failed: {s}\n", .{@errorName(e)});
            return 2;
        };
    }

    const written = inv_mod.writeShardInventory(gpa, out_dir.?, &inv) catch |e| {
        cli.print(2, "eb-where emit: write failed: {s}\n", .{@errorName(e)});
        return 2;
    };
    defer gpa.free(written);
    const elapsed_ms = time_mod.monotonicMs() - t0;

    if (json_out) {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        buf.appendSlice(gpa, "{\"path\":") catch return 2;
        jsonWriteEscaped(&buf, gpa, written) catch return 2;
        buf.appendSlice(gpa, ",\"target\":") catch return 2;
        jsonWriteEscaped(&buf, gpa, inv.target) catch return 2;
        buf.appendSlice(gpa, ",\"shard\":") catch return 2;
        jsonWriteEscaped(&buf, gpa, inv.shard) catch return 2;
        buf.appendSlice(gpa, ",\"scope\":") catch return 2;
        jsonWriteEscaped(&buf, gpa, inv.scope.label()) catch return 2;
        var num_buf: [192]u8 = undefined;
        const tail = std.fmt.bufPrint(&num_buf, ",\"modules\":{d},\"aliases\":{d},\"signed\":{s},\"elapsed_ms\":{d}}}\n", .{
            inv.modules.len,
            inv.aliases.len,
            if (inv.signature != null) "true" else "false",
            elapsed_ms,
        }) catch return 2;
        buf.appendSlice(gpa, tail) catch return 2;
        cli.put(1, buf.items);
    } else {
        cli.print(1, "wrote {s} (target={s} shard={s} scope={s} modules={d} aliases={d} signed={s} {d}ms)\n", .{
            written,
            inv.target,
            inv.shard,
            inv.scope.label(),
            inv.modules.len,
            inv.aliases.len,
            if (inv.signature != null) "yes" else "no",
            elapsed_ms,
        });
    }
    return 0;
}

const CommonQueryFlags = struct {
    inventory_dir: ?[]const u8 = null,
    public_key: ?[]const u8 = null,
    require_signature: bool = false,
    targets_map: ?[]const u8 = null,
    exact: bool = false,
    contains: bool = false,
    verbose: bool = false,
    json_out: bool = false,
    tsv_out: bool = false,
    max_age_hours: ?u64 = null,
    query: ?[]const u8 = null,
    targets: std.ArrayList([]const u8) = .empty,

    fn deinit(self: *CommonQueryFlags, gpa: Allocator) void {
        self.targets.deinit(gpa);
    }
};

fn parseCommonFlags(
    gpa: Allocator,
    args: []const []const u8,
    env: env_mod.Env,
    allow_positional: bool,
    out: *CommonQueryFlags,
) ?u8 {
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            cli.put(1, help_text);
            return 0;
        } else if (std.mem.eql(u8, a, "--inventory-dir")) {
            out.inventory_dir = nextArg(args, &i, a) orelse return 2;
        } else if (std.mem.eql(u8, a, "--public-key")) {
            out.public_key = nextArg(args, &i, a) orelse return 2;
        } else if (std.mem.eql(u8, a, "--require-signature")) {
            out.require_signature = true;
        } else if (std.mem.eql(u8, a, "--target")) {
            const v = nextArg(args, &i, a) orelse return 2;
            out.targets.append(gpa, v) catch return 2;
        } else if (std.mem.eql(u8, a, "--targets-map")) {
            out.targets_map = nextArg(args, &i, a) orelse return 2;
        } else if (std.mem.eql(u8, a, "--exact")) {
            out.exact = true;
        } else if (std.mem.eql(u8, a, "--contains")) {
            out.contains = true;
        } else if (std.mem.eql(u8, a, "--verbose") or std.mem.eql(u8, a, "-v")) {
            out.verbose = true;
        } else if (std.mem.eql(u8, a, "--json")) {
            out.json_out = true;
        } else if (std.mem.eql(u8, a, "--tsv")) {
            out.tsv_out = true;
        } else if (std.mem.eql(u8, a, "--max-age-hours")) {
            const v = nextArg(args, &i, a) orelse return 2;
            out.max_age_hours = std.fmt.parseInt(u64, v, 10) catch {
                cli.print(2, "eb-where: invalid --max-age-hours '{s}'\n", .{v});
                return 2;
            };
        } else if (a.len > 0 and a[0] != '-' and allow_positional and out.query == null) {
            out.query = a;
        } else {
            cli.print(2, "eb-where: unexpected argument '{s}'\n", .{a});
            return 2;
        }
    }
    if (out.inventory_dir == null) {
        out.inventory_dir = env.get("EB_STACK_INVENTORY_DIR");
    }
    if (out.public_key == null) {
        out.public_key = env.get("EB_STACK_INVENTORY_PUBKEY");
    }
    return null;
}

fn checkStaleCount(shards: []const inv_mod.ShardInventory, max_age_hours: ?u64) usize {
    const hours = max_age_hours orelse return 0;
    const now = time_mod.realtimeSec();
    const limit_sec: i64 = @intCast(hours * 3600);
    var stale: usize = 0;
    for (shards) |sh| {
        const ts = inv_mod.parseRfc3339Utc(sh.generated_at) orelse {
            stale += 1;
            continue;
        };
        if (now - ts > limit_sec) stale += 1;
    }
    return stale;
}

fn findTargetMeta(tmap: []const inv_mod.TargetInfo, name: []const u8) ?inv_mod.TargetInfo {
    for (tmap) |ti| {
        if (std.mem.eql(u8, ti.name, name)) return ti;
    }
    return null;
}

fn runQuery(gpa: Allocator, args: []const []const u8, env: env_mod.Env) u8 {
    var flags: CommonQueryFlags = .{};
    defer flags.deinit(gpa);
    if (parseCommonFlags(gpa, args, env, true, &flags)) |rc| return rc;

    const query = flags.query orelse {
        cli.put(2, "eb-where query: missing MODULE[/VERSION] argument\n");
        return 2;
    };
    const inv_dir = flags.inventory_dir orelse {
        cli.put(2, "eb-where query: pass --inventory-dir DIR or set EB_STACK_INVENTORY_DIR\n");
        return 2;
    };

    var pk_opt: ?std.crypto.sign.Ed25519.PublicKey = null;
    if (flags.public_key) |pkp| {
        pk_opt = inv_mod.readPublicKeyFile(gpa, pkp) catch |e| {
            cli.print(2, "eb-where query: invalid --public-key '{s}': {s}\n", .{ pkp, @errorName(e) });
            return 2;
        };
    }

    const tmap = loadTargetsMap(gpa, flags.targets_map, inv_dir) catch |e| {
        cli.print(2, "eb-where query: cannot read targets map: {s}\n", .{@errorName(e)});
        return 2;
    };
    defer {
        for (tmap) |ti| ti.deinit(gpa);
        if (tmap.len > 0) gpa.free(tmap);
    }

    const shards = inv_mod.loadInventoryDir(gpa, inv_dir, .{
        .trusted_key = pk_opt,
        .require_signature = flags.require_signature,
        .targets_filter = flags.targets.items,
    }) catch |e| {
        cli.print(2, "eb-where query: failed to load/verify inventories in '{s}': {s}\n", .{ inv_dir, @errorName(e) });
        return 2;
    };
    defer {
        for (shards) |*sh| sh.deinit(gpa);
        gpa.free(shards);
    }

    const stale = checkStaleCount(shards, flags.max_age_hours);
    if (stale > 0 and !flags.json_out) {
        cli.print(2, "eb-where: warning: {d} shard inventory file(s) older than {d}h\n", .{ stale, flags.max_age_hours.? });
    }

    var res = inv_mod.queryWhere(gpa, shards, tmap, query, .{
        .exact = flags.exact,
        .contains = flags.contains,
    }) catch return 2;
    defer res.deinit(gpa);

    if (flags.json_out) {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        buf.appendSlice(gpa, "{\"query\":") catch return 2;
        jsonWriteEscaped(&buf, gpa, query) catch return 2;
        buf.appendSlice(gpa, ",\"inventory_dir\":") catch return 2;
        jsonWriteEscaped(&buf, gpa, inv_dir) catch return 2;
        var nb: [96]u8 = undefined;
        const sh_s = std.fmt.bufPrint(&nb, ",\"shards_loaded\":{d},\"stale_shards\":{d},\"known_targets\":[", .{ shards.len, stale }) catch return 2;
        buf.appendSlice(gpa, sh_s) catch return 2;
        for (res.known_targets, 0..) |kt, idx| {
            if (idx > 0) buf.append(gpa, ',') catch return 2;
            jsonWriteEscaped(&buf, gpa, kt) catch return 2;
        }
        buf.appendSlice(gpa, "],\"matches\":[") catch return 2;
        for (res.entries, 0..) |ent, ei| {
            if (ei > 0) buf.append(gpa, ',') catch return 2;
            buf.appendSlice(gpa, "{\"module\":") catch return 2;
            jsonWriteEscaped(&buf, gpa, ent.module) catch return 2;
            buf.appendSlice(gpa, ",\"version\":") catch return 2;
            jsonWriteEscaped(&buf, gpa, ent.version) catch return 2;
            buf.appendSlice(gpa, if (ent.is_noarch) ",\"noarch\":true,\"present\":[" else ",\"noarch\":false,\"present\":[") catch return 2;
            for (ent.present_targets, 0..) |pt, pi| {
                if (pi > 0) buf.append(gpa, ',') catch return 2;
                jsonWriteEscaped(&buf, gpa, pt) catch return 2;
            }
            buf.appendSlice(gpa, "],\"missing\":[") catch return 2;
            for (ent.missing_targets, 0..) |mt, mi| {
                if (mi > 0) buf.append(gpa, ',') catch return 2;
                jsonWriteEscaped(&buf, gpa, mt) catch return 2;
            }
            buf.appendSlice(gpa, "],\"hits\":[") catch return 2;
            for (ent.hits, 0..) |h, hi| {
                if (hi > 0) buf.append(gpa, ',') catch return 2;
                buf.appendSlice(gpa, "{\"target\":") catch return 2;
                jsonWriteEscaped(&buf, gpa, h.target) catch return 2;
                buf.appendSlice(gpa, ",\"scope\":") catch return 2;
                jsonWriteEscaped(&buf, gpa, h.scope.label()) catch return 2;
                buf.appendSlice(gpa, ",\"shard\":") catch return 2;
                jsonWriteEscaped(&buf, gpa, h.shard) catch return 2;
                buf.appendSlice(gpa, ",\"path\":") catch return 2;
                jsonWriteEscaped(&buf, gpa, h.path) catch return 2;
                buf.appendSlice(gpa, ",\"digest\":") catch return 2;
                jsonWriteEscaped(&buf, gpa, h.digest) catch return 2;
                buf.appendSlice(gpa, ",\"generated_at\":") catch return 2;
                jsonWriteEscaped(&buf, gpa, h.generated_at) catch return 2;
                buf.appendSlice(gpa, ",\"tree\":") catch return 2;
                jsonWriteEscaped(&buf, gpa, h.tree) catch return 2;
                if (h.via_alias.len > 0) {
                    buf.appendSlice(gpa, ",\"via_alias\":") catch return 2;
                    jsonWriteEscaped(&buf, gpa, h.via_alias) catch return 2;
                }
                buf.append(gpa, '}') catch return 2;
            }
            buf.appendSlice(gpa, "]}") catch return 2;
        }
        buf.appendSlice(gpa, "]}\n") catch return 2;
        cli.put(1, buf.items);
        return if (res.entries.len > 0) 0 else 1;
    }

    if (flags.tsv_out) {
        for (res.entries) |ent| {
            for (ent.hits) |h| {
                cli.print(1, "{s}/{s}\t{s}\t{s}\t{s}\t{s}\t{s}\t{s}\n", .{
                    ent.module, ent.version, h.target, h.scope.label(), h.shard, h.path, h.digest, h.generated_at,
                });
            }
        }
        return if (res.entries.len > 0) 0 else 1;
    }

    if (res.entries.len == 0) {
        cli.print(1, "no module matching '{s}' found across {d} shard(s)\n", .{ query, shards.len });
        return 1;
    }

    for (res.entries) |ent| {
        cli.print(1, "{s}/{s}", .{ ent.module, ent.version });
        if (ent.hits.len > 0 and ent.hits[0].via_alias.len > 0) {
            cli.print(1, " (via alias {s})", .{ent.hits[0].via_alias});
        }
        cli.put(1, "\n  present: ");
        if (ent.is_noarch) {
            cli.put(1, "noarch (all node types)");
            if (ent.present_targets.len > 1) {
                cli.put(1, " [also: ");
                var first = true;
                for (ent.present_targets) |pt| {
                    if (std.mem.eql(u8, pt, "noarch")) continue;
                    if (!first) cli.put(1, ", ");
                    cli.put(1, pt);
                    first = false;
                }
                cli.put(1, "]");
            }
        } else {
            for (ent.present_targets, 0..) |pt, idx| {
                if (idx > 0) cli.put(1, ", ");
                cli.put(1, pt);
                if (findTargetMeta(tmap, pt)) |tm| {
                    if (tm.partitions.len > 0) {
                        cli.put(1, " [");
                        for (tm.partitions, 0..) |part, pi| {
                            if (pi > 0) cli.put(1, ",");
                            cli.put(1, part);
                        }
                        cli.put(1, "]");
                    }
                }
            }
        }
        cli.put(1, "\n");
        if (ent.missing_targets.len > 0) {
            cli.put(1, "  missing: ");
            for (ent.missing_targets, 0..) |mt, idx| {
                if (idx > 0) cli.put(1, ", ");
                cli.put(1, mt);
            }
            cli.put(1, "\n");
        }
        if (flags.verbose) {
            for (ent.hits) |h| {
                cli.print(1, "    - {s} ({s}, shard={s}, at={s})\n      path:   {s}/{s}\n      digest: {s}\n", .{
                    h.target, h.scope.label(), h.shard, h.generated_at, std.mem.trimEnd(u8, h.tree, "/"), h.path, h.digest,
                });
            }
        }
    }
    return 0;
}

fn runVerify(gpa: Allocator, args: []const []const u8, env: env_mod.Env) u8 {
    var flags: CommonQueryFlags = .{};
    defer flags.deinit(gpa);
    if (parseCommonFlags(gpa, args, env, false, &flags)) |rc| return rc;

    const inv_dir = flags.inventory_dir orelse {
        cli.put(2, "eb-where verify: pass --inventory-dir DIR or set EB_STACK_INVENTORY_DIR\n");
        return 2;
    };

    var pk_opt: ?std.crypto.sign.Ed25519.PublicKey = null;
    if (flags.public_key) |pkp| {
        pk_opt = inv_mod.readPublicKeyFile(gpa, pkp) catch |e| {
            cli.print(2, "eb-where verify: invalid --public-key '{s}': {s}\n", .{ pkp, @errorName(e) });
            return 2;
        };
    }

    const shards = inv_mod.loadInventoryDir(gpa, inv_dir, .{
        .trusted_key = pk_opt,
        .require_signature = flags.require_signature,
        .targets_filter = flags.targets.items,
    }) catch |e| {
        cli.print(2, "eb-where verify: FAILED in '{s}': {s}\n", .{ inv_dir, @errorName(e) });
        return 2;
    };
    defer {
        for (shards) |*sh| sh.deinit(gpa);
        gpa.free(shards);
    }

    var total_modules: usize = 0;
    var signed_count: usize = 0;
    for (shards) |sh| {
        total_modules += sh.modules.len;
        if (sh.signature != null) signed_count += 1;
    }
    const stale = checkStaleCount(shards, flags.max_age_hours);

    if (flags.json_out) {
        cli.print(1, "{{\"ok\":{s},\"shards\":{d},\"signed\":{d},\"modules\":{d},\"stale\":{d}}}\n", .{
            if (shards.len > 0 and stale == 0) "true" else "false",
            shards.len,
            signed_count,
            total_modules,
            stale,
        });
    } else {
        cli.print(1, "verified {d} shard(s) ({d} signed, {d} module records, {d} stale)\n", .{
            shards.len, signed_count, total_modules, stale,
        });
    }
    if (shards.len == 0 or stale > 0) return 1;
    return 0;
}

fn runTargets(gpa: Allocator, args: []const []const u8, env: env_mod.Env) u8 {
    var flags: CommonQueryFlags = .{};
    defer flags.deinit(gpa);
    if (parseCommonFlags(gpa, args, env, false, &flags)) |rc| return rc;

    const inv_dir = flags.inventory_dir orelse {
        cli.put(2, "eb-where targets: pass --inventory-dir DIR or set EB_STACK_INVENTORY_DIR\n");
        return 2;
    };

    var pk_opt: ?std.crypto.sign.Ed25519.PublicKey = null;
    if (flags.public_key) |pkp| {
        pk_opt = inv_mod.readPublicKeyFile(gpa, pkp) catch |e| {
            cli.print(2, "eb-where targets: invalid --public-key '{s}': {s}\n", .{ pkp, @errorName(e) });
            return 2;
        };
    }

    const tmap = loadTargetsMap(gpa, flags.targets_map, inv_dir) catch |e| {
        cli.print(2, "eb-where targets: cannot read targets map: {s}\n", .{@errorName(e)});
        return 2;
    };
    defer {
        for (tmap) |ti| ti.deinit(gpa);
        if (tmap.len > 0) gpa.free(tmap);
    }

    const shards = inv_mod.loadInventoryDir(gpa, inv_dir, .{
        .trusted_key = pk_opt,
        .require_signature = flags.require_signature,
        .targets_filter = flags.targets.items,
    }) catch |e| {
        cli.print(2, "eb-where targets: failed to load '{s}': {s}\n", .{ inv_dir, @errorName(e) });
        return 2;
    };
    defer {
        for (shards) |*sh| sh.deinit(gpa);
        gpa.free(shards);
    }

    const Summary = struct {
        name: []const u8,
        scope: inv_mod.Scope = .arch,
        shards: usize = 0,
        modules: usize = 0,
        newest: []const u8 = "",
        tree: []const u8 = "",
    };

    var map: std.StringHashMapUnmanaged(Summary) = .empty;
    defer map.deinit(gpa);

    for (tmap) |ti| {
        map.put(gpa, ti.name, .{
            .name = ti.name,
            .scope = if (std.mem.eql(u8, ti.name, "noarch")) .noarch else .arch,
            .tree = ti.tree,
        }) catch return 2;
    }
    for (shards) |sh| {
        const gop = map.getOrPut(gpa, sh.target) catch return 2;
        if (!gop.found_existing) {
            gop.value_ptr.* = .{
                .name = sh.target,
                .scope = sh.scope,
                .shards = 1,
                .modules = sh.modules.len,
                .newest = sh.generated_at,
                .tree = sh.tree,
            };
        } else {
            gop.value_ptr.shards += 1;
            gop.value_ptr.modules += sh.modules.len;
            gop.value_ptr.scope = sh.scope;
            if (std.mem.order(u8, sh.generated_at, gop.value_ptr.newest) == .gt) {
                gop.value_ptr.newest = sh.generated_at;
            }
            if (gop.value_ptr.tree.len == 0) gop.value_ptr.tree = sh.tree;
        }
    }

    var rows: std.ArrayList(Summary) = .empty;
    defer rows.deinit(gpa);
    var it = map.valueIterator();
    while (it.next()) |v| rows.append(gpa, v.*) catch return 2;
    std.mem.sort(Summary, rows.items, {}, struct {
        fn less(_: void, a: Summary, b: Summary) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.less);

    if (flags.json_out) {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        buf.appendSlice(gpa, "{\"targets\":[") catch return 2;
        for (rows.items, 0..) |r, idx| {
            if (idx > 0) buf.append(gpa, ',') catch return 2;
            buf.appendSlice(gpa, "{\"target\":") catch return 2;
            jsonWriteEscaped(&buf, gpa, r.name) catch return 2;
            buf.appendSlice(gpa, ",\"scope\":") catch return 2;
            jsonWriteEscaped(&buf, gpa, r.scope.label()) catch return 2;
            var nb: [64]u8 = undefined;
            const ns = std.fmt.bufPrint(&nb, ",\"shards\":{d},\"modules\":{d},\"newest\":", .{ r.shards, r.modules }) catch return 2;
            buf.appendSlice(gpa, ns) catch return 2;
            jsonWriteEscaped(&buf, gpa, r.newest) catch return 2;
            buf.appendSlice(gpa, ",\"tree\":") catch return 2;
            jsonWriteEscaped(&buf, gpa, r.tree) catch return 2;
            buf.append(gpa, '}') catch return 2;
        }
        buf.appendSlice(gpa, "]}\n") catch return 2;
        cli.put(1, buf.items);
    } else {
        cli.put(1, "TARGET               SCOPE   SHARDS  MODULES  NEWEST                TREE\n");
        for (rows.items) |r| {
            cli.print(1, "{s:<20} {s:<7} {d:<7} {d:<8} {s:<21} {s}\n", .{
                r.name, r.scope.label(), r.shards, r.modules, if (r.newest.len > 0) r.newest else "-", r.tree,
            });
        }
    }
    return 0;
}

pub fn main(init: std.process.Init.Minimal) u8 {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const all = init.args.toSlice(arena) catch return 2;
    if (all.len <= 1) {
        cli.put(2, help_text);
        return 2;
    }
    const raw_args = arena.alloc([]const u8, all.len - 1) catch return 2;
    for (raw_args, 0..) |*slot, i| slot.* = all[i + 1];

    const env = env_mod.Env.fromEnvp(init.environ.block.slice.ptr);
    const sub = raw_args[0];
    if (std.mem.eql(u8, sub, "-h") or std.mem.eql(u8, sub, "--help")) {
        cli.put(1, help_text);
        return 0;
    }
    if (std.mem.eql(u8, sub, "--version")) {
        cli.print(1, "eb-where {s}\n", .{version_str});
        return 0;
    }
    if (std.mem.eql(u8, sub, "emit")) return runEmit(arena, raw_args[1..]);
    if (std.mem.eql(u8, sub, "query")) return runQuery(arena, raw_args[1..], env);
    if (std.mem.eql(u8, sub, "verify")) return runVerify(arena, raw_args[1..], env);
    if (std.mem.eql(u8, sub, "targets")) return runTargets(arena, raw_args[1..], env);

    // Shorthand: `eb-where <MODULE[/VERSION]> ...`
    return runQuery(arena, raw_args, env);
}
