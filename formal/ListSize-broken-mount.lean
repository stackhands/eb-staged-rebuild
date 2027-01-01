inductive SizeKind where
  | reg
  | dir
  | link
  | other
  deriving DecidableEq, Repr

structure SizeEntry where
  kind : SizeKind
  dev : Nat
  ino : Nat
  size : Nat
  sameMount : Bool
  mountRoot : Bool
  deriving DecidableEq, Repr

def sizeCounts (e : SizeEntry) : Bool :=
  e.kind == .reg

def sizeSeen (seen : List (Nat × Nat)) (e : SizeEntry) : Bool :=
  seen.any fun k => k == (e.dev, e.ino)

def sizeLedger : List (Nat × Nat) → List SizeEntry → Nat
  | _, [] => 0
  | seen, e :: rest =>
    if sizeCounts e && !sizeSeen seen e then
      e.size + sizeLedger ((e.dev, e.ino) :: seen) rest
    else
      sizeLedger seen rest

def sizeBytes (es : List SizeEntry) : Nat :=
  sizeLedger [] es

def sizeTotal : List Nat → Nat
  | [] => 0
  | x :: xs => x + sizeTotal xs

def sizeLine (withSize : Bool) (line : String) (bytes : Nat) : String :=
  if withSize then line ++ "  " ++ toString bytes ++ " bytes" else line

def sizeOption (name : List Char) : Bool :=
  name.length ≥ 2 && name.isPrefixOf ['s', 'i', 'z', 'e']

theorem other_mount_adds_nothing (e : SizeEntry) (es : List SizeEntry) :
    sizeBytes ({ e with sameMount := false } :: es) = sizeBytes es ∧
      sizeBytes ({ e with mountRoot := true } :: es) = sizeBytes es := by
  simp [sizeBytes, sizeLedger, sizeCounts]
