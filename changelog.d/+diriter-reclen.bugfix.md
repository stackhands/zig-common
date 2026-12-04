`fsx.DirIter` returns `error.Unexpected` for a malformed directory record.
The name stays inside the record and ends at the first zero byte.
`deleteTree` and the tree copy already return that error, so a partial walk does not report success.
