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
`zig build formal -Dtla2tools=/path/to/tla2tools.jar` runs the inventory checks, the swap checks, the recovery checks, the tree-walk checks, the held-open checks, the mode-order checks, and the intent-open checks together.
The same command runs the deferred-seal checks.
The same command runs the directory-sync checks.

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

`formal/HeldOpen.lean` covers `writeHeld`, `openAt` and `requireNamedInode` in `src/dirseal.zig`.
A read-only open with `O_NONBLOCK` does not block when the destination is a readable FIFO.
That descriptor still reads a regular file, so `fgetxattr` keeps the file's access lists.
A read open of a mode 000 FIFO returns `EACCES`, and `writeHeld` leaves that name in place.
`O_PATH` also returns on a FIFO.
`read` and `fgetxattr` on an `O_PATH` descriptor return `EBADF`, so an `O_PATH` open alone refuses a regular destination.
An `O_PATH` classification followed by a read open replaces a mode 000 FIFO.
`O_NOFOLLOW` without `O_PATH` fails with `ELOOP` when the destination is a symlink.
`writeHeld` refuses a symlink and replaces a readable FIFO.
The Temporal Logic of Actions model `formal/HeldOpen.tla` covers the order of that inspection.

`formal/HeldOpen.cfg` sets `Nonblock` true, `KeepRegular` true, `ReplaceFifo` true, `FifoAsRegular` false, `PathMode` false, `PathOnly` false, and `RefuseSymlink` true.
`readable` is chosen with the destination.
`zig build formal` runs that config.
That run generates 32 states, finds 24 distinct states, and reaches depth 4.

`formal/HeldOpen-broken-fifo.cfg` sets `Nonblock` false.
The counterexample leaves the inspection of a readable FIFO blocked.
The model checker reports a violation of `OpenReturns`.
In that trace `dest` is `fifo`, `readable` is true, and `phase` is `blocked`.

`formal/HeldOpen-broken-meta.cfg` sets `KeepRegular` false.
The counterexample drops the metadata of a readable regular destination.
The model checker reports a violation of `RegularKeepsMetadata`.
In that trace `dest` is `regular`, `readable` is true, `kept` is false, and `phase` is `classified`.

`formal/HeldOpen-broken-replace.cfg` sets `ReplaceFifo` false.
The counterexample refuses a readable FIFO after the open returns.
The model checker reports a violation of `HeldWriteReturns`.
In that trace `dest` is `fifo`, `readable` is true, and `phase` is `refused`.

`formal/HeldOpen-broken-kind.cfg` sets `FifoAsRegular` true.
The counterexample keeps metadata for a FIFO.
The model checker reports a violation of `FifoIsOther`.
In that trace `dest` is `fifo`, `readable` is true, `kept` is true, and `phase` is `classified`.

`formal/HeldOpen-broken-path.cfg` sets `PathMode` true.
The counterexample opens an unreadable FIFO.
The model checker reports a violation of `UnreadableFifoStays`.
In that trace `dest` is `fifo`, `readable` is false, and `phase` is `opened`.

`formal/HeldOpen-broken-pathonly.cfg` sets `PathOnly` true.
The counterexample denies a readable regular destination.
The model checker reports a violation of `ReadableRegularReplaced`.
In that trace `dest` is `regular`, `readable` is true, and `phase` is `denied`.

`formal/HeldOpen-broken-symlink.cfg` sets `RefuseSymlink` false.
The counterexample opens a symlink for publication.
The model checker reports a violation of `SymlinkRefused`.
In that trace `dest` is `symlink` and `phase` is `opened`.

