`inventory.scanModulesDirs` allocates its own 64 KiB `fsx.DirIter` buffer and reuses that buffer within that function.
`inventory.loadInventoryDir` allocates its own 64 KiB `fsx.DirIter` buffer and reuses that buffer within that function.
`inventory.scanModulesDirs` reuses its buffer for the top directory and each module subdirectory.
`inventory.loadInventoryDir` reuses its buffer for the shard directory, each target directory, and the inventory root.
