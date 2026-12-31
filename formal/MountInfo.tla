---- MODULE MountInfo ----
\* Models entries, holdingMount and devicePath in src/mountinfo.zig.
\* A table of three lines is parsed, a path of three components is normalized,
\* the parsed entries are scanned, and the location on the device is built.
EXTENDS Naturals, Sequences

CONSTANTS KeepDevice, NeedSeparator, ResolveUp, PreferDeep, PreferLater, JoinRoot, LoseType

VARIABLES phase, lines, table, at, path, walked, norm, best, result

vars == <<phase, lines, table, at, path, walked, norm, best, result>>

Targets == {<<>>, <<1>>, <<1, 2>>, <<2>>}
Parts == {0, 1, 2}

Line(i, t, s) == [id |-> i, device |-> 10 + i, root |-> <<20 + i>>, target |-> t, separated |-> s]

Covers(t, p) == Len(t) <= Len(p) /\ \A k \in 1..Len(t) : t[k] = p[k]

RECURSIVE Resolve(_)
Resolve(p) ==
    IF Len(p) = 0 THEN <<>>
    ELSE LET before == Resolve(SubSeq(p, 1, Len(p) - 1))
             last == p[Len(p)]
         IN IF last # 0 THEN Append(before, last)
            ELSE IF Len(before) = 0 THEN <<>> ELSE SubSeq(before, 1, Len(before) - 1)

Kept(i) == lines[i].separated

Beats(i, k) ==
    /\ Kept(k)
    /\ Covers(lines[k].target, Resolve(path))
    /\ \/ Len(lines[k].target) > Len(lines[i].target)
       \/ Len(lines[k].target) = Len(lines[i].target) /\ k > i

Expected ==
    {i \in 1..3 : Kept(i) /\ Covers(lines[i].target, Resolve(path)) /\ ~\E k \in 1..3 : Beats(i, k)}

Init ==
    /\ phase = "parse"
    /\ \E t1, t2, t3 \in Targets, s \in BOOLEAN :
          lines = <<Line(1, t1, TRUE), Line(2, t2, s), Line(3, t3, TRUE)>>
    /\ table = <<>>
    /\ at = 1
    /\ \E a, b, c \in Parts : path = <<a, b, c>>
    /\ walked = 1
    /\ norm = <<>>
    /\ best = 0
    /\ result = [device |-> 0, where |-> <<>>]

Parse ==
    /\ phase = "parse"
    /\ at <= 3
    /\ LET l == lines[at]
           e == [id |-> l.id, device |-> IF KeepDevice THEN l.device ELSE 0, root |-> l.root, target |-> l.target]
       IN table' = IF (l.separated \/ ~NeedSeparator) THEN Append(table, e) ELSE table
    /\ at' = at + 1
    /\ UNCHANGED <<phase, lines, path, walked, norm, best, result>>

StartWalk ==
    /\ phase = "parse"
    /\ at > 3
    /\ phase' = IF LoseType THEN "lost" ELSE "walk"
    /\ at' = 1
    /\ UNCHANGED <<lines, table, path, walked, norm, best, result>>

Walk ==
    /\ phase = "walk"
    /\ walked <= 3
    /\ LET p == path[walked] IN
       norm' = IF p # 0 THEN Append(norm, p)
               ELSE IF ~ResolveUp \/ Len(norm) = 0 THEN norm
               ELSE SubSeq(norm, 1, Len(norm) - 1)
    /\ walked' = walked + 1
    /\ UNCHANGED <<phase, lines, table, at, path, best, result>>

StartScan ==
    /\ phase = "walk"
    /\ walked > 3
    /\ phase' = "scan"
    /\ UNCHANGED <<lines, table, at, path, walked, norm, best, result>>

Deeper(new, old) ==
    IF ~PreferDeep THEN TRUE
    ELSE IF PreferLater THEN new >= old ELSE new > old

Scan ==
    /\ phase = "scan"
    /\ at <= Len(table)
    /\ LET t == table[at].target IN
       best' = IF Covers(t, norm) /\ (best = 0 \/ Deeper(Len(t), Len(table[best].target)))
               THEN at ELSE best
    /\ at' = at + 1
    /\ UNCHANGED <<phase, lines, table, path, walked, norm, result>>

Finish ==
    /\ phase = "scan"
    /\ at > Len(table)
    /\ phase' = "done"
    /\ IF best = 0 THEN UNCHANGED result
       ELSE LET e == table[best]
                rest == SubSeq(norm, Len(e.target) + 1, Len(norm))
            IN result' = [device |-> e.device, where |-> IF JoinRoot THEN e.root \o rest ELSE rest]
    /\ UNCHANGED <<lines, table, at, path, walked, norm, best>>

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == Parse \/ StartWalk \/ Walk \/ StartScan \/ Scan \/ Finish \/ Done

Spec == Init /\ [][Next]_vars

Chosen == IF best = 0 THEN 0 ELSE table[best].id

TypeOK ==
    /\ phase \in {"parse", "walk", "scan", "done"}
    /\ Len(lines) = 3
    /\ Len(table) <= 3
    /\ at \in 1..4
    /\ Len(path) = 3
    /\ walked \in 1..4
    /\ Len(norm) <= 3
    /\ best \in 0..Len(table)

DeviceKept == \A k \in 1..Len(table) : table[k].device = lines[table[k].id].device

SeparatorNeeded == \A k \in 1..Len(table) : Kept(table[k].id)

UpResolved == phase \in {"scan", "done"} => norm = Resolve(path)

DeepestChosen ==
    (phase = "done" /\ Chosen # 0) =>
        \A i \in Expected : Len(lines[Chosen].target) = Len(lines[i].target)

LaterChosen ==
    (phase = "done" /\ Chosen # 0) =>
        \A i \in Expected : Len(lines[Chosen].target) = Len(lines[i].target) => Chosen = i

RootJoined ==
    phase = "done" =>
        IF Expected = {} THEN best = 0
        ELSE /\ Chosen \in Expected
             /\ result.device = lines[Chosen].device
             /\ result.where = lines[Chosen].root \o SubSeq(Resolve(path), Len(lines[Chosen].target) + 1, Len(Resolve(path)))
====
