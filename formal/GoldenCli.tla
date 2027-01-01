---- MODULE GoldenCli ----
\* Models labelName, settle and versionShape in tests/golden_cli.zig, carries in tests/build_version.zig, and the prepare-ok counter in tests/golden_double.zig.
EXTENDS Naturals

CONSTANTS ReuseName, IgnoreCommit, AlwaysDiff, FreezeCount, LoseDiff

VARIABLES seen, name, diffs, forceSame, versionOk, commitOk, accepted, calls, count

vars == <<seen, name, diffs, forceSame, versionOk, commitOk, accepted, calls, count>>

Init ==
    /\ seen = 0
    /\ name = 0
    /\ diffs = 0
    /\ forceSame \in BOOLEAN
    /\ versionOk = FALSE
    /\ commitOk = FALSE
    /\ accepted = FALSE
    /\ calls = 0
    /\ count = 0

Settle ==
    /\ seen < 3
    /\ seen' = seen + 1
    /\ name' = IF ReuseName THEN 1 ELSE seen'
    /\ diffs' = IF LoseDiff THEN 4 ELSE IF AlwaysDiff \/ ~forceSame THEN diffs + 1 ELSE diffs
    /\ UNCHANGED <<forceSame, versionOk, commitOk, accepted, calls, count>>

Version ==
    /\ ~accepted
    /\ versionOk' \in BOOLEAN
    /\ commitOk' \in BOOLEAN
    /\ accepted' = (versionOk' /\ (commitOk' \/ IgnoreCommit))
    /\ UNCHANGED <<seen, name, diffs, forceSame, calls, count>>

PrepareOk ==
    /\ calls < 3
    /\ calls' = calls + 1
    /\ count' = IF FreezeCount THEN count ELSE count + 1
    /\ UNCHANGED <<seen, name, diffs, forceSame, versionOk, commitOk, accepted>>

Idle ==
    /\ seen = 3
    /\ calls = 3
    /\ UNCHANGED vars

Next == Settle \/ Version \/ PrepareOk \/ Idle

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ seen \in 0..3
    /\ name \in 0..3
    /\ diffs \in 0..3
    /\ forceSame \in BOOLEAN
    /\ versionOk \in BOOLEAN
    /\ commitOk \in BOOLEAN
    /\ accepted \in BOOLEAN
    /\ calls \in 0..3
    /\ count \in 0..3

NameFollowsCount == name = seen

VersionNeedsBoth == accepted => (versionOk /\ commitOk)

MatchKeepsCount ==
    /\ (forceSame => diffs = 0)
    /\ (~forceSame => diffs = seen)

CountAdvances == count = calls
====
