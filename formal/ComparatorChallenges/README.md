# Comparator challenges

`formal/ComparatorChallenges/Model.lean` is the vocabulary of the fuzz input theorems.
`formal/ComparatorChallenges/FsyncDirModel.lean` is the vocabulary of `formal/FsyncDir.lean`.
`formal/ComparatorChallenges/DeferredSealModel.lean` is the vocabulary of `formal/DeferredSeal.lean`.
`formal/ComparatorChallenges/ModeOrderModel.lean` is the vocabulary of `formal/ModeOrder.lean`.
`formal/ComparatorChallenges/HeldOpenModel.lean` is the vocabulary of `formal/HeldOpen.lean`.
`formal/ComparatorChallenges/FuzzSeedsModel.lean` is the vocabulary of `formal/FuzzSeeds.lean`.
`formal/ComparatorChallenges/InventoryBufferModel.lean` is the vocabulary of `formal/InventoryBuffer.lean`.
`formal/ComparatorChallenges/RecoverBufferModel.lean` is the vocabulary of `formal/RecoverBuffer.lean`.
`formal/ComparatorChallenges/IntentOpenModel.lean` is the vocabulary of `formal/IntentOpen.lean`.
`formal/ComparatorChallenges/SwapDirectoriesModel.lean` is the vocabulary of `formal/SwapDirectories.lean`.
`formal/ComparatorChallenges/TreeBufferModel.lean` is the vocabulary of `formal/TreeBuffer.lean`.
`formal/ComparatorChallenges/FrontDoorModel.lean` is the vocabulary of `formal/FrontDoor.lean`.
`formal/ComparatorChallenges/MountInfoModel.lean` is the vocabulary of `formal/MountInfo.lean`.
`formal/ComparatorChallenges/ChallengeDiscoveryModel.lean` is the vocabulary of `formal/ChallengeDiscovery.lean`.
Each challenge module imports its vocabulary and states its theorems with `sorry`.
`formal/FuzzInputs.lean` imports `formal/ComparatorChallenges/Model.lean`.
It is the solution module of `Gzip.lean`, `Paths.lean` and `FuzzStep.lean`.
`formal/FsyncDir.lean`, `formal/DeferredSeal.lean`, `formal/ModeOrder.lean`, `formal/HeldOpen.lean`, `formal/FuzzSeeds.lean`, `formal/InventoryBuffer.lean`, `formal/RecoverBuffer.lean`, `formal/IntentOpen.lean`, `formal/SwapDirectories.lean`, `formal/TreeBuffer.lean`, `formal/FrontDoor.lean`, `formal/MountInfo.lean` and `formal/ChallengeDiscovery.lean` import their own vocabulary modules.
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
| `IntentOpen.lean` | `intent_open_returns`, `fifo_intent_is_refused`, `fifo_intent_stops_swap`, `absent_intent_continues`, `regular_intent_is_accepted`, `opath_refuses_regular_intent`, `opath_refuses_fifo_intent`, `symlink_intent_is_refused`, `path_then_read_agrees`, `path_only_refuses_readable_regular`, `blocking_readable_intent_waits`, `stat_does_not_wait`, `exclusive_create_does_not_wait` |
| `SwapDirectories.lean` | `id_eql_both_fields`, `id_eql_needs_inode`, `id_eql_needs_device`, `absent_intent_proceeds`, `landed_pair_is_already_landed`, `original_pair_proceeds`, `foreign_pair_is_mismatch`, `aside_is_live_missing`, `swapped_is_staged_missing`, `hold_not_dir_is_none`, `both_dirs_with_hold_is_none`, `landed_retry_sync_is_intervention`, `landed_retry_sync_continues`, `recovery_aside_is_intervention`, `recovery_swapped_is_intervention`, `recovery_original_stays_failed`, `recovery_keeps_intervention`, `fallback_landed_is_intervention`, `fallback_unlanded_is_failed` |
| `TreeBuffer.lean` | `copied_name_ignores_refill`, `copied_handle_ignores_buffer`, `one_buffer_is_reused`, `fresh_buffer_adds_one`, `map_read_copied`, `copied_walk_survives_refill`, `record_copied_stays`, `record_copied_all`, `copied_walk_keeps_name`, `copied_walk_one_buffer`, `borrowed_walk_loses_name`, `child_buffer_is_second`, `rec_len_is_224`, `dot_records_are_24`, `fit_is_292`, `first_batch_bytes`, `second_batch_bytes`, `record_bytes_are_71728`, `names_need_a_refill`, `raw_names_fit_without_headers` |
| `FrontDoor.lean` | `only_known_tools_dispatch`, `args_pass_through`, `status_passes_through`, `unlisted_call_refused`, `arguments_refused`, `closed_session_refused`, `listed_call_runs`, `frame_bounded`, `output_bounded`, `time_bounded` |
| `MountInfo.lean` | `octal_escape_decodes`, `high_byte_survives`, `bad_escape_stays`, `device_kept`, `unseparated_line_skipped`, `deepest_mount_wins`, `later_equal_mount_wins`, `device_path_joins_root`, `device_path_resolves_up`, `uncovered_path_is_none` |
| `ChallengeDiscovery.lean` | `every_json_found`, `other_entries_skipped`, `found_in_name_order`, `empty_set_refused`, `unnamed_challenge_refused`, `checked_equals_found`, `build_before_check` |

Each `.json` file names the challenge module, the solution module, the theorem names and the permitted axioms.
`formal/comparator_check.zig` discovers its challenges from the JSON files in `formal/ComparatorChallenges/`.
It takes every `*.json` file directly in `formal/ComparatorChallenges/`, in the byte order of the file names, and skips names that start with a dot.
It fails when that directory is missing or has no such file.
The check also fails when no JSON file names one of the challenge modules as its `challenge_module`.
Every `*.lean` file directly in that directory is a challenge module, except vocabulary files, whose names end in `Model.lean`.
A new challenge therefore needs no edit to `formal/comparator_check.zig`.

## Run the check

```sh
zig build comparator
```

`zig build formal` runs the same check.
In both modes, the check builds the challenge module and the solution module of each challenge with `lake build` before it checks that challenge.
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
The fallback exports each challenged theorem from the challenge module and from the solution module with `formal/ExportStatement.lean`.
The export holds the theorem's type, the declarations that type uses, and the axioms its proof uses.
The fallback compares the two statements line by line and refuses any axiom outside the permitted list.
The exports are written to `.zig-cache/comparator-fallback/`.

`zig build comparator -Dcomparator-mode=fallback` forces the fallback.
`zig build comparator -Dcomparator-mode=comparator` exits 1 when Comparator is absent from `PATH`.

The fallback trusts the Lean kernel that built the solution.
Comparator is the stronger check and is used whenever it is installed.

## Shared checker

`formal/comparator_check.zig` in this repository is the canonical copy of the checker.
Another stackhands repository that shares this checker is meant to copy `formal/comparator_check.zig` unchanged and to record its SHA-256 beside the copy.
