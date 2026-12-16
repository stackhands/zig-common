//! Portable SIMD byte and substring search primitives.
//!
//! Combines Wojciech Mula's generic SIMD two-byte prefilter with BurntSushi's
//! (`memchr` / `memmem`) rare-byte frequency heuristic:
//! 1. At `Finder.init(needle)`, pick the two rarest distinct byte offsets in
//!    `needle` using a static 256-byte path/text/binary frequency table.
//! 2. Scan `vec_len` bytes per iteration with `@Vector(vec_len, u8)` (lowering
//!    to SSE2/AVX2/AVX-512 on x86_64 and NEON on aarch64), intersecting both
//!    splatted lanes into a compact bitmask and verifying only surviving
//!    candidate offsets via `@ctz`.
//!
//! Unlike `std.mem.indexOfPos` (which allocates and fills a 2 KiB Boyer-Moore-
//! Horspool table on every call), `Finder` is a 40-byte stack struct that can
//! be initialized once and reused across megabytes of chunks or hundreds of
//! thousands of C-string slices with zero heap allocation.
const std = @import("std");

const vec_len: comptime_int = blk: {
    const suggested = std.simd.suggestVectorLength(u8) orelse 16;
    break :blk @min(@max(suggested, 16), 32);
};
const Vec = @Vector(vec_len, u8);
const MaskInt = switch (vec_len) {
    16 => u16,
    32 => u32,
    else => @compileError("unsupported SIMD vector width"),
};

/// Empirical byte-frequency rank (lower = rarer) tuned for POSIX paths,
/// EasyBuild build logs, ELF binaries, and UTF-8 text. NUL (`0x00`), `0xFF`,
/// `/`, space, and common lowercase ASCII letters carry high ranks so the
/// prefilter anchors on discriminative bytes (uppercase, digits, punctuation,
/// uncommon consonants).
const byte_freq_rank: [256]u8 = blk: {
    var table: [256]u8 = @splat(64);
    // Very common in ELF binaries and padding.
    table[0x00] = 255;
    table[0xff] = 220;
    table[0x01] = 170;
    table[0x20] = 245; // ' '
    table['\n'] = 210;
    table['\t'] = 180;
    table['/'] = 250;
    table['-'] = 190;
    table['_'] = 185;
    table['.'] = 185;
    // Lowercase ASCII frequency (English + paths + identifiers).
    table['e'] = 240;
    table['t'] = 232;
    table['a'] = 230;
    table['i'] = 228;
    table['o'] = 226;
    table['n'] = 225;
    table['s'] = 224;
    table['r'] = 222;
    table['l'] = 218;
    table['c'] = 212;
    table['u'] = 208;
    table['d'] = 205;
    table['p'] = 202;
    table['m'] = 200;
    table['h'] = 198;
    table['g'] = 195;
    table['b'] = 192;
    table['f'] = 188;
    table['y'] = 175;
    table['w'] = 170;
    table['k'] = 165;
    table['v'] = 160;
    table['x'] = 140;
    table['z'] = 120;
    table['j'] = 115;
    table['q'] = 110;
    // Digits: moderately common in version strings.
    for ('0'..'9' + 1) |d| table[d] = 150;
    table['0'] = 175;
    table['1'] = 165;
    table['2'] = 165;
    // Uppercase ASCII: rarer than lowercase.
    for ('A'..'Z' + 1) |u| table[u] = 95;
    break :blk table;
};

