/-
  Data invariants for canonical and absolute in tests/golden_cli.zig.
-/

inductive Cell where
  | env
  | arena
  deriving DecidableEq, Repr

structure Mem where
  envBytes : String
  arenaBytes : String
  held : Cell
  original : String
  deriving DecidableEq, Repr

def heldText (m : Mem) : String :=
  match m.held with
  | .env => m.envBytes
  | .arena => m.arenaBytes

def copiesMissing : Bool := true

def copyFound : Bool := true

def start (text : String) : Mem :=
  { envBytes := text, arenaBytes := "", held := .env, original := text }

def absolute (isAbsolute : Bool) (cwd : String) (m : Mem) : Mem :=
  if isAbsolute then m
  else { m with arenaBytes := cwd ++ "/" ++ heldText m, held := .arena }

def canonical (found : Bool) (m : Mem) : Mem :=
  if (if found then copyFound else copiesMissing) then { m with arenaBytes := heldText m, held := .arena }
  else m

def put (m : Mem) : Mem :=
  match m.held with
  | .env => { m with envBytes := "freed" }
  | .arena => { m with envBytes := m.arenaBytes }

def afterPut (found : Bool) (text : String) : Mem :=
  put (canonical found (absolute true "/cwd" (start text)))

theorem missing_absolute_tool_bin_keeps_its_path :
    heldText (afterPut false "/esr-missing-absolute/tool-bin32") = "/esr-missing-absolute/tool-bin32" := by
  decide

theorem missing_absolute_golden_repo_keeps_its_path :
    heldText (afterPut false "/esr-missing-absolute/repo") = "/esr-missing-absolute/repo" := by
  decide

theorem missing_absolute_golden_double_keeps_its_path :
    heldText (afterPut false "/esr-missing-absolute/double") = "/esr-missing-absolute/double" := by
  decide

theorem missing_absolute_path_is_arena_owned :
    (canonical false (absolute true "/cwd" (start "/esr-missing-absolute/tool-bin32"))).held = .arena := by
  decide

theorem existing_absolute_path_is_arena_owned :
    (canonical true (absolute true "/cwd" (start "/repo"))).held = .arena := by
  decide
