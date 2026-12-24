inductive OpenKind where
  | opath
  | nonblock
  deriving DecidableEq, Repr

inductive Intent where
  | fifo
  deriving DecidableEq, Repr

inductive Loaded where
  | accepted
  | refused
  deriving DecidableEq, Repr

def loadKind (k : OpenKind) (i : Intent) : Loaded :=
  match k, i with
  | _, .fifo => .accepted

theorem opath_refuses_fifo_intent : loadKind .opath .fifo = .refused := by
  decide
