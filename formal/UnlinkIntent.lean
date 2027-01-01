/-
  Data invariants for previewUnlinkIntent in zig/swap.zig,
  called from previewClearSwapIntent in zig/run.zig and
  PreviewDisk.previewClearIntent in zig/swap.zig.
-/

import ComparatorChallenges.UnlinkIntentModel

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
