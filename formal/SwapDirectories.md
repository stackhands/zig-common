# Swap directories

`formal/SwapDirectories.lean` covers `swapDirectories`, `recoverInterrupted`, `Id.eql` and `fallbackState` in `src/swap.zig`.
`Id.eql` compares both the device and the inode.
A landed pair has the recorded staged identity at live and the recorded live identity at staged, and `intentChoice` reports `alreadyLanded`.
The original pair still has the recorded identities, and `intentChoice` reports `proceed`.
A pair that matches neither order is a mismatch.
An absent intent proceeds.
`fallbackState` classifies an aside fallback and a swapped fallback.
A hold of any other kind is `none`.
A failed parent flush on an already-landed retry is `NeedsIntervention`.
A successful parent flush on that retry continues.
If the names are not the original pair, `recoverInterrupted` turns a `Failed` return from `restoreFallback` into `NeedsIntervention`.
When the names are the original pair, `recoverInterrupted` keeps that `Failed` return.
A fallback failure after a fallback rename has landed is `NeedsIntervention`.
`formal/ComparatorChallenges/SwapDirectoriesModel.lean` defines the vocabulary of `formal/SwapDirectories.lean`.
`formal/ComparatorChallenges/SwapDirectories.lean` states its nineteen theorems for Comparator.

`formal/SwapDirectories.tla` covers the order of `swapDirectories` and `recoverInterrupted` in `src/swap.zig`.
`TreesKept` keeps both original trees, and a tree already at the hold.
`SuccessExchanged` says a successful call leaves the staged tree at live.
`FailedRestored` says a Failed return leaves the original names.
`IntentBeforeMove` says no move occurs before `storeIntent`.
`RecoveredOriginal` says `recoverInterrupted` puts an interrupted fallback back.
`InspectLandedSyncFails` leaves live as S and staged as L and sets outcome to intervention.
`RecoverAsideFails`, `RecoverSwappedFails` and `RecoverSwappedBackFails` leave live, staged and hold unchanged and set outcome to intervention.
`FallbackFails` restores the original names only at fb1.
`FallbackStopped` leaves live, staged, hold and intent unchanged at fb2 and fb3 and sets outcome to intervention.
The occupied-destination branches of `StagedToLive` and `HoldToStaged` set outcome to intervention.

`formal/SwapDirectories.cfg` keeps `ConsultIntent`, `RestoreOnRecover`, `IntentFirst` and `NoReplace` true.
It keeps each intervention constant true and starts with `OccupiedAt` at none.
`formal/SwapDirectories-broken-intent.cfg` sets `ConsultIntent` false.
On that config the model checker must report a violation of `SuccessExchanged`.
The counterexample is a retry that exchanges the two trees a second time.
`formal/SwapDirectories-broken-recover.cfg` sets `RestoreOnRecover` false.
On that config the model checker must report a violation of `RecoveredOriginal`.
The counterexample leaves the aside fallback as it was.
`formal/SwapDirectories-before-intent.cfg` sets `IntentFirst` false.
On that config the model checker must report a violation of `IntentBeforeMove`.
The counterexample moves before `storeIntent`.
`formal/SwapDirectories-broken-replace.cfg` sets `NoReplace` false and starts with a tree at the hold.
On that config the model checker must report a violation of `TreesKept`.
The counterexample overwrites that hold.
`formal/SwapDirectories-broken-landed-sync.cfg` sets `LandedSyncIntervenes` false.
`formal/SwapDirectories-broken-recover-aside.cfg` sets `RecoverAsideIntervenes` false.
`formal/SwapDirectories-broken-recover-swapped.cfg` sets `RecoverSwappedIntervenes` false.
`formal/SwapDirectories-broken-recover-back.cfg` sets `RecoverSwappedBackIntervenes` false.
`formal/SwapDirectories-broken-late-fallback.cfg` sets `LateFallbackIntervenes` false.
`formal/SwapDirectories-broken-staged-to-live.cfg` sets `StagedToLiveIntervenes` false and starts at fb2 with live occupied.
`formal/SwapDirectories-broken-hold-to-staged.cfg` sets `HoldToStagedIntervenes` false and starts at fb3 with staged occupied.
On each of those seven configs the model checker must report a violation of `FailedRestored`.
Each counterexample returns Failed after a rename or an exchange has landed.

`formal/broken/IdNeedsDevice.lean` compares only the inode.
`formal/broken/LandedPair.lean` treats a landed pair as a fresh swap.
`formal/broken/ForeignPair.lean` proceeds on a foreign pair.
`formal/broken/SwappedFallback.lean` calls a swapped fallback an aside.
`formal/broken/HoldNotDir.lean` ignores whether the hold is a directory.
`formal/broken/LandedRetrySync.lean` returns Failed for a failed parent flush on an already-landed retry.
`formal/broken/RecoveryAside.lean` returns the Failed error of `restoreFallback` unchanged.
`formal/broken/RecoverySwapped.lean` returns Failed for a failed recovery rename of a swapped fallback.
`formal/broken/FallbackLanded.lean` returns Failed after a fallback rename has landed.
Lean must reject each of those files.

`zig build formal` runs `lean --version` in `formal/` before the Lean checks.
Each Lean command runs in `formal/`.
The same step runs the model checker with `-noGenerateSpecTE`.
