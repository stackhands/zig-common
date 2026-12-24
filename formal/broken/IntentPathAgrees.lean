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
  | .absent, _ => .none
  | .regular, .pathOnly => .refused
  | .regular, _ => if readable then .accepted else .refused
  | .fifo, .pathThenRead => if readable then .blocked else .refused
  | .fifo, .blocking => if readable then .blocked else .refused
  | .fifo, _ => .refused

theorem path_then_read_agrees (i : Intent) (readable : Bool) :
    loadProbe .pathThenRead i readable = loadProbe .nonblock i readable := by
  cases i <;> cases readable <;> decide
