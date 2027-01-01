/-
  Shared vocabulary for the theorems of formal/ClosedParent.lean.
  rollbackErrno and previewErrno model the errno of a rollback and of its preview.
  rollbackRefusal and previewRefusal model the refusal of a one-run rollback and of its preview.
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

/-- The exit status of a preview or a rollback. -/
def exitOf (errno : Nat) : Nat :=
  if errno == 0 then 0 else 2

def rollbackExit (writable : Bool) (op : Op) : Nat :=
  exitOf (rollbackErrno writable op)

def previewExit (writable : Bool) (op : Op) (skip : Bool) : Nat :=
  exitOf (previewErrno writable op skip)

/-- Whether the lock file is present after the preview.
`lockPresent` is whether the lock file was already there. -/
def lockLeft (lockPresent writable : Bool) (create : Bool) : Bool :=
  if lockPresent then true else if create && writable then true else false

/-- The errno of the lock preview when the lock file is absent. -/
def lockPreviewErrno (lockPresent writable skip : Bool) : Nat :=
  if lockPresent then 0 else previewErrno writable Op.lock skip

def lockRollbackErrno (lockPresent writable : Bool) : Nat :=
  if lockPresent then 0 else rollbackErrno writable Op.lock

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
    if !skip && restoreRefused restored tree journal then Refusal.restore else Refusal.step
  else Refusal.none
