def exitCode (refused dry : Bool) : Nat :=
  if refused then 0 else if dry then 0 else 0

theorem refused_preview_exits_2 (dry : Bool) :
    exitCode true dry = 2 := by
  cases dry <;> decide
