`elf.parseFd` and `elf.parseBytes` say who frees a parsed ELF.
Every returned string and slice is allocated from the allocator
argument, and `interp` cannot be freed on its own.
A failed parse leaves its partial allocations in that allocator, and so
does a successful one whose `.dynamic` names a string and has no
`DT_STRTAB`.
A caller that does not use an arena leaks them.
