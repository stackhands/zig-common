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
