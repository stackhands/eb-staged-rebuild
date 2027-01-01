inductive FsStore where
  | file
  | source
  deriving DecidableEq, Repr

structure FsSeed where
  store : FsStore
  bytes : List Nat
  deriving DecidableEq, Repr

def fsMove (s : FsSeed) : FsSeed :=
  ⟨.source, s.bytes⟩

def fsRaw (s : FsSeed) : List Nat :=
  match s.store with
  | .file => s.bytes
  | .source => s.bytes

def fsFramed (xs : List Nat) : List Nat :=
  xs.length :: xs

def fsEntry (seeds : List FsSeed) : List Nat :=
  (seeds.map (fun s => fsFramed (fsRaw s))).flatten

def fsReplayed (corpus : List FsSeed) : List (List Nat) :=
  corpus.map fsRaw

/-- Whether every slice of an entry fits the buffer of the same position. -/
def fsFits : List Nat → List Nat → Bool
  | [], [] => true
  | n :: ns, limit :: limits => decide (n ≤ limit) && fsFits ns limits
  | _, _ => false

inductive FsName where
  | plain
  | binary
  deriving DecidableEq, Repr

inductive FsContent where
  | text
  | binary
  deriving DecidableEq, Repr

inductive FsVerdict where
  | accepted
  | binaryName
  | binaryContent
  | notRegularFile
  deriving DecidableEq, Repr

inductive FsEntry where
  | file (name : FsName) (content : FsContent)
  | other
  deriving DecidableEq, Repr

def fsCheckFile (n : FsName) (c : FsContent) : FsVerdict :=
  match n, c with
  | .binary, _ => .binaryName
  | .plain, .binary => .binaryContent
  | .plain, .text => .accepted

def fsCheckEntry (e : FsEntry) : FsVerdict :=
  match e with
  | .file n c => fsCheckFile n c
  | .other => .notRegularFile

def fsCheckDir : List FsEntry → FsVerdict
  | [] => .accepted
  | e :: rest => if fsCheckEntry e = .accepted then fsCheckDir rest else fsCheckEntry e

def fsRunsStart (runs : Nat) (entries : List FsEntry) : List Bool :=
  true :: List.replicate (runs - 1) (decide (fsCheckDir entries = .accepted))

def fsSample : List Nat := [100, 0, 47, 98]

def fsGood : FsEntry := .file .plain .text

theorem every_run_waits_for_corpus :
    fsRunsStart 3 [fsGood, .file .plain .binary] = [false, false, false] ∧
      fsRunsStart 3 [fsGood] = [true, true, true] := by
  decide