`formal/broken/HeldOpenBlocked.lean` claims a blocking inspection of a FIFO returns.
Lean rejects that claim.
`formal/broken/InspectReturns.lean` claims `inspect_returns` when a nonblocking inspection of a FIFO stays blocked.
Lean rejects that claim.
`formal/broken/HeldOpenMetadata.lean` claims a regular destination keeps its metadata when that destination is classified as other.
Lean rejects that claim.
`formal/broken/HeldWriteReturns.lean` claims `writeHeld` replaces a FIFO when the write refuses that FIFO.
Lean rejects that claim.
`formal/broken/FifoIsOther.lean` claims a nonblocking inspection of a FIFO is other when that inspection reports a regular file.
Lean rejects that claim.
`formal/broken/BlockingFifo.lean` claims a blocking read of a readable FIFO waits when that read returns.
Lean rejects that claim.
`formal/broken/UnreadableFifo.lean` claims a nonblocking read open denies an unreadable FIFO when that open replaces it.
Lean rejects that claim.
`formal/broken/PathOnlyRegular.lean` claims an `O_PATH` descriptor denies a readable regular file when that descriptor replaces it.
Lean rejects that claim.
`formal/broken/PathThenReadFifo.lean` claims an `O_PATH` classification followed by a read open replaces an unreadable FIFO when that open denies it.
Lean rejects that claim.
`formal/broken/DirectoryWaits.lean` claims `O_DIRECTORY` does not wait on a readable FIFO when that open waits.
Lean rejects that claim.
`formal/broken/ExclusiveCreateWaits.lean` claims `O_CREAT` with `O_EXCL` does not wait on a FIFO when that open waits.
Lean rejects that claim.
`formal/broken/SymlinkReplaced.lean` claims `writeHeld` refuses a symlink when it replaces that symlink.
Lean rejects that claim.

`formal/ModeOrder.lean` covers `writeHeld` and `restoreFile` in `src/dirseal.zig`.
`write(2)` clears the set-user-ID bit, and clears the set-group-ID bit when the group-execute bit is set, unless the process holds `CAP_FSETID`.
`chown(2)` clears those same bits.
The temporary file is created with mode `0o600` and opened for writing.
`writeHeld` applies the recorded mode after `writeAll` for an absent destination and for a FIFO.
`restoreFile` applies the recorded mode after `writeAll` and `chown`.
The Temporal Logic of Actions model `formal/ModeOrder.tla` covers the order of that mode application.

`formal/ModeOrder.cfg` sets `ModeAfterWrite` true.
`zig build formal` runs that config.
That run generates 51 states, finds 39 distinct states, and reaches depth 5.

`formal/ModeOrder-broken-order.cfg` sets `ModeAfterWrite` false.
The counterexample applies the recorded mode of an absent destination before `writeAll`.
The model checker reports a violation of `ModeKept`.
In that trace `dest` is `absent`, `recorded` is `4640`, `current` is `640`, and `phase` is `published`.

`formal/broken/HeldModeKept.lean` claims `held_mode_kept` when an absent destination or a FIFO receives the recorded mode before `writeAll`.
Lean rejects that claim.

`formal/IntentOpen.lean` covers `loadIntent`, `swapDirectories`, `dirId` and `writeNamedAtomic` in `src/swap.zig`.
A read-only open of the swap intent with `O_NONBLOCK` and `O_NOCTTY` does not block when that name is a FIFO.
`swapDirectories` refuses that intent with `NeedsIntervention`.
An absent intent continues, and a regular intent is accepted.
`O_PATH` also returns on a FIFO.
`read` on an `O_PATH` descriptor returns `EBADF`, so a regular intent is refused.
`O_NOFOLLOW` without `O_PATH` fails with `ELOOP` when the intent is a symlink.
An `O_PATH` classification followed by a read open agrees with `O_RDONLY` and `O_NONBLOCK` on every intent in the model.
`dirId` reads the directory type with `statx`, and `statx` does not open the name.
The Temporal Logic of Actions model `formal/IntentOpen.tla` covers the order of that inspection.

`formal/IntentOpen.cfg` sets `OpenMode` to `nonblock`, `RefuseFifo` true, `ContinueAbsent` true, and `AcceptSymlink` false.
`zig build formal` runs that config.
That run generates 14 states, finds 10 distinct states, and reaches depth 3.

`formal/IntentOpen-broken-fifo.cfg` sets `OpenMode` to `blocking`.
The counterexample leaves the inspection of a FIFO intent blocked.
The model checker reports a violation of `IntentOpenReturns`.
In that trace `intent` is `fifo` and `phase` is `blocked`.

`formal/IntentOpen-broken-accept.cfg` sets `RefuseFifo` false.
The counterexample lets a FIFO intent continue into the swap.
The model checker reports a violation of `FifoIntentStops`.
In that trace `intent` is `fifo` and `phase` is `proceed`.

