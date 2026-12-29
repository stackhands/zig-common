import ComparatorChallenges.DeferredSealModel

/-
  Data invariants for the deferred window cache in src/relocate.zig.
  openWritable holds a read-only parent before armWith arms a child.
  prepareParent seals that parent at once when the child is reached first.
-/

theorem sealed_once (order : Order) : (deferred true order).chmods = 4 := by
  cases order <;> decide

theorem no_early_flush (order : Order) : (deferred true order).flushes = 0 := by
  cases order <;> decide
