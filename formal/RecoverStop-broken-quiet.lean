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
  if closed then ⟨rsPreviewRefused p, true, n⟩ else ⟨.ok, false, n⟩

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

theorem preview_records_and_moves_nothing (p : RsPair) (s : RsShape) (closed : Bool) :
    rsRecord (rsPreview p closed (rsStart s 17 42)) = false ∧
      (rsPreview p closed (rsStart s 17 42)).names = rsStart s 17 42 := by
  cases p <;> cases s <;> cases closed <;> decide
