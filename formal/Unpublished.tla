---- MODULE Unpublished ----
\* Models unpublished and printUnpublished in zig/generations.zig.
EXTENDS FiniteSets

CONSTANTS AllowWrite, ListPublished, LosePhase

VARIABLES root, files, listed, phase

Names == {"r1", "r2", "r3", "r9"}

Published(s) == s \in {"complete", "rolled_back", "rolling_back"}

Unpublished(g) == g.onDisk /\ g.state # "" /\ ~Published(g.state)

Seed ==
    { [run |-> "r1", state |-> "failed", onDisk |-> TRUE],
      [run |-> "r2", state |-> "complete", onDisk |-> TRUE],
      [run |-> "r3", state |-> "built", onDisk |-> FALSE] }

SeedRoot == "seed"

vars == <<root, files, listed, phase>>

Init ==
    /\ root = SeedRoot
    /\ files = Seed
    /\ listed = Names \ Names
    /\ phase = "start"

List ==
    /\ phase = "start"
    /\ listed' = { g.run : g \in { h \in files : h.onDisk /\ h.state # "" /\ (ListPublished \/ ~Published(h.state)) } }
    /\ phase' = IF LosePhase THEN "lost" ELSE "done"
    /\ UNCHANGED <<root, files>>

Write ==
    /\ AllowWrite
    /\ phase = "done"
    /\ root' = "written"
    /\ files' = files \cup {[run |-> "r9", state |-> "failed", onDisk |-> TRUE]}
    /\ UNCHANGED <<listed, phase>>

Done ==
    /\ ~AllowWrite
    /\ phase = "done"
    /\ UNCHANGED vars

Lost ==
    /\ phase = "lost"
    /\ UNCHANGED vars

Next == List \/ Write \/ Done \/ Lost

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"start", "done"}
    /\ listed \subseteq Names
    /\ root \in {SeedRoot, "written"}

EveryListedIsUnpublished ==
    \A name \in listed :
        /\ \E g \in files : g.run = name /\ Unpublished(g)
        /\ \A g \in files : g.run = name => Unpublished(g)

WritesNothing ==
    /\ root = SeedRoot
    /\ files = Seed
====
