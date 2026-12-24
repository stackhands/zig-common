inductive Intent where
  | absent
  | regular
  | fifo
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
  | .fifo => if nonblock then .refused else .blocked

theorem blocking_intent_returns : loadIntent false .fifo ≠ .blocked := by
  decide
