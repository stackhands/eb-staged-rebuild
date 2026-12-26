---- MODULE UnpublishedPath ----
\* Models the path unpublished builds in zig/generations.zig.
\* rootRelative is a --state-root that is not absolute.
EXTENDS FiniteSets

CONSTANT KeepRelative

VARIABLES phase, rootRelative, pathAbsolute

vars == <<phase, rootRelative, pathAbsolute>>

Init ==
    /\ phase = "list"
    /\ rootRelative \in BOOLEAN
    /\ pathAbsolute = TRUE

List ==
    /\ phase = "list"
    /\ phase' = "done"
    /\ pathAbsolute' = ~(KeepRelative /\ rootRelative)
    /\ UNCHANGED rootRelative

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == List \/ Done

Spec == Init /\ [][Next]_vars

UnpublishedPathIsAbsolute == pathAbsolute
====
