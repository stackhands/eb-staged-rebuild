---- MODULE LuaQuote ----
\* Models appendLuaQuoted and decodeLuaString in tests/fake_lmod.zig.
EXTENDS Naturals, Sequences

CONSTANTS RawQuote, RawSlash, ShortDecimal, StopAtQuote, LosePhase

VARIABLES source, encoded, decoded, phase, module, read, relayed, survived

vars == <<source, encoded, decoded, phase, module, read, relayed, survived>>

Quote == 34
Slash == 92
Newline == 10

Alphabet == {1, 2, 10, 34, 48, 49, 92, 97, 127}

Sources == UNION { [1..n -> Alphabet] : n \in 0..3 }

IsDigit(b) == b \in 48..57
IsControl(b) == b < 32 \/ b = 127
Digit(n) == 48 + n

DecimalEscape(b, nextDigit) ==
    IF nextDigit /\ ~ShortDecimal
    THEN <<Slash, Digit(b \div 100), Digit((b \div 10) % 10), Digit(b % 10)>>
    ELSE IF b < 10
    THEN <<Slash, Digit(b)>>
    ELSE IF b < 100
    THEN <<Slash, Digit(b \div 10), Digit(b % 10)>>
    ELSE <<Slash, Digit(b \div 100), Digit((b \div 10) % 10), Digit(b % 10)>>

EncodeByte(s, i) ==
    LET b == s[i]
        nextDigit == i < Len(s) /\ IsDigit(s[i + 1])
    IN IF b = Quote /\ ~RawQuote THEN <<Slash, b>>
       ELSE IF b = Slash /\ ~RawSlash THEN <<Slash, b>>
       ELSE IF b = Newline THEN <<Slash, b>>
       ELSE IF IsControl(b) /\ b # Newline THEN DecimalEscape(b, nextDigit)
       ELSE <<b>>

Encode(s) ==
    LET RECURSIVE Go(_)
        Go(i) == IF i > Len(s) THEN <<>> ELSE EncodeByte(s, i) \o Go(i + 1)
    IN Go(1)

Quote_(s) == <<Quote>> \o Encode(s) \o <<Quote>>

EscapeOf(c) ==
    CASE c = 97 -> 7
      [] c = 98 -> 8
      [] c = 102 -> 12
      [] c = 110 -> 10
      [] c = 114 -> 13
      [] c = 116 -> 9
      [] c = 118 -> 11
      [] OTHER -> c

Decode(t) ==
    LET RECURSIVE Go(_, _)
        Go(i, out) ==
            IF i > Len(t) THEN [ok |-> FALSE, bytes |-> out]
            ELSE IF t[i] = Slash THEN
                IF i = Len(t) THEN [ok |-> FALSE, bytes |-> out]
                ELSE IF IsDigit(t[i + 1]) THEN
                    LET d1 == t[i + 1] - 48
                        n2 == IF i + 2 <= Len(t) /\ IsDigit(t[i + 2]) THEN 2 ELSE 1
                        d2 == IF n2 = 2 THEN d1 * 10 + (t[i + 2] - 48) ELSE d1
                        n3 == IF n2 = 2 /\ i + 3 <= Len(t) /\ IsDigit(t[i + 3]) THEN 3 ELSE n2
                        d3 == IF n3 = 3 THEN d2 * 10 + (t[i + 3] - 48) ELSE d2
                    IN IF d3 > 255 THEN [ok |-> FALSE, bytes |-> out]
                       ELSE Go(i + 1 + n3, Append(out, d3))
                ELSE Go(i + 2, Append(out, EscapeOf(t[i + 1])))
            ELSE IF t[i] = Quote THEN [ok |-> TRUE, bytes |-> out]
            ELSE Go(i + 1, Append(out, t[i]))
    IN IF Len(t) = 0 \/ t[1] # Quote THEN [ok |-> FALSE, bytes |-> <<>>]
       ELSE Go(2, <<>>)

Cut(t) ==
    LET RECURSIVE Go(_, _)
        Go(i, out) ==
            IF i > Len(t) THEN [ok |-> FALSE, bytes |-> out]
            ELSE IF t[i] = Quote THEN [ok |-> TRUE, bytes |-> out]
            ELSE Go(i + 1, Append(out, t[i]))
    IN IF Len(t) = 0 \/ t[1] # Quote THEN [ok |-> FALSE, bytes |-> <<>>]
       ELSE Go(2, <<>>)

ReadModule(t) == IF StopAtQuote THEN Cut(t) ELSE Decode(t)

Init ==
    /\ source \in Sources
    /\ encoded = <<>>
    /\ decoded = [ok |-> FALSE, bytes |-> <<>>]
    /\ module = Quote_(source)
    /\ read = [ok |-> FALSE, bytes |-> <<>>]
    /\ relayed = <<>>
    /\ survived = [ok |-> FALSE, bytes |-> <<>>]
    /\ phase = "start"

Emit ==
    /\ phase = "start"
    /\ encoded' = Quote_(source)
    /\ phase' = IF LosePhase THEN "lost" ELSE "emitted"
    /\ UNCHANGED <<source, decoded, module, read, relayed, survived>>

Parse ==
    /\ phase = "emitted"
    /\ decoded' = Decode(encoded)
    /\ phase' = "parsed"
    /\ UNCHANGED <<source, encoded, module, read, relayed, survived>>

Read ==
    /\ phase = "parsed"
    /\ read' = ReadModule(module)
    /\ phase' = "read"
    /\ UNCHANGED <<source, encoded, decoded, module, relayed, survived>>

Relay ==
    /\ phase = "read"
    /\ relayed' = Quote_(read.bytes)
    /\ phase' = "relayed"
    /\ UNCHANGED <<source, encoded, decoded, module, read, survived>>

Survive ==
    /\ phase = "relayed"
    /\ survived' = Decode(relayed)
    /\ phase' = "survived"
    /\ UNCHANGED <<source, encoded, decoded, module, read, relayed>>

Done ==
    /\ phase = "survived"
    /\ UNCHANGED vars

Next == Emit \/ Parse \/ Read \/ Relay \/ Survive \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ source \in Sources
    /\ encoded \in Seq(0..255)
    /\ decoded \in [ok : BOOLEAN, bytes : Seq(0..255)]
    /\ module \in Seq(0..255)
    /\ read \in [ok : BOOLEAN, bytes : Seq(0..255)]
    /\ relayed \in Seq(0..255)
    /\ survived \in [ok : BOOLEAN, bytes : Seq(0..255)]
    /\ phase \in {"start", "emitted", "parsed", "read", "relayed", "survived"}

RoundTrip == phase = "parsed" => (decoded.ok /\ decoded.bytes = source)

ModuleSurvives == phase = "survived" => (read.ok /\ survived.ok /\ survived.bytes = source)

====
