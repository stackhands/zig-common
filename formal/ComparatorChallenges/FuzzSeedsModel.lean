/-
  Data invariants for raw, checkFile and checkDir in src/fuzz_corpus.zig and the corpus check in build.zig.
  A seed moved from a corpus file into source keeps its bytes and is stored in source.
  A corpus file is accepted only when its name is plain and its content is plain text.
  The library tests run only after every corpus file is accepted.
-/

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
  files.all checkFile

end FuzzSeeds
