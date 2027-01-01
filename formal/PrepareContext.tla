---- MODULE PrepareContext ----
\* Models preparePolicy in tests/golden_double.zig for prepare-context.
\* StagedMode 488 is mode 0750, 493 is mode 0755 and 420 is mode 0644.
EXTENDS Naturals

CONSTANTS IgnoreFailure, KeepMode, LoseExit

StagedMode == 488
Slots == 1..2
Modes == {420, 488, 493}

VARIABLES outcomes, idx, exit, modes, changed, failed, done

vars == <<outcomes, idx, exit, modes, changed, failed, done>>

Init ==
    /\ outcomes \in [Slots -> BOOLEAN]
    /\ idx = 1
    /\ exit = 0
    /\ modes = [i \in Slots |-> 493]
    /\ changed = [i \in Slots |-> FALSE]
    /\ failed = FALSE
    /\ done = FALSE

Succeed ==
    /\ ~done
    /\ outcomes[idx]
    /\ modes' = [modes EXCEPT ![idx] = IF KeepMode THEN @ ELSE StagedMode]
    /\ changed' = [changed EXCEPT ![idx] = TRUE]
    /\ idx' = idx + 1
    /\ done' = (idx = 2)
    /\ UNCHANGED <<outcomes, exit, failed>>

Fail ==
    /\ ~done
    /\ ~outcomes[idx]
    /\ exit' = IF LoseExit THEN 2 ELSE IF IgnoreFailure THEN 0 ELSE 1
    /\ failed' = TRUE
    /\ done' = TRUE
    /\ UNCHANGED <<outcomes, idx, modes, changed>>

Idle ==
    /\ done
    /\ UNCHANGED vars

Next == Succeed \/ Fail \/ Idle

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ outcomes \in [Slots -> BOOLEAN]
    /\ idx \in 1..3
    /\ exit \in 0..1
    /\ modes \in [Slots -> Modes]
    /\ changed \in [Slots -> BOOLEAN]
    /\ failed \in BOOLEAN
    /\ done \in BOOLEAN

FailedChmodFails == failed => exit = 1

SuccessfulChmodSetsMode ==
    /\ (\A i \in Slots : changed[i] => modes[i] = StagedMode)
    /\ ((done /\ ~failed) => exit = 0)
====
