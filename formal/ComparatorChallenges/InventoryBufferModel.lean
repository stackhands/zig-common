inductive Nm where
  | a
  | b
  | c
  | d
  | none
  deriving DecidableEq, Repr

structure Handle where
  owned : Bool
  name : Nm
  slot : Nat
  deriving DecidableEq, Repr

def readName (buf : List Nm) (h : Handle) : Nm :=
  if h.owned then h.name else buf.getD h.slot .none

def capture (copy : Bool) (buf : List Nm) (slot : Nat) : Handle :=
  { owned := copy, name := buf.getD slot .none, slot := slot }

structure Walk where
  buf : List Nm
  buffers : Nat
  recorded : List Handle
  listed : List Nm
  deriving DecidableEq, Repr

def listInto (reuse : Bool) (w : Walk) (batch : List Nm) : Walk :=
  { w with buf := batch, buffers := if reuse then w.buffers else w.buffers + 1 }

def record (copy : Bool) (w : Walk) (slot : Nat) : Walk :=
  { w with
    recorded := w.recorded ++ [capture copy w.buf slot],
    listed := w.listed ++ [w.buf.getD slot .none] }

def AllCopied (w : Walk) : Prop :=
  ∀ h, h ∈ w.recorded → h.owned = true

def NamesStay (w : Walk) : Prop :=
  List.map (readName w.buf) w.recorded = w.listed

def start : Walk :=
  { buf := [.a, .none], buffers := 1, recorded := [], listed := [] }

def copiedWalk : Walk :=
  listInto true (record true start 0) [.none, .b]

def borrowedWalk : Walk :=
  listInto true (record false start 0) [.none, .b]