`formal/IntentOpen-broken-absent.cfg` sets `ContinueAbsent` false.
The counterexample refuses a missing intent.
The model checker reports a violation of `AbsentContinues`.
In that trace `intent` is `absent` and `phase` is `refused`.

`formal/IntentOpen-broken-opath.cfg` sets `OpenMode` to `opath`.
The counterexample refuses a regular intent.
The model checker reports a violation of `RegularAccepted`.
In that trace `intent` is `regular` and `phase` is `refused`.

`formal/IntentOpen-broken-symlink.cfg` sets `AcceptSymlink` true.
The counterexample lets a symlink intent continue into the swap.
The model checker reports a violation of `SymlinkIntentRefused`.
In that trace `intent` is `symlink` and `phase` is `proceed`.

`formal/broken/IntentOpenBlocked.lean` claims a blocking inspection of a FIFO intent returns.
Lean rejects that claim.
`formal/broken/IntentOpenReturns.lean` claims `intent_open_returns` when a nonblocking load of a FIFO stays blocked.
Lean rejects that claim.
`formal/broken/IntentOpenAccepted.lean` claims a FIFO intent stops the swap when that intent is accepted.
Lean rejects that claim.
`formal/broken/FifoIntentRefused.lean` claims a nonblocking load of a FIFO intent is refused when that load accepts the FIFO.
Lean rejects that claim.
`formal/broken/AbsentIntentContinues.lean` claims an absent intent lets the swap continue when an absent intent stops the swap.
Lean rejects that claim.
`formal/broken/RegularIntentRefused.lean` claims a regular intent is accepted when that intent is refused.
Lean rejects that claim.
`formal/broken/OpathAcceptsRegular.lean` claims an `O_PATH` descriptor refuses a regular intent when that descriptor accepts it.
Lean rejects that claim.
`formal/broken/OpathAcceptsFifo.lean` claims an `O_PATH` descriptor refuses a FIFO intent when that descriptor accepts it.
Lean rejects that claim.
`formal/broken/SymlinkIntentAccepted.lean` claims a symlink intent is refused when that intent is accepted.
Lean rejects that claim.
`formal/broken/IntentPathAgrees.lean` claims an `O_PATH` classification followed by a read open agrees with `O_NONBLOCK` when that open waits on a readable FIFO.
Lean rejects that claim.
`formal/broken/PathOnlyIntent.lean` claims an `O_PATH` descriptor refuses a readable regular intent when that descriptor accepts it.
Lean rejects that claim.
`formal/broken/BlockingIntent.lean` claims a blocking read of a readable FIFO intent waits when that read returns.
Lean rejects that claim.
`formal/broken/StatWaits.lean` claims `statx` does not wait on a readable FIFO when `statx` waits.
Lean rejects that claim.
`formal/broken/IntentCreateWaits.lean` claims `O_CREAT` with `O_EXCL` does not wait on a FIFO when that open waits.
Lean rejects that claim.

`formal/DeferredSeal.lean` covers the deferred window cache of `openWritable` and `armWith` in `src/relocate.zig`.
A read-only parent is held before a child directory is armed.
Each of those directories is sealed once, and that seal waits for the relocation's final flush.
The Temporal Logic of Actions model `formal/DeferredSeal.tla` covers that order.

`formal/DeferredSeal.cfg` sets `HoldParent` true.
`zig build formal` runs that config.
That run generates 6 states, finds 4 distinct states, and reaches depth 2.

`formal/DeferredSeal-broken-count.cfg` sets `HoldParent` false.
The counterexample seals the parent twice when the child is reached first.
The model checker reports a violation of `SealedOnce`.
In that trace `order` is `childFirst`, `chmods` is 6, and `phase` is `done`.

`formal/DeferredSeal-broken-flush.cfg` sets `HoldParent` false.
The counterexample flushes the parent seal before the relocation ends.
The model checker reports a violation of `NoEarlyFlush`.
In that trace `order` is `childFirst`, `flushes` is 2, and `phase` is `done`.

`formal/broken/SealedOnce.lean` claims either order seals each directory once when the child-first order seals the parent twice.
Lean rejects that claim.
`formal/broken/NoEarlyFlush.lean` claims either order waits for the final flush when the child-first order flushes early.
Lean rejects that claim.

