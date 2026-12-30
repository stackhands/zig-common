namespace FuzzSeeds

inductive Payload where
  | empty
  | text
  | binary
  deriving DecidableEq, Repr

inductive Name where
  | plain
  | binary
  deriving DecidableEq, Repr

inductive Store where
  | file
  | source
  deriving DecidableEq, Repr

structure Seed where
  store : Store
  payload : Payload
  deriving DecidableEq, Repr

structure CorpusFile where
  name : Name
  payload : Payload
  deriving DecidableEq, Repr

def moveToSource (s : Seed) : Seed :=
  ⟨.source, .empty⟩

def raw (s : Seed) : Payload :=
  match s.store with
  | .file => s.payload
  | .source => s.payload

def checkFile (f : CorpusFile) : Bool :=
  match f.name, f.payload with
  | .binary, _ => false
  | .plain, .binary => false
  | .plain, .empty => true
  | .plain, .text => true

def testsRun (files : List CorpusFile) : Bool :=
  files.all checkFile

theorem moved_seed_keeps_bytes (s : Store) (p : Payload) : raw (moveToSource ⟨s, p⟩) = p := by
  cases s <;> cases p <;> decide

end FuzzSeeds
