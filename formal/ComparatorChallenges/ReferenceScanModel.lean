/-
  Shared vocabulary for the theorems of formal/ReferenceScan.lean.
  scanLimit models scan_limit in zig/verify.zig.
  referencePartial and referenceCovered model the functions of those names in zig/verify.zig.
-/

def scanLimit : Nat := 67108864

def referencePartial (size limit : Nat) : Bool :=
  decide (size > limit)

def referenceCovered (size limit : Nat) : Nat :=
  min size limit
