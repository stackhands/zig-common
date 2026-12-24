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
  | .fifo => if nonblock then .accepted else .blocked

def swapContinues (nonblock : Bool) (i : Intent) : Bool :=
  match loadIntent nonblock i with
  | .none => true
  | .accepted => true
  | _ => false

theorem fifo_intent_stops_swap : swapContinues true .fifo = false := by
  decide
