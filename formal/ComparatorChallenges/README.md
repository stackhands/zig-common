# Comparator challenges

`formal/ComparatorChallenges/Model.lean` is the shared vocabulary.
Each challenge module imports it and states its theorems with `sorry`.
`formal/FuzzInputs.lean` imports the same vocabulary and proves those statements.
[Comparator](https://github.com/leanprover/comparator) checks that both modules state the same theorems and that the solution uses only `propext`, `Quot.sound` and `Classical.choice`.

| Challenge | Theorems |
|---|---|
| `Gzip.lean` | `gzip_round_trip`, `damaged_gzip_refused` |
| `Paths.lean` | `norm_idempotent`, `beneath_stays_inside`, `harness_gate_stays_inside` |
| `FuzzStep.lean` | `fuzz_step_is_safe`, `fuzz_step_is_bounded`, `corpus_then_empty_replayed` |

Each `.json` file names the challenge module, the solution module, the theorem names and the permitted axioms.

## Run the check

```sh
zig build comparator
```

`zig build formal` runs the same check after the existing Lean 4 and Temporal Logic of Actions checks.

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
