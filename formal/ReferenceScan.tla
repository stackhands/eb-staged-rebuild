---- MODULE ReferenceScan ----
\* Models the chunked read in Stage.file in zig/verify.zig.
EXTENDS Naturals

CONSTANTS Limit, Chunk, RefuseExact, DropPartial, ClipShort

VARIABLES fileSize, offset, covered, partial, refused, done

vars == <<fileSize, offset, covered, partial, refused, done>>

Init ==
    /\ fileSize \in 0..(Limit + 1)
    /\ offset = 0
    /\ covered = 0
    /\ partial = FALSE
    /\ refused = FALSE
    /\ done = FALSE

Read ==
    /\ ~done
    /\ ~refused
    /\ offset < fileSize
    /\ LET n == IF offset + Chunk <= fileSize THEN Chunk ELSE fileSize - offset
           endOff == offset + n
           take == IF offset >= Limit THEN 0
                   ELSE IF endOff <= Limit THEN n
                   ELSE Limit - offset
           clip == IF ClipShort /\ fileSize < Limit /\ endOff >= fileSize /\ take > 0 THEN 1 ELSE 0
       IN
       /\ IF RefuseExact /\ fileSize = Limit /\ endOff >= Limit
          THEN /\ refused' = TRUE
               /\ done' = TRUE
               /\ UNCHANGED <<fileSize, offset, covered, partial>>
          ELSE /\ offset' = endOff
               /\ covered' = covered + take - clip
               /\ partial' = IF DropPartial THEN FALSE
                             ELSE partial \/ (fileSize > Limit /\ endOff > Limit)
               /\ refused' = FALSE
               /\ done' = (endOff >= fileSize)
               /\ UNCHANGED fileSize

Finish ==
    /\ ~done
    /\ ~refused
    /\ offset >= fileSize
    /\ done' = TRUE
    /\ UNCHANGED <<fileSize, offset, covered, partial, refused>>

Stop ==
    /\ done \/ refused
    /\ UNCHANGED vars

Next == Read \/ Finish \/ Stop

Spec == Init /\ [][Next]_vars

ExactLimitFullyCovered ==
    (done /\ fileSize = Limit) => (covered = fileSize /\ ~partial /\ ~refused)

OnePastIsPartial ==
    (done /\ fileSize = Limit + 1) => (covered = Limit /\ partial /\ ~refused)

ShorterIsWhole ==
    (done /\ fileSize < Limit) => (covered = fileSize /\ ~partial /\ ~refused)

====
