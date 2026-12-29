import ComparatorChallenges.HeldOpenModel

/-
  Trusted statements for HeldOpen.
  The solution module HeldOpen proves these statements.
-/

theorem inspect_returns (d : Dest) : inspect true d ≠ .blocked := by
  sorry

theorem held_write_returns (d : Dest) : writeHeld true d = .replaced := by
  sorry

theorem regular_keeps_metadata : keepsMetadata true .regular = true := by
  sorry

theorem fifo_is_other : inspect true .fifo = .other := by
  sorry

theorem blocking_readable_fifo_waits :
    (view .blocking .fifo true).result = .blocked := by
  sorry

theorem nonblock_denies_unreadable_fifo :
    (view .nonblock .fifo false).result = .denied := by
  sorry

theorem path_only_denies_readable_regular :
    (view .pathOnly .regular true).result = .denied := by
  sorry

theorem path_then_read_replaces_unreadable_fifo :
    (view .pathThenRead .fifo false).result = .replaced := by
  sorry

theorem directory_open_does_not_wait :
    waitsOnReadableFifo .directory = false := by
  sorry

theorem exclusive_create_does_not_wait :
    waitsOnReadableFifo .createExcl = false := by
  sorry

theorem symlink_is_refused : nodeOutcome .symlink = .refused := by
  sorry
