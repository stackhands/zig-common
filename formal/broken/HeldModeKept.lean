inductive Dest where
  | absent
  | regular
  | fifo
  deriving DecidableEq, Repr

structure ModeBits where
  suid : Bool
  sgid : Bool
  gx : Bool
  deriving DecidableEq, Repr

def dropSetId (m : ModeBits) : ModeBits :=
  { suid := false, sgid := if m.gx then false else m.sgid, gx := m.gx }

inductive ModeStep where
  | write
  | chown
  | chmod
  deriving DecidableEq, Repr

def stepMode (recorded current : ModeBits) (s : ModeStep) : ModeBits :=
  match s with
  | .write => dropSetId current
  | .chown => dropSetId current
  | .chmod => recorded

def runMode (recorded : ModeBits) (steps : List ModeStep) : ModeBits :=
  steps.foldl (stepMode recorded) { suid := false, sgid := false, gx := false }

def heldSteps (afterWrite : Bool) (d : Dest) : List ModeStep :=
  match d with
  | .regular => [.write, .chown, .chmod]
  | .absent => if afterWrite then [.chmod, .write] else [.write, .chmod]
  | .fifo => if afterWrite then [.chmod, .write] else [.write, .chmod]

def heldMode (afterWrite : Bool) (d : Dest) (recorded : ModeBits) : ModeBits :=
  runMode recorded (heldSteps afterWrite d)

theorem held_mode_kept (d : Dest) (m : ModeBits) : heldMode true d m = m := by
  cases d <;> cases m with | mk s g x => cases s <;> cases g <;> cases x <;> decide
