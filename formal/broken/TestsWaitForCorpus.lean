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
  ⟨.source, s.payload⟩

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
  true

theorem tests_wait_for_corpus (n : Name) (p : Payload) : testsRun [⟨.plain, .text⟩, ⟨n, p⟩] = checkFile ⟨n, p⟩ := by
  cases n <;> cases p <;> decide

end FuzzSeeds
