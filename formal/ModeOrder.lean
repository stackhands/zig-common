import ComparatorChallenges.ModeOrderModel

/-
  Data invariants for writeHeld and restoreFile in src/dirseal.zig.
  write(2) clears the set-user-ID bit, and clears the set-group-ID bit when the group-execute bit is set, unless the process holds CAP_FSETID.
  chown(2) clears those same bits.
  The temporary file is created with mode 0o600 and opened for writing.
-/

theorem held_mode_kept (d : Dest) (m : ModeBits) : heldMode true d m = m := by
  cases d <;> cases m with | mk s g x => cases s <;> cases g <;> cases x <;> decide
