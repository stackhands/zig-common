/-
  Data invariants for scanModulesDirs, walkModuleDirArmed and loadInventoryDir
  in src/inventory.zig.
  Each directory is drained and each dirent name is copied before the buffer
  is reused.
-/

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

/-- Every recorded handle is a copy of the name that was listed. -/
def AllCopied (w : Walk) : Prop :=
  ∀ h, h ∈ w.recorded → h.owned = true

def NamesStay (w : Walk) : Prop :=
  List.map (readName w.buf) w.recorded = w.listed

theorem copied_name_equals_listed (buf later : List Nm) (slot : Nat) :
    readName later (capture true buf slot) = buf.getD slot .none := by
  rfl

theorem copied_handle_ignores_buffer (h : Handle) (buf later : List Nm) (hown : h.owned = true) :
    readName later h = readName buf h := by
  simp [readName, hown]

theorem one_buffer_is_reused (w : Walk) (batch : List Nm) (h : w.buffers = 1) :
    (listInto true w batch).buffers = 1 := by
  simp [listInto, h]

theorem fresh_buffer_adds_one (w : Walk) (batch : List Nm) :
    (listInto false w batch).buffers = w.buffers + 1 := by
  rfl

theorem map_read_copied (buf later : List Nm) (hs : List Handle)
    (hall : ∀ h, h ∈ hs → h.owned = true) :
    List.map (readName later) hs = List.map (readName buf) hs := by
  induction hs with
  | nil => rfl
  | cons h hs ih =>
    have hh : h.owned = true := hall h (by simp)
    have ht : ∀ x, x ∈ hs → x.owned = true := fun x hx => hall x (by simp [hx])
    simp [readName, hh, ih ht]

theorem copied_walk_survives_reuse (w : Walk) (batch : List Nm)
    (hall : AllCopied w) (hstay : NamesStay w) :
    NamesStay (listInto true w batch) := by
  unfold NamesStay at *
  simp only [listInto, ite_true]
  rw [map_read_copied w.buf batch w.recorded hall]
  exact hstay

theorem record_copied_stays (w : Walk) (slot : Nat)
    (_hall : AllCopied w) (hstay : NamesStay w) :
    NamesStay (record true w slot) := by
  unfold NamesStay at *
  simp only [record, List.map_append, List.map_cons, List.map_nil]
  rw [hstay]
  rfl

theorem record_copied_all (w : Walk) (slot : Nat) (hall : AllCopied w) :
    AllCopied (record true w slot) := by
  intro h hh
  simp only [record, List.mem_append, List.mem_singleton] at hh
  rcases hh with hh | hh
  · exact hall h hh
  · rw [hh]; rfl

def start : Walk :=
  { buf := [.a, .none], buffers := 1, recorded := [], listed := [] }

def copiedWalk : Walk :=
  listInto true (record true start 0) [.none, .b]

def borrowedWalk : Walk :=
  listInto true (record false start 0) [.none, .b]

theorem copied_walk_keeps_name :
    List.map (readName copiedWalk.buf) copiedWalk.recorded = copiedWalk.listed := by
  decide

theorem borrowed_walk_loses_name :
    List.map (readName borrowedWalk.buf) borrowedWalk.recorded ≠ borrowedWalk.listed := by
  decide

theorem fresh_walk_two_buffers :
    (listInto false (record false start 0) [.none, .b]).buffers = 2 := by
  decide
