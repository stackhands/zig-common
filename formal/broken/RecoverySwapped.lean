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

theorem id_eql_both_fields (d i : Nat) :
    Id.eql { dev := d, ino := i } { dev := d, ino := i } = true := by
  simp [Id.eql]

theorem id_eql_needs_inode (d i j : Nat) (h : i ≠ j) :
    Id.eql { dev := d, ino := i } { dev := d, ino := j } = false := by
  simp [Id.eql, h]

theorem id_eql_needs_device (d e i : Nat) (h : d ≠ e) :
    Id.eql { dev := d, ino := i } { dev := e, ino := i } = false := by
  simp [Id.eql, h]

theorem absent_intent_proceeds (live staged : Id) :
    intentChoice .absent live staged = .proceed := by
  rfl

theorem landed_pair_is_already_landed :
    intentChoice recorded oldStaged oldLive = .alreadyLanded := by
  decide

theorem original_pair_proceeds :
    intentChoice recorded oldLive oldStaged = .proceed := by
  decide

theorem foreign_pair_is_mismatch :
    intentChoice recorded { dev := 1, ino := 30 } oldStaged = .mismatch := by
  decide

theorem aside_is_live_missing :
    fallbackState .missing .dir .dir = .aside := by
  decide

theorem swapped_is_staged_missing :
    fallbackState .dir .missing .dir = .swapped := by
  decide

theorem hold_not_dir_is_none (live staged : Kind) :
    fallbackState live staged .missing = .none := by
  simp [fallbackState]

theorem both_dirs_with_hold_is_none :
    fallbackState .dir .dir .dir = .none := by
  decide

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
  if restored == .failed && live == .missing && staged == .dir && hold == .dir then .needsIntervention else restored

def fallbackError (landed : Bool) : SwapError :=
  if landed then .needsIntervention else .failed

theorem landed_retry_sync_is_intervention :
    landedRetrySync true = .needsIntervention := by
  decide

theorem landed_retry_sync_continues :
    landedRetrySync false = .continues := by
  decide

theorem recovery_aside_is_intervention :
    recoveryError .failed .missing .dir .dir = .needsIntervention := by
  decide

theorem recovery_swapped_is_intervention :
    recoveryError .failed .dir .missing .dir = .needsIntervention := by
  decide

theorem recovery_original_stays_failed :
    recoveryError .failed .dir .dir .missing = .failed := by
  decide

theorem recovery_keeps_intervention (live staged hold : Kind) :
    recoveryError .needsIntervention live staged hold = .needsIntervention := by
  simp [recoveryError]

theorem fallback_landed_is_intervention :
    fallbackError true = .needsIntervention := by
  decide

theorem fallback_unlanded_is_failed :
    fallbackError false = .failed := by
  decide

end SwapDirectories
