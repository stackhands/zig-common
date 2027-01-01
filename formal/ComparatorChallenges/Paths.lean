import ComparatorChallenges.Model

/-
  Trusted statements for Paths.
  The solution module FuzzInputs proves these statements.
-/

namespace FuzzInputs

theorem norm_idempotent (x y z : Part) : norm (norm [x, y, z]) = norm [x, y, z] := by
  cases x <;> cases y <;> cases z <;> decide

theorem beneath_stays_inside (x y z : Step) : (walk true 0 [x, y, z]).isSome = true → escapes 0 [x, y, z] = false := by
  cases x <;> cases y <;> cases z <;> decide

theorem harness_gate_stays_inside (kind : OpenKind) (x y z : Step) : (harnessOpen true kind [x, y, z]).isSome = true → harnessEscapes kind [x, y, z] = false := by
  cases kind <;> cases x <;> cases y <;> cases z <;> decide

end FuzzInputs
