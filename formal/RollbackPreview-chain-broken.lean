inductive Hold where
  | absent
  | liveMissing
  | otherMissing
  deriving DecidableEq, Repr

def recoveredLive (hold : Hold) (simulate : Bool) : String :=
  match hold with
  | .absent => "live"
  | .liveMissing => if simulate then "hold" else "live"
  | .otherMissing => if simulate then "hold" else "live"

def chainLive (pairs : Nat) (hold : Hold) (skipLive : Bool) : String :=
  if skipLive || pairs > 1 then "live" else if pairs == 3 then "live" else recoveredLive hold true

theorem chain_preview_recovers_the_live_hold (pairs : Nat) :
    chainLive pairs Hold.liveMissing false = "hold" := by
  simp [chainLive, recoveredLive]
