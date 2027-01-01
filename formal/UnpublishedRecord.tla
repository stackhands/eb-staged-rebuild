---- MODULE UnpublishedRecord ----
\* Models the unchanged-state records stateText in zig/generations.zig and stateRootDigest in zig/main.zig.
\* edit is a change to atime only, to ctime only, or no change.
\* changed is whether the record after that edit differs from the record before it.
EXTENDS FiniteSets

CONSTANTS DropCtime, KeepAtime

VARIABLES phase, edit, changed

vars == <<phase, edit, changed>>

Init ==
    /\ phase = "edit"
    /\ edit \in {"atime", "ctime", "none"}
    /\ changed = FALSE

Edit ==
    /\ phase = "edit"
    /\ phase' = "done"
    /\ changed' =
        IF edit = "ctime" THEN ~DropCtime
        ELSE IF edit = "atime" THEN KeepAtime
        ELSE FALSE
    /\ UNCHANGED edit

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == Edit \/ Done

Spec == Init /\ [][Next]_vars

CtimeMovesRecord == (phase = "done" /\ edit = "ctime") => changed
AtimeLeavesRecord == (phase = "done" /\ edit = "atime") => ~changed
====
