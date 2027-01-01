def lockRefusal (busy : Bool) (dry : Bool) : Nat :=
  if busy && !dry then 2 else 0

theorem preview_refuses_a_held_lock (dry : Bool) :
    lockRefusal true dry = 2 := by
  cases dry <;> decide
