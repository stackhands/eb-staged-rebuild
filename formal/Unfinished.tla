---- MODULE Unfinished ----
\* Models next, select, selectAmong and targetLanded in zig/unfinished.zig,
\* and cmdStatus and unfinishedOption in zig/main.zig.
\* repeat on a complete rebuild journal with stop "landed" means runsOver
\* picks that journal. NextOf does not read repeat for a rebuild journal.
\* ResumeContinues is the set of states resumeLocked in zig/run.zig rebuilds or publishes.
\* stop is "landed" for landed_stopped and "held" for the seal_stopped or
\* stage_scan_error that blocks resume in that state.
EXTENDS Naturals, Sequences

CONSTANTS DropPublishing, WrongResume, IgnoreTarget, Reverse, DropOne, FilterPlain, ShortU, LoseType,
          IgnoreLanded, IgnoreHeld, IgnoreShared

VARIABLES journals, at, rows, plain, shortU, phase

States == {"created", "building", "failed", "built", "publishing", "complete",
           "rolling_back", "rolled_back", "retiring", "retired", "unknown"}

Kinds == {"rebuild", "retire", "forward"}

Stopped(k, s, o, t, r, x) == [kind |-> k, state |-> s, open |-> o, target |-> t, repeat |-> r, stop |-> x]

J(k, s, o, t, r) == Stopped(k, s, o, t, r, "none")

ResumeContinues == {"created", "building", "failed", "built", "publishing"}

\* Every kind and state, with the flags that change its next command.
Pool ==
    { J(k, s, FALSE, FALSE, FALSE) : k \in Kinds, s \in States }
    \cup { J("rebuild", "complete", TRUE, FALSE, FALSE),
           J("rebuild", "rolling_back", FALSE, TRUE, FALSE),
           J("retire", "retiring", FALSE, FALSE, TRUE),
           J("forward", "created", FALSE, FALSE, TRUE),
           J("forward", "publishing", FALSE, FALSE, TRUE),
           J("forward", "publishing", TRUE, FALSE, TRUE),
           J("forward", "complete", TRUE, FALSE, FALSE) }
    \cup { Stopped("rebuild", s, FALSE, FALSE, FALSE, "landed") : s \in States }
    \cup { Stopped("rebuild", s, FALSE, FALSE, FALSE, "held") : s \in ResumeContinues }
    \cup { Stopped("rebuild", "complete", TRUE, FALSE, FALSE, "landed"),
           Stopped("rebuild", "complete", FALSE, FALSE, TRUE, "landed"),
           Stopped("rebuild", "complete", TRUE, FALSE, TRUE, "landed"),
           Stopped("rebuild", "rolling_back", FALSE, TRUE, FALSE, "landed"),
           Stopped("forward", "created", FALSE, FALSE, TRUE, "landed") }

Commands == {"none", "resume", "rollback", "rollback_to", "retire", "forward", "intervention"}

Table(j) ==
    CASE j.kind = "rebuild" ->
           CASE j.state = "publishing" /\ DropPublishing -> "none"
             [] j.state \in ResumeContinues -> IF WrongResume THEN "rollback" ELSE "resume"
             [] j.state = "rolling_back" ->
                  IF j.target /\ ~IgnoreTarget THEN "rollback_to" ELSE "rollback"
             [] j.state = "complete" /\ j.open -> "rollback"
             [] OTHER -> "none"
      [] j.kind = "retire" ->
           IF j.state = "retiring" THEN (IF j.repeat THEN "retire" ELSE "rollback") ELSE "none"
      [] OTHER ->
           CASE j.state = "created" -> IF j.repeat THEN "forward" ELSE "rollback"
             [] j.state = "publishing" ->
                  IF j.repeat /\ ~j.open THEN "forward" ELSE "rollback"
             [] j.state = "complete" /\ j.open -> "rollback"
             [] OTHER -> "none"

NextOf(j) ==
    IF j.kind = "rebuild" /\ j.stop = "landed" /\ ~IgnoreLanded THEN "intervention"
    ELSE IF j.kind = "rebuild" /\ j.stop = "held" /\ j.state \in ResumeContinues /\ ~IgnoreHeld
    THEN "intervention"
    ELSE Table(j)

\* Every journal with a target rolls back to the same one.
RollsTo(j) == j.kind = "rebuild" /\ j.state = "rolling_back" /\ j.target

Among(js, j) ==
    IF RollsTo(j) /\ ~IgnoreShared /\ (
            (\E i \in 1..Len(js) : RollsTo(js[i]) /\ js[i].stop = "landed")
            \/ (\E i \in 1..Len(js) : js[i].kind = "rebuild" /\ js[i].state = "complete" /\ js[i].stop = "landed" /\ js[i].repeat))
    THEN "intervention"
    ELSE NextOf(j)

