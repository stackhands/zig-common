Functions `inventory.scanModulesDirs` and `inventory.loadInventoryDir`
borrow one 64 KiB `fsx.DirIter` buffer.
The same buffer covers the top directory and each module subdirectory.
The shard directory uses that buffer.
Each target directory uses it too.
The inventory root uses it too.
