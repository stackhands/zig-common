//! Seed inputs for the fuzz tests.
//! The `.bin` and `.gz` seeds are byte literals and strings in this file.
//! Plain-text seeds are read from `src/fuzz_corpus/`.
//! `std.testing.Smith.slice` reads a little-endian `u32` length before the
//! bytes, so each seed is framed with that length.
const std = @import("std");
const Io = std.Io;

/// One named seed input.
pub const Seed = struct {
    name: []const u8,
    bytes: []const u8,
};

/// The seeds written in this file. Each name is the name of the corpus
/// file the bytes came from.
pub const inline_seeds = [_]Seed{
    .{
        .name = "dirent-bad.bin",
        .bytes = &[_]u8{
            0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x08, 0x7a, 0x7a,
        },
    },
    .{
        .name = "dirent-two.bin",
        .bytes = &[_]u8{
            0x07, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x18, 0x00, 0x08, 0x61, 0x00, 0x00, 0x00, 0x00,
            0x07, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x18, 0x00, 0x04, 0x62, 0x00, 0x00, 0x00, 0x00,
        },
    },
    .{ .name = "empty.bin", .bytes = "" },
    .{
        .name = "gzip-empty.gz",
        .bytes = &[_]u8{
            0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x02, 0x03, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
        },
    },
    .{
        .name = "gzip-hello.gz",
        .bytes = &[_]u8{
            0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x02, 0x03, 0xcb, 0x48, 0xcd, 0xc9, 0xc9, 0x57,
            0x48, 0xaf, 0xca, 0x2c, 0xe0, 0x02, 0x00, 0x39,
            0x7c, 0x63, 0x56, 0x0b, 0x00, 0x00, 0x00,
        },
    },
    .{
        .name = "gzip-padded.gz",
        .bytes = &[_]u8{
            0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x02, 0x03, 0xcb, 0x48, 0xcd, 0xc9, 0xc9, 0x57,
            0x48, 0xaf, 0xca, 0x2c, 0xe0, 0x02, 0x00, 0x39,
            0x7c, 0x63, 0x56, 0x0b, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00,
        },
    },
    .{
        .name = "gzip-truncated.gz",
        .bytes = &[_]u8{
            0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x02, 0x03, 0xcb, 0x48,
        },
    },
    .{
        .name = "gzip-two-members.gz",
        .bytes = &[_]u8{
            0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x02, 0x03, 0x4b, 0xcb, 0x2c, 0x2a, 0x2e, 0xe1,
            0x02, 0x00, 0x2a, 0xb3, 0x4a, 0xc7, 0x06, 0x00,
            0x00, 0x00, 0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x02, 0x03, 0x2b, 0x4e, 0x4d, 0xce,
            0xcf, 0x4b, 0xe1, 0x02, 0x00, 0x7e, 0xc0, 0x0f,
            0x06, 0x07, 0x00, 0x00, 0x00,
        },
    },
    .{ .name = "path-nul.bin", .bytes = "\x00a\x00" },
    .{ .name = "text-mixed.bin", .bytes = "  caf\xc3\xa9 \xff\t" },
    .{ .name = "text-quote.bin", .bytes = "it's a 'quote'" },
};

/// The seeds read from the plain-text files in `src/fuzz_corpus/`.
pub const file_seeds = [_]Seed{
    .{ .name = "gzip-plain.txt", .bytes = @embedFile("fuzz_corpus/gzip-plain.txt") },
    .{ .name = "hex16.txt", .bytes = @embedFile("fuzz_corpus/hex16.txt") },
    .{ .name = "inventory.json", .bytes = @embedFile("fuzz_corpus/inventory.json") },
    .{ .name = "list-two.txt", .bytes = @embedFile("fuzz_corpus/list-two.txt") },
    .{ .name = "lmod.txt", .bytes = @embedFile("fuzz_corpus/lmod.txt") },
    .{ .name = "modulerc.lua", .bytes = @embedFile("fuzz_corpus/modulerc.lua") },
    .{ .name = "only-list.txt", .bytes = @embedFile("fuzz_corpus/only-list.txt") },
    .{ .name = "path-child.txt", .bytes = @embedFile("fuzz_corpus/path-child.txt") },
    .{ .name = "path-double.txt", .bytes = @embedFile("fuzz_corpus/path-double.txt") },
    .{ .name = "path-escape.txt", .bytes = @embedFile("fuzz_corpus/path-escape.txt") },
    .{ .name = "path-link.txt", .bytes = @embedFile("fuzz_corpus/path-link.txt") },
    .{ .name = "path-rel.txt", .bytes = @embedFile("fuzz_corpus/path-rel.txt") },
    .{ .name = "path-root.txt", .bytes = @embedFile("fuzz_corpus/path-root.txt") },
    .{ .name = "rfc3339.txt", .bytes = @embedFile("fuzz_corpus/rfc3339.txt") },
    .{ .name = "targets.toml", .bytes = @embedFile("fuzz_corpus/targets.toml") },
    .{ .name = "toml-basic.toml", .bytes = @embedFile("fuzz_corpus/toml-basic.toml") },
};

