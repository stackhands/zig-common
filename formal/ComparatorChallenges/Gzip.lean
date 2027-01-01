import ComparatorChallenges.Model

/-
  Trusted statements for Gzip.
  The solution module FuzzInputs proves these statements.
-/

namespace FuzzInputs

theorem gzip_round_trip (p : Payload) : gunzip (gzip p) = some p := by
  cases p <;> decide

theorem damaged_gzip_refused (p : Payload) : gunzip ⟨p, false⟩ = none := by
  cases p <;> decide

end FuzzInputs
