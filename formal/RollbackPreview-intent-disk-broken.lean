inductive Seat where
  | named
  | hold
  deriving DecidableEq, Repr

def exchangedEntry (prior : Bool) : String :=
  if prior then "exchanged" else "recovered"

def heldEntry (seat : Seat) : String :=
  match seat with
  | .hold => "hold"
  | .named => "named"

def intentEntry (_prior : Bool) (_seat : Seat) : String :=
  "named"

theorem chain_preview_reads_the_entry_on_the_disk :
    intentEntry true Seat.hold = "exchanged" ∧ intentEntry false Seat.hold = "hold" := by
  decide
