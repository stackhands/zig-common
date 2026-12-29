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
  match f.payload with
  | .binary => false
  | .empty => true
  | .text => true

def testsRun (files : List CorpusFile) : Bool :=
  files.all checkFile

theorem binary_name_refused (p : Payload) : checkFile ⟨.binary, p⟩ = false := by
  cases p <;> decide

end FuzzSeeds