/// Precompiled two-byte SIMD substring finder.
pub const Finder = struct {
    needle: []const u8,
    rare1_idx: usize,
    rare2_idx: usize,
    rare1_byte: u8,
    rare2_byte: u8,

    /// Precompute the two rarest distinct byte offsets in `needle`.
    /// O(`needle.len`) time, zero heap allocations.
    pub fn init(needle: []const u8) Finder {
        if (needle.len == 0) {
            return .{
                .needle = needle,
                .rare1_idx = 0,
                .rare2_idx = 0,
                .rare1_byte = 0,
                .rare2_byte = 0,
            };
        }
        if (needle.len == 1) {
            return .{
                .needle = needle,
                .rare1_idx = 0,
                .rare2_idx = 0,
                .rare1_byte = needle[0],
                .rare2_byte = needle[0],
            };
        }

        // Pick rarest byte index `r1`, preferring indices farther into the needle
        // on ties (good for shared path prefixes like `/software/...`).
        var r1: usize = 0;
        var r1_rank: u8 = byte_freq_rank[needle[0]];
        for (needle[1..], 1..) |b, i| {
            const rank = byte_freq_rank[b];
            if (rank <= r1_rank) {
                r1_rank = rank;
                r1 = i;
            }
        }

        // Pick second rarest byte index `r2 != r1`, preferring a byte value
        // distinct from `needle[r1]` and maximal separation from `r1` on ties.
        var r2: usize = if (r1 == 0) needle.len - 1 else 0;
        var r2_rank: u16 = scoreSecond(needle[r2], needle[r1]);
        var r2_dist: usize = absDiff(r2, r1);
        for (needle, 0..) |b, i| {
            if (i == r1) continue;
            const rank = scoreSecond(b, needle[r1]);
            const dist = absDiff(i, r1);
            if (rank < r2_rank or (rank == r2_rank and dist > r2_dist)) {
                r2_rank = rank;
                r2_dist = dist;
                r2 = i;
            }
        }

        return .{
            .needle = needle,
            .rare1_idx = r1,
            .rare2_idx = r2,
            .rare1_byte = needle[r1],
            .rare2_byte = needle[r2],
        };
    }

    /// Return the first index of `needle` in `haystack`, or null.
    pub inline fn find(self: Finder, haystack: []const u8) ?usize {
        return self.findPos(haystack, 0);
    }

    /// Return the first index >= `start` of `needle` in `haystack`, or null.
    pub fn findPos(self: Finder, haystack: []const u8, start: usize) ?usize {
        const nlen = self.needle.len;
        if (nlen == 0) return if (start <= haystack.len) start else null;
        if (start > haystack.len or haystack.len - start < nlen) return null;
        if (nlen == 1) return findBytePos(haystack, start, self.needle[0]);

        const end = haystack.len - nlen + 1;
        const r1 = self.rare1_idx;
        const r2 = self.rare2_idx;
        const b1 = self.rare1_byte;
        const b2 = self.rare2_byte;

        const splat1: Vec = @splat(b1);
        const splat2: Vec = @splat(b2);

        var pos = start;
        while (pos + vec_len <= end) : (pos += vec_len) {
            const v1: Vec = haystack[pos + r1 ..][0..vec_len].*;
            const v2: Vec = haystack[pos + r2 ..][0..vec_len].*;
            const eq = (v1 == splat1) & (v2 == splat2);
            var mask: MaskInt = @bitCast(eq);
            while (mask != 0) {
                const bit: usize = @ctz(mask);
                const cand = pos + bit;
                if (std.mem.eql(u8, haystack[cand .. cand + nlen], self.needle)) return cand;
                mask &= mask - 1;
            }
        }

        while (pos < end) : (pos += 1) {
            if (haystack[pos + r1] == b1 and haystack[pos + r2] == b2) {
                if (std.mem.eql(u8, haystack[pos .. pos + nlen], self.needle)) return pos;
            }
        }
        return null;
    }

    /// Return true iff `needle` occurs anywhere in `haystack`.
    pub inline fn contains(self: Finder, haystack: []const u8) bool {
        return self.findPos(haystack, 0) != null;
    }
};

fn scoreSecond(b: u8, first: u8) u16 {
    // Penalize picking the exact same byte value as `rare1_byte` so the two
    // SIMD lanes remain independent whenever the needle has >= 2 distinct bytes.
    return @as(u16, byte_freq_rank[b]) + (if (b == first) @as(u16, 256) else @as(u16, 0));
}

fn absDiff(a: usize, b: usize) usize {
    return if (a >= b) a - b else b - a;
}

