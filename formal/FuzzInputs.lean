import ComparatorChallenges.Model

/-
  Fuzz inputs and the fuzz build step.
  gunzip undoes gzip, normPath is idempotent, and a walk beneath a root
  stays beneath it.
  staysRelative and joinsInside in src/fuzz_paths_test.zig keep an unguarded
  open inside the scratch root.
  The fuzz build step uses safe optimization and a bounded limit.
-/

namespace FuzzInputs

theorem gzip_round_trip (p : Payload) : gunzip (gzip p) = some p := by
  cases p <;> decide

theorem damaged_gzip_refused (p : Payload) : gunzip ⟨p, false⟩ = none := by
  cases p <;> decide

theorem norm_idempotent (x y z : Part) : norm (norm [x, y, z]) = norm [x, y, z] := by
  cases x <;> cases y <;> cases z <;> decide

theorem beneath_stays_inside (x y z : Step) : (walk true 0 [x, y, z]).isSome = true → escapes 0 [x, y, z] = false := by
  cases x <;> cases y <;> cases z <;> decide

theorem harness_gate_stays_inside (kind : OpenKind) (x y z : Step) : (harnessOpen true kind [x, y, z]).isSome = true → harnessEscapes kind [x, y, z] = false := by
  cases kind <;> cases x <;> cases y <;> cases z <;> decide

theorem fuzz_step_is_safe : fuzzMode = .safe := by
  decide

theorem fuzz_step_is_bounded : 0 < fuzzLimit ∧ fuzzLimit ≤ 1000000 := by
  decide

theorem corpus_then_empty_replayed : replay [1, 2] = [1, 2, 0] ∧ replay [] = [0] := by
  decide

end FuzzInputs
