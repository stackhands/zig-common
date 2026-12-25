//! Seed inputs for the fuzz tests, read from `src/fuzz_corpus/`.
//! `std.testing.Smith.slice` reads a little-endian `u32` length before the
//! bytes, so each seed is framed with that length.
const std = @import("std");

/// The bytes of the corpus file `name` in `src/fuzz_corpus/`.
pub fn raw(comptime name: []const u8) []const u8 {
    return @embedFile("fuzz_corpus/" ++ name);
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

/// One corpus entry holding the corpus file `name`.
pub fn seed(comptime name: []const u8) []const u8 {
    return entry(&.{raw(name)});
}

/// One corpus entry holding the corpus files `first` and `second`, in that order.
pub fn pair(comptime first: []const u8, comptime second: []const u8) []const u8 {
    return entry(&.{ raw(first), raw(second) });
}
