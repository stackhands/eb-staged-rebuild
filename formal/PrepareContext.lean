/-
  Data invariants for preparePolicy in tests/golden_double.zig
  when the double is prepare-context.
  Each entry is whether linux.chmod succeeded and the mode before it.
  stagedMode 488 is mode 0750 and 493 is mode 0755.
-/

def stagedMode : Nat := 488

structure ContextResult where
  exit : Nat
  modes : List Nat
deriving DecidableEq

def untouched (entries : List (Bool × Nat)) : List Nat :=
  entries.map (fun entry => entry.2)

def prepareContext : List (Bool × Nat) → ContextResult
  | [] => { exit := 0, modes := [] }
  | (ok, before) :: rest =>
    if ok then
      let later := prepareContext rest
      { exit := later.exit, modes := stagedMode :: later.modes }
    else
      { exit := 1, modes := before :: untouched rest }

theorem failed_chmod_exits_1 :
    (prepareContext [(true, 493), (false, 493)]).exit = 1 := by
  decide

theorem successful_chmod_sets_mode_0750 :
    (prepareContext [(true, 493)]).modes = [488] := by
  decide
