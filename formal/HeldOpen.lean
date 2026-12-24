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

theorem inspect_returns (d : Dest) : inspect true d ≠ .blocked := by
  cases d <;> decide

theorem held_write_returns (d : Dest) : writeHeld true d = .replaced := by
  cases d <;> decide

theorem regular_keeps_metadata : keepsMetadata true .regular = true := by
  decide

theorem fifo_is_other : inspect true .fifo = .other := by
  decide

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

theorem blocking_readable_fifo_waits :
    (view .blocking .fifo true).result = .blocked := by
  decide

theorem nonblock_denies_unreadable_fifo :
    (view .nonblock .fifo false).result = .denied := by
  decide

theorem path_only_denies_readable_regular :
    (view .pathOnly .regular true).result = .denied := by
  decide

theorem path_then_read_replaces_unreadable_fifo :
    (view .pathThenRead .fifo false).result = .replaced := by
  decide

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

theorem directory_open_does_not_wait :
    waitsOnReadableFifo .directory = false := by
  decide

theorem exclusive_create_does_not_wait :
    waitsOnReadableFifo .createExcl = false := by
  decide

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

theorem symlink_is_refused : nodeOutcome .symlink = .refused := by
  decide
