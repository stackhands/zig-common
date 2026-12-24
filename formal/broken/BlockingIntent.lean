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

inductive Probe where
  | blocking
  | nonblock
  | pathOnly
  | pathThenRead
  deriving DecidableEq, Repr

def loadProbe (p : Probe) (i : Intent) (readable : Bool) : Loaded :=
  match i, p with
  | .fifo, .blocking => .refused
  | .fifo, _ => .refused
  | .regular, _ => if readable then .accepted else .refused
  | .absent, _ => .none

theorem blocking_readable_intent_waits :
    loadProbe .blocking .fifo true = .blocked := by
  decide
