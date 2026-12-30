---- MODULE FrontDoor ----
\* Models parseCommand, exec, Framer.next, Session.handle and Runner.run in src/frontdoor.zig.
\* One invocation either dispatches to a tool or serves up to three Model Context Protocol messages.
EXTENDS Naturals

CONSTANTS CheckTool, KeepArgs, KeepStatus, CheckList, CheckArgs, CheckOpen, RunListed, CapFrame, CapOutput, CapTime, LoseType

VARIABLES phase, word, args, given, status, seen, served, opened, msg, child, out, clock, reply

vars == <<phase, word, args, given, status, seen, served, opened, msg, child, out, clock, reply>>

Known == {"eb-local", "eb-pipeline", "eb-staged-rebuild", "eessi-arch-guard", "eb-keep-logs"}
Words == Known \cup {"other"}
Args == {"ab", "ba"}
Statuses == {"ok", "failed", "signaled"}
Calls == {"listed", "unlisted"}
Limit == 2
MaxServed == 3

NoMsg == [kind |-> "none", call |-> "none", extra |-> FALSE, long |-> FALSE, wasOpen |-> FALSE]

Msgs ==
    {[kind |-> "init", call |-> "none", extra |-> FALSE, long |-> FALSE, wasOpen |-> FALSE]}
    \cup {[kind |-> "call", call |-> c, extra |-> e, long |-> l, wasOpen |-> FALSE] : c \in Calls, e \in BOOLEAN, l \in BOOLEAN}

Init ==
    /\ phase = "start"
    /\ word = "none"
    /\ args = "none"
    /\ given = "none"
    /\ status = "none"
    /\ seen = "none"
    /\ served = 0
    /\ opened = FALSE
    /\ msg = NoMsg
    /\ child = FALSE
    /\ out = 0
    /\ clock = 0
    /\ reply = "none"

mcpVars == <<served, opened, msg, child, out, clock, reply>>
runVars == <<word, args, given, status, seen>>

Dispatch ==
    /\ phase = "start"
    /\ \E w \in Words, a \in Args :
        /\ word' = w
        /\ args' = a
        /\ IF w \in Known \/ ~CheckTool
           THEN /\ phase' = "tool"
                /\ given' = IF KeepArgs THEN a ELSE "ab"
           ELSE /\ phase' = "refused"
                /\ given' = "none"
    /\ UNCHANGED <<status, seen, mcpVars>>

ToolEnds ==
    /\ phase = "tool"
    /\ \E s \in Statuses :
        /\ status' = s
        /\ seen' = IF KeepStatus \/ s # "signaled" THEN s ELSE "failed"
    /\ phase' = IF LoseType THEN "lost" ELSE "ended"
    /\ UNCHANGED <<word, args, given, mcpVars>>

Serve ==
    /\ phase = "start"
    /\ phase' = "serve"
    /\ UNCHANGED <<runVars, mcpVars>>

CheckFrame(m) == CapFrame => ~m.long

Admits(m) ==
    /\ m.kind = "call"
    /\ (CheckFrame(m))
    /\ (CheckOpen => opened)
    /\ (CheckList => m.call = "listed")
    /\ (CheckArgs => ~m.extra)
    /\ RunListed

Receive ==
    /\ phase = "serve"
    /\ served < MaxServed
    /\ \E m \in Msgs :
        /\ msg' = [m EXCEPT !.wasOpen = opened]
        /\ served' = served + 1
        /\ out' = 0
        /\ clock' = 0
        /\ IF m.kind = "init"
           THEN /\ opened' = TRUE
                /\ phase' = "serve"
                /\ child' = FALSE
                /\ reply' = IF opened THEN "error" ELSE "result"
           ELSE /\ opened' = opened
                /\ IF Admits(m)
                   THEN /\ phase' = "child"
                        /\ child' = TRUE
                        /\ reply' = "none"
                   ELSE /\ phase' = "serve"
                        /\ child' = FALSE
                        /\ reply' = "error"
    /\ UNCHANGED runVars

Write ==
    /\ phase = "child"
    /\ out < Limit + 1
    /\ IF out = Limit /\ CapOutput
       THEN /\ phase' = "serve"
            /\ child' = FALSE
            /\ reply' = "toolError"
            /\ out' = 0
       ELSE /\ out' = out + 1
            /\ UNCHANGED <<phase, child, reply>>
    /\ UNCHANGED <<runVars, served, opened, msg, clock>>

Tick ==
    /\ phase = "child"
    /\ clock < Limit + 1
    /\ IF clock = Limit /\ CapTime
       THEN /\ phase' = "serve"
            /\ child' = FALSE
            /\ reply' = "toolError"
            /\ out' = 0
            /\ UNCHANGED clock
       ELSE /\ clock' = clock + 1
            /\ UNCHANGED <<phase, child, reply, out>>
    /\ UNCHANGED <<runVars, served, opened, msg>>

ChildEnds ==
    /\ phase = "child"
    /\ phase' = "serve"
    /\ child' = FALSE
    /\ reply' = "result"
    /\ UNCHANGED <<runVars, served, opened, msg, out, clock>>

Close ==
    /\ phase = "serve"
    /\ phase' = "closed"
    /\ UNCHANGED <<runVars, mcpVars>>

Done ==
    /\ phase \in {"refused", "ended", "closed"}
    /\ UNCHANGED vars

Next == Dispatch \/ ToolEnds \/ Serve \/ Receive \/ Write \/ Tick \/ ChildEnds \/ Close \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"start", "tool", "refused", "ended", "serve", "child", "closed"}
    /\ word \in Words \cup {"none"}
    /\ args \in Args \cup {"none"}
    /\ given \in Args \cup {"none"}
    /\ status \in Statuses \cup {"none"}
    /\ seen \in Statuses \cup {"none"}
    /\ served \in 0..MaxServed
    /\ opened \in BOOLEAN
    /\ child = (phase = "child")
    /\ out \in 0..(Limit + 1)
    /\ clock \in 0..(Limit + 1)
    /\ reply \in {"none", "result", "error", "toolError"}

Started == msg.kind = "call" /\ reply # "error"

OnlyKnownDispatch ==
    /\ (phase \in {"tool", "ended"}) => word \in Known
    /\ phase = "refused" => word = "other"

ArgsKept == phase \in {"tool", "ended"} => given = args

StatusKept == phase = "ended" => seen = status

OnlyListedRuns == Started => msg.call = "listed"

NoArgumentsRun == Started => ~msg.extra

OpenBeforeRun == Started => msg.wasOpen

ListedRuns ==
    (msg.kind = "call" /\ msg.call = "listed" /\ ~msg.extra /\ ~msg.long /\ msg.wasOpen) => Started

FrameCapped == Started => ~msg.long

OutputCapped == out <= Limit

TimeCapped == clock <= Limit
====
