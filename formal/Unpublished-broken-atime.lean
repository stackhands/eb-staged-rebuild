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
  ⟨m.mode, m.mtime, m.ctime, m.atime⟩

theorem an_atime_change_leaves_the_state_record :
    stateRecord ⟨420, 10, 20, 30⟩ = stateRecord ⟨420, 10, 20, 31⟩ := by
  decide
