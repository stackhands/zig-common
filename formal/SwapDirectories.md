# Swap directories

`formal/SwapDirectories.lean` covers `swapDirectories`, `Id.eql` and `fallbackState` in `src/swap.zig`.
`Id.eql` compares both the device and the inode.
A landed pair is already landed.
The original pair proceeds.
A foreign pair is a mismatch.
An absent intent proceeds.
`fallbackState` classifies an aside fallback and a swapped fallback.
A hold that is not a directory is neither.

`formal/SwapDirectories.tla` covers the order of `swapDirectories` and `recoverInterrupted` in `src/swap.zig`.
`TreesKept` keeps both original trees, and a tree already at the hold.
`SuccessExchanged` says a successful call leaves the staged tree at live.
`FailedRestored` says a Failed return leaves the original names.
`IntentBeforeMove` says no move occurs before `storeIntent`.
`RecoveredOriginal` says `recoverInterrupted` puts an interrupted fallback back.

`formal/SwapDirectories.cfg` keeps `ConsultIntent`, `RestoreOnRecover`, `IntentFirst` and `NoReplace` true.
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

`formal/broken/IdNeedsDevice.lean` compares only the inode.
`formal/broken/LandedPair.lean` treats a landed pair as a fresh swap.
`formal/broken/ForeignPair.lean` proceeds on a foreign pair.
`formal/broken/SwappedFallback.lean` calls a swapped fallback an aside.
`formal/broken/HoldNotDir.lean` ignores whether the hold is a directory.
Lean must reject each of those files.

`zig build formal` runs `lean --version` in `formal/` before the Lean checks.
Each Lean command runs in `formal/`.
The same step runs the model checker with `-noGenerateSpecTE`.
