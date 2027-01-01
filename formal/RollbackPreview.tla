---- MODULE RollbackPreview ----
\* Models previewRollbackRun and previewRollbackTo in zig/run.zig,
\* previewRetire in zig/admin.zig, previewRollback in zig/forward.zig,
\* preview in zig/rootlock.zig, and previewRecover in zig/swap.zig.
\* The dry-run path of rollback in zig/admin.zig takes the preview lock.
EXTENDS Integers

CONSTANTS WriteOnPreview, AcceptRefused, SkipRestore, SkipCommitWrite, CreateLock, IgnoreHold, RefusePending

VARIABLES
    action,
    phase,
    state,
    swapped,
    journal,
    ledger,
    lockfile,
    code,
    named,
    hold,
    seen

vars == <<action, phase, state, swapped, journal, ledger, lockfile, code, named, hold, seen>>

Init ==
    /\ action = "none"
    /\ phase = "idle"
    /\ state \in {"complete", "other"}
    /\ swapped = FALSE
    /\ journal = "kept"
    /\ ledger = "kept"
    /\ lockfile = "kept"
    /\ code = 0
    /\ named = FALSE
    /\ hold \in {"absent", "present"}
    /\ seen = "unseen"

Lock ==
    /\ phase = "idle"
    /\ phase' = "locked"
    /\ lockfile' = IF CreateLock THEN "written" ELSE "kept"
    /\ UNCHANGED <<action, state, swapped, journal, ledger, code, named, hold, seen>>

Preview ==
    /\ action = "none"
    /\ phase = "locked"
    /\ action' = "preview"
    /\ phase' = "done"
    /\ seen' = IF hold = "present" /\ ~IgnoreHold THEN "recovered" ELSE "as-is"
    /\ IF state = "other"
       THEN /\ code' = IF AcceptRefused THEN 0 ELSE 2
            /\ named' = FALSE
            /\ swapped' = FALSE
            /\ journal' = "kept"
            /\ ledger' = "kept"
       ELSE /\ code' = IF RefusePending THEN 75 ELSE 0
            /\ named' = (~SkipRestore /\ ~RefusePending)
            /\ swapped' = WriteOnPreview
            /\ journal' = IF WriteOnPreview THEN "written" ELSE "kept"
            /\ ledger' = IF WriteOnPreview THEN "written" ELSE "kept"
    /\ UNCHANGED <<state, lockfile, hold>>

Commit ==
    /\ action = "none"
    /\ phase = "locked"
    /\ state = "complete"
    /\ action' = "commit"
    /\ phase' = "done"
    /\ code' = 0
    /\ named' = TRUE
    /\ swapped' = TRUE
    /\ journal' = IF SkipCommitWrite THEN "kept" ELSE "written"
    /\ ledger' = "kept"
    /\ seen' = "recovered"
    /\ UNCHANGED <<state, lockfile, hold>>

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == Lock \/ Preview \/ Commit \/ Done

Spec == Init /\ [][Next]_vars

PreviewChangesNothing ==
    action = "preview" => ~swapped /\ journal = "kept" /\ ledger = "kept"

PreviewKeepsLockFile ==
    lockfile = "kept"

PreviewMatchesRefusal ==
    action = "preview" /\ state = "other" => code = 2

PreviewNamesRestore ==
    action = "preview" /\ state = "complete" /\ code = 0 => named

CommitStillRollsBack ==
    action = "commit" /\ state = "complete" => swapped /\ journal = "written"

PreviewRecoversHold ==
    action = "preview" /\ hold = "present" => seen = "recovered"

PreviewAssumesDelivery ==
    action = "preview" /\ state = "complete" => code = 0
====
