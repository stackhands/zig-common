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
  | .fifo => if nonblock then .other else .blocked

inductive Outcome where
  | replaced
  | refused
  | blocked
  deriving DecidableEq, Repr

def writeHeld (nonblock : Bool) (d : Dest) : Outcome :=
  match inspect nonblock d with
  | .blocked => .blocked
  | .other => .refused
  | _ => .replaced

theorem held_write_returns (d : Dest) : writeHeld true d = .replaced := by
  cases d <;> decide
