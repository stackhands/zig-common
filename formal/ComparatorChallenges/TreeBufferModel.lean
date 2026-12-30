/-
  Data invariants for copyTreeWalk and removeTree in src/fsx.zig.
  A 200 byte name occupies 224 bytes once the 19 byte header, the NUL,
  and 8 byte alignment are counted.
  320 such names refill a 64 KiB buffer.
-/

inductive Nm where
  | nest
  | leaf
  | inner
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

def parentListed : Walk :=
  record true (listInto true (record true start) .leaf)

def copiedWalk : Walk :=
  record true (listInto true parentListed .inner)

def borrowedWalk : Walk :=
  listInto true (record false start) .leaf

def nameLen : Nat := 200
def header : Nat := 19
def align (n : Nat) : Nat := (n + 7) / 8 * 8
def recLen : Nat := align (header + nameLen + 1)
def bufBytes : Nat := 64 * 1024
def dotRec : Nat := align (header + 1 + 1)
def dotDotRec : Nat := align (header + 2 + 1)
def names : Nat := 320
def recordBytes : Nat := names * recLen + dotRec + dotDotRec
def fit : Nat := (bufBytes - dotRec - dotDotRec) / recLen
