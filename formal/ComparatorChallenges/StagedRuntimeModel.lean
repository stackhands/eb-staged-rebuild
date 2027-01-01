/-
  Shared vocabulary for the theorems of formal/StagedRuntime.lean.
  lmodDialect models the word python that Stage.load in zig/verify.zig passes to LMOD_CMD.
  launch records that the builders child, the inuse holder and the Lmod double of tests/fake_lmod.zig are Zig programs.
  pathLength and holderReady model the path that descendLong in zig/inuse.zig makes.
  apply, namesStaged and loadAccepted model how Stage.load reads _LMFILES_ and accepts a load.
-/

inductive Dialect where
  | python
  | bash
  deriving DecidableEq, Repr

def lmodDialect : Dialect := .python

inductive Child where
  | builders
  | inuse
  | lmod
  deriving DecidableEq, Repr

inductive Program where
  | zig
  | python
  deriving DecidableEq, Repr

def launch : Child → Program
  | .builders => .zig
  | .inuse => .zig
  | .lmod => .zig

def startsInterpreter (c : Child) : Bool :=
  launch c == .python

/-- Each descended directory is a 180-byte name plus the slash before it. -/
def nameLen : Nat := 180

def holdSteps : Nat := 25

/-- readlink of the working directory uses path_max. -/
def pathMax : Nat := 4096

def pathLength (steps : Nat) : Nat :=
  steps * nameLen + steps

/-- Ready only once the names no longer fit in one page. The root is not counted. -/
def holderReady (steps : Nat) : Bool :=
  decide (pathLength steps ≥ pathMax)

inductive Stmt where
  | set (name value : Nat)
  | del (name : Nat)
  | bash (name value : Nat)
  | other
  deriving DecidableEq, Repr

/-- 1 stands for _LMFILES_. 2 is the staged module file. 3 is another file. -/
def lmfiles : Nat := 1
def staged : Nat := 2
def otherFile : Nat := 3

/-- Last os.environ write of _LMFILES_ wins. Bash lines and other text are skipped. -/
def apply (cur : Option Nat) : List Stmt → Option Nat
  | [] => cur
  | .set n v :: rest => apply (if n = lmfiles then some v else cur) rest
  | .del n :: rest => apply (if n = lmfiles then none else cur) rest
  | .bash _ _ :: rest => apply cur rest
  | .other :: rest => apply cur rest

def namesStaged (text : List Stmt) : Bool :=
  match apply none text with
  | some v => v == staged
  | none => false

def loadAccepted (exitOk : Bool) (text : List Stmt) : Bool :=
  exitOk && namesStaged text
