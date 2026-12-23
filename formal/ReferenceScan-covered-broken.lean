def scanLimit : Nat := 67108864

def referenceCoveredShort (size limit : Nat) : Nat :=
  if size ≥ limit then limit - 1 else size

theorem exact_limit_is_covered :
    referenceCoveredShort scanLimit scanLimit = scanLimit := by
  decide
