---- MODULE InuseHolders ----
\* Models holdLongFile, dieWithParent, lockScans and unlockScans in zig/inuse.zig and the hold action in tests/builders_child.zig.
\* Two test processes each take the lock, start a holder, scan, and release the lock.
\* Each holder keeps an overlong path that makes onTooLong keep every tree.
\* A process that holds the lock may be killed, and its holder then dies with it.
\* Outlive lets that holder live on and keep the lock, as holdLongCwd, holdXdev or holdDeepCwd would without dieWithParent.
\* HostSleep runs a program that exits when the host drops long paths.
EXTENDS Naturals

CONSTANTS HostSleep, ScanEarly, NoLock, KeepLock, Outlive, LoseType

VARIABLES hostDrops, phase, holder, owner, seen

vars == <<hostDrops, phase, holder, owner, seen>>

Procs == {1, 2}
Phases == {"idle", "held", "scanning", "scanned", "done", "killed"}
Holders == {"none", "forked", "execed", "running", "dead"}

Other(p) == 3 - p
Inside(p) == phase[p] \in {"held", "scanning", "scanned"}
Alive(p) == holder[p] \in {"forked", "execed", "running"}

Init ==
    /\ hostDrops \in BOOLEAN
    /\ phase = [p \in Procs |-> "idle"]
    /\ holder = [p \in Procs |-> "none"]
    /\ owner = 0
    /\ seen = [p \in Procs |-> "unread"]

Enter(p) ==
    /\ phase[p] = "idle"
    /\ NoLock \/ owner = 0
    /\ owner' = IF NoLock THEN owner ELSE p
    /\ phase' = [phase EXCEPT ![p] = "held"]
    /\ holder' = [holder EXCEPT ![p] = "forked"]
    /\ UNCHANGED <<hostDrops, seen>>

Exec(p) ==
    /\ holder[p] = "forked"
    /\ holder' = [holder EXCEPT ![p] = "execed"]
    /\ UNCHANGED <<hostDrops, phase, owner, seen>>

Start(p) ==
    /\ holder[p] = "execed"
    /\ holder' = [holder EXCEPT ![p] = IF HostSleep /\ hostDrops THEN "dead" ELSE "running"]
    /\ UNCHANGED <<hostDrops, phase, owner, seen>>

BeginScan(p) ==
    /\ phase[p] = "held"
    /\ ScanEarly \/ holder[p] \in {"running", "dead"}
    /\ phase' = [phase EXCEPT ![p] = "scanning"]
    /\ UNCHANGED <<hostDrops, holder, owner, seen>>

Read(p) ==
    /\ phase[p] = "scanning"
    /\ phase' = [phase EXCEPT ![p] = "scanned"]
    /\ seen' = [seen EXCEPT ![p] =
        IF Alive(Other(p)) THEN "foreign" ELSE IF Alive(p) THEN "own" ELSE "nothing"]
    /\ UNCHANGED <<hostDrops, holder, owner>>

Leave(p) ==
    /\ phase[p] = "scanned"
    /\ phase' = [phase EXCEPT ![p] = IF LoseType THEN "lost" ELSE "done"]
    /\ holder' = [holder EXCEPT ![p] = "none"]
    /\ owner' = IF KeepLock \/ NoLock THEN owner ELSE 0
    /\ UNCHANGED <<hostDrops, seen>>

Kill(p) ==
    /\ Inside(p)
    /\ phase' = [phase EXCEPT ![p] = "killed"]
    /\ holder' = [holder EXCEPT ![p] = IF Outlive THEN @ ELSE "dead"]
    /\ owner' = IF NoLock \/ (Outlive /\ Alive(p)) THEN owner ELSE 0
    /\ UNCHANGED <<hostDrops, seen>>

Done ==
    /\ \A p \in Procs : phase[p] \in {"done", "lost", "killed"}
    /\ UNCHANGED vars

Next ==
    \/ \E p \in Procs : Enter(p) \/ Exec(p) \/ Start(p) \/ BeginScan(p) \/ Read(p) \/ Leave(p) \/ Kill(p)
    \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ hostDrops \in BOOLEAN
    /\ owner \in {0, 1, 2}
    /\ \A p \in Procs :
        /\ phase[p] \in Phases
        /\ holder[p] \in Holders
        /\ seen[p] \in {"unread", "own", "foreign", "nothing"}

HolderAliveAtScan == \A p \in Procs : phase[p] = "scanning" => Alive(p)

ScanAfterStart == \A p \in Procs : phase[p] = "scanning" => holder[p] \in {"running", "dead"}

ScanSeesOnlyOwn == \A p \in Procs : seen[p] \in {"unread", "own"}

LockFreeWhenOutside == (\A p \in Procs : ~Inside(p)) => owner = 0

KilledHoldsNothing == \A p \in Procs : phase[p] = "killed" => ~Alive(p) /\ owner # p
====
