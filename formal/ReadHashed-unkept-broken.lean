def retain (_keep : Bool) (kept chunk : List Nat) : List Nat :=
  kept ++ chunk

def retainAll (keep : Bool) (kept : List Nat) : List (List Nat) → List Nat
  | [] => kept
  | c :: cs => retainAll keep (retain keep kept c) cs

theorem broken_unkept_retains_nothing :
    retainAll false [] [[1, 2]] = [] := by
  decide
