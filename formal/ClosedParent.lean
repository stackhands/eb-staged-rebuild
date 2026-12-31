/-
  Data invariants for previewTreeLine, previewModuleLine, previewLinkLine, previewJournalWrite
  and previewRestorePublished in zig/run.zig, previewSwap and previewHoldRename in zig/swap.zig,
  previewRetire in zig/admin.zig, previewRollback in zig/forward.zig, and preview in zig/rootlock.zig,
  when a parent directory refuses a new name.
-/

import ComparatorChallenges.ClosedParentModel

theorem preview_parent_matches_rollback (writable : Bool) (op : Op) :
    previewErrno writable op false = rollbackErrno writable op := by
  simp [previewErrno]

theorem preview_names_a_closed_parent (op : Op) :
    previewErrno false op false = 13 := by
  cases op <;> decide

theorem preview_closed_parent_exits_2 (op : Op) :
    previewExit false op false = rollbackExit false op := by
  cases op <;> decide

theorem preview_leaves_a_missing_lock_missing (writable : Bool) :
    lockLeft false writable false = false := by
  cases writable <;> decide

theorem preview_lock_matches_rollback_on_a_missing_lock (lockPresent writable : Bool) :
    lockPreviewErrno lockPresent writable false = lockRollbackErrno lockPresent writable := by
  cases lockPresent <;> cases writable <;> decide

theorem preview_restore_refusal_matches_rollback (restored tree module journal : Bool) :
    previewRefusal restored tree module journal false = rollbackRefusal restored tree module journal := by
  simp [previewRefusal, rollbackRefusal]

theorem preview_names_the_restore_of_a_closed_run_directory (restored tree module : Bool) :
    previewRefusal restored tree module false false = Refusal.restore := by
  cases restored <;> cases tree <;> cases module <;> decide

theorem preview_names_the_restore_of_a_restored_tree :
    previewRefusal true false false true false = Refusal.restore := by
  decide
