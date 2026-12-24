/-
  Data invariants for Stage.load in zig/verify.zig, descendLong in zig/inuse.zig,
  the builders child, and serve in tests/fake_lmod.zig.
  lmodDialect is the word Stage.load passes to LMOD_CMD.
  launch is the program of each of those three children.
  holderReady is true once descendLong's names pass path_max.
  loadAccepted requires exit 0 and _LMFILES_ equal to the staged module file.
-/

inductive Dialect where
  | python
  | bash
  deriving DecidableEq, Repr

def lmodDialect : Dialect := .python

theorem verify_asks_lmod_in_python :
    lmodDialect = .python := by
  decide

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

theorem builders_child_is_native :
    startsInterpreter .builders = false := by
  decide

theorem inuse_holder_is_native :
    startsInterpreter .inuse = false := by
  decide

theorem lmod_double_is_native :
    startsInterpreter .lmod = false := by
  decide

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

theorem ready_after_long_path :
    holderReady holdSteps = true := by
  decide

theorem no_ready_before_long_path :
    holderReady 0 = false := by
  decide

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

theorem staged_load_is_accepted :
    loadAccepted true [.set lmfiles staged] = true := by
  decide

theorem failed_load_is_refused :
    loadAccepted false [.set lmfiles staged] = false := by
  decide

theorem other_module_file_is_refused :
    loadAccepted true [.set lmfiles otherFile] = false := by
  decide

theorem bash_line_does_not_name_the_staged_file :
    loadAccepted true [.bash lmfiles staged] = false := by
  decide

theorem deletion_drops_the_staged_file :
    loadAccepted true [.set lmfiles staged, .del lmfiles] = false := by
  decide
