`copyTreeWalk` allocates one 64 KiB directory buffer and reuses it for every directory.
`removeTree` allocates one 64 KiB directory buffer when a directory must be listed, and reuses it for every directory.
Each dirent name is copied before the buffer is listed again.
