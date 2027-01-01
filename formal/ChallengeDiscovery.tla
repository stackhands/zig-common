---- MODULE ChallengeDiscovery ----
\* Models challengePaths, requireConfigs and main in formal/comparator_check.zig.
\* A directory of three entries is scanned, the result is validated, and each
\* challenge found is built and then checked.
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS FindAll, SkipOthers, RefuseEmpty, NeedConfig, CheckAll, BuildFirst, LoseType

VARIABLES phase, kinds, at, found, built, checked

vars == <<phase, kinds, at, found, built, checked>>

Ids == 1..3
Kinds == {"json", "paired", "orphan", "other"}

OnDisk == {i \in Ids : kinds[i] \in {"json", "paired"}}
Orphans == {i \in Ids : kinds[i] = "orphan"}
Valid == OnDisk # {} /\ Orphans = {}

Init ==
    /\ phase = "scan"
    /\ kinds \in [Ids -> Kinds]
    /\ at = 1
    /\ found = {}
    /\ built = {}
    /\ checked = {}

Takes(i) ==
    IF kinds[i] \in {"json", "paired"} THEN (FindAll \/ i # 3)
    ELSE (kinds[i] = "other" /\ ~SkipOthers)

Scan ==
    /\ phase = "scan"
    /\ at <= 3
    /\ found' = IF Takes(at) THEN found \cup {at} ELSE found
    /\ at' = at + 1
    /\ UNCHANGED <<phase, kinds, built, checked>>

Validate ==
    /\ phase = "scan"
    /\ at > 3
    /\ phase' = IF LoseType THEN "lost"
                ELSE IF (found = {} /\ RefuseEmpty) \/ (Orphans # {} /\ NeedConfig) THEN "refused"
                ELSE "build"
    /\ at' = 1
    /\ UNCHANGED <<kinds, found, built, checked>>

Skip ==
    /\ phase = "build"
    /\ at <= 3
    /\ \/ at \notin found
       \/ (~CheckAll /\ at = 3)
    /\ at' = at + 1
    /\ UNCHANGED <<phase, kinds, found, built, checked>>

Build ==
    /\ phase = "build"
    /\ at <= 3
    /\ at \in found
    /\ CheckAll \/ at # 3
    /\ built' = IF BuildFirst THEN built \cup {at} ELSE built
    /\ phase' = "check"
    /\ UNCHANGED <<kinds, at, found, checked>>

Check ==
    /\ phase = "check"
    /\ checked' = checked \cup {at}
    /\ at' = at + 1
    /\ phase' = "build"
    /\ UNCHANGED <<kinds, found, built>>

Finish ==
    /\ phase = "build"
    /\ at > 3
    /\ phase' = "done"
    /\ UNCHANGED <<kinds, at, found, built, checked>>

Stop ==
    /\ phase \in {"done", "refused"}
    /\ UNCHANGED vars

Next == Scan \/ Validate \/ Skip \/ Build \/ Check \/ Finish \/ Stop

Spec == Init /\ [][Next]_vars

\* A scan makes progress whenever the checker can take a non-stuttering step.
\* The independent safety configurations still allow an arbitrary pause.
FairScan == Spec /\ WF_vars(Next)

EventuallyDecided ==
    <> (IF Valid THEN phase = "done" /\ checked = OnDisk /\ built = OnDisk
        ELSE phase = "refused")

TypeOK ==
    /\ phase \in {"scan", "build", "check", "done", "refused"}
    /\ kinds \in [Ids -> Kinds]
    /\ at \in 1..4
    /\ found \subseteq Ids
    /\ built \subseteq Ids
    /\ checked \subseteq Ids

AfterScan == phase \in {"build", "check", "done", "refused"}

EveryChallengeFound == AfterScan => OnDisk \subseteq found

OnlyChallengesFound == found \subseteq OnDisk

EmptyRefused == (OnDisk = {} /\ AfterScan) => phase = "refused"

OrphanRefused == (Orphans # {} /\ AfterScan) => phase = "refused"

CheckedEqualsDisk ==
    /\ checked \subseteq OnDisk
    /\ (Valid /\ AfterScan) => phase # "refused"
    /\ phase = "done" => checked = OnDisk

BuiltBeforeCheck ==
    /\ phase = "check" => at \in built
    /\ checked \subseteq built
====
