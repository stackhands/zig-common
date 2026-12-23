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

theorem copied_name_ignores_refill (buf later : Nm) :
    readName later (capture true buf) = buf := by
  rfl

theorem copied_handle_ignores_buffer (h : Handle) (buf later : Nm) (hown : h.owned = true) :
    readName later h = readName buf h := by
  simp [readName, hown]

theorem one_buffer_is_reused (w : Walk) (batch : Nm) (h : w.buffers = 1) :
    (listInto true w batch).buffers = 1 := by
  simp [listInto, h]

theorem fresh_buffer_adds_one (w : Walk) (batch : Nm) :
    (listInto false w batch).buffers = w.buffers + 1 := by
  simp [listInto]

theorem map_read_copied (buf later : Nm) (hs : List Handle)
    (hall : ∀ h, h ∈ hs → h.owned = true) :
    List.map (readName later) hs = List.map (readName buf) hs := by
  induction hs with
  | nil => rfl
  | cons h hs ih =>
    have hh : h.owned = true := hall h (by simp)
    have ht : ∀ x, x ∈ hs → x.owned = true := fun x hx => hall x (by simp [hx])
    simp [readName, hh, ih ht]

theorem copied_walk_survives_refill (w : Walk) (batch : Nm)
    (hall : AllCopied w) (hstay : NamesStay w) :
    NamesStay (listInto true w batch) := by
  unfold NamesStay at *
  simp only [listInto, ite_true]
  rw [map_read_copied w.buf batch w.recorded hall]
  exact hstay

theorem record_copied_stays (w : Walk) (hstay : NamesStay w) :
    NamesStay (record true w) := by
  unfold NamesStay at *
  simp only [record, List.map_append, List.map_cons, List.map_nil, readName]
  rw [hstay]
  rfl

theorem record_copied_all (w : Walk) (hall : AllCopied w) :
    AllCopied (record true w) := by
  intro h hh
  simp only [record, List.mem_append, List.mem_singleton] at hh
  rcases hh with hh | hh
  · exact hall h hh
  · rw [hh]; rfl

def start : Walk :=
  { buf := .nest, buffers := 1, recorded := [], listed := [] }

def parentListed : Walk :=
  record true (listInto true (record true start) .leaf)

def copiedWalk : Walk :=
  record true (listInto true parentListed .inner)

def borrowedWalk : Walk :=
  listInto true (record false start) .leaf

theorem copied_walk_keeps_name :
    List.map (readName copiedWalk.buf) copiedWalk.recorded = copiedWalk.listed := by
  decide

theorem copied_walk_one_buffer :
    copiedWalk.buffers = 1 := by
  decide

theorem borrowed_walk_loses_name :
    List.map (readName borrowedWalk.buf) borrowedWalk.recorded ≠ borrowedWalk.listed := by
  decide

theorem child_buffer_is_second :
    (listInto false parentListed .inner).buffers = 2 := by
  decide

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

theorem rec_len_is_224 : recLen = 224 := by decide
theorem dot_records_are_24 : dotRec = 24 ∧ dotDotRec = 24 := by decide
theorem fit_is_292 : fit = 292 := by decide
theorem first_batch_bytes : fit * recLen + dotRec + dotDotRec = 65456 := by decide
theorem second_batch_bytes : (names - fit) * recLen = 6272 := by decide
theorem record_bytes_are_71728 : recordBytes = 71728 := by decide
theorem names_need_a_refill : recordBytes > bufBytes := by decide
theorem raw_names_fit_without_headers : names * nameLen + 1 + 2 < bufBytes := by decide
