def moduleByteLimit : Nat := 1073741824
def moduleChunk : Nat := 65536

def acceptPass (total n limit : Nat) : Bool :=
  decide (total + n ≤ limit + moduleChunk)

theorem chunk_that_passes_cap_is_refused :
    acceptPass (moduleByteLimit - moduleChunk + 1) moduleChunk moduleByteLimit = false := by
  decide
