inductive Hold where
  | absent
  | liveMissing
  | otherMissing
  deriving DecidableEq, Repr

def recoveredOther (hold : Hold) (_simulate : Bool) : String :=
  match hold with
  | .absent => "other"
  | .liveMissing => "other"
  | .otherMissing => "other"

theorem preview_reads_recovered_other :
    recoveredOther Hold.otherMissing true = "live" := by
  decide
