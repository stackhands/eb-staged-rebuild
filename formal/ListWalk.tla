---- MODULE ListWalk ----
\* Models the arena of treeBytes in zig/listsize.zig.
EXTENDS Naturals, Sequences

CONSTANTS KeepWalk, LoseType

VARIABLES walks, next, held, open

vars == <<walks, next, held, open>>

Walks == { <<a, b, c>> : a \in 0..2, b \in 0..2, c \in 0..2 }

Init ==
    /\ walks \in Walks
    /\ next = 1
    /\ held = 0
    /\ open = FALSE

Open ==
    /\ ~open
    /\ next <= Len(walks)
    /\ held' = held + walks[next]
    /\ open' = TRUE
    /\ UNCHANGED <<walks, next>>

Close ==
    /\ open
    /\ held' = IF KeepWalk THEN held ELSE 0
    /\ open' = FALSE
    /\ next' = IF LoseType THEN Len(walks) + 2 ELSE next + 1
    /\ UNCHANGED walks

Done ==
    /\ ~open
    /\ next > Len(walks)
    /\ UNCHANGED vars

Next == Open \/ Close \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ walks \in Walks
    /\ next \in 1..(Len(walks) + 1)
    /\ held \in Nat
    /\ open \in BOOLEAN

FinishedWalksLeaveNoLedger ==
    ~open => held = 0
====
