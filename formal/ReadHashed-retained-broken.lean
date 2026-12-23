def dropChunk (kept : List Nat) (_chunk : List Nat) : List Nat :=
  kept

theorem broken_kept_bytes_match :
    dropChunk [] [1, 2] = [] ++ [1, 2] := by
  decide
