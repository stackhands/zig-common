A failed parent flush on an already-landed retry of `swapDirectories` returns `NeedsIntervention` and keeps the exchanged trees and the intent.
`recoverInterrupted` returns `NeedsIntervention` when `restoreFallback` fails and the names are not the original pair.
The Temporal Logic of Actions model and the Lean 4 proofs check that a failure after a landed rename or exchange needs intervention.
A successful parent flush on that retry continues.
