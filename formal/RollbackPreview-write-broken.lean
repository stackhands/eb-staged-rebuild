def previewWrites (write : Bool) : Bool :=
  if write then true else true

theorem preview_writes_nothing :
    previewWrites false = false := by
  decide
