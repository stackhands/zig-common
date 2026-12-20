# Compatibility

| zig-common | Zig | tools built on it |
|---|---|---|
| 0.22.7 | 0.17.1 | eb-local, eb-staged-rebuild, eb-keep-logs, eessi-arch-guard, and eb-pipeline (zero-pad `atomic.writeTempLeaf` random hex tag to 16 hex digits) |
| 0.22.6 | 0.17.1 | eb-local, eb-staged-rebuild, eb-keep-logs, eessi-arch-guard, and eb-pipeline (`swap` uses `(dev, ino)` identity in `<staged>.swap-intent` without writing `.swap-generation` inside sealed directories, and exports `swap.clearIntent`) |
| 0.22.5 | 0.17.1 | eb-local, eb-staged-rebuild, eb-keep-logs, eessi-arch-guard, and eb-pipeline (report the failing ancestor path in `state.openStateRoot` for `RootLock`/`GroupLock` and align `tests/test_fs_lock_parity.py` with hardened temp-file and symlink-ancestor contracts) |
| 0.22.4 | 0.17.1 | eb-local, eb-staged-rebuild, eb-keep-logs, eessi-arch-guard, and eb-pipeline (handle Ubuntu `kernel.apparmor_restrict_unprivileged_userns=1` cleanly in `userns` tests and lift the sysctl in CI so namespace tests run on Ubuntu runners) |
| 0.22.3 | 0.17.1 | eb-local, eb-staged-rebuild, eb-keep-logs, eessi-arch-guard, and eb-pipeline (hardened `uring`, `landlock`, `userns`, `mount`, `mountinfo`, `fsprofile`, `sys`/`cli`, `anchor`, `proc`, `fsx`, `dirseal` v2 journals, `swap` nonce intents, `atomic` `O_TMPFILE`/parent-fd pinning, `state` `O_NOFOLLOW` + `F_OFD_SETLK`, `syslog` RFC 5424/journald validation, `logs` `RENAME_NOREPLACE`, `toml` arena ownership & depth caps, `elf`/`elfinfo` segment validation, `inventory` symlink/cycle guards, `relocate` safe `.dynstr` & publish checks, `argparse` ownership/subcommand validation) |
| 0.22.2 | 0.17.1 | eb-local, eb-staged-rebuild, eb-keep-logs, eessi-arch-guard, and eb-pipeline (complete `README.md`, `index.org`, and `reference/api.org` documentation for `simd`, `uring`, `fsx`, `landlock`, `mount`, `toml`, `inventory`, `userns`, `lmod`, `time`, `syslog`, `argparse`, and `env_scrub`; removed dead pull-request link from `CHANGELOG.md`) |
| 0.22.1 | 0.17.1 | eb-local, eb-staged-rebuild, eb-keep-logs, eessi-arch-guard, and eb-pipeline (`elf.parseFd`/`elf.parseBytes` allocator ownership documented; neutral site name in TOML parity fixture) |
| 0.22.0 | 0.17.1 | eb-local, eb-staged-rebuild, eb-keep-logs, and eessi-arch-guard on their next releases (new `simd` rare-byte two-lane prefilter module; `uring.BatchStat` uses `IORING_SETUP_SINGLE_ISSUER` / `DEFER_TASKRUN`, reusable `ScratchSlab`, and `unlinkAtAll`; `fsx` adds `DirIter.initBorrowed`, `Entry.ino`, `openReadOnlyNoAtime`, `adviseDontNeed`, and minimal `STATX` masks; `fsprofile.probePath` matches `probeFd` Lustre stripe sizing; `test_support.scratchRoot` honors `ZIG_TEST_TMPDIR`/`TMPDIR`) |
| 0.21.0 | 0.17.1 | eb-local and eb-staged-rebuild on their next releases (`lmod.findCmd` uses `Stat.isReg`; a group lock must be mode 0660; `relocate` frees the ELF arena and the prefix temporaries); new `toml` and `inventory` modules and the `eb-where` program; eb-keep-logs and eessi-arch-guard build against it unchanged |
| 0.20.0 | 0.17.1 | eb-local and eb-staged-rebuild on their next releases (a rewrite under a directory with a default POSIX ACL on GPFS drops the inherited ACL before restoring the mode-derived one; `elfinfo` diffs report versioned-symbol and symbol-kind regressions); new `fsprofile`, `uring`, `mount` and `userns` modules; eb-keep-logs and eessi-arch-guard build against it unchanged |
| 0.19.1 | 0.17.1 | eb-local and eb-staged-rebuild on their next releases (`relocate` applies a ready file found in a directory that group or others can write, sticky or not, to the names beside it alone and splits the hard link; a file swapped in during recovery ends in `error.Refused`); eb-keep-logs and eessi-arch-guard build against it unchanged |
| 0.19.0 | 0.17.1 | eb-local, eb-staged-rebuild, eb-keep-logs and eessi-arch-guard on their next releases (`relocate` and `dirseal` return `error.Refused` on a recovery file the caller could not have left; copies drop set-id bits their owner or group did not have; `proc.which` skips an empty `PATH` entry; `elf` and `elfinfo` cap symbol work) |
| 0.18.2 | 0.17.1 | eb-local and eb-staged-rebuild on their next releases (`elfinfo.resolveNeeded` searches no inherited `DT_RPATH` for an object that has `DT_RUNPATH`) |
| 0.18.1 | 0.17.1 | eb-local and eb-staged-rebuild on their next releases (`relocate` rewrites a prefix that follows an option directly, as in `-L/prefix/lib`); eb-keep-logs and eessi-arch-guard build against it unchanged |
| 0.18.0 | 0.17.1 | eb-staged-rebuild and eb-local on their next releases (`elfinfo` reads ELF32 and ELF64 files of either byte order: dynamic section, exported interface, copy relocations, `resolveNeeded`; `relocate` pads a shortened path with `/` in place of NUL bytes and takes a deferred flush; `dirseal` carries a `Flush` policy); eb-keep-logs and eessi-arch-guard build against it unchanged |
| 0.17.0 | 0.17.1 | eb-local, eb-staged-rebuild, eb-keep-logs and eessi-arch-guard on their next releases (`mountinfo` and `time` shared modules, `fsx.ensureDir`, `relocate` and `dirseal` hardening, `elf` / `syslog` / `state` / `json` bounds checks, `docs/tools/test_export.py`); eb-keep-logs builds against it in CI |
| 0.16.0 | 0.17.1 | eb-local, eb-keep-logs and eessi-arch-guard on their next releases (`atomicWriteAtWhy` reports a failed `atomicWriteAt` step with the OSError text Python prints; `fsx.DirIter` returns `error.Unexpected` for a malformed directory record); eb-keep-logs builds against it in CI |
| 0.15.0 | 0.17.1 | eb-local, eb-keep-logs and eessi-arch-guard on their next releases (`fsx.Stat.atime`, `fsx.Stat.mtime` and `fsx.Stat.ctime` are `fsx.Timestamp`, `i64` seconds and nanoseconds; `anchor` opens a directory tree from one root descriptor); eb-keep-logs builds against it in CI |
| 0.14.1 | 0.17.1 | eb-local, eb-keep-logs and eessi-arch-guard on their next releases (`fsx.absPath` joins a relative path onto `/` with one slash; `json.toPy` keeps a duplicate key at its first index; `state.writePrivate` keeps a name near 255 bytes; directory rewind compiles on 32-bit Linux); eb-keep-logs builds against it in CI |
| 0.14.0 | 0.17.1 | eb-local, eb-keep-logs and eessi-arch-guard on their next releases (`fsx.absPath` returns `Error` as well as `Allocator.Error`; a removed working directory is `error.NotFound`); eb-keep-logs builds against it in CI |
| 0.13.0 | 0.17.1 | eb-local 3.5.0; eb-keep-logs and eessi-arch-guard on their next releases (`syslog` without the functions that take no `Identity`; `emitFor` and `send` are unchanged); eb-keep-logs builds against it in CI |
| 0.12.0 | 0.17.1 | eb-keep-logs (`syslog.emitFor` with its own `Identity`) and eessi-arch-guard (`syslog.send`, the transport under its own formatting) on their next releases; eb-keep-logs builds against it in CI |
| 0.11.0 | 0.17.1 | eb-keep-logs and eessi-arch-guard on their next releases (`syslog`: the RFC 5424 and journald emitter each carried a copy of); eb-keep-logs builds against it in CI |
| 0.10.0 | 0.17.1 | eessi-arch-guard and eb-staged-rebuild (`fsx.mkdtemp`, `fsx.normPath`, `fsx.absPath`); eb-keep-logs builds against it in CI |
| 0.9.0 | 0.17.1 | eessi-arch-guard on its next release (proc.killGroup); eb-keep-logs builds against it in CI |
| 0.8.1 | 0.17.1 | eb-local 2.0.0 (its first Zig release) to 2.4.0; eb-staged-rebuild, eb-keep-logs and eessi-arch-guard on their next releases (umask read without changing it, std names without deprecated aliases) |
| 0.8.0 | 0.17.1 | eb-staged-rebuild 1.0.0 (errno text as Python prints it, from the errno the kernel gave); eb-keep-logs builds against it in CI |
| 0.7.0 | 0.17.1 | eb-staged-rebuild (Zig port; exec errors and the ledger group stop of its build-events path); eb-keep-logs builds against it in CI |
| 0.6.0 | 0.17.1 | eb-staged-rebuild (Zig port; failing fault points in its -Dtest-ops artifact); eb-keep-logs builds against it in CI |
| 0.5.0 | 0.17.1 | eb-staged-rebuild (Zig port; bounded ledger call); eb-keep-logs builds against it in CI |
| 0.4.0 | 0.17.1 | eb-staged-rebuild (Zig port); eb-keep-logs builds against it in CI |
| 0.3.0 | 0.17.1 | eb-staged-rebuild (Zig port; `-Dtest-ops` test artifact); eb-keep-logs builds against it in CI |
| 0.2.0 | 0.17.1 | eb-staged-rebuild (Zig port); eb-keep-logs builds against it in CI |
| 0.1.0 | 0.17.1 | eb-keep-logs 0.2.0 |

A Zig upgrade lands here first, as one commit, after `zig build test` passes
on the new version; each tool then moves to it in a commit of its own. The
scheduled CI job builds every tool against `main`, so a library change that
breaks a tool shows before the tool moves to it.

## Where errno text differs from Python

`sys.describe` prints glibc's `strerror` text, as Python's `os.strerror` does,
for every errno the Zig standard library's `linux.E` names. An errno it does
not name prints `[Errno N] Unknown error N`. On x86_64, errno 133 is
`HWPOISON`, `[Errno 133] Memory page has hardware error`, and errno 134 is
not a named errno: both glibc and this library print `[Errno 134] Unknown
error 134`.

