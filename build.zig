//! Build steps of zig-common: the library tests, the bounded fuzz run, the
//! parity probes and the formal checks.
const std = @import("std");

fn addLeanFile(b: *std.Build, step: *std.Build.Step, pin: *std.Build.Step, file: []const u8, broken: bool) void {
    const run = b.addSystemCommand(&.{ "lean", file });
    run.setCwd(b.path("formal"));
    run.has_side_effects = true;
    run.step.dependOn(pin);
    if (broken) {
        run.expectExitCode(1);
        run.expectStdOutMatch("Tactic `decide` proved that the proposition");
    }
    step.dependOn(&run.step);
}

const LakeChain = struct {
    head: ?*std.Build.Step = null,
    prev: ?*std.Build.Step = null,
};

// A solution module imports its vocabulary from ComparatorChallenges.
// `lake lean` builds that import. Plain `lean` does not search the package.
// leanprover/lean4#2445 removed Lake's build lock, so each `lake` run waits
// for the previous one. The comparator step does not depend on these runs.
fn addLakeLeanFile(b: *std.Build, step: *std.Build.Step, pin: *std.Build.Step, chain: *LakeChain, file: []const u8) void {
    const run = b.addSystemCommand(&.{ "lake", "lean", file });
    run.setCwd(b.path("formal"));
    run.has_side_effects = true;
    run.step.dependOn(pin);
    if (chain.prev) |prev| run.step.dependOn(prev);
    run.expectExitCode(0);
    step.dependOn(&run.step);
    if (chain.head == null) chain.head = &run.step;
    chain.prev = &run.step;
}

fn addInventoryTlc(
    b: *std.Build,
    step: *std.Build.Step,
    jar: []const u8,
    config: []const u8,
    metadir: []const u8,
    exit_code: u8,
    violation: []const u8,
) void {
    const run = b.addSystemCommand(&.{
        "java",
        "-cp",
        jar,
        "tlc2.TLC",
        "-workers",
        "1",
        "-nowarning",
        "-noGenerateSpecTE",
        "-metadir",
        metadir,
        "-config",
        config,
        "formal/InventoryBuffer.tla",
    });
    run.setCwd(b.path("."));
    run.has_side_effects = true;
    if (exit_code != 0) run.expectExitCode(exit_code);
    if (violation.len != 0) run.expectStdOutMatch(violation);
    step.dependOn(&run.step);
}

fn addSwapLean(b: *std.Build, step: *std.Build.Step, pin: *std.Build.Step, file: []const u8, broken: bool) void {
    const run = b.addSystemCommand(&.{ "lean", file });
    run.setCwd(b.path("formal"));
    run.has_side_effects = true;
    run.step.dependOn(pin);
    if (broken) run.expectExitCode(1) else run.expectExitCode(0);
    step.dependOn(&run.step);
}

fn addSwapTlc(
    b: *std.Build,
    step: *std.Build.Step,
    jar: []const u8,
    config: []const u8,
    metadir: []const u8,
    exit_code: u8,
    violation: []const u8,
) void {
    const run = b.addSystemCommand(&.{
        "java",
        "-cp",
        jar,
        "tlc2.TLC",
        "-workers",
        "1",
        "-nowarning",
        "-noGenerateSpecTE",
        "-metadir",
        metadir,
        "-config",
        config,
        "formal/SwapDirectories.tla",
    });
    run.setCwd(b.path("."));
    run.has_side_effects = true;
    run.expectExitCode(exit_code);
    if (violation.len != 0) run.expectStdOutMatch(violation);
    step.dependOn(&run.step);
}

