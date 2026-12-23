def nameLen : Nat := 200
def bufBytes : Nat := 64 * 1024
def names : Nat := 320

theorem raw_names_need_a_refill : names * nameLen + 1 + 2 > bufBytes := by
  decide
