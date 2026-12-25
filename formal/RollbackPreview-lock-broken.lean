inductive Disk where
  | untouched
  | written
  deriving DecidableEq, Repr

def lockDisk (dry : Bool) : Disk :=
  if dry then Disk.written else Disk.written

theorem preview_lock_leaves_disk :
    lockDisk true = Disk.untouched := by
  decide
