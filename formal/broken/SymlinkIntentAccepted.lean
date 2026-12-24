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
  | .symlink => .accepted
  | .fifo => if nonblock then .refused else .blocked

theorem symlink_intent_is_refused : loadIntent true .symlink = .refused := by
  decide
