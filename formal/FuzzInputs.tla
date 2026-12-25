---- MODULE FuzzInputs ----
\* Models the fuzz build step and the properties the fuzz tests check.
\* The fuzz step runs in safe optimization with a bounded limit.
\* gunzip undoes gzip, normPath is idempotent, and a walk beneath a root
\* stays beneath it.
EXTENDS Naturals, Sequences

CONSTANTS Mode, Limit, GzipKeeps, NormDrops, RefuseUp, ReplayEmpty, LoseType

VARIABLES phase, payload, archive, path, walked, replayed, mode, limit

vars == <<phase, payload, archive, path, walked, replayed, mode, limit>>

Payloads == {"empty", "one", "two"}
Parts == {"dot", "dotdot", "a", "b"}
Steps == {"down", "up", "here"}

PushPart(stack, p) ==
    IF p = "dot" THEN stack
    ELSE IF p = "dotdot" THEN
        IF (stack = <<>> \/ stack[Len(stack)] = "dotdot") THEN Append(stack, "dotdot")
        ELSE SubSeq(stack, 1, Len(stack) - 1)
    ELSE Append(stack, p)

RECURSIVE NormFrom(_, _)
NormFrom(parts, i) ==
    IF i = 0 THEN <<>>
    ELSE PushPart(NormFrom(parts, i - 1), parts[i])

Norm(parts) == IF NormDrops THEN (IF parts = <<>> THEN <<>> ELSE SubSeq(parts, 2, Len(parts))) ELSE NormFrom(parts, Len(parts))

RECURSIVE WalkFrom(_, _)
WalkFrom(steps, i) ==
    IF i = 0 THEN [ok |-> TRUE, depth |-> 0]
    ELSE
        LET prev == WalkFrom(steps, i - 1)
            s == steps[i]
        IN IF ~prev.ok THEN prev
           ELSE IF s = "down" THEN [ok |-> TRUE, depth |-> prev.depth + 1]
           ELSE IF s = "here" THEN prev
           ELSE IF RefuseUp THEN [ok |-> FALSE, depth |-> prev.depth]
           ELSE [ok |-> TRUE, depth |-> IF prev.depth = 0 THEN 0 ELSE prev.depth - 1]

RECURSIVE EscapesFrom(_, _)
EscapesFrom(steps, i) ==
    IF i = 0 THEN [escaped |-> FALSE, depth |-> 0]
    ELSE
        LET prev == EscapesFrom(steps, i - 1)
            s == steps[i]
        IN IF s = "down" THEN [escaped |-> prev.escaped, depth |-> prev.depth + 1]
           ELSE IF s = "here" THEN prev
           ELSE [escaped |-> prev.escaped \/ prev.depth = 0, depth |-> IF prev.depth = 0 THEN 0 ELSE prev.depth - 1]

Init ==
    /\ phase = "start"
    /\ payload \in Payloads
    /\ archive = [payload |-> "empty", intact |-> FALSE]
    /\ path \in UNION { [1..n -> Parts] : n \in 0..3 }
    /\ walked \in UNION { [1..n -> Steps] : n \in 0..3 }
    /\ replayed = <<>>
    /\ mode = Mode
    /\ limit = Limit

Compress ==
    /\ phase = "start"
    /\ archive' = [payload |-> IF GzipKeeps THEN payload ELSE "empty", intact |-> TRUE]
    /\ phase' = IF LoseType THEN "lost" ELSE "compressed"
    /\ UNCHANGED <<payload, path, walked, replayed, mode, limit>>

Replay ==
    /\ phase = "compressed"
    /\ replayed' = IF ReplayEmpty THEN <<1, 2, 0>> ELSE <<1, 2>>
    /\ phase' = "done"
    /\ UNCHANGED <<payload, archive, path, walked, mode, limit>>

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == Compress \/ Replay \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"start", "compressed", "done"}
    /\ payload \in Payloads

FuzzUsesSafe == mode = "safe"

FuzzBounded == limit > 0 /\ limit =< 1000000

GzipRoundTrip == phase # "start" => (archive.intact /\ archive.payload = payload)

NormIdempotent == Norm(Norm(path)) = Norm(path)

BeneathInside == WalkFrom(walked, Len(walked)).ok => ~EscapesFrom(walked, Len(walked)).escaped

CorpusReplayed == phase = "done" => replayed = <<1, 2, 0>>
====
