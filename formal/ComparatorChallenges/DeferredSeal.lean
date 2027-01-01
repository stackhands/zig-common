import ComparatorChallenges.DeferredSealModel

/-
  Trusted statements for DeferredSeal.
  The solution module DeferredSeal proves these statements.
-/

theorem sealed_once (order : Order) : (deferred true order).chmods = 4 := by
  cases order <;> decide

theorem no_early_flush (order : Order) : (deferred true order).flushes = 0 := by
  cases order <;> decide
