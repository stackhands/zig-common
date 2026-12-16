An elf_safe rewrite parses the ELF into a local arena.
That arena is dropped on every return.
A refusal and a failed parse drop it too.
