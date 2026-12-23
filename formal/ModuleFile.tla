---- MODULE ModuleFile ----
\* Models readModuleChunks in zig/verify.zig.
EXTENDS Naturals, Sequences

CONSTANTS Limit, Chunk, DropScan, RefuseExact, AcceptPast, IgnoreLimit, Reread, LosePhase

VARIABLES file, pos, total, hashed, scanned, phase

vars == <<file, pos, total, hashed, scanned, phase>>

Files == {<<>>, <<1>>, <<1, 2>>, <<1, 2, 3>>, <<1, 2, 3, 4>>, <<1, 2, 3, 4, 5>>}

Init ==
    /\ file \in Files
    /\ pos = 0
    /\ total = 0
    /\ hashed = <<>>
    /\ scanned = <<>>
    /\ phase = "reading"

Read ==
    /\ phase = "reading"
    /\ pos < Len(file)
    /\ LET n == IF Len(file) - pos < Chunk THEN Len(file) - pos ELSE Chunk
           hashFrom == IF Reread THEN 1 ELSE pos + 1
           hashChunk == SubSeq(file, hashFrom, hashFrom + n - 1)
           scanChunk == IF DropScan THEN <<>> ELSE SubSeq(file, pos + 1, pos + n)
       IN
       IF RefuseExact /\ Len(file) = Limit /\ pos + n >= Limit
          THEN /\ phase' = "refused"
               /\ UNCHANGED <<file, pos, total, hashed, scanned>>
          ELSE IF ~IgnoreLimit /\ total + n > Limit
          THEN /\ phase' = IF AcceptPast THEN "done" ELSE "refused"
               /\ UNCHANGED <<file, pos, total, hashed, scanned>>
          ELSE /\ pos' = pos + n
               /\ total' = total + n
               /\ hashed' = hashed \o hashChunk
               /\ scanned' = scanned \o scanChunk
               /\ phase' = IF LosePhase THEN "lost" ELSE "reading"
               /\ UNCHANGED file

Finish ==
    /\ phase = "reading"
    /\ pos >= Len(file)
    /\ phase' = "done"
    /\ UNCHANGED <<file, pos, total, hashed, scanned>>

Stop ==
    /\ phase \in {"done", "refused"}
    /\ UNCHANGED vars

Next == Read \/ Finish \/ Stop

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ file \in Files
    /\ pos \in 0..5
    /\ total \in 0..5
    /\ phase \in {"reading", "done", "refused"}

HashedIsPrefix == hashed = SubSeq(file, 1, pos)

ScannedIsPrefix == scanned = SubSeq(file, 1, pos)

WithinLimit == total <= Limit

ExactLimitAccepted ==
    (Len(file) = Limit /\ phase \in {"done", "refused"}) =>
        (phase = "done" /\ total = Limit /\ hashed = file /\ scanned = file)

OnePastRefused ==
    (Len(file) = Limit + 1 /\ phase \in {"done", "refused"}) =>
        (phase = "refused" /\ total <= Limit /\ hashed = SubSeq(file, 1, total) /\ scanned = hashed)

====
