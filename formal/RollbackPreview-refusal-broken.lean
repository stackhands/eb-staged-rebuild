/-- The refusal a one-run rollback prints. -/
inductive Refusal where
  | none
  | read
  | clear
  | restoreClear
  | restoreOther
  deriving DecidableEq, Repr

/-- The swap intent beside one retired path of a chain.
`absent` is no intent, or one that matches the trees. -/
inductive Intent where
  | absent
  | unreadable
  | directory
  deriving DecidableEq, Repr

/-- The refusal of `rollbackRun` when the pair's retired path carries `intent`.
A tree that is not yet restored reads the intent before its swap.
A failed step falls back to restorePublished, which clears the same intent,
so a directory there ends with restorePublished's refusal. -/
def rollbackRefusal (restored : Bool) (intent : Intent) : Refusal :=
  if intent == Intent.directory then .restoreClear
  else if !restored && intent == Intent.unreadable then .read
  else .none

/-- The refusal of a one-run preview of the same pair.
`bare` keeps the first refusal and skips restorePublished. -/
def previewRefusal (restored : Bool) (intent : Intent) (bare : Bool) : Refusal :=
  if intent == Intent.directory then (if bare then .restoreClear else .clear)
  else if !restored && intent == Intent.unreadable then .read
  else .none

theorem one_run_preview_matches_rollback_refusal (restored : Bool) (intent : Intent) :
    previewRefusal restored intent false = rollbackRefusal restored intent := by
  cases restored <;> cases intent <;> decide
