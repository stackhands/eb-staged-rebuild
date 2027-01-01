---- MODULE ReadHashed ----
\* Models readHashed in zig/run.zig.
EXTENDS Integers, Sequences

CONSTANTS KeepSameBytes, EnforceLimit, DropUnkept, ReadInOrder, LosePhase

VARIABLES
    keep,
    file,
    pos,
    total,
    hashed,
    retained,
    phase

vars == <<keep, file, pos, total, hashed, retained, phase>>

Chunk == 2
Limit == 3
Files == {<<>>, <<1>>, <<1, 2>>, <<1, 2, 3>>, <<1, 2, 3, 4>>}

Init ==
    /\ keep \in BOOLEAN
    /\ file \in Files
    /\ pos = 0
    /\ total = 0
    /\ hashed = <<>>
    /\ retained = <<>>
    /\ phase = "reading"

ReadChunk ==
    /\ phase = "reading"
    /\ pos < Len(file)
    /\ LET n == IF Len(file) - pos < Chunk THEN Len(file) - pos ELSE Chunk
            chunk == IF ReadInOrder THEN SubSeq(file, pos + 1, pos + n) ELSE SubSeq(file, 1, n)
        IN IF EnforceLimit /\ total + n > Limit
           THEN /\ phase' = "refused"
                /\ UNCHANGED <<keep, file, pos, total, hashed, retained>>
           ELSE /\ phase' = "reading"
                /\ pos' = pos + n
                /\ total' = total + n
                /\ hashed' = hashed \o chunk
                /\ retained' = IF ~keep THEN (IF DropUnkept THEN retained ELSE retained \o chunk)
                               ELSE IF KeepSameBytes THEN retained \o chunk
                               ELSE retained
                /\ UNCHANGED <<keep, file>>

EndOfFile ==
    /\ phase = "reading"
    /\ pos = Len(file)
    /\ phase' = IF LosePhase THEN "lost" ELSE "done"
    /\ UNCHANGED <<keep, file, pos, total, hashed, retained>>

Done ==
    /\ phase \in {"done", "refused"}
    /\ UNCHANGED vars

Next == ReadChunk \/ EndOfFile \/ Done

Spec == Init /\ [][Next]_vars

\* A continuously enabled step eventually runs. Safety also holds during stalls.
Completion == <>(phase \in {"done", "refused"})
FairCompletion == WF_vars(Next) => Completion

TypeOK ==
    /\ keep \in BOOLEAN
    /\ file \in Files
    /\ pos \in 0..4
    /\ total \in 0..4
    /\ phase \in {"reading", "refused", "done"}

RetainedEqualsHashed == keep => retained = hashed

DroppedWhenNotKept == ~keep => retained = <<>>

WithinLimit == total <= Limit

HashedIsPrefix == hashed = SubSeq(file, 1, pos) /\ total = pos
====
