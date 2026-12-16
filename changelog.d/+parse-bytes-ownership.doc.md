I documented that every returned string and slice is allocated from the
allocator argument, and that no field can be freed on its own.
A failed parse leaves its partial allocations in that allocator, so a
caller that does not use an arena leaks them.
