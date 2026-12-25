---- MODULE JsonEscape ----
\* Models dumpString and appendHex4 in tests/golden_double.zig
\* and jsonString in tests/golden_cli.zig, which calls dumpString.
EXTENDS Naturals, Sequences

CONSTANTS RawTab, RawDelete, RawLatin, OneEscape, LoseOut, DecimalHex, RawByte, SplitBytes

Points == {1, 8, 9, 10, 11, 12, 13, 31, 32, 34, 47, 65, 92, 126, 127, 233, 65535, 65536, 128512}

Inputs == {
    <<255>>,
    <<224>>,
    <<237, 160, 128>>,
    <<195, 169>>,
    <<240, 159, 152, 128>>,
    <<11, 8, 12, 127>>
}

HexDigit(n) == IF n < 10 THEN 48 + n ELSE 87 + n

Hex4(cp) ==
    IF DecimalHex
    THEN <<92, 117, 48 + ((cp \div 1000) % 10), 48 + ((cp \div 100) % 10), 48 + ((cp \div 10) % 10), 48 + (cp % 10)>>
    ELSE <<92, 117, HexDigit((cp \div 4096) % 16), HexDigit((cp \div 256) % 16), HexDigit((cp \div 16) % 16), HexDigit(cp % 16)>>

Escape(cp) ==
    CASE cp = 34 -> <<92, 34>>
      [] cp = 92 -> <<92, 92>>
      [] cp = 8 -> <<92, 98>>
      [] cp = 12 -> <<92, 102>>
      [] cp = 10 -> <<92, 110>>
      [] cp = 13 -> <<92, 114>>
      [] cp = 9 -> IF RawTab THEN <<9>> ELSE <<92, 116>>
      [] cp < 32 -> Hex4(cp)
      [] cp = 127 -> IF RawDelete THEN <<127>> ELSE Hex4(cp)
      [] cp < 127 -> <<cp>>
      [] cp <= 65535 -> IF RawLatin THEN <<cp>> ELSE Hex4(cp)
      [] OTHER -> IF OneEscape THEN Hex4(cp)
                  ELSE Hex4(55296 + ((cp - 65536) \div 1024)) \o Hex4(56320 + ((cp - 65536) % 1024))

SeqLen(c) ==
    CASE c < 128 -> 1
      [] 192 <= c /\ c <= 223 -> 2
      [] 224 <= c /\ c <= 239 -> 3
      [] 240 <= c /\ c <= 247 -> 4
      [] OTHER -> 0

IsCont(c) == 128 <= c /\ c <= 191

Decode(s, i, n) ==
    CASE n = 2 ->
           IF IsCont(s[i + 1])
           THEN LET cp == (s[i] - 192) * 64 + (s[i + 1] - 128)
                IN [ok |-> cp >= 128, cp |-> cp]
           ELSE [ok |-> FALSE, cp |-> 0]
      [] n = 3 ->
           IF IsCont(s[i + 1]) /\ IsCont(s[i + 2])
           THEN LET cp == (s[i] - 224) * 4096 + (s[i + 1] - 128) * 64 + (s[i + 2] - 128)
                IN [ok |-> cp >= 2048 /\ (cp < 55296 \/ 57343 < cp), cp |-> cp]
           ELSE [ok |-> FALSE, cp |-> 0]
      [] OTHER ->
           IF IsCont(s[i + 1]) /\ IsCont(s[i + 2]) /\ IsCont(s[i + 3])
           THEN LET cp == (s[i] - 240) * 262144 + (s[i + 1] - 128) * 4096 + (s[i + 2] - 128) * 64 + (s[i + 3] - 128)
                IN [ok |-> 65536 <= cp /\ cp <= 1114111, cp |-> cp]
           ELSE [ok |-> FALSE, cp |-> 0]

BadByte(c) == IF RawByte THEN <<c>> ELSE Hex4(c)

RECURSIVE EncodeFrom(_, _)
EncodeFrom(s, i) ==
    IF i > Len(s) THEN <<>>
    ELSE
        LET c == s[i]
            n == SeqLen(c)
        IN IF c < 128 THEN Escape(c) \o EncodeFrom(s, i + 1)
           ELSE IF n = 0 \/ i + n - 1 > Len(s) THEN BadByte(c) \o EncodeFrom(s, i + 1)
           ELSE LET d == Decode(s, i, n)
                IN IF ~d.ok THEN BadByte(c) \o EncodeFrom(s, i + 1)
                   ELSE IF SplitBytes THEN Escape(c) \o EncodeFrom(s, i + 1)
                   ELSE Escape(d.cp) \o EncodeFrom(s, i + n)

EncodeBytes(s) == <<34>> \o EncodeFrom(s, 1) \o <<34>>

VARIABLES point, out, done, input, written

vars == <<point, out, done, input, written>>

Init ==
    /\ point \in Points
    /\ out = <<>>
    /\ done = FALSE
    /\ input \in Inputs
    /\ written = <<>>

Write ==
    /\ ~done
    /\ out' = IF LoseOut THEN <<256>> ELSE Escape(point)
    /\ written' = EncodeBytes(input)
    /\ done' = TRUE
    /\ UNCHANGED <<point, input>>

Idle ==
    /\ done
    /\ UNCHANGED vars

Next == Write \/ Idle

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ point \in Points
    /\ out \in Seq(0..127)
    /\ done \in BOOLEAN
    /\ input \in Inputs
    /\ written \in Seq(0..127)

ShortEscapes ==
    done =>
        /\ (point = 34 => out = <<92, 34>>)
        /\ (point = 92 => out = <<92, 92>>)
        /\ (point = 8 => out = <<92, 98>>)
        /\ (point = 12 => out = <<92, 102>>)
        /\ (point = 10 => out = <<92, 110>>)
        /\ (point = 13 => out = <<92, 114>>)
        /\ (point = 9 => out = <<92, 116>>)

OtherControls ==
    done /\ ((point < 32 /\ point \notin {8, 9, 10, 12, 13}) \/ point = 127) => out = Hex4(point)

NonAscii ==
    done /\ point > 127 /\ point <= 65535 => out = Hex4(point)

AstralPair ==
    done /\ point > 65535 =>
        out = Hex4(55296 + ((point - 65536) \div 1024)) \o Hex4(56320 + ((point - 65536) % 1024))

LowerHex ==
    done =>
        /\ (point = 11 => out = <<92, 117, 48, 48, 48, 98>>)
        /\ (point = 31 => out = <<92, 117, 48, 48, 49, 102>>)

InvalidBytes ==
    done =>
        /\ (input = <<255>> => written = <<34, 92, 117, 48, 48, 102, 102, 34>>)
        /\ (input = <<224>> => written = <<34, 92, 117, 48, 48, 101, 48, 34>>)
        /\ (input = <<237, 160, 128>> =>
              written = <<34, 92, 117, 48, 48, 101, 100, 92, 117, 48, 48, 97, 48, 92, 117, 48, 48, 56, 48, 34>>)

ByteWalk ==
    done =>
        /\ (input = <<195, 169>> => written = <<34, 92, 117, 48, 48, 101, 57, 34>>)
        /\ (input = <<240, 159, 152, 128>> =>
              written = <<34, 92, 117, 100, 56, 51, 100, 92, 117, 100, 101, 48, 48, 34>>)
        /\ (input = <<11, 8, 12, 127>> =>
              written = <<34, 92, 117, 48, 48, 48, 98, 92, 98, 92, 102, 92, 117, 48, 48, 55, 102, 34>>)
====
