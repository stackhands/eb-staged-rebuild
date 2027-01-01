/-
  Data invariants for readHashed in zig/run.zig.
-/

import ComparatorChallenges.ReadHashedModel

theorem chunked_hash_equals_concatenation (h : Hasher σ)
    (hnil : ∀ s, h.update s [] = s)
    (hassoc : ∀ s xs ys, h.update (h.update s xs) ys = h.update s (xs ++ ys))
    (s : σ) (cs : List (List Nat)) :
    hashChunks h s cs = h.update s cs.flatten := by
  induction cs generalizing s with
  | nil =>
    simp [hashChunks, hnil]
  | cons c cs ih =>
    simp only [hashChunks, List.flatten_cons]
    rw [ih, hassoc]

theorem length_above_cap_is_refused (total n : Nat) (h : moduleByteLimit < total + n) :
    accept total n moduleByteLimit = false := by
  simp [accept]
  omega

theorem length_within_cap_is_accepted (total n : Nat) (h : total + n ≤ moduleByteLimit) :
    accept total n moduleByteLimit = true := by
  simp [accept, h]

theorem kept_bytes_equal_hashed_bytes (kept : List Nat) (cs : List (List Nat)) :
    retainAll true kept cs = kept ++ cs.flatten := by
  induction cs generalizing kept with
  | nil =>
    simp [retainAll]
  | cons c cs ih =>
    simp [retainAll, retain, ih, List.append_assoc]

theorem unkept_retains_nothing (cs : List (List Nat)) :
    retainAll false [] cs = [] := by
  induction cs with
  | nil => rfl
  | cons c cs ih =>
    simp [retainAll, retain, ih]
