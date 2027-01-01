/-
  Data invariants for previewTreeLine, previewModuleLine, previewLinkLine, previewJournalWrite
  and previewRestorePublished in zig/run.zig, previewSwap and previewHoldRename in zig/swap.zig,
  previewRetire in zig/admin.zig, previewRollback in zig/forward.zig, and preview in zig/rootlock.zig,
  when a parent directory refuses a new name.
-/

inductive Op where
  | tree
  | module
  | link
  | lock
  | hold
  | journal
  | root
  deriving DecidableEq, Repr

/-- The errno rollback gives for `op` when `writable` says whether the parent accepts a new name. -/
def rollbackErrno (writable : Bool) (_op : Op) : Nat :=
  if writable then 0 else 13

/-- The errno a preview gives for the same parent.
`skip` leaves the parent's write permission unread. -/
def previewErrno (writable : Bool) (op : Op) (skip : Bool) : Nat :=
  if skip then 0 else rollbackErrno writable op

theorem preview_parent_matches_rollback (writable : Bool) (op : Op) :
    previewErrno writable op false = rollbackErrno writable op := by
  simp [previewErrno]

theorem preview_names_a_closed_parent (op : Op) :
    previewErrno false op false = 13 := by
  cases op <;> decide

/-- The exit status of a preview or a rollback. -/
def exitOf (errno : Nat) : Nat :=
  if errno == 0 then 0 else 2

def rollbackExit (writable : Bool) (op : Op) : Nat :=
  exitOf (rollbackErrno writable op)

def previewExit (writable : Bool) (op : Op) (skip : Bool) : Nat :=
  exitOf (previewErrno writable op skip)

theorem preview_closed_parent_exits_2 (op : Op) :
    previewExit false op false = rollbackExit false op := by
  cases op <;> decide

/-- Whether the lock file is present after the preview.
`lockPresent` is whether the lock file was already there. -/
def lockLeft (lockPresent writable : Bool) (create : Bool) : Bool :=
  if lockPresent then true else if create && writable then true else false

theorem preview_leaves_a_missing_lock_missing (writable : Bool) :
    lockLeft false writable false = false := by
  cases writable <;> decide

/-- The errno of the lock preview when the lock file is absent. -/
def lockPreviewErrno (lockPresent writable skip : Bool) : Nat :=
  if lockPresent then 0 else previewErrno writable Op.lock skip

def lockRollbackErrno (lockPresent writable : Bool) : Nat :=
  if lockPresent then 0 else rollbackErrno writable Op.lock

theorem preview_lock_matches_rollback_on_a_missing_lock (lockPresent writable : Bool) :
    lockPreviewErrno lockPresent writable false = lockRollbackErrno lockPresent writable := by
  cases lockPresent <;> cases writable <;> decide

/-- What a one-run command prints when its undo is refused.
`step` is the refusal of the undo step, and `restore` is the failure of restorePublished that replaces it. -/
inductive Refusal where
  | none
  | step
  | restore
  deriving DecidableEq, Repr

/-- Whether an undo step is refused.
`restored` says whether the tree is already back, and the other arguments say whether the parent of the tree, of the module file and of the journal accepts a new name. -/
def undoRefused (restored tree module journal : Bool) : Bool :=
  !journal || (!restored && !tree) || !module

/-- Whether restorePublished, or the journal save after it, is refused too.
A tree that is already back is swapped again, which writes a swap intent beside it. -/
def restoreRefused (restored tree journal : Bool) : Bool :=
  !journal || (restored && !tree)

def rollbackRefusal (restored tree module journal : Bool) : Refusal :=
  if undoRefused restored tree module journal then
    if restoreRefused restored tree journal then Refusal.restore else Refusal.step
  else Refusal.none

/-- `skip` leaves the restore after a refused undo unread. -/
def previewRefusal (restored tree module journal skip : Bool) : Refusal :=
  if undoRefused restored tree module journal then
    if !(skip || true) && restoreRefused restored tree journal then Refusal.restore else Refusal.step
  else Refusal.none

theorem preview_restore_refusal_matches_rollback (restored tree module journal : Bool) :
    previewRefusal restored tree module journal false = rollbackRefusal restored tree module journal := by
  simp [previewRefusal, rollbackRefusal]

theorem preview_names_the_restore_of_a_closed_run_directory (restored tree module : Bool) :
    previewRefusal restored tree module false false = Refusal.restore := by
  cases restored <;> cases tree <;> cases module <;> decide

theorem preview_names_the_restore_of_a_restored_tree :
    previewRefusal true false false true false = Refusal.restore := by
  decide
