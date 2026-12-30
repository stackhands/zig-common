import ComparatorChallenges.SwapDirectoriesModel

/-
  Trusted statements for SwapDirectories.
  The solution module SwapDirectories proves these statements.
-/

namespace SwapDirectories

theorem id_eql_both_fields (d i : Nat) :
    Id.eql { dev := d, ino := i } { dev := d, ino := i } = true := by
  sorry

theorem id_eql_needs_inode (d i j : Nat) (h : i ≠ j) :
    Id.eql { dev := d, ino := i } { dev := d, ino := j } = false := by
  sorry

theorem id_eql_needs_device (d e i : Nat) (h : d ≠ e) :
    Id.eql { dev := d, ino := i } { dev := e, ino := i } = false := by
  sorry

theorem absent_intent_proceeds (live staged : Id) :
    intentChoice .absent live staged = .proceed := by
  sorry

theorem landed_pair_is_already_landed :
    intentChoice recorded oldStaged oldLive = .alreadyLanded := by
  sorry

theorem original_pair_proceeds :
    intentChoice recorded oldLive oldStaged = .proceed := by
  sorry

theorem foreign_pair_is_mismatch :
    intentChoice recorded { dev := 1, ino := 30 } oldStaged = .mismatch := by
  sorry

theorem aside_is_live_missing :
    fallbackState .missing .dir .dir = .aside := by
  sorry

theorem swapped_is_staged_missing :
    fallbackState .dir .missing .dir = .swapped := by
  sorry

theorem hold_not_dir_is_none (live staged : Kind) :
    fallbackState live staged .missing = .none := by
  sorry

theorem both_dirs_with_hold_is_none :
    fallbackState .dir .dir .dir = .none := by
  sorry

theorem landed_retry_sync_is_intervention :
    landedRetrySync true = .needsIntervention := by
  sorry

theorem landed_retry_sync_continues :
    landedRetrySync false = .continues := by
  sorry

theorem recovery_aside_is_intervention :
    recoveryError .failed .missing .dir .dir = .needsIntervention := by
  sorry

theorem recovery_swapped_is_intervention :
    recoveryError .failed .dir .missing .dir = .needsIntervention := by
  sorry

theorem recovery_original_stays_failed :
    recoveryError .failed .dir .dir .missing = .failed := by
  sorry

theorem recovery_keeps_intervention (live staged hold : Kind) :
    recoveryError .needsIntervention live staged hold = .needsIntervention := by
  sorry

theorem fallback_landed_is_intervention :
    fallbackError true = .needsIntervention := by
  sorry

theorem fallback_unlanded_is_failed :
    fallbackError false = .failed := by
  sorry

end SwapDirectories
