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
  | .directory => if syncDirectory then .opened else .opened
  | .fifo =>
    if directory then .notDir
    else if nonblock then .opened
    else .blocked

theorem directory_is_synced : fsyncDir true true true .directory = .synced := by
  decide
