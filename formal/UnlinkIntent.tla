---- MODULE UnlinkIntent ----
\* Models previewUnlinkIntent in zig/swap.zig, called from previewClearSwapIntent in zig/run.zig
\* and PreviewDisk.previewClearIntent in zig/swap.zig.
EXTENDS Integers

CONSTANT DirectoryOnly, SkipMissingParent, BadErrno, MissingFirst

VARIABLES phase, readOnly, immutable, writable, sticky, locked, name, parentPresent, preview, real
vars == <<phase, readOnly, immutable, writable, sticky, locked, name, parentPresent, preview, real>>

Unlink(ro, im, w, st, lk, n, present) ==
    IF ~present THEN 0
    ELSE IF ro THEN 30
    ELSE IF n = "missing" THEN 0
    ELSE IF im THEN 1
    ELSE IF ~w THEN 13
    ELSE IF st \/ lk THEN 1
    ELSE IF n = "directory" THEN 21
    ELSE 0

PreviewOf(ro, im, w, st, lk, n, present) ==
    IF BadErrno THEN 2
    ELSE IF ~present /\ SkipMissingParent THEN 21
    ELSE IF ~present THEN 0
    ELSE IF MissingFirst /\ n = "missing" THEN 0
    ELSE IF DirectoryOnly THEN (IF n = "directory" THEN 21 ELSE 0)
    ELSE Unlink(ro, im, w, st, lk, n, present)

Init ==
    /\ phase = "idle"
    /\ readOnly \in BOOLEAN
    /\ immutable \in BOOLEAN
    /\ writable \in BOOLEAN
    /\ sticky \in BOOLEAN
    /\ locked \in BOOLEAN
    /\ name \in {"missing", "regular", "directory"}
    /\ parentPresent \in BOOLEAN
    /\ preview = 0
    /\ real = 0

Preview ==
    /\ phase = "idle"
    /\ phase' = "done"
    /\ preview' = PreviewOf(readOnly, immutable, writable, sticky, locked, name, parentPresent)
    /\ real' = Unlink(readOnly, immutable, writable, sticky, locked, name, parentPresent)
    /\ UNCHANGED <<readOnly, immutable, writable, sticky, locked, name, parentPresent>>

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Spec == Init /\ [][Preview \/ Done]_vars

TypeOK ==
    /\ phase \in {"idle", "done"}
    /\ parentPresent \in BOOLEAN
    /\ preview \in {0, 1, 13, 21, 30}
    /\ real \in {0, 1, 13, 21, 30}

PreviewUnlinkMatchesUnlinkat ==
    phase = "done" => preview = real

MissingParentStaysSuccess ==
    phase = "done" /\ ~parentPresent => preview = 0 /\ real = 0

ReadOnlyMissingIntentIsErofs ==
    phase = "done" /\ parentPresent /\ readOnly /\ name = "missing" => preview = 30 /\ real = 30
====
