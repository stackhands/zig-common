---- MODULE TreeBuffer ----
\* Models copyTreeWalk and removeTree in src/fsx.zig.
EXTENDS Naturals, Sequences

CONSTANTS CopyName, ReuseBuffer, RawRecords

VARIABLES buf, stack, recorded, listed, buffers

vars == <<buf, stack, recorded, listed, buffers>>

\* linux_dirent64 stores 19 header bytes before the name.
\* The kernel aligns d_reclen to 8.
NameLen == 200
Header == 19
Align(n) == ((n + 7) \div 8) * 8
RecLen == IF RawRecords THEN NameLen ELSE Align(Header + NameLen + 1)
BufBytes == 64 * 1024
DotRec == IF RawRecords THEN 1 ELSE Align(Header + 1 + 1)
DotDotRec == IF RawRecords THEN 2 ELSE Align(Header + 2 + 1)
Names == 320
RecordBytes == Names * RecLen + DotRec + DotDotRec

Dirs == {"root", "nest"}

Batch1 ==
    [d \in Dirs |-> IF d = "root" THEN "nest" ELSE "sentinel"]
Batch2 ==
    [d \in Dirs |-> IF d = "root" THEN "file" ELSE "none"]
ChildDirs == {"nest"}

Top == stack[Len(stack)]
SetTop(f) == [stack EXCEPT ![Len(stack)] = f]
Handle(name) == [owned |-> CopyName, name |-> name]
Read(h) == IF h.owned THEN h.name ELSE buf

Init ==
    /\ buf = "none"
    /\ stack = <<[dir |-> "root", phase |-> "open", i |-> 0, kids |-> <<>>]>>
    /\ recorded = <<>>
    /\ listed = <<>>
    /\ buffers = 0

Open ==
    /\ stack # <<>>
    /\ Top.phase = "open"
    /\ buf' = Batch1[Top.dir]
    /\ buffers' = IF ReuseBuffer /\ buffers > 0 THEN buffers ELSE buffers + 1
    /\ stack' = SetTop([Top EXCEPT !.phase = "first"])
    /\ UNCHANGED <<recorded, listed>>

RecordFirst ==
    /\ stack # <<>>
    /\ Top.phase = "first"
    /\ LET name == buf
           h == Handle(name)
       IN /\ recorded' = Append(recorded, h)
          /\ listed' = Append(listed, name)
          /\ stack' = SetTop([Top EXCEPT !.kids = Append(Top.kids, h), !.phase = "refill"])
    /\ UNCHANGED <<buf, buffers>>

Refill ==
    /\ stack # <<>>
    /\ Top.phase = "refill"
    /\ buf' = Batch2[Top.dir]
    /\ stack' = SetTop([Top EXCEPT !.phase = "second"])
    /\ UNCHANGED <<recorded, listed, buffers>>

RecordSecond ==
    /\ stack # <<>>
    /\ Top.phase = "second"
    /\ LET f == Top
           name == buf
           h == Handle(name)
       IN IF name # "none"
          THEN /\ recorded' = Append(recorded, h)
               /\ listed' = Append(listed, name)
               /\ stack' = SetTop([f EXCEPT !.kids = Append(f.kids, h), !.phase = "kids", !.i = 0])
          ELSE /\ stack' = SetTop([f EXCEPT !.phase = "kids", !.i = 0])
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
    /\ buf \in {"none", "nest", "file", "sentinel"}
    /\ buffers \in 0..4

RecordedNameStays ==
    \A k \in DOMAIN recorded : Read(recorded[k]) = listed[k]

OneBuffer == buffers <= 1

NeedsRefill == RecordBytes > BufBytes /\ buffers >= 0
====
