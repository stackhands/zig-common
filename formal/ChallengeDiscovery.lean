import ComparatorChallenges.ChallengeDiscoveryModel

/-
  Data invariants for challengeJson, challengeLean, challengePaths, requireConfigs and main in formal/comparator_check.zig.
  A directory entry is a number and a kind, and the number orders the entries as file names do.
  The JSON file with a number names the challenge module with the same number.
  The model leaves out the contents of the JSON files, the choice between Comparator and the fallback, and failed builds.
  Each theorem checks fixed sample values.
-/

namespace ChallengeDiscovery

theorem every_json_found :
    discover [⟨4, .json⟩, ⟨2, .json⟩, ⟨7, .json⟩] = some [2, 4, 7] := by
  decide

theorem other_entries_skipped :
    discover [⟨1, .hidden⟩, ⟨2, .folder⟩, ⟨3, .other⟩, ⟨4, .vocabulary⟩, ⟨5, .json⟩] = some [5] := by
  decide

theorem found_in_name_order :
    discover [⟨2, .json⟩, ⟨3, .json⟩, ⟨1, .json⟩] = discover [⟨1, .json⟩, ⟨3, .json⟩, ⟨2, .json⟩] ∧
    discover [⟨3, .json⟩, ⟨1, .json⟩, ⟨2, .json⟩] = some [1, 2, 3] := by
  decide

theorem empty_set_refused :
    discover [] = none ∧ discover [⟨1, .other⟩, ⟨2, .vocabulary⟩] = none := by
  decide

theorem unnamed_challenge_refused :
    discover [⟨1, .json⟩, ⟨1, .challenge⟩, ⟨2, .challenge⟩] = none ∧
    discover [⟨1, .json⟩, ⟨1, .challenge⟩, ⟨2, .vocabulary⟩] = some [1] := by
  decide

theorem checked_equals_found :
    (runAll sample).map checked = some [1, 2, 3] := by
  decide

theorem build_before_check :
    runAll [⟨2, .json⟩, ⟨1, .json⟩] = some [.build 1, .check 1, .build 2, .check 2] ∧
    (runAll sample).map (builtFirst []) = some true := by
  decide

end ChallengeDiscovery
