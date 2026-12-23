def scanLimit : Nat := 67108864

def referencePartialLate (size limit : Nat) : Bool :=
  decide (size > limit + 1)

theorem one_past_is_partial :
    referencePartialLate (scanLimit + 1) scanLimit = true := by
  decide
