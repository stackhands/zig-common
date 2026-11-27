The wait after a closed pipe now sees a set cancel flag.
With `new_session` true, the call kills the group and returns `error.Canceled`.
With `new_session` false, the call signals only the child and returns `error.Canceled`.
With `timeout_ms` set, the old wait ran until the deadline and returned `error.TimedOut`.
A null `timeout_ms` has no deadline, and the old wait did not return `error.TimedOut`.
