---- MODULE FuzzInputs ----
\* Models the fuzz build step, the scratch gate and the parsers the fuzz tests check.
EXTENDS Naturals, Sequences

CONSTANTS Mode, Limit, ReplayEmpty, GateAbsolute, OldSchema, RelativeConfig, KeepMarker, TypeBroken

VARIABLES phase, mode, limit, replayed, gateOpen, schema, config, marker

vars == <<phase, mode, limit, replayed, gateOpen, schema, config, marker>>

Schemas == {1, 2, 3, 4, 5}
Heads == {"slash", "letter", "empty"}

Init ==
    /\ phase = IF TypeBroken THEN "lost" ELSE "start"
    /\ mode = Mode
    /\ limit = Limit
    /\ replayed = <<>>
    /\ gateOpen = FALSE
    /\ schema \in Schemas
    /\ config \in Heads
    /\ marker = "held"

Open ==
    /\ phase = "start"
    /\ gateOpen' = IF GateAbsolute THEN TRUE ELSE FALSE
    /\ phase' = "opened"
    /\ UNCHANGED <<mode, limit, replayed, schema, config, marker>>

Rewrite ==
    /\ phase = "opened"
    /\ marker' = IF KeepMarker THEN marker ELSE "lost"
    /\ phase' = "rewritten"
    /\ UNCHANGED <<mode, limit, replayed, gateOpen, schema, config>>

Replay ==
    /\ phase = "rewritten"
    /\ replayed' = IF ReplayEmpty THEN <<1, 2, 0>> ELSE <<1, 2>>
    /\ phase' = "done"
    /\ UNCHANGED <<mode, limit, gateOpen, schema, config, marker>>

Done ==
    /\ phase \in {"done", "lost"}
    /\ UNCHANGED vars

Next == Open \/ Rewrite \/ Replay \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"start", "opened", "rewritten", "done"}
    /\ schema \in Schemas
    /\ config \in Heads
    /\ mode \in {"debug", "safe", "fast", "small"}
    /\ limit \in Nat
    /\ replayed \in Seq(Nat)
    /\ gateOpen \in BOOLEAN
    /\ marker \in {"held", "lost"}

FuzzUsesSafe == mode = "safe"

FuzzBounded == (limit > 0) /\ (limit =< 1000000)

CorpusReplayed == phase = "done" => replayed = <<1, 2, 0>>

GateStaysInside == gateOpen = FALSE

JournalSchema == IF OldSchema THEN schema \in {1, 2, 4} ELSE schema \in {2, 4}

JournalAccepted == JournalSchema => schema \in {2, 4}

ConfigAccepted == (IF RelativeConfig THEN config # "empty" ELSE config = "slash") => config = "slash"

MarkerKept == marker = "held"
====
