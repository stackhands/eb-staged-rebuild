---- MODULE RollbackIntent ----
\* Models the swap intents previewRollbackTo in zig/run.zig reads, against rollbackTo.
EXTENDS Integers

CONSTANTS SkipIntent, SkipClear, ReadDone, IgnoreHold, SkipExchange, PrintUndo, WriteIntent

Pairs == 1 .. 3
\* "absent" is no intent, or one that matches the trees.
Kinds == {"absent", "unreadable", "directory"}

VARIABLES
    phase,
    intents,
    done,
    code,
    wrote,
    seat,
    prior,
    entry,
    undo

vars == <<phase, intents, done, code, wrote, seat, prior, entry, undo>>

IsDone(i) == i <= done

RollbackCode ==
    IF \E i \in Pairs :
        \/ IsDone(i) /\ intents[i] = "directory"
        \/ ~IsDone(i) /\ intents[i] # "absent"
    THEN 2 ELSE 0

\* The exit status of the chain preview.
\* ReadDone reads a done pair's intent as a swap would.
PreviewCode ==
    IF \E i \in Pairs :
        \/ IsDone(i) /\ ~SkipClear /\ intents[i] = "directory"
        \/ IsDone(i) /\ ReadDone /\ intents[i] # "absent"
        \/ ~IsDone(i) /\ ~SkipIntent /\ intents[i] # "absent"
    THEN 2 ELSE 0

Init ==
    /\ phase = "idle"
    /\ intents \in [Pairs -> Kinds]
    /\ done \in 0 .. 3
    /\ code = 0
    /\ wrote = FALSE
    /\ seat \in {"named", "hold"}
    /\ prior \in BOOLEAN
    /\ entry = "before"
    /\ undo = FALSE

Preview ==
    /\ phase = "idle"
    /\ phase' = "done"
    /\ code' = PreviewCode
    /\ wrote' = WriteIntent
    /\ entry' = IF prior
                THEN IF SkipExchange THEN "before" ELSE "exchanged"
                ELSE IF seat = "hold"
                     THEN IF IgnoreHold THEN "named" ELSE "hold"
                     ELSE "named"
    /\ undo' = IF PrintUndo THEN TRUE ELSE PreviewCode = 0
    /\ UNCHANGED <<intents, done, seat, prior>>

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == Preview \/ Done
Spec == Init /\ [][Next]_vars

ChainPreviewRefusesUnreadableIntent ==
    (phase = "done" /\ \E i \in Pairs : ~IsDone(i) /\ intents[i] = "unreadable") => code = 2

ChainPreviewRefusesUnclearableIntent ==
    (phase = "done" /\ \E i \in Pairs : IsDone(i) /\ intents[i] = "directory") => code = 2

ChainPreviewMatchesRollback ==
    phase = "done" => code = RollbackCode

ChainPreviewIntentWritesNothing ==
    ~wrote

ChainPreviewClearsUnreadableDoneIntent ==
    (phase = "done"
     /\ \A i \in Pairs : (~IsDone(i) => intents[i] = "absent")
     /\ \A j \in Pairs : (IsDone(j) => intents[j] # "directory"))
    => code = 0

ChainPreviewReadsHold ==
    (phase = "done" /\ ~prior /\ seat = "hold") => entry = "hold"

ChainPreviewReadsExchanged ==
    (phase = "done" /\ prior) => entry = "exchanged"

ChainPreviewRefusalNamesNoUndo ==
    (phase = "done" /\ code = 2) => ~undo
====
