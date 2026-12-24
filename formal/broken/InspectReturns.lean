inductive Dest where
  | absent
  | regular
  | fifo
  deriving DecidableEq, Repr

inductive Seen where
  | absent
  | regular
  | other
  | blocked
  deriving DecidableEq, Repr

def inspect (nonblock : Bool) (d : Dest) : Seen :=
  match d with
  | .absent => .absent
  | .regular => .regular
  | .fifo => if nonblock then .blocked else .other

theorem inspect_returns (d : Dest) : inspect true d ≠ .blocked := by
  cases d <;> decide
