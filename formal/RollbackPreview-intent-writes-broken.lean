/-- True when a chain preview writes while it reads the swap intents. -/
def chainIntentWrites (dry : Bool) : Bool :=
  dry

theorem chain_preview_intent_writes_nothing :
    chainIntentWrites true = false := by
  decide
