inductive Part where
  | down
  | up
  | here
  | link
  deriving DecidableEq, Repr

structure Req where
  nul : Bool
  absolute : Bool
  parts : List Part
  deriving DecidableEq, Repr

def walk (refuseLink : Bool) (depth : Nat) : List Part → Option Nat
  | [] => some depth
  | .down :: rest => walk refuseLink (depth + 1) rest
  | .here :: rest => walk refuseLink depth rest
  | .link :: rest => if refuseLink then none else walk refuseLink (depth + 1) rest
  | .up :: rest => if depth = 0 then none else walk refuseLink (depth - 1) rest

def gate (refuseLink : Bool) (r : Req) : Bool :=
  !r.nul && !r.absolute && (walk refuseLink 0 r.parts).isSome

def escapes (depth : Nat) : List Part → Bool
  | [] => false
  | .down :: rest => escapes (depth + 1) rest
  | .here :: rest => escapes depth rest
  | .link :: _ => true
  | .up :: rest => depth == 0 || escapes (depth - 1) rest

def leaves (r : Req) : Bool :=
  r.nul || r.absolute || escapes 0 r.parts

def hasLink (parts : List Part) : Bool :=
  parts.any (fun p => p == .link)

inductive Mode where
  | debug
  | safe
  | fast
  | small
  deriving DecidableEq, Repr

def fuzzMode : Mode := .safe

def fuzzLimit : Nat := 1000

def replay (corpus : List Nat) : List Nat := corpus ++ [0]

inductive Line where
  | lua
  | tcl
  | other
  deriving DecidableEq, Repr

inductive Syntax where
  | lua
  | tcl
  deriving DecidableEq, Repr

def rootAt : List Line → Option Syntax
  | [] => none
  | .lua :: _ => some .lua
  | .tcl :: _ => some .tcl
  | .other :: rest => match rootAt rest with
    | some .lua => some .tcl
    | r => r

def luaOnly (ls : List Line) : Bool := ls.all (fun l => l == .other)

inductive Piece where
  | old
  | new
  | marker
  | text
  deriving DecidableEq, Repr

def rewrite (fresh : Bool) (ps : List Piece) : List Piece :=
  ps.map (fun p => match p with
    | .old => .new
    | .marker => if fresh then .marker else .new
    | other => other)

inductive Schema where
  | one
  | two
  | three
  | four
  | other
  deriving DecidableEq, Repr

def journalAccepts (s : Schema) (swap ledger : Bool) : Bool :=
  match s with
  | .two => true
  | .four => swap && ledger
  | _ => false

inductive Head where
  | slash
  | letter
  | empty
  deriving DecidableEq, Repr

def configAccepts (h : Head) : Bool := h == .slash

inductive Step where
  | dir
  | file
  | link
  | up
  deriving DecidableEq, Repr

inductive Kind where
  | dir
  | file
  | link
  | failed
  deriving DecidableEq, Repr

def walkUnder : List Step → Kind
  | [] => .dir
  | .dir :: rest => walkUnder rest
  | .file :: _ => .file
  | .link :: _ => .link
  | .up :: _ => .failed

def climbs (ss : List Step) : Bool := ss.any (fun s => s == .up)

inductive Octet where
  | plain
  | space
  | escapedSpace
  deriving DecidableEq, Repr

def unescape (os : List Octet) : List Octet :=
  os.map (fun o => match o with
    | .escapedSpace => .space
    | other => other)

inductive Value where
  | text
  | number
  | none
  deriving DecidableEq, Repr

inductive Shown where
  | raw
  | quoted
  | literal
  deriving DecidableEq, Repr

def reprOf : Value → Shown
  | .text => .quoted
  | .number => .literal
  | .none => .literal

def strOf : Value → Shown
  | .text => .raw
  | v => reprOf v

inductive Cell where
  | old
  | kept
  | path
  | stop
  deriving DecidableEq, Repr

inductive Masked where
  | old
  | nul
  | path
  | stop
  deriving DecidableEq, Repr

def mask : Cell → Masked
  | .old => .old
  | .kept => .nul
  | .path => .path
  | .stop => .stop

def unmask : Masked → Cell
  | .old => .old
  | .nul => .kept
  | .path => .path
  | .stop => .stop

def maskedOpen : Option Masked → Bool
  | none => true
  | some .nul => true
  | some .stop => true
  | some _ => false

