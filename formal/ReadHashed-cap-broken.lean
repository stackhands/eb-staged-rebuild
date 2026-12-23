def moduleByteLimit : Nat := 1073741824

def accept (total n limit : Nat) : Bool :=
  decide (total + n < limit)

theorem broken_length_within_cap_is_accepted :
    accept 0 moduleByteLimit moduleByteLimit = true := by
  decide
