/-
  Shared vocabulary for the theorems of formal/ToolPath.lean.
  toolSource models toolSource in tests/golden_cli.zig.
  goldenDependsOnInstall records that the golden-cli step in build.zig does not depend on the install step.
  installedAfterGolden models the installed binary after that step.
-/

def toolSource (override : Option String) (emitted : String) : String :=
  match override with
  | some bin => bin
  | none => emitted

def goldenDependsOnInstall : Bool := false

def installedAfterGolden (dependsOnInstall : Bool) (installed emitted : String) : String :=
  if dependsOnInstall then emitted else installed
