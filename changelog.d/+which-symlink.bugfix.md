Relative PATH entries stay lexical in `which`.
A symlink in an entry remains in the absolute path.
The lookup joins that entry onto the working directory.
Lexical `..` removal stays when it names the file that was checked.
