/-
  Shared vocabulary for the theorems of formal/ReadHashed.lean.
  moduleByteLimit models module_byte_limit in zig/run.zig.
  accept, hashChunks, retain and retainAll model readHashed in zig/run.zig.
-/

def moduleByteLimit : Nat := 1073741824

structure Hasher (σ : Type) where
  update : σ → List Nat → σ

def hashChunks (h : Hasher σ) (s : σ) : List (List Nat) → σ
  | [] => s
  | c :: cs => hashChunks h (h.update s c) cs

def accept (total n limit : Nat) : Bool :=
  decide (total + n ≤ limit)

def retain (keep : Bool) (kept chunk : List Nat) : List Nat :=
  if keep then kept ++ chunk else kept

def retainAll (keep : Bool) (kept : List Nat) : List (List Nat) → List Nat
  | [] => kept
  | c :: cs => retainAll keep (retain keep kept c) cs
