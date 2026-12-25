inductive Intent where
  | absent
  | unreadable
  | directory
  deriving DecidableEq, Repr

def chainIntentWith (done : Nat) (intents : List Intent) (skip skipClear : Bool) : Nat :=
  if (!skipClear && (intents.take done).any (· == Intent.directory)) ||
      (!skip && (intents.drop done).any (· != Intent.absent)) then 2 else 0

def chainIntent (pairs : Nat) (intent : Intent) (_skip : Bool) : Nat :=
  chainIntentWith 0 (List.replicate pairs intent) true false

theorem chain_preview_refuses_an_unreadable_swap_intent :
    chainIntent 2 Intent.unreadable false = 2 := by
  decide
