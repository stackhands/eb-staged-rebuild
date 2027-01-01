/-
  Shared vocabulary for the theorems of formal/JsonEscape.lean.
  hexDigit and hex4 model appendHex4 in tests/golden_double.zig.
  escape, seqLen, isCont, decodeSeq, badByte, encodeFrom and encodeBytes model dumpString in tests/golden_double.zig,
  which jsonString in tests/golden_cli.zig calls.
-/

def hexDigit (n : Nat) : Nat :=
  if n < 10 then 48 + n else 87 + n

def hex4 (cp : Nat) : List Nat :=
  [92, 117, hexDigit (cp / 4096 % 16), hexDigit (cp / 256 % 16), hexDigit (cp / 16 % 16), hexDigit (cp % 16)]

def escape (cp : Nat) : List Nat :=
  if cp == 34 then [92, 34]
  else if cp == 92 then [92, 92]
  else if cp == 8 then [92, 98]
  else if cp == 12 then [92, 102]
  else if cp == 10 then [92, 110]
  else if cp == 13 then [92, 114]
  else if cp == 9 then [92, 116]
  else if cp < 32 || cp == 127 then hex4 cp
  else if cp < 127 then [cp]
  else if cp ≤ 65535 then hex4 cp
  else
    let v := cp - 65536
    hex4 (55296 + v / 1024) ++ hex4 (56320 + v % 1024)

def seqLen (c : Nat) : Nat :=
  if c < 128 then 1
  else if 192 ≤ c && c ≤ 223 then 2
  else if 224 ≤ c && c ≤ 239 then 3
  else if 240 ≤ c && c ≤ 247 then 4
  else 0

def isCont (c : Nat) : Bool :=
  128 ≤ c && c ≤ 191

def decodeSeq : List Nat → Option Nat
  | [a, b] =>
    if isCont b then
      let cp := (a - 192) * 64 + (b - 128)
      if 128 ≤ cp then some cp else none
    else none
  | [a, b, c] =>
    if isCont b && isCont c then
      let cp := (a - 224) * 4096 + (b - 128) * 64 + (c - 128)
      if 2048 ≤ cp && (cp < 55296 || 57343 < cp) then some cp else none
    else none
  | [a, b, c, d] =>
    if isCont b && isCont c && isCont d then
      let cp := (a - 240) * 262144 + (b - 128) * 4096 + (c - 128) * 64 + (d - 128)
      if 65536 ≤ cp && cp ≤ 1114111 then some cp else none
    else none
  | _ => none

def badByte (c : Nat) : List Nat :=
  hex4 c

def encodeFrom : Nat → List Nat → List Nat
  | 0, _ => []
  | _ + 1, [] => []
  | fuel + 1, c :: rest =>
    if c < 128 then
      escape c ++ encodeFrom fuel rest
    else
      let n := seqLen c
      if n == 0 || rest.length + 1 < n then
        badByte c ++ encodeFrom fuel rest
      else
        match decodeSeq ((c :: rest).take n) with
        | none => badByte c ++ encodeFrom fuel rest
        | some cp => escape cp ++ encodeFrom fuel ((c :: rest).drop n)

def encodeBytes (s : List Nat) : List Nat :=
  [34] ++ encodeFrom s.length s ++ [34]
