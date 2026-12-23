def scanLimit : Nat := 67108864

def referenceCoveredClip (size limit : Nat) : Nat :=
  if 0 < size ∧ size < limit then size - 1 else min size limit

theorem shorter_is_whole :
    referenceCoveredClip 1 scanLimit = 1 := by
  decide
