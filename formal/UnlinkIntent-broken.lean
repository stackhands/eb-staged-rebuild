/-
  Data invariants for previewUnlinkIntent in zig/swap.zig,
  called from previewClearSwapIntent in zig/run.zig and
  PreviewDisk.previewClearIntent in zig/swap.zig.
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
  else if directoryOnly || true then (if n == Name.directory then 21 else 0)
  else unlinkErrno p n

theorem preview_unlink_matches_unlinkat (p : Parent) (n : Name) :
    previewErrno p n false = unlinkErrno p n := by
  simp [previewErrno]

theorem preview_unlink_names_a_closed_parent (n : Name) :
    n ≠ Name.missing → previewErrno ⟨false, false, false, false, false⟩ n false = 13 := by
  cases n <;> decide

theorem preview_unlink_names_an_immutable_parent (p : Parent) (n : Name) :
    n ≠ Name.missing → previewErrno { p with readOnly := false, immutable := true } n false = 1 := by
  cases n <;> simp [previewErrno, unlinkErrno]

theorem preview_unlink_names_a_sticky_parent (n : Name) :
    n ≠ Name.missing → previewErrno ⟨false, false, true, true, false⟩ n false = 1 := by
  cases n <;> decide

theorem preview_unlink_names_a_read_only_filesystem (p : Parent) (n : Name) :
    n ≠ Name.missing → previewErrno { p with readOnly := true } n false = 30 := by
  cases n <;> simp [previewErrno, unlinkErrno]

theorem preview_unlink_keeps_a_missing_name (p : Parent) :
    p.readOnly = false → previewErrno p Name.missing false = 0 := by
  intro h
  simp [previewErrno, unlinkErrno, h]

theorem preview_unlink_names_a_read_only_mount_for_a_missing_name (p : Parent) :
    previewErrno { p with readOnly := true } Name.missing false = 30 := by
  simp [previewErrno, unlinkErrno]

theorem preview_unlink_keeps_a_missing_parent (p : Parent) (n : Name) :
    previewErrno p n false true = 0 ∧ unlinkErrno p n true = 0 := by
  constructor
  · simp [previewErrno]
  · simp [unlinkErrno]
