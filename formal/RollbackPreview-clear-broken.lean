inductive Intent where
  | absent
  | unreadable
  | directory
  deriving DecidableEq, Repr

def chainIntentWith (done : Nat) (intents : List Intent) (skip _skipClear : Bool) : Nat :=
  if !skip && (intents.drop done).any (· != Intent.absent) then 2 else 0

theorem chain_preview_refuses_an_intent_it_cannot_clear :
    chainIntentWith 1 [Intent.directory, Intent.absent, Intent.absent] false false = 2 := by
  decide
