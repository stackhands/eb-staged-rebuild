inductive Intent where
  | absent
  | unreadable
  | directory
  deriving DecidableEq, Repr

def chainIntentWith (done : Nat) (intents : List Intent) (skip skipClear : Bool) : Nat :=
  if (!skipClear && (intents.take done).any (· == Intent.directory)) ||
      (!skip && (intents.drop done).any (· != Intent.absent)) then 2 else 0

def chainIntent (pairs : Nat) (intent : Intent) (skip : Bool) : Nat :=
  chainIntentWith 0 (List.replicate pairs intent) skip false

def chainUndo (code : Nat) : Bool :=
  code == 0 || code == 2

theorem chain_preview_refusal_names_no_undo :
    chainUndo (chainIntent 2 Intent.unreadable false) = false := by
  decide
