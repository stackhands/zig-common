/-
  Data invariants for recoverTree, sweepReady, namesOnInode and
  linksInTree in src/relocate.zig.
-/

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

def AllCopied (w : Walk) : Prop :=
  ∀ h, h ∈ w.recorded → h.owned = true

def NamesStay (w : Walk) : Prop :=
  List.map (readName w.buf) w.recorded = w.listed

def start : Walk :=
  { buf := .nest, buffers := 1, recorded := [], listed := [] }

def copiedWalk : Walk :=
  listInto true (record true start) .leaf

def borrowedWalk : Walk :=
  listInto true (record false start) .leaf
