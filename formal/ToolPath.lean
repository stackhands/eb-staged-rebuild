/-
  Data invariants for toolSource in tests/golden_cli.zig
  and the golden-cli step in build.zig.
-/

import ComparatorChallenges.ToolPathModel

theorem override_is_the_tool :
    toolSource (some "zig-out/bin/eb-staged-rebuild") ".zig-cache/o/eb-staged-rebuild" =
      "zig-out/bin/eb-staged-rebuild" := by
  rfl

theorem unset_tool_is_the_emitted_binary :
    toolSource none ".zig-cache/o/eb-staged-rebuild" = ".zig-cache/o/eb-staged-rebuild" := by
  rfl

theorem empty_override_is_kept :
    toolSource (some "") ".zig-cache/o/eb-staged-rebuild" = "" := by
  rfl

theorem golden_cli_leaves_the_installed_binary :
    installedAfterGolden goldenDependsOnInstall "release" "debug" = "release" := by
  rfl

theorem install_step_writes_the_installed_binary :
    installedAfterGolden true "release" "debug" = "debug" := by
  rfl
