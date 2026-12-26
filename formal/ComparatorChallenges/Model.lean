/-
  Shared vocabulary for the fuzz input theorems.
  gate and leaves model staysInside in zig/fuzz_scratch.zig.
  fuzzMode, fuzzLimit and replay model the fuzz step in build.zig.
  rootAt models parseRoot in zig/modulefile.zig.
  rewrite models replacePath in zig/modulefile.zig.
  replaceModel and oracleModel model the boundary after an old root in replacePath and expectedReplace.
  journalAccepts models loadJournalFd in zig/main.zig.
  configAccepts models loadConfig in zig/publish.zig.
  walkUnder models classifyUnder in zig/pathwalk.zig.
  unescape models unescape in zig/inuse.zig.
  strOf models str in zig/pyfmt.zig.
-/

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
  | .other :: rest => rootAt rest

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
