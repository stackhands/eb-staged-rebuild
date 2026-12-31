---- MODULE CaptureFiles ----
\* Models openCaptureFile, readCapture and captureList in zig/main.zig.
\* Two processes each open a capture file, write two values, read the file and close it.
\* SharedFile sends both processes to file 1, as the fixed path did.
EXTENDS Naturals, Sequences

CONSTANTS SharedFile, SpillWrite, PrependWrite, CloseBoth, LoseType

VARIABLES phase, out, file, isOpen, got

vars == <<phase, out, file, isOpen, got>>

Procs == {1, 2}
Outputs == {<<3, 9>>, <<7, 4>>}
Phases == {"idle", "opened", "half", "written", "read", "closed"}

FileOf(p) == IF SharedFile THEN 1 ELSE p
Other(p) == 3 - p

Init ==
    /\ phase = [p \in Procs |-> "idle"]
    /\ out \in [Procs -> Outputs]
    /\ file = [f \in Procs |-> <<>>]
    /\ isOpen = [f \in Procs |-> FALSE]
    /\ got = [p \in Procs |-> <<>>]

Open(p) ==
    /\ phase[p] = "idle"
    /\ phase' = [phase EXCEPT ![p] = "opened"]
    /\ file' = [file EXCEPT ![FileOf(p)] = <<>>]
    /\ isOpen' = [isOpen EXCEPT ![FileOf(p)] = TRUE]
    /\ UNCHANGED <<out, got>>

Add(s, v) == IF PrependWrite THEN <<v>> \o s ELSE Append(s, v)

Write(p, i, from, to) ==
    /\ phase[p] = from
    /\ phase' = [phase EXCEPT ![p] = to]
    /\ file' = [f \in Procs |-> IF f = FileOf(p) \/ SpillWrite THEN Add(file[f], out[p][i]) ELSE file[f]]
    /\ UNCHANGED <<out, isOpen, got>>

Read(p) ==
    /\ phase[p] = "written"
    /\ phase' = [phase EXCEPT ![p] = "read"]
    /\ got' = [got EXCEPT ![p] = file[FileOf(p)]]
    /\ UNCHANGED <<out, file, isOpen>>

Close(p) ==
    /\ phase[p] = "read"
    /\ phase' = [phase EXCEPT ![p] = IF LoseType THEN "lost" ELSE "closed"]
    /\ isOpen' = [f \in Procs |-> IF f = FileOf(p) \/ CloseBoth THEN FALSE ELSE isOpen[f]]
    /\ UNCHANGED <<out, file, got>>

Done ==
    /\ \A p \in Procs : phase[p] \in {"closed", "lost"}
    /\ UNCHANGED vars

Next ==
    \/ \E p \in Procs :
        \/ Open(p)
        \/ Write(p, 1, "opened", "half")
        \/ Write(p, 2, "half", "written")
        \/ Read(p)
        \/ Close(p)
    \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ \A p \in Procs :
        /\ phase[p] \in Phases
        /\ out[p] \in Outputs
        /\ isOpen[p] \in BOOLEAN
        /\ Len(file[p]) <= 4
        /\ Len(got[p]) <= 4

\* What process p has written so far.
Written(p) ==
    CASE phase[p] \in {"idle", "opened"} -> <<>>
      [] phase[p] = "half" -> <<out[p][1]>>
      [] OTHER -> out[p]

Finished(p) == phase[p] \in {"read", "closed"}

OwnOutputOnly == \A p \in Procs : Finished(p) => got[p] = out[p]

ContentIsOwn == \A p \in Procs : file[FileOf(p)] = Written(p)

OrderKept ==
    \A p \in Procs :
        (Finished(p) /\ Len(got[p]) = 2) => (got[p][1] = out[p][1] /\ got[p][2] = out[p][2])

OpenUntilClosed ==
    \A p \in Procs : isOpen[FileOf(p)] = (phase[p] \in {"opened", "half", "written", "read"})
====
