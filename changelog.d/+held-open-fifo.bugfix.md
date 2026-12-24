`writeHeld` inspects an existing destination with `O_NONBLOCK` and `O_NOCTTY`, so a readable FIFO at that name does not block the open.
`writeHeld` replaces that FIFO.
The replacement keeps the mode of the inspected descriptor.
`writeHeld` applies that mode after `writeAll`, so a replaced FIFO keeps a set-user-ID or set-group-ID bit that `write(2)` clears.
