---- MODULE UnpublishedPrefix ----
\* Models listShowsNewOptions in zig/main.zig.
\* form is --state-root, a unique prefix of it, or --state-root=VALUE.
\* next is the token after that option, and after is the token that follows next.
\* helpPrefix and unpublishedPrefix are unique prefixes of --help and --unpublished.
EXTENDS FiniteSets

CONSTANTS ExactStateRoot, EqualsTakesNext, ExactOptionsOnly

VARIABLES phase, form, next, after, shows

vars == <<phase, form, next, after, shows>>

Init ==
    /\ phase = "scan"
    /\ form \in {"exact", "prefix", "equals"}
    /\ next \in {"help", "unpublished", "helpPrefix", "unpublishedPrefix", "value"}
    /\ after \in {"none", "help"}
    /\ shows = FALSE

Consumes ==
    \/ form = "exact"
    \/ (form = "prefix" /\ ~ExactStateRoot)
    \/ (form = "equals" /\ EqualsTakesNext)

ShowsNew(tok) ==
    \/ tok \in {"help", "unpublished"}
    \/ (tok \in {"helpPrefix", "unpublishedPrefix"} /\ ~ExactOptionsOnly)

Scan ==
    /\ phase = "scan"
    /\ phase' = "done"
    /\ shows' =
        IF Consumes THEN after = "help"
        ELSE IF ShowsNew(next) THEN TRUE
        ELSE after = "help"
    /\ UNCHANGED <<form, next, after>>

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == Scan \/ Done

Spec == Init /\ [][Next]_vars

PrefixTakesNextToken ==
    phase = "done" =>
        /\ (form \in {"exact", "prefix"} /\ next \in {"help", "unpublished"} /\ after = "none") => ~shows
        /\ (form \in {"exact", "prefix"} /\ next = "value" /\ after = "help") => shows

EqualsKeepsNextOption ==
    (phase = "done" /\ form = "equals" /\ next \in {"help", "unpublished"}) => shows

OptionPrefixShowsNew ==
    (phase = "done" /\ form = "equals" /\ next \in {"helpPrefix", "unpublishedPrefix"}) => shows
====
