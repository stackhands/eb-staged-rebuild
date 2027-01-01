/-
  Shared vocabulary for the capture file theorems.
  capOpen and capUsesB model openCaptureFile in zig/main.zig, which gives each capture a file of its own.
  capRead models readCapture in zig/main.zig together with the close that ends captureList.
  capWrite stands for the output that runCli writes during captureList.
  capRun interleaves the steps of two captures.
-/

inductive CapId where
  | first
  | second
  deriving DecidableEq, Repr

inductive CapOut where
  | short
  | long
  deriving DecidableEq, Repr

/-- The order in which the open, write and read steps of two captures run. -/
inductive CapOrder where
  | serial
  | reversed
  | nested
  | crossed
  | paired
  deriving DecidableEq, Repr

inductive CapStep where
  | openFile (c : CapId)
  | write (c : CapId)
  | read (c : CapId)
  deriving DecidableEq, Repr

structure CapState where
  fileA : List Nat
  fileB : List Nat
  openA : Bool
  openB : Bool
  readFirst : List Nat
  readSecond : List Nat
  deriving DecidableEq, Repr

def capStart : CapState := ⟨[], [], false, false, [], []⟩

def capBytes : CapOut → List Nat
  | .short => [7]
  | .long => [3, 9, 4]

def capOther : CapId → CapId
  | .first => .second
  | .second => .first

/-- Whether capture c uses the second file. -/
def capUsesB : CapId → Bool
  | .first => false
  | .second => true

def capContent (s : CapState) (c : CapId) : List Nat :=
  if capUsesB c then s.fileB else s.fileA

def capPut (s : CapState) (c : CapId) (xs : List Nat) : CapState :=
  if capUsesB c then { s with fileB := xs } else { s with fileA := xs }

def capIsOpen (s : CapState) (c : CapId) : Bool :=
  if capUsesB c then s.openB else s.openA

def capMark (s : CapState) (c : CapId) (isOpen : Bool) : CapState :=
  if capUsesB c then { s with openB := isOpen } else { s with openA := isOpen }

def capOpen (s : CapState) (c : CapId) : CapState :=
  capMark (capPut s c []) c true

def capWrite (s : CapState) (c : CapId) (xs : List Nat) : CapState :=
  capPut s c (capContent s c ++ xs)

def capClose (s : CapState) (c : CapId) : CapState :=
  capMark (capPut s c []) c false

def capKeep (s : CapState) (c : CapId) (xs : List Nat) : CapState :=
  match c with
  | .first => { s with readFirst := xs }
  | .second => { s with readSecond := xs }

def capRead (s : CapState) (c : CapId) : CapState :=
  capKeep (capClose s c) c (capContent s c)

def capStep (x y : CapOut) (s : CapState) : CapStep → CapState
  | .openFile c => capOpen s c
  | .write .first => capWrite s .first (capBytes x)
  | .write .second => capWrite s .second (capBytes y)
  | .read c => capRead s c

def capSteps : CapOrder → List CapStep
  | .serial => [.openFile .first, .write .first, .read .first, .openFile .second, .write .second, .read .second]
  | .reversed => [.openFile .second, .write .second, .read .second, .openFile .first, .write .first, .read .first]
  | .nested => [.openFile .first, .write .first, .openFile .second, .write .second, .read .second, .read .first]
  | .crossed => [.openFile .first, .openFile .second, .write .first, .write .second, .read .first, .read .second]
  | .paired => [.openFile .second, .openFile .first, .write .second, .write .first, .read .second, .read .first]

def capWalk (x y : CapOut) : CapState → List CapStep → CapState
  | s, [] => s
  | s, st :: rest => capWalk x y (capStep x y s st) rest

def capRun (o : CapOrder) (x y : CapOut) : CapState :=
  capWalk x y capStart (capSteps o)

/-- The sample bytes of capBytes, copied for the expected side. -/
def capWant : CapOut → List Nat
  | .short => [7]
  | .long => [3, 9, 4]
