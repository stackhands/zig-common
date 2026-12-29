/-
  Data invariants for writeHeld, openAt, and requireNamedInode in src/dirseal.zig.
  A read open waits on a readable FIFO.
  A read open of a mode 000 FIFO returns EACCES.
  O_DIRECTORY returns ENOTDIR for a FIFO.
  O_CREAT with O_EXCL returns EEXIST when the name exists.
  fgetxattr fails on an O_PATH descriptor, so that descriptor cannot load ACLs.
  O_NOFOLLOW without O_PATH fails with ELOOP when the destination is a symlink.
-/

inductive Dest where
  | absent
  | regular
  | fifo
  deriving DecidableEq, Repr

inductive Seen where
  | absent
  | regular
  | other
  | blocked
  deriving DecidableEq, Repr

def inspect (nonblock : Bool) (d : Dest) : Seen :=
  match d with
  | .absent => .absent
  | .regular => .regular
  | .fifo => if nonblock then .other else .blocked

inductive Outcome where
  | replaced
  | refused
  | blocked
  deriving DecidableEq, Repr

def writeHeld (nonblock : Bool) (d : Dest) : Outcome :=
  match inspect nonblock d with
  | .blocked => .blocked
  | _ => .replaced

def keepsMetadata (nonblock : Bool) (d : Dest) : Bool :=
  inspect nonblock d == .regular

inductive Probe where
  | blocking
  | nonblock
  | pathOnly
  | pathThenRead
  deriving DecidableEq, Repr

inductive Result where
  | replaced
  | denied
  | blocked
  deriving DecidableEq, Repr

structure View where
  result : Result
  kept : Bool
  deriving DecidableEq, Repr

def view (p : Probe) (d : Dest) (readable : Bool) : View :=
  match d with
  | .absent => { result := .replaced, kept := false }
  | .regular =>
    match p with
    | .blocking => if readable then { result := .replaced, kept := true } else { result := .denied, kept := false }
    | .nonblock => if readable then { result := .replaced, kept := true } else { result := .denied, kept := false }
    | .pathOnly => { result := .denied, kept := false }
    | .pathThenRead => if readable then { result := .replaced, kept := true } else { result := .denied, kept := false }
  | .fifo =>
    match p with
    | .blocking => if readable then { result := .blocked, kept := false } else { result := .denied, kept := false }
    | .nonblock => if readable then { result := .replaced, kept := false } else { result := .denied, kept := false }
    | .pathOnly => { result := .replaced, kept := false }
    | .pathThenRead => { result := .replaced, kept := false }

inductive NameOpen where
  | read
  | nonblock
  | directory
  | createExcl
  deriving DecidableEq, Repr

def waitsOnReadableFifo (o : NameOpen) : Bool :=
  match o with
  | .read => true
  | .nonblock => false
  | .directory => false
  | .createExcl => false

inductive Node where
  | symlink
  | fifo
  | regular
  deriving DecidableEq, Repr

def nodeOutcome (n : Node) : Outcome :=
  match n with
  | .symlink => .refused
  | .fifo => .replaced
  | .regular => .replaced
