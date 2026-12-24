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
  | .directory => false
  | .createExcl => true

theorem exclusive_create_does_not_wait :
    waitsOnReadableFifo .createExcl = false := by
  decide
