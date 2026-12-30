/-
  Data invariants for parseCommand, exec, Framer.next, Session.handle and Runner.run in src/frontdoor.zig.
  In the model, dispatch runs a known tool with the arguments it was given and ends as that tool ends.
  A tools/call runs a command only in an open session, for an allowlisted name and with no arguments.
  The model bounds message length, output and running time at 2.
  Each theorem checks one predicate over the fixed sample values.
-/

namespace FrontDoor

inductive Word where
  | ebLocal
  | ebPipeline
  | ebStagedRebuild
  | eessiArchGuard
  | ebKeepLogs
  | other
  deriving DecidableEq, Repr

inductive Status where
  | ok
  | failed
  | signaled
  deriving DecidableEq, Repr

inductive Dispatch where
  | refused
  | ran (tool : Word) (args : List Nat) (status : Status)
  deriving DecidableEq, Repr

def known : List Word := [.ebLocal, .ebPipeline, .ebStagedRebuild, .eessiArchGuard, .ebKeepLogs]

def words : List Word := known ++ [.other]

def statuses : List Status := [.ok, .failed, .signaled]

def argLists : List (List Nat) := [[], [1], [1, 2]]

def knownTool (w : Word) : Bool :=
  match w with
  | .other => false
  | _ => true

def dispatch (w : Word) (args : List Nat) (st : Status) : Dispatch :=
  if knownTool w then .ran w args st else .refused

def toolOf : Dispatch → Option Word
  | .refused => none
  | .ran t _ _ => some t

def argsOf : Dispatch → Option (List Nat)
  | .refused => none
  | .ran _ a _ => some a

def statusOf : Dispatch → Option Status
  | .refused => none
  | .ran _ _ s => some s

def onlyKnownDispatch : Bool :=
  words.all fun w => (toolOf (dispatch w [1] .ok)).isSome == known.contains w

def argsPassThrough : Bool :=
  known.all fun w => argLists.all fun a =>
    toolOf (dispatch w a .ok) == some w && argsOf (dispatch w a .ok) == some a

def statusPassThrough : Bool :=
  known.all fun w => statuses.all fun s => statusOf (dispatch w [1] s) == some s

inductive Call where
  | listed
  | unlisted
  deriving DecidableEq, Repr

def lookup (c : Call) : Bool :=
  match c with
  | .listed => true
  | .unlisted => false

def call (opened : Bool) (c : Call) (nargs : Nat) : Bool :=
  opened && lookup c && nargs == 0

def bools : List Bool := [false, true]

def counts : List Nat := [0, 1, 2]

def unlistedRefused : Bool :=
  bools.all fun o => counts.all fun n => !call o .unlisted n

def argumentsRefused : Bool :=
  bools.all fun o => [Call.listed, Call.unlisted].all fun c => [1, 2].all fun n => !call o c n

def closedRefused : Bool :=
  [Call.listed, Call.unlisted].all fun c => counts.all fun n => !call false c n

def listedRuns : Bool :=
  call true .listed 0

def frame (limit len : Nat) : Option Nat :=
  if len ≤ limit then some len else none

def lens : List Nat := [0, 1, 2, 3, 4]

def frameBounded : Bool :=
  lens.all fun n => if n ≤ 2 then frame 2 n == some n else frame 2 n == none

inductive Outcome where
  | done (out : Nat)
  | tooLong
  | timedOut
  deriving DecidableEq, Repr

def run (outLimit timeLimit out time : Nat) : Outcome :=
  if time > timeLimit then .timedOut
  else if out > outLimit then .tooLong
  else .done out

def outputBounded : Bool :=
  lens.all fun n => if n ≤ 2 then run 2 2 n 1 == .done n else run 2 2 n 1 == .tooLong

def timeBounded : Bool :=
  lens.all fun t => lens.all fun n =>
    if t ≤ 2 then run 2 2 n t != .timedOut else run 2 2 n t == .timedOut

end FrontDoor
