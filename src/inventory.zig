//! Signed, world-readable per-shard module inventories and fast cross-target
//! module lookup (`eb-where` / `eb-stack where`).
//!
//! Each build shard walks its installed Lmod module tree(s) using `getdents64`,
//! `d_type` fast paths, `AT_STATX_DONT_SYNC` (via `fsprofile`), and direct
//! `openat` + SHA-256 hashing, then writes an atomic, world-readable (`0644`)
//! JSON inventory to `<out-dir>/shards/<target>/<shard>.json` signed with
//! Ed25519 (`eb-stack-inventory-v1`).
//!
//! Any login node can then answer `where MODULE[/VERSION]` in milliseconds by
//! reading the shared `noarch` inventory directory, verifying Ed25519
//! signatures, merging shards per target, and reporting which node types have
//! or lack each matching module.
const std = @import("std");
const linux = std.os.linux;
const Ed25519 = std.crypto.sign.Ed25519;
const Sha256 = std.crypto.hash.sha2.Sha256;
const sys = @import("sys.zig");
const fsx = @import("fsx.zig");
const atomic = @import("atomic.zig");
const fsprofile = @import("fsprofile.zig");
const json = @import("json.zig");
const time_mod = @import("time.zig");

const Allocator = std.mem.Allocator;

/// Schema version tag stored in every inventory document.
pub const schema_version = "eb-stack-inventory-v1";

/// Signature domain separation tag (distinct from ledger heads).
pub const signature_domain = "eb-stack-inventory-v1";

/// Default producer tag when callers do not pass one.
pub const default_producer = "eb-where/zig-common";

/// Modulefile flavor.
pub const ModuleKind = enum {
    lua,
    tcl,

    pub fn label(self: ModuleKind) []const u8 {
        return switch (self) {
            .lua => "lua",
            .tcl => "tcl",
        };
    }

    pub fn parse(s: []const u8) ?ModuleKind {
        if (std.mem.eql(u8, s, "lua")) return .lua;
        if (std.mem.eql(u8, s, "tcl")) return .tcl;
        return null;
    }
};

/// Whether a shard inventory belongs to a single hardware target (`arch`) or
/// is shared across every node type (`noarch`).
pub const Scope = enum {
    arch,
    noarch,

    pub fn label(self: Scope) []const u8 {
        return switch (self) {
            .arch => "arch",
            .noarch => "noarch",
        };
    }

    pub fn parse(s: []const u8) ?Scope {
        if (std.mem.eql(u8, s, "arch")) return .arch;
        if (std.mem.eql(u8, s, "noarch")) return .noarch;
        return null;
    }
};

/// One installed modulefile recorded in a shard inventory.
pub const ModuleRecord = struct {
    module: []const u8,
    version: []const u8,
    path: []const u8,
    /// `"sha256:<64 lowercase hex>"`
    digest: []const u8,
    kind: ModuleKind = .lua,

    pub fn deinit(self: ModuleRecord, gpa: Allocator) void {
        gpa.free(self.module);
        gpa.free(self.version);
        gpa.free(self.path);
        gpa.free(self.digest);
    }

    pub fn clone(self: ModuleRecord, gpa: Allocator) Allocator.Error!ModuleRecord {
        const mod = try gpa.dupe(u8, self.module);
        errdefer gpa.free(mod);
        const ver = try gpa.dupe(u8, self.version);
        errdefer gpa.free(ver);
        const p = try gpa.dupe(u8, self.path);
        errdefer gpa.free(p);
        const dig = try gpa.dupe(u8, self.digest);
        return .{
            .module = mod,
            .version = ver,
            .path = p,
            .digest = dig,
            .kind = self.kind,
        };
    }
};

/// One Lmod `module_version("Name/full", "alias")` entry.
pub const ModuleAlias = struct {
    /// Short name Lmod answers to, e.g. `Java/21`.
    alias: []const u8,
    /// Target module `Name/version`, e.g. `Java/21.0.8`.
    full: []const u8,

    pub fn deinit(self: ModuleAlias, gpa: Allocator) void {
        gpa.free(self.alias);
        gpa.free(self.full);
    }

    pub fn clone(self: ModuleAlias, gpa: Allocator) Allocator.Error!ModuleAlias {
        const a = try gpa.dupe(u8, self.alias);
        errdefer gpa.free(a);
        const f = try gpa.dupe(u8, self.full);
        return .{ .alias = a, .full = f };
    }
};

/// Detached-style inline Ed25519 signature over the canonical inventory payload.
pub const SignatureBlock = struct {
    algorithm: []const u8,
    domain: []const u8,
    payload_sha256: [64]u8,
    public_key: [64]u8,
    sig: [128]u8,
};

/// One shard inventory document (`<inventory-dir>/shards/<target>/<shard>.json`).
pub const ShardInventory = struct {
    schema: []const u8,
    target: []const u8,
    shard: []const u8,
    scope: Scope,
    tree: []const u8,
    generated_at: []const u8,
    producer: []const u8,
    modules: []ModuleRecord,
    aliases: []ModuleAlias,
    signature: ?SignatureBlock = null,
    /// Source file path when loaded from disk (empty when freshly scanned).
    source_path: []const u8 = "",

    pub fn deinit(self: *ShardInventory, gpa: Allocator) void {
        gpa.free(self.schema);
        gpa.free(self.target);
        gpa.free(self.shard);
        gpa.free(self.tree);
        gpa.free(self.generated_at);
        gpa.free(self.producer);
        for (self.modules) |m| m.deinit(gpa);
        gpa.free(self.modules);
        for (self.aliases) |al| al.deinit(gpa);
        gpa.free(self.aliases);
        if (self.source_path.len > 0) gpa.free(self.source_path);
        self.* = undefined;
    }

    /// Sort `modules` and `aliases` into canonical order and deduplicate exact
    /// duplicate records in place. Same module, version, and path with unequal
    /// digests returns `error.ConflictingDigest` and frees nothing.
    pub fn canonicalize(self: *ShardInventory, gpa: Allocator) Error!void {
        std.mem.sort(ModuleRecord, self.modules, {}, lessModuleRecord);
        if (self.modules.len > 1) {
            for (self.modules[1..], 0..) |rec, i| {
                const prev = self.modules[i];
                if (std.mem.eql(u8, prev.module, rec.module) and
                    std.mem.eql(u8, prev.version, rec.version) and
                    std.mem.eql(u8, prev.path, rec.path) and
                    !std.mem.eql(u8, prev.digest, rec.digest))
                {
                    return error.ConflictingDigest;
                }
            }

            var survivors: usize = 1;
            for (self.modules[1..], 0..) |rec, i| {
                const prev = self.modules[i];
                const same = std.mem.eql(u8, prev.module, rec.module) and
                    std.mem.eql(u8, prev.version, rec.version) and
                    std.mem.eql(u8, prev.path, rec.path);
                if (!same) survivors += 1;
            }
            if (survivors < self.modules.len) {
                const fresh = try gpa.alloc(ModuleRecord, survivors);
                var w: usize = 0;
                for (self.modules) |rec| {
                    if (w > 0) {
                        const prev = fresh[w - 1];
                        if (std.mem.eql(u8, prev.module, rec.module) and
                            std.mem.eql(u8, prev.version, rec.version) and
                            std.mem.eql(u8, prev.path, rec.path))
                        {
                            rec.deinit(gpa);
                            continue;
                        }
                    }
                    fresh[w] = rec;
                    w += 1;
                }
                const old = self.modules;
                self.modules = fresh;
                gpa.free(old);
            }
        }

        std.mem.sort(ModuleAlias, self.aliases, {}, lessModuleAlias);
        if (self.aliases.len > 1) {
            var survivors: usize = 1;
            for (self.aliases[1..], 0..) |al, i| {
                const prev = self.aliases[i];
                const same = std.mem.eql(u8, prev.alias, al.alias) and
                    std.mem.eql(u8, prev.full, al.full);
                if (!same) survivors += 1;
            }
            if (survivors < self.aliases.len) {
                const fresh = try gpa.alloc(ModuleAlias, survivors);
                var w: usize = 0;
                for (self.aliases) |al| {
                    if (w > 0) {
                        const prev = fresh[w - 1];
                        if (std.mem.eql(u8, prev.alias, al.alias) and
                            std.mem.eql(u8, prev.full, al.full))
                        {
                            al.deinit(gpa);
                            continue;
                        }
                    }
                    fresh[w] = al;
                    w += 1;
                }
                const old = self.aliases;
                self.aliases = fresh;
                gpa.free(old);
            }
        }
    }
};

fn lessModuleRecord(_: void, a: ModuleRecord, b: ModuleRecord) bool {
    const mc = std.mem.order(u8, a.module, b.module);
    if (mc != .eq) return mc == .lt;
    const vc = std.mem.order(u8, a.version, b.version);
    if (vc != .eq) return vc == .lt;
    const pc = std.mem.order(u8, a.path, b.path);
    if (pc != .eq) return pc == .lt;
    return std.mem.order(u8, a.digest, b.digest) == .lt;
}

fn lessModuleAlias(_: void, a: ModuleAlias, b: ModuleAlias) bool {
    const ac = std.mem.order(u8, a.alias, b.alias);
    if (ac != .eq) return ac == .lt;
    return std.mem.order(u8, a.full, b.full) == .lt;
}

/// Optional target metadata loaded from `targets.toml`.
pub const TargetInfo = struct {
    name: []const u8,
    label: []const u8 = "",
    tree: []const u8 = "",
    partitions: [][]const u8 = &.{},

    pub fn deinit(self: TargetInfo, gpa: Allocator) void {
        gpa.free(self.name);
        if (self.label.len > 0) gpa.free(self.label);
        if (self.tree.len > 0) gpa.free(self.tree);
        for (self.partitions) |p| gpa.free(p);
        if (self.partitions.len > 0) gpa.free(self.partitions);
    }
};

/// Errors specific to inventory scanning, signing, verification, and loading.
pub const Error = error{
    InvalidName,
    InvalidKey,
    KeyInsideOutDir,
    InvalidDocument,
    UnsupportedSchema,
    MissingSignature,
    BadSignature,
    PublicKeyMismatch,
    PayloadDigestMismatch,
    ConflictingDigest,
    OutOfMemory,
} || sys.Error;

/// Validate a `target` or `shard` path component: non-empty, <= 128 bytes,
/// ASCII `[A-Za-z0-9._-]`, never starting with `.` and never containing `..`.
pub fn isValidComponent(name: []const u8) bool {
    if (name.len == 0 or name.len > 128) return false;
    if (name[0] == '.') return false;
    if (std.mem.indexOf(u8, name, "..") != null) return false;
    for (name) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-';
        if (!ok) return false;
    }
    return true;
}

// ---------------------------------------------------------------------------
// Hex & Ed25519 PKCS#8 / SPKI PEM key handling (byte-compatible with OpenSSL
// and Rust ed25519-dalek).
// ---------------------------------------------------------------------------

const hex_lower = "0123456789abcdef";

fn encodeHex(comptime n: usize, bytes: *const [n]u8) [n * 2]u8 {
    var out: [n * 2]u8 = undefined;
    for (bytes, 0..) |b, i| {
        out[i * 2] = hex_lower[b >> 4];
        out[i * 2 + 1] = hex_lower[b & 0x0f];
    }
    return out;
}

