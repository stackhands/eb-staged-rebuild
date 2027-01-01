/-
  Shared vocabulary for the theorems of formal/PrepareContext.lean.
  prepareContext models preparePolicy in tests/golden_double.zig when the double is prepare-context.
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
