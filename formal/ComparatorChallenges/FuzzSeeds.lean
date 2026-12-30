import ComparatorChallenges.FuzzSeedsModel

/-
  Trusted statements for FuzzSeeds.
  The solution module FuzzSeeds proves these statements.
-/

namespace FuzzSeeds

theorem moved_seed_keeps_bytes (s : Store) (p : Payload) : raw (moveToSource ⟨s, p⟩) = p := by
  sorry

theorem moved_seed_is_in_source (s : Store) (p : Payload) : (moveToSource ⟨s, p⟩).store = .source := by
  sorry

theorem binary_name_refused (p : Payload) : checkFile ⟨.binary, p⟩ = false := by
  sorry

theorem binary_content_refused (n : Name) : checkFile ⟨n, .binary⟩ = false := by
  sorry

theorem plain_file_accepted : checkFile ⟨.plain, .text⟩ = true := by
  sorry

theorem tests_wait_for_corpus (n : Name) (p : Payload) : testsRun [⟨.plain, .text⟩, ⟨n, p⟩] = checkFile ⟨n, p⟩ := by
  sorry

end FuzzSeeds
