/-
  Shared vocabulary for the list --size theorems.
  sizeCounts models counts in zig/listsize.zig.
  The sameMount and mountRoot clause is the one enters uses for a directory.
  sizeLedger and sizeBytes model Ledger.take in zig/listsize.zig.
  sizeTotal models listedTotal in zig/listsize.zig.
  sizeLine models appendSized in zig/listsize.zig.
  sizeOption models sizeOption in zig/main.zig.
  walkLeft and walksLeft model the arena that treeBytes frees before it returns.
-/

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
  e.kind == .reg && e.sameMount && !e.mountRoot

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

def walkLeft (_held _entries : Nat) : Nat := 0

def walksLeft : Nat → List Nat → Nat
  | held, [] => held
  | held, n :: rest => walksLeft (walkLeft held n) rest
