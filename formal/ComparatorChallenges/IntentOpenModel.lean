/-
  Data invariants for loadIntent, swapDirectories, dirId, and writeNamedAtomic in src/swap.zig.
  open(2) without O_NONBLOCK waits when the intent name is a readable FIFO.
  O_PATH does not wait on a FIFO.
  read(2) on an O_PATH descriptor returns EBADF.
  O_NOFOLLOW without O_PATH fails with ELOOP when the intent is a symlink.
  statx does not open the name.
  O_CREAT with O_EXCL returns EEXIST when the name exists.
-/

inductive Intent where
  | absent
  | regular
  | fifo
  | symlink
  deriving DecidableEq, Repr

inductive Loaded where
  | none
  | accepted
  | refused
  | blocked
  deriving DecidableEq, Repr

inductive OpenKind where
  | blocking
  | nonblock
  | opath
  deriving DecidableEq, Repr

def loadKind (k : OpenKind) (i : Intent) : Loaded :=
  match i, k with
  | .absent, _ => .none
  | .symlink, _ => .refused
  | .regular, .opath => .refused
  | .regular, _ => .accepted
  | .fifo, .blocking => .blocked
  | .fifo, _ => .refused

def loadIntent (nonblock : Bool) (i : Intent) : Loaded :=
  loadKind (if nonblock then .nonblock else .blocking) i

def swapContinues (nonblock : Bool) (i : Intent) : Bool :=
  match loadIntent nonblock i with
  | .none => true
  | .accepted => true
  | _ => false

inductive Probe where
  | blocking
  | nonblock
  | pathOnly
  | pathThenRead
  deriving DecidableEq, Repr

def loadProbe (p : Probe) (i : Intent) (readable : Bool) : Loaded :=
  match i with
  | .absent => .none
  | .symlink => .refused
  | .regular =>
    match p with
    | .pathOnly => .refused
    | .blocking => if readable then .accepted else .refused
    | .nonblock => if readable then .accepted else .refused
    | .pathThenRead => if readable then .accepted else .refused
  | .fifo =>
    match p with
    | .blocking => if readable then .blocked else .refused
    | .nonblock => .refused
    | .pathOnly => .refused
    | .pathThenRead => .refused

inductive NameOpen where
  | read
  | nonblock
  | stat
  | createExcl
  deriving DecidableEq, Repr

def waitsOnReadableFifo (o : NameOpen) : Bool :=
  match o with
  | .read => true
  | .nonblock => false
  | .stat => false
  | .createExcl => false
