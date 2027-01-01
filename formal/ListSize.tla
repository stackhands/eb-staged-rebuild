---- MODULE ListSize ----
\* Models counts, Ledger.take, listedTotal and printSized in zig/listsize.zig,
\* and sizeOption in zig/main.zig.
\* OnMount is the clause shared by counts and enters: on the listed mount and not a mount root.
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS CountLinks, CountTwice, CountOtherMount, DropTotal, SizeWithoutFlag, ShortSIsSize, LoseType

VARIABLES entries, ledger, lines, total, shortS, phase

Kinds == {"reg", "dir", "link"}

Entry(k, i, s, m, r) == [kind |-> k, ino |-> i, size |-> s, mount |-> m, root |-> r]

\* A mount root on the listed mount. counts leaves it out, as enters leaves a mount-root directory out.
Pool ==
    { Entry("reg", 1, 3, TRUE, FALSE),
      Entry("reg", 2, 5, TRUE, FALSE),
      Entry("link", 3, 7, TRUE, FALSE),
      Entry("dir", 4, 9, TRUE, FALSE),
      Entry("reg", 5, 2, FALSE, FALSE),
      Entry("reg", 6, 4, TRUE, TRUE) }

OnMount(e) == e.mount /\ ~e.root

Counts(e) ==
    \/ /\ e.kind = "reg"
       /\ (CountOtherMount \/ OnMount(e))
    \/ /\ CountLinks
       /\ e.kind = "link"
       /\ OnMount(e)

RECURSIVE Ledger(_, _, _)
Ledger(es, i, seen) ==
    IF i > Len(es) THEN 0
    ELSE IF Counts(es[i]) /\ (CountTwice \/ es[i].ino \notin seen)
         THEN es[i].size + Ledger(es, i + 1, seen \cup {es[i].ino})
         ELSE Ledger(es, i + 1, seen)

Size(es) == Ledger(es, 1, {})

RECURSIVE Sum(_)
Sum(xs) == IF xs = <<>> THEN 0 ELSE Head(xs) + Sum(Tail(xs))

Line(withSize, text, bytes) ==
    IF withSize \/ SizeWithoutFlag THEN [text |-> text, sized |-> TRUE, bytes |-> bytes]
    ELSE [text |-> text, sized |-> FALSE, bytes |-> 0]

SizeOption(name) ==
    \/ name \in {"si", "siz", "size"}
    \/ (ShortSIsSize /\ name = "s")

Trees == { <<a, b, c>> : a \in Pool, b \in Pool, c \in Pool }

vars == <<entries, ledger, lines, total, shortS, phase>>

Init ==
    /\ entries \in Trees
    /\ ledger = <<>>
    /\ lines = <<>>
    /\ total = 0
    /\ shortS = FALSE
    /\ phase = "start"

Measure ==
    /\ phase = "start"
    /\ ledger' = << Size(entries), Size(SubSeq(entries, 2, 3)) >>
    /\ lines' = << Line(FALSE, "plain", Size(entries)), Line(TRUE, "sized", Size(entries)) >>
    /\ total' = (IF DropTotal THEN Size(entries) ELSE Sum(<< Size(entries), Size(SubSeq(entries, 2, 3)) >>))
    /\ shortS' = SizeOption("s")
    /\ phase' = (IF LoseType THEN "lost" ELSE "done")
    /\ UNCHANGED entries

Done ==
    /\ phase \in {"done", "lost"}
    /\ UNCHANGED vars

Next == Measure \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"start", "done"}
    /\ entries \in Trees
    /\ ledger \in Seq(Nat)
    /\ lines \in Seq([text : {"plain", "sized"}, sized : BOOLEAN, bytes : Nat])
    /\ total \in Nat
    /\ shortS \in BOOLEAN

LinkAddsNothing ==
    phase = "done" =>
        \A i \in 1..3 :
            (entries[i].kind = "link") =>
                (Size(entries) = Size(SubSeq(entries, 1, i - 1) \o SubSeq(entries, i + 1, 3)))

SecondNameCountedOnce ==
    (phase = "done" /\ entries[1].kind = "reg" /\ OnMount(entries[1])) =>
        (Size(<<entries[1], entries[1]>>) = Size(<<entries[1]>>))


OtherMountAddsNothing ==
    phase = "done" =>
        \A i \in 1..3 :
            (~OnMount(entries[i])) =>
                (Size(entries) = Size(SubSeq(entries, 1, i - 1) \o SubSeq(entries, i + 1, 3)))

TotalIsSumOfListed ==
    phase = "done" => total = ledger[1] + ledger[2]

PlainListingWithoutSize ==
    phase = "done" =>
        /\ lines[1].sized = FALSE
        /\ lines[2].sized = TRUE
        /\ lines[2].bytes = ledger[1]

ShortSStaysStateRoot ==
    phase = "done" =>
        /\ shortS = FALSE
        /\ SizeOption("si")
        /\ SizeOption("size")
====
