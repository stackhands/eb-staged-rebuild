def moduleByteLimit : Nat := 1073741824
def moduleChunk : Nat := 65536

def acceptLand (total n limit : Nat) : Bool :=
  decide (total + n < limit)

theorem chunk_that_lands_on_cap_is_accepted :
    acceptLand (moduleByteLimit - moduleChunk) moduleChunk moduleByteLimit = true := by
  decide
