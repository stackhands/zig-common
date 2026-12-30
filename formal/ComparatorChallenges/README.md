# Comparator challenges

`formal/ComparatorChallenges/Model.lean` is the vocabulary of the fuzz input theorems.
`formal/ComparatorChallenges/FsyncDirModel.lean` is the vocabulary of `formal/FsyncDir.lean`.
`formal/ComparatorChallenges/DeferredSealModel.lean` is the vocabulary of `formal/DeferredSeal.lean`.
`formal/ComparatorChallenges/ModeOrderModel.lean` is the vocabulary of `formal/ModeOrder.lean`.
`formal/ComparatorChallenges/HeldOpenModel.lean` is the vocabulary of `formal/HeldOpen.lean`.
`formal/ComparatorChallenges/FuzzSeedsModel.lean` is the vocabulary of `formal/FuzzSeeds.lean`.
`formal/ComparatorChallenges/InventoryBufferModel.lean` is the vocabulary of `formal/InventoryBuffer.lean`.
`formal/ComparatorChallenges/RecoverBufferModel.lean` is the vocabulary of `formal/RecoverBuffer.lean`.
Each challenge module imports its vocabulary and states its theorems with `sorry`.
`formal/FuzzInputs.lean` imports `formal/ComparatorChallenges/Model.lean`.
It is the solution module of `Gzip.lean`, `Paths.lean` and `FuzzStep.lean`.
`formal/FsyncDir.lean`, `formal/DeferredSeal.lean`, `formal/ModeOrder.lean`, `formal/HeldOpen.lean`, `formal/FuzzSeeds.lean`, `formal/InventoryBuffer.lean` and `formal/RecoverBuffer.lean` import their own vocabulary modules.
Each of them is the solution module of the challenge module with the same name.
[Comparator](https://github.com/leanprover/comparator) checks that both modules state the same theorems and that the solution uses only `propext`, `Quot.sound` and `Classical.choice`.

| Challenge | Theorems |
|---|---|
| `Gzip.lean` | `gzip_round_trip`, `damaged_gzip_refused` |
| `Paths.lean` | `norm_idempotent`, `beneath_stays_inside`, `harness_gate_stays_inside` |
| `FuzzStep.lean` | `fuzz_step_is_safe`, `fuzz_step_is_bounded`, `corpus_then_empty_replayed` |
| `FsyncDir.lean` | `open_returns`, `fifo_is_refused`, `directory_is_synced` |
| `DeferredSeal.lean` | `sealed_once`, `no_early_flush` |
| `ModeOrder.lean` | `held_mode_kept` |
| `HeldOpen.lean` | `inspect_returns`, `held_write_returns`, `regular_keeps_metadata`, `fifo_is_other`, `blocking_readable_fifo_waits`, `nonblock_denies_unreadable_fifo`, `path_only_denies_readable_regular`, `path_then_read_replaces_unreadable_fifo`, `directory_open_does_not_wait`, `exclusive_create_does_not_wait`, `symlink_is_refused` |
| `FuzzSeeds.lean` | `moved_seed_keeps_bytes`, `moved_seed_is_in_source`, `binary_name_refused`, `binary_content_refused`, `plain_file_accepted`, `tests_wait_for_corpus` |
| `InventoryBuffer.lean` | `copied_name_equals_listed`, `copied_handle_ignores_buffer`, `one_buffer_is_reused`, `fresh_buffer_adds_one`, `map_read_copied`, `copied_walk_survives_reuse`, `record_copied_stays`, `record_copied_all`, `copied_walk_keeps_name`, `borrowed_walk_loses_name`, `fresh_walk_two_buffers` |
| `RecoverBuffer.lean` | `copied_name_ignores_refill`, `copied_handle_ignores_buffer`, `one_buffer_is_reused`, `fresh_buffer_adds_one`, `map_read_copied`, `copied_walk_survives_refill`, `record_copied_stays`, `record_copied_all`, `copied_walk_keeps_name`, `borrowed_walk_loses_name`, `fresh_walk_two_buffers` |

Each `.json` file names the challenge module, the solution module, the theorem names and the permitted axioms.

## Run the check

```sh
zig build comparator
```

`zig build formal` runs the same check.
Lake has no build lock, so `zig build formal` runs that check first and then each `lake lean` solution check, one at a time.

Install `comparator`, `landrun` and `lean4export` on `PATH` to use Comparator.
Lean 4.34.1 is the pinned toolchain, so use the standalone Comparator.
`COMPARATOR` names another Comparator binary.

The same check by hand, from `formal/`:

```sh
lake build
lake env comparator ComparatorChallenges/Gzip.json
```

## Fallback

When Comparator is absent from `PATH`, `formal/comparator_check.zig` uses a fallback.
The fallback builds both modules with `lake build`.
It then exports each challenged theorem from the challenge module and from the solution module with `formal/ExportStatement.lean`.
The export holds the theorem's type, the declarations that type uses, and the axioms its proof uses.
The fallback compares the two statements line by line and refuses any axiom outside the permitted list.
The exports are written to `.zig-cache/comparator-fallback/`.

`zig build comparator -Dcomparator-mode=fallback` forces the fallback.
`zig build comparator -Dcomparator-mode=comparator` exits 1 when Comparator is absent from `PATH`.

The fallback trusts the Lean kernel that built the solution.
Comparator is the stronger check and is used whenever it is installed.
