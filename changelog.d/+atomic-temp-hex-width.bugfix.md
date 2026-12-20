Zero-pad the 64-bit random hex suffix in `atomic.writeTempLeaf` (`{x:0>16}`) so temporary file names always have a fixed 16-character hex token even when the top nibble is zero.