fn hexNibble(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

pub fn decodeHex(comptime n: usize, text: []const u8) ?[n]u8 {
    if (text.len != n * 2) return null;
    var out: [n]u8 = undefined;
    for (0..n) |i| {
        const hi = hexNibble(text[i * 2]) orelse return null;
        const lo = hexNibble(text[i * 2 + 1]) orelse return null;
        out[i] = (hi << 4) | lo;
    }
    return out;
}

/// Extract the base64 body between PEM header/footer lines and decode into DER.
fn decodePemBody(text: []const u8, begin_marker: []const u8, end_marker: []const u8, out_der: []u8) ?[]const u8 {
    const start_idx = std.mem.indexOf(u8, text, begin_marker) orelse return null;
    const after_begin = text[start_idx + begin_marker.len ..];
    const end_idx = std.mem.indexOf(u8, after_begin, end_marker) orelse return null;
    const body = after_begin[0..end_idx];

    var b64_buf: [512]u8 = undefined;
    var b64_len: usize = 0;
    for (body) |c| {
        if (c == '\r' or c == '\n' or c == ' ' or c == '\t') continue;
        if (b64_len >= b64_buf.len) return null;
        b64_buf[b64_len] = c;
        b64_len += 1;
    }
    const b64 = b64_buf[0..b64_len];
    const dec_len = std.base64.standard.Decoder.calcSizeForSlice(b64) catch return null;
    if (dec_len > out_der.len) return null;
    std.base64.standard.Decoder.decode(out_der[0..dec_len], b64) catch return null;
    return out_der[0..dec_len];
}

// RFC 8410 Ed25519 OID: 1.3.101.112 -> DER bytes: 06 03 2b 65 70
const ed25519_alg_id = [_]u8{ 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70 };

/// Parse an Ed25519 signing key from PKCS#8 PEM (`openssl genpkey -algorithm
/// ed25519`) or 64 hex characters (raw 32-byte seed).
pub fn parseSigningKey(text: []const u8) Error!Ed25519.KeyPair {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (decodeHex(32, trimmed)) |seed| {
        return Ed25519.KeyPair.generateDeterministic(seed) catch return error.InvalidKey;
    }
    var der_buf: [256]u8 = undefined;
    const der = decodePemBody(trimmed, "-----BEGIN PRIVATE KEY-----", "-----END PRIVATE KEY-----", &der_buf) orelse
        return error.InvalidKey;
    // RFC 8410 OneAsymmetricKey / PrivateKeyInfo:
    //   30 <len> 02 01 <00|01> 30 05 06 03 2b 65 70 04 22 04 20 <32-byte seed> [...]
    if (der.len < 48 or der[0] != 0x30) return error.InvalidKey;
    const oid_pos = std.mem.indexOf(u8, der, &ed25519_alg_id) orelse return error.InvalidKey;
    const after_alg = oid_pos + ed25519_alg_id.len;
    if (after_alg + 4 + 32 > der.len) return error.InvalidKey;
    if (der[after_alg] != 0x04 or der[after_alg + 1] != 0x22 or
        der[after_alg + 2] != 0x04 or der[after_alg + 3] != 0x20)
    {
        return error.InvalidKey;
    }
    var seed: [32]u8 = undefined;
    @memcpy(&seed, der[after_alg + 4 .. after_alg + 4 + 32]);
    return Ed25519.KeyPair.generateDeterministic(seed) catch return error.InvalidKey;
}

/// Parse an Ed25519 verifying public key from SubjectPublicKeyInfo PEM
/// (`openssl pkey -pubout`) or 64 hex characters.
pub fn parsePublicKey(text: []const u8) Error!Ed25519.PublicKey {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (decodeHex(32, trimmed)) |raw| {
        return Ed25519.PublicKey.fromBytes(raw) catch return error.InvalidKey;
    }
    var der_buf: [256]u8 = undefined;
    const der = decodePemBody(trimmed, "-----BEGIN PUBLIC KEY-----", "-----END PUBLIC KEY-----", &der_buf) orelse
        return error.InvalidKey;
    // RFC 8410 SubjectPublicKeyInfo:
    //   30 2a 30 05 06 03 2b 65 70 03 21 00 <32-byte pubkey>
    if (der.len != 44 or der[0] != 0x30 or der[1] != 0x2a) return error.InvalidKey;
    if (!std.mem.eql(u8, der[2..9], &ed25519_alg_id)) return error.InvalidKey;
    if (der[9] != 0x03 or der[10] != 0x21 or der[11] != 0x00) return error.InvalidKey;
    var raw: [32]u8 = undefined;
    @memcpy(&raw, der[12..44]);
    return Ed25519.PublicKey.fromBytes(raw) catch return error.InvalidKey;
}

/// Read a signing key file from disk, refusing keys stored inside `out_dir`.
pub fn readSigningKeyFile(gpa: Allocator, key_path: []const u8, out_dir: ?[]const u8) Error!Ed25519.KeyPair {
    if (out_dir) |od| {
        var key_buf: [sys.path_max]u8 = undefined;
        var out_buf: [sys.path_max]u8 = undefined;
        const key_real = fsx.realpath(fsx.cwd, key_path, &key_buf) catch null;
        const out_real = fsx.realpath(fsx.cwd, od, &out_buf) catch null;
        if (key_real != null and out_real != null) {
            if (pathIsInside(key_real.?, out_real.?)) return error.KeyInsideOutDir;
        } else if (pathIsInside(key_path, od)) {
            return error.KeyInsideOutDir;
        }
    }
    const f = try fsx.openRegular(fsx.cwd, key_path, true);
    defer sys.close(f.fd);
    const bytes = fsx.readAll(gpa, f.fd, 64 * 1024) catch |e| return mapReadErr(e);
    defer gpa.free(bytes);
    return parseSigningKey(bytes);
}

/// Read an Ed25519 public key file from disk (SPKI PEM or 64 hex chars).
pub fn readPublicKeyFile(gpa: Allocator, pub_path: []const u8) Error!Ed25519.PublicKey {
    const f = try fsx.openRegular(fsx.cwd, pub_path, true);
    defer sys.close(f.fd);
    const bytes = fsx.readAll(gpa, f.fd, 64 * 1024) catch |e| return mapReadErr(e);
    defer gpa.free(bytes);
    return parsePublicKey(bytes);
}

fn mapReadErr(e: anytype) Error {
    return switch (e) {
        error.StreamTooLong => error.InvalidDocument,
        else => |other| other,
    };
}

fn pathIsInside(child: []const u8, parent: []const u8) bool {
    const p = std.mem.trimEnd(u8, parent, "/");
    if (p.len == 0) return false;
    if (std.mem.eql(u8, child, p)) return true;
    return std.mem.startsWith(u8, child, p) and child.len > p.len and child[p.len] == '/';
}

// ---------------------------------------------------------------------------
// Canonical JSON serialization & Ed25519 signing / verification
// ---------------------------------------------------------------------------

fn appendJsonString(out: *std.ArrayList(u8), gpa: Allocator, s: []const u8) Allocator.Error!void {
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
                var esc: [6]u8 = .{ '\\', 'u', '0', '0', hex_lower[c >> 4], hex_lower[c & 0x0f] };
                try out.appendSlice(gpa, &esc);
            },
            else => try out.append(gpa, c),
        }
    }
    try out.append(gpa, '"');
}

/// Serialize the canonical compact JSON payload (every field except
/// `"signature"`, keys sorted alphabetically at every object level).
/// Caller owns the returned slice.
pub fn canonicalPayloadJson(gpa: Allocator, inv: *const ShardInventory) Allocator.Error![]u8 {
    // Sort copies of slices so canonicalPayloadJson works even if caller forgot canonicalize().
    const mods = try gpa.dupe(ModuleRecord, inv.modules);
    defer gpa.free(mods);
    std.mem.sort(ModuleRecord, mods, {}, lessModuleRecord);

    const als = try gpa.dupe(ModuleAlias, inv.aliases);
    defer gpa.free(als);
    std.mem.sort(ModuleAlias, als, {}, lessModuleAlias);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, 256 + mods.len * 128 + als.len * 48);

    // Top-level keys in strict ASCII alphabetical order:
    // aliases, generated_at, modules, producer, schema, scope, shard, target, tree
    try out.appendSlice(gpa, "{\"aliases\":[");
    for (als, 0..) |al, i| {
        if (i > 0) try out.append(gpa, ',');
        try out.appendSlice(gpa, "{\"alias\":");
        try appendJsonString(&out, gpa, al.alias);
        try out.appendSlice(gpa, ",\"full\":");
        try appendJsonString(&out, gpa, al.full);
        try out.append(gpa, '}');
    }
    try out.appendSlice(gpa, "],\"generated_at\":");
    try appendJsonString(&out, gpa, inv.generated_at);
    try out.appendSlice(gpa, ",\"modules\":[");
    for (mods, 0..) |m, i| {
        if (i > 0) try out.append(gpa, ',');
        // ModuleRecord keys in strict ASCII alphabetical order:
        // digest, kind, module, path, version
        try out.appendSlice(gpa, "{\"digest\":");
        try appendJsonString(&out, gpa, m.digest);
        try out.appendSlice(gpa, ",\"kind\":");
        try appendJsonString(&out, gpa, m.kind.label());
        try out.appendSlice(gpa, ",\"module\":");
        try appendJsonString(&out, gpa, m.module);
        try out.appendSlice(gpa, ",\"path\":");
        try appendJsonString(&out, gpa, m.path);
        try out.appendSlice(gpa, ",\"version\":");
        try appendJsonString(&out, gpa, m.version);
        try out.append(gpa, '}');
    }
    try out.appendSlice(gpa, "],\"producer\":");
    try appendJsonString(&out, gpa, inv.producer);
    try out.appendSlice(gpa, ",\"schema\":");
    try appendJsonString(&out, gpa, inv.schema);
    try out.appendSlice(gpa, ",\"scope\":");
    try appendJsonString(&out, gpa, inv.scope.label());
    try out.appendSlice(gpa, ",\"shard\":");
    try appendJsonString(&out, gpa, inv.shard);
    try out.appendSlice(gpa, ",\"target\":");
    try appendJsonString(&out, gpa, inv.target);
    try out.appendSlice(gpa, ",\"tree\":");
    try appendJsonString(&out, gpa, inv.tree);
    try out.append(gpa, '}');
    return out.toOwnedSlice(gpa);
}

/// Build the exact 86-byte Ed25519 signing message:
/// `"eb-stack-inventory-v1\n" ++ payload_sha256_hex`.
pub fn signingMessage(payload_sha256_hex: *const [64]u8) [signature_domain.len + 1 + 64]u8 {
    var msg: [signature_domain.len + 1 + 64]u8 = undefined;
    @memcpy(msg[0..signature_domain.len], signature_domain);
    msg[signature_domain.len] = '\n';
    @memcpy(msg[signature_domain.len + 1 ..], payload_sha256_hex);
    return msg;
}

/// Sign `inv` in place with `key_pair` under `signature_domain`.
pub fn signInventory(gpa: Allocator, inv: *ShardInventory, key_pair: Ed25519.KeyPair) Error!void {
    try inv.canonicalize(gpa);
    const payload = try canonicalPayloadJson(gpa, inv);
    defer gpa.free(payload);

    const digest_hex = fsx.sha256Hex(payload);
    const msg = signingMessage(&digest_hex);
    const sig = key_pair.sign(&msg, null) catch return error.InvalidKey;
    const sig_bytes = sig.toBytes();
    const pub_bytes = key_pair.public_key.toBytes();

    inv.signature = .{
        .algorithm = "ed25519",
        .domain = signature_domain,
        .payload_sha256 = digest_hex,
        .public_key = encodeHex(32, &pub_bytes),
        .sig = encodeHex(64, &sig_bytes),
    };
}

/// Verify `inv`'s Ed25519 signature and canonical payload digest.
///
/// - When `trusted_key` is non-null, a valid signature by that exact key is
///   required (unsigned files return `error.MissingSignature`, wrong keys
///   return `error.PublicKeyMismatch`).
/// - When `trusted_key` is null and `require_signature` is true, a valid
///   self-consistent signature is required (still checking digest + Ed25519).
/// - When `trusted_key` is null and `require_signature` is false, an unsigned
///   inventory passes, while a present signature is still verified against its
///   embedded key so corrupt/tampered signed files never slip through.
pub fn verifyInventory(
    gpa: Allocator,
    inv: *const ShardInventory,
    trusted_key: ?Ed25519.PublicKey,
    require_signature: bool,
) Error!void {
    const sb = inv.signature orelse {
        if (trusted_key != null or require_signature) return error.MissingSignature;
        return;
    };
    if (!std.mem.eql(u8, sb.algorithm, "ed25519") or
        !std.mem.eql(u8, sb.domain, signature_domain))
    {
        return error.BadSignature;
    }

    const embedded_raw = decodeHex(32, &sb.public_key) orelse return error.BadSignature;
    const embedded_pk = Ed25519.PublicKey.fromBytes(embedded_raw) catch return error.BadSignature;
    if (trusted_key) |tk| {
        if (!std.mem.eql(u8, &embedded_raw, &tk.toBytes())) {
            return error.PublicKeyMismatch;
        }
    }

    const payload = try canonicalPayloadJson(gpa, inv);
    defer gpa.free(payload);
    const actual_hex = fsx.sha256Hex(payload);
    if (!std.mem.eql(u8, &actual_hex, &sb.payload_sha256)) {
        return error.PayloadDigestMismatch;
    }

    const sig_raw = decodeHex(64, &sb.sig) orelse return error.BadSignature;
    const sig = Ed25519.Signature.fromBytes(sig_raw);
    const msg = signingMessage(&actual_hex);
    sig.verify(&msg, trusted_key orelse embedded_pk) catch return error.BadSignature;
}

/// Serialize the full shard inventory JSON (canonical payload + optional
/// `"signature"` object, ending with `\n`). Caller owns the returned slice.
pub fn serializeInventoryJson(gpa: Allocator, inv: *const ShardInventory) Allocator.Error![]u8 {
    const payload = try canonicalPayloadJson(gpa, inv);
    defer gpa.free(payload);
    if (inv.signature == null) {
        const out = try gpa.alloc(u8, payload.len + 1);
        @memcpy(out[0..payload.len], payload);
        out[payload.len] = '\n';
        return out;
    }
    const sb = inv.signature.?;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, payload.len + 360);
    // Insert ,"signature":{...} in alphabetical key order (between "shard" and "target").
    const split_at = std.mem.lastIndexOf(u8, payload, ",\"target\":") orelse (payload.len - 1);
    try out.appendSlice(gpa, payload[0..split_at]);
    try out.appendSlice(gpa, ",\"signature\":{\"algorithm\":\"ed25519\",\"domain\":");
    try appendJsonString(&out, gpa, sb.domain);
    try out.appendSlice(gpa, ",\"payload_sha256\":\"");
    try out.appendSlice(gpa, &sb.payload_sha256);
    try out.appendSlice(gpa, "\",\"public_key\":\"");
    try out.appendSlice(gpa, &sb.public_key);
    try out.appendSlice(gpa, "\",\"sig\":\"");
    try out.appendSlice(gpa, &sb.sig);
    try out.appendSlice(gpa, "\"}");
    try out.appendSlice(gpa, payload[split_at..]);
    try out.append(gpa, '\n');
    return out.toOwnedSlice(gpa);
}

// ---------------------------------------------------------------------------
// JSON parser for ShardInventory
// ---------------------------------------------------------------------------

fn decodeJsonStr(gpa: Allocator, v: json.Value) Error![]u8 {
    if (v != .string) return error.InvalidDocument;
    return json.decodeCache(gpa, v.string) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidDocument,
    };
}

fn getReqStr(gpa: Allocator, obj: json.Value, key: []const u8) Error![]u8 {
    const v = obj.get(key) orelse return error.InvalidDocument;
    return decodeJsonStr(gpa, v);
}

