/-
  Shared vocabulary for the theorems on the in-use test holders.
  iuPick stands for the choice of builders-child in the long-path test of zig/inuse.zig.
  iuStart stands for the hold action of tests/builders_child.zig and for a host sleep that may exit.
  iuPhaseAtScan and iuScans stand for the wait for the second report before users runs in that test.
  iuKeepsEvery stands for the cases in which onTooLong in zig/inuse.zig keeps every tree.
  iuStep stands for lockScans and unlockScans around the holder and the scan of two test processes.
  iuDiesWithParent stands for dieWithParent in zig/inuse.zig.
  iuLeft stands for the lock that a living holdLongCwd, holdXdev or holdDeepCwd would keep.
-/

/-- Whether the host's sleep keeps running from a path longer than one page. -/
inductive IuHost where
  | keepsLong
  | dropsLong
  deriving DecidableEq, Repr

inductive IuProg where
  | hostSleep
  | nativeHold
  deriving DecidableEq, Repr

inductive IuPhase where
  | forked
  | execed
  | running
  | dead
  deriving DecidableEq, Repr

def iuPick : IuProg := .nativeHold

def iuSurvives (h : IuHost) : IuProg → Bool
  | .hostSleep => h == .keepsLong
  | .nativeHold => true

/-- The exec'd program either reports that it runs or exits. -/
def iuStart (h : IuHost) (p : IuProg) : IuPhase :=
  if iuSurvives h p then .running else .dead

/-- The child advances by zero, one or two steps before the parent looks. -/
inductive IuLead where
  | zero
  | one
  | two
  deriving DecidableEq, Repr

def iuWaitsForStart : Bool := true

/-- The phase after the steps the child has taken on its own. -/
def iuAhead (h : IuHost) (p : IuProg) : IuLead → IuPhase
  | .zero => .forked
  | .one => .execed
  | .two => iuStart h p

def iuPhaseAtScan (h : IuHost) (p : IuProg) (l : IuLead) : IuPhase :=
  if iuWaitsForStart then iuStart h p else iuAhead h p l

/-- The parent scans unless the report pipe closed. -/
def iuScans (q : IuPhase) : Bool := q != .dead

/-- The expected phase, written apart from iuSurvives and iuStart. -/
def iuWant : IuHost → IuProg → IuPhase
  | .dropsLong, .hostSleep => .dead
  | _, _ => .running

/-- An overlong path that another test process keeps open. -/
inductive IuHeld where
  | sameDevice
  | otherDevice
  | tooDeep
  deriving DecidableEq, Repr

def iuKeepsEvery : IuHeld → Bool
  | .sameDevice => false
  | .otherDevice => true
  | .tooDeep => true

/-- Each process asks to enter, to scan and to leave, in that order. -/
inductive IuOrder where
  | serial
  | nested
  | crossed
  | reversed
  deriving DecidableEq, Repr

/-- true is a step of the first process, false a step of the second. -/
def iuSteps : IuOrder → List Bool
  | .serial => [true, true, true, false, false, false]
  | .nested => [true, false, false, false, true, true]
  | .crossed => [true, false, true, false, true, false]
  | .reversed => [false, true, true, false, true, false]

def iuLocked : Bool := true

/-- Stage 0 waits to enter, 1 has entered, 2 has scanned and 3 has left. -/
structure IuSide where
  asked : Nat
  stage : Nat
  idleMarked : Bool
  deriving DecidableEq, Repr

structure IuWorld where
  first : IuSide
  second : IuSide
  deriving DecidableEq, Repr

def iuInside (s : IuSide) : Bool := s.stage == 1 || s.stage == 2

def iuAdvance (k : IuHeld) (s o : IuSide) : IuSide :=
  if s.stage < s.asked then
    if s.stage == 0 then
      if iuLocked && iuInside o then s else { s with stage := 1 }
    else if s.stage == 1 then
      { s with stage := 2, idleMarked := iuInside o && iuKeepsEvery k }
    else { s with stage := 3 }
  else s

/-- Runs every step that s has asked for and that o allows. -/
def iuDrain (k : IuHeld) (o : IuSide) : Nat → IuSide → IuSide
  | 0, s => s
  | n + 1, s => iuDrain k o n (iuAdvance k s o)

def iuStep (k : IuHeld) (w : IuWorld) (first : Bool) : IuWorld :=
  if first then
    let a := iuDrain k w.second 3 { w.first with asked := w.first.asked + 1 }
    ⟨a, iuDrain k a 3 w.second⟩
  else
    let b := iuDrain k w.first 3 { w.second with asked := w.second.asked + 1 }
    ⟨iuDrain k b 3 w.first, b⟩

def iuBegin : IuWorld := ⟨⟨0, 0, false⟩, ⟨0, 0, false⟩⟩

def iuRun (k : IuHeld) (o : IuOrder) : IuWorld :=
  (iuSteps o).foldl (iuStep k) iuBegin

/-- The point at which a test process that holds the lock dies. -/
inductive IuKill where
  | entered
  | scanned
  deriving DecidableEq, Repr

def iuVictim : IuKill → IuSide
  | .entered => ⟨1, 1, false⟩
  | .scanned => ⟨2, 2, false⟩

def iuDiesWithParent : Bool := true

/-- Whether the holder of a killed test process is still alive. -/
def iuOrphan (s : IuSide) : Bool := iuInside s && !iuDiesWithParent

/-- In this model the holder keeps a copy of the lock descriptor, as holdLongCwd, holdXdev and holdDeepCwd do, so a living holder keeps the lock. -/
def iuLeft (s : IuSide) : IuSide :=
  if iuOrphan s then s else { s with stage := 3 }

/-- The next test process asks for all three of its steps after the kill. -/
def iuNext (k : IuHeld) (d : IuKill) : IuSide :=
  iuDrain k (iuLeft (iuVictim d)) 3 ⟨3, 0, false⟩
