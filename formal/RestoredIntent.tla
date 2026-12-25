---- MODULE RestoredIntent ----
\* Models the swap intent previewTreeLine in zig/run.zig reads for a one-run preview.
EXTENDS Integers

CONSTANTS SkipClear, BareMessage, SkipStuck

VARIABLES phase, restored, intent, stuck, code, msg
vars == <<phase, restored, intent, stuck, code, msg>>

StepFails == intent = "directory" \/ (~restored /\ intent = "unreadable")

RollbackCode ==
    IF StepFails THEN 2 ELSE 0

RollbackMsg ==
    IF StepFails /\ stuck THEN "restore-other"
    ELSE IF intent = "directory" THEN "restore-clear"
    ELSE IF ~restored /\ intent = "unreadable" THEN "read"
    ELSE "none"

Init ==
    /\ phase = "idle"
    /\ restored \in BOOLEAN
    /\ intent \in {"absent", "unreadable", "directory"}
    /\ stuck \in BOOLEAN
    /\ code = 0
    /\ msg = "none"

PreviewFails == (~SkipClear /\ intent = "directory") \/ (~restored /\ intent = "unreadable")

Preview ==
    /\ phase = "idle"
    /\ phase' = "done"
    /\ code' = IF PreviewFails THEN 2 ELSE 0
    /\ msg' = IF PreviewFails /\ stuck /\ ~SkipStuck THEN "restore-other"
              ELSE IF ~SkipClear /\ intent = "directory" THEN (IF BareMessage THEN "clear" ELSE "restore-clear")
              ELSE IF ~restored /\ intent = "unreadable" THEN "read"
              ELSE "none"
    /\ UNCHANGED <<restored, intent, stuck>>

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Spec == Init /\ [][Preview \/ Done]_vars

RestoredPreviewRefusesDirectoryIntent ==
    (phase = "done" /\ intent = "directory") => code = 2

OneRunPreviewMatchesRollback ==
    phase = "done" => (code = RollbackCode /\ msg = RollbackMsg)
====
