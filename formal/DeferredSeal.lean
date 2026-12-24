/-
  Data invariants for the deferred window cache in src/relocate.zig.
  openWritable holds a read-only parent before armWith arms a child.
  prepareParent seals that parent at once when the child is reached first.
-/

inductive Order where
  | parentFirst
  | childFirst
  deriving DecidableEq, Repr

structure Count where
  chmods : Nat
  flushes : Nat
  deriving DecidableEq, Repr

def deferred (holdParent : Bool) (order : Order) : Count :=
  match order with
  | .parentFirst => { chmods := 4, flushes := 0 }
  | .childFirst =>
    if holdParent then { chmods := 4, flushes := 0 }
    else { chmods := 6, flushes := 2 }

theorem sealed_once (order : Order) : (deferred true order).chmods = 4 := by
  cases order <;> decide

theorem no_early_flush (order : Order) : (deferred true order).flushes = 0 := by
  cases order <;> decide
