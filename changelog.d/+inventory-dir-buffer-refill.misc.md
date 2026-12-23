`scanModulesDirs` allocates its own 64 KiB `fsx.DirIter` buffer and frees that buffer once.
`loadInventoryDir` allocates its own 64 KiB `fsx.DirIter` buffer and frees that buffer once.
The refill test counts one 64 KiB directory buffer and one free of that buffer.
The walks keep the note that a getdents64 name points into the buffer until the next refill.
