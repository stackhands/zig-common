inductive OpenKind where
  | opath
  | nonblock
  deriving DecidableEq, Repr

inductive Intent where
  | regular
  deriving DecidableEq, Repr

inductive Loaded where
  | accepted
  | refused
  deriving DecidableEq, Repr

def loadKind (k : OpenKind) (i : Intent) : Loaded :=
  match k, i with
  | _, .regular => .accepted

theorem opath_refuses_regular_intent : loadKind .opath .regular = .refused := by
  decide
