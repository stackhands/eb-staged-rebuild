/-
  Data invariants for dumpString and appendHex4 in tests/golden_double.zig
  and for jsonString in tests/golden_cli.zig, which calls dumpString.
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

theorem quote_and_backslash_are_escaped :
    escape 34 = [92, 34] ∧ escape 92 = [92, 92] := by
  decide

theorem short_controls_use_their_letters :
    escape 8 = [92, 98] ∧ escape 12 = [92, 102] ∧ escape 10 = [92, 110] ∧
      escape 13 = [92, 114] ∧ escape 9 = [92, 116] := by
  decide

theorem other_controls_use_hex :
    escape 1 = [92, 117, 48, 48, 48, 49] ∧ escape 127 = [92, 117, 48, 48, 55, 102] := by
  decide

theorem printable_ascii_stays :
    escape 65 = [65] ∧ escape 47 = [47] := by
  decide

theorem non_ascii_uses_hex :
    escape 233 = [92, 117, 48, 48, 101, 57] := by
  decide

theorem above_ffff_is_a_surrogate_pair :
    escape 128512 = [92, 117, 100, 56, 51, 100, 92, 117, 100, 101, 48, 48] := by
  decide

theorem hex_digits_are_lowercase :
    escape 11 = [92, 117, 48, 48, 48, 98] ∧ escape 31 = [92, 117, 48, 48, 49, 102] := by
  decide

theorem invalid_bytes_use_hex :
    encodeBytes [255] = [34, 92, 117, 48, 48, 102, 102, 34] ∧
      encodeBytes [224] = [34, 92, 117, 48, 48, 101, 48, 34] ∧
      encodeBytes [237, 160, 128] =
        [34, 92, 117, 48, 48, 101, 100, 92, 117, 48, 48, 97, 48, 92, 117, 48, 48, 56, 48, 34] := by
  decide

theorem bytes_follow_escape :
    encodeBytes [195, 169] = [34] ++ escape 233 ++ [34] ∧
      encodeBytes [240, 159, 152, 128] = [34] ++ escape 128512 ++ [34] ∧
      encodeBytes [11, 8, 12, 127] = [34] ++ escape 11 ++ escape 8 ++ escape 12 ++ escape 127 ++ [34] := by
  decide
