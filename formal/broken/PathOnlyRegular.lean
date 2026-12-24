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
  | .regular, .pathOnly => { result := .replaced, kept := true }
  | .regular, _ => if readable then { result := .replaced, kept := true } else { result := .denied, kept := false }
  | .fifo, .blocking => if readable then { result := .blocked, kept := false } else { result := .denied, kept := false }
  | .fifo, .nonblock => if readable then { result := .replaced, kept := false } else { result := .denied, kept := false }
  | .fifo, _ => { result := .replaced, kept := false }
  | .absent, _ => { result := .replaced, kept := false }

theorem path_only_denies_readable_regular :
    (view .pathOnly .regular true).result = .denied := by
  decide