\* The journals that need an operator, stated apart from NextOf.
Needs(j) ==
    CASE j.kind = "rebuild" ->
           \/ j.stop = "landed"
           \/ j.state \in ResumeContinues \cup {"rolling_back"}
           \/ (j.state = "complete" /\ j.open)
      [] j.kind = "retire" -> j.state = "retiring"
      [] OTHER ->
           \/ j.state \in {"created", "publishing"}
           \/ (j.state = "complete" /\ j.open)

Row(i) == [index |-> i, command |-> Among(journals, journals[i])]

Option(name) == name = "unfinished" \/ (ShortU /\ name = "u")

vars == <<journals, at, rows, plain, shortU, phase>>

Init ==
    /\ journals \in { <<a, b>> : a \in Pool, b \in Pool }
    /\ at = 1
    /\ rows = <<>>
    /\ plain = <<>>
    /\ shortU = FALSE
    /\ phase = "walk"

Walk ==
    /\ phase = "walk"
    /\ at <= 2
    /\ rows' = IF Among(journals, journals[at]) = "none" \/ (DropOne /\ at = 2) THEN rows
               ELSE IF Reverse THEN <<Row(at)>> \o rows
               ELSE Append(rows, Row(at))
    /\ at' = at + 1
    /\ UNCHANGED <<journals, plain, shortU, phase>>

Finish ==
    /\ phase = "walk"
    /\ at = 3
    /\ plain' = IF FilterPlain THEN [i \in 1..Len(rows) |-> rows[i].index] ELSE <<1, 2>>
    /\ shortU' = Option("u")
    /\ phase' = IF LoseType THEN "lost" ELSE "done"
    /\ UNCHANGED <<journals, at, rows>>

Done ==
    /\ phase \in {"done", "lost"}
    /\ UNCHANGED vars

Next == Walk \/ Finish \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"walk", "done"}
    /\ at \in 1..3
    /\ rows \in Seq([index : 1..2, command : Commands])
    /\ plain \in Seq(1..2)
    /\ shortU \in BOOLEAN

EveryStateIsClassified ==
    phase = "done" =>
    \A j \in Pool : (NextOf(j) # "none") = Needs(j)

ResumeStatesNameResume ==
    phase = "done" =>
    \A j \in Pool :
        (NextOf(j) = "resume") = (j.kind = "rebuild" /\ j.state \in ResumeContinues /\ j.stop = "none")

InterruptedRollbackNamesRollback ==
    phase = "done" =>
    /\ NextOf(J("rebuild", "complete", TRUE, FALSE, FALSE)) = "rollback"
    /\ NextOf(J("rebuild", "rolling_back", FALSE, TRUE, FALSE)) = "rollback_to"
    /\ NextOf(J("forward", "complete", TRUE, FALSE, FALSE)) = "rollback"

SelectedIsOrderedSubset ==
    /\ \A i \in 1..Len(rows) : rows[i].index < at
    /\ \A i \in 1..(Len(rows)) : i < Len(rows) => rows[i].index < rows[i + 1].index

SelectedHoldsEveryUnfinished ==
    phase = "done" =>
    \A i \in 1..2 :
        (NextOf(journals[i]) # "none") = (\E k \in 1..Len(rows) : rows[k].index = i)

PlainStatusWithoutUnfinished ==
    phase = "done" => plain = <<1, 2>>

OnlyFullUnfinishedOption ==
    phase = "done" =>
        /\ shortU = FALSE
        /\ Option("unfinished")

LandedStopNamesIntervention ==
    phase = "done" =>
    \A j \in Pool : (j.kind = "rebuild" /\ j.stop = "landed") => NextOf(j) = "intervention"

HeldResumeNamesIntervention ==
    phase = "done" =>
    \A j \in Pool :
        (j.kind = "rebuild" /\ j.stop = "held" /\ j.state \in ResumeContinues) =>
            NextOf(j) = "intervention"

SharedLandedStopNamesIntervention ==
    phase = "done" =>
    \A i \in 1..2 :
        (RollsTo(journals[i]) /\ RollsTo(journals[3 - i]) /\ journals[3 - i].stop = "landed") =>
            \E k \in 1..Len(rows) : rows[k].index = i /\ rows[k].command = "intervention"

CompleteLandedStopNamesIntervention ==
    phase = "done" =>
    \A i \in 1..2 :
        (RollsTo(journals[i]) /\ journals[3 - i].kind = "rebuild" /\ journals[3 - i].state = "complete" /\ journals[3 - i].stop = "landed" /\ journals[3 - i].repeat) =>
            \E k \in 1..Len(rows) : rows[k].index = i /\ rows[k].command = "intervention"
====
