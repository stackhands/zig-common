/-
  Data invariants for fsyncDir in src/atomic.zig.
  O_DIRECTORY returns ENOTDIR for a FIFO.
  O_NONBLOCK returns on a FIFO.
-/

inductive Node where
  | directory
  | fifo
  deriving DecidableEq, Repr

inductive Result where
  | synced
  | notDir
  | blocked
  | opened
  deriving DecidableEq, Repr

def fsyncDir (directory : Bool) (nonblock : Bool) (syncDirectory : Bool) (n : Node) : Result :=
  match n with
  | .directory => if syncDirectory then .synced else .opened
  | .fifo =>
    if directory then .notDir
    else if nonblock then .opened
    else .blocked

theorem open_returns (n : Node) : fsyncDir true true true n ≠ .blocked := by
  cases n <;> decide

theorem fifo_is_refused : fsyncDir true true true .fifo = .notDir := by
  decide

theorem directory_is_synced : fsyncDir true true true .directory = .synced := by
  decide
