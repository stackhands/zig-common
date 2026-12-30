import ComparatorChallenges.IntentOpenModel

/-
  Data invariants for loadIntent, swapDirectories, dirId, and writeNamedAtomic in src/swap.zig.
  open(2) without O_NONBLOCK waits when the intent name is a readable FIFO.
  O_PATH does not wait on a FIFO.
  read(2) on an O_PATH descriptor returns EBADF.
  O_NOFOLLOW without O_PATH fails with ELOOP when the intent is a symlink.
  statx does not open the name.
  O_CREAT with O_EXCL returns EEXIST when the name exists.
-/

theorem intent_open_returns (i : Intent) : loadIntent true i ≠ .blocked := by
  cases i <;> decide

theorem fifo_intent_is_refused : loadIntent true .fifo = .refused := by
  decide

theorem fifo_intent_stops_swap : swapContinues true .fifo = false := by
  decide

theorem absent_intent_continues : swapContinues true .absent = true := by
  decide

theorem regular_intent_is_accepted : loadIntent true .regular = .accepted := by
  decide

theorem opath_refuses_regular_intent : loadKind .opath .regular = .refused := by
  decide

theorem opath_refuses_fifo_intent : loadKind .opath .fifo = .refused := by
  decide

theorem symlink_intent_is_refused : loadIntent true .symlink = .refused := by
  decide

theorem path_then_read_agrees (i : Intent) (readable : Bool) :
    loadProbe .pathThenRead i readable = loadProbe .nonblock i readable := by
  cases i <;> cases readable <;> decide

theorem path_only_refuses_readable_regular :
    loadProbe .pathOnly .regular true = .refused := by
  decide

theorem blocking_readable_intent_waits :
    loadProbe .blocking .fifo true = .blocked := by
  decide

theorem stat_does_not_wait :
    waitsOnReadableFifo .stat = false := by
  decide

theorem exclusive_create_does_not_wait :
    waitsOnReadableFifo .createExcl = false := by
  decide
