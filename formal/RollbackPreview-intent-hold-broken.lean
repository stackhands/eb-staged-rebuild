inductive Seat where
  | named
  | hold
  deriving DecidableEq, Repr

def heldEntry (seat : Seat) : String :=
  match seat with
  | .hold => "named"
  | .named => "named"

theorem chain_preview_reads_a_recovered_hold :
    heldEntry Seat.hold = "hold" := by
  decide
