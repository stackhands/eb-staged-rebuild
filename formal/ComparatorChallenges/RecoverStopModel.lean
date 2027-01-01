/-
  Shared vocabulary for the recovery stop theorems.
  rsRecover models recoverEntries in zig/swap.zig and recoverInterrupted in zig-common's src/swap.zig.
  rsPreview models previewRecover, PreviewDisk.recover and previewHoldRename in zig/swap.zig.
  rsRetry models the landed retry of swapDirectories in zig-common's src/swap.zig.
  rsRecord models persistLandedStop in recoverPair and swapPair in zig/run.zig.
  rsAgain models stopIfLanded in zig/run.zig.
  rsUndo models whether publish and rollbackRun in zig/run.zig try to restore after a failure inside their steps.
  rsExit models outcome in zig/admin.zig.
  In rsSample the old tree is 17 and the new tree is 42.
-/

inductive RsPair where
  | plain
  | linked
  deriving DecidableEq, Repr

inductive RsShape where
  | aside
  | swapped
  deriving DecidableEq, Repr

inductive RsFault where
  | none
  | first
  | second
  deriving DecidableEq, Repr

inductive RsOutcome where
  | ok
  | failed
  | intervene
  deriving DecidableEq, Repr

/-- The tree at each name, where 0 is a missing name. -/
structure RsNames where
  live : Nat
  other : Nat
  hold : Nat
  deriving DecidableEq, Repr

structure RsResult where
  outcome : RsOutcome
  landed : Bool
  names : RsNames
  deriving DecidableEq, Repr

def rsStart (s : RsShape) (old new : Nat) : RsNames :=
  if s = .aside then ⟨0, new, old⟩ else ⟨new, 0, old⟩

/-- The outcome of a refused rename. `moved` says an earlier rename of this recovery landed. -/
def rsRefused (p : RsPair) (moved : Bool) : RsOutcome :=
  if p = .plain || moved then .intervene else .failed

def rsLanded (p : RsPair) : Bool :=
  if p = .plain then true else false

def rsStop (p : RsPair) (moved : Bool) (n : RsNames) : RsResult :=
  ⟨rsRefused p moved, rsLanded p, n⟩

def rsRecover (p : RsPair) (s : RsShape) (f : RsFault) (n : RsNames) : RsResult :=
  if f = .first then rsStop p false n
  else if s = .aside then ⟨.ok, false, ⟨n.hold, n.other, 0⟩⟩
  else if f = .second then rsStop p true ⟨0, n.live, n.hold⟩
  else ⟨.ok, false, ⟨n.hold, n.live, 0⟩⟩

def rsPreviewRefused (p : RsPair) : RsOutcome :=
  if p = .plain then .intervene else .failed

def rsPreview (p : RsPair) (closed : Bool) (n : RsNames) : RsResult :=
  if closed then ⟨rsPreviewRefused p, false, n⟩ else ⟨.ok, false, n⟩

def rsRetry (flushed : Bool) (n : RsNames) : RsResult :=
  if flushed then ⟨.ok, false, n⟩ else ⟨.intervene, true, n⟩

def rsRecord (r : RsResult) : Bool :=
  if r.outcome = .intervene then r.landed else false

def rsAgain (recorded : Bool) (p : RsPair) (s : RsShape) (n : RsNames) : RsResult :=
  if recorded then ⟨.intervene, true, n⟩ else rsRecover p s .none n

def rsUndo (r : RsResult) : Bool :=
  if r.outcome = .ok then false else !rsRecord r

def rsExit (o : RsOutcome) : Nat :=
  if o = .ok then 0 else 2

def rsSample : List RsNames :=
  [(rsRecover .plain .aside .first (rsStart .aside 17 42)).names,
   (rsRecover .plain .swapped .second (rsStart .swapped 17 42)).names,
   (rsRecover .plain .swapped .none (rsStart .swapped 17 42)).names]
