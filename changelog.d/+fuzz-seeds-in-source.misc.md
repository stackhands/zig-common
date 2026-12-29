The `.bin` and `.gz` fuzz seeds are byte literals and strings in `src/fuzz_corpus.zig`.
The other seeds stay as plain-text files in `src/fuzz_corpus/`.
`zig build test` and `zig build fuzz` refuse a binary file in `src/fuzz_corpus/`.
They also refuse a name ending in `.bin` or `.gz` in any letter case, a directory, or a symlink.
