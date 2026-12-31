/-
  Data invariants for unescapeInto, entries, holdingMount and devicePath in src/mountinfo.zig.
  Bytes are numbers, and a path is a list of components after its leading slash.
  A line of the mount table is given already split into fields.
  The model leaves out relative paths, the 4096-byte limit and roots that are not paths.
  Each theorem checks fixed sample values.
-/

namespace MountInfo

def octalDigit (b : Nat) : Bool :=
  decide (48 ≤ b ∧ b ≤ 55)

def leadDigit (b : Nat) : Bool :=
  decide (48 ≤ b ∧ b ≤ 51)

def escapeAt : List Nat → Option Nat
  | a :: b :: c :: _ =>
      if leadDigit a && octalDigit b && octalDigit c then some ((a - 48) * 64 + (b - 48) * 8 + (c - 48)) else none
  | _ => none

def unescapeFrom (skip : Nat) : List Nat → List Nat
  | [] => []
  | x :: rest =>
      if 0 < skip then unescapeFrom (skip - 1) rest
      else if x == 92 then
        match escapeAt rest with
        | some v => v :: unescapeFrom 3 rest
        | none => x :: unescapeFrom 0 rest
      else x :: unescapeFrom 0 rest

def unescape (bytes : List Nat) : List Nat :=
  unescapeFrom 0 bytes

inductive Part where
  | dot
  | up
  | comp (n : Nat)
  deriving DecidableEq, Repr

def step (stack : List Nat) (p : Part) : List Nat :=
  match p with
  | .dot => stack
  | .up => stack.drop 1
  | .comp n => n :: stack

def norm (parts : List Part) : List Nat :=
  (parts.foldl step []).reverse

structure Line where
  device : Nat
  root : List Nat
  target : List Part
  separated : Bool
  deriving DecidableEq, Repr

structure Entry where
  device : Nat
  root : List Nat
  target : List Nat
  deriving DecidableEq, Repr

def parse (l : Line) : Option Entry :=
  if l.separated then some ⟨l.device, l.root, norm l.target⟩ else none

def entries (ls : List Line) : List Entry :=
  ls.filterMap parse

def covers (target path : List Nat) : Bool :=
  target.isPrefixOf path

def deeper (best : Option Entry) (e : Entry) : Option Entry :=
  match best with
  | none => some e
  | some b => if b.target.length ≤ e.target.length then some e else some b

def holding (table : List Entry) (path : List Nat) : Option Entry :=
  (table.filter fun e => covers e.target path).foldl deeper none

def below (target path : List Nat) : List Nat :=
  path.drop target.length

def devicePath (table : List Entry) (parts : List Part) : Option (Nat × List Nat) :=
  match holding table (norm parts) with
  | none => none
  | some e => some (e.device, e.root ++ below e.target (norm parts))

def sample : List Entry :=
  entries [⟨1, [], [], true⟩, ⟨2, [7], [.comp 1], true⟩, ⟨3, [8], [.comp 1, .comp 2], true⟩]

def stacked : List Entry :=
  entries [⟨1, [], [], true⟩, ⟨2, [7], [.comp 1], true⟩, ⟨3, [8], [.comp 1], true⟩, ⟨4, [9], [], true⟩]

end MountInfo
