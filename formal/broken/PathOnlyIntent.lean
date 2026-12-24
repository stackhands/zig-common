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
  | .regular, .pathOnly => .accepted
  | .regular, _ => if readable then .accepted else .refused
  | .fifo, .blocking => if readable then .blocked else .refused
  | .fifo, _ => .refused
  | .absent, _ => .none

theorem path_only_refuses_readable_regular :
    loadProbe .pathOnly .regular true = .refused := by
  decide
