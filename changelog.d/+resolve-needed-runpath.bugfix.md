`elfinfo.resolveNeeded` searches no `DT_RPATH` for an object that has `DT_RUNPATH`: the inherited list is skipped along with the object's own, as the loader does.
