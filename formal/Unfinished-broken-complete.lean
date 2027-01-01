inductive UKind where
  | rebuild
  | retire
  | forward
  deriving DecidableEq, Repr

inductive UState where
  | created
  | building
  | failed
  | built
  | publishing
  | complete
  | rollingBack
  | rolledBack
  | retiring
  | retired
  | unknown
  deriving DecidableEq, Repr

inductive UNext where
  | resume
  | rollback
  | rollbackTo
  | retireAgain
  | forwardAgain
  | intervene
  deriving DecidableEq, Repr

structure UFacts where
  kind : UKind
  state : UState
  rollbackOpen : Bool
  hasTarget : Bool
  canRepeat : Bool
  landed : Bool
  held : Bool
  deriving DecidableEq, Repr

def uTable (f : UFacts) : Option UNext :=
  match f.kind, f.state with
  | .rebuild, .created | .rebuild, .building | .rebuild, .failed
  | .rebuild, .built | .rebuild, .publishing => some .resume
  | .rebuild, .rollingBack => some (if f.hasTarget then .rollbackTo else .rollback)
  | .rebuild, .complete => if f.rollbackOpen then some .rollback else none
  | .retire, .retiring => some (if f.canRepeat then .retireAgain else .rollback)
  | .forward, .created => some (if f.canRepeat then .forwardAgain else .rollback)
  | .forward, .publishing =>
      some (if f.canRepeat && !f.rollbackOpen then .forwardAgain else .rollback)
  | .forward, .complete => if f.rollbackOpen then some .rollback else none
  | _, _ => none

def uLanded (f : UFacts) : Bool :=
  match f.kind with
  | .rebuild => f.landed
  | _ => false

def uHeld (f : UFacts) : Bool :=
  match f.kind, f.state with
  | .rebuild, .created | .rebuild, .building | .rebuild, .failed
  | .rebuild, .built | .rebuild, .publishing => f.held
  | _, _ => false

def uNext (f : UFacts) : Option UNext :=
  if uLanded f then some .intervene
  else if uHeld f then some .intervene
  else uTable f

def uRollsBack (f : UFacts) : Bool :=
  match f.kind, f.state with
  | .rebuild, .rollingBack => true
  | _, _ => false

def uShares (f : UFacts) : Bool :=
  match f.kind, f.state with
  | .rebuild, .rollingBack => f.hasTarget && f.landed
  | _, _ => false

def uCovers (f : UFacts) : Bool :=
  f.kind = .rebuild && f.state = .complete && f.landed && f.canRepeat

def uAmong (js : List UFacts) (f : UFacts) : Option UNext :=
  if js.any uShares && f.hasTarget && uRollsBack f then some .intervene else uNext f

def uSelect (js : List UFacts) : List UFacts :=
  js.filter fun f => (uNext f).isSome

def uStatus (flag : Bool) (js : List UFacts) : List UFacts :=
  if flag then uSelect js else js

def uOption (name : List Char) : Bool :=
  name == ['u', 'n', 'f', 'i', 'n', 'i', 's', 'h', 'e', 'd']

def uResumeContinues : UState → Bool
  | .created | .building | .failed | .built | .publishing => true
  | _ => false

def uNeeds (k : UKind) (s : UState) (o l : Bool) : Bool :=
  match k, s with
  | .rebuild, .created | .rebuild, .building | .rebuild, .failed
  | .rebuild, .built | .rebuild, .publishing | .rebuild, .rollingBack => true
  | .rebuild, .complete => o || l
  | .rebuild, _ => l
  | .retire, .retiring => true
  | .forward, .created | .forward, .publishing => true
  | .forward, .complete => o
  | _, _ => false

theorem complete_landed_stop_names_intervention (o h o' r' h' : Bool) :
    uAmong [⟨.rebuild, .complete, o, false, true, true, h⟩]
        ⟨.rebuild, .rollingBack, o', true, r', false, h'⟩ = some .intervene ∧
      uAmong [⟨.rebuild, .complete, o, false, false, true, h⟩]
        ⟨.rebuild, .rollingBack, o', true, r', false, h'⟩ = some .rollbackTo := by
  simp [uAmong, uShares, uCovers, uRollsBack, uNext, uLanded, uHeld, uTable]
