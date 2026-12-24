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
  | .regular => .refused
  | .symlink => .refused
  | .fifo => if nonblock then .refused else .blocked

theorem regular_intent_is_accepted : loadIntent true .regular = .accepted := by
  decide
