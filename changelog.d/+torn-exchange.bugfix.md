`commitRename` returns `Torn` only after `RENAME_EXCHANGE` has returned
and the inodes do not match. A slot that differs before that call is
still `Changed`. When the destination inode is already the new file,
`writeAt` returns success and leaves a file planted on the temporary
name. Any other `Torn` is reported as `Changed`, and `writeAt` does not
rename again.