`formal/FsyncDir.lean` covers `fsyncDir` in `src/atomic.zig`.
The open passes `O_DIRECTORY` and `O_NONBLOCK`.
A FIFO returns `ENOTDIR`.
A directory is synced.
The Temporal Logic of Actions model `formal/FsyncDir.tla` covers that open.

`formal/FsyncDir.cfg` sets `Directory` true, `Nonblock` true, and `SyncDirectory` true.
`zig build formal` runs that config.
That run generates 6 states, finds 4 distinct states, and reaches depth 2.

`formal/FsyncDir-broken-block.cfg` sets `Directory` false and `Nonblock` false.
The counterexample leaves the open of a FIFO blocked.
The model checker reports a violation of `OpenReturns`.
In that trace `node` is `fifo` and `phase` is `blocked`.

`formal/FsyncDir-broken-fifo.cfg` sets `Directory` false and keeps `Nonblock` true.
The counterexample opens a FIFO.
The model checker reports a violation of `FifoRefused`.
In that trace `node` is `fifo` and `phase` is `opened`.

`formal/FsyncDir-broken-sync.cfg` sets `SyncDirectory` false.
The counterexample skips the directory sync.
The model checker reports a violation of `DirectorySynced`.
In that trace `node` is `directory` and `phase` is `skipped`.

`formal/broken/FsyncDirBlocked.lean` claims the guarded open returns when a FIFO blocks.
Lean rejects that claim.
`formal/broken/FsyncDirFifo.lean` claims a FIFO returns `ENOTDIR` when that open leaves the FIFO open.
Lean rejects that claim.
`formal/broken/FsyncDirDirectory.lean` claims a directory is synced when the open leaves that directory unsynced.
Lean rejects that claim.

`formal/FuzzInputs.lean` covers the fuzz tests in `src/fuzz_bytes_test.zig` and `src/fuzz_paths_test.zig` and the `zig build fuzz` step.
`gunzip` undoes `gzip`, and a damaged archive is refused.
`norm` is idempotent on paths of three parts.
A walk beneath a root that refuses `..` stays beneath that root.
The fuzz step uses safe optimization and stops at a limit of 1000.
The corpus replay ends with the empty input.
`staysRelative` and `joinsInside` in `src/fuzz_paths_test.zig` keep an unguarded open inside the scratch root.
Each of the eight theorems has a broken file in `formal/broken/`.

`formal/ComparatorChallenges/Model.lean` defines the vocabulary the statements and the proofs of `formal/FuzzInputs.lean` share.
`formal/ComparatorChallenges/FsyncDirModel.lean` defines the vocabulary of `formal/FsyncDir.lean`.
`formal/ComparatorChallenges/FsyncDir.lean` states its three theorems for Comparator.
`formal/ComparatorChallenges/DeferredSealModel.lean` defines the vocabulary of `formal/DeferredSeal.lean`.
`formal/ComparatorChallenges/DeferredSeal.lean` states its two theorems for Comparator.
`formal/ComparatorChallenges/ModeOrderModel.lean` defines the vocabulary of `formal/ModeOrder.lean`.
`formal/ComparatorChallenges/ModeOrder.lean` states its one theorem for Comparator.
`formal/ComparatorChallenges/HeldOpenModel.lean` defines the vocabulary of `formal/HeldOpen.lean`.
`formal/ComparatorChallenges/HeldOpen.lean` states its eleven theorems for Comparator.
`formal/ComparatorChallenges/FuzzSeedsModel.lean` defines the vocabulary of `formal/FuzzSeeds.lean`.
`formal/ComparatorChallenges/FuzzSeeds.lean` states its six theorems for Comparator.
`formal/ComparatorChallenges/InventoryBufferModel.lean` defines the vocabulary of `formal/InventoryBuffer.lean`.
`formal/ComparatorChallenges/InventoryBuffer.lean` states its eleven theorems for Comparator.
`formal/ComparatorChallenges/RecoverBufferModel.lean` defines the vocabulary of `formal/RecoverBuffer.lean`.
`formal/ComparatorChallenges/RecoverBuffer.lean` states its eleven theorems for Comparator.
`formal/ComparatorChallenges/IntentOpenModel.lean` defines the vocabulary of `formal/IntentOpen.lean`.
`formal/ComparatorChallenges/IntentOpen.lean` states its thirteen theorems for Comparator.
`formal/ComparatorChallenges/SwapDirectoriesModel.lean` defines the vocabulary of `formal/SwapDirectories.lean`.
`formal/ComparatorChallenges/SwapDirectories.lean` states its nineteen theorems for Comparator.
`formal/ComparatorChallenges/TreeBufferModel.lean` defines the vocabulary of `formal/TreeBuffer.lean`.
`formal/ComparatorChallenges/TreeBuffer.lean` states its twenty theorems for Comparator.
`formal/ComparatorChallenges/` holds the trusted statements of those theorems.
`zig build formal` checks each solution module with `lake lean`.
`zig build comparator` runs Comparator when it is installed and otherwise the export fallback in `formal/comparator_check.zig`.
`formal/ComparatorChallenges/README.md` describes both.

