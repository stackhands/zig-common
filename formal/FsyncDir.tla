---- MODULE FsyncDir ----
\* Models fsyncDir in src/atomic.zig.
\* O_DIRECTORY returns ENOTDIR for a FIFO.
\* O_NONBLOCK returns on a FIFO.
EXTENDS Naturals

CONSTANTS Directory, Nonblock, SyncDirectory

VARIABLES node, phase

vars == <<node, phase>>

Init ==
    /\ node \in {"directory", "fifo"}
    /\ phase = "open"

Open ==
    /\ phase = "open"
    /\ phase' = IF node = "directory" THEN
                    IF SyncDirectory THEN "synced" ELSE "skipped"
                ELSE IF Directory THEN "notDir"
                ELSE IF Nonblock THEN "opened"
                ELSE "blocked"
    /\ UNCHANGED node

Done ==
    /\ phase \in {"synced", "skipped", "notDir", "opened", "blocked"}
    /\ UNCHANGED vars

Next == Open \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ node \in {"directory", "fifo"}
    /\ phase \in {"open", "synced", "skipped", "notDir", "opened", "blocked"}

OpenReturns == phase # "blocked"

FifoRefused ==
    (node = "fifo" /\ phase # "open") => phase = "notDir"

DirectorySynced ==
    (node = "directory" /\ phase # "open") => phase = "synced"
====
