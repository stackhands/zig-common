inductive Dest where
  | absent
  | regular
  | fifo
  deriving DecidableEq, Repr

inductive Probe where
  | blocking
  | nonblock
  | pathOnly
  | pathThenRead
  deriving DecidableEq, Repr

inductive Result where
  | replaced
  | denied
  | blocked
  deriving DecidableEq, Repr

structure View where
  result : Result
  kept : Bool
  deriving DecidableEq, Repr

def view (p : Probe) (d : Dest) (readable : Bool) : View :=
  match d, p with
  | .fifo, .pathThenRead => if readable then { result := .replaced, kept := false } else { result := .denied, kept := false }
  | .fifo, .blocking => if readable then { result := .blocked, kept := false } else { result := .denied, kept := false }
  | .fifo, .nonblock => if readable then { result := .replaced, kept := false } else { result := .denied, kept := false }
  | .fifo, .pathOnly => { result := .replaced, kept := false }
  | .regular, _ => if readable then { result := .replaced, kept := true } else { result := .denied, kept := false }
  | .absent, _ => { result := .replaced, kept := false }

theorem path_then_read_replaces_unreadable_fifo :
    (view .pathThenRead .fifo false).result = .replaced := by
  decide
