---- MODULE SwapDirectories ----
EXTENDS Naturals

CONSTANTS
    ConsultIntent,
    RestoreOnRecover,
    IntentFirst,
    NoReplace,
    HoldStart,
    LandedSyncIntervenes,
    RecoverAsideIntervenes,
    RecoverSwappedIntervenes,
    RecoverSwappedBackIntervenes,
    LateFallbackIntervenes,
    StagedToLiveIntervenes,
    HoldToStagedIntervenes,
    OccupiedAt

VARIABLES
    pc,
    live,
    staged,
    hold,
    intent,
    outcome,
    tries,
    interrupted

vars == <<pc, live, staged, hold, intent, outcome, tries, interrupted>>

Names == {"L", "S", "X", "none"}

Init ==
    /\ pc = IF OccupiedAt = "none" THEN "begin" ELSE OccupiedAt
    /\ live = IF OccupiedAt = "none" THEN "L" ELSE IF OccupiedAt = "fb2" THEN "X" ELSE "S"
    /\ staged = IF OccupiedAt = "fb3" THEN "X" ELSE "S"
    /\ hold = IF OccupiedAt = "none" THEN HoldStart ELSE "L"
    /\ intent = IF OccupiedAt = "none" THEN "none" ELSE "fallback"
    /\ outcome = "run"
    /\ tries = 0
    /\ interrupted = FALSE

RecoverAside ==
    /\ pc = "begin"
    /\ hold = "L"
    /\ live = "none"
    /\ staged = "S"
    /\ IF RestoreOnRecover
        THEN /\ live' = "L"
             /\ hold' = "none"
        ELSE /\ live' = live
             /\ hold' = hold
    /\ interrupted' = TRUE
    /\ pc' = "inspect"
    /\ UNCHANGED <<staged, intent, outcome, tries>>

RecoverSwapped ==
    /\ pc = "begin"
    /\ hold = "L"
    /\ live = "S"
    /\ staged = "none"
    /\ IF RestoreOnRecover
        THEN /\ live' = "none"
             /\ staged' = "S"
             /\ hold' = hold
             /\ pc' = "recover2"
        ELSE /\ live' = live
             /\ staged' = staged
             /\ hold' = hold
             /\ pc' = "inspect"
    /\ interrupted' = TRUE
    /\ UNCHANGED <<intent, outcome, tries>>

RecoverSwappedBack ==
    /\ pc = "recover2"
    /\ live' = hold
    /\ hold' = "none"
    /\ pc' = "inspect"
    /\ UNCHANGED <<staged, intent, outcome, tries, interrupted>>

RecoverAsideFails ==
    /\ pc = "begin"
    /\ hold = "L"
    /\ live = "none"
    /\ staged = "S"
    /\ pc' = "halt"
    /\ outcome' = IF RecoverAsideIntervenes THEN "intervention" ELSE "failed"
    /\ UNCHANGED <<live, staged, hold, intent, tries, interrupted>>

RecoverSwappedFails ==
    /\ pc = "begin"
    /\ hold = "L"
    /\ live = "S"
    /\ staged = "none"
    /\ pc' = "halt"
    /\ outcome' = IF RecoverSwappedIntervenes THEN "intervention" ELSE "failed"
    /\ UNCHANGED <<live, staged, hold, intent, tries, interrupted>>

RecoverSwappedBackFails ==
    /\ pc = "recover2"
    /\ pc' = "halt"
    /\ outcome' = IF RecoverSwappedBackIntervenes THEN "intervention" ELSE "failed"
    /\ UNCHANGED <<live, staged, hold, intent, tries, interrupted>>

RecoverIdle ==
    /\ pc = "begin"
    /\ ~ (hold = "L" /\ live = "none" /\ staged = "S")
    /\ ~ (hold = "L" /\ live = "none" /\ staged = "none")
    /\ ~ (hold = "L" /\ live = "S" /\ staged = "none")
    /\ pc' = "inspect"
    /\ UNCHANGED <<live, staged, hold, intent, outcome, tries, interrupted>>

