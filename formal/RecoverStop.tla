---- MODULE RecoverStop ----
\* Models recoverEntries, previewRecover, PreviewDisk.recover and previewHoldRename in zig/swap.zig,
\* recoverPair, swapPair, persistLandedStop and stopIfLanded in zig/run.zig,
\* outcome in zig/admin.zig, and recoverInterrupted and swapDirectories in zig-common's src/swap.zig.
\* Tree 17 is the old tree and tree 42 is the new one. 0 is a missing name.
\* "retry" is a swap whose names already landed and whose intent is still on disk.
EXTENDS Naturals

CONSTANTS PlainFails, LinkStops, StalePreview, PreviewRecords, DropTree, RetryFails,
          RecordAll, IgnoreRecord, UndoAnyway, OtherExit, LoseType

VARIABLES pair, shape, fault, phase, names, kept, seen, result, landed, recorded, undo, exitCode, later

vars == <<pair, shape, fault, phase, names, kept, seen, result, landed, recorded, undo, exitCode, later>>

Old == 17
New == 42

Names(l, o, h) == [live |-> l, other |-> o, hold |-> h]

Start(s) == CASE s = "aside" -> Names(0, New, Old)
              [] s = "swapped" -> Names(New, 0, Old)
              [] OTHER -> Names(New, Old, 0)

Outcomes == {"none", "ok", "failed", "intervene"}

Refused(p, moved) ==
    IF moved \/ LinkStops \/ (p = "plain" /\ ~PlainFails) THEN "intervene" ELSE "failed"

PreviewRefused(p) == IF p = "plain" /\ ~StalePreview THEN "intervene" ELSE "failed"

Exit(o) == IF o = "ok" THEN 0 ELSE IF OtherExit /\ o = "intervene" THEN 1 ELSE 2

Init ==
    /\ shape \in {"aside", "swapped", "retry"}
    /\ pair \in (IF shape = "retry" THEN {"plain"} ELSE {"plain", "linked"})
    /\ fault \in (IF shape = "swapped" THEN {"none", "first", "second"} ELSE {"none", "first"})
    /\ phase = "preview"
    /\ names = Start(shape)
    /\ kept = Start(shape)
    /\ seen = "none"
    /\ result = "none"
    /\ landed = FALSE
    /\ recorded = FALSE
    /\ undo = FALSE
    /\ exitCode = 0
    /\ later = "none"

\* The preview sees only a refused first rename. It does not foresee a flush.
Preview ==
    /\ phase = "preview"
    /\ LET closed == fault = "first" /\ shape # "retry" IN
        /\ seen' = IF closed THEN PreviewRefused(pair) ELSE "ok"
        /\ recorded' = (PreviewRecords /\ closed)
    /\ phase' = "run"
    /\ UNCHANGED <<pair, shape, fault, names, kept, result, landed, undo, exitCode, later>>

Stop(o, l, n) ==
    /\ result' = o
    /\ landed' = l
    /\ names' = n
    /\ kept' = n
    /\ phase' = "record"

Finish(n) == Stop("ok", FALSE, n)

Run ==
    /\ phase = "run"
    /\ IF shape = "retry"
       THEN IF fault = "first"
            THEN IF RetryFails THEN Stop("failed", FALSE, names) ELSE Stop("intervene", TRUE, names)
            ELSE Finish(names)
       ELSE IF fault = "first"
       THEN Stop(Refused(pair, FALSE), pair = "plain", names)
       ELSE IF shape = "aside"
       THEN Finish(Names(names.hold, names.other, 0))
       ELSE IF fault = "second"
       THEN Stop(Refused(pair, TRUE), pair = "plain", Names(0, IF DropTree THEN 0 ELSE names.live, names.hold))
       ELSE Finish(Names(names.hold, names.live, 0))
    /\ UNCHANGED <<pair, shape, fault, seen, recorded, undo, exitCode, later>>

Record ==
    /\ phase = "record"
    /\ LET r == recorded \/ (result = "intervene" /\ landed) \/ (RecordAll /\ result # "ok") IN
        /\ recorded' = r
        /\ undo' = (result # "ok" /\ (~r \/ UndoAnyway))
    /\ exitCode' = Exit(result)
    /\ phase' = "again"
    /\ UNCHANGED <<pair, shape, fault, names, kept, seen, result, landed, later>>

\* A later command, once the fault is gone.
Again ==
    /\ phase = "again"
    /\ IF recorded /\ ~IgnoreRecord
       THEN /\ later' = "intervene"
            /\ UNCHANGED names
       ELSE /\ later' = "ok"
            /\ names' = IF shape = "retry" THEN names ELSE Names(Old, New, 0)
    /\ phase' = IF LoseType THEN "lost" ELSE "done"
    /\ UNCHANGED <<pair, shape, fault, kept, seen, result, landed, recorded, undo, exitCode>>

Done ==
    /\ phase \in {"done", "lost"}
    /\ UNCHANGED vars

Next == Preview \/ Run \/ Record \/ Again \/ Done

Spec == Init /\ [][Next]_vars

Ran == phase \in {"record", "again", "done"}
Settled == phase \in {"again", "done"}

TypeOK ==
    /\ phase \in {"preview", "run", "record", "again", "done"}
    /\ seen \in Outcomes /\ result \in Outcomes /\ later \in Outcomes
    /\ landed \in BOOLEAN /\ recorded \in BOOLEAN /\ undo \in BOOLEAN
    /\ exitCode \in {0, 1, 2}

RefusedPlainRecoveryNeedsIntervention ==
    (Ran /\ pair = "plain" /\ shape # "retry" /\ fault # "none") =>
        (result = "intervene" /\ landed)

RefusedLinkedRecoveryStaysFailed ==
    (Ran /\ pair = "linked") =>
        /\ (fault = "first" => (result = "failed" /\ ~landed))
        /\ (fault = "second" => result = "intervene")

PreviewGivesTheRecoveryOutcome ==
    (Ran /\ shape # "retry" /\ fault # "second") => seen = result

PreviewRecordsAndMovesNothing ==
    phase = "run" => (~recorded /\ names = Start(shape))

RecoveryKeepsBothTrees ==
    /\ {names.live, names.other, names.hold} = {0, Old, New}
    /\ (Ran /\ fault = "first") => kept = Start(shape)
    /\ (Ran /\ fault = "second") => kept = Names(0, New, Old)
    /\ (Ran /\ fault = "none" /\ shape # "retry") => kept = Names(Old, New, 0)

FailedRetryFlushNeedsIntervention ==
    (Ran /\ shape = "retry") =>
        IF fault = "first" THEN result = "intervene" /\ landed ELSE result = "ok" /\ ~landed

OnlyAPlainStopIsRecorded ==
    Settled => recorded = (pair = "plain" /\ fault # "none")

RecordedStopKeepsTheNames ==
    (phase = "done") =>
        IF recorded THEN later = "intervene" /\ names = kept ELSE later = "ok"

RecordedStopSkipsTheRestore ==
    Settled => undo = (result # "ok" /\ ~recorded)

BothRefusalsExit2 ==
    Settled => exitCode = (IF fault = "none" THEN 0 ELSE 2)
====
