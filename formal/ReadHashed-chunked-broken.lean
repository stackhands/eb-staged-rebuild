structure Hasher (σ : Type) where
  update : σ → List Nat → σ

def hashChunks (_h : Hasher σ) (s : σ) : List (List Nat) → σ
  | [] => s
  | _ :: cs => hashChunks _h s cs

def concatHasher : Hasher (List Nat) := ⟨fun s xs => s ++ xs⟩

theorem broken_chunked_hash_equals_concatenation :
    hashChunks concatHasher [] [[1], [2]] = concatHasher.update [] [1, 2] := by
  decide
