---- MODULE HeldOpen ----
\* Models writeHeld in src/dirseal.zig.
\* A read open waits on a readable FIFO.
\* A read open of a mode 000 FIFO returns EACCES.
\* O_PATH does not wait on a FIFO.
\* fgetxattr fails on an O_PATH descriptor, so that descriptor cannot load ACLs.
\* O_NOFOLLOW without O_PATH fails with ELOOP when the destination is a symlink.
EXTENDS Naturals

CONSTANTS Nonblock, KeepRegular, ReplaceFifo, FifoAsRegular, PathMode, PathOnly, RefuseSymlink

VARIABLES dest, readable, phase, kept

vars == <<dest, readable, phase, kept>>

Init ==
    /\ dest \in {"absent", "regular", "fifo", "symlink"}
    /\ readable \in BOOLEAN
    /\ phase = "inspect"
    /\ kept = FALSE

Open ==
    /\ phase = "inspect"
    /\ LET wait == dest = "fifo" /\ readable /\ ~Nonblock /\ ~PathMode /\ ~PathOnly
           denyFifo == dest = "fifo" /\ ~readable /\ ~PathMode /\ ~PathOnly
           denyReg == dest = "regular" /\ (~readable \/ PathOnly)
           refuseLink == dest = "symlink" /\ RefuseSymlink
       IN /\ phase' = IF wait THEN "blocked"
                      ELSE IF denyFifo \/ denyReg THEN "denied"
                      ELSE IF refuseLink THEN "refused"
                      ELSE "opened"
          /\ UNCHANGED <<dest, readable, kept>>

Classify ==
    /\ phase = "opened"
    /\ kept' = IF dest = "regular" /\ KeepRegular THEN TRUE
               ELSE IF dest = "fifo" /\ FifoAsRegular THEN TRUE
               ELSE FALSE
    /\ phase' = "classified"
    /\ UNCHANGED <<dest, readable>>

Publish ==
    /\ phase = "classified"
    /\ phase' = IF dest = "fifo" /\ ~ReplaceFifo THEN "refused" ELSE "published"
    /\ UNCHANGED <<dest, readable, kept>>

Done ==
    /\ phase \in {"published", "blocked", "denied", "refused"}
    /\ UNCHANGED vars

Next == Open \/ Classify \/ Publish \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ dest \in {"absent", "regular", "fifo", "symlink"}
    /\ readable \in BOOLEAN
    /\ phase \in {"inspect", "blocked", "denied", "opened", "classified", "refused", "published"}
    /\ kept \in BOOLEAN

OpenReturns == phase # "blocked"

RegularKeepsMetadata ==
    (phase \in {"classified", "published"} /\ dest = "regular") => kept

HeldWriteReturns == (dest # "symlink") => phase # "refused"

FifoIsOther ==
    (phase \in {"classified", "published", "refused"} /\ dest = "fifo") => ~kept

UnreadableFifoStays ==
    (dest = "fifo" /\ ~readable) => phase \in {"inspect", "denied"}

ReadableRegularReplaced ==
    (dest = "regular" /\ readable) => phase \in {"inspect", "opened", "classified", "published"}

SymlinkRefused ==
    (dest = "symlink" /\ phase \in {"opened", "classified", "published", "refused"}) => phase = "refused"
====
