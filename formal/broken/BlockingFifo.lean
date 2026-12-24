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
  | .fifo, .blocking => if readable then { result := .replaced, kept := false } else { result := .denied, kept := false }
  | .fifo, .nonblock => if readable then { result := .replaced, kept := false } else { result := .denied, kept := false }
  | .fifo, _ => { result := .replaced, kept := false }
  | .regular, _ => if readable then { result := .replaced, kept := true } else { result := .denied, kept := false }
  | .absent, _ => { result := .replaced, kept := false }

theorem blocking_readable_fifo_waits :
    (view .blocking .fifo true).result = .blocked := by
  decide
