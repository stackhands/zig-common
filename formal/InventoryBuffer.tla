---- MODULE InventoryBuffer ----
EXTENDS Integers, Sequences

CONSTANTS CopyName, ReuseBuffer

VARIABLES buf, stack, recorded, listed, buffers

vars == <<buf, stack, recorded, listed, buffers>>

Dirs == {"root", "a", "b", "c", "d"}

Batch1 == [
    d \in Dirs |->
        CASE d = "root" -> "a"
          [] d = "a" -> "c"
          [] d = "b" -> "d"
          [] OTHER -> "none"
]
Batch2 == [
    d \in Dirs |->
        CASE d = "root" -> "b"
          [] OTHER -> "none"
]
ChildDirs == {"a", "b"}

Top == stack[Len(stack)]
SetTop(f) == [stack EXCEPT ![Len(stack)] = f]

Handle(slot, name) == [owned |-> CopyName, name |-> name, slot |-> slot]

Read(h) == IF h.owned THEN h.name ELSE buf[h.slot]

Init ==
    /\ buf = <<"none", "none">>
    /\ stack = <<[dir |-> "root", phase |-> "open", i |-> 0, kids |-> <<>>]>>
    /\ recorded = <<>>
    /\ listed = <<>>
    /\ buffers = 0

Open ==
    /\ stack # <<>>
    /\ Top.phase = "open"
    /\ buf' = <<Batch1[Top.dir], "none">>
    /\ buffers' = IF ReuseBuffer /\ buffers > 0 THEN buffers ELSE buffers + 1
    /\ stack' = SetTop([Top EXCEPT !.phase = "first"])
    /\ UNCHANGED <<recorded, listed>>

RecordFirst ==
    /\ stack # <<>>
    /\ Top.phase = "first"
    /\ LET f == Top
            name == buf[1]
            h == Handle(1, name)
        IN IF name # "none"
           THEN /\ recorded' = Append(recorded, h)
                /\ listed' = Append(listed, name)
                /\ stack' = SetTop([f EXCEPT !.kids = Append(f.kids, h), !.phase = "refill"])
           ELSE /\ stack' = SetTop([f EXCEPT !.phase = "refill"])
                /\ UNCHANGED <<recorded, listed>>
    /\ UNCHANGED <<buf, buffers>>

Refill ==
    /\ stack # <<>>
    /\ Top.phase = "refill"
    /\ buf' = <<"none", Batch2[Top.dir]>>
    /\ stack' = SetTop([Top EXCEPT !.phase = "second"])
    /\ UNCHANGED <<recorded, listed, buffers>>

RecordSecond ==
    /\ stack # <<>>
    /\ Top.phase = "second"
    /\ LET f == Top
            name == buf[2]
            h == Handle(2, name)
        IN IF name # "none"
           THEN /\ recorded' = Append(recorded, h)
                /\ listed' = Append(listed, name)
                /\ stack' = SetTop([f EXCEPT !.kids = Append(f.kids, h), !.phase = "kids", !.i = 0])
           ELSE /\ stack' = SetTop([f EXCEPT !.kids = f.kids, !.phase = "kids", !.i = 0])
                /\ UNCHANGED <<recorded, listed>>
    /\ UNCHANGED <<buf, buffers>>

Descend ==
    /\ stack # <<>>
    /\ Top.phase = "kids"
    /\ LET f == Top IN
        IF f.i < Len(f.kids)
        THEN LET name == Read(f.kids[f.i + 1]) IN
             IF name \in ChildDirs
             THEN /\ stack' = Append(SetTop([f EXCEPT !.i = f.i + 1]),
                                 [dir |-> name, phase |-> "open", i |-> 0, kids |-> <<>>])
                  /\ UNCHANGED <<buf, recorded, listed, buffers>>
             ELSE /\ stack' = SetTop([f EXCEPT !.i = f.i + 1])
                  /\ UNCHANGED <<buf, recorded, listed, buffers>>
        ELSE /\ stack' = SubSeq(stack, 1, Len(stack) - 1)
             /\ UNCHANGED <<buf, recorded, listed, buffers>>

Done ==
    /\ stack = <<>>
    /\ UNCHANGED vars

Next == Open \/ RecordFirst \/ Refill \/ RecordSecond \/ Descend \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ buf \in [1..2 -> {"a", "b", "c", "d", "none"}]
    /\ buffers \in 0..8

RecordedNameStays ==
    \A k \in DOMAIN recorded : Read(recorded[k]) = listed[k]

OneBuffer == buffers <= 1
====
