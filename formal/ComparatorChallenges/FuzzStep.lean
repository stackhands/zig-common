import ComparatorChallenges.Model

/-
  Trusted statements for FuzzStep.
  The solution module FuzzInputs proves these statements.
-/

namespace FuzzInputs

theorem fuzz_step_is_safe : fuzzMode = .safe := by
  decide

theorem fuzz_step_is_bounded : 0 < fuzzLimit ∧ fuzzLimit ≤ 1000000 := by
  decide

theorem corpus_then_empty_replayed : replay [1, 2] = [1, 2, 0] ∧ replay [] = [0] := by
  decide

end FuzzInputs
