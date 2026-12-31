---- MODULE FuzzSeeds ----
\* Models raw, checkFrames, checkFile, checkEntry and checkDir in zig/fuzz_corpus.zig
\* and gateRuns in build.zig.
\* Seeds 17 and 42 are moved into source. Limit is the buffer size of the fuzz test.
EXTENDS Naturals, Sequences

CONSTANTS LoseBytes, SwapOrder, Oversize, IgnoreName, IgnoreContent, IgnoreOther,
          RefusePlain, ScanOn, UngatedRun, LoseType

VARIABLES phase, seeds, stored, len, files, at, verdict, started

vars == <<phase, seeds, stored, len, files, at, verdict, started>>

Seeds == {<<17, 42>>, <<42, 17>>}
Limit == 4
Entries == {"text", "binaryname", "binarycontent", "other"}
Corpora == {<<a, b>> : a \in Entries, b \in Entries}
Runs == {1, 2}
Verdicts == {"none", "accepted", "binaryname", "binarycontent", "other"}

Judge(e) ==
    CASE e = "binaryname" -> IF IgnoreName THEN "accepted" ELSE e
      [] e = "binarycontent" -> IF IgnoreContent THEN "accepted" ELSE e
      [] e = "other" -> IF IgnoreOther THEN "accepted" ELSE e
      [] OTHER -> IF RefusePlain THEN "binarycontent" ELSE "accepted"

Holds(e) == files[1] = e \/ files[2] = e
Clean == files[1] = "text" /\ files[2] = "text"
FirstBad == IF files[1] # "text" THEN 1 ELSE 2

Init ==
    /\ phase = "move"
    /\ seeds \in Seeds
    /\ stored = <<>>
    /\ len = 0
    /\ files \in Corpora
    /\ at = 1
    /\ verdict = "none"
    /\ started = {}

Move ==
    /\ phase = "move"
    /\ phase' = IF LoseType THEN "lost" ELSE "scan"
    /\ stored' = IF LoseBytes THEN <<0, 0>>
                 ELSE IF SwapOrder THEN <<seeds[2], seeds[1]>>
                 ELSE seeds
    /\ len' = IF Oversize THEN Limit + 1 ELSE Limit
    /\ UNCHANGED <<seeds, files, at, verdict, started>>

Scan ==
    /\ phase = "scan"
    /\ at <= Len(files)
    /\ LET v == Judge(files[at]) IN
         IF v = "accepted"
           THEN /\ at' = at + 1
                /\ UNCHANGED <<phase, verdict>>
           ELSE IF ScanOn
             THEN /\ at' = at + 1
                  /\ verdict' = v
                  /\ UNCHANGED phase
             ELSE /\ phase' = "checked"
                  /\ verdict' = v
                  /\ UNCHANGED at
    /\ UNCHANGED <<seeds, stored, len, files, started>>

Scanned ==
    /\ phase = "scan"
    /\ at > Len(files)
    /\ phase' = "checked"
    /\ verdict' = IF verdict = "none" THEN "accepted" ELSE verdict
    /\ UNCHANGED <<seeds, stored, len, files, at, started>>

Start(r) ==
    /\ phase = "checked"
    /\ r \notin started
    /\ (verdict = "accepted" \/ (UngatedRun /\ r = 2))
    /\ started' = started \cup {r}
    /\ UNCHANGED <<phase, seeds, stored, len, files, at, verdict>>

Done ==
    /\ phase \in {"checked", "lost"}
    /\ UNCHANGED vars

Next == Move \/ Scan \/ Scanned \/ (\E r \in Runs : Start(r)) \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"move", "scan", "checked"}
    /\ seeds \in Seeds
    /\ Len(stored) \in {0, 2}
    /\ len \in 0..(Limit + 1)
    /\ files \in Corpora
    /\ at \in 1..3
    /\ verdict \in Verdicts
    /\ started \subseteq Runs

SeedsKept ==
    phase # "move" => {stored[i] : i \in 1..Len(stored)} = {seeds[i] : i \in 1..Len(seeds)}

OrderKept == phase # "move" => stored = seeds

SlicesFit == phase # "move" => len <= Limit

BinaryNameRefused == (phase = "checked" /\ Holds("binaryname")) => verdict # "accepted"

BinaryContentRefused == (phase = "checked" /\ Holds("binarycontent")) => verdict # "accepted"

OtherEntryRefused == (phase = "checked" /\ Holds("other")) => verdict # "accepted"

PlainCorpusAccepted == (phase = "checked" /\ Clean) => verdict = "accepted"

StopsAtFirstRefusal ==
    (phase = "checked" /\ ~Clean) => (at = FirstBad /\ verdict = files[FirstBad])

EveryRunGated == started # {} => (phase = "checked" /\ Clean)
====
