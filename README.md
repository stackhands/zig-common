<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="branding/logo/logo-dark.svg">
    <img src="branding/logo/logo-light.svg" alt="zig-common" width="420">
  </picture>
</p>

# zig-common

<!-- docs:start -->
The pieces the stackhands Zig tools share: Linux system calls with named
errors, file handling checked on the open descriptor, running a child
program, gzip in place and the `.licensed-logs` list, and command-line
plumbing.

Documentation: <https://stackhands.github.io/zig-common/>

It holds only what at least two tools need, or what one tool needs in a form
the next port will reuse. It is Linux only and needs Zig 0.17.1.

## Use it from a tool

```zig
// build.zig.zon
.dependencies = .{
    .zig_common = .{
        .url = "git+https://github.com/stackhands/zig-common#<commit>",
        .hash = "<hash zig fetch prints>",
    },
},
```

```zig
// build.zig
const common = b.dependency("zig_common", .{ .target = target, .optimize = optimize });
mod.addImport("zig_common", common.module("zig_common"));
```

`zig fetch --save git+https://github.com/stackhands/zig-common#<commit>` writes
the entry and its hash.

## Modules

| module | what it does |
|---|---|
| `sys` | `std.os.linux` calls with EINTR retried and errno mapped to a Zig error set |
| `fsx` | open without following a final symbolic link (`openReadOnlyNoAtime`, `openRegularNoAtime`, `adviseDontNeed`), checks on the descriptor (`fstat`, `statx` with minimal `STATX` masks, `AT_STATX_DONT_SYNC`, and `STATX_MNT_ID`), `ioctl(FICLONE)` reflink + `copy_file_range(2)` copy that renames into place, line append, atomic replace keeping owner, mode and access ACLs, cross-filesystem move with strict or portable ACL handling, 64 KiB `getdents64` directory iteration with stack-borrowed `DirIter.initBorrowed` and `Entry.ino`, `fgetxattr(2)`, `rm -rf` that never follows links, `realpath` through `/proc/self/fd`, and `openat2(RESOLVE_BENEATH)` |
| `fsprofile` | kernel-magic (`statfs(2)`) and FUSE-disambiguated (`/proc/self/mountinfo`) filesystem profiling (ext4, XFS, Btrfs, F2FS, ZFS, bcachefs, tmpfs, overlayfs, squashfs, EROFS, GPFS/Spectrum Scale, Lustre, BeeGFS, CephFS, PanFS, WekaFS, NFS, CIFS/SMB, AFS, 9p, CernVM-FS, GVFS, SSHFS, VirtioFS), live CernVM-FS virtual xattr telemetry (`user.revision`, `user.version`, `user.proxy`, `user.nioerr`, `user.nclg`), and Lustre LOV stripe parsing (`lustre.lov`) |
| `uring` | batched `IORING_OP_STATX` and `IORING_OP_UNLINKAT` (`unlinkAtAll`) via Linux 6.1+ `IORING_SETUP_SINGLE_ISSUER \| IORING_SETUP_DEFER_TASKRUN` `io_uring`, reusable zero-alloc `ScratchSlab`, `fsprofile`-driven `AT_STATX_DONT_SYNC` flags, and transparent synchronous fallback |
| `simd` | portable two-byte rare-byte SIMD substring finder (`Finder`) and `@Vector` byte scan/count helpers (`findByte`, `countByte`) wired into `relocate` and `inventory` |
| `landlock` | Linux Landlock filesystem sandboxing (ABI v1–v6) with best-effort graceful downgrade on older kernels |
| `mount` | new Linux mount API helpers (`open_tree`, `mount_setattr`, `move_mount`) for FD-anchored read-only bind protection |
| `userns` | unprivileged Linux user + mount namespace entry and direct `mount(2)` helpers |
| `mountinfo` | `/proc/self/mountinfo` parser, octal unescaping, mount-id / longest-prefix lookup, and the location of a path on its device |
| `proc` | run a program by absolute path with an empty signal mask, default handlers and no descriptors above 2, by default in its own session; `pidfd_open(2)` + `poll(2)` waiting (zero busy-wait), `pidfd_send_signal`, `close_range` with `/proc/self/fd` fallback, stdin/stdout/stderr caps, optional deadline and cancel flag; `which` looks a name up in an explicit PATH |
| `lmod` | direct, shell-free Lmod client (`lmod python <op>` and `--terse avail`) with `fsx.Stat.isReg` binary checks |
| `logs` | `gzip -9` in place with gzip's header (name, mtime, OS byte), owner, mode and times kept; the temporary archive is closed before it is renamed; rewrite of `.licensed-logs` entries |
| `env` | the environment as raw bytes with getenv's first-entry rule, duplicate names found, a child environment built with each name once, shell name check |
| `env_scrub` | shared list of install-location environment variables cleared before running a child command |
| `state` | private files in a shared directory: trusted only when the open file is a regular file of this user with one link and no group or other bits, a lock trusted the same way, atomic 0600 writes; `RootLock` (single-user) and `GroupLock` (shared group-writable `0660`, supplementary-group verified) flock gates plus POSIX record locks on sidecars, with clock-based deadlines |
| `elf` | zero-libc 64-bit ELF parser (`PT_INTERP`, `PT_DYNAMIC`, `DT_NEEDED`, `DT_RPATH`, `DT_RUNPATH`, `.dynstr` alias check), `$ORIGIN` expansion, `ld.so.conf` parsing, and `NT_GNU_BUILD_ID` / `NT_GNU_ABI_TAG` note reading |
| `elfinfo` | ELF32 and ELF64 files, little and big endian, read from a byte slice with every offset checked and every count capped: program headers, the dynamic section through `PT_DYNAMIC` (`DT_NEEDED`, `DT_SONAME`, `DT_RPATH`, `DT_RUNPATH`, flags), dynamic symbols sized by `DT_HASH` or `DT_GNU_HASH` with their versions, GNU properties and build id, copy relocations, the exported interface of a library and its `diff`, a loader-order resolver that does no file system access, and `mapFile` (mmap, read fallback, size limit) |
| `dirseal` | journaled temporary chmod for read-only directories so relocation or publication can update entries and restore modes and ACLs on commit or crash recovery |
| `relocate` | prefix rewriting across a directory tree: ELF `DT_RPATH`/`DT_RUNPATH` and `PT_INTERP` checks, SIMD fast-skip binary string shortening (`Mode.strict` / `Mode.lenient`), `d_ino`-sorted traversal, text/shebang rewriting, `__pycache__` scrubbing, and read-only `scanTree` preflight |
| `swap` | atomic directory exchange (`renameat2(RENAME_EXCHANGE)`) with three-rename fallback, pinned-parent checks, and crash recovery (`recoverInterrupted`) |
| `json` | a JSON reader with Python's two string encodings (surrogateescape text, one byte per code point), Python values, and `json.dumps(indent=N, sort_keys=True)` byte for byte, float repr included |
| `toml` | pure-Zig TOML 1.0 parser with line/column diagnostics, bounded nesting (`max_depth = 64`), and Python `tomllib` parity |
| `inventory` | signed per-shard `eb-stack-inventory-v1` module inventories (Ed25519 + SHA-256) and cross-target `eb-where` lookup |
| `pytext` | byte strings as Python text: the surrogateescape character, the 'replace' decoder, str.isspace, strip and split, shlex.quote |
| `time` | monotonic clock, proleptic Gregorian civil dates, and RFC 3339 UTC formatting |
| `atomic` | `atomic_write`: replace a file only after its bytes, owner, mode and every ACL form (GPFS NFSv4, NFSv4, POSIX access) are durable and read back, and the temporary file has been closed; fault points before write, fsync and rename |
| `anchor` | a directory tree opened once from its root descriptor: later calls name one component under that descriptor, so a symlink planted in the path is not followed; ancestor inodes are recorded when the directory is opened |
| `syslog` | events to a collector: a `unix:`, `journal:`, `udp:` or `tcp:` target, RFC 5424 and native journald framing for the `Identity` the caller names, and `send`, the transport alone, with a timeout; nothing here fails the caller |
| `cli` | messages to stdout and stderr that ignore a closed stream, exit code 2 for a refused invocation, the version line |
| `argparse` | a declarative argument parser compatible with Python 3.14 argparse, with a lenient policy preset for Slurm TaskProlog tools |

