inductive NameOpen where
  | read
  | nonblock
  | directory
  | createExcl
  deriving DecidableEq, Repr

def waitsOnReadableFifo (o : NameOpen) : Bool :=
  match o with
  | .read => true
  | .nonblock => false
  | .directory => true
  | .createExcl => false

theorem directory_open_does_not_wait :
    waitsOnReadableFifo .directory = false := by
  decide
