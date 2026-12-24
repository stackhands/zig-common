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
  | .childFirst => { chmods := if holdParent then 4 else 4, flushes := 2 }

theorem no_early_flush (order : Order) : (deferred true order).flushes = 0 := by
  cases order <;> decide
