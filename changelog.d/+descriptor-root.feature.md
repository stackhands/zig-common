A directory tree can be opened once and then renamed, listed, and
written through that descriptor. `openat2` refuses a symlink in the
path. When the kernel does not provide that call, the open walks one
component at a time and checks the inode.
