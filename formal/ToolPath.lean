/-
  Data invariants for toolSource in tests/golden_cli.zig
  and the golden-cli step in build.zig.
-/

def toolSource (override : Option String) (emitted : String) : String :=
  match override with
  | some bin => bin
  | none => emitted

theorem override_is_the_tool :
    toolSource (some "zig-out/bin/eb-staged-rebuild") ".zig-cache/o/eb-staged-rebuild" =
      "zig-out/bin/eb-staged-rebuild" := by
  decide

theorem unset_tool_is_the_emitted_binary :
    toolSource none ".zig-cache/o/eb-staged-rebuild" = ".zig-cache/o/eb-staged-rebuild" := by
  decide

theorem empty_override_is_kept :
    toolSource (some "") ".zig-cache/o/eb-staged-rebuild" = "" := by
  decide

def goldenDependsOnInstall : Bool := false

def installedAfterGolden (dependsOnInstall : Bool) (installed emitted : String) : String :=
  if dependsOnInstall then emitted else installed

theorem golden_cli_leaves_the_installed_binary :
    installedAfterGolden goldenDependsOnInstall "release" "debug" = "release" := by
  decide

theorem install_step_writes_the_installed_binary :
    installedAfterGolden true "release" "debug" = "debug" := by
  decide
