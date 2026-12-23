---- MODULE RecoverBuffer ----
\* Models recoverTree, sweepReady, namesOnInode and linksInTree
\* in src/relocate.zig.
EXTENDS Naturals, Sequences

CONSTANTS CopyName, ReuseBuffer

VARIABLES
    buf,
    phase,
    step,
    recorded,
    listed,
    buffers

vars == <<buf, phase, step, recorded, listed, buffers>>

Name1 == "nest"
Name2 == "leaf"
Phases == {"sweep", "names", "links", "sweep2"}

Init ==
    /\ buf = "none"
    /\ phase = "sweep"
    /\ step = "open"
    /\ recorded = <<>>
    /\ listed = <<>>
    /\ buffers = 0

Open ==
    /\ phase \in Phases
    /\ step = "open"
    /\ buf' = Name1
    /\ buffers' = IF ReuseBuffer /\ buffers > 0 THEN buffers ELSE buffers + 1
    /\ step' = "first"
    /\ UNCHANGED <<phase, recorded, listed>>

RecordFirst ==
    /\ phase \in Phases
    /\ step = "first"
    /\ recorded' = Append(recorded, [owned |-> CopyName, name |-> buf])
    /\ listed' = Append(listed, buf)
    /\ step' = "refill"
    /\ UNCHANGED <<buf, phase, buffers>>

Refill ==
    /\ phase \in Phases
    /\ step = "refill"
    /\ buf' = Name2
    /\ step' = "second"
    /\ UNCHANGED <<phase, recorded, listed, buffers>>

RecordSecond ==
    /\ phase \in Phases
    /\ step = "second"
    /\ recorded' = Append(recorded, [owned |-> CopyName, name |-> buf])
    /\ listed' = Append(listed, buf)
    /\ step' = "advance"
    /\ UNCHANGED <<buf, phase, buffers>>

NextPhase(p) ==
    CASE p = "sweep" -> "names"
      [] p = "names" -> "links"
      [] p = "links" -> "sweep2"
      [] p = "sweep2" -> "done"

Advance ==
    /\ phase \in Phases
    /\ step = "advance"
    /\ phase' = NextPhase(phase)
    /\ step' = IF phase' = "done" THEN "done" ELSE "open"
    /\ UNCHANGED <<buf, recorded, listed, buffers>>

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == Open \/ RecordFirst \/ Refill \/ RecordSecond \/ Advance \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ buf \in {"none", Name1, Name2}
    /\ buffers \in 0..8
    /\ phase \in (Phases \cup {"done"})
    /\ step \in {"open", "first", "refill", "second", "advance", "done"}

Read(h) == IF h.owned THEN h.name ELSE buf

RecordedNameStays ==
    \A k \in DOMAIN recorded : Read(recorded[k]) = listed[k]

OneBuffer == buffers <= 1
====
