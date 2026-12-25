---- MODULE CanonicalPath ----
\* Models canonical and absolute in tests/golden_cli.zig.
EXTENDS Naturals

CONSTANTS CopyMissing, CopyFound, LoseHeld

Names == {"TOOL_BIN", "GOLDEN_REPO", "GOLDEN_DOUBLE"}

VARIABLES phase, name, found, held, envBytes, arenaBytes, original

vars == <<phase, name, found, held, envBytes, arenaBytes, original>>

HeldText == IF held = "env" THEN envBytes ELSE arenaBytes

Init ==
    /\ phase = "start"
    /\ name \in Names
    /\ found \in BOOLEAN
    /\ held = "env"
    /\ original = "missing-path"
    /\ envBytes = original
    /\ arenaBytes = ""

Absolute ==
    /\ phase = "start"
    /\ phase' = "absolute"
    /\ UNCHANGED <<name, found, held, envBytes, arenaBytes, original>>

Canonical ==
    /\ phase = "absolute"
    /\ phase' = "canonical"
    /\ IF LoseHeld
         THEN /\ held' = "lost"
              /\ UNCHANGED arenaBytes
         ELSE IF (IF found THEN CopyFound ELSE CopyMissing)
         THEN /\ arenaBytes' = HeldText
              /\ held' = "arena"
         ELSE UNCHANGED <<arenaBytes, held>>
    /\ UNCHANGED <<name, found, envBytes, original>>

Put ==
    /\ phase = "canonical"
    /\ phase' = "put"
    /\ envBytes' = IF held = "env" THEN "freed" ELSE HeldText
    /\ UNCHANGED <<name, found, held, arenaBytes, original>>

Idle ==
    /\ phase = "put"
    /\ UNCHANGED vars

Next == Absolute \/ Canonical \/ Put \/ Idle

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"start", "absolute", "canonical", "put"}
    /\ name \in Names
    /\ found \in BOOLEAN
    /\ held \in {"env", "arena"}
    /\ envBytes \in {"missing-path", "freed"}
    /\ arenaBytes \in {"", "missing-path"}
    /\ original = "missing-path"

MissingPathKeepsText == (phase = "put" /\ ~found) => HeldText = original

MissingPathIsArenaOwned == (phase \in {"canonical", "put"} /\ ~found) => held = "arena"

ExistingPathIsArenaOwned == (phase \in {"canonical", "put"} /\ found) => held = "arena"
====
