---- MODULE ReplaceOracle ----
\* Models the boundary after an old root in replacePath of zig/modulefile.zig
\* and in expectedReplace of zig/fuzz_parsers_test.zig.
EXTENDS Naturals, Sequences

CONSTANTS SeeKept, OpenPath, TypeBroken

VARIABLES phase, text, oracle, replaced

vars == <<phase, text, oracle, replaced>>

Cells == {"old", "kept", "path", "stop"}
Texts == [1..4 -> Cells]
Outputs == UNION { [1..n -> Cells] : n \in 0..4 }

OracleOpen(t, i) ==
    IF i = Len(t) THEN TRUE
    ELSE CASE t[i + 1] = "kept" -> SeeKept
           [] t[i + 1] = "path" -> OpenPath
           [] t[i + 1] = "stop" -> TRUE
           [] OTHER -> FALSE

Mask(c) == IF c = "kept" THEN "nul" ELSE c

Unmask(c) == IF c = "nul" THEN "kept" ELSE c

MaskedOpen(m, i) ==
    IF i = Len(m) THEN TRUE
    ELSE m[i + 1] \in {"nul", "stop"}

RECURSIVE OracleFrom(_, _)
OracleFrom(t, i) ==
    IF i > Len(t) THEN <<>>
    ELSE IF t[i] = "old" /\ OracleOpen(t, i) THEN <<"kept">> \o OracleFrom(t, i + 1)
    ELSE <<t[i]>> \o OracleFrom(t, i + 1)

RECURSIVE MaskedFrom(_, _)
MaskedFrom(m, i) ==
    IF i > Len(m) THEN <<>>
    ELSE IF m[i] = "old" /\ MaskedOpen(m, i) THEN <<"nul">> \o MaskedFrom(m, i + 1)
    ELSE <<m[i]>> \o MaskedFrom(m, i + 1)

Replace(t) ==
    LET m == [i \in 1..Len(t) |-> Mask(t[i])]
        s == MaskedFrom(m, 1)
    IN [i \in 1..Len(s) |-> Unmask(s[i])]

Init ==
    /\ phase = IF TypeBroken THEN "lost" ELSE "start"
    /\ text \in Texts
    /\ oracle = <<>>
    /\ replaced = <<>>

Run ==
    /\ phase = "start"
    /\ oracle' = OracleFrom(text, 1)
    /\ replaced' = Replace(text)
    /\ phase' = "done"
    /\ UNCHANGED text

Done ==
    /\ phase \in {"done", "lost"}
    /\ UNCHANGED vars

Next == Run \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"start", "done"}
    /\ text \in Texts
    /\ oracle \in Outputs
    /\ replaced \in Outputs

OracleAgrees == phase = "done" => oracle = replaced

MaskedBoundaryRewrites ==
    (phase = "done" /\ text = <<"old", "kept", "kept", "old">>) =>
        oracle = <<"kept", "kept", "kept", "kept">>

PathBoundaryKeeps ==
    phase = "done" =>
        \A i \in 1..Len(text) :
            (text[i] = "old" /\ i < Len(text) /\ text[i + 1] = "path") => oracle[i] = "old"
====
