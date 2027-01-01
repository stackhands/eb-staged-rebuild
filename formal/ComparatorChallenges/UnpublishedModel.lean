/-
  Shared vocabulary for the theorems of formal/Unpublished.lean.
  unpublished and listed model unpublished and printUnpublished in zig/generations.zig.
  unpublishedPath models the path unpublished in zig/generations.zig joins onto abspath in zig/admin.zig.
  stateRecord models the mode, mtime and ctime that appendStateMeta in zig/generations.zig records, without atime.
  listShowsNewOptions models listShowsNewOptions and newListOption in zig/main.zig.
  unpublishedJournalDir and plainListJournalDir model the directories cmdList in zig/main.zig reads.
-/

def published (state : String) : Bool :=
  state == "complete" || state == "rolled_back" || state == "rolling_back"

def unpublished (state : String) : Bool :=
  state != "" && !published state

structure Gen where
  run : String
  state : String
  onDisk : Bool

def sample : List Gen :=
  [ { run := "r1", state := "failed", onDisk := true },
    { run := "r2", state := "complete", onDisk := true },
    { run := "r3", state := "built", onDisk := false } ]

def listed (gs : List Gen) : List Gen :=
  gs.filter fun g => g.onDisk && unpublished g.state

structure GenPath where
  absolute : Bool
  parts : List String
  deriving DecidableEq, Repr

def abspath (cwd root : GenPath) : GenPath :=
  if root.absolute then root
  else { absolute := true, parts := cwd.parts ++ root.parts }

def unpublishedPath (cwd root : GenPath) (run : String) : GenPath :=
  let base := abspath cwd root
  { absolute := base.absolute, parts := base.parts ++ ["generations", run] }

def workCwd : GenPath := ⟨true, ["work"]⟩

structure Meta where
  mode : Nat
  mtime : Nat
  ctime : Nat
  atime : Nat
  deriving DecidableEq, Repr

structure StateRecord where
  mode : Nat
  mtime : Nat
  ctime : Nat
  atime : Nat
  deriving DecidableEq, Repr

/- A read can update atime without moving ctime, so the record leaves atime out.
   An idempotent chmod to 0600 moves ctime and leaves mode and mtime unchanged,
   so the record keeps ctime.
-/
def stateRecord (m : Meta) : StateRecord :=
  ⟨m.mode, m.mtime, m.ctime, 0⟩

inductive ListTok where
  | list
  | stateRoot
  | statePrefix
  | stateRootValue
  | help
  | helpPrefix
  | unpublished
  | unpublishedPrefix
  | value
  deriving DecidableEq, Repr

def takesValue : ListTok → Bool
  | .stateRoot => true
  | .statePrefix => true
  | _ => false

def showsNew : ListTok → Bool
  | .help => true
  | .helpPrefix => true
  | .unpublished => true
  | .unpublishedPrefix => true
  | _ => false

def scanList : Bool → List ListTok → Bool
  | _, [] => false
  | true, _ :: rest => scanList false rest
  | false, tok :: rest =>
      if takesValue tok then scanList true rest
      else if showsNew tok then true
      else scanList false rest

def listShowsNewOptions : List ListTok → Bool
  | .list :: rest => scanList false rest
  | _ => false

inductive RootForm where
  | plain
  | symlink
  | missing
  deriving DecidableEq, Repr

inductive RootDir where
  | lex
  | followed
  | absent
  deriving DecidableEq, Repr

def givenDir : RootForm → RootDir
  | .plain => .lex
  | .symlink => .followed
  | .missing => .absent

def absoluteDir (_ : RootForm) : RootDir := .lex

def unpublishedJournalDir (f : RootForm) : RootDir := absoluteDir f

def unpublishedGenerationDir (f : RootForm) : RootDir := absoluteDir f

def plainListJournalDir (f : RootForm) : RootDir := givenDir f
