def scanLimit : Nat := 67108864

def referencePartialAt (size limit : Nat) : Bool :=
  decide (size ≥ limit)

theorem exact_limit_is_not_partial :
    referencePartialAt scanLimit scanLimit = false := by
  decide
