/-
  Data invariants for challengeJson, challengeLean, challengePaths, requireConfigs and main in formal/comparator_check.zig.
  A directory entry is a number and a kind, and the number orders the entries as file names do.
  The JSON file with a number names the challenge module with the same number.
  The model leaves out the contents of the JSON files, the choice between Comparator and the fallback, and failed builds.
  Each theorem checks fixed sample values.
-/

namespace ChallengeDiscovery

inductive Kind where
  | json
  | hidden
  | folder
  | challenge
  | vocabulary
  | other
  deriving DecidableEq, Repr

structure Entry where
  id : Nat
  kind : Kind
  deriving DecidableEq, Repr

def isJson (k : Kind) : Bool :=
  match k with
  | .json => true
  | _ => false

def isChallenge (k : Kind) : Bool :=
  match k with
  | .challenge => true
  | _ => false

def insertSorted (x : Nat) : List Nat → List Nat
  | [] => [x]
  | y :: rest => if x ≤ y then x :: y :: rest else y :: insertSorted x rest

def collect (keep : Kind → Bool) : List Entry → List Nat
  | [] => []
  | e :: rest => if keep e.kind then insertSorted e.id (collect keep rest) else collect keep rest

def member (x : Nat) : List Nat → Bool
  | [] => false
  | y :: rest => if x == y then true else member x rest

def allNamed (found : List Nat) : List Nat → Bool
  | [] => true
  | x :: rest => member x found && allNamed found rest

def discover (dir : List Entry) : Option (List Nat) :=
  match collect isJson dir with
  | [] => none
  | found => if allNamed found (collect isChallenge dir) then some found else none

inductive Step where
  | build (id : Nat)
  | check (id : Nat)
  deriving DecidableEq, Repr

def steps : List Nat → List Step
  | [] => []
  | x :: rest => .build x :: .check x :: steps rest

def runAll (dir : List Entry) : Option (List Step) :=
  match discover dir with
  | none => none
  | some found => some (steps found)

def checked : List Step → List Nat
  | [] => []
  | .build _ :: rest => checked rest
  | .check x :: rest => x :: checked rest

def builtFirst (built : List Nat) : List Step → Bool
  | [] => true
  | .build x :: rest => builtFirst (x :: built) rest
  | .check x :: rest => member x built && builtFirst built rest

def sample : List Entry :=
  [⟨3, .json⟩, ⟨3, .challenge⟩, ⟨9, .vocabulary⟩, ⟨1, .json⟩, ⟨8, .other⟩, ⟨1, .challenge⟩, ⟨2, .json⟩, ⟨2, .challenge⟩]

end ChallengeDiscovery
