---- MODULE StagedRuntime ----
\* Models Stage.load in zig/verify.zig, runCommand in zig/builders.zig, descendLong in zig/inuse.zig, and serve in tests/fake_lmod.zig.
EXTENDS Naturals

CONSTANTS BashDialect, InterpreterChild, AcceptOther, ReadyEarly, SkipReady, LoseChild

VARIABLES child, depth, signaled, loaded, interpreter, ready, dialect, exitOk, named, accepted

vars == <<child, depth, signaled, loaded, interpreter, ready, dialect, exitOk, named, accepted>>

NameLen == 180
Steps == 25
PathMax == 4096
Length(d) == d * NameLen + d

Init ==
    /\ child = 0
    /\ depth = 0
    /\ signaled = FALSE
    /\ loaded = FALSE
    /\ interpreter = FALSE
    /\ ready = FALSE
    /\ dialect = 0
    /\ exitOk = FALSE
    /\ named = FALSE
    /\ accepted = FALSE

Launch ==
    /\ child < 3
    /\ interpreter' = IF child = 1 THEN InterpreterChild ELSE FALSE
    /\ child' = IF LoseChild THEN 4 ELSE child + 1
    /\ UNCHANGED <<depth, signaled, loaded, ready, dialect, exitOk, named, accepted>>

Descend ==
    /\ depth < Steps
    /\ depth' = depth + 1
    /\ UNCHANGED <<child, signaled, loaded, interpreter, ready, dialect, exitOk, named, accepted>>

Signal ==
    /\ ~signaled
    /\ (ReadyEarly \/ depth = Steps)
    /\ ready' = (~SkipReady /\ ((Length(depth) >= PathMax) \/ ReadyEarly))
    /\ signaled' = TRUE
    /\ UNCHANGED <<child, depth, loaded, interpreter, dialect, exitOk, named, accepted>>

Load ==
    /\ ~loaded
    /\ dialect' = IF BashDialect THEN 1 ELSE 0
    /\ exitOk' \in BOOLEAN
    /\ named' \in BOOLEAN
    /\ accepted' = ((dialect' = 0) /\ exitOk' /\ (named' \/ AcceptOther))
    /\ loaded' = TRUE
    /\ UNCHANGED <<child, depth, signaled, ready, interpreter>>

Done ==
    /\ child = 3
    /\ signaled
    /\ loaded
    /\ UNCHANGED vars

Next == Launch \/ Descend \/ Signal \/ Load \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ child \in 0..3
    /\ depth \in 0..Steps
    /\ signaled \in BOOLEAN
    /\ loaded \in BOOLEAN
    /\ interpreter \in BOOLEAN
    /\ ready \in BOOLEAN
    /\ dialect \in 0..1
    /\ exitOk \in BOOLEAN
    /\ named \in BOOLEAN
    /\ accepted \in BOOLEAN

PythonDialect == dialect = 0

NativeChildren == ~interpreter

ReadyNeedsLongPath == ready => Length(depth) >= PathMax

ReadyAfterHold == (signaled /\ depth = Steps) => ready

AcceptedIsStaged == accepted => (exitOk /\ named /\ dialect = 0)
====
