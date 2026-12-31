//! zig-common: the pieces the stackhands Zig tools share. Linux only.
/// Linux system calls with errno mapped to a Zig error set.
pub const sys = @import("sys.zig");
/// File handling with the checks done on the open file descriptor.
pub const fsx = @import("fsx.zig");
/// Running a child program.
pub const proc = @import("proc.zig");
/// Log files: gzip in place, and the `.licensed-logs` list.
pub const logs = @import("logs.zig");
/// Messages, the exit code for usage errors, and the version line.
pub const cli = @import("cli.zig");
/// Declarative Python 3.14 argparse-compatible argument parser.
pub const argparse = @import("argparse.zig");
/// The environment as the C library sees it.
pub const env = @import("env.zig");
/// Install-location names a child command clears.
pub const env_scrub = @import("env_scrub.zig");
/// Private state files in a directory other users may write.
pub const state = @import("state.zig");
/// JSON as the Python tools these programs replace read and wrote it.
pub const json = @import("json.zig");
/// Pure-Zig TOML 1.0 parser with line/column diagnostics and `tomllib` parity.
pub const toml = @import("toml.zig");
/// Python's view of byte strings.
pub const pytext = @import("pytext.zig");
/// Replacing a file whose owner, mode and ACLs must survive.
pub const atomic = @import("atomic.zig");
/// A directory tree opened once and used through that descriptor.
pub const anchor = @import("anchor.zig");
/// Events to syslog (RFC 5424) and systemd-journald.
pub const syslog = @import("syslog.zig");
/// ELF32 and ELF64 inspection, `.dynstr` alias detection, and EESSI path helpers.
pub const elf = @import("elf.zig");
/// ELF files read from a byte slice: dynamic section, symbols with versions,
/// GNU properties, copy relocations, interface diff, loader-order resolver.
pub const elfinfo = @import("elfinfo.zig");
/// Temporary owner-writable sealing for read-only directories with ACL preservation.
pub const dirseal = @import("dirseal.zig");
/// Prefix relocation for staged and imported trees, with ELF `.dynstr` and `.pyc` guards.
pub const relocate = @import("relocate.zig");
/// Crash-aware sibling directory exchange (`renameat2 RENAME_EXCHANGE` + fallback).
pub const swap = @import("swap.zig");
/// Monotonic clock, proleptic Gregorian civil dates, and RFC 3339 UTC formatting.
pub const time = @import("time.zig");
/// Parsing `/proc/self/mountinfo` entries with kernel octal unescaping.
pub const mountinfo = @import("mountinfo.zig");
/// Per-filesystem Linux capability detection, tuning, and CVMFS/Lustre xattr probes.
pub const fsprofile = @import("fsprofile.zig");
/// Unprivileged Linux Landlock LSM filesystem sandboxing (Linux 5.13+, ABI v1+).
pub const landlock = @import("landlock.zig");
/// Batched asynchronous filesystem operations (`IORING_OP_STATX`, `IORING_OP_UNLINKAT`) via `std.os.linux.IoUring`.
pub const uring = @import("uring.zig");
/// Modern Linux FD-based Mount API (`open_tree`, `mount_setattr`, `move_mount`).
pub const mount = @import("mount.zig");
/// Direct, shell-free Lmod client (`lmod python <op>` and `--terse avail`).
pub const lmod = @import("lmod.zig");
/// Unprivileged Linux user + mount namespace entry and direct `mount(2)` helpers.
pub const userns = @import("userns.zig");
/// Signed, world-readable per-shard module inventories and cross-target `where` lookup.
pub const inventory = @import("inventory.zig");
/// Portable SIMD byte and substring search primitives (`Finder`, `findByte`, `countByte`).
pub const simd = @import("simd.zig");

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("test_support.zig");
    _ = @import("atomic_test.zig");
    _ = @import("state_test.zig");
    _ = @import("proc_test.zig");
    _ = @import("argparse_test.zig");
    _ = @import("elfinfo_test.zig");
    _ = @import("fuzz_bytes_test.zig");
    _ = @import("fuzz_paths_test.zig");
    _ = @import("fuzz_corpus_test.zig");
    _ = @import("frontdoor_test.zig");
    _ = @import("fuzz_frontdoor_test.zig");
    _ = @import("fuzz_mountinfo_test.zig");
}
