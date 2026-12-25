---- MODULE HarnessGate ----
\* Models staysRelative and joinsInside in src/fuzz_paths_test.zig.
\* openat ignores the directory for an absolute path.
\* Joining a path onto the scratch root keeps a leading slash inside that root.
EXTENDS Naturals

CONSTANTS Gate, LoseType

VARIABLES site, kind, phase, escaped

vars == <<site, kind, phase, escaped>>

Escapes ==
    \/ kind = "climb"
    \/ /\ site = "descriptor"
       /\ kind = "absolute"

Init ==
    /\ site \in {"descriptor", "joined"}
    /\ kind \in {"absolute", "climb", "inside"}
    /\ phase = "start"
    /\ escaped = FALSE

Open ==
    /\ phase = "start"
    /\ phase' = IF LoseType THEN "lost" ELSE IF (Gate /\ Escapes) THEN "refused" ELSE "opened"
    /\ escaped' = (~Gate /\ Escapes)
    /\ UNCHANGED <<site, kind>>

Done ==
    /\ phase # "start"
    /\ UNCHANGED vars

Next == Open \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ site \in {"descriptor", "joined"}
    /\ kind \in {"absolute", "climb", "inside"}
    /\ phase \in {"start", "refused", "opened"}
    /\ escaped \in BOOLEAN

HarnessStaysInside == phase = "opened" => ~escaped
====
