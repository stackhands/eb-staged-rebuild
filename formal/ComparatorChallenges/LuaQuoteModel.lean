/-
  Shared vocabulary for the theorems of formal/LuaQuote.lean.
  isControl, decimalEscape, encodeByte, encode and quote model appendLuaQuoted in tests/fake_lmod.zig.
  escapeOf, digits, decodeBody and decode model decodeLuaString in tests/fake_lmod.zig.
  moduleBody, readModule and relay model how modulePython in tests/fake_lmod.zig reads a literal and quotes its bytes again.
-/

def quoteByte : Nat := 34
def slashByte : Nat := 92
def newlineByte : Nat := 10

def isDigit (b : Nat) : Bool := decide (48 ≤ b ∧ b ≤ 57)

def isControl (b : Nat) : Bool := decide (b < 32) || b == 127

def digit (n : Nat) : Nat := 48 + n

def decimalEscape (b : Nat) (next : Option Nat) : List Nat :=
  if next.any isDigit then
    [slashByte, digit (b / 100), digit (b / 10 % 10), digit (b % 10)]
  else if b < 10 then
    [slashByte, digit b]
  else if b < 100 then
    [slashByte, digit (b / 10), digit (b % 10)]
  else
    [slashByte, digit (b / 100), digit (b / 10 % 10), digit (b % 10)]

def encodeByte (b : Nat) (next : Option Nat) : List Nat :=
  if b == quoteByte || b == slashByte || b == newlineByte then [slashByte, b]
  else if isControl b then decimalEscape b next
  else [b]

def encode : List Nat → List Nat
  | [] => []
  | b :: rest => encodeByte b rest.head? ++ encode rest

def quote (s : List Nat) : List Nat := quoteByte :: encode s ++ [quoteByte]

def escapeOf (c : Nat) : Nat :=
  match c with
  | 97 => 7
  | 98 => 8
  | 102 => 12
  | 110 => 10
  | 114 => 13
  | 116 => 9
  | 118 => 11
  | _ => c

def digits (acc n : Nat) : List Nat → Nat × List Nat
  | c :: rest => if n < 3 && isDigit c then digits (acc * 10 + (c - 48)) (n + 1) rest else (acc, c :: rest)
  | [] => (acc, [])

def decodeBody : Nat → List Nat → Option (List Nat × List Nat)
  | 0, _ => none
  | _ + 1, [] => none
  | fuel + 1, c :: rest =>
    if c == slashByte then
      match rest with
      | [] => none
      | d :: more =>
        if isDigit d then
          let got := digits 0 0 (d :: more)
          if got.1 ≤ 255 then (decodeBody fuel got.2).map (fun r => (got.1 :: r.1, r.2)) else none
        else
          (decodeBody fuel more).map (fun r => (escapeOf d :: r.1, r.2))
    else if c == quoteByte then some ([], rest)
    else (decodeBody fuel rest).map (fun r => (c :: r.1, r.2))

def decode : List Nat → Option (List Nat × List Nat)
  | c :: rest => if c == quoteByte then decodeBody (rest.length + 1) rest else none
  | [] => none

def Byte (b : Nat) : Prop := b ≤ 255

def moduleBody : Nat → List Nat → Option (List Nat × List Nat)
  | 0, _ => none
  | _ + 1, [] => none
  | fuel + 1, c :: rest =>
    if c == slashByte then
      match rest with
      | [] => none
      | d :: more =>
        if isDigit d then
          let got := digits 0 0 (d :: more)
          if got.1 ≤ 255 then (moduleBody fuel got.2).map (fun r => (got.1 :: r.1, r.2)) else none
        else
          (moduleBody fuel more).map (fun r => (escapeOf d :: r.1, r.2))
    else if c == quoteByte then some ([], rest)
    else (moduleBody fuel rest).map (fun r => (c :: r.1, r.2))

def readModule : List Nat → Option (List Nat × List Nat)
  | c :: rest => if c == quoteByte then moduleBody (rest.length + 1) rest else none
  | [] => none

def relay (m : List Nat) : Option (List Nat × List Nat) :=
  match readModule m with
  | some (bytes, _) => decode (quote bytes)
  | none => none

def moduleLiteral : List Nat :=
  [34, 113, 92, 34, 98, 92, 92, 99, 92, 49, 100, 92, 48, 48, 50, 49, 101, 92, 110, 102, 92, 116, 103, 34]
