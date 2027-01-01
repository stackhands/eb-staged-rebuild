/-
  Data invariants for preparePolicy in tests/golden_double.zig
  when the double is prepare-context.
  Each entry is whether linux.chmod succeeded and the mode before it.
  stagedMode 488 is mode 0750 and 493 is mode 0755.
-/

import ComparatorChallenges.PrepareContextModel

theorem failed_chmod_exits_1 :
    (prepareContext [(true, 493), (false, 493)]).exit = 1 := by
  decide

theorem successful_chmod_sets_mode_0750 :
    (prepareContext [(true, 493)]).modes = [488] := by
  decide
