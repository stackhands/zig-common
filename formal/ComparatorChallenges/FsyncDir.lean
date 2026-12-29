import ComparatorChallenges.FsyncDirModel

/-
  Trusted statements for FsyncDir.
  The solution module FsyncDir proves these statements.
-/

theorem open_returns (n : Node) : fsyncDir true true true n ≠ .blocked := by
  sorry

theorem fifo_is_refused : fsyncDir true true true .fifo = .notDir := by
  sorry

theorem directory_is_synced : fsyncDir true true true .directory = .synced := by
  sorry
