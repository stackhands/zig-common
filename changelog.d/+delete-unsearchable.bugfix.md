An empty directory whose mode denies search is removed by `fsx.deleteTree`.
On `error.AccessDenied`, the directory mode is set to `0o700` and the removal is tried once more.
`tempfile.TemporaryDirectory` does the same cleanup.
