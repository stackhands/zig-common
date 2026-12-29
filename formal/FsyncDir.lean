import ComparatorChallenges.FsyncDirModel

/-
  Data invariants for fsyncDir in src/atomic.zig.
  O_DIRECTORY returns ENOTDIR for a FIFO.
  O_NONBLOCK returns on a FIFO.
-/

theorem open_returns (n : Node) : fsyncDir true true true n ≠ .blocked := by
  cases n <;> decide

theorem fifo_is_refused : fsyncDir true true true .fifo = .notDir := by
  decide

theorem directory_is_synced : fsyncDir true true true .directory = .synced := by
  decide
