inductive Intent where
  | absent
  | regular
  | fifo
  | symlink
  deriving DecidableEq, Repr

inductive Loaded where
  | none
  | accepted
  | refused
  | blocked
  deriving DecidableEq, Repr

def loadIntent (nonblock : Bool) (i : Intent) : Loaded :=
  match i with
  | .absent => .none
  | .regular => .accepted
  | .symlink => .refused
  | .fifo => if nonblock then .blocked else .refused

theorem intent_open_returns (i : Intent) : loadIntent true i ≠ .blocked := by
  cases i <;> decide
