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

theorem intent_open_returns (i : Intent) : loadIntent true i ≠ .blocked := by
  cases i <;> decide

theorem fifo_intent_is_refused : loadIntent true .fifo = .refused := by
  decide

theorem fifo_intent_stops_swap : swapContinues true .fifo = false := by
  decide

theorem absent_intent_continues : swapContinues true .absent = true := by
  decide

theorem regular_intent_is_accepted : loadIntent true .regular = .accepted := by
  decide

theorem opath_refuses_regular_intent : loadKind .opath .regular = .refused := by
  decide

theorem opath_refuses_fifo_intent : loadKind .opath .fifo = .refused := by
  decide

theorem symlink_intent_is_refused : loadIntent true .symlink = .refused := by
  decide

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

theorem path_then_read_agrees (i : Intent) (readable : Bool) :
    loadProbe .pathThenRead i readable = loadProbe .nonblock i readable := by
  cases i <;> cases readable <;> decide

theorem path_only_refuses_readable_regular :
    loadProbe .pathOnly .regular true = .refused := by
  decide

theorem blocking_readable_intent_waits :
    loadProbe .blocking .fifo true = .blocked := by
  decide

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

theorem stat_does_not_wait :
    waitsOnReadableFifo .stat = false := by
  decide

theorem exclusive_create_does_not_wait :
    waitsOnReadableFifo .createExcl = false := by
  decide
