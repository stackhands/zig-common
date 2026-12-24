---- MODULE IntentOpen ----
\* Models loadIntent and swapDirectories in src/swap.zig.
\* open(2) without O_NONBLOCK waits on a FIFO.
\* O_PATH does not wait on a FIFO.
\* read(2) on an O_PATH descriptor fails with EBADF.
\* O_NOFOLLOW without O_PATH fails with ELOOP on a symlink.
EXTENDS Naturals

CONSTANTS OpenMode, RefuseFifo, ContinueAbsent, AcceptSymlink

VARIABLES intent, phase

vars == <<intent, phase>>

Init ==
    /\ intent \in {"absent", "regular", "fifo", "symlink"}
    /\ phase = "load"

Open ==
    /\ phase = "load"
    /\ phase' =
        IF intent = "absent" THEN (IF ContinueAbsent THEN "proceed" ELSE "refused")
        ELSE IF intent = "symlink" THEN (IF AcceptSymlink THEN "proceed" ELSE "refused")
        ELSE IF (intent = "fifo" /\ OpenMode = "blocking") THEN "blocked"
        ELSE IF (intent = "fifo" /\ RefuseFifo) THEN "refused"
        ELSE IF (intent = "fifo" /\ ~RefuseFifo) THEN "proceed"
        ELSE IF (intent = "regular" /\ OpenMode = "opath") THEN "refused"
        ELSE "proceed"
    /\ UNCHANGED intent

Swap ==
    /\ phase = "proceed"
    /\ phase' = "swapped"
    /\ UNCHANGED intent

Done ==
    /\ phase \in {"swapped", "refused", "blocked"}
    /\ UNCHANGED vars

Next == Open \/ Swap \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ intent \in {"absent", "regular", "fifo", "symlink"}
    /\ phase \in {"load", "proceed", "refused", "blocked", "swapped"}

IntentOpenReturns == phase # "blocked"

FifoIntentStops ==
    (intent = "fifo") => (phase # "proceed" /\ phase # "swapped")

AbsentContinues ==
    (intent = "absent") => (phase # "refused" /\ phase # "blocked")

RegularAccepted ==
    (intent = "regular" /\ phase \in {"proceed", "refused", "swapped", "blocked"})
        => (phase = "proceed" \/ phase = "swapped")

SymlinkIntentRefused ==
    (intent = "symlink") => (phase # "proceed" /\ phase # "swapped")
====
