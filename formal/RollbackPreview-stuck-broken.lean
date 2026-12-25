/-- The refusal a one-run rollback prints. -/
inductive Refusal where
  | none
  | read
  | clear
  | restoreClear
  | restoreOther
  deriving DecidableEq, Repr

/-- The refusal of `rollbackRun` when a failed step falls back to restorePublished.
`stuck` is a pair that restorePublished cannot put back. -/
def rollbackStuck (failed stuck : Bool) : Refusal :=
  if !failed then .none
  else if stuck then .restoreOther
  else .read

/-- The refusal of a one-run preview after a failed step.
`bare` keeps the first refusal and skips restorePublished. -/
def previewStuck (failed stuck bare : Bool) : Refusal :=
  if !failed then .none
  else if stuck && bare then .restoreOther
  else .read

theorem one_run_preview_reports_a_failed_restore (failed stuck : Bool) :
    previewStuck failed stuck false = rollbackStuck failed stuck := by
  cases failed <;> cases stuck <;> decide
