def moduleByteLimit : Nat := 1073741824

def acceptShort (total n limit : Nat) : Bool :=
  decide (total + n < limit)

theorem exact_cap_is_accepted :
    acceptShort 0 moduleByteLimit moduleByteLimit = true := by
  decide
