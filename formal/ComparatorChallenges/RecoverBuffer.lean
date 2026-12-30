import ComparatorChallenges.RecoverBufferModel

/-
  Trusted statements for RecoverBuffer.
  The solution module RecoverBuffer proves these statements.
-/

theorem copied_name_ignores_refill (buf later : Nm) :
    readName later (capture true buf) = buf := by
  sorry

theorem copied_handle_ignores_buffer (h : Handle) (buf later : Nm) (hown : h.owned = true) :
    readName later h = readName buf h := by
  sorry

theorem one_buffer_is_reused (w : Walk) (batch : Nm) (h : w.buffers = 1) :
    (listInto true w batch).buffers = 1 := by
  sorry

theorem fresh_buffer_adds_one (w : Walk) (batch : Nm) :
    (listInto false w batch).buffers = w.buffers + 1 := by
  sorry

theorem map_read_copied (buf later : Nm) (hs : List Handle)
    (hall : ∀ h, h ∈ hs → h.owned = true) :
    List.map (readName later) hs = List.map (readName buf) hs := by
  sorry

theorem copied_walk_survives_refill (w : Walk) (batch : Nm)
    (hall : AllCopied w) (hstay : NamesStay w) :
    NamesStay (listInto true w batch) := by
  sorry

theorem record_copied_stays (w : Walk) (hstay : NamesStay w) :
    NamesStay (record true w) := by
  sorry

theorem record_copied_all (w : Walk) (hall : AllCopied w) :
    AllCopied (record true w) := by
  sorry

theorem copied_walk_keeps_name :
    List.map (readName copiedWalk.buf) copiedWalk.recorded = copiedWalk.listed := by
  sorry

theorem borrowed_walk_loses_name :
    List.map (readName borrowedWalk.buf) borrowedWalk.recorded ≠ borrowedWalk.listed := by
  sorry

theorem fresh_walk_two_buffers :
    (listInto false (record true start) .leaf).buffers = 2 := by
  sorry
