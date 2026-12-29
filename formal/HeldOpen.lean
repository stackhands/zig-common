import ComparatorChallenges.HeldOpenModel

/-
  Data invariants for writeHeld, openAt, and requireNamedInode in src/dirseal.zig.
  A read open waits on a readable FIFO.
  A read open of a mode 000 FIFO returns EACCES.
  O_DIRECTORY returns ENOTDIR for a FIFO.
  O_CREAT with O_EXCL returns EEXIST when the name exists.
  fgetxattr fails on an O_PATH descriptor, so that descriptor cannot load ACLs.
  O_NOFOLLOW without O_PATH fails with ELOOP when the destination is a symlink.
-/

theorem inspect_returns (d : Dest) : inspect true d ≠ .blocked := by
  cases d <;> decide

theorem held_write_returns (d : Dest) : writeHeld true d = .replaced := by
  cases d <;> decide

theorem regular_keeps_metadata : keepsMetadata true .regular = true := by
  decide

theorem fifo_is_other : inspect true .fifo = .other := by
  decide

theorem blocking_readable_fifo_waits :
    (view .blocking .fifo true).result = .blocked := by
  decide

theorem nonblock_denies_unreadable_fifo :
    (view .nonblock .fifo false).result = .denied := by
  decide

theorem path_only_denies_readable_regular :
    (view .pathOnly .regular true).result = .denied := by
  decide

theorem path_then_read_replaces_unreadable_fifo :
    (view .pathThenRead .fifo false).result = .replaced := by
  decide

theorem directory_open_does_not_wait :
    waitsOnReadableFifo .directory = false := by
  decide

theorem exclusive_create_does_not_wait :
    waitsOnReadableFifo .createExcl = false := by
  decide

theorem symlink_is_refused : nodeOutcome .symlink = .refused := by
  decide
