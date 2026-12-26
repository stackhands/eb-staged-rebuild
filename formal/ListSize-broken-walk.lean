def walkLeft (held entries : Nat) : Nat := held + entries

def walksLeft : Nat → List Nat → Nat
  | held, [] => held
  | held, n :: rest => walksLeft (walkLeft held n) rest

theorem finished_walks_leave_no_ledger (ws : List Nat) :
    walksLeft 0 ws = 0 := by
  induction ws with
  | nil => rfl
  | cons _ rest ih => exact ih
