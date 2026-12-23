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
`zig build formal -Dtla2tools=/path/to/tla2tools.jar` runs the inventory checks and the swap checks together.
