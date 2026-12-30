---- MODULE FuzzSeeds ----
\* Models raw, checkFile and checkDir in src/fuzz_corpus.zig and the corpus check in build.zig.
\* A seed moved into source keeps its bytes.
\* The corpus check refuses a binary name or binary content.
\* The library tests run only after the corpus check accepts every file.
EXTENDS Naturals, Sequences

CONSTANTS KeepBytes, CheckName, CheckContent, Gate, LoseType

VARIABLES phase, seed, stored, files, at, refused

vars == <<phase, seed, stored, files, at, refused>>

Payloads == {"empty", "text", "binary"}
Names == {"plain", "binary"}
Files == [name : Names, payload : Payloads]

Bad(f) == f.name = "binary" \/ f.payload = "binary"

Accepts(f) ==
    /\ (CheckName => f.name = "plain")
    /\ (CheckContent => f.payload # "binary")

Init ==
    /\ phase = "move"
    /\ seed \in Payloads
    /\ stored = "none"
    /\ \E a, b \in Files : files = <<a, b>>
    /\ at = 1
    /\ refused = FALSE

Move ==
    /\ phase = "move"
    /\ stored' = IF KeepBytes THEN seed ELSE "empty"
    /\ phase' = IF LoseType THEN "lost" ELSE "scan"
    /\ UNCHANGED <<seed, files, at, refused>>

Scan ==
    /\ phase = "scan"
    /\ at <= Len(files)
    /\ refused' = (refused \/ ~Accepts(files[at]))
    /\ at' = at + 1
    /\ UNCHANGED <<phase, seed, stored, files>>

Finish ==
    /\ phase = "scan"
    /\ at > Len(files)
    /\ phase' = IF (Gate /\ refused) THEN "stopped" ELSE "tests"
    /\ UNCHANGED <<seed, stored, files, at, refused>>

Done ==
    /\ phase \in {"stopped", "tests"}
    /\ UNCHANGED vars

Next == Move \/ Scan \/ Finish \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"move", "scan", "stopped", "tests"}
    /\ seed \in Payloads
    /\ stored \in Payloads \cup {"none"}
    /\ Len(files) = 2
    /\ \A i \in 1..Len(files) : files[i] \in Files
    /\ at \in 1..3
    /\ refused \in BOOLEAN

SeedKept == phase # "move" => stored = seed

BinaryNameRefused ==
    /\ at > Len(files)
    /\ \E i \in 1..Len(files) : files[i].name = "binary"
    => refused

BinaryContentRefused ==
    /\ at > Len(files)
    /\ \E i \in 1..Len(files) : files[i].payload = "binary"
    => refused

TestsAfterCleanCorpus ==
    phase = "tests" => \A i \in 1..Len(files) : ~Bad(files[i])
====