/// Parse one shard inventory JSON document from `bytes`.
pub fn parseInventoryJson(gpa: Allocator, bytes: []const u8, source_path: []const u8) Error!ShardInventory {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const root = json.parse(arena.allocator(), bytes) catch return error.InvalidDocument;
    if (root != .object) return error.InvalidDocument;

    const schema = try getReqStr(gpa, root, "schema");
    errdefer gpa.free(schema);
    if (!std.mem.eql(u8, schema, schema_version)) return error.UnsupportedSchema;

    const target = try getReqStr(gpa, root, "target");
    errdefer gpa.free(target);
    if (!isValidComponent(target)) return error.InvalidName;

    const shard = try getReqStr(gpa, root, "shard");
    errdefer gpa.free(shard);
    if (!isValidComponent(shard)) return error.InvalidName;

    const scope_str = try getReqStr(gpa, root, "scope");
    defer gpa.free(scope_str);
    const scope = Scope.parse(scope_str) orelse return error.InvalidDocument;

    const tree = try getReqStr(gpa, root, "tree");
    errdefer gpa.free(tree);
    const generated_at = try getReqStr(gpa, root, "generated_at");
    errdefer gpa.free(generated_at);
    const producer = try getReqStr(gpa, root, "producer");
    errdefer gpa.free(producer);

    const mods_val = root.get("modules") orelse return error.InvalidDocument;
    if (mods_val != .array) return error.InvalidDocument;
    var mods: std.ArrayList(ModuleRecord) = .empty;
    errdefer {
        for (mods.items) |m| m.deinit(gpa);
        mods.deinit(gpa);
    }
    try mods.ensureTotalCapacity(gpa, mods_val.array.len);
    for (mods_val.array) |item| {
        if (item != .object) return error.InvalidDocument;
        const m_name = try getReqStr(gpa, item, "module");
        errdefer gpa.free(m_name);
        const m_ver = try getReqStr(gpa, item, "version");
        errdefer gpa.free(m_ver);
        const m_path = try getReqStr(gpa, item, "path");
        errdefer gpa.free(m_path);
        const m_dig = try getReqStr(gpa, item, "digest");
        errdefer gpa.free(m_dig);
        const kind_s = try getReqStr(gpa, item, "kind");
        defer gpa.free(kind_s);
        const kind = ModuleKind.parse(kind_s) orelse return error.InvalidDocument;
        mods.appendAssumeCapacity(.{
            .module = m_name,
            .version = m_ver,
            .path = m_path,
            .digest = m_dig,
            .kind = kind,
        });
    }

    var als: std.ArrayList(ModuleAlias) = .empty;
    errdefer {
        for (als.items) |al| al.deinit(gpa);
        als.deinit(gpa);
    }
    if (root.get("aliases")) |als_val| {
        if (als_val != .array) return error.InvalidDocument;
        try als.ensureTotalCapacity(gpa, als_val.array.len);
        for (als_val.array) |item| {
            if (item != .object) return error.InvalidDocument;
            const a_name = try getReqStr(gpa, item, "alias");
            errdefer gpa.free(a_name);
            const f_name = try getReqStr(gpa, item, "full");
            errdefer gpa.free(f_name);
            als.appendAssumeCapacity(.{ .alias = a_name, .full = f_name });
        }
    }

    var sig_block: ?SignatureBlock = null;
    if (root.get("signature")) |sv| {
        if (sv != .null) {
            if (sv != .object) return error.InvalidDocument;
            const alg = try getReqStr(gpa, sv, "algorithm");
            defer gpa.free(alg);
            const dom = try getReqStr(gpa, sv, "domain");
            defer gpa.free(dom);
            const psha = try getReqStr(gpa, sv, "payload_sha256");
            defer gpa.free(psha);
            const pk = try getReqStr(gpa, sv, "public_key");
            defer gpa.free(pk);
            const sig_s = try getReqStr(gpa, sv, "sig");
            defer gpa.free(sig_s);
            if (!std.mem.eql(u8, alg, "ed25519") or
                !std.mem.eql(u8, dom, signature_domain) or
                psha.len != 64 or pk.len != 64 or sig_s.len != 128)
            {
                return error.BadSignature;
            }
            var sb: SignatureBlock = .{
                .algorithm = "ed25519",
                .domain = signature_domain,
                .payload_sha256 = undefined,
                .public_key = undefined,
                .sig = undefined,
            };
            @memcpy(&sb.payload_sha256, psha[0..64]);
            @memcpy(&sb.public_key, pk[0..64]);
            @memcpy(&sb.sig, sig_s[0..128]);
            sig_block = sb;
        }
    }

    const src_copy = if (source_path.len > 0) try gpa.dupe(u8, source_path) else "";
    errdefer if (src_copy.len > 0) gpa.free(src_copy);

    return .{
        .schema = schema,
        .target = target,
        .shard = shard,
        .scope = scope,
        .tree = tree,
        .generated_at = generated_at,
        .producer = producer,
        .modules = try mods.toOwnedSlice(gpa),
        .aliases = try als.toOwnedSlice(gpa),
        .signature = sig_block,
        .source_path = src_copy,
    };
}

// ---------------------------------------------------------------------------
// Fast Lmod `.modulerc.lua` alias parser
// ---------------------------------------------------------------------------

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// Parse `module_version("Name/full", "alias"[, ...])` declarations from an
/// Lmod `.modulerc.lua` file. Lua `--` line comments are skipped.
pub fn parseModulercLua(gpa: Allocator, text: []const u8, out: *std.ArrayList(ModuleAlias)) Allocator.Error!void {
    const needle = "module_version";
    var i: usize = 0;
    while (i < text.len) {
        // Skip Lua line comments (-- ... \n).
        if (i + 1 < text.len and text[i] == '-' and text[i + 1] == '-') {
            while (i < text.len and text[i] != '\n') i += 1;
            continue;
        }
        // Skip string literals so comments/tokens inside strings don't false-match.
        if (text[i] == '"' or text[i] == '\'') {
            const q = text[i];
            i += 1;
            while (i < text.len and text[i] != q) {
                if (text[i] == '\\' and i + 1 < text.len) i += 2 else i += 1;
            }
            if (i < text.len) i += 1;
            continue;
        }
        if (i + needle.len <= text.len and std.mem.eql(u8, text[i .. i + needle.len], needle)) {
            const left_ok = i == 0 or !isIdentChar(text[i - 1]);
            const right_ok = i + needle.len == text.len or !isIdentChar(text[i + needle.len]);
            if (left_ok and right_ok) {
                var p = i + needle.len;
                while (p < text.len and std.ascii.isWhitespace(text[p])) p += 1;
                if (p < text.len and text[p] == '(') {
                    p += 1;
                    var args: std.ArrayList([]const u8) = .empty;
                    defer args.deinit(gpa);
                    while (p < text.len and text[p] != ')') {
                        while (p < text.len and (std.ascii.isWhitespace(text[p]) or text[p] == ',')) p += 1;
                        if (p + 1 < text.len and text[p] == '-' and text[p + 1] == '-') {
                            while (p < text.len and text[p] != '\n') p += 1;
                            continue;
                        }
                        if (p >= text.len or text[p] == ')') break;
                        if (text[p] == '"' or text[p] == '\'') {
                            const q = text[p];
                            p += 1;
                            const start = p;
                            while (p < text.len and text[p] != q) {
                                if (text[p] == '\\' and p + 1 < text.len) p += 2 else p += 1;
                            }
                            try args.append(gpa, text[start..p]);
                            if (p < text.len) p += 1;
                        } else {
                            // Unrecognized token inside call; skip to next separator.
                            while (p < text.len and text[p] != ',' and text[p] != ')') p += 1;
                        }
                    }
                    if (args.items.len >= 2) {
                        const full = args.items[0];
                        if (std.mem.indexOfScalar(u8, full, '/')) |slash| {
                            const mod_name = full[0..slash];
                            for (args.items[1..]) |raw_alias| {
                                if (raw_alias.len == 0 or std.mem.eql(u8, raw_alias, "default")) continue;
                                const alias_full = if (std.mem.indexOfScalar(u8, raw_alias, '/') != null)
                                    try gpa.dupe(u8, raw_alias)
                                else
                                    try std.fmt.allocPrint(gpa, "{s}/{s}", .{ mod_name, raw_alias });
                                errdefer gpa.free(alias_full);
                                const full_copy = try gpa.dupe(u8, full);
                                errdefer gpa.free(full_copy);
                                try out.append(gpa, .{ .alias = alias_full, .full = full_copy });
                            }
                        }
                    }
                    i = if (p < text.len) p + 1 else p;
                    continue;
                }
            }
        }
        i += 1;
    }
}

// ---------------------------------------------------------------------------
// Fast Linux module-tree scanner (getdents64 + d_type + AT_STATX_DONT_SYNC)
// ---------------------------------------------------------------------------

pub const ScanOptions = struct {
    target: []const u8,
    shard: []const u8,
    scope: ?Scope = null,
    /// Optional logical tree path stored in the inventory (defaults to the
    /// first `modules_dirs` entry).
    tree: ?[]const u8 = null,
    /// Optional RFC 3339 UTC timestamp (defaults to wall-clock UTC now).
    generated_at: ?[]const u8 = null,
    producer: []const u8 = default_producer,
    /// Optional filter set (`"Name/version"` or `"Name"`). When non-null, only
    /// modules matching an entry in `only_filter` are emitted.
    only_filter: ?*const std.StringHashMapUnmanaged(void) = null,
};

/// Parse a shard filter file containing one `Name/version`, `Name`, or
/// `Name-version.eb` token per non-comment line.
pub fn parseOnlyList(gpa: Allocator, text: []const u8) Allocator.Error!std.StringHashMapUnmanaged(void) {
    var set: std.StringHashMapUnmanaged(void) = .empty;
    errdefer {
        var it = set.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        set.deinit(gpa);
    }
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;
        // Take first whitespace-delimited token (e.g. build-list line with flags).
        const tok_end = std.mem.indexOfAny(u8, trimmed, " \t") orelse trimmed.len;
        var tok = trimmed[0..tok_end];
        if (std.mem.endsWith(u8, tok, ".eb")) {
            tok = tok[0 .. tok.len - 3];
            // Convert `Name-Version` easyconfig stem to `Name/Version` at first `-<digit|v<digit>>`.
            if (easyconfigStemToModule(gpa, tok)) |mv| {
                const gop = try set.getOrPut(gpa, mv);
                if (gop.found_existing) gpa.free(mv);
            } else |_| {}
            continue;
        }
        if (std.mem.endsWith(u8, tok, ".lua")) tok = tok[0 .. tok.len - 4];
        const key = try gpa.dupe(u8, tok);
        const gop = try set.getOrPut(gpa, key);
        if (gop.found_existing) gpa.free(key);
    }
    return set;
}

fn easyconfigStemToModule(gpa: Allocator, stem: []const u8) Allocator.Error![]u8 {
    var i: usize = 0;
    while (i + 1 < stem.len) : (i += 1) {
        if (stem[i] == '-') {
            const c = stem[i + 1];
            const is_ver = std.ascii.isDigit(c) or (c == 'v' and i + 2 < stem.len and std.ascii.isDigit(stem[i + 2]));
            if (is_ver) {
                return std.fmt.allocPrint(gpa, "{s}/{s}", .{ stem[0..i], stem[i + 1 ..] });
            }
        }
    }
    return gpa.dupe(u8, stem);
}

fn matchesOnlyFilter(filter: *const std.StringHashMapUnmanaged(void), module: []const u8, version: []const u8) bool {
    if (filter.contains(module)) return true;
    var buf: [512]u8 = undefined;
    if (module.len + 1 + version.len <= buf.len) {
        @memcpy(buf[0..module.len], module);
        buf[module.len] = '/';
        @memcpy(buf[module.len + 1 .. module.len + 1 + version.len], version);
        return filter.contains(buf[0 .. module.len + 1 + version.len]);
    }
    return false;
}

const max_walk_depth: u32 = 64;

const DirIdent = struct {
    dev: u64,
    ino: u64,
};

/// A missing name, a symlink, or a non-regular dirent is skipped. Permission,
/// I/O, and file-descriptor exhaustion stay errors so a scan cannot publish
/// a partial tree.
fn openSkipped(err: sys.Error) bool {
    return switch (err) {
        error.NotFound, error.NotDir, error.SymLink, error.IsDir, error.NotRegularFile, error.NameTooLong => true,
        else => false,
    };
}

fn noteDir(seen: *[max_walk_depth]DirIdent, seen_len: *u32, fd: sys.fd_t) Error!bool {
    if (seen_len.* >= seen.len) return error.InvalidDocument;
    const st = try fsx.fstat(fd);
    if (!st.isDir()) return false;
    const id = DirIdent{ .dev = st.dev, .ino = st.ino };
    for (seen[0..seen_len.*]) |s| {
        if (s.dev == id.dev and s.ino == id.ino) return false;
    }
    seen[seen_len.*] = id;
    seen_len.* += 1;
    return true;
}

fn isDirEntry(dir_fd: sys.fd_t, e: fsx.Entry, statx_flags: u32) bool {
    if (e.type == linux.DT.DIR) return true;
    if (e.type == linux.DT.REG or e.type == linux.DT.FIFO or e.type == linux.DT.SOCK or
        e.type == linux.DT.CHR or e.type == linux.DT.BLK or e.type == linux.DT.LNK)
    {
        return false;
    }
    // DT.UNKNOWN: stat the dirent itself. Do not follow a symlink.
    var stx: linux.Statx = undefined;
    var zbuf: [sys.path_max:0]u8 = undefined;
    const zname = sys.z(&zbuf, e.name) catch return false;
    const rc = linux.statx(dir_fd, zname.ptr, statx_flags | linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &stx);
    if (linux.errno(rc) != .SUCCESS) return false;
    return (stx.mode & linux.S.IFMT) == linux.S.IFDIR;
}

fn isRegEntry(dir_fd: sys.fd_t, e: fsx.Entry, statx_flags: u32) bool {
    if (e.type == linux.DT.REG) return true;
    if (e.type == linux.DT.DIR or e.type == linux.DT.FIFO or e.type == linux.DT.SOCK or
        e.type == linux.DT.CHR or e.type == linux.DT.BLK or e.type == linux.DT.LNK)
    {
        return false;
    }
    var stx: linux.Statx = undefined;
    var zbuf: [sys.path_max:0]u8 = undefined;
    const zname = sys.z(&zbuf, e.name) catch return false;
    const rc = linux.statx(dir_fd, zname.ptr, statx_flags | linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &stx);
    if (linux.errno(rc) != .SUCCESS) return false;
    return (stx.mode & linux.S.IFMT) == linux.S.IFREG;
}

const ModFileCandidate = struct {
    name: []u8,
    ino: u64,
};

