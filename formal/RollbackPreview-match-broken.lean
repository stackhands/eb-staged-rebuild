inductive Intent where
  | absent
  | unreadable
  | directory
  deriving DecidableEq, Repr

/-- The exit status of `rollbackTo` over a chain whose retired paths carry `intents`.
The first `done` pairs already hold their own trees, so their intents are cleared,
and only a directory stops that. Every later pair's intent is read before its swap. -/
def rollbackIntent (done : Nat) (intents : List Intent) : Nat :=
  if (intents.take done).any (· == Intent.directory) ||
      (intents.drop done).any (· != Intent.absent) then 2 else 0

/-- The exit status of a chain preview over the same pairs.
`skip` leaves the intents of the pairs it would swap unread.
`skipClear` leaves the intents of the done pairs unread. -/
def chainIntentWith (done : Nat) (intents : List Intent) (skip skipClear : Bool) : Nat :=
  if (!skipClear && (intents.take done).any (· == Intent.directory)) ||
      (!skip && (intents.drop done).any (· == Intent.directory)) then 2 else 0

theorem chain_preview_matches_rollback_on_swap_intents (done : Nat) (intents : List Intent) :
    chainIntentWith done intents false false = rollbackIntent done intents := by
  simp [chainIntentWith, rollbackIntent]
