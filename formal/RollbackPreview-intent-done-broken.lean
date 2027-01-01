inductive Intent where
  | absent
  | unreadable
  | directory
  deriving DecidableEq, Repr

def chainIntentWith (done : Nat) (intents : List Intent) (skip skipClear : Bool) : Nat :=
  if (!skipClear && (intents.take done).any (· == Intent.directory)) ||
      (!skip && (intents.drop done).any (· != Intent.absent)) then 2 else 0

def chainDone (intent : Intent) (_readDone : Bool) : Nat :=
  chainIntentWith 0 [intent, Intent.absent] false false

theorem chain_preview_clears_an_unreadable_done_intent :
    chainDone Intent.unreadable false = 0 := by
  decide