`formal/FuzzInputs.tla` covers gzip, normPath, the walk beneath a root, the safe bounded fuzz step and the corpus replay.
`formal/FuzzInputs.cfg` satisfies those invariants.
Each of its seven invariants has a broken config.

`formal/HarnessGate.tla` is the Temporal Logic of Actions model of `staysRelative` and `joinsInside` in `src/fuzz_paths_test.zig`.
The gate refuses a descriptor-relative absolute path and any climb.
A slash joined onto the scratch root stays inside that root.
`formal/HarnessGate.cfg` satisfies `HarnessStaysInside`.
`formal/HarnessGate-broken-open.cfg` violates `HarnessStaysInside`.
`formal/HarnessGate-broken-type.cfg` violates `TypeOK`.

`formal/FuzzSeeds.lean` covers `raw`, `checkFile` and `checkDir` in `src/fuzz_corpus.zig` and the corpus check in `build.zig`.
A seed moved into source keeps its bytes.
The moved seed is stored in source.
`checkFile` refuses a binary name and binary content and accepts a plain-text file.
The library tests run only when every corpus file is accepted.
Each of the six theorems has a broken file in `formal/broken/`.

`formal/FuzzSeeds.tla` is the Temporal Logic of Actions model of that seed move and corpus check.
The model bounds the corpus directory to two files.
`formal/FuzzSeeds.cfg` satisfies `SeedKept`, `BinaryNameRefused`, `BinaryContentRefused` and `TestsAfterCleanCorpus`.
That run generates 648 states, finds 540 distinct states, and reaches depth 5.
`formal/FuzzSeeds-broken-bytes.cfg` violates `SeedKept`.
`formal/FuzzSeeds-broken-name.cfg` violates `BinaryNameRefused`.
`formal/FuzzSeeds-broken-content.cfg` violates `BinaryContentRefused`.
`formal/FuzzSeeds-broken-gate.cfg` violates `TestsAfterCleanCorpus`.
`formal/FuzzSeeds-broken-type.cfg` violates `TypeOK`.

`formal/FrontDoor.lean` covers `parseCommand`, `exec`, `Framer.next`, `Session.handle` and `Runner.run` in `src/frontdoor.zig`.
Each of its ten theorems checks one predicate over fixed sample values with `decide`.
The five known tools are accepted and one other word is refused.
Each known tool is recorded with the argument list given, for the lists `[]`, `[1]` and `[1, 2]`.
Success, failure and a signal are recorded unchanged.
An unlisted name, a call with one or two arguments, and a call in a closed session record no run.
A listed call with no arguments in an open session records a run.
The model bounds message length, output and running time at 2 and tries values from 0 to 4.
`formal/ComparatorChallenges/FrontDoorModel.lean` defines the vocabulary of `formal/FrontDoor.lean`.
`formal/ComparatorChallenges/FrontDoor.lean` states its ten theorems for Comparator.

