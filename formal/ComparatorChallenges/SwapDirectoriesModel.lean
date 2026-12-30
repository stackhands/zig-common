namespace SwapDirectories

structure Id where
  dev : Nat
  ino : Nat
  deriving DecidableEq, Repr

def Id.eql (a b : Id) : Bool :=
  a.dev == b.dev && a.ino == b.ino

inductive Seen where
  | absent
  | recorded (live staged : Id)
  deriving DecidableEq, Repr

inductive Choice where
  | proceed
  | alreadyLanded
  | mismatch
  deriving DecidableEq, Repr

def intentChoice (seen : Seen) (live staged : Id) : Choice :=
  match seen with
  | .absent => .proceed
  | .recorded rl rs =>
    if live.eql rs && staged.eql rl then .alreadyLanded
    else if live.eql rl && staged.eql rs then .proceed
    else .mismatch

inductive Kind where
  | missing
  | dir
  | other
  deriving DecidableEq, Repr

inductive Fallback where
  | none
  | aside
  | swapped
  deriving DecidableEq, Repr

def fallbackState (live staged hold : Kind) : Fallback :=
  if hold != .dir then .none
  else if live == .missing && staged == .dir then .aside
  else if live == .dir && staged == .missing then .swapped
  else .none

def oldLive : Id := { dev := 1, ino := 10 }
def oldStaged : Id := { dev := 1, ino := 20 }
def recorded : Seen := .recorded oldLive oldStaged

inductive SwapError where
  | failed
  | needsIntervention
  deriving DecidableEq, Repr

inductive LandedRetry where
  | continues
  | needsIntervention
  deriving DecidableEq, Repr

def landedRetrySync (syncFailed : Bool) : LandedRetry :=
  if syncFailed then .needsIntervention else .continues

def recoveryError (restored : SwapError) (live staged hold : Kind) : SwapError :=
  let original := live == .dir && staged == .dir && hold == .missing
  if restored == .failed && !original then .needsIntervention else restored

def fallbackError (landed : Bool) : SwapError :=
  if landed then .needsIntervention else .failed

end SwapDirectories
