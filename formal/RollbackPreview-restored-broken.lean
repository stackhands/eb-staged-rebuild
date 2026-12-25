inductive Intent where
  | absent
  | unreadable
  | directory
  deriving DecidableEq, Repr

/-- The exit status of a one-run preview of a tree that is already restored.
`skipClear` leaves that pair's intent unread. -/
def restoredIntent (intent : Intent) (skipClear : Bool) : Nat :=
  if skipClear && intent == Intent.directory then 2 else 0

theorem restored_preview_refuses_a_directory_intent :
    restoredIntent Intent.directory false = 2 := by
  decide
