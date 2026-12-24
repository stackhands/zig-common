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
  | .regular => .other
  | .fifo => if nonblock then .other else .blocked

def keepsMetadata (nonblock : Bool) (d : Dest) : Bool :=
  inspect nonblock d == .regular

theorem regular_keeps_metadata : keepsMetadata true .regular = true := by
  decide