/// Every seed, the inline seeds first.
pub const seeds = inline_seeds ++ file_seeds;

/// The bytes of the seed `name`.
pub fn raw(comptime name: []const u8) []const u8 {
    return comptime found: {
        @setEvalBranchQuota(100_000);
        for (seeds) |s| {
            if (std.mem.eql(u8, s.name, name)) break :found s.bytes;
        }
        @compileError("no fuzz seed named " ++ name);
    };
}

/// One corpus entry: each part of `parts` framed as one `Smith.slice`.
pub fn entry(comptime parts: []const []const u8) []const u8 {
    const framed = comptime framed: {
        var total: usize = 0;
        for (parts) |p| total += 4 + p.len;
        var out: [total]u8 = undefined;
        var at: usize = 0;
        for (parts) |p| {
            std.mem.writeInt(u32, out[at..][0..4], @intCast(p.len), .little);
            @memcpy(out[at + 4 ..][0..p.len], p);
            at += 4 + p.len;
        }
        break :framed out;
    };
    return &framed;
}

/// One corpus entry holding the seed `name`.
pub fn seed(comptime name: []const u8) []const u8 {
    return entry(&.{raw(name)});
}

/// One corpus entry holding the seeds `first` and `second`, in that order.
pub fn pair(comptime first: []const u8, comptime second: []const u8) []const u8 {
    return entry(&.{ raw(first), raw(second) });
}

/// Why a corpus file is refused.
pub const FileError = error{ BinaryName, BinaryContent, NotRegularFile };

/// Whether `name` ends in `.bin` or `.gz`, in any letter case.
pub fn binaryName(name: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(name, ".bin") or std.ascii.endsWithIgnoreCase(name, ".gz");
}

/// Whether `bytes` is plain text: valid UTF-8 with no control character
/// other than tab, line feed and carriage return.
pub fn plainText(bytes: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(bytes)) return false;
    var i: usize = 0;
    while (i < bytes.len) {
        const c = bytes[i];
        if (c < 0x20 and c != '\t' and c != '\n' and c != '\r') return false;
        if (c == 0x7f) return false;
        // U+0080 to U+009F are the C1 control characters.
        if (c == 0xc2 and bytes[i + 1] < 0xa0) return false;
        i += 1;
    }
    return true;
}

/// Refuse a corpus file with a binary name or binary content.
pub fn checkFile(name: []const u8, bytes: []const u8) FileError!void {
    if (binaryName(name)) return error.BinaryName;
    if (!plainText(bytes)) return error.BinaryContent;
}

// `checkDir` reads at most this many bytes from one corpus file.
const max_file = 64 * 1024;

/// Check every entry of the corpus directory at `path` and return how many
/// files it holds. `report` prints the name of the refused entry.
pub fn checkDir(gpa: std.mem.Allocator, io: Io, path: []const u8, report: bool) !usize {
    const dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var count: usize = 0;
    while (try it.next(io)) |e| {
        checkEntry(gpa, io, dir, e) catch |err| {
            if (report) std.debug.print("fuzz corpus: {s}/{s}: {s}\n", .{ path, e.name, @errorName(err) });
            return err;
        };
        count += 1;
    }
    return count;
}

fn checkEntry(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, e: Io.Dir.Entry) !void {
    const kind = if (e.kind == .unknown) (try dir.statFile(io, e.name, .{ .follow_symlinks = false })).kind else e.kind;
    if (kind != .file) return error.NotRegularFile;
    const bytes = try dir.readFileAlloc(io, e.name, gpa, .limited(max_file));
    defer gpa.free(bytes);
    try checkFile(e.name, bytes);
}
