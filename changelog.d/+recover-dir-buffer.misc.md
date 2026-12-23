`recoverTree` reuses one 64 KiB directory buffer.
`sweepReady`, `namesOnInode`, and `linksInTree` share it.
Each listed name is copied before the next directory is listed.
`README.md`, `docs/orgmode/contributing.org` and `formal/COVERAGE.md` say how to run `zig build formal` and what that step needs.
