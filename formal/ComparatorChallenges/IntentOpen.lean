import ComparatorChallenges.IntentOpenModel

/-
  Trusted statements for IntentOpen.
  The solution module IntentOpen proves these statements.
-/

theorem intent_open_returns (i : Intent) : loadIntent true i ≠ .blocked := by
  sorry

theorem fifo_intent_is_refused : loadIntent true .fifo = .refused := by
  sorry

theorem fifo_intent_stops_swap : swapContinues true .fifo = false := by
  sorry

theorem absent_intent_continues : swapContinues true .absent = true := by
  sorry

theorem regular_intent_is_accepted : loadIntent true .regular = .accepted := by
  sorry

theorem opath_refuses_regular_intent : loadKind .opath .regular = .refused := by
  sorry

theorem opath_refuses_fifo_intent : loadKind .opath .fifo = .refused := by
  sorry

theorem symlink_intent_is_refused : loadIntent true .symlink = .refused := by
  sorry

theorem path_then_read_agrees (i : Intent) (readable : Bool) :
    loadProbe .pathThenRead i readable = loadProbe .nonblock i readable := by
  sorry

theorem path_only_refuses_readable_regular :
    loadProbe .pathOnly .regular true = .refused := by
  sorry

theorem blocking_readable_intent_waits :
    loadProbe .blocking .fifo true = .blocked := by
  sorry

theorem stat_does_not_wait :
    waitsOnReadableFifo .stat = false := by
  sorry

theorem exclusive_create_does_not_wait :
    waitsOnReadableFifo .createExcl = false := by
  sorry
