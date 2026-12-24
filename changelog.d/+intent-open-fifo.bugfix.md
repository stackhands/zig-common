`loadIntent` opens the swap intent with `O_NONBLOCK` and `O_NOCTTY`, so a readable FIFO at that name does not block the open.
`swapDirectories` refuses that intent with `NeedsIntervention`.
