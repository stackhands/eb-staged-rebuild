/-
  Shared vocabulary for the theorems of formal/UnlinkIntent.lean.
  unlinkErrno models the errno unlinkat would return for a swap-intent name.
  previewErrno models the errno that previewUnlinkIntent in zig/swap.zig reports for that name.
-/

inductive Name where
  | missing
  | regular
  | directory
  deriving DecidableEq, Repr

structure Parent where
  readOnly : Bool
  immutable : Bool
  writable : Bool
  stickyBlocked : Bool
  locked : Bool
  deriving DecidableEq, Repr

/-- The errno unlinkat returns for the swap-intent name. -/
def unlinkErrno (p : Parent) (n : Name) (parentMissing : Bool := false) : Nat :=
  if parentMissing then 0
  else if p.readOnly then 30
  else if n == Name.missing then 0
  else if p.immutable then 1
  else if !p.writable then 13
  else if p.stickyBlocked || p.locked then 1
  else if n == Name.directory then 21
  else 0

/-- The errno the preview reports for the same name.
`directoryOnly` is the retired check that names only a directory. -/
def previewErrno (p : Parent) (n : Name) (directoryOnly : Bool) (parentMissing : Bool := false) : Nat :=
  if parentMissing then 0
  else if directoryOnly then (if n == Name.directory then 21 else 0)
  else unlinkErrno p n
