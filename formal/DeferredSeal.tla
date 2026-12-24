---- MODULE DeferredSeal ----
\* Models the deferred window cache in src/relocate.zig.
\* openWritable holds a read-only parent before armWith arms a child.
\* prepareParent seals that parent at once when the child is reached first.
EXTENDS Naturals

CONSTANTS HoldParent

VARIABLES order, phase, chmods, flushes

vars == <<order, phase, chmods, flushes>>

Init ==
    /\ order \in {"parentFirst", "childFirst"}
    /\ phase = "start"
    /\ chmods = 0
    /\ flushes = 0

Seal ==
    /\ phase = "start"
    /\ IF order = "parentFirst" \/ HoldParent THEN
         /\ chmods' = 4
         /\ flushes' = 0
       ELSE
         /\ chmods' = 6
         /\ flushes' = 2
    /\ phase' = "done"
    /\ UNCHANGED order

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == Seal \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ order \in {"parentFirst", "childFirst"}
    /\ phase \in {"start", "done"}
    /\ chmods \in 0..6
    /\ flushes \in 0..2

SealedOnce ==
    phase = "done" => chmods = 4

NoEarlyFlush ==
    phase = "done" => flushes = 0
====
