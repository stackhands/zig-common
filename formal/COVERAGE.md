# Formal coverage

`formal/InventoryBuffer.lean` covers `scanModulesDirs`, `walkModuleDirArmed` and `loadInventoryDir` in `src/inventory.zig`.
A copied name equals the name that was listed.
Each of `scanModulesDirs` and `loadInventoryDir` allocates its own directory buffer and reuses that buffer within that function.
The Temporal Logic of Actions model `formal/InventoryBuffer.tla` covers the order of those walks.

The model bounds each directory to two batches of one dirent.
The root has two child directories, and each child has one leaf.
The walk drains a directory before it descends.

`formal/InventoryBuffer.cfg` copies each name and reuses one buffer.
`zig build formal` runs that config.
The same step runs Lean in `formal/`, so `formal/lean-toolchain` selects Lean 4.34.1.
One `lean --version` run finishes before any Lean file is checked.
Install `elan` so that `lean` is on `PATH`.
`formal/lean-toolchain` pins `leanprover/lean4:v4.34.1`.
`elan` reads that pin from `formal/`.
The first Lean run needs the network to fetch that pin.
Install `java` for the Temporal Logic of Actions model checker.
The `-Dtla2tools` option names `tla2tools.jar`.

The broken config `formal/InventoryBuffer-broken.cfg` sets `CopyName = FALSE` and `ReuseBuffer = FALSE`.
The counterexample records the root name `a` in an unowned slot.
The next batch refills that buffer, and the slot no longer names `a`.
The model checker reports a violation of `RecordedNameStays`.
In that trace `buffers` is 1.

`formal/InventoryBuffer-broken-reuse.cfg` sets `CopyName = TRUE` and `ReuseBuffer = FALSE`.
The copied names stay the names that were listed.
Opening the child directory allocates a second buffer.
The model checker reports a violation of `OneBuffer`.
In that trace `buffers` is 2.

`formal/broken/RecordedNameStays.lean` claims the borrowed walk keeps the listed name.
Lean rejects that claim.
`formal/broken/OneBuffer.lean` claims the fresh buffer count is 1.
Lean rejects that claim.
The `formal` build step requires each broken variant to fail on its intended property.

`formal/SwapDirectories.lean` and `formal/SwapDirectories.tla` cover `swapDirectories` and `recoverInterrupted` in `src/swap.zig`.
`formal/SwapDirectories.md` describes those checks.
`zig build formal -Dtla2tools=/path/to/tla2tools.jar` runs the inventory checks, the swap checks, the recovery checks, and the tree-walk checks together.

`formal/RecoverBuffer.lean` covers `recoverTree`, `sweepReady`, `namesOnInode` and `linksInTree` in `src/relocate.zig`.
A copied name equals the name that was listed.
One directory buffer serves every recovery walk.
The Temporal Logic of Actions model `formal/RecoverBuffer.tla` covers the order of those walks.

The model bounds each walk to two getdents64 batches.
The batches are the names `nest` and `leaf`.
The walks are `sweep`, `names`, `links`, and `sweep2`.
A walk drains its listing before the next walk opens.
`buffers` stays in `0..8`, and `OneBuffer` requires it to stay at most 1.
The walk ends, so deadlock checking is off.
The invariants are `RecordedNameStays` and `OneBuffer`.

`formal/RecoverBuffer.cfg` copies each name and reuses one buffer.
The same `zig build formal` command runs that config.

`formal/RecoverBuffer-broken-name.cfg` sets `CopyName` false and keeps `ReuseBuffer` true.
The counterexample records `nest` in an unowned slot.
The next batch refills that buffer with `leaf`.
The model checker reports a violation of `RecordedNameStays`.
In that trace `buffers` is 1.

`formal/RecoverBuffer-broken-buffer.cfg` keeps the name copy and turns buffer reuse off.
The copied names stay the names that were listed.
The next walk allocates a second buffer.
The model checker reports a violation of `OneBuffer`.
In that trace `buffers` is 2.

`formal/broken/NameLost.lean` keeps the listed name as a buffer slot.
Lean rejects that claim.
`formal/broken/SecondBuffer.lean` claims the fresh buffer count is at most 1.
Lean rejects that claim.

`formal/TreeBuffer.lean` covers `copyTreeWalk` and `removeTree` in `src/fsx.zig`.
A copied name equals the name that was listed.
One directory buffer serves every directory of that walk.
The Temporal Logic of Actions model `formal/TreeBuffer.tla` covers the order of those walks.

The model bounds the walk to a root and one child directory.
The root listing has two batches, `nest` and `file`.
The child listing is `sentinel`.
A directory is drained before the walk descends.
`buffers` stays in `0..4`, and `OneBuffer` requires it to stay at most 1.
The walk ends, so deadlock checking is off.
The invariants are `RecordedNameStays`, `OneBuffer`, and `NeedsRefill`.

A 200 byte name has a 19 byte `linux_dirent64` header and a trailing NUL.
The kernel aligns that record to 8 bytes, which makes the record 224 bytes.
`.` and `..` are 24 bytes each.
292 of the 200 byte names fit beside those two records in a 64 KiB buffer.
The first `getdents64` therefore returns 65456 bytes.
The other 28 names return 6272 bytes.
The records together are 71728 bytes, which is more than 65536.
Counting each name as 200 raw bytes, plus one byte for `.` and two for `..`, is 64003.
The raw sum fits in 65536.
The refill comes from the 19 byte header, the NUL, and 8 byte alignment.

`formal/TreeBuffer.cfg` copies each name and reuses one buffer.
The same `zig build formal` command runs that config.

`formal/TreeBuffer-broken-name.cfg` sets `CopyName` false and keeps `ReuseBuffer` true.
The counterexample records `nest` in an unowned slot.
The next batch refills that buffer with `file`.
The model checker reports a violation of `RecordedNameStays`.
In that trace `buffers` is 1.

`formal/TreeBuffer-broken-buffer.cfg` keeps the name copy and turns buffer reuse off.
The copied names stay the names that were listed.
Opening the child directory allocates a second buffer.
The model checker reports a violation of `OneBuffer`.
In that trace `buffers` is 2.

`formal/TreeBuffer-broken-size.cfg` sets `RawRecords` true.
The record length is then the raw 200 byte name.
The raw sum is 64003, which is below 65536.
The model checker reports a violation of `NeedsRefill`.
The violation is the initial state, where `buffers` is 0 and `buf` is `none`.

`formal/broken/TreeNameLost.lean` keeps the listed name as a buffer slot.
Lean rejects that claim.
`formal/broken/TreeSecondBuffer.lean` claims the child buffer count is at most 1.
Lean rejects that claim.
`formal/broken/RawNamesFit.lean` claims the raw names need a refill.
Lean rejects that claim.
