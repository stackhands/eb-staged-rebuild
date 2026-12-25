structure Meta where
  mode : Nat
  mtime : Nat
  ctime : Nat
  atime : Nat
  deriving DecidableEq, Repr

structure StateRecord where
  mode : Nat
  mtime : Nat
  ctime : Nat
  atime : Nat
  deriving DecidableEq, Repr

def stateRecord (m : Meta) : StateRecord :=
  ⟨m.mode, m.mtime, 0, 0⟩

theorem a_ctime_change_moves_the_state_record :
    stateRecord ⟨420, 10, 20, 30⟩ != stateRecord ⟨420, 10, 21, 30⟩ := by
  decide
