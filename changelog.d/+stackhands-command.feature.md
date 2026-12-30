`zig build stackhands` builds the static `stackhands` binary.
`stackhands TOOL ARGS...` runs `eb-local`, `eb-pipeline`, `eb-staged-rebuild`, `eessi-arch-guard` or `eb-keep-logs` from `PATH` with the given arguments.
The environment and the descriptors that `execve` keeps pass through.
`stackhands mcp` serves ten fixed read-only commands of those tools over the Model Context Protocol on stdin and stdout.
