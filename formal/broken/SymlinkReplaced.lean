inductive Node where
  | symlink
  | fifo
  | regular
  deriving DecidableEq, Repr

inductive Outcome where
  | replaced
  | refused
  deriving DecidableEq, Repr

def nodeOutcome (n : Node) : Outcome :=
  match n with
  | .symlink => .replaced
  | .fifo => .replaced
  | .regular => .replaced

theorem symlink_is_refused : nodeOutcome .symlink = .refused := by
  decide