fn addSpecTlc(
    b: *std.Build,
    step: *std.Build.Step,
    jar: []const u8,
    spec: []const u8,
    config: []const u8,
    metadir: []const u8,
    exit_code: u8,
    violation: []const u8,
) void {
    const run = b.addSystemCommand(&.{
        "java",
        "-cp",
        jar,
        "tlc2.TLC",
        "-workers",
        "1",
        "-nowarning",
        "-noGenerateSpecTE",
        "-metadir",
        metadir,
        "-config",
        config,
        spec,
    });
    run.setCwd(b.path("."));
    run.has_side_effects = true;
    run.expectExitCode(exit_code);
    if (violation.len != 0) run.expectStdOutMatch(violation);
    step.dependOn(&run.step);
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // A test artifact of a tool may replace atomic.ops; a released binary
    // never can. Off unless a tool's build asks for it.
    const test_ops = b.option(bool, "test-ops", "Let atomic.ops be replaced (test artifacts only)") orelse false;
    const options = b.addOptions();
    options.addOption(bool, "test_ops", test_ops);

    const mod = b.addModule("zig_common", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    mod.addOptions("zig_common_options", options);

    const corpus_mod = b.createModule(.{
        .root_source_file = b.path("src/fuzz_corpus_check.zig"),
        .target = b.graph.host,
        .optimize = .safe,
    });
    const corpus_exe = b.addExecutable(.{ .name = "fuzz-corpus-check", .root_module = corpus_mod });
    const corpus_run = b.addRunArtifact(corpus_exe);
    corpus_run.setCwd(b.path("."));
    corpus_run.has_side_effects = true;
    corpus_run.expectExitCode(0);
    b.step("fuzz-corpus-check", "Check that src/fuzz_corpus/ holds only plain-text files").dependOn(&corpus_run.step);

    const tests = b.addTest(.{ .root_module = mod });
    const run_tests = b.addRunArtifact(tests);
    run_tests.step.dependOn(&corpus_run.step);
    const test_step = b.step("test", "Run the library tests");
    test_step.dependOn(&run_tests.step);

    // Debug mode in Zig 0.17.1 can stop the fuzzer with "pcs_len was zero",
    // so the fuzz tests are compiled in safe optimization.
    const fuzz_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = .safe,
    });
    fuzz_mod.addOptions("zig_common_options", options);
    const fuzz_tests = b.addTest(.{ .root_module = fuzz_mod });
    const run_fuzz_tests = b.addRunArtifact(fuzz_tests);
    run_fuzz_tests.step.dependOn(&corpus_run.step);
    b.step("fuzz-tests", "Run the library tests in safe optimization, fuzzing under --fuzz").dependOn(&run_fuzz_tests.step);

    const fuzz_limit = b.option(u32, "fuzz-limit", "Iterations of zig build fuzz, from 1 to 1000000") orelse 1000;
    if (fuzz_limit == 0 or fuzz_limit > 1_000_000) {
        std.debug.print("-Dfuzz-limit must be from 1 to 1000000, found {d}\n", .{fuzz_limit});
        std.process.exit(1);
    }
    const fuzz_run = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build",
        "fuzz-tests",
        "-Doptimize=safe",
        b.fmt("--fuzz={d}", .{fuzz_limit}),
        "--summary",
        "all",
    });
    if (!target.query.isNative()) {
        const triple = target.result.zigTriple(b.allocator) catch @panic("out of memory");
        fuzz_run.addArg(b.fmt("-Dtarget={s}", .{triple}));
    }
    if (test_ops) fuzz_run.addArg("-Dtest-ops=true");
    fuzz_run.setCwd(b.path("."));
    fuzz_run.has_side_effects = true;
    fuzz_run.expectExitCode(0);
    b.step("fuzz", "Fuzz the library tests in safe optimization with a bounded --fuzz limit").dependOn(&fuzz_run.step);

    // The parity probe, whose output tests/test_json_pytext_parity.py
    // compares byte for byte with Python's json and text calls.
    const probe_mod = b.createModule(.{
        .root_source_file = b.path("tests/parity_probe.zig"),
        .target = target,
        .optimize = optimize,
    });
    probe_mod.addImport("zig_common", mod);
    const probe = b.addExecutable(.{ .name = "parity_probe", .root_module = probe_mod });
    const install_probe = b.addInstallArtifact(probe, .{});
    b.step("parity-probe", "Build the Python parity probe").dependOn(&install_probe.step);

    // The filesystem parity probe, whose output tests/test_fs_lock_parity.py
    // compares byte for byte with Python's path, filesystem and lock calls.
    const fs_probe_mod = b.createModule(.{
        .root_source_file = b.path("tests/fs_lock_parity_probe.zig"),
        .target = target,
        .optimize = optimize,
    });
    fs_probe_mod.addImport("zig_common", mod);
    const fs_probe = b.addExecutable(.{ .name = "fs_lock_parity_probe", .root_module = fs_probe_mod });
    const install_fs_probe = b.addInstallArtifact(fs_probe, .{});
    b.step("fs-lock-parity-probe", "Build the filesystem parity probe").dependOn(&install_fs_probe.step);

    // The argparse parity probe, whose output tests/test_argparse_parity.py
    // compares byte for byte with Python 3.14's argparse.
    const ap_probe_mod = b.createModule(.{
        .root_source_file = b.path("tests/argparse_parity_probe.zig"),
        .target = target,
        .optimize = optimize,
    });
    ap_probe_mod.addImport("zig_common", mod);
    const ap_probe = b.addExecutable(.{ .name = "argparse_parity_probe", .root_module = ap_probe_mod });
    const install_ap_probe = b.addInstallArtifact(ap_probe, .{});
    b.step("argparse-parity-probe", "Build the argparse parity probe").dependOn(&install_ap_probe.step);

    // Rewrite src/pytext_nd.zig from the Python on PATH, which moves the
    // table's Unicode pin to that Python's. The library never needs Python
    // to build; tests/test_json_pytext_parity.py fails when the file no
    // longer matches unicodedata of the Unicode version it is pinned to.
    const gen_nd = b.addSystemCommand(&.{ "python3", "tools/gen_pytext_nd.py" });
    const update_nd = b.addUpdateSourceFiles();
    update_nd.addCopyFileToSource(gen_nd.captureStdOut(.{}), "src/pytext_nd.zig");
    b.step("gen-pytext-nd", "Regenerate src/pytext_nd.zig from unicodedata").dependOn(&update_nd.step);

    // The temporary directory probe, whose output
    // tests/test_gettempdir_parity.py compares with tempfile.gettempdir.
    const tempdir_mod = b.createModule(.{
        .root_source_file = b.path("tests/tempdir_probe.zig"),
        .target = target,
        .optimize = optimize,
    });
    tempdir_mod.addImport("zig_common", mod);
    const tempdir_probe = b.addExecutable(.{ .name = "tempdir_probe", .root_module = tempdir_mod });
    const install_tempdir = b.addInstallArtifact(tempdir_probe, .{});
    b.step("tempdir-probe", "Build the tempfile parity probe").dependOn(&install_tempdir.step);

    // Standalone static Zig CLI binary for signed shard inventories and fast
    // cross-target `where` queries (`eb-where`).
    const where_mod = b.createModule(.{
        .root_source_file = b.path("src/eb_where.zig"),
        .target = target,
        .optimize = optimize,
    });
    where_mod.addImport("zig_common", mod);
    const where_exe = b.addExecutable(.{
        .name = "eb-where",
        .root_module = where_mod,
        .linkage = .static,
    });
    const install_where = b.addInstallArtifact(where_exe, .{});
    b.step("eb-where", "Build the standalone static eb-where CLI binary").dependOn(&install_where.step);

    // Standalone static stackhands program. With a stack size of 0 the Zig
    // startup code leaves RLIMIT_STACK as it is before dispatch.
    const door_mod = b.createModule(.{
        .root_source_file = b.path("src/stackhands.zig"),
        .target = target,
        .optimize = optimize,
    });
    door_mod.addOptions("zig_common_options", options);
    const door_exe = b.addExecutable(.{
        .name = "stackhands",
        .root_module = door_mod,
        .linkage = .static,
    });
    door_exe.stack_size = 0;
    const install_door = b.addInstallArtifact(door_exe, .{});
    b.step("stackhands", "Build the standalone static stackhands CLI binary").dependOn(&install_door.step);

    const door_double_mod = b.createModule(.{
        .root_source_file = b.path("src/frontdoor_double.zig"),
        .target = target,
        .optimize = optimize,
    });
    door_double_mod.addOptions("zig_common_options", options);
    const door_double = b.addExecutable(.{ .name = "frontdoor-double", .root_module = door_double_mod, .linkage = .static });
    door_double.stack_size = 0;
    const door_paths = b.addOptions();
    door_paths.addOptionPath("bin", door_exe.getEmittedBin());
    door_paths.addOptionPath("double", door_double.getEmittedBin());
    const door_test_mod = b.createModule(.{
        .root_source_file = b.path("src/frontdoor_cli_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    door_test_mod.addOptions("zig_common_options", options);
    door_test_mod.addOptions("frontdoor_paths", door_paths);
    const run_door_tests = b.addRunArtifact(b.addTest(.{ .root_module = door_test_mod }));
    run_door_tests.setCwd(b.path("."));
    run_door_tests.has_side_effects = true;
    test_step.dependOn(&run_door_tests.step);
    b.step("stackhands-test", "Run the tests of the built stackhands binary").dependOn(&run_door_tests.step);

    // The TOML 1.0 parity probe, whose output tests/test_toml_parity.py
    // compares against Python's stdlib `tomllib`.
    const toml_probe_mod = b.createModule(.{
        .root_source_file = b.path("tests/toml_parity_probe.zig"),
        .target = target,
        .optimize = optimize,
    });
    toml_probe_mod.addImport("zig_common", mod);
    const toml_probe = b.addExecutable(.{ .name = "toml_parity_probe", .root_module = toml_probe_mod });
    const install_toml_probe = b.addInstallArtifact(toml_probe, .{});
    b.step("toml-parity-probe", "Build the TOML 1.0 Python tomllib parity probe").dependOn(&install_toml_probe.step);

    // The API reference from the doc comments, into <prefix>/docs.
    const lib = b.addLibrary(.{ .name = "zig_common", .root_module = mod });
    const docs = b.addInstallDirectory(.{
        .source_dir = lib.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });
    b.step("docs", "Generate the API reference").dependOn(&docs.step);

    const formal = b.step("formal", "Check the Lean 4 proofs and the Temporal Logic of Actions models in formal/");
    // elan reads formal/lean-toolchain from the working directory.
    // One lean --version installs the pin before any proof run starts.
    const lean_pin = b.addSystemCommand(&.{ "lean", "--version" });
    lean_pin.setCwd(b.path("formal"));
    lean_pin.has_side_effects = true;
    lean_pin.expectExitCode(0);
    formal.dependOn(&lean_pin.step);
    var lakes: LakeChain = .{};
    addLakeLeanFile(b, formal, &lean_pin.step, &lakes, "InventoryBuffer.lean");
    addLeanFile(b, formal, &lean_pin.step, "broken/RecordedNameStays.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/OneBuffer.lean", true);
    addLakeLeanFile(b, formal, &lean_pin.step, &lakes, "SwapDirectories.lean");
    addSwapLean(b, formal, &lean_pin.step, "broken/IdNeedsDevice.lean", true);
    addSwapLean(b, formal, &lean_pin.step, "broken/LandedPair.lean", true);
    addSwapLean(b, formal, &lean_pin.step, "broken/ForeignPair.lean", true);
    addSwapLean(b, formal, &lean_pin.step, "broken/SwappedFallback.lean", true);
    addSwapLean(b, formal, &lean_pin.step, "broken/HoldNotDir.lean", true);
    addSwapLean(b, formal, &lean_pin.step, "broken/LandedRetrySync.lean", true);
    addSwapLean(b, formal, &lean_pin.step, "broken/RecoveryAside.lean", true);
    addSwapLean(b, formal, &lean_pin.step, "broken/RecoverySwapped.lean", true);
    addSwapLean(b, formal, &lean_pin.step, "broken/FallbackLanded.lean", true);
    const tla_jar = b.option([]const u8, "tla2tools", "Path to tla2tools.jar") orelse "tla2tools.jar";
    addInventoryTlc(b, formal, tla_jar, "formal/InventoryBuffer.cfg", ".zig-cache/tlc-inventory", 0, "");
    addInventoryTlc(b, formal, tla_jar, "formal/InventoryBuffer-broken.cfg", ".zig-cache/tlc-inventory-broken", 12, "Invariant RecordedNameStays is violated");
    addInventoryTlc(b, formal, tla_jar, "formal/InventoryBuffer-broken-reuse.cfg", ".zig-cache/tlc-inventory-buffer", 12, "Invariant OneBuffer is violated");
    addSwapTlc(b, formal, tla_jar, "formal/SwapDirectories.cfg", ".zig-cache/tlc-swap", 0, "Model checking completed. No error has been found.");
    addSwapTlc(b, formal, tla_jar, "formal/SwapDirectories-broken-intent.cfg", ".zig-cache/tlc-swap-intent", 12, "Invariant SuccessExchanged is violated");
    addSwapTlc(b, formal, tla_jar, "formal/SwapDirectories-broken-recover.cfg", ".zig-cache/tlc-swap-recover", 12, "Invariant RecoveredOriginal is violated");
    addSwapTlc(b, formal, tla_jar, "formal/SwapDirectories-before-intent.cfg", ".zig-cache/tlc-swap-early", 12, "Invariant IntentBeforeMove is violated");
    addSwapTlc(b, formal, tla_jar, "formal/SwapDirectories-broken-replace.cfg", ".zig-cache/tlc-swap-replace", 12, "Invariant TreesKept is violated");
    addSwapTlc(b, formal, tla_jar, "formal/SwapDirectories-broken-landed-sync.cfg", ".zig-cache/tlc-swap-landed-sync", 12, "Invariant FailedRestored is violated");
    addSwapTlc(b, formal, tla_jar, "formal/SwapDirectories-broken-recover-aside.cfg", ".zig-cache/tlc-swap-recover-aside", 12, "Invariant FailedRestored is violated");
    addSwapTlc(b, formal, tla_jar, "formal/SwapDirectories-broken-recover-swapped.cfg", ".zig-cache/tlc-swap-recover-swapped", 12, "Invariant FailedRestored is violated");
    addSwapTlc(b, formal, tla_jar, "formal/SwapDirectories-broken-recover-back.cfg", ".zig-cache/tlc-swap-recover-back", 12, "Invariant FailedRestored is violated");
    addSwapTlc(b, formal, tla_jar, "formal/SwapDirectories-broken-late-fallback.cfg", ".zig-cache/tlc-swap-late-fallback", 12, "Invariant FailedRestored is violated");
    addSwapTlc(b, formal, tla_jar, "formal/SwapDirectories-broken-staged-to-live.cfg", ".zig-cache/tlc-swap-staged-to-live", 12, "Invariant FailedRestored is violated");
    addSwapTlc(b, formal, tla_jar, "formal/SwapDirectories-broken-hold-to-staged.cfg", ".zig-cache/tlc-swap-hold-to-staged", 12, "Invariant FailedRestored is violated");
    addLakeLeanFile(b, formal, &lean_pin.step, &lakes, "RecoverBuffer.lean");
    addLeanFile(b, formal, &lean_pin.step, "broken/NameLost.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/SecondBuffer.lean", true);
    addSpecTlc(b, formal, tla_jar, "formal/RecoverBuffer.tla", "formal/RecoverBuffer.cfg", ".zig-cache/tlc-recover", 0, "Model checking completed. No error has been found.");
    addSpecTlc(b, formal, tla_jar, "formal/RecoverBuffer.tla", "formal/RecoverBuffer-broken-name.cfg", ".zig-cache/tlc-recover-name", 12, "Invariant RecordedNameStays is violated");
    addSpecTlc(b, formal, tla_jar, "formal/RecoverBuffer.tla", "formal/RecoverBuffer-broken-buffer.cfg", ".zig-cache/tlc-recover-buffer", 12, "Invariant OneBuffer is violated");
    addLakeLeanFile(b, formal, &lean_pin.step, &lakes, "TreeBuffer.lean");
    addLeanFile(b, formal, &lean_pin.step, "broken/TreeNameLost.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/TreeSecondBuffer.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/RawNamesFit.lean", true);
    addSpecTlc(b, formal, tla_jar, "formal/TreeBuffer.tla", "formal/TreeBuffer.cfg", ".zig-cache/tlc-tree", 0, "Model checking completed. No error has been found.");
    addSpecTlc(b, formal, tla_jar, "formal/TreeBuffer.tla", "formal/TreeBuffer-broken-name.cfg", ".zig-cache/tlc-tree-name", 12, "Invariant RecordedNameStays is violated");
    addSpecTlc(b, formal, tla_jar, "formal/TreeBuffer.tla", "formal/TreeBuffer-broken-buffer.cfg", ".zig-cache/tlc-tree-buffer", 12, "Invariant OneBuffer is violated");
    addSpecTlc(b, formal, tla_jar, "formal/TreeBuffer.tla", "formal/TreeBuffer-broken-size.cfg", ".zig-cache/tlc-tree-size", 12, "Invariant NeedsRefill is violated");
    addLakeLeanFile(b, formal, &lean_pin.step, &lakes, "HeldOpen.lean");
    addLeanFile(b, formal, &lean_pin.step, "broken/HeldOpenBlocked.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/InspectReturns.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/HeldOpenMetadata.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/HeldWriteReturns.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/FifoIsOther.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/BlockingFifo.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/UnreadableFifo.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/PathOnlyRegular.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/PathThenReadFifo.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/DirectoryWaits.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/ExclusiveCreateWaits.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/SymlinkReplaced.lean", true);
    addLakeLeanFile(b, formal, &lean_pin.step, &lakes, "ModeOrder.lean");
    addLeanFile(b, formal, &lean_pin.step, "broken/HeldModeKept.lean", true);
    addSpecTlc(b, formal, tla_jar, "formal/HeldOpen.tla", "formal/HeldOpen.cfg", ".zig-cache/tlc-held", 0, "Model checking completed. No error has been found.");
    addSpecTlc(b, formal, tla_jar, "formal/HeldOpen.tla", "formal/HeldOpen-broken-fifo.cfg", ".zig-cache/tlc-held-fifo", 12, "Invariant OpenReturns is violated");
    addSpecTlc(b, formal, tla_jar, "formal/HeldOpen.tla", "formal/HeldOpen-broken-meta.cfg", ".zig-cache/tlc-held-meta", 12, "Invariant RegularKeepsMetadata is violated");
    addSpecTlc(b, formal, tla_jar, "formal/HeldOpen.tla", "formal/HeldOpen-broken-replace.cfg", ".zig-cache/tlc-held-replace", 12, "Invariant HeldWriteReturns is violated");
    addSpecTlc(b, formal, tla_jar, "formal/HeldOpen.tla", "formal/HeldOpen-broken-kind.cfg", ".zig-cache/tlc-held-kind", 12, "Invariant FifoIsOther is violated");
    addSpecTlc(b, formal, tla_jar, "formal/HeldOpen.tla", "formal/HeldOpen-broken-path.cfg", ".zig-cache/tlc-held-path", 12, "Invariant UnreadableFifoStays is violated");
    addSpecTlc(b, formal, tla_jar, "formal/HeldOpen.tla", "formal/HeldOpen-broken-pathonly.cfg", ".zig-cache/tlc-held-pathonly", 12, "Invariant ReadableRegularReplaced is violated");
    addSpecTlc(b, formal, tla_jar, "formal/HeldOpen.tla", "formal/HeldOpen-broken-symlink.cfg", ".zig-cache/tlc-held-symlink", 12, "Invariant SymlinkRefused is violated");
    addSpecTlc(b, formal, tla_jar, "formal/ModeOrder.tla", "formal/ModeOrder.cfg", ".zig-cache/tlc-mode-order", 0, "Model checking completed. No error has been found.");
    addSpecTlc(b, formal, tla_jar, "formal/ModeOrder.tla", "formal/ModeOrder-broken-order.cfg", ".zig-cache/tlc-mode-order-broken", 12, "Invariant ModeKept is violated");
    addLakeLeanFile(b, formal, &lean_pin.step, &lakes, "IntentOpen.lean");
    addLeanFile(b, formal, &lean_pin.step, "broken/IntentOpenBlocked.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/IntentOpenReturns.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/IntentOpenAccepted.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/FifoIntentRefused.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/AbsentIntentContinues.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/RegularIntentRefused.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/OpathAcceptsRegular.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/OpathAcceptsFifo.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/SymlinkIntentAccepted.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/IntentPathAgrees.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/PathOnlyIntent.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/BlockingIntent.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/StatWaits.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/IntentCreateWaits.lean", true);
    addSpecTlc(b, formal, tla_jar, "formal/IntentOpen.tla", "formal/IntentOpen.cfg", ".zig-cache/tlc-intent", 0, "Model checking completed. No error has been found.");
    addSpecTlc(b, formal, tla_jar, "formal/IntentOpen.tla", "formal/IntentOpen-broken-fifo.cfg", ".zig-cache/tlc-intent-fifo", 12, "Invariant IntentOpenReturns is violated");
    addSpecTlc(b, formal, tla_jar, "formal/IntentOpen.tla", "formal/IntentOpen-broken-accept.cfg", ".zig-cache/tlc-intent-accept", 12, "Invariant FifoIntentStops is violated");
    addSpecTlc(b, formal, tla_jar, "formal/IntentOpen.tla", "formal/IntentOpen-broken-absent.cfg", ".zig-cache/tlc-intent-absent", 12, "Invariant AbsentContinues is violated");
    addSpecTlc(b, formal, tla_jar, "formal/IntentOpen.tla", "formal/IntentOpen-broken-opath.cfg", ".zig-cache/tlc-intent-opath", 12, "Invariant RegularAccepted is violated");
    addSpecTlc(b, formal, tla_jar, "formal/IntentOpen.tla", "formal/IntentOpen-broken-symlink.cfg", ".zig-cache/tlc-intent-symlink", 12, "Invariant SymlinkIntentRefused is violated");
    addLakeLeanFile(b, formal, &lean_pin.step, &lakes, "DeferredSeal.lean");
    addLeanFile(b, formal, &lean_pin.step, "broken/SealedOnce.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/NoEarlyFlush.lean", true);
    addSpecTlc(b, formal, tla_jar, "formal/DeferredSeal.tla", "formal/DeferredSeal.cfg", ".zig-cache/tlc-seal", 0, "Model checking completed. No error has been found.");
    addSpecTlc(b, formal, tla_jar, "formal/DeferredSeal.tla", "formal/DeferredSeal-broken-count.cfg", ".zig-cache/tlc-seal-count", 12, "Invariant SealedOnce is violated");
    addSpecTlc(b, formal, tla_jar, "formal/DeferredSeal.tla", "formal/DeferredSeal-broken-flush.cfg", ".zig-cache/tlc-seal-flush", 12, "Invariant NoEarlyFlush is violated");
    addLakeLeanFile(b, formal, &lean_pin.step, &lakes, "FsyncDir.lean");
    addLeanFile(b, formal, &lean_pin.step, "broken/FsyncDirBlocked.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/FsyncDirFifo.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/FsyncDirDirectory.lean", true);
    addSpecTlc(b, formal, tla_jar, "formal/FsyncDir.tla", "formal/FsyncDir.cfg", ".zig-cache/tlc-fsyncdir", 0, "Model checking completed. No error has been found.");
    addSpecTlc(b, formal, tla_jar, "formal/FsyncDir.tla", "formal/FsyncDir-broken-block.cfg", ".zig-cache/tlc-fsyncdir-block", 12, "Invariant OpenReturns is violated");
    addSpecTlc(b, formal, tla_jar, "formal/FsyncDir.tla", "formal/FsyncDir-broken-fifo.cfg", ".zig-cache/tlc-fsyncdir-fifo", 12, "Invariant FifoRefused is violated");
    addSpecTlc(b, formal, tla_jar, "formal/FsyncDir.tla", "formal/FsyncDir-broken-sync.cfg", ".zig-cache/tlc-fsyncdir-sync", 12, "Invariant DirectorySynced is violated");
    addLakeLeanFile(b, formal, &lean_pin.step, &lakes, "FuzzInputs.lean");
    addLeanFile(b, formal, &lean_pin.step, "broken/GzipRoundTrip.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/DamagedGzipRefused.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/NormIdempotent.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/BeneathStaysInside.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/FuzzStepIsSafe.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/FuzzStepIsBounded.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/CorpusThenEmptyReplayed.lean", true);
    addSpecTlc(b, formal, tla_jar, "formal/FuzzInputs.tla", "formal/FuzzInputs.cfg", ".zig-cache/tlc-fuzz", 0, "Model checking completed. No error has been found.");
    addSpecTlc(b, formal, tla_jar, "formal/FuzzInputs.tla", "formal/FuzzInputs-broken-safe.cfg", ".zig-cache/tlc-fuzz-safe", 12, "Invariant FuzzUsesSafe is violated");
    addSpecTlc(b, formal, tla_jar, "formal/FuzzInputs.tla", "formal/FuzzInputs-broken-bound.cfg", ".zig-cache/tlc-fuzz-bound", 12, "Invariant FuzzBounded is violated");
    addSpecTlc(b, formal, tla_jar, "formal/FuzzInputs.tla", "formal/FuzzInputs-broken-gzip.cfg", ".zig-cache/tlc-fuzz-gzip", 12, "Invariant GzipRoundTrip is violated");
    addSpecTlc(b, formal, tla_jar, "formal/FuzzInputs.tla", "formal/FuzzInputs-broken-norm.cfg", ".zig-cache/tlc-fuzz-norm", 12, "Invariant NormIdempotent is violated");
    addSpecTlc(b, formal, tla_jar, "formal/FuzzInputs.tla", "formal/FuzzInputs-broken-beneath.cfg", ".zig-cache/tlc-fuzz-beneath", 12, "Invariant BeneathInside is violated");
    addSpecTlc(b, formal, tla_jar, "formal/FuzzInputs.tla", "formal/FuzzInputs-broken-corpus.cfg", ".zig-cache/tlc-fuzz-corpus", 12, "Invariant CorpusReplayed is violated");
    addSpecTlc(b, formal, tla_jar, "formal/FuzzInputs.tla", "formal/FuzzInputs-broken-type.cfg", ".zig-cache/tlc-fuzz-type", 12, "Invariant TypeOK is violated");
    addLeanFile(b, formal, &lean_pin.step, "broken/HarnessGateStaysInside.lean", true);
    addSpecTlc(b, formal, tla_jar, "formal/HarnessGate.tla", "formal/HarnessGate.cfg", ".zig-cache/tlc-harness-gate", 0, "Model checking completed. No error has been found.");
    addSpecTlc(b, formal, tla_jar, "formal/HarnessGate.tla", "formal/HarnessGate-broken-open.cfg", ".zig-cache/tlc-harness-gate-open", 12, "Invariant HarnessStaysInside is violated");
    addSpecTlc(b, formal, tla_jar, "formal/HarnessGate.tla", "formal/HarnessGate-broken-type.cfg", ".zig-cache/tlc-harness-gate-type", 12, "Invariant TypeOK is violated");
    addLakeLeanFile(b, formal, &lean_pin.step, &lakes, "FuzzSeeds.lean");
    addLeanFile(b, formal, &lean_pin.step, "broken/MovedSeedKeepsBytes.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/MovedSeedIsInSource.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/BinaryNameRefused.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/BinaryContentRefused.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/PlainFileAccepted.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/TestsWaitForCorpus.lean", true);
    addSpecTlc(b, formal, tla_jar, "formal/FuzzSeeds.tla", "formal/FuzzSeeds.cfg", ".zig-cache/tlc-fuzz-seeds", 0, "Model checking completed. No error has been found.");
    addSpecTlc(b, formal, tla_jar, "formal/FuzzSeeds.tla", "formal/FuzzSeeds-broken-bytes.cfg", ".zig-cache/tlc-fuzz-seeds-bytes", 12, "Invariant SeedKept is violated");
    addSpecTlc(b, formal, tla_jar, "formal/FuzzSeeds.tla", "formal/FuzzSeeds-broken-name.cfg", ".zig-cache/tlc-fuzz-seeds-name", 12, "Invariant BinaryNameRefused is violated");
    addSpecTlc(b, formal, tla_jar, "formal/FuzzSeeds.tla", "formal/FuzzSeeds-broken-content.cfg", ".zig-cache/tlc-fuzz-seeds-content", 12, "Invariant BinaryContentRefused is violated");
    addSpecTlc(b, formal, tla_jar, "formal/FuzzSeeds.tla", "formal/FuzzSeeds-broken-gate.cfg", ".zig-cache/tlc-fuzz-seeds-gate", 12, "Invariant TestsAfterCleanCorpus is violated");
    addSpecTlc(b, formal, tla_jar, "formal/FuzzSeeds.tla", "formal/FuzzSeeds-broken-type.cfg", ".zig-cache/tlc-fuzz-seeds-type", 12, "Invariant TypeOK is violated");
    addLakeLeanFile(b, formal, &lean_pin.step, &lakes, "FrontDoor.lean");
    addLeanFile(b, formal, &lean_pin.step, "broken/OnlyKnownToolsDispatch.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/ArgsPassThrough.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/StatusPassesThrough.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/UnlistedCallRefused.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/ArgumentsRefused.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/ClosedSessionRefused.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/ListedCallRuns.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/FrameBounded.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/OutputBounded.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/TimeBounded.lean", true);
    addSpecTlc(b, formal, tla_jar, "formal/FrontDoor.tla", "formal/FrontDoor.cfg", ".zig-cache/tlc-frontdoor", 0, "Model checking completed. No error has been found.");
    addSpecTlc(b, formal, tla_jar, "formal/FrontDoor.tla", "formal/FrontDoor-broken-tool.cfg", ".zig-cache/tlc-frontdoor-tool", 12, "Invariant OnlyKnownDispatch is violated");
    addSpecTlc(b, formal, tla_jar, "formal/FrontDoor.tla", "formal/FrontDoor-broken-args.cfg", ".zig-cache/tlc-frontdoor-args", 12, "Invariant ArgsKept is violated");
    addSpecTlc(b, formal, tla_jar, "formal/FrontDoor.tla", "formal/FrontDoor-broken-status.cfg", ".zig-cache/tlc-frontdoor-status", 12, "Invariant StatusKept is violated");
    addSpecTlc(b, formal, tla_jar, "formal/FrontDoor.tla", "formal/FrontDoor-broken-list.cfg", ".zig-cache/tlc-frontdoor-list", 12, "Invariant OnlyListedRuns is violated");
    addSpecTlc(b, formal, tla_jar, "formal/FrontDoor.tla", "formal/FrontDoor-broken-extra.cfg", ".zig-cache/tlc-frontdoor-extra", 12, "Invariant NoArgumentsRun is violated");
    addSpecTlc(b, formal, tla_jar, "formal/FrontDoor.tla", "formal/FrontDoor-broken-open.cfg", ".zig-cache/tlc-frontdoor-open", 12, "Invariant OpenBeforeRun is violated");
    addSpecTlc(b, formal, tla_jar, "formal/FrontDoor.tla", "formal/FrontDoor-broken-listed.cfg", ".zig-cache/tlc-frontdoor-listed", 12, "Invariant ListedRuns is violated");
    addSpecTlc(b, formal, tla_jar, "formal/FrontDoor.tla", "formal/FrontDoor-broken-frame.cfg", ".zig-cache/tlc-frontdoor-frame", 12, "Invariant FrameCapped is violated");
    addSpecTlc(b, formal, tla_jar, "formal/FrontDoor.tla", "formal/FrontDoor-broken-output.cfg", ".zig-cache/tlc-frontdoor-output", 12, "Invariant OutputCapped is violated");
    addSpecTlc(b, formal, tla_jar, "formal/FrontDoor.tla", "formal/FrontDoor-broken-time.cfg", ".zig-cache/tlc-frontdoor-time", 12, "Invariant TimeCapped is violated");
    addSpecTlc(b, formal, tla_jar, "formal/FrontDoor.tla", "formal/FrontDoor-broken-type.cfg", ".zig-cache/tlc-frontdoor-type", 12, "Invariant TypeOK is violated");
    addLakeLeanFile(b, formal, &lean_pin.step, &lakes, "MountInfo.lean");
    addLeanFile(b, formal, &lean_pin.step, "broken/OctalEscapeDecodes.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/HighByteSurvives.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/BadEscapeStays.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/DeviceKept.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/UnseparatedLineSkipped.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/DeepestMountWins.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/LaterEqualMountWins.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/DevicePathJoinsRoot.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/DevicePathResolvesUp.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/UncoveredPathIsNone.lean", true);
    addSpecTlc(b, formal, tla_jar, "formal/MountInfo.tla", "formal/MountInfo.cfg", ".zig-cache/tlc-mountinfo", 0, "Model checking completed. No error has been found.");
    addSpecTlc(b, formal, tla_jar, "formal/MountInfo.tla", "formal/MountInfo-broken-device.cfg", ".zig-cache/tlc-mountinfo-device", 12, "Invariant DeviceKept is violated");
    addSpecTlc(b, formal, tla_jar, "formal/MountInfo.tla", "formal/MountInfo-broken-separator.cfg", ".zig-cache/tlc-mountinfo-separator", 12, "Invariant SeparatorNeeded is violated");
    addSpecTlc(b, formal, tla_jar, "formal/MountInfo.tla", "formal/MountInfo-broken-up.cfg", ".zig-cache/tlc-mountinfo-up", 12, "Invariant UpResolved is violated");
    addSpecTlc(b, formal, tla_jar, "formal/MountInfo.tla", "formal/MountInfo-broken-deep.cfg", ".zig-cache/tlc-mountinfo-deep", 12, "Invariant DeepestChosen is violated");
    addSpecTlc(b, formal, tla_jar, "formal/MountInfo.tla", "formal/MountInfo-broken-later.cfg", ".zig-cache/tlc-mountinfo-later", 12, "Invariant LaterChosen is violated");
    addSpecTlc(b, formal, tla_jar, "formal/MountInfo.tla", "formal/MountInfo-broken-root.cfg", ".zig-cache/tlc-mountinfo-root", 12, "Invariant RootJoined is violated");
    addSpecTlc(b, formal, tla_jar, "formal/MountInfo.tla", "formal/MountInfo-broken-type.cfg", ".zig-cache/tlc-mountinfo-type", 12, "Invariant TypeOK is violated");
    addLakeLeanFile(b, formal, &lean_pin.step, &lakes, "ChallengeDiscovery.lean");
    addLeanFile(b, formal, &lean_pin.step, "broken/EveryJsonFound.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/OtherEntriesSkipped.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/FoundInNameOrder.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/EmptySetRefused.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/UnnamedChallengeRefused.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/CheckedEqualsFound.lean", true);
    addLeanFile(b, formal, &lean_pin.step, "broken/BuildBeforeCheck.lean", true);
    addSpecTlc(b, formal, tla_jar, "formal/ChallengeDiscovery.tla", "formal/ChallengeDiscovery.cfg", ".zig-cache/tlc-challengediscovery", 0, "Model checking completed. No error has been found.");
    // Each configuration checks only EventuallyDecided. TLC returns 13
    // for a liveness violation, independently of its diagnostic wording.
    addSpecTlc(b, formal, tla_jar, "formal/ChallengeDiscovery.tla", "formal/ChallengeDiscovery-progress.cfg", ".zig-cache/tlc-discovery-progress", 0, "");
    addSpecTlc(b, formal, tla_jar, "formal/ChallengeDiscovery.tla", "formal/ChallengeDiscovery-stalled.cfg", ".zig-cache/tlc-discovery-stalled", 13, "");
    addSpecTlc(b, formal, tla_jar, "formal/ChallengeDiscovery.tla", "formal/ChallengeDiscovery-skipped.cfg", ".zig-cache/tlc-discovery-skipped", 13, "");
    addSpecTlc(b, formal, tla_jar, "formal/ChallengeDiscovery.tla", "formal/ChallengeDiscovery-broken-found.cfg", ".zig-cache/tlc-challengediscovery-found", 12, "Invariant EveryChallengeFound is violated");
    addSpecTlc(b, formal, tla_jar, "formal/ChallengeDiscovery.tla", "formal/ChallengeDiscovery-broken-others.cfg", ".zig-cache/tlc-challengediscovery-others", 12, "Invariant OnlyChallengesFound is violated");
    addSpecTlc(b, formal, tla_jar, "formal/ChallengeDiscovery.tla", "formal/ChallengeDiscovery-broken-empty.cfg", ".zig-cache/tlc-challengediscovery-empty", 12, "Invariant EmptyRefused is violated");
    addSpecTlc(b, formal, tla_jar, "formal/ChallengeDiscovery.tla", "formal/ChallengeDiscovery-broken-orphan.cfg", ".zig-cache/tlc-challengediscovery-orphan", 12, "Invariant OrphanRefused is violated");
    addSpecTlc(b, formal, tla_jar, "formal/ChallengeDiscovery.tla", "formal/ChallengeDiscovery-broken-checked.cfg", ".zig-cache/tlc-challengediscovery-checked", 12, "Invariant CheckedEqualsDisk is violated");
    addSpecTlc(b, formal, tla_jar, "formal/ChallengeDiscovery.tla", "formal/ChallengeDiscovery-broken-build.cfg", ".zig-cache/tlc-challengediscovery-build", 12, "Invariant BuiltBeforeCheck is violated");
    addSpecTlc(b, formal, tla_jar, "formal/ChallengeDiscovery.tla", "formal/ChallengeDiscovery-broken-type.cfg", ".zig-cache/tlc-challengediscovery-type", 12, "Invariant TypeOK is violated");

    const comparator_mode = b.option([]const u8, "comparator-mode", "auto, comparator or fallback") orelse "auto";
    const comparator_mod = b.createModule(.{
        .root_source_file = b.path("formal/comparator_check.zig"),
        .target = b.graph.host,
        .optimize = .safe,
    });
    const comparator_exe = b.addExecutable(.{ .name = "comparator-check", .root_module = comparator_mod });
    const comparator_run = b.addRunArtifact(comparator_exe);
    comparator_run.addArg(comparator_mode);
    comparator_run.setCwd(b.path("formal"));
    comparator_run.has_side_effects = true;
    comparator_run.expectExitCode(0);
    comparator_run.step.dependOn(&lean_pin.step);
    if (lakes.head) |head| head.dependOn(&comparator_run.step);
    const comparator_unit = b.addRunArtifact(b.addTest(.{ .root_module = comparator_mod }));
    const comparator = b.step("comparator", "Check the Lean 4 solutions against formal/ComparatorChallenges/");
    comparator.dependOn(&comparator_unit.step);
    comparator.dependOn(&comparator_run.step);
    formal.dependOn(comparator);
}