fn lessModFileCandidate(_: void, a: ModFileCandidate, b: ModFileCandidate) bool {
    return a.ino < b.ino;
}

fn walkModuleDir(
    gpa: Allocator,
    dir_fd: sys.fd_t,
    dir_buf: []align(8) u8,
    module_name: []const u8,
    sub_prefix: []const u8,
    statx_flags: u32,
    only_filter: ?*const std.StringHashMapUnmanaged(void),
    mods: *std.ArrayList(ModuleRecord),
    als: *std.ArrayList(ModuleAlias),
) Error!void {
    var seen: [max_walk_depth]DirIdent = undefined;
    var seen_len: u32 = 0;
    try walkModuleDirArmed(gpa, dir_fd, dir_buf, module_name, sub_prefix, statx_flags, only_filter, mods, als, &seen, &seen_len);
}

fn walkModuleDirArmed(
    gpa: Allocator,
    dir_fd: sys.fd_t,
    dir_buf: []align(8) u8,
    module_name: []const u8,
    sub_prefix: []const u8,
    statx_flags: u32,
    only_filter: ?*const std.StringHashMapUnmanaged(void),
    mods: *std.ArrayList(ModuleRecord),
    als: *std.ArrayList(ModuleAlias),
    seen: *[max_walk_depth]DirIdent,
    seen_len: *u32,
) Error!void {
    if (!try noteDir(seen, seen_len, dir_fd)) return;
    defer seen_len.* -= 1;

    var subdirs: std.ArrayList([]u8) = .empty;
    defer {
        for (subdirs.items) |s| gpa.free(s);
        subdirs.deinit(gpa);
    }
    var files: std.ArrayList(ModFileCandidate) = .empty;
    defer {
        for (files.items) |f| gpa.free(f.name);
        files.deinit(gpa);
    }

    // Drain getdents64 completely using the caller's single reusable 64 KiB buffer
    // before opening files or recursing, eliminating per-directory mmap/munmap churn.
    {
        var it = fsx.DirIter.initBorrowed(dir_fd, dir_buf);
        while (try it.next()) |e| {
            if (std.mem.eql(u8, e.name, ".modulerc.lua")) {
                if (fsx.openRegularNoAtime(dir_fd, e.name, false)) |rf| {
                    defer sys.close(rf.fd);
                    if (e.type == linux.DT.REG and rf.stat.ino != e.ino) continue;
                    const text = fsx.readAll(gpa, rf.fd, 512 * 1024) catch |err| switch (err) {
                        error.StreamTooLong => return error.InvalidDocument,
                        else => |er| return er,
                    };
                    defer gpa.free(text);
                    try parseModulercLua(gpa, text, als);
                } else |err| if (!openSkipped(err)) return err;
                continue;
            }
            // Skip hidden dotfiles (.version, .modulerc, .lmod*, etc.) and editor backups.
            if (e.name.len == 0 or e.name[0] == '.' or e.name[e.name.len - 1] == '~') continue;

            if (isDirEntry(dir_fd, e, statx_flags)) {
                try subdirs.append(gpa, try gpa.dupe(u8, e.name));
                continue;
            }

            if (!isRegEntry(dir_fd, e, statx_flags)) continue;
            try files.append(gpa, .{ .name = try gpa.dupe(u8, e.name), .ino = e.ino });
        }
    }

    // Sort regular modulefiles by d_ino before openat + SHA-256 for ext4/XFS/Lustre locality.
    if (files.items.len > 1) {
        std.mem.sort(ModFileCandidate, files.items, {}, lessModFileCandidate);
    }

    for (files.items) |cand| {
        const name = cand.name;
        const is_lua = std.mem.endsWith(u8, name, ".lua");
        const ver_leaf = if (is_lua) name[0 .. name.len - 4] else name;
        if (ver_leaf.len == 0) continue;

        const version = if (sub_prefix.len == 0)
            try gpa.dupe(u8, ver_leaf)
        else
            try std.fmt.allocPrint(gpa, "{s}/{s}", .{ sub_prefix, ver_leaf });
        errdefer gpa.free(version);

        if (only_filter) |flt| {
            if (!matchesOnlyFilter(flt, module_name, version)) {
                gpa.free(version);
                continue;
            }
        }

        // O_NOFOLLOW|O_NONBLOCK, then require the inode getdents recorded.
        const mf = fsx.openRegularNoAtime(dir_fd, name, false) catch |err| {
            gpa.free(version);
            if (openSkipped(err)) continue;
            return err;
        };
        defer sys.close(mf.fd);
        if (cand.ino != 0 and mf.stat.ino != cand.ino) {
            gpa.free(version);
            continue;
        }
        const hex = try fsx.sha256Fd(mf.fd);
        const after = try fsx.fstat(mf.fd);
        if (after.ino != mf.stat.ino or after.size != mf.stat.size or !after.isReg()) {
            gpa.free(version);
            continue;
        }

        var dig_buf: [7 + 64]u8 = undefined;
        @memcpy(dig_buf[0..7], "sha256:");
        @memcpy(dig_buf[7..], &hex);

        const mod_copy = try gpa.dupe(u8, module_name);
        errdefer gpa.free(mod_copy);
        const rel_path = if (sub_prefix.len == 0)
            try std.fmt.allocPrint(gpa, "{s}/{s}", .{ module_name, name })
        else
            try std.fmt.allocPrint(gpa, "{s}/{s}/{s}", .{ module_name, sub_prefix, name });
        errdefer gpa.free(rel_path);
        const dig_copy = try gpa.dupe(u8, &dig_buf);
        errdefer gpa.free(dig_copy);

        try mods.append(gpa, .{
            .module = mod_copy,
            .version = version,
            .path = rel_path,
            .digest = dig_copy,
            .kind = if (is_lua) .lua else .tcl,
        });
    }

    for (subdirs.items) |sub_name| {
        const sub_fd = fsx.openDir(dir_fd, sub_name, false) catch |err| {
            if (openSkipped(err)) continue;
            return err;
        };
        defer sys.close(sub_fd);
        const next_prefix = if (sub_prefix.len == 0)
            try gpa.dupe(u8, sub_name)
        else
            try std.fmt.allocPrint(gpa, "{s}/{s}", .{ sub_prefix, sub_name });
        defer gpa.free(next_prefix);
        try walkModuleDirArmed(gpa, sub_fd, dir_buf, module_name, next_prefix, statx_flags, only_filter, mods, als, seen, seen_len);
    }
}

/// Walk one or more Lmod `modules/all` directories and build a canonical
/// `ShardInventory` (unsigned; call `signInventory` to sign).
pub fn scanModulesDirs(gpa: Allocator, modules_dirs: []const []const u8, opts: ScanOptions) Error!ShardInventory {
    if (!isValidComponent(opts.target) or !isValidComponent(opts.shard)) return error.InvalidName;
    if (modules_dirs.len == 0) return error.InvalidDocument;

    const scope: Scope = opts.scope orelse
        (if (std.mem.eql(u8, opts.target, "noarch")) Scope.noarch else Scope.arch);

    var mods: std.ArrayList(ModuleRecord) = .empty;
    errdefer {
        for (mods.items) |m| m.deinit(gpa);
        mods.deinit(gpa);
    }
    var als: std.ArrayList(ModuleAlias) = .empty;
    errdefer {
        for (als.items) |al| al.deinit(gpa);
        als.deinit(gpa);
    }

    // A getdents64 dirent name points into this buffer until the next refill.
    const sub_dir_buf = try gpa.alignedAlloc(u8, .@"8", 64 * 1024);
    defer gpa.free(sub_dir_buf);

    for (modules_dirs) |root_path| {
        const statx_flags: u32 = if (fsprofile.probePath(gpa, root_path)) |prof|
            prof.statxFlags(true)
        else |_|
            0;

        const root_fd = try fsx.openDir(fsx.cwd, root_path, true);
        defer sys.close(root_fd);

        var mod_names: std.ArrayList([]u8) = .empty;
        defer {
            for (mod_names.items) |n| gpa.free(n);
            mod_names.deinit(gpa);
        }

        {
            var top_it = fsx.DirIter.initBorrowed(root_fd, sub_dir_buf);
            while (try top_it.next()) |e| {
                if (std.mem.eql(u8, e.name, ".modulerc.lua")) {
                    if (fsx.openRegularNoAtime(root_fd, e.name, false)) |rf| {
                        defer sys.close(rf.fd);
                        if (e.type == linux.DT.REG and rf.stat.ino != e.ino) continue;
                        const text = fsx.readAll(gpa, rf.fd, 512 * 1024) catch |err| switch (err) {
                            error.StreamTooLong => return error.InvalidDocument,
                            else => |er| return er,
                        };
                        defer gpa.free(text);
                        try parseModulercLua(gpa, text, &als);
                    } else |err| if (!openSkipped(err)) return err;
                    continue;
                }
                if (e.name.len == 0 or e.name[0] == '.') continue;
                if (!isDirEntry(root_fd, e, statx_flags)) continue;
                const name = try gpa.dupe(u8, e.name);
                errdefer gpa.free(name);
                try mod_names.append(gpa, name);
            }
        }

        for (mod_names.items) |mod_name| {
            const mod_fd = fsx.openDir(root_fd, mod_name, false) catch |err| {
                if (openSkipped(err)) continue;
                return err;
            };
            defer sys.close(mod_fd);
            try walkModuleDir(gpa, mod_fd, sub_dir_buf, mod_name, "", statx_flags, opts.only_filter, &mods, &als);
        }
    }

    var ts_buf: [20]u8 = undefined;
    const ts_slice = opts.generated_at orelse time_mod.formatRfc3339Utc(&ts_buf, time_mod.realtimeSec());

    var inv: ShardInventory = .{
        .schema = try gpa.dupe(u8, schema_version),
        .target = try gpa.dupe(u8, opts.target),
        .shard = try gpa.dupe(u8, opts.shard),
        .scope = scope,
        .tree = try gpa.dupe(u8, opts.tree orelse modules_dirs[0]),
        .generated_at = try gpa.dupe(u8, ts_slice),
        .producer = try gpa.dupe(u8, opts.producer),
        .modules = try mods.toOwnedSlice(gpa),
        .aliases = try als.toOwnedSlice(gpa),
    };
    try inv.canonicalize(gpa);
    return inv;
}

// ---------------------------------------------------------------------------
// Atomic, world-readable (0644) shard inventory write
// ---------------------------------------------------------------------------

fn ensureDir0755(parent: sys.fd_t, name: []const u8) sys.Error!sys.fd_t {
    var zbuf: [sys.path_max:0]u8 = undefined;
    const zname = try sys.z(&zbuf, name);
    const rc = linux.mkdirat(parent, zname.ptr, 0o755);
    const err = linux.errno(rc);
    if (err != .SUCCESS and err != .EXIST) return sys.failErrno(err);
    const fd = try fsx.openDir(parent, name, false);
    if (err == .SUCCESS) {
        // Explicit fchmod overrides restrictive build-user umask so every login node can traverse.
        _ = linux.fchmod(fd, 0o755);
    }
    return fd;
}

/// Write `inv` atomically to `<out_dir>/shards/<target>/<shard>.json` with
/// explicit `0644` permissions and `fsync`, returning the written file path.
/// Caller owns the returned path slice.
pub fn writeShardInventory(gpa: Allocator, out_dir: []const u8, inv: *const ShardInventory) Error![]u8 {
    if (!isValidComponent(inv.target) or !isValidComponent(inv.shard)) return error.InvalidName;

    // Ensure out_dir exists.
    try atomic.makedirs(out_dir);
    const out_fd = try fsx.openDir(fsx.cwd, out_dir, true);
    defer sys.close(out_fd);

    const shards_fd = try ensureDir0755(out_fd, "shards");
    defer sys.close(shards_fd);

    const target_fd = try ensureDir0755(shards_fd, inv.target);
    defer sys.close(target_fd);

    const bytes = try serializeInventoryJson(gpa, inv);
    defer gpa.free(bytes);

    var final_buf: [160]u8 = undefined;
    const final_name = std.fmt.bufPrint(&final_buf, "{s}.json", .{inv.shard}) catch return error.InvalidName;

    const pid: u32 = @intCast(linux.getpid());
    var tmp_buf: [200]u8 = undefined;
    const tmp_name = std.fmt.bufPrint(&tmp_buf, ".{s}.json.tmp.{d}", .{ inv.shard, pid }) catch return error.InvalidName;

    var ztmp_buf: [sys.path_max:0]u8 = undefined;
    const ztmp = try sys.z(&ztmp_buf, tmp_name);

    // Unlink any stale tmp with our exact PID first.
    _ = linux.unlinkat(target_fd, ztmp.ptr, 0);

    const open_rc = try sys.call(linux.openat, .{
        target_fd,
        ztmp.ptr,
        linux.O{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true },
        @as(linux.mode_t, 0o644),
    });
    const tmp_fd: sys.fd_t = @intCast(open_rc);
    var published = false;
    defer sys.close(tmp_fd);
    errdefer if (!published) {
        _ = linux.unlinkat(target_fd, ztmp.ptr, 0);
    };

    try sys.writeAll(tmp_fd, bytes);
    // Guarantee world-readable mode even under umask 0027/0077 on build nodes.
    _ = try sys.call(linux.fchmod, .{ tmp_fd, @as(linux.mode_t, 0o644) });
    _ = try sys.call(linux.fsync, .{tmp_fd});

    var zfinal_buf: [sys.path_max:0]u8 = undefined;
    const zfinal = try sys.z(&zfinal_buf, final_name);
    _ = try sys.call(linux.renameat, .{ target_fd, ztmp.ptr, target_fd, zfinal.ptr });
    published = true;
    _ = linux.fsync(target_fd);

    const trimmed_out = std.mem.trimEnd(u8, out_dir, "/");
    return std.fmt.allocPrint(gpa, "{s}/shards/{s}/{s}", .{ trimmed_out, inv.target, final_name });
}

// ---------------------------------------------------------------------------
// Minimal TOML reader for optional `targets.toml`
// ---------------------------------------------------------------------------

