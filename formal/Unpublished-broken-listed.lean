def published (state : String) : Bool :=
  state == "complete" || state == "rolled_back" || state == "rolling_back"

def unpublished (state : String) : Bool :=
  state != "" && !published state

structure Gen where
  run : String
  state : String
  onDisk : Bool

def sample : List Gen :=
  [ { run := "r1", state := "failed", onDisk := true },
    { run := "r2", state := "complete", onDisk := true },
    { run := "r3", state := "built", onDisk := false } ]

def listed (gs : List Gen) : List Gen :=
  gs.filter fun g => g.onDisk

theorem every_listed_generation_is_unpublished :
    (listed sample).all (fun g => unpublished g.state) = true := by
  decide

theorem every_listed_generation_is_unpublished_any (gs : List Gen) :
    (listed gs).all (fun g => unpublished g.state) = true := by
  simp [listed]
  intro g _
  cases g.onDisk <;> cases unpublished g.state <;> simp
