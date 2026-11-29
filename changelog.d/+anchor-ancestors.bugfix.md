`open` treats a path of only slashes as the filesystem root, including `//` and `///`, and stores it as `/` with an empty ancestor list.

`Root.ancestors` lists the filesystem root first and then each directory above the opened directory. The opened directory is left out, and the filesystem root's own list stays empty.

`child` copies that list and appends the parent plus each directory a multi-component relative path opens before the last component.
