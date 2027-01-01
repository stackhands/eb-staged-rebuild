inductive Hold where
  | absent
  | liveMissing
  | otherMissing
  deriving DecidableEq, Repr

def recoveredLive (hold : Hold) (simulate : Bool) : String :=
  match hold with
  | .absent => "live"
  | .liveMissing => "live"
  | .otherMissing => if simulate then "hold" else "live"

theorem preview_reads_hold_as_live (h : Hold) :
    (h != Hold.absent → recoveredLive h true = "hold") ∧
    (h = Hold.absent → recoveredLive h true = "live") := by
  cases h <;> decide
