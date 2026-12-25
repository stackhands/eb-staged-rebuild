---- MODULE RollbackChain ----
\* Models the live pair of previewStage in zig/run.zig.
EXTENDS Integers

CONSTANTS SkipLive

VARIABLES
    phase,
    pairs,
    live

vars == <<phase, pairs, live>>

Init ==
    /\ phase = "idle"
    /\ pairs \in 1 .. 3
    /\ live = "disk"

Preview ==
    /\ phase = "idle"
    /\ phase' = "done"
    /\ live' = IF SkipLive /\ pairs > 1 THEN "disk" ELSE "hold"
    /\ UNCHANGED pairs

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == Preview \/ Done

Spec == Init /\ [][Next]_vars

ChainPreviewRecoversLive ==
    phase = "done" => live = "hold"
====
