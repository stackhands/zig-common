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
  | .fifo => if directory then .opened else if nonblock then .opened else .blocked

theorem fifo_is_refused : fsyncDir true true true .fifo = .notDir := by
  decide