## The stackhands command

`zig build stackhands` builds the static `stackhands` binary.
`stackhands TOOL ARGS...` runs `eb-local`, `eb-pipeline`, `eb-staged-rebuild`, `eessi-arch-guard` or `eb-keep-logs` from `PATH` with those arguments.
`stackhands mcp` serves ten fixed read-only commands of those tools over the Model Context Protocol on stdin and stdout.
`docs/orgmode/reference/stackhands.org` describes both.

## Test

```bash
zig build test --summary all
```

`zig build formal -Dtla2tools=/path/to/tla2tools.jar` runs the Lean 4 proofs and the Temporal Logic of Actions models in `formal/`.
Install `elan` so that `lean` is on `PATH`.
`formal/lean-toolchain` pins `leanprover/lean4:v4.34.1`.
`elan` reads that pin from `formal/`.
The first Lean run needs the network to fetch that pin.
Install `java` for the Temporal Logic of Actions model checker.
The `-Dtla2tools` option names `tla2tools.jar`.
`formal/COVERAGE.md` lists those checks.
`zig build comparator` checks the Lean 4 solutions against the statements in `formal/ComparatorChallenges/`.

## Compatibility

[COMPAT.md](https://github.com/stackhands/zig-common/blob/main/COMPAT.md) lists the library version, the Zig version, and the tool
versions built on each.

## License

MIT, see [LICENSE](https://github.com/stackhands/zig-common/blob/main/LICENSE).

<!-- stackhands:begin -->
## Part of stackhands

zig-common is one of the [stackhands](https://github.com/stackhands) tools for building, installing and maintaining an HPC software stack with EasyBuild on top of EESSI. See [supersurf.rgoswami.me](https://supersurf.rgoswami.me/) for the full stack walkthrough and comparison with stock EasyBuild, EESSI and Slurm.

| Tool | Job | Docs |
|---|---|---|
| [eb-stack](https://github.com/stackhands/eb-stack) | Turn conda-forge, Spack, PyPI, CRAN and Cargo recipes into easyconfigs; solve, shard and plan an EasyBuild build list | [docs](https://eb-stack.rgoswami.me/) |
| [eb-staged-rebuild](https://github.com/stackhands/eb-staged-rebuild) | Rebuild an installation beside the live one and swap it in, for a stack outside CernVM-FS that jobs read during the rebuild | [docs](https://stackhands.github.io/eb-staged-rebuild/) |
| [eessi-arch-guard](https://github.com/stackhands/eessi-arch-guard) | Reload EESSI and apply hardware-keyed [[env]] rules in a Slurm task that inherited a stack loaded for another CPU or GPU, as srun from a login shell does | [docs](https://stackhands.github.io/eessi-arch-guard/) |
| [eb-local](https://github.com/stackhands/eb-local) | Build on EESSI-extend inside a Slurm job's node-local disk, compile with RPATH, list/uninstall per CPU target, and export/promote/import signed relocatable module closures | [docs](https://stackhands.github.io/eb-local/) |
| [eb-keep-logs](https://github.com/stackhands/eb-keep-logs) | Keep a failed EasyBuild command's own output, which --tmp-logdir does not; rotate a pipeline's log tree | [docs](https://stackhands.github.io/eb-keep-logs/) |
| [eb-pipeline](https://github.com/stackhands/eb-pipeline) | Drive a site's EasyBuild builds and signed closure publication from one site file, through eb-stack, eb-local, eb-staged-rebuild and eb-keep-logs | [docs](https://stackhands.github.io/eb-pipeline/) |
| [rfc9162](https://github.com/stackhands/rfc9162) | Append-only Merkle logs hashed as RFC 9162, with tiled storage and signed checkpoints | [docs](https://stackhands.github.io/rfc9162/) |
| **zig-common** | The shared Zig library under the Zig tools: system calls, checked files, ELF/relocation/swap primitives, and child processes | [docs](https://stackhands.github.io/zig-common/) |
| [easybuild-workflow-template](https://github.com/stackhands/easybuild-workflow-template) | Content-addressed Snakemake workflow template for reproducible EasyBuild user prefixes and closure exports on EESSI | [docs](https://stackhands.github.io/easybuild-workflow-template/) |
<!-- stackhands:end -->
