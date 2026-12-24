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
  | .fifo => if directory || nonblock then .blocked else .blocked

theorem open_returns (n : Node) : fsyncDir true true true n ≠ .blocked := by
  cases n <;> decide