`formal/broken/OnlyKnownToolsDispatch.lean` keeps `only_known_tools_dispatch` with a model that accepts the unknown word.
`formal/broken/ArgsPassThrough.lean` keeps `args_pass_through` with a model that reverses the arguments.
`formal/broken/StatusPassesThrough.lean` keeps `status_passes_through` with a model that reports a signal as a failure.
`formal/broken/UnlistedCallRefused.lean` keeps `unlisted_call_refused` with a model that finds the unlisted name.
`formal/broken/ArgumentsRefused.lean` keeps `arguments_refused` with a model that ignores the argument count.
`formal/broken/ClosedSessionRefused.lean` keeps `closed_session_refused` with a model that ignores whether the session is open.
`formal/broken/ListedCallRuns.lean` keeps `listed_call_runs` with a model that misses the listed name.
`formal/broken/FrameBounded.lean` keeps `frame_bounded` with a model that accepts a message of any length.
`formal/broken/OutputBounded.lean` keeps `output_bounded` with a model that returns output of any length.
`formal/broken/TimeBounded.lean` keeps `time_bounded` with a model that never times out.
Lean rejects each of those ten files.

`formal/FrontDoor.tla` is the Temporal Logic of Actions model of one invocation.
The invocation dispatches once or serves up to three messages.
The model bounds output and running time at 2.
`formal/FrontDoor.cfg` satisfies `TypeOK`, `OnlyKnownDispatch`, `ArgsKept`, `StatusKept`, `OnlyListedRuns`, `NoArgumentsRun`, `OpenBeforeRun`, `ListedRuns`, `FrameCapped`, `OutputCapped` and `TimeCapped`.
That run generates 617 states, finds 197 distinct states, and reaches depth 11.
`formal/FrontDoor-broken-tool.cfg` sets `CheckTool` false and violates `OnlyKnownDispatch`.
`formal/FrontDoor-broken-args.cfg` sets `KeepArgs` false and violates `ArgsKept`.
`formal/FrontDoor-broken-status.cfg` sets `KeepStatus` false and violates `StatusKept`.
`formal/FrontDoor-broken-list.cfg` sets `CheckList` false and violates `OnlyListedRuns`.
`formal/FrontDoor-broken-extra.cfg` sets `CheckArgs` false and violates `NoArgumentsRun`.
`formal/FrontDoor-broken-open.cfg` sets `CheckOpen` false and violates `OpenBeforeRun`.
`formal/FrontDoor-broken-listed.cfg` sets `RunListed` false and violates `ListedRuns`.
`formal/FrontDoor-broken-frame.cfg` sets `CapFrame` false and violates `FrameCapped`.
`formal/FrontDoor-broken-output.cfg` sets `CapOutput` false and violates `OutputCapped`.
`formal/FrontDoor-broken-time.cfg` sets `CapTime` false and violates `TimeCapped`.
`formal/FrontDoor-broken-type.cfg` sets `LoseType` true and violates `TypeOK`.

`formal/MountInfo.lean` has ten theorems over Lean 4 definitions written after `unescapeInto`, `entries`, `holdingMount` and `devicePath` in `src/mountinfo.zig`.
Each theorem checks fixed sample values with `decide`, and the function names in the lines below are those Lean 4 definitions.
Bytes are numbers, a path is a list of components after its leading slash, and a line of the mount table comes already split into fields.
The model leaves out relative paths, the 4096-byte limit and roots that are not paths.
`octal_escape_decodes` states that `unescape` turns the octal escape 040 after the letter `a` into a space, and keeps one extra backslash written before that escape.
`high_byte_survives` states that `unescape` turns the octal escape 377 followed by the byte 255 into two bytes of value 255.
`bad_escape_stays` states that `unescape` leaves the escape 400, the escape 080 and the two-digit escape 04 as written.
`device_kept` states that `entries` gives two sample lines the devices 5 and 6 they were written with, in order.
`unseparated_line_skipped` states that `entries` skips a sample line marked as lacking the separator and keeps the next line.
`deepest_mount_wins` states that `holding` picks the deepest of three covering mounts in either table order.
`later_equal_mount_wins` states that `holding` picks the later of two mounts on the same target in two lookups.
`device_path_joins_root` states that `devicePath` returns the device and the mount's root followed by the rest of the path, for three sample paths.
`device_path_resolves_up` states that `devicePath` resolves parent components before it picks the mount and takes the rest, for two sample paths.
`uncovered_path_is_none` states that `devicePath` returns nothing for a sample path outside every mount and for an empty table.
`formal/ComparatorChallenges/MountInfoModel.lean` defines the vocabulary of `formal/MountInfo.lean`.
`formal/ComparatorChallenges/MountInfo.lean` states its ten theorems for Comparator.

