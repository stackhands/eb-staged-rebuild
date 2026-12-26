import ComparatorChallenges.Model

theorem journal_accepts_schema_two_or_four (s : Schema) (swap ledger : Bool) :
    journalAccepts s swap ledger = true → s = .two ∨ s = .four := by
  sorry

theorem ledger_journal_needs_swap (swap ledger : Bool) :
    journalAccepts .four swap ledger = (swap && ledger) := by
  sorry

theorem config_needs_absolute_path (h : Head) :
    configAccepts h = true → h = .slash := by
  sorry

theorem str_of_text_is_raw : strOf .text = .raw := by
  sorry

theorem str_matches_repr_off_text (v : Value) :
    v ≠ .text → strOf v = reprOf v := by
  sorry