InspectLanded ==
    /\ pc = "inspect"
    /\ intent # "none"
    /\ ConsultIntent
    /\ live = "S"
    /\ staged = "L"
    /\ hold = "none"
    /\ pc' = "clear"
    /\ UNCHANGED <<live, staged, hold, intent, outcome, tries, interrupted>>

InspectLandedSyncFails ==
    /\ pc = "inspect"
    /\ intent # "none"
    /\ ConsultIntent
    /\ live = "S"
    /\ staged = "L"
    /\ hold = "none"
    /\ pc' = "halt"
    /\ outcome' = IF LandedSyncIntervenes THEN "intervention" ELSE "failed"
    /\ UNCHANGED <<live, staged, hold, intent, tries, interrupted>>

InspectMismatch ==
    /\ pc = "inspect"
    /\ intent # "none"
    /\ ConsultIntent
    /\ ~ (live = "L" /\ staged = "S")
    /\ ~ (live = "S" /\ staged = "L" /\ hold = "none")
    /\ pc' = "halt"
    /\ outcome' = "intervention"
    /\ UNCHANGED <<live, staged, hold, intent, tries, interrupted>>

InspectHoldOccupied ==
    /\ pc = "inspect"
    /\ hold # "none"
    /\ NoReplace
    /\ (intent = "none" \/ ~ConsultIntent \/ (live = "L" /\ staged = "S"))
    /\ pc' = "halt"
    /\ outcome' = "intervention"
    /\ UNCHANGED <<live, staged, hold, intent, tries, interrupted>>

