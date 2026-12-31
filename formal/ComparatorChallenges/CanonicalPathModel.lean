/-
  Shared vocabulary for the theorems of formal/CanonicalPath.lean.
  absolute and canonical model absolute and canonical in tests/golden_cli.zig.
  copiesMissing and copyFound record that canonical returns a path in the arena in both cases.
  put models storing the path again in the environment map.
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
