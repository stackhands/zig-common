`atomic.fsyncDir` opens a directory with `O_DIRECTORY` and `O_NONBLOCK`.
A FIFO at that path returns `ENOTDIR`.
