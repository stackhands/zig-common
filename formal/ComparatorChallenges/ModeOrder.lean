import ComparatorChallenges.ModeOrderModel

/-
  Trusted statements for ModeOrder.
  The solution module ModeOrder proves these statements.
-/

theorem held_mode_kept (d : Dest) (m : ModeBits) : heldMode true d m = m := by
  cases d <;> cases m with | mk s g x => cases s <;> cases g <;> cases x <;> decide
