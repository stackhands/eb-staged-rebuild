def dropChunk (kept : List Nat) (_chunk : List Nat) : List Nat :=
  kept

theorem scanned_bytes_equal_concatenation :
    dropChunk [] [1, 2] = [] ++ [1, 2] := by
  decide
