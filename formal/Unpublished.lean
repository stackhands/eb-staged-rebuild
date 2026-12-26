/-
  Data invariants for unpublished in zig/generations.zig.
  Covers unpublished and printUnpublished, the unchanged-state records, and, in zig/main.zig, listShowsNewOptions, newListOption and cmdList.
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

theorem every_listed_generation_is_unpublished :
    (listed sample).all (fun g => unpublished g.state) = true := by
  decide

theorem every_listed_generation_is_unpublished_any (gs : List Gen) :
    (listed gs).all (fun g => unpublished g.state) = true := by
  simp [listed]
  intro g _
  cases g.onDisk <;> cases unpublished g.state <;> simp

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

theorem a_relative_state_root_lists_an_absolute_path :
    unpublishedPath workCwd ⟨false, ["state"]⟩ "r10" = ⟨true, ["work", "state", "generations", "r10"]⟩ ∧
      unpublishedPath workCwd ⟨true, ["state"]⟩ "r10" = ⟨true, ["state", "generations", "r10"]⟩ := by
  decide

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

theorem an_atime_change_leaves_the_state_record :
    stateRecord ⟨420, 10, 20, 30⟩ = stateRecord ⟨420, 10, 20, 31⟩ := by
  decide

theorem a_ctime_change_moves_the_state_record :
    stateRecord ⟨420, 10, 20, 30⟩ != stateRecord ⟨420, 10, 21, 30⟩ := by
  decide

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

theorem a_state_root_prefix_takes_the_next_token :
    listShowsNewOptions [.list, .statePrefix, .help] = false ∧
      listShowsNewOptions [.list, .statePrefix, .unpublished] = false ∧
      listShowsNewOptions [.list, .stateRoot, .help] = false ∧
      listShowsNewOptions [.list, .stateRootValue, .help] = true ∧
      listShowsNewOptions [.list, .statePrefix, .value, .help] = true := by
  decide

theorem an_option_prefix_shows_the_new_options :
    listShowsNewOptions [.list, .helpPrefix] = true ∧
      listShowsNewOptions [.list, .stateRootValue, .unpublishedPrefix] = true ∧
      listShowsNewOptions [.list, .stateRoot, .value, .unpublishedPrefix] = true ∧
      listShowsNewOptions [.list, .statePrefix, .helpPrefix] = false ∧
      listShowsNewOptions [.list, .stateRoot, .unpublishedPrefix] = false := by
  decide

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

theorem unpublished_journals_come_from_the_absolute_state_root :
    unpublishedJournalDir .plain = unpublishedGenerationDir .plain ∧
      unpublishedJournalDir .symlink = .lex ∧
      unpublishedJournalDir .missing = .lex ∧
      unpublishedJournalDir .symlink = unpublishedGenerationDir .symlink ∧
      unpublishedJournalDir .missing = unpublishedGenerationDir .missing ∧
      plainListJournalDir .symlink = .followed ∧
      plainListJournalDir .missing = .absent := by
  decide