fn stripTomlComment(line: []const u8) []const u8 {
    var in_quote: u8 = 0;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (in_quote != 0) {
            if (c == '\\' and in_quote == '"' and i + 1 < line.len) {
                i += 1;
            } else if (c == in_quote) {
                in_quote = 0;
            }
        } else {
            if (c == '"' or c == '\'') {
                in_quote = c;
            } else if (c == '#') {
                return line[0..i];
            }
        }
    }
    return line;
}

fn unquoteTomlString(gpa: Allocator, raw: []const u8) Allocator.Error!?[]u8 {
    const t = std.mem.trim(u8, raw, " \t\r");
    if (t.len < 2) return null;
    if ((t[0] == '"' and t[t.len - 1] == '"') or (t[0] == '\'' and t[t.len - 1] == '\'')) {
        return try gpa.dupe(u8, t[1 .. t.len - 1]);
    }
    return null;
}

/// Parse a `targets.toml` mapping `[targets.<name>]` with `label`, `tree`,
/// and `partitions = [...]`.
pub fn parseTargetsToml(gpa: Allocator, text: []const u8) Allocator.Error![]TargetInfo {
    var out: std.ArrayList(TargetInfo) = .empty;
    errdefer {
        for (out.items) |t| t.deinit(gpa);
        out.deinit(gpa);
    }

    var current: ?usize = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, stripTomlComment(raw_line), " \t\r");
        if (line.len == 0) continue;
        if (line[0] == '[' and line[line.len - 1] == ']') {
            const header = std.mem.trim(u8, line[1 .. line.len - 1], " \t");
            if (std.mem.startsWith(u8, header, "targets.")) {
                var name = std.mem.trim(u8, header["targets.".len..], " \t");
                if (name.len >= 2 and ((name[0] == '"' and name[name.len - 1] == '"') or
                    (name[0] == '\'' and name[name.len - 1] == '\'')))
                {
                    name = name[1 .. name.len - 1];
                }
                if (isValidComponent(name)) {
                    try out.append(gpa, .{ .name = try gpa.dupe(u8, name) });
                    current = out.items.len - 1;
                } else {
                    current = null;
                }
            } else {
                current = null;
            }
            continue;
        }
        const idx = current orelse continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const val = std.mem.trim(u8, line[eq + 1 ..], " \t");

        if (std.mem.eql(u8, key, "label")) {
            if (try unquoteTomlString(gpa, val)) |s| {
                if (out.items[idx].label.len > 0) gpa.free(out.items[idx].label);
                out.items[idx].label = s;
            }
        } else if (std.mem.eql(u8, key, "tree")) {
            if (try unquoteTomlString(gpa, val)) |s| {
                if (out.items[idx].tree.len > 0) gpa.free(out.items[idx].tree);
                out.items[idx].tree = s;
            }
        } else if (std.mem.eql(u8, key, "partitions")) {
            if (val.len >= 2 and val[0] == '[' and val[val.len - 1] == ']') {
                var parts: std.ArrayList([]const u8) = .empty;
                errdefer {
                    for (parts.items) |p| gpa.free(p);
                    parts.deinit(gpa);
                }
                var it = std.mem.splitScalar(u8, val[1 .. val.len - 1], ',');
                while (it.next()) |elem| {
                    if (try unquoteTomlString(gpa, elem)) |s| {
                        try parts.append(gpa, s);
                    }
                }
                const next = try parts.toOwnedSlice(gpa);
                for (out.items[idx].partitions) |p| gpa.free(p);
                if (out.items[idx].partitions.len > 0) gpa.free(out.items[idx].partitions);
                out.items[idx].partitions = next;
            }
        }
    }
    return out.toOwnedSlice(gpa);
}

// ---------------------------------------------------------------------------
// Loading & Querying Multi-Shard Inventories
// ---------------------------------------------------------------------------

pub const LoadOptions = struct {
    trusted_key: ?Ed25519.PublicKey = null,
    require_signature: bool = false,
    /// Optional target filter (if non-empty, only shards for listed targets
    /// plus `noarch` shards are loaded).
    targets_filter: []const []const u8 = &.{},
};

fn targetWanted(filter: []const []const u8, target: []const u8) bool {
    if (filter.len == 0) return true;
    if (std.mem.eql(u8, target, "noarch")) return true;
    for (filter) |t| {
        if (std.mem.eql(u8, t, target)) return true;
    }
    return false;
}

fn loadJsonFile(
    gpa: Allocator,
    dir_fd: sys.fd_t,
    name: []const u8,
    full_path: []const u8,
    opts: LoadOptions,
    out: *std.ArrayList(ShardInventory),
    d_type: u8,
    d_ino: u64,
) Error!void {
    const f = fsx.openRegular(dir_fd, name, false) catch |err| {
        if (openSkipped(err)) return;
        return err;
    };
    defer sys.close(f.fd);
    if (d_type == linux.DT.REG and f.stat.ino != d_ino) return error.InvalidDocument;
    const bytes = fsx.readAll(gpa, f.fd, 64 * 1024 * 1024) catch |err| switch (err) {
        error.StreamTooLong => return error.InvalidDocument,
        else => |e| return e,
    };
    defer gpa.free(bytes);
    const after = try fsx.fstat(f.fd);
    if (after.ino != f.stat.ino or after.size != f.stat.size or !after.isReg()) return error.InvalidDocument;

    var inv = try parseInventoryJson(gpa, bytes, full_path);
    errdefer inv.deinit(gpa);

    if (!targetWanted(opts.targets_filter, inv.target)) {
        inv.deinit(gpa);
        return;
    }

    try verifyInventory(gpa, &inv, opts.trusted_key, opts.require_signature);
    try out.append(gpa, inv);
}

const ShardDirEntry = struct {
    name: []u8,
    is_dir: bool,
    dtype: u8,
    ino: u64,
};

/// Load and verify every shard inventory JSON under `inventory_dir`.
///
/// Accepts all three directory layouts:
/// 1. `<inventory_dir>/shards/<target>/<shard>.json` (canonical layout)
/// 2. `<inventory_dir>/shards/<file>.json`
/// 3. `<inventory_dir>/<file>.json`
pub fn loadInventoryDir(gpa: Allocator, inventory_dir: []const u8, opts: LoadOptions) Error![]ShardInventory {
    const root_fd = try fsx.openDir(fsx.cwd, inventory_dir, true);
    defer sys.close(root_fd);

    const statx_flags: u32 = if (fsprofile.probePath(gpa, inventory_dir)) |prof|
        prof.statxFlags(true)
    else |_|
        0;

    var out: std.ArrayList(ShardInventory) = .empty;
    errdefer {
        for (out.items) |*inv| inv.deinit(gpa);
        out.deinit(gpa);
    }

    const trimmed_root = std.mem.trimEnd(u8, inventory_dir, "/");

    // A getdents64 dirent name points into this buffer until the next refill.
    const dir_buf = try gpa.alignedAlloc(u8, .@"8", 64 * 1024);
    defer gpa.free(dir_buf);

    // 1. Check `<inventory_dir>/shards` if present.
    if (fsx.openDir(root_fd, "shards", false)) |shards_fd| {
        defer sys.close(shards_fd);
        var pending: std.ArrayList(ShardDirEntry) = .empty;
        defer {
            for (pending.items) |p| gpa.free(p.name);
            pending.deinit(gpa);
        }

        {
            var s_it = fsx.DirIter.initBorrowed(shards_fd, dir_buf);
            while (try s_it.next()) |e| {
                if (e.name.len == 0 or e.name[0] == '.') continue;
                if (isDirEntry(shards_fd, e, statx_flags)) {
                    if (!targetWanted(opts.targets_filter, e.name)) continue;
                    const name = try gpa.dupe(u8, e.name);
                    errdefer gpa.free(name);
                    try pending.append(gpa, .{
                        .name = name,
                        .is_dir = true,
                        .dtype = e.type,
                        .ino = e.ino,
                    });
                } else if (std.mem.endsWith(u8, e.name, ".json") and isRegEntry(shards_fd, e, statx_flags)) {
                    const name = try gpa.dupe(u8, e.name);
                    errdefer gpa.free(name);
                    try pending.append(gpa, .{
                        .name = name,
                        .is_dir = false,
                        .dtype = e.type,
                        .ino = e.ino,
                    });
                }
            }
        }

        for (pending.items) |p| {
            if (p.is_dir) {
                const t_fd = fsx.openDir(shards_fd, p.name, false) catch |err| {
                    if (openSkipped(err)) continue;
                    return err;
                };
                defer sys.close(t_fd);
                var t_it = fsx.DirIter.initBorrowed(t_fd, dir_buf);
                while (try t_it.next()) |te| {
                    if (te.name.len == 0 or te.name[0] == '.' or !std.mem.endsWith(u8, te.name, ".json")) continue;
                    if (!isRegEntry(t_fd, te, statx_flags)) continue;
                    const fp = try std.fmt.allocPrint(gpa, "{s}/shards/{s}/{s}", .{ trimmed_root, p.name, te.name });
                    defer gpa.free(fp);
                    try loadJsonFile(gpa, t_fd, te.name, fp, opts, &out, te.type, te.ino);
                }
            } else {
                const fp = try std.fmt.allocPrint(gpa, "{s}/shards/{s}", .{ trimmed_root, p.name });
                defer gpa.free(fp);
                try loadJsonFile(gpa, shards_fd, p.name, fp, opts, &out, p.dtype, p.ino);
            }
        }
    } else |err| if (!openSkipped(err)) return err;

    // 2. Also pick up any top-level `*.json` shard inventories.
    var r_it = fsx.DirIter.initBorrowed(root_fd, dir_buf);
    while (try r_it.next()) |e| {
        if (e.name.len == 0 or e.name[0] == '.' or !std.mem.endsWith(u8, e.name, ".json")) continue;
        if (!isRegEntry(root_fd, e, statx_flags)) continue;
        const fp = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ trimmed_root, e.name });
        defer gpa.free(fp);
        try loadJsonFile(gpa, root_fd, e.name, fp, opts, &out, e.type, e.ino);
    }

    return out.toOwnedSlice(gpa);
}

/// Wildcard glob matcher (`*` matches 0+ bytes, `?` matches 1 byte).
pub fn globMatch(pattern: []const u8, text: []const u8, case_sensitive: bool) bool {
    var pi: usize = 0;
    var ti: usize = 0;
    var star_pi: ?usize = null;
    var star_ti: usize = 0;

    while (ti < text.len) {
        if (pi < pattern.len and pattern[pi] == '*') {
            star_pi = pi;
            pi += 1;
            star_ti = ti;
        } else if (pi < pattern.len and (pattern[pi] == '?' or charEq(pattern[pi], text[ti], case_sensitive))) {
            pi += 1;
            ti += 1;
        } else if (star_pi) |sp| {
            pi = sp + 1;
            star_ti += 1;
            ti = star_ti;
        } else {
            return false;
        }
    }
    while (pi < pattern.len and pattern[pi] == '*') pi += 1;
    return pi == pattern.len;
}

fn charEq(a: u8, b: u8, case_sensitive: bool) bool {
    return if (case_sensitive) a == b else std.ascii.toLower(a) == std.ascii.toLower(b);
}

fn strEq(a: []const u8, b: []const u8, case_sensitive: bool) bool {
    if (a.len != b.len) return false;
    return if (case_sensitive) std.mem.eql(u8, a, b) else std.ascii.eqlIgnoreCase(a, b);
}

fn strStartsWith(haystack: []const u8, prefix: []const u8, case_sensitive: bool) bool {
    if (prefix.len > haystack.len) return false;
    return strEq(haystack[0..prefix.len], prefix, case_sensitive);
}

fn strContains(haystack: []const u8, needle: []const u8, case_sensitive: bool) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    if (case_sensitive) return std.mem.indexOf(u8, haystack, needle) != null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

/// One target occurrence of a matched `module/version`.
pub const TargetHit = struct {
    target: []const u8,
    scope: Scope,
    shard: []const u8,
    path: []const u8,
    digest: []const u8,
    generated_at: []const u8,
    tree: []const u8,
    /// Non-empty when matched through a `.modulerc.lua` alias (e.g. `Java/21`).
    via_alias: []const u8 = "",
};

/// Aggregated result for one `module/version` across all known targets.
pub const WhereEntry = struct {
    module: []const u8,
    version: []const u8,
    /// True if present in a `noarch` shard (available on every node type).
    is_noarch: bool,
    hits: []TargetHit,
    /// Targets that have this `module/version` (sorted).
    present_targets: [][]const u8,
    /// Known arch targets that lack this `module/version` (sorted; empty when `is_noarch`).
    missing_targets: [][]const u8,

    pub fn deinit(self: WhereEntry, gpa: Allocator) void {
        gpa.free(self.hits);
        gpa.free(self.present_targets);
        gpa.free(self.missing_targets);
    }
};

/// Query options for `queryWhere`.
pub const QueryOptions = struct {
    exact: bool = false,
    contains: bool = false,
};

/// Result of `queryWhere`. All borrowed strings point into `shards` / `target_map`.
pub const QueryResult = struct {
    known_targets: [][]const u8,
    entries: []WhereEntry,

    pub fn deinit(self: *QueryResult, gpa: Allocator) void {
        gpa.free(self.known_targets);
        for (self.entries) |e| e.deinit(gpa);
        gpa.free(self.entries);
        self.* = undefined;
    }
};

