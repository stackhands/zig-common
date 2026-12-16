A relative path is normalized when `absPath` fails for any reason other
than out of memory, including a removed working directory.
Temporary buffers used to rewrite a prefix are freed.
The temporary name of a replaced symbolic link is freed.
