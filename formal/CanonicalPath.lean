/-
  Data invariants for canonical and absolute in tests/golden_cli.zig.
-/

import ComparatorChallenges.CanonicalPathModel

theorem missing_absolute_tool_bin_keeps_its_path :
    heldText (afterPut false "/esr-missing-absolute/tool-bin32") = "/esr-missing-absolute/tool-bin32" := by
  rfl

theorem missing_absolute_golden_repo_keeps_its_path :
    heldText (afterPut false "/esr-missing-absolute/repo") = "/esr-missing-absolute/repo" := by
  decide

theorem missing_absolute_golden_double_keeps_its_path :
    heldText (afterPut false "/esr-missing-absolute/double") = "/esr-missing-absolute/double" := by
  rfl

theorem missing_absolute_path_is_arena_owned :
    (canonical false (absolute true "/cwd" (start "/esr-missing-absolute/tool-bin32"))).held = .arena := by
  decide

theorem existing_absolute_path_is_arena_owned :
    (canonical true (absolute true "/cwd" (start "/repo"))).held = .arena := by
  decide
