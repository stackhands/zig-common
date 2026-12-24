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
  | .absent => .refused
  | .regular => .accepted
  | .fifo => if nonblock then .refused else .blocked

def swapContinues (nonblock : Bool) (i : Intent) : Bool :=
  match loadIntent nonblock i with
  | .none => true
  | .accepted => true
  | _ => false

theorem absent_intent_continues : swapContinues true .absent = true := by
  decide
