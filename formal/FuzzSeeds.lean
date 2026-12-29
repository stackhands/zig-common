import ComparatorChallenges.FuzzSeedsModel

/-
  Data invariants for raw, checkFile and checkDir in src/fuzz_corpus.zig and the corpus check in build.zig.
  A seed moved from a corpus file into source keeps its bytes and is stored in source.
  A corpus file is accepted only when its name is plain and its content is plain text.
  The library tests run only after every corpus file is accepted.
-/

namespace FuzzSeeds

theorem moved_seed_keeps_bytes (s : Store) (p : Payload) : raw (moveToSource ⟨s, p⟩) = p := by
  cases s <;> cases p <;> decide

theorem moved_seed_is_in_source (s : Store) (p : Payload) : (moveToSource ⟨s, p⟩).store = .source := by
  cases s <;> cases p <;> decide

theorem binary_name_refused (p : Payload) : checkFile ⟨.binary, p⟩ = false := by
  cases p <;> decide

theorem binary_content_refused (n : Name) : checkFile ⟨n, .binary⟩ = false := by
  cases n <;> decide

theorem plain_file_accepted : checkFile ⟨.plain, .text⟩ = true := by
  decide

theorem tests_wait_for_corpus (n : Name) (p : Payload) : testsRun [⟨.plain, .text⟩, ⟨n, p⟩] = checkFile ⟨n, p⟩ := by
  cases n <;> cases p <;> decide

end FuzzSeeds