fn lessSlice(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn lessTargetHit(_: void, a: TargetHit, b: TargetHit) bool {
    return std.mem.order(u8, a.target, b.target) == .lt;
}

fn lessWhereEntry(_: void, a: WhereEntry, b: WhereEntry) bool {
    const mc = std.mem.order(u8, a.module, b.module);
    if (mc != .eq) return mc == .lt;
    return std.mem.order(u8, a.version, b.version) == .lt;
}

fn matchesQuery(
    query: []const u8,
    module: []const u8,
    version: []const u8,
    opts: QueryOptions,
) bool {
    const cs = opts.exact;
    const has_glob = std.mem.indexOfAny(u8, query, "*?") != null;

    if (std.mem.indexOfScalar(u8, query, '/')) |slash| {
        const q_mod = query[0..slash];
        const q_ver = query[slash + 1 ..];
        const mod_ok = if (has_glob)
            globMatch(q_mod, module, cs)
        else if (opts.contains)
            strContains(module, q_mod, cs)
        else
            strEq(module, q_mod, cs);
        if (!mod_ok) return false;
        if (q_ver.len == 0) return true;
        if (has_glob) return globMatch(q_ver, version, cs);
        if (opts.exact) return std.mem.eql(u8, version, q_ver);
        if (opts.contains) return strContains(version, q_ver, false);
        // Default: exact version or prefix match (`2026.4` matches `2026.4-foss-2026.1`).
        return strEq(version, q_ver, false) or strStartsWith(version, q_ver, false);
    }

    if (has_glob) return globMatch(query, module, cs);
    if (opts.contains) return strContains(module, query, cs) or strContains(version, query, cs);
    return strEq(module, query, cs);
}

fn rfc3339Frac(ts: []const u8) u32 {
    if (ts.len < 21 or ts[19] != '.') return 0;
    var n: u32 = 0;
    var scale: u32 = 100_000_000;
    var i: usize = 20;
    while (i + 1 < ts.len and scale > 0) : (i += 1) {
        const c = ts[i];
        if (!std.ascii.isDigit(c)) break;
        n += @as(u32, c - '0') * scale;
        scale /= 10;
    }
    return n;
}

fn preferWhereHit(hit: TargetHit, existing: TargetHit) bool {
    const hit_ts = parseRfc3339Utc(hit.generated_at);
    const old_ts = parseRfc3339Utc(existing.generated_at);
    if (hit_ts) |hs| {
        if (old_ts) |os| {
            if (hs != os) return hs > os;
            const hf = rfc3339Frac(hit.generated_at);
            const of = rfc3339Frac(existing.generated_at);
            if (hf != of) return hf > of;
        } else return true;
    } else if (old_ts != null) return false;
    const shard_ord = std.mem.order(u8, hit.shard, existing.shard);
    if (shard_ord != .eq) return shard_ord == .gt;
    const path_ord = std.mem.order(u8, hit.path, existing.path);
    if (path_ord != .eq) return path_ord == .gt;
    return std.mem.order(u8, hit.digest, existing.digest) == .gt;
}

/// Answer `where <query>` over a set of loaded `shards` and optional `target_map`.
///
/// Multiple shards for the same target are merged with the newest parsed
/// RFC3339 `generated_at` winning per `(target, module, version)`, then the
/// fractional second, then the shard name. Modules in `noarch` shards are
/// marked `is_noarch = true` (available on every target, `missing_targets = &.{}`).
pub fn queryWhere(
    gpa: Allocator,
    shards: []const ShardInventory,
    target_map: []const TargetInfo,
    query: []const u8,
    opts: QueryOptions,
) Allocator.Error!QueryResult {
    // 1. Collect sorted unique known arch targets from target_map + shards.
    var target_set: std.StringHashMapUnmanaged(void) = .empty;
    defer target_set.deinit(gpa);
    for (target_map) |ti| {
        if (!std.mem.eql(u8, ti.name, "noarch")) {
            try target_set.put(gpa, ti.name, {});
        }
    }
    for (shards) |sh| {
        if (sh.scope == .arch and !std.mem.eql(u8, sh.target, "noarch")) {
            try target_set.put(gpa, sh.target, {});
        }
    }
    var known: std.ArrayList([]const u8) = .empty;
    errdefer known.deinit(gpa);
    var tit = target_set.keyIterator();
    while (tit.next()) |k| try known.append(gpa, k.*);
    std.mem.sort([]const u8, known.items, {}, lessSlice);

    // 2. Group matching hits by `module\x00version`, merging duplicate
    //    `(target, module, version)` across shards by newest `generated_at`.
    const Group = struct {
        module: []const u8,
        version: []const u8,
        hits: std.ArrayList(TargetHit) = .empty,
    };
    var groups: std.StringHashMapUnmanaged(Group) = .empty;
    var key_arena = std.heap.ArenaAllocator.init(gpa);
    defer {
        var git = groups.valueIterator();
        while (git.next()) |g| g.hits.deinit(gpa);
        groups.deinit(gpa);
        key_arena.deinit();
    }
    const ka = key_arena.allocator();

    for (shards) |*sh| {
        // Build alias lookup for this shard if query matches an alias.
        var alias_targets: std.StringHashMapUnmanaged([]const u8) = .empty;
        defer alias_targets.deinit(gpa);
        for (sh.aliases) |al| {
            if (std.mem.indexOfScalar(u8, al.alias, '/')) |sl| {
                if (matchesQuery(query, al.alias[0..sl], al.alias[sl + 1 ..], opts)) {
                    try alias_targets.put(gpa, al.full, al.alias);
                }
            }
        }

        for (sh.modules) |m| {
            var matched = matchesQuery(query, m.module, m.version, opts);
            var via_alias: []const u8 = "";
            if (alias_targets.count() > 0) {
                const full_key = try std.fmt.allocPrint(ka, "{s}/{s}", .{ m.module, m.version });
                if (alias_targets.get(full_key)) |al_name| {
                    if (!matched) {
                        matched = true;
                        via_alias = al_name;
                    } else if (std.mem.indexOfScalar(u8, query, '/') != null and
                        std.ascii.eqlIgnoreCase(al_name, query) and
                        !std.ascii.eqlIgnoreCase(full_key, query))
                    {
                        via_alias = al_name;
                    }
                }
            }
            if (!matched) continue;

            const gkey = try std.fmt.allocPrint(ka, "{s}\x00{s}", .{ m.module, m.version });
            const gop = try groups.getOrPut(gpa, gkey);
            if (!gop.found_existing) {
                gop.value_ptr.* = .{ .module = m.module, .version = m.version };
            }

            const hit: TargetHit = .{
                .target = sh.target,
                .scope = sh.scope,
                .shard = sh.shard,
                .path = m.path,
                .digest = m.digest,
                .generated_at = sh.generated_at,
                .tree = sh.tree,
                .via_alias = via_alias,
            };

            // Replace if same target already recorded with older generated_at.
            var replaced = false;
            for (gop.value_ptr.hits.items) |*existing| {
                if (std.mem.eql(u8, existing.target, hit.target)) {
                    if (preferWhereHit(hit, existing.*)) existing.* = hit;
                    replaced = true;
                    break;
                }
            }
            if (!replaced) {
                try gop.value_ptr.hits.append(gpa, hit);
            }
        }
    }

    // 3. Finalize sorted `WhereEntry` list with present/missing target sets.
    var entries: std.ArrayList(WhereEntry) = .empty;
    errdefer {
        for (entries.items) |e| e.deinit(gpa);
        entries.deinit(gpa);
    }

    var git = groups.valueIterator();
    while (git.next()) |g| {
        std.mem.sort(TargetHit, g.hits.items, {}, lessTargetHit);
        var is_noarch = false;
        var present: std.ArrayList([]const u8) = .empty;
        errdefer present.deinit(gpa);
        for (g.hits.items) |h| {
            if (h.scope == .noarch) is_noarch = true;
            try present.append(gpa, h.target);
        }
        std.mem.sort([]const u8, present.items, {}, lessSlice);

        var missing: std.ArrayList([]const u8) = .empty;
        errdefer missing.deinit(gpa);
        if (!is_noarch) {
            for (known.items) |kt| {
                var found = false;
                for (present.items) |pt| {
                    if (std.mem.eql(u8, kt, pt)) {
                        found = true;
                        break;
                    }
                }
                if (!found) try missing.append(gpa, kt);
            }
        }

        const hits_owned = try g.hits.toOwnedSlice(gpa);
        errdefer gpa.free(hits_owned);
        const pres_owned = try present.toOwnedSlice(gpa);
        errdefer gpa.free(pres_owned);
        const miss_owned = try missing.toOwnedSlice(gpa);

        try entries.append(gpa, .{
            .module = g.module,
            .version = g.version,
            .is_noarch = is_noarch,
            .hits = hits_owned,
            .present_targets = pres_owned,
            .missing_targets = miss_owned,
        });
    }

    std.mem.sort(WhereEntry, entries.items, {}, lessWhereEntry);
    return .{
        .known_targets = try known.toOwnedSlice(gpa),
        .entries = try entries.toOwnedSlice(gpa),
    };
}

/// Parse an RFC 3339 UTC timestamp (`YYYY-MM-DDTHH:MM:SSZ`) into Unix epoch seconds.
pub fn parseRfc3339Utc(ts: []const u8) ?i64 {
    if (ts.len < 20) return null;
    if (ts[4] != '-' or ts[7] != '-' or (ts[10] != 'T' and ts[10] != ' ') or
        ts[13] != ':' or ts[16] != ':' or ts[ts.len - 1] != 'Z')
    {
        return null;
    }
    const year = std.fmt.parseInt(i64, ts[0..4], 10) catch return null;
    const month = std.fmt.parseInt(u8, ts[5..7], 10) catch return null;
    const day = std.fmt.parseInt(u8, ts[8..10], 10) catch return null;
    const hour = std.fmt.parseInt(i64, ts[11..13], 10) catch return null;
    const min = std.fmt.parseInt(i64, ts[14..16], 10) catch return null;
    const sec = std.fmt.parseInt(i64, ts[17..19], 10) catch return null;
    if (month < 1 or month > 12 or day < 1 or day > time_mod.daysInMonth(year, month)) return null;
    if (hour < 0 or hour > 23 or min < 0 or min > 59 or sec < 0 or sec > 60) return null;
    const days = time_mod.daysFromCivil(year, month, day);
    return days * 86_400 + hour * 3600 + min * 60 + sec;
}

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

test "isValidComponent rejects path traversal and accepts normal target/shard names" {
    try std.testing.expect(isValidComponent("x86_64-zen4"));
    try std.testing.expect(isValidComponent("shard-01"));
    try std.testing.expect(isValidComponent("zen4_gpu.v2"));
    try std.testing.expect(!isValidComponent(""));
    try std.testing.expect(!isValidComponent(".hidden"));
    try std.testing.expect(!isValidComponent("../escape"));
    try std.testing.expect(!isValidComponent("a/b"));
    try std.testing.expect(!isValidComponent("has space"));
}

test "parseSigningKey and parsePublicKey round-trip hex and RFC 8410 PEM" {
    const seed: [32]u8 = @splat(0x42);
    const hex_seed = encodeHex(32, &seed);
    const kp_hex = try parseSigningKey(&hex_seed);
    const pub_hex = encodeHex(32, &kp_hex.public_key.toBytes());
    const pk_hex = try parsePublicKey(&pub_hex);
    try std.testing.expectEqualSlices(u8, &kp_hex.public_key.toBytes(), &pk_hex.toBytes());

    // Construct RFC 8410 PKCS#8 DER for `seed` and PEM-encode it.
    const pkcs8_hdr = [_]u8{
        0x30, 0x2e, 0x02, 0x01, 0x00,
        0x30, 0x05, 0x06, 0x03, 0x2b,
        0x65, 0x70, 0x04, 0x22, 0x04,
        0x20,
    };
    var pkcs8_der: [48]u8 = undefined;
    @memcpy(pkcs8_der[0..16], &pkcs8_hdr);
    @memcpy(pkcs8_der[16..48], &seed);
    var b64_priv: [128]u8 = undefined;
    const priv_b64 = std.base64.standard.Encoder.encode(&b64_priv, &pkcs8_der);
    var priv_pem_buf: [256]u8 = undefined;
    const priv_pem = try std.fmt.bufPrint(&priv_pem_buf, "-----BEGIN PRIVATE KEY-----\n{s}\n-----END PRIVATE KEY-----\n", .{priv_b64});
    const kp_pem = try parseSigningKey(priv_pem);
    try std.testing.expectEqualSlices(u8, &kp_hex.public_key.toBytes(), &kp_pem.public_key.toBytes());

    // Construct RFC 8410 SPKI DER for `public_key` and PEM-encode it.
    const spki_hdr = [_]u8{
        0x30, 0x2a, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70,
        0x03, 0x21, 0x00,
    };
    const pk_bytes = kp_hex.public_key.toBytes();
    var spki_der: [44]u8 = undefined;
    @memcpy(spki_der[0..12], &spki_hdr);
    @memcpy(spki_der[12..44], &pk_bytes);
    var b64_pub: [128]u8 = undefined;
    const pub_b64 = std.base64.standard.Encoder.encode(&b64_pub, &spki_der);
    var pub_pem_buf: [256]u8 = undefined;
    const pub_pem = try std.fmt.bufPrint(&pub_pem_buf, "-----BEGIN PUBLIC KEY-----\n{s}\n-----END PUBLIC KEY-----\n", .{pub_b64});
    const pk_pem = try parsePublicKey(pub_pem);
    try std.testing.expectEqualSlices(u8, &kp_hex.public_key.toBytes(), &pk_pem.toBytes());
}

test "parseModulercLua extracts aliases and ignores Lua comments" {
    const gpa = std.testing.allocator;
    const src =
        \\-- module_version("Fake/1.0", "1")
        \\module_version("Java/21.0.8", "21", "default")
        \\module_version(
        \\    "Python/3.12.7-GCCcore-14.2.0",
        \\    "3.12"
        \\)
    ;
    var out: std.ArrayList(ModuleAlias) = .empty;
    defer {
        for (out.items) |al| al.deinit(gpa);
        out.deinit(gpa);
    }
    try parseModulercLua(gpa, src, &out);
    try std.testing.expectEqual(@as(usize, 2), out.items.len);
    try std.testing.expectEqualStrings("Java/21", out.items[0].alias);
    try std.testing.expectEqualStrings("Java/21.0.8", out.items[0].full);
    try std.testing.expectEqualStrings("Python/3.12", out.items[1].alias);
    try std.testing.expectEqualStrings("Python/3.12.7-GCCcore-14.2.0", out.items[1].full);
}

test "scanModulesDirs, sign, atomic write, verify, tamper detection, and multi-target queryWhere" {
    const gpa = std.testing.allocator;
    const scratch = try @import("test_support.zig").ScratchDir.init(gpa, "inv-e2e");
    defer scratch.deinit();

    // Build fake module trees for 3 targets + noarch.
    const z2_dir = try std.fmt.allocPrint(gpa, "{s}/tree-zen2/modules/all", .{scratch.path});
    defer gpa.free(z2_dir);
    const z4_dir = try std.fmt.allocPrint(gpa, "{s}/tree-zen4/modules/all", .{scratch.path});
    defer gpa.free(z4_dir);
    const gpu_dir = try std.fmt.allocPrint(gpa, "{s}/tree-gpu/modules/all", .{scratch.path});
    defer gpa.free(gpu_dir);
    const noarch_dir = try std.fmt.allocPrint(gpa, "{s}/tree-noarch/modules/all", .{scratch.path});
    defer gpa.free(noarch_dir);
    const inv_dir = try std.fmt.allocPrint(gpa, "{s}/inventory", .{scratch.path});
    defer gpa.free(inv_dir);

    const subdirs = [_]struct { base: []const u8, sub: []const u8 }{
        .{ .base = z2_dir, .sub = "dask" },
        .{ .base = z2_dir, .sub = "Java" },
        .{ .base = z4_dir, .sub = "dask" },
        .{ .base = gpu_dir, .sub = "GROMACS" },
        .{ .base = noarch_dir, .sub = "texlive" },
    };
    for (subdirs) |sd| {
        const p = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ sd.base, sd.sub });
        defer gpa.free(p);
        try atomic.makedirs(p);
    }
    const writeTestFile = struct {
        fn put(dir_fd: sys.fd_t, rel: []const u8, body: []const u8) !void {
            var zbuf: [sys.path_max:0]u8 = undefined;
            const zrel = try sys.z(&zbuf, rel);
            const fd = try sys.openat(dir_fd, zrel, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644);
            defer sys.close(fd);
            try sys.writeAll(fd, body);
        }
    }.put;
    // Re-open and write modulefiles.
    {
        const d1 = try fsx.openDir(fsx.cwd, z2_dir, true);
        defer sys.close(d1);
        try writeTestFile(d1, "dask/2026.1.0-foss-2026.1.lua", "help([[dask zen2]])\n");
        try writeTestFile(d1, "Java/21.0.8.lua", "help([[java]])\n");
        try writeTestFile(d1, "Java/.modulerc.lua", "module_version(\"Java/21.0.8\", \"21\")\n");

        const d2 = try fsx.openDir(fsx.cwd, z4_dir, true);
        defer sys.close(d2);
        try writeTestFile(d2, "dask/2026.1.0-foss-2026.1.lua", "help([[dask zen4]])\n");

        const d3 = try fsx.openDir(fsx.cwd, gpu_dir, true);
        defer sys.close(d3);
        try writeTestFile(d3, "GROMACS/2026.4-foss-2026.1-CUDA-12.6.lua", "help([[gromacs gpu]])\n");

        const d4 = try fsx.openDir(fsx.cwd, noarch_dir, true);
        defer sys.close(d4);
        try writeTestFile(d4, "texlive/20250308.lua", "help([[texlive noarch]])\n");
    }

    const kp = try Ed25519.KeyPair.generateDeterministic(@splat(0x11));
    const other_kp = try Ed25519.KeyPair.generateDeterministic(@splat(0x22));

    const specs = [_]struct { target: []const u8, shard: []const u8, dir: []const u8 }{
        .{ .target = "x86_64-zen2", .shard = "shard-01", .dir = z2_dir },
        .{ .target = "x86_64-zen4", .shard = "shard-01", .dir = z4_dir },
        .{ .target = "x86_64-gpu", .shard = "shard-01", .dir = gpu_dir },
        .{ .target = "noarch", .shard = "full", .dir = noarch_dir },
    };

    var written_path: []u8 = "";
    defer if (written_path.len > 0) gpa.free(written_path);
    for (specs) |sp| {
        var inv = try scanModulesDirs(gpa, &.{sp.dir}, .{
            .target = sp.target,
            .shard = sp.shard,
            .generated_at = "2026-12-15T10:00:00Z",
        });
        defer inv.deinit(gpa);
        try signInventory(gpa, &inv, kp);
        const wp = try writeShardInventory(gpa, inv_dir, &inv);
        if (written_path.len == 0) written_path = wp else gpa.free(wp);
    }

    // Verify written file mode is world-readable 0644.
    const wf = try fsx.openRegular(fsx.cwd, written_path, false);
    defer sys.close(wf.fd);
    try std.testing.expectEqual(@as(u32, 0o644), wf.stat.mode & 0o777);

    // Load with trusted key succeeds; wrong key fails with PublicKeyMismatch.
    try std.testing.expectError(error.PublicKeyMismatch, loadInventoryDir(gpa, inv_dir, .{
        .trusted_key = other_kp.public_key,
    }));

    const loaded = try loadInventoryDir(gpa, inv_dir, .{
        .trusted_key = kp.public_key,
        .require_signature = true,
    });
    defer {
        for (loaded) |*inv| inv.deinit(gpa);
        gpa.free(loaded);
    }
    try std.testing.expectEqual(@as(usize, 4), loaded.len);

    // Query `dask` -> present on zen2 + zen4, missing on gpu!
    var qr = try queryWhere(gpa, loaded, &.{}, "dask", .{});
    defer qr.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), qr.entries.len);
    try std.testing.expect(!qr.entries[0].is_noarch);
    try std.testing.expectEqual(@as(usize, 2), qr.entries[0].present_targets.len);
    try std.testing.expectEqual(@as(usize, 1), qr.entries[0].missing_targets.len);
    try std.testing.expectEqualStrings("x86_64-gpu", qr.entries[0].missing_targets[0]);

    // Query `Java/21` via .modulerc.lua alias!
    var qa = try queryWhere(gpa, loaded, &.{}, "Java/21", .{});
    defer qa.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), qa.entries.len);
    try std.testing.expectEqualStrings("21.0.8", qa.entries[0].version);
    try std.testing.expectEqualStrings("Java/21", qa.entries[0].hits[0].via_alias);

    // Query `texlive` (noarch) -> is_noarch = true, 0 missing targets!
    var qn = try queryWhere(gpa, loaded, &.{}, "texlive", .{});
    defer qn.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), qn.entries.len);
    try std.testing.expect(qn.entries[0].is_noarch);
    try std.testing.expectEqual(@as(usize, 0), qn.entries[0].missing_targets.len);

    // Tamper with one byte of the JSON file -> verify rejects with PayloadDigestMismatch!
    const raw = blk: {
        const rf = try fsx.openRegular(fsx.cwd, written_path, false);
        defer sys.close(rf.fd);
        break :blk try fsx.readAll(gpa, rf.fd, 1024 * 1024);
    };
    defer gpa.free(raw);
    const pos = std.mem.indexOf(u8, raw, "dask").?;
    raw[pos] = 'D';
    try writeTestFile(fsx.cwd, written_path, raw);
    try std.testing.expectError(error.PayloadDigestMismatch, loadInventoryDir(gpa, inv_dir, .{
        .trusted_key = kp.public_key,
    }));
}

