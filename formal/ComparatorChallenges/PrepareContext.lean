import ComparatorChallenges.PrepareContextModel

theorem failed_chmod_exits_1 :
    (prepareContext [(true, 493), (false, 493)]).exit = 1 := by
  decide

theorem successful_chmod_sets_mode_0750 :
    (prepareContext [(true, 493)]).modes = [488] := by
  decide
