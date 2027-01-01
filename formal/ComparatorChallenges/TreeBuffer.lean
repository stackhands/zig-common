import ComparatorChallenges.TreeBufferModel

/-
  Trusted statements for TreeBuffer.
  The solution module TreeBuffer proves these statements.
-/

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

theorem copied_walk_survives_refill (w : Walk) (batch : Nm)
    (hall : AllCopied w) (hstay : NamesStay w) :
    NamesStay (listInto true w batch) := by
  unfold NamesStay at *

theorem record_copied_stays (w : Walk) (hstay : NamesStay w) :
    NamesStay (record true w) := by
  unfold NamesStay at *

theorem record_copied_all (w : Walk) (hall : AllCopied w) :
    AllCopied (record true w) := by
  intro h hh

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

theorem rec_len_is_224 : recLen = 224 := by sorry
theorem dot_records_are_24 : dotRec = 24 ∧ dotDotRec = 24 := by sorry
theorem fit_is_292 : fit = 292 := by sorry
theorem first_batch_bytes : fit * recLen + dotRec + dotDotRec = 65456 := by sorry
theorem second_batch_bytes : (names - fit) * recLen = 6272 := by sorry
theorem record_bytes_are_71728 : recordBytes = 71728 := by sorry
theorem names_need_a_refill : recordBytes > bufBytes := by sorry
theorem raw_names_fit_without_headers : names * nameLen + 1 + 2 < bufBytes := by sorry