test "parseTargetsToml reads labels, trees, and partitions" {
    const gpa = std.testing.allocator;
    const toml_text =
        \\# Site target mapping
        \\[targets.x86_64-zen2]
        \\label = "AMD Zen 2"
        \\tree = "/opt/sw/zen2/modules/all"
        \\partitions = ["cpu", "fat"]
        \\
        \\[targets.x86_64-gpu]
        \\label = "GPU Nodes"
        \\tree = "/opt/sw/gpu/modules/all"
        \\partitions = ["gpu_a", "gpu_h"]
    ;
    const infos = try parseTargetsToml(gpa, toml_text);
    defer {
        for (infos) |ti| ti.deinit(gpa);
        gpa.free(infos);
    }
    try std.testing.expectEqual(@as(usize, 2), infos.len);
    try std.testing.expectEqualStrings("x86_64-zen2", infos[0].name);
    try std.testing.expectEqualStrings("AMD Zen 2", infos[0].label);
    try std.testing.expectEqual(@as(usize, 2), infos[0].partitions.len);
    try std.testing.expectEqualStrings("gpu_h", infos[1].partitions[1]);
}

test "canonicalize rejects conflicting digests and collapses exact duplicates" {
    const gpa = std.testing.allocator;
    var same_buf: [71]u8 = undefined;
    @memcpy(same_buf[0..7], "sha256:");
    @memset(same_buf[7..], 'a');
    const same = &same_buf;
    var other_buf: [71]u8 = undefined;
    @memcpy(other_buf[0..7], "sha256:");
    @memset(other_buf[7..], 'b');
    const other = &other_buf;

    var dup = try gpa.alloc(ModuleRecord, 2);
    dup[0] = try (ModuleRecord{ .module = "m", .version = "1", .path = "m/1.lua", .digest = same }).clone(gpa);
    dup[1] = try (ModuleRecord{ .module = "m", .version = "1", .path = "m/1.lua", .digest = same }).clone(gpa);
    var inv = ShardInventory{
        .schema = schema_version,
        .target = "t",
        .shard = "s",
        .scope = .arch,
        .tree = "tree",
        .generated_at = "2026-12-15T10:00:00Z",
        .producer = "p",
        .modules = dup,
        .aliases = try gpa.alloc(ModuleAlias, 0),
    };
    defer {
        for (inv.modules) |m| m.deinit(gpa);
        gpa.free(inv.modules);
        gpa.free(inv.aliases);
    }
    try inv.canonicalize(gpa);
    try std.testing.expectEqual(@as(usize, 1), inv.modules.len);

    var clash = try gpa.alloc(ModuleRecord, 2);
    clash[0] = try (ModuleRecord{ .module = "m", .version = "1", .path = "m/1.lua", .digest = same }).clone(gpa);
    clash[1] = try (ModuleRecord{ .module = "m", .version = "1", .path = "m/1.lua", .digest = other }).clone(gpa);
    var bad = inv;
    bad.modules = clash;
    defer {
        for (bad.modules) |m| m.deinit(gpa);
        gpa.free(bad.modules);
    }
    try std.testing.expectError(error.ConflictingDigest, bad.canonicalize(gpa));
}

test "queryWhere orders generated_at by parsed time, not raw bytes" {
    const gpa = std.testing.allocator;
    var dig_buf: [71]u8 = undefined;
    @memcpy(dig_buf[0..7], "sha256:");
    @memset(dig_buf[7..], 'a');
    const dig = &dig_buf;
    var early = [_]ModuleRecord{.{ .module = "foo", .version = "1", .path = "foo/1.lua", .digest = dig }};
    var late = [_]ModuleRecord{.{ .module = "foo", .version = "1", .path = "foo/1.lua", .digest = dig }};
    const shards = [_]ShardInventory{
        .{
            .schema = schema_version,
            .target = "zen",
            .shard = "lexicographically-later",
            .scope = .arch,
            .tree = "/tree",
            .generated_at = "2026-12-15T10:00:00Z",
            .producer = "p",
            .modules = &early,
            .aliases = &.{},
        },
        .{
            .schema = schema_version,
            .target = "zen",
            .shard = "fraction",
            .scope = .arch,
            .tree = "/tree",
            .generated_at = "2026-12-15T10:00:00.5Z",
            .producer = "p",
            .modules = &late,
            .aliases = &.{},
        },
    };
    var qr = try queryWhere(gpa, &shards, &.{}, "foo", .{});
    defer qr.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), qr.entries.len);
    try std.testing.expectEqualStrings("fraction", qr.entries[0].hits[0].shard);
}

test "a repeated partitions key replaces the previous list" {
    const gpa = std.testing.allocator;
    const text =
        \\[targets.zen]
        \\partitions = ["cpu", "fat"]
        \\partitions = ["gpu"]
    ;
    const infos = try parseTargetsToml(gpa, text);
    defer {
        for (infos) |ti| ti.deinit(gpa);
        gpa.free(infos);
    }
    try std.testing.expectEqual(@as(usize, 1), infos[0].partitions.len);
    try std.testing.expectEqualStrings("gpu", infos[0].partitions[0]);
}

test "scanModulesDirs does not follow a module symlink or a directory cycle" {
    const gpa = std.testing.allocator;
    const scratch = try @import("test_support.zig").ScratchDir.init(gpa, "inv-nofollow");
    defer scratch.deinit();
    const all = try std.fmt.allocPrint(gpa, "{s}/modules/all", .{scratch.path});
    defer gpa.free(all);
    const root = try std.fmt.allocPrint(gpa, "{s}/demo", .{all});
    defer gpa.free(root);
    try atomic.makedirs(root);
    const dir = try fsx.openDir(fsx.cwd, root, false);
    defer sys.close(dir);
    {
        var zbuf: [sys.path_max:0]u8 = undefined;
        const zname = try sys.z(&zbuf, "1.0.lua");
        const fd = try sys.openat(dir, zname, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644);
        defer sys.close(fd);
        try sys.writeAll(fd, "help([[real]])\n");
    }
    {
        var zlink: [sys.path_max:0]u8 = undefined;
        const link = try sys.z(&zlink, "evil.lua");
        var ztgt: [sys.path_max:0]u8 = undefined;
        const tgt = try sys.z(&ztgt, "1.0.lua");
        _ = try sys.call(linux.symlinkat, .{ tgt.ptr, dir, link.ptr });
        var zloop: [sys.path_max:0]u8 = undefined;
        const loop = try sys.z(&zloop, "loop");
        var zdot: [sys.path_max:0]u8 = undefined;
        const dot = try sys.z(&zdot, ".");
        _ = try sys.call(linux.symlinkat, .{ dot.ptr, dir, loop.ptr });
    }
    var inv = try scanModulesDirs(gpa, &.{all}, .{
        .target = "zen",
        .shard = "s",
        .generated_at = "2026-12-15T10:00:00Z",
    });
    defer inv.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), inv.modules.len);
    try std.testing.expectEqualStrings("1.0", inv.modules[0].version);
}

