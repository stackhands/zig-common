inductive NameOpen where
  | read
  | nonblock
  | stat
  | createExcl
  deriving DecidableEq, Repr

def waitsOnReadableFifo (o : NameOpen) : Bool :=
  match o with
  | .read => true
  | .nonblock => false
  | .stat => true
  | .createExcl => false

theorem stat_does_not_wait :
    waitsOnReadableFifo .stat = false := by
  decide
