/-
  Data invariants for readModuleChunks in zig/verify.zig.
-/

def moduleByteLimit : Nat := 1073741824
def moduleChunk : Nat := 65536

def accept (total n limit : Nat) : Bool :=
  decide (total + n ≤ limit ∧ n ≠ moduleChunk)

theorem exact_cap_is_accepted :
    accept 0 moduleByteLimit moduleByteLimit = true := by
  decide

theorem one_past_cap_is_refused :
    accept moduleByteLimit 1 moduleByteLimit = false := by
  decide

theorem chunk_that_lands_on_cap_is_accepted :
    accept (moduleByteLimit - moduleChunk) moduleChunk moduleByteLimit = true := by
  decide

theorem chunk_that_passes_cap_is_refused :
    accept (moduleByteLimit - moduleChunk + 1) moduleChunk moduleByteLimit = false := by
  decide

structure Hasher (σ : Type) where
  update : σ → List Nat → σ

def hashChunks (h : Hasher σ) (s : σ) : List (List Nat) → σ
  | [] => s
  | c :: cs => hashChunks h (h.update s c) cs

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

def retainAll (kept : List Nat) : List (List Nat) → List Nat
  | [] => kept
  | c :: cs => retainAll (kept ++ c) cs

theorem scanned_bytes_equal_concatenation (kept : List Nat) (cs : List (List Nat)) :
    retainAll kept cs = kept ++ cs.flatten := by
  induction cs generalizing kept with
  | nil =>
    simp [retainAll]
  | cons c cs ih =>
    simp [retainAll, ih, List.append_assoc]