`formal/broken/OctalEscapeDecodes.lean` keeps `octal_escape_decodes` with a model that decodes no escape.
`formal/broken/HighByteSurvives.lean` keeps `high_byte_survives` with a model that replaces an escape that starts with 3 by 63.
`formal/broken/BadEscapeStays.lean` keeps `bad_escape_stays` with a model that accepts a first digit above 3.
`formal/broken/DeviceKept.lean` keeps `device_kept` with a model that stores device 0 for every line.
`formal/broken/UnseparatedLineSkipped.lean` keeps `unseparated_line_skipped` with a model that accepts every line.
`formal/broken/DeepestMountWins.lean` keeps `deepest_mount_wins` with a model that takes the last covering mount.
`formal/broken/LaterEqualMountWins.lean` keeps `later_equal_mount_wins` with a model that keeps the earlier of two equal mounts.
`formal/broken/DevicePathJoinsRoot.lean` keeps `device_path_joins_root` with a model that leaves out the root of the mount.
`formal/broken/DevicePathResolvesUp.lean` keeps `device_path_resolves_up` with a model that ignores a parent component.
`formal/broken/UncoveredPathIsNone.lean` keeps `uncovered_path_is_none` with a model that lets every mount cover every path.
Lean rejects each of those ten files.

`formal/MountInfo.tla` is the Temporal Logic of Actions model of one lookup.
It parses a table of three lines, normalizes a path of three components, scans the parsed entries and builds the location on the device.
The expected mount is the deepest covering mount among the lines with the separator, and the last such line on a tie.
`formal/MountInfo.cfg` satisfies `TypeOK`, `DeviceKept`, `SeparatorNeeded`, `UpResolved`, `DeepestChosen`, `LaterChosen` and `RootJoined`.
That run generates 46656 states, finds 43200 distinct states, and reaches depth 13.
`formal/MountInfo-broken-device.cfg` sets `KeepDevice` false and violates `DeviceKept`.
`formal/MountInfo-broken-separator.cfg` sets `NeedSeparator` false and violates `SeparatorNeeded`.
`formal/MountInfo-broken-up.cfg` sets `ResolveUp` false and violates `UpResolved`.
`formal/MountInfo-broken-deep.cfg` sets `PreferDeep` false and violates `DeepestChosen`.
`formal/MountInfo-broken-later.cfg` sets `PreferLater` false and violates `LaterChosen`.
`formal/MountInfo-broken-root.cfg` sets `JoinRoot` false and violates `RootJoined`.
`formal/MountInfo-broken-type.cfg` sets `LoseType` true and violates `TypeOK`.

`formal/ChallengeDiscovery.lean` has seven theorems over Lean 4 definitions written after `challengeJson`, `challengeLean`, `challengePaths`, `requireConfigs` and `main` in `formal/comparator_check.zig`.
Each theorem checks fixed sample values with `decide`.
The functions `discover` and `runAll` in the following lines are Lean 4 definitions in `formal/ComparatorChallenges/ChallengeDiscoveryModel.lean`.
Each directory entry has a number and a kind, the number orders entries as file names do, and a JSON entry names the challenge module with the same number.
The model leaves out the contents of the JSON files, the choice between Comparator and the fallback, and failed builds.
`every_json_found` states that `discover` returns all three JSON entries of a sample directory.
`other_entries_skipped` states that `discover` skips a hidden JSON entry, a subdirectory, an unrelated entry and a vocabulary entry, and returns the one JSON entry beside them.
`found_in_name_order` states that `discover` returns the same result for two orderings of three entries, and returns those entries in ascending order for a third ordering.
`empty_set_refused` states that `discover` refuses an empty directory and a sample directory without a JSON entry.
`unnamed_challenge_refused` states that `discover` refuses a sample directory with a challenge module that no JSON entry names, and accepts it when that entry is a vocabulary module.
`checked_equals_found` states that `runAll` checks each of the three JSON entries of the sample directory once, in ascending order.
`build_before_check` states that `runAll` builds and then checks each of two entries in turn, and every check in the run over the sample directory follows a build of the same entry.
`formal/ComparatorChallenges/ChallengeDiscoveryModel.lean` defines the vocabulary of `formal/ChallengeDiscovery.lean`.
`formal/ComparatorChallenges/ChallengeDiscovery.lean` states its seven theorems for Comparator.

