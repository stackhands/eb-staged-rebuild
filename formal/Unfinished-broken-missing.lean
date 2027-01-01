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
  deriving DecidableEq, Repr

structure UFacts where
  kind : UKind
  state : UState
  rollbackOpen : Bool
  hasTarget : Bool
  canRepeat : Bool
  deriving DecidableEq, Repr

def uNext (f : UFacts) : Option UNext :=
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

def uSelect (js : List UFacts) : List UFacts :=
  (js.filter fun f => (uNext f).isSome).take 1

def uStatus (flag : Bool) (js : List UFacts) : List UFacts :=
  if flag then uSelect js else js

def uOption (name : List Char) : Bool :=
  name == ['u', 'n', 'f', 'i', 'n', 'i', 's', 'h', 'e', 'd']

def uResumeContinues : UState → Bool
  | .created | .building | .failed | .built | .publishing => true
  | _ => false

theorem selected_holds_every_unfinished (js : List UFacts) (f : UFacts) :
    f ∈ uSelect js ↔ f ∈ js ∧ (uNext f).isSome = true := by
  simp [uSelect]
