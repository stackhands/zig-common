namespace FuzzInputs

inductive Payload where
  | empty
  | one
  | two
  deriving DecidableEq, Repr

structure Archive where
  payload : Payload
  intact : Bool
  deriving DecidableEq, Repr

def gzip (p : Payload) : Archive := ⟨p, true⟩

def gunzip (a : Archive) : Option Payload :=
  if a.intact then some a.payload else none

inductive Part where
  | dot
  | dotdot
  | a
  | b
  deriving DecidableEq, Repr

def pushPart (stack : List Part) (p : Part) : List Part :=
  match p with
  | .dot => stack
  | .dotdot =>
    match stack with
    | [] => [.dotdot]
    | .dotdot :: _ => .dotdot :: stack
    | _ :: rest => rest
  | other => other :: stack

def norm (parts : List Part) : List Part :=
  (parts.foldl pushPart []).reverse

inductive Step where
  | down
  | up
  | here
  deriving DecidableEq, Repr

def walk (refuseUp : Bool) (depth : Nat) : List Step → Option Nat
  | [] => some depth
  | .down :: rest => walk refuseUp (depth + 1) rest
  | .here :: rest => walk refuseUp depth rest
  | .up :: rest => if refuseUp then none else walk refuseUp (depth - 1) rest

def escapes (depth : Nat) : List Step → Bool
  | [] => false
  | .down :: rest => escapes (depth + 1) rest
  | .here :: rest => escapes depth rest
  | .up :: rest => depth == 0 || escapes (depth - 1) rest

inductive Mode where
  | debug
  | safe
  | fast
  | small
  deriving DecidableEq, Repr

def fuzzMode : Mode := .safe

def fuzzLimit : Nat := 0

def replay (corpus : List Nat) : List Nat := corpus ++ [0]

theorem fuzz_step_is_bounded : 0 < fuzzLimit ∧ fuzzLimit ≤ 1000000 := by
  decide

end FuzzInputs
