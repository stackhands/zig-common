`proc.groupAlive` returns false for a malformed `/proc` directory record.
`fsx.direntAt` is public, and `groupAlive` reads each record with it.
The name stays inside the record and ends at the first zero byte.
