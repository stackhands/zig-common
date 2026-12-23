inductive Nm where
  | nest
  | leaf
  | none
  deriving DecidableEq, Repr

structure Handle where
  owned : Bool
  name : Nm
  deriving DecidableEq, Repr

def readName (buf : Nm) (h : Handle) : Nm :=
  if h.owned then h.name else buf

def capture (copy : Bool) (buf : Nm) : Handle :=
  { owned := copy, name := buf }

structure Walk where
  buf : Nm
  buffers : Nat
  recorded : List Handle
  listed : List Nm
  deriving DecidableEq, Repr

def listInto (reuse : Bool) (w : Walk) (batch : Nm) : Walk :=
  { w with buf := batch, buffers := if reuse then w.buffers else w.buffers + 1 }

def record (copy : Bool) (w : Walk) : Walk :=
  { w with
    recorded := w.recorded ++ [capture copy w.buf],
    listed := w.listed ++ [w.buf] }

def start : Walk :=
  { buf := .nest, buffers := 1, recorded := [], listed := [] }

theorem one_buffer :
    (listInto false (record true start) .leaf).buffers <= 1 := by
  decide
