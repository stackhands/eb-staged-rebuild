/-
  Data invariants for referencePartial and referenceCovered in zig/verify.zig.
-/

def scanLimit : Nat := 67108864

def referencePartial (size limit : Nat) : Bool :=
  decide (size > limit)

def referenceCovered (size limit : Nat) : Nat :=
  if 0 < size ∧ size < limit then size - 1 else min size limit

theorem exact_limit_is_complete :
    referencePartial scanLimit scanLimit = false ∧
      referenceCovered scanLimit scanLimit = scanLimit := by
  decide

theorem one_past_is_partial :
    referencePartial (scanLimit + 1) scanLimit = true ∧
      referenceCovered (scanLimit + 1) scanLimit = scanLimit := by
  decide

theorem shorter_is_whole (n : Nat) (h : n ≤ scanLimit) :
    referencePartial n scanLimit = false ∧ referenceCovered n scanLimit = n := by
  constructor
  · have hnot : ¬ n > scanLimit := by omega
    simpa [referencePartial] using hnot
  · simpa [referenceCovered] using Nat.min_eq_left h
