/-
  Shared vocabulary for the theorems of formal/ModuleFile.lean.
  moduleByteLimit and moduleChunk model module_byte_limit and module_chunk in zig/verify.zig.
  accept, hashChunks and retainAll model the limit check, the hash and the scanned bytes of readModuleChunks in zig/verify.zig.
-/

def moduleByteLimit : Nat := 1073741824
def moduleChunk : Nat := 65536

def accept (total n limit : Nat) : Bool :=
  decide (total + n ≤ limit)

structure Hasher (σ : Type) where
  update : σ → List Nat → σ

def hashChunks (h : Hasher σ) (s : σ) : List (List Nat) → σ
  | [] => s
  | c :: cs => hashChunks h (h.update s c) cs

def retainAll (kept : List Nat) : List (List Nat) → List Nat
  | [] => kept
  | c :: cs => retainAll (kept ++ c) cs
