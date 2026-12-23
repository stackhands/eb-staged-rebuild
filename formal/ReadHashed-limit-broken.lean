def moduleByteLimit : Nat := 1073741824

theorem broken_limit_holds :
    moduleByteLimit + 1 ≤ moduleByteLimit := by
  decide