test "each module and shard walk allocates its own directory buffer" {
    const BigCount = struct {
        parent: std.mem.Allocator,
        n: usize = 0,
        const vtable = std.mem.Allocator.VTable{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        };

        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (len == 64 * 1024) self.n += 1;
            return self.parent.rawAlloc(len, alignment, ret_addr);
        }

        fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.parent.rawResize(memory, alignment, new_len, ret_addr);
        }

        fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.parent.rawRemap(memory, alignment, new_len, ret_addr);
        }

        fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.parent.rawFree(memory, alignment, ret_addr);
        }

        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &vtable };
        }
    };

    const put = struct {
        fn file(dir: sys.fd_t, rel: []const u8, body: []const u8) !void {
            var zbuf: [sys.path_max:0]u8 = undefined;
            const zrel = try sys.z(&zbuf, rel);
            const fd = try sys.openat(dir, zrel, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644);
            defer sys.close(fd);
            try sys.writeAll(fd, body);
        }
    }.file;

    const gpa = std.testing.allocator;
    var counter = BigCount{ .parent = gpa };
    const alloc = counter.allocator();
    const scratch = try @import("test_support.zig").ScratchDir.init(gpa, "inv-buf");
    defer scratch.deinit();

    const all = try std.fmt.allocPrint(gpa, "{s}/modules/all", .{scratch.path});
    defer gpa.free(all);
    const all2 = try std.fmt.allocPrint(gpa, "{s}/modules/more", .{scratch.path});
    defer gpa.free(all2);
    const inv_dir = try std.fmt.allocPrint(gpa, "{s}/inventory", .{scratch.path});
    defer gpa.free(inv_dir);
    for ([_][]const u8{
        "demo/extra",
        "other",
        "third",
    }) |rel| {
        const p = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ all, rel });
        defer gpa.free(p);
        try atomic.makedirs(p);
    }
    const side = try std.fmt.allocPrint(gpa, "{s}/side", .{all2});
    defer gpa.free(side);
    try atomic.makedirs(side);

    {
        const all_fd = try fsx.openDir(fsx.cwd, all, true);
        defer sys.close(all_fd);
        try put(all_fd, ".modulerc.lua", "module_version(\"demo/1.0\", \"one\")\n");
        try put(all_fd, "demo/1.0.lua", "help([[one]])\n");
        try put(all_fd, "demo/extra/2.0.lua", "help([[two]])\n");
        try put(all_fd, "other/3.0.lua", "help([[three]])\n");
        try put(all_fd, "third/4.0.lua", "help([[four]])\n");
        const more_fd = try fsx.openDir(fsx.cwd, all2, true);
        defer sys.close(more_fd);
        try put(more_fd, "side/9.0.lua", "help([[side]])\n");
    }

    counter.n = 0;
    var inv = try scanModulesDirs(alloc, &.{ all, all2 }, .{
        .target = "zen",
        .shard = "s",
        .generated_at = "2026-12-15T10:00:00Z",
    });
    defer inv.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), counter.n);
    try std.testing.expectEqual(@as(usize, 5), inv.modules.len);
    var saw_root = false;
    var saw_nested = false;
    var saw_other = false;
    var saw_third = false;
    var saw_side = false;
    for (inv.modules) |m| {
        if (std.mem.eql(u8, m.path, "demo/1.0.lua")) {
            saw_root = true;
            try std.testing.expectEqualStrings("demo", m.module);
            try std.testing.expectEqualStrings("1.0", m.version);
        }
        if (std.mem.eql(u8, m.path, "demo/extra/2.0.lua")) {
            saw_nested = true;
            try std.testing.expectEqualStrings("demo", m.module);
            try std.testing.expectEqualStrings("extra/2.0", m.version);
        }
        if (std.mem.eql(u8, m.path, "other/3.0.lua")) {
            saw_other = true;
            try std.testing.expectEqualStrings("other", m.module);
            try std.testing.expectEqualStrings("3.0", m.version);
        }
        if (std.mem.eql(u8, m.path, "third/4.0.lua")) {
            saw_third = true;
            try std.testing.expectEqualStrings("third", m.module);
            try std.testing.expectEqualStrings("4.0", m.version);
        }
        if (std.mem.eql(u8, m.path, "side/9.0.lua")) {
            saw_side = true;
            try std.testing.expectEqualStrings("side", m.module);
            try std.testing.expectEqualStrings("9.0", m.version);
        }
    }
    try std.testing.expect(saw_root and saw_nested and saw_other and saw_third and saw_side);
    try std.testing.expectEqual(@as(usize, 1), inv.aliases.len);
    try std.testing.expectEqualStrings("demo/one", inv.aliases[0].alias);
    try std.testing.expectEqualStrings("demo/1.0", inv.aliases[0].full);

    const kp = try Ed25519.KeyPair.generateDeterministic(@splat(0x31));
    try signInventory(alloc, &inv, kp);
    const written = try writeShardInventory(alloc, inv_dir, &inv);
    defer alloc.free(written);
    const raw = blk: {
        const rf = try fsx.openRegular(fsx.cwd, written, false);
        defer sys.close(rf.fd);
        break :blk try fsx.readAll(alloc, rf.fd, 1024 * 1024);
    };
    defer alloc.free(raw);
    try std.testing.expect(raw.len < 64 * 1024);

    const shards = try std.fmt.allocPrint(gpa, "{s}/shards", .{inv_dir});
    defer gpa.free(shards);
    const other_target = try std.fmt.allocPrint(gpa, "{s}/othertarget", .{shards});
    defer gpa.free(other_target);
    try atomic.makedirs(other_target);
    {
        const shards_fd = try fsx.openDir(fsx.cwd, shards, false);
        defer sys.close(shards_fd);
        try put(shards_fd, "loose.json", raw);
        try put(shards_fd, "notes.txt", "skip\n");
        try put(shards_fd, ".hidden.json", raw);
        try put(shards_fd, "othertarget/copy.json", raw);
        const inv_fd = try fsx.openDir(fsx.cwd, inv_dir, false);
        defer sys.close(inv_fd);
        try put(inv_fd, "root.json", raw);
    }

    const before_load = counter.n;
    const loaded = try loadInventoryDir(alloc, inv_dir, .{
        .trusted_key = kp.public_key,
        .require_signature = true,
    });
    defer {
        for (loaded) |*item| item.deinit(alloc);
        alloc.free(loaded);
    }
    try std.testing.expectEqual(before_load + 1, counter.n);
    try std.testing.expectEqual(@as(usize, 4), loaded.len);
    const loose = try std.fmt.allocPrint(gpa, "{s}/shards/loose.json", .{inv_dir});
    defer gpa.free(loose);
    const copy = try std.fmt.allocPrint(gpa, "{s}/shards/othertarget/copy.json", .{inv_dir});
    defer gpa.free(copy);
    const root_json = try std.fmt.allocPrint(gpa, "{s}/root.json", .{inv_dir});
    defer gpa.free(root_json);
    var saw_written = false;
    var saw_loose = false;
    var saw_copy = false;
    var saw_root_json = false;
    for (loaded) |item| {
        try std.testing.expect(!std.mem.endsWith(u8, item.source_path, "/notes.txt"));
        try std.testing.expect(!std.mem.endsWith(u8, item.source_path, "/.hidden.json"));
        if (std.mem.eql(u8, item.source_path, written)) saw_written = true;
        if (std.mem.eql(u8, item.source_path, loose)) saw_loose = true;
        if (std.mem.eql(u8, item.source_path, copy)) saw_copy = true;
        if (std.mem.eql(u8, item.source_path, root_json)) saw_root_json = true;
    }
    try std.testing.expect(saw_written and saw_loose and saw_copy and saw_root_json);
}

var listed_unstored_slot: [1]u8 = .{0x5a};

const ListedNames = struct {
    allocator: Allocator,
    slots: [][]u8,
    filled: usize = 0,

    fn init(allocator: Allocator, capacity: usize) Allocator.Error!ListedNames {
        const slots = try allocator.alloc([]u8, capacity);
        for (slots) |*slot| slot.* = listed_unstored_slot[0..];
        return .{ .allocator = allocator, .slots = slots };
    }

    fn deinit(self: *ListedNames) void {
        for (self.slots[0..self.filled]) |name| self.allocator.free(name);
        self.allocator.free(self.slots);
        self.* = undefined;
    }

    fn store(self: *ListedNames, len: usize) Allocator.Error![]u8 {
        std.debug.assert(self.filled < self.slots.len);
        const name = try self.allocator.alloc(u8, len);
        self.slots[self.filled] = name;
        self.filled += 1;
        return name;
    }
};

fn storeTwoListedNames(allocator: Allocator) !void {
    var listed = try ListedNames.init(allocator, 4);
    defer listed.deinit();
    const first = try listed.store(4);
    @memset(first, 'a');
    const second = try listed.store(4);
    @memset(second, 'b');
    const extra = try allocator.alloc(u8, 8);
    defer allocator.free(extra);
}

test "a refill setup failure frees only stored names" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, storeTwoListedNames, .{});
}

const DirBufCount = struct {
    parent: Allocator,
    allocs: usize = 0,
    frees: usize = 0,
    const vtable = Allocator.VTable{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (len == 64 * 1024) self.allocs += 1;
        return self.parent.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        return self.parent.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        return self.parent.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (memory.len == 64 * 1024) self.frees += 1;
        self.parent.rawFree(memory, alignment, ret_addr);
    }

    fn allocator(self: *@This()) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }
};

test "a listed module name stays after the directory buffer refills" {
    const gpa = std.testing.allocator;
    const scratch = try @import("test_support.zig").ScratchDir.init(gpa, "inv-batch");
    defer scratch.deinit();

    const all = try std.fmt.allocPrint(gpa, "{s}/modules/all", .{scratch.path});
    defer gpa.free(all);
    try atomic.makedirs(all);

    // A linux_dirent64 record is the 19-byte header, the name, and a NUL.
    // 280 names of 248 bytes do not fit in one 64 KiB getdents64 buffer.
    const batch_n: usize = 280;
    const name_len: usize = 248;
    var listed = try ListedNames.init(gpa, batch_n + 1);
    defer listed.deinit();

    const all_fd = try fsx.openDir(fsx.cwd, all, true);
    defer sys.close(all_fd);
    for (0..batch_n) |i| {
        const name = try listed.store(name_len);
        @memset(name, 'm');
        const suffix = try std.fmt.bufPrint(name[name_len - 4 ..], "{d:0>4}", .{i});
        try std.testing.expectEqual(@as(usize, 4), suffix.len);

        const dirp = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ all, name });
        defer gpa.free(dirp);
        try atomic.makedirs(dirp);

        var rel_buf: [name_len + 16]u8 = undefined;
        const rel = try std.fmt.bufPrint(&rel_buf, "{s}/1.0.lua", .{name});
        var zbuf: [sys.path_max:0]u8 = undefined;
        const zrel = try sys.z(&zbuf, rel);
        const fd = try sys.openat(all_fd, zrel, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644);
        defer sys.close(fd);
        try sys.writeAll(fd, "help([[m]])\n");
    }
    try std.testing.expectEqual(batch_n, listed.filled);
    try std.testing.expectEqual(@as(usize, 1), listed.slots[batch_n].len);
    try std.testing.expectEqual(@intFromPtr(&listed_unstored_slot), @intFromPtr(listed.slots[batch_n].ptr));

    const nested = try std.fmt.allocPrint(gpa, "{s}/{s}/extra", .{ all, listed.slots[0] });
    defer gpa.free(nested);
    try atomic.makedirs(nested);
    {
        var rel_buf: [name_len + 32]u8 = undefined;
        const rel = try std.fmt.bufPrint(&rel_buf, "{s}/extra/2.0.lua", .{listed.slots[0]});
        var zbuf: [sys.path_max:0]u8 = undefined;
        const zrel = try sys.z(&zbuf, rel);
        const fd = try sys.openat(all_fd, zrel, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644);
        defer sys.close(fd);
        try sys.writeAll(fd, "help([[x]])\n");
    }

    var counter = DirBufCount{ .parent = gpa };
    const alloc = counter.allocator();
    var inv = try scanModulesDirs(alloc, &.{all}, .{
        .target = "zen",
        .shard = "s",
        .generated_at = "2026-12-15T10:00:00Z",
    });
    defer inv.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), counter.allocs);
    try std.testing.expectEqual(@as(usize, 1), counter.frees);
    try std.testing.expectEqual(batch_n + 1, inv.modules.len);

    var seen = try gpa.alloc(bool, batch_n);
    defer gpa.free(seen);
    @memset(seen, false);
    var saw_nested = false;
    for (inv.modules) |m| {
        try std.testing.expectEqual(name_len, m.module.len);
        const idx = try std.fmt.parseInt(usize, m.module[name_len - 4 ..], 10);
        try std.testing.expect(idx < batch_n);
        try std.testing.expectEqualStrings(listed.slots[idx], m.module);
        if (std.mem.endsWith(u8, m.path, "/extra/2.0.lua")) {
            try std.testing.expectEqual(@as(usize, 0), idx);
            const expect_path = try std.fmt.allocPrint(gpa, "{s}/extra/2.0.lua", .{listed.slots[0]});
            defer gpa.free(expect_path);
            try std.testing.expectEqualStrings(expect_path, m.path);
            try std.testing.expectEqualStrings("extra/2.0", m.version);
            saw_nested = true;
        } else {
            const expect_path = try std.fmt.allocPrint(gpa, "{s}/1.0.lua", .{listed.slots[idx]});
            defer gpa.free(expect_path);
            try std.testing.expectEqualStrings(expect_path, m.path);
            try std.testing.expectEqualStrings("1.0", m.version);
            try std.testing.expect(!seen[idx]);
            seen[idx] = true;
        }
    }
    try std.testing.expect(saw_nested);
    for (seen) |ok| try std.testing.expect(ok);
}
