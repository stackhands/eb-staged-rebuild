---- MODULE UnpublishedRoot ----
\* Models cmdList in zig/main.zig when list --unpublished reads journals.
\* form is a plain state root, a .. that crosses a symbolic link, or a missing component before ..
\* journalDir is the directory listJournals reads for list --unpublished.
\* generationDir is the directory unpublished joins generations onto.
\* plainDir is the directory list reads without --unpublished.
EXTENDS FiniteSets

CONSTANTS JournalsAsGiven, PlainAbsolute

VARIABLES phase, form, journalDir, generationDir, plainDir

vars == <<phase, form, journalDir, generationDir, plainDir>>

Given(f) ==
    IF f = "symlink" THEN "followed"
    ELSE IF f = "missing" THEN "none"
    ELSE "lex"

Init ==
    /\ phase = "list"
    /\ form \in {"plain", "symlink", "missing"}
    /\ journalDir = "unset"
    /\ generationDir = "unset"
    /\ plainDir = "unset"

List ==
    /\ phase = "list"
    /\ phase' = "done"
    /\ journalDir' = IF JournalsAsGiven THEN Given(form) ELSE "lex"
    /\ generationDir' = "lex"
    /\ plainDir' = IF PlainAbsolute THEN "lex" ELSE Given(form)
    /\ UNCHANGED form

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == List \/ Done

Spec == Init /\ [][Next]_vars

JournalsFromAbsoluteRoot ==
    (phase = "done") => (journalDir = generationDir /\ journalDir = "lex")

PlainListKeepsGivenRoot ==
    (phase = "done") => (plainDir = Given(form))
====
