import ComparatorChallenges.Model

theorem fuzz_step_is_safe : fuzzMode = .safe := by
  sorry

theorem fuzz_step_is_bounded : 0 < fuzzLimit ∧ fuzzLimit ≤ 1000000 := by
  sorry

theorem corpus_then_empty_replayed : replay [1, 2] = [1, 2, 0] ∧ replay [] = [0] := by
  sorry
