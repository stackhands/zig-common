import ComparatorChallenges.InventoryBufferModel

/-
  Trusted statements for InventoryBuffer.
  The solution module InventoryBuffer proves these statements.
-/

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

theorem copied_walk_survives_reuse (w : Walk) (batch : List Nm)
    (hall : AllCopied w) (hstay : NamesStay w) :
    NamesStay (listInto true w batch) := by
  unfold NamesStay at *

theorem record_copied_stays (w : Walk) (slot : Nat)
    (_hall : AllCopied w) (hstay : NamesStay w) :
    NamesStay (record true w slot) := by
  unfold NamesStay at *

theorem record_copied_all (w : Walk) (slot : Nat) (hall : AllCopied w) :
    AllCopied (record true w slot) := by
  intro h hh

theorem copied_walk_keeps_name :
    List.map (readName copiedWalk.buf) copiedWalk.recorded = copiedWalk.listed := by
  decide

theorem borrowed_walk_loses_name :
    List.map (readName borrowedWalk.buf) borrowedWalk.recorded ≠ borrowedWalk.listed := by
  decide

theorem fresh_walk_two_buffers :
    (listInto false (record false start 0) [.none, .b]).buffers = 2 := by
  decide
