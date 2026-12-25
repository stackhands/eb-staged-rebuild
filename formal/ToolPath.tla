---- MODULE ToolPath ----
\* Models toolSource in tests/golden_cli.zig and the golden-cli step in build.zig.
EXTENDS Naturals

CONSTANTS IgnoreOverride, FallbackInstalled, InstallOnGolden, LoseChosen

Bins == {"release", "debug", "other"}

VARIABLES overrideSet, override, emitted, installed, chosen, ran

vars == <<overrideSet, override, emitted, installed, chosen, ran>>

Init ==
    /\ overrideSet \in BOOLEAN
    /\ override \in Bins
    /\ emitted \in {"debug", "other"}
    /\ installed = "release"
    /\ chosen = "none"
    /\ ran = 0

ToolSource(set, over, emit) ==
    IF set /\ ~IgnoreOverride THEN over
    ELSE IF ~set /\ FallbackInstalled THEN "zig-out"
    ELSE emit

RunGolden ==
    /\ ran < 2
    /\ chosen' = IF LoseChosen THEN "lost" ELSE ToolSource(overrideSet, override, emitted)
    /\ installed' = IF InstallOnGolden THEN emitted ELSE installed
    /\ ran' = ran + 1
    /\ UNCHANGED <<overrideSet, override, emitted>>

Idle ==
    /\ ran = 2
    /\ UNCHANGED vars

Next == RunGolden \/ Idle

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ overrideSet \in BOOLEAN
    /\ override \in Bins
    /\ emitted \in {"debug", "other"}
    /\ installed \in Bins
    /\ chosen \in Bins \cup {"none", "zig-out"}
    /\ ran \in 0..2

OverrideWins == (ran > 0 /\ overrideSet) => chosen = override

UnsetUsesEmitted == (ran > 0 /\ ~overrideSet) => chosen = emitted

InstalledStays == installed = "release"
====
