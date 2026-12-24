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
  | .childFirst => { chmods := if holdParent then 6 else 6, flushes := 2 }

theorem sealed_once (order : Order) : (deferred true order).chmods = 4 := by
  cases order <;> decide