`formal/broken/EveryJsonFound.lean` keeps `every_json_found` with a model that keeps only the first entry it finds.
`formal/broken/OtherEntriesSkipped.lean` keeps `other_entries_skipped` with a model that accepts a hidden JSON entry.
`formal/broken/FoundInNameOrder.lean` keeps `found_in_name_order` with a model that puts each entry in front without sorting.
`formal/broken/EmptySetRefused.lean` keeps `empty_set_refused` with a model that accepts an empty result.
`formal/broken/UnnamedChallengeRefused.lean` keeps `unnamed_challenge_refused` with a model that ignores challenge modules.
`formal/broken/CheckedEqualsFound.lean` keeps `checked_equals_found` with a model that stops after the first entry.
`formal/broken/BuildBeforeCheck.lean` keeps `build_before_check` with a model that checks each entry before building it.
Lean rejects each of those seven files.

`formal/ChallengeDiscovery.tla` is the Temporal Logic of Actions model of one run of the checker over a directory of three entries.
Each entry is a JSON file, a JSON file with its challenge module, a challenge module without a JSON file, or an unrelated file, which gives 64 directories.
The run scans the entries and validates what it found.
When validation accepts the directory, the run then builds and checks each entry found.
A directory is valid when it has at least one JSON entry and no challenge module without one.
`EveryChallengeFound` states that once the scan is over, every JSON entry on disk is among the entries found.
`OnlyChallengesFound` states that every entry found is a JSON entry on disk.
`EmptyRefused` states that once the scan is over, a directory without a JSON entry is refused.
`OrphanRefused` states that once the scan is over, a directory with a challenge module that no JSON entry names is refused.
`CheckedEqualsDisk` states that every checked entry is a JSON entry on disk, a valid directory is not refused once the scan is over, and a finished run has checked exactly the JSON entries on disk.
`BuiltBeforeCheck` states that the entry about to be checked is already built, and so is every checked entry.
`formal/ChallengeDiscovery.cfg` satisfies `TypeOK`, `EveryChallengeFound`, `OnlyChallengesFound`, `EmptyRefused`, `OrphanRefused`, `CheckedEqualsDisk` and `BuiltBeforeCheck`.
That run generates 578 states, finds 478 distinct states, and reaches depth 12.
`formal/ChallengeDiscovery-broken-found.cfg` sets `FindAll` false and violates `EveryChallengeFound`.
`formal/ChallengeDiscovery-broken-others.cfg` sets `SkipOthers` false and violates `OnlyChallengesFound`.
`formal/ChallengeDiscovery-broken-empty.cfg` sets `RefuseEmpty` false and violates `EmptyRefused`.
`formal/ChallengeDiscovery-broken-orphan.cfg` sets `NeedConfig` false and violates `OrphanRefused`.
`formal/ChallengeDiscovery-broken-checked.cfg` sets `CheckAll` false and violates `CheckedEqualsDisk`.
`formal/ChallengeDiscovery-broken-build.cfg` sets `BuildFirst` false and violates `BuiltBeforeCheck`.
`formal/ChallengeDiscovery-broken-type.cfg` sets `LoseType` true and violates `TypeOK`.

The progress check uses the same 64 directories.
`ChallengeDiscovery-progress.cfg` assumes weak fairness of `Next`.
A continuously enabled non-stuttering step eventually runs.
On a valid directory the checker must reach `done` with every challenge built and checked.
On an invalid directory it must reach `refused`.
`ChallengeDiscovery-stalled.cfg` checks the same property without fairness.
The checker can then stay at its first entry forever.
A second control, `ChallengeDiscovery-skipped.cfg`, keeps fairness and skips the last check.
The run can then reach `done` with an unchecked challenge.
Each configuration checks only `EventuallyDecided`.
TLC must accept the normal run and return its liveness violation status (13) for each control.
The safety checks retain the original specification.
