inductive Disk where
  | untouched
  | written
  deriving DecidableEq, Repr

def lockDisk (dry : Bool) : Disk :=
  if dry then Disk.untouched else Disk.untouched

theorem commit_lock_writes_lock_files :
    lockDisk false = Disk.written := by
  decide
