`zig build fuzz` runs the fuzz tests in safe optimization with a bounded `--fuzz` limit.
The fuzz tests cover gzip, path and descriptor handling, and the byte parsers and decoders.
`zig build comparator` checks the Lean 4 solutions against the statements in `formal/ComparatorChallenges/`.
