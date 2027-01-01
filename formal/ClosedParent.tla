---- MODULE ClosedParent ----
\* Models the parent write check of previewSwap and previewHoldRename in zig/swap.zig, previewModuleLine, previewLinkLine, previewJournalWrite and previewRestorePublished in zig/run.zig, previewRetire in zig/admin.zig, previewRollback in zig/forward.zig, and preview in zig/rootlock.zig.
EXTENDS Integers

CONSTANT SkipParent, CreateLock, SkipRestore, BadErrno

VARIABLES phase, op, writable, lockPresent, preview, real, lockLeft, run, previewText, realText
vars == <<phase, op, writable, lockPresent, preview, real, lockLeft, run, previewText, realText>>

\* restored says whether the tree is already back; the others say whether that parent accepts a new name.
Runs == [restored : BOOLEAN, tree : BOOLEAN, module : BOOLEAN, journal : BOOLEAN]

UndoRefused(r) == ~r.journal \/ (~r.restored /\ ~r.tree) \/ ~r.module
RestoreRefused(r) == ~r.journal \/ (r.restored /\ ~r.tree)

RollbackText(r) ==
    IF ~UndoRefused(r) THEN "none"
    ELSE IF RestoreRefused(r) THEN "restore"
    ELSE "step"

PreviewText(r) ==
    IF ~UndoRefused(r) THEN "none"
    ELSE IF ~SkipRestore /\ RestoreRefused(r) THEN "restore"
    ELSE "step"

Rollback(w, o, lp) ==
    IF o = "lock" /\ lp THEN 0
    ELSE IF w THEN 0
    ELSE 13

Preview(w, o, lp) ==
    IF BadErrno THEN 2
    ELSE IF SkipParent THEN 0
    ELSE Rollback(w, o, lp)

Init ==
    /\ phase = "idle"
    /\ op \in {"tree", "module", "link", "lock", "hold", "journal", "root"}
    /\ writable \in BOOLEAN
    /\ lockPresent \in BOOLEAN
    /\ preview = 0
    /\ real = 0
    /\ lockLeft = lockPresent
    /\ run \in Runs
    /\ previewText = "none"
    /\ realText = "none"

Step ==
    /\ phase = "idle"
    /\ phase' = "done"
    /\ preview' = Preview(writable, op, lockPresent)
    /\ real' = Rollback(writable, op, lockPresent)
    /\ lockLeft' = IF lockPresent THEN TRUE ELSE IF CreateLock /\ writable THEN TRUE ELSE FALSE
    /\ previewText' = PreviewText(run)
    /\ realText' = RollbackText(run)
    /\ UNCHANGED <<op, writable, lockPresent, run>>

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Spec == Init /\ [][Step \/ Done]_vars

TypeOK ==
    /\ phase \in {"idle", "done"}
    /\ preview \in {0, 13}
    /\ real \in {0, 13}

PreviewMatchesRollback ==
    phase = "done" => preview = real

ClosedParentRefuses ==
    phase = "done" /\ ~writable /\ ~(op = "lock" /\ lockPresent) => preview = 13

RestoreRefusalMatches ==
    phase = "done" => previewText = realText

MissingLockStaysMissing ==
    ~lockPresent => ~lockLeft
====