InspectExchange ==
    /\ pc = "inspect"
    /\ (intent = "none" \/ ~ConsultIntent \/ (live = "L" /\ staged = "S"))
    /\ ~ (intent # "none" /\ ConsultIntent /\ live = "S" /\ staged = "L")
    /\ (hold = "none" \/ ~NoReplace)
    /\ pc' = "exchange"
    /\ intent' = IF IntentFirst THEN "exchange" ELSE intent
    /\ UNCHANGED <<live, staged, hold, outcome, tries, interrupted>>

ExchangeOk ==
    /\ pc = "exchange"
    /\ live' = staged
    /\ staged' = live
    /\ pc' = "sync"
    /\ UNCHANGED <<hold, intent, outcome, tries, interrupted>>

ExchangeUnsupported ==
    /\ pc = "exchange"
    /\ pc' = "fb1"
    /\ intent' = IF IntentFirst THEN "fallback" ELSE intent
    /\ UNCHANGED <<live, staged, hold, outcome, tries, interrupted>>

ExchangeFails ==
    /\ pc = "exchange"
    /\ live = "L"
    /\ staged = "S"
    /\ pc' = "halt"
    /\ outcome' = "failed"
    /\ intent' = "none"
    /\ UNCHANGED <<live, staged, hold, tries, interrupted>>

LiveToHold ==
    /\ pc = "fb1"
    /\ IF hold = "none" \/ ~NoReplace
        THEN /\ hold' = live
             /\ live' = "none"
             /\ pc' = "fb2"
             /\ outcome' = outcome
        ELSE /\ hold' = hold
             /\ live' = live
             /\ pc' = "halt"
             /\ outcome' = "failed"
    /\ UNCHANGED <<staged, intent, tries, interrupted>>

StagedToLive ==
    /\ pc = "fb2"
    /\ IF live = "none" \/ ~NoReplace
        THEN /\ live' = staged
             /\ staged' = "none"
             /\ pc' = "fb3"
             /\ outcome' = outcome
        ELSE /\ live' = live
             /\ staged' = staged
             /\ pc' = "halt"
             /\ outcome' = IF StagedToLiveIntervenes THEN "intervention" ELSE "failed"
    /\ UNCHANGED <<hold, intent, tries, interrupted>>

HoldToStaged ==
    /\ pc = "fb3"
    /\ IF staged = "none" \/ ~NoReplace
        THEN /\ staged' = hold
             /\ hold' = "none"
             /\ pc' = "sync"
             /\ outcome' = outcome
        ELSE /\ staged' = staged
             /\ hold' = hold
             /\ pc' = "halt"
             /\ outcome' = IF HoldToStagedIntervenes THEN "intervention" ELSE "failed"
    /\ UNCHANGED <<live, intent, tries, interrupted>>

FallbackFails ==
    /\ pc = "fb1"
    /\ live' = "L"
    /\ staged' = "S"
    /\ hold' = IF hold = "X" THEN "X" ELSE "none"
    /\ intent' = "none"
    /\ outcome' = "failed"
    /\ pc' = "halt"
    /\ UNCHANGED <<tries, interrupted>>

FallbackStopped ==
    /\ pc \in {"fb2", "fb3"}
    /\ pc' = "halt"
    /\ outcome' = IF LateFallbackIntervenes THEN "intervention" ELSE "failed"
    /\ UNCHANGED <<live, staged, hold, intent, tries, interrupted>>

SyncOk ==
    /\ pc = "sync"
    /\ pc' = "clear"
    /\ UNCHANGED <<live, staged, hold, intent, outcome, tries, interrupted>>

SyncFails ==
    /\ pc = "sync"
    /\ pc' = "halt"
    /\ outcome' = "intervention"
    /\ UNCHANGED <<live, staged, hold, intent, tries, interrupted>>

ClearIntent ==
    /\ pc = "clear"
    /\ intent' = "none"
    /\ outcome' = "ok"
    /\ pc' = "halt"
    /\ UNCHANGED <<live, staged, hold, tries, interrupted>>

Crash ==
    /\ pc \in {"exchange", "fb1", "fb2", "fb3", "sync", "clear", "recover2"}
    /\ tries = 0
    /\ pc' = "crashed"
    /\ UNCHANGED <<live, staged, hold, intent, outcome, tries, interrupted>>

Resume ==
    /\ pc = "crashed"
    /\ tries = 0
    /\ tries' = 1
    /\ pc' = "begin"
    /\ UNCHANGED <<live, staged, hold, intent, outcome, interrupted>>

Halt ==
    /\ pc = "halt"
    /\ UNCHANGED vars

Next ==
    \/ RecoverAside
    \/ RecoverSwapped
    \/ RecoverSwappedBack
    \/ RecoverAsideFails
    \/ RecoverSwappedFails
    \/ RecoverSwappedBackFails
    \/ RecoverIdle
    \/ InspectLanded
    \/ InspectLandedSyncFails
    \/ InspectMismatch
    \/ InspectHoldOccupied
    \/ InspectExchange
    \/ ExchangeOk
    \/ ExchangeUnsupported
    \/ ExchangeFails
    \/ LiveToHold
    \/ StagedToLive
    \/ HoldToStaged
    \/ FallbackFails
    \/ FallbackStopped
    \/ SyncOk
    \/ SyncFails
    \/ ClearIntent
    \/ Crash
    \/ Resume
    \/ Halt

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ live \in Names
    /\ staged \in Names
    /\ hold \in Names
    /\ tries \in 0..1

TreesKept ==
    /\ (live = "L" \/ staged = "L" \/ hold = "L")
    /\ (live = "S" \/ staged = "S" \/ hold = "S")
    /\ (HoldStart = "X" => (live = "X" \/ staged = "X" \/ hold = "X"))

SuccessExchanged ==
    outcome = "ok" => (live = "S" /\ staged = "L" /\ hold = "none")

FailedRestored ==
    outcome = "failed" => (live = "L" /\ staged = "S")

IntentBeforeMove ==
    (outcome # "ok" /\ (live # "L" \/ staged # "S")) => intent # "none"

RecoveredOriginal ==
    (pc = "inspect" /\ interrupted) => (live = "L" /\ staged = "S" /\ hold = "none")
====