def maskedScan : List Masked → List Masked
  | [] => []
  | .old :: rest =>
    if maskedOpen rest.head? then .nul :: maskedScan rest
    else .old :: maskedScan rest
  | c :: rest => c :: maskedScan rest

def replaceModel (cs : List Cell) : List Cell :=
  (maskedScan (cs.map mask)).map unmask

def oracleOpen (seeKept : Bool) : Option Cell → Bool
  | none => true
  | some .kept => seeKept
  | some .stop => true
  | some _ => false

def oracleScan (seeKept : Bool) : List Cell → List Cell
  | [] => []
  | .old :: rest =>
    if oracleOpen seeKept rest.head? then .kept :: oracleScan seeKept rest
    else .old :: oracleScan seeKept rest
  | c :: rest => c :: oracleScan seeKept rest

def oracleModel (cs : List Cell) : List Cell := oracleScan true cs

theorem scratch_gate_stays_inside (nul absolute : Bool) (x y z : Part) :
    gate true ⟨nul, absolute, [x, y, z]⟩ = true → leaves ⟨nul, absolute, [x, y, z]⟩ = false := by
  cases nul <;> cases absolute <;> cases x <;> cases y <;> cases z <;> decide

theorem scratch_gate_refuses_link (x y z : Part) :
    hasLink [x, y, z] = true → gate true ⟨false, false, [x, y, z]⟩ = false := by
  cases x <;> cases y <;> cases z <;> decide

theorem fuzz_step_is_safe : fuzzMode = .safe := by
  decide

theorem fuzz_step_is_bounded : 0 < fuzzLimit ∧ fuzzLimit ≤ 1000000 := by
  decide

theorem corpus_then_empty_replayed : replay [1, 2] = [1, 2, 0] ∧ replay [] = [0] := by
  decide

theorem root_is_earliest_assignment (x y : Line) :
    rootAt (.other :: x :: [y]) = rootAt [x, y] := by
  cases x <;> cases y <;> decide

theorem root_absent_without_assignment (x y z : Line) :
    luaOnly [x, y, z] = true → rootAt [x, y, z] = none := by
  cases x <;> cases y <;> cases z <;> decide

theorem rewrite_keeps_marker (x y z : Piece) :
    (rewrite true [x, y, z]).count .marker = [x, y, z].count .marker := by
  cases x <;> cases y <;> cases z <;> decide

theorem rewrite_moves_old (x y z : Piece) :
    (rewrite true [x, y, z]).count .old = 0 := by
  cases x <;> cases y <;> cases z <;> decide

theorem oracle_follows_masked_boundary (w x y z : Cell) :
    oracleModel [w, x, y, z] = replaceModel [w, x, y, z] ∧
    oracleModel [.old, .kept, .kept, .old] = [.kept, .kept, .kept, .kept] := by
  cases w <;> cases x <;> cases y <;> cases z <;> decide

theorem journal_accepts_schema_two_or_four (s : Schema) (swap ledger : Bool) :
    journalAccepts s swap ledger = true → s = .two ∨ s = .four := by
  cases s <;> cases swap <;> cases ledger <;> decide

theorem ledger_journal_needs_swap (swap ledger : Bool) :
    journalAccepts .four swap ledger = (swap && ledger) := by
  cases swap <;> cases ledger <;> decide

theorem config_needs_absolute_path (h : Head) :
    configAccepts h = true → h = .slash := by
  cases h <;> decide

theorem under_refuses_climb (x y : Step) :
    walkUnder [.up, x, y] = .failed := by
  cases x <;> cases y <;> decide

theorem under_stops_at_link (x y : Step) :
    walkUnder [.link, x, y] = .link := by
  cases x <;> cases y <;> decide

theorem unescape_decodes_space (x y : Octet) :
    unescape [x, .escapedSpace, y] = unescape [x, .space, y] := by
  cases x <;> cases y <;> decide

theorem unescape_keeps_length (x y z : Octet) :
    (unescape [x, y, z]).length = 3 := by
  cases x <;> cases y <;> cases z <;> decide

theorem str_of_text_is_raw : strOf .text = .raw := by
  decide

theorem str_matches_repr_off_text (v : Value) :
    v ≠ .text → strOf v = reprOf v := by
  cases v <;> decide
