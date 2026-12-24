---- MODULE ModeOrder ----
\* Models writeHeld and restoreFile in src/dirseal.zig.
\* write(2) clears the set-user-ID bit, and clears the set-group-ID bit when the group-execute bit is set, unless the process holds CAP_FSETID.
\* chown(2) clears those same bits.
\* The temporary file is created with mode 0o600 and opened for writing.
EXTENDS Naturals

CONSTANTS ModeAfterWrite

VARIABLES dest, recorded, current, phase

vars == <<dest, recorded, current, phase>>

Modes == {"600", "640", "750", "4640", "2750"}

ClearSetId(m) ==
    CASE m = "4640" -> "640"
      [] m = "2750" -> "750"
      [] OTHER -> m

Init ==
    /\ dest \in {"absent", "regular", "fifo"}
    /\ recorded \in {"640", "4640", "2750"}
    /\ current = "600"
    /\ phase = "created"

EarlyMode ==
    /\ phase = "created"
    /\ dest # "regular"
    /\ ~ModeAfterWrite
    /\ current' = recorded
    /\ phase' = "ready"
    /\ UNCHANGED <<dest, recorded>>

SkipEarly ==
    /\ phase = "created"
    /\ (dest = "regular" \/ ModeAfterWrite)
    /\ phase' = "ready"
    /\ UNCHANGED <<dest, recorded, current>>

Write ==
    /\ phase = "ready"
    /\ current' = ClearSetId(current)
    /\ phase' = "written"
    /\ UNCHANGED <<dest, recorded>>

Chown ==
    /\ phase = "written"
    /\ dest = "regular"
    /\ current' = ClearSetId(current)
    /\ phase' = "owned"
    /\ UNCHANGED <<dest, recorded>>

FinalMode ==
    /\ (phase = "owned" \/ (phase = "written" /\ dest # "regular" /\ ModeAfterWrite))
    /\ current' = recorded
    /\ phase' = "published"
    /\ UNCHANGED <<dest, recorded>>

SkipFinal ==
    /\ phase = "written"
    /\ dest # "regular"
    /\ ~ModeAfterWrite
    /\ phase' = "published"
    /\ UNCHANGED <<dest, recorded, current>>

Done ==
    /\ phase = "published"
    /\ UNCHANGED vars

Next == EarlyMode \/ SkipEarly \/ Write \/ Chown \/ FinalMode \/ SkipFinal \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ dest \in {"absent", "regular", "fifo"}
    /\ recorded \in {"640", "4640", "2750"}
    /\ current \in Modes
    /\ phase \in {"created", "ready", "written", "owned", "published"}

ModeKept == phase = "published" => current = recorded
====