/// Vectorized single-byte search from offset 0.
pub inline fn findByte(haystack: []const u8, byte: u8) ?usize {
    return findBytePos(haystack, 0, byte);
}

/// Vectorized single-byte search starting at `start`.
pub fn findBytePos(haystack: []const u8, start: usize, byte: u8) ?usize {
    if (start >= haystack.len) return null;
    const splat: Vec = @splat(byte);
    var pos = start;
    while (pos + vec_len <= haystack.len) : (pos += vec_len) {
        const v: Vec = haystack[pos..][0..vec_len].*;
        const mask: MaskInt = @bitCast(v == splat);
        if (mask != 0) return pos + @ctz(mask);
    }
    while (pos < haystack.len) : (pos += 1) {
        if (haystack[pos] == byte) return pos;
    }
    return null;
}

/// Vectorized count of occurrences of `byte` in `haystack`.
pub fn countByte(haystack: []const u8, byte: u8) usize {
    const splat: Vec = @splat(byte);
    var total: usize = 0;
    var pos: usize = 0;
    while (pos + vec_len <= haystack.len) : (pos += vec_len) {
        const v: Vec = haystack[pos..][0..vec_len].*;
        const mask: MaskInt = @bitCast(v == splat);
        total += @popCount(mask);
    }
    while (pos < haystack.len) : (pos += 1) {
        if (haystack[pos] == byte) total += 1;
    }
    return total;
}

test "Finder matches std.mem.indexOfPos across alignments, lengths, and edge cases" {
    const testing = std.testing;

    // Empty and single-byte needles.
    try testing.expectEqual(@as(?usize, 0), Finder.init("").find("abc"));
    try testing.expectEqual(@as(?usize, 2), Finder.init("").findPos("abc", 2));
    try testing.expectEqual(@as(?usize, 3), Finder.init("").findPos("abc", 3));
    try testing.expectEqual(@as(?usize, null), Finder.init("").findPos("abc", 4));
    try testing.expectEqual(@as(?usize, 1), Finder.init("b").find("abc"));
    try testing.expectEqual(@as(?usize, null), Finder.init("z").find("abc"));

    // Repeated characters and 2-byte needles.
    try testing.expectEqual(@as(?usize, 3), Finder.init("aaaa").find("aaXaaaaY"));
    try testing.expectEqual(@as(?usize, 0), Finder.init("ab").find("ab"));
    try testing.expectEqual(@as(?usize, null), Finder.init("abc").find("ab"));

    // Every alignment offset 0..96 in a 256-byte buffer filled with realistic
    // path-like noise (including shared prefix near-misses).
    var buf: [256]u8 = undefined;
    const needle = "/opt/stage-2026a/software/GCCcore/14.2.0";
    const finder = Finder.init(needle);

    for (0..96) |offset| {
        @memset(&buf, '/');
        // Plant near-miss prefixes that share the first 16 bytes of `needle`.
        if (offset >= 20) @memcpy(buf[0..16], needle[0..16]);
        @memcpy(buf[offset .. offset + needle.len], needle);
        const got = finder.find(&buf);
        const want = std.mem.indexOfPos(u8, &buf, 0, needle);
        try testing.expectEqual(want, got);
        try testing.expectEqual(@as(?usize, offset), got);

        // Search strictly after the match should miss.
        try testing.expectEqual(@as(?usize, null), finder.findPos(&buf, offset + 1));
    }

    // Binary data containing NULs and 0xFF.
    var bin: [512]u8 = @splat(0);
    @memset(bin[64..128], 0xff);
    @memcpy(bin[301 .. 301 + needle.len], needle);
    try testing.expectEqual(@as(?usize, 301), finder.find(&bin));
    try testing.expectEqual(@as(?usize, 64), findByte(&bin, 0xff));
    try testing.expectEqual(@as(usize, 64), countByte(&bin, 0xff));
    try testing.expectEqual(@as(?usize, 0), findByte(&bin, 0x00));
}
