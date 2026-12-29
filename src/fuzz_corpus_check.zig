//! Fails when `src/fuzz_corpus/` contains a binary file, a directory, a
//! symlink, or a name ending in `.bin` or `.gz` in any letter case.
//! Run from the repository root.
const std = @import("std");
const corpus = @import("fuzz_corpus.zig");

/// Check `src/fuzz_corpus/` and exit 1 when an entry is refused.
pub fn main(init: std.process.Init) !void {
    const count = corpus.checkDir(init.gpa, init.io, "src/fuzz_corpus", true) catch |err| {
        std.debug.print("fuzz corpus check failed: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    if (count == 0) {
        std.debug.print("fuzz corpus: src/fuzz_corpus is empty\n", .{});
        std.process.exit(1);
    }
}
