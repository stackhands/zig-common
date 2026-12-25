import ComparatorChallenges.Model

/-
  Trusted statements for Paths.
  The solution module FuzzInputs proves these statements.
-/

namespace FuzzInputs

theorem norm_idempotent (x y z : Part) : norm (norm [x, y, z]) = norm [x, y, z] := by
  sorry

theorem beneath_stays_inside (x y z : Step) : (walk true 0 [x, y, z]).isSome = true → escapes 0 [x, y, z] = false := by
  sorry

end FuzzInputs
