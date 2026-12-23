def moduleByteLimit : Nat := 1073741824

def acceptLate (total n limit : Nat) : Bool :=
  decide (total + n ≤ limit + 1)

theorem one_past_cap_is_refused :
    acceptLate moduleByteLimit 1 moduleByteLimit = false := by
  decide
