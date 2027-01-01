//! The static binary, and the docs, test and formal steps.
const std = @import("std");
const zon = @import("build.zig.zon");

/// `refused` is text from Lean's error at the claim a broken file breaks, or null for the model.
fn addReadHashedLean(b: *std.Build, step: *std.Build.Step, pin: *std.Build.Step, file: []const u8, refused: ?[]const u8) void {
    const run = b.addSystemCommand(&.{ "lean", file });
    run.setCwd(b.path("formal"));
    run.has_side_effects = true;
    run.step.dependOn(pin);
    if (refused) |text| {
        run.expectExitCode(1);
        run.expectStdOutMatch(text);
    }
    step.dependOn(&run.step);
}

fn addReadHashedTlc(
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
        "formal/ReadHashed.tla",
    });
    run.setCwd(b.path("."));
    run.has_side_effects = true;
    if (exit_code != 0) run.expectExitCode(exit_code);
    if (violation.len != 0) run.expectStdOutMatch(violation);
    step.dependOn(&run.step);
}

fn addSpecTlc(
    b: *std.Build,
    step: *std.Build.Step,
    jar: []const u8,
    config: []const u8,
    metadir: []const u8,
    spec: []const u8,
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
    if (exit_code != 0) run.expectExitCode(exit_code);
    if (violation.len != 0) run.expectStdOutMatch(violation);
    step.dependOn(&run.step);
}

// FuzzInputs imports ComparatorChallenges.Model.
// lake lean builds that import. Plain lean does not search the package.
fn addLakeLean(b: *std.Build, step: *std.Build.Step, pin: *std.Build.Step, file: []const u8) void {
    const run = b.addSystemCommand(&.{ "lake", "lean", file });
    run.setCwd(b.path("formal"));
    run.has_side_effects = true;
    run.step.dependOn(pin);
    run.expectExitCode(0);
    step.dependOn(&run.step);
}

fn fuzzModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, test_ops: bool, options_mod: *std.Build.Module) *std.Build.Module {
    const common = b.dependency("zig_common", .{ .target = target, .optimize = optimize, .@"test-ops" = test_ops });
    return b.createModule(.{
        .root_source_file = b.path("zig/fuzz_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zig_common", .module = common.module("zig_common") },
            .{ .name = "build_options", .module = options_mod },
        },
    });
}

/// Make every run that `step` starts, directly or through another named
/// step, wait for `gate`.
fn gateRuns(step: *std.Build.Step, gate: *std.Build.Step) void {
    for (step.dependencies.items) |dep| {
        if (dep == gate) continue;
        switch (dep.tag) {
            .top_level => gateRuns(dep, gate),
            .run => dep.dependOn(gate),
            else => {},
        }
    }
}

/// The static binary, stripped unless built for debugging, with the
/// commit -Dcommit names, or with -Dtest-ops the test artifact; and the
/// steps docs, test and formal.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{ .default_target = .{ .abi = .musl, .cpu_model = .baseline } });
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSafe });
    const commit = b.option([]const u8, "commit", "Commit the binary is built from") orelse "unknown";
    // Debug info carries absolute build paths; a release binary leaves it
    // out so two builds of one commit are byte-identical.
    const strip = b.option(bool, "strip", "Leave out debug info (default: on for release builds)") orelse (optimize != .debug);

    // The test artifact lets a test replace the ACL calls (zig/aclmodel.zig).
    // It is never a release: -Dtest-ops with -Drelease is refused, and the
    // artifact has its own name.
    const test_ops = b.option(bool, "test-ops", "Build the test artifact eb-staged-rebuild-test-ops (never a release)") orelse false;
    if (test_ops and optimize != .debug) {
        std.debug.print("-Dtest-ops builds a test artifact; it cannot be combined with -Drelease\n", .{});
        std.process.exit(1);
    }

    const options = b.addOptions();
    options.addOption([]const u8, "version", zon.version);
    options.addOption([]const u8, "commit", commit);

    const common = b.dependency("zig_common", .{ .target = target, .optimize = optimize, .@"test-ops" = test_ops });
    const mod = b.createModule(.{
        .root_source_file = b.path("zig/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "zig_common", .module = common.module("zig_common") },
            .{ .name = "build_options", .module = options.createModule() },
        },
    });
    const exe = b.addExecutable(.{ .name = if (test_ops) "eb-staged-rebuild-test-ops" else "eb-staged-rebuild", .root_module = mod, .linkage = .static });
    b.installArtifact(exe);
    // The completions and the man page are generated once from the command's
    // help (tests/test_share.py keeps them naming every command and option),
    // and the EasyBuild hook file the Python package also carries.
    b.installFile("share/completions/eb-staged-rebuild.bash", "share/completions/eb-staged-rebuild.bash");
    b.installFile("share/completions/_eb-staged-rebuild", "share/completions/_eb-staged-rebuild");
    b.installFile("share/man/eb-staged-rebuild.1", "share/man/man1/eb-staged-rebuild.1");
    b.installFile("eb_staged_rebuild/site_hooks.py", "share/eb-staged-rebuild/site_hooks.py");

    // The Zig autodoc site, into <prefix>/docs (pixi task autodoc). A compile
    // of its own: asking the installed one for docs would add -femit-docs to
    // every build of the binary.
    const doc_exe = b.addExecutable(.{ .name = "eb-staged-rebuild", .root_module = mod });
    const docs = b.addInstallDirectory(.{
        .source_dir = doc_exe.getEmittedDocs(),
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
    lean_pin.expectStdOutMatch("Lean (version 4.34.1,");
    formal.dependOn(&lean_pin.step);
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/ReadHashedModel.lean");
    addLakeLean(b, formal, &lean_pin.step, "ReadHashed.lean");
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/ReadHashed.lean");
    addReadHashedLean(b, formal, &lean_pin.step, "ReadHashed-retained-broken.lean", "ih : ∀ (kept : List Nat), retainAll true kept cs");
    addReadHashedLean(b, formal, &lean_pin.step, "ReadHashed-limit-broken.lean", "omega could not prove the goal");
    addReadHashedLean(b, formal, &lean_pin.step, "ReadHashed-unkept-broken.lean", "ih : retainAll false [] cs = []");
    addReadHashedLean(b, formal, &lean_pin.step, "ReadHashed-chunked-broken.lean", "h.update s cs.flatten = h.update s (c ++ cs.flatten)");
    addReadHashedLean(b, formal, &lean_pin.step, "ReadHashed-cap-broken.lean", "⊢ total + n < moduleByteLimit");
    const tla_jar = b.option([]const u8, "tla2tools", "Path to tla2tools.jar") orelse "tla2tools.jar";
    addReadHashedTlc(b, formal, tla_jar, "formal/ReadHashed.cfg", ".zig-cache/tlc-readhashed", 0, "");
    addReadHashedTlc(b, formal, tla_jar, "formal/ReadHashed-broken.cfg", ".zig-cache/tlc-readhashed-broken", 12, "Invariant RetainedEqualsHashed is violated.");
    addReadHashedTlc(b, formal, tla_jar, "formal/ReadHashed-nolimit.cfg", ".zig-cache/tlc-readhashed-nolimit", 12, "Invariant WithinLimit is violated.");
    addReadHashedTlc(b, formal, tla_jar, "formal/ReadHashed-keepsunkept.cfg", ".zig-cache/tlc-readhashed-keepsunkept", 12, "Invariant DroppedWhenNotKept is violated.");
    addReadHashedTlc(b, formal, tla_jar, "formal/ReadHashed-reread.cfg", ".zig-cache/tlc-readhashed-reread", 12, "Invariant HashedIsPrefix is violated.");
    addReadHashedTlc(b, formal, tla_jar, "formal/ReadHashed-type-broken.cfg", ".zig-cache/tlc-readhashed-type", 12, "Invariant TypeOK is violated.");

    addReadHashedLean(b, formal, &lean_pin.step, "GoldenCli.lean", null);
    addReadHashedLean(b, formal, &lean_pin.step, "GoldenCli-broken-label.lean", "goldenName \"status\" 2 = \"status-2\"");
    addReadHashedLean(b, formal, &lean_pin.step, "GoldenCli-broken-version.lean", "versionAccepted true false = false");
    addReadHashedLean(b, formal, &lean_pin.step, "GoldenCli-broken-diff.lean", "settled true 2 = 2");
    addReadHashedLean(b, formal, &lean_pin.step, "GoldenCli-broken-bwrap.lean", "bwrapAnswer true true = (\"bubblewrap 0.11.0\\n\", 0)");
    addReadHashedLean(b, formal, &lean_pin.step, "GoldenCli-broken-prepare.lean", "prepareExit \"prepare-fails\" = some 42");
    addSpecTlc(b, formal, tla_jar, "formal/GoldenCli.cfg", ".zig-cache/tlc-golden-cli", "formal/GoldenCli.tla", 0, "");
    addSpecTlc(b, formal, tla_jar, "formal/GoldenCli-broken-label.cfg", ".zig-cache/tlc-golden-cli-label", "formal/GoldenCli.tla", 12, "Invariant NameFollowsCount is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/GoldenCli-broken-version.cfg", ".zig-cache/tlc-golden-cli-version", "formal/GoldenCli.tla", 12, "Invariant VersionNeedsBoth is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/GoldenCli-broken-diff.cfg", ".zig-cache/tlc-golden-cli-diff", "formal/GoldenCli.tla", 12, "Invariant MatchKeepsCount is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/GoldenCli-broken-count.cfg", ".zig-cache/tlc-golden-cli-count", "formal/GoldenCli.tla", 12, "Invariant CountAdvances is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/GoldenCli-broken-type.cfg", ".zig-cache/tlc-golden-cli-type", "formal/GoldenCli.tla", 12, "Invariant TypeOK is violated.");

    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/ToolPathModel.lean");
    addLakeLean(b, formal, &lean_pin.step, "ToolPath.lean");
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/ToolPath.lean");
    addReadHashedLean(b, formal, &lean_pin.step, "ToolPath-broken-override.lean", "toolSource (some \"zig-out/bin/eb-staged-rebuild\") \".zig-cache/o/eb-staged-rebuild\" = \"zig-out/bin/eb-staged-rebuild\"");
    addReadHashedLean(b, formal, &lean_pin.step, "ToolPath-broken-unset.lean", "toolSource none \".zig-cache/o/eb-staged-rebuild\" = \".zig-cache/o/eb-staged-rebuild\"");
    addReadHashedLean(b, formal, &lean_pin.step, "ToolPath-broken-install.lean", "installedAfterGolden goldenDependsOnInstall \"release\" \"debug\" = \"release\"");
    addSpecTlc(b, formal, tla_jar, "formal/ToolPath.cfg", ".zig-cache/tlc-tool-path", "formal/ToolPath.tla", 0, "");
    addSpecTlc(b, formal, tla_jar, "formal/ToolPath-broken-override.cfg", ".zig-cache/tlc-tool-path-override", "formal/ToolPath.tla", 12, "Invariant OverrideWins is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/ToolPath-broken-unset.cfg", ".zig-cache/tlc-tool-path-unset", "formal/ToolPath.tla", 12, "Invariant UnsetUsesEmitted is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/ToolPath-broken-install.cfg", ".zig-cache/tlc-tool-path-install", "formal/ToolPath.tla", 12, "Invariant InstalledStays is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/ToolPath-broken-type.cfg", ".zig-cache/tlc-tool-path-type", "formal/ToolPath.tla", 12, "Invariant TypeOK is violated.");
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/CanonicalPathModel.lean");
    addLakeLean(b, formal, &lean_pin.step, "CanonicalPath.lean");
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/CanonicalPath.lean");
    addReadHashedLean(b, formal, &lean_pin.step, "CanonicalPath-broken-alias.lean", "heldText (afterPut false \"/esr-missing-absolute/tool-bin32\") = \"/esr-missing-absolute/tool-bin32\"");
    addReadHashedLean(b, formal, &lean_pin.step, "CanonicalPath-broken-existing.lean", "(canonical true (absolute true \"/cwd\" (start \"/repo\"))).held = Cell.arena");
    addSpecTlc(b, formal, tla_jar, "formal/CanonicalPath.cfg", ".zig-cache/tlc-canonical-path", "formal/CanonicalPath.tla", 0, "");
    addSpecTlc(b, formal, tla_jar, "formal/CanonicalPath-broken-alias.cfg", ".zig-cache/tlc-canonical-path-alias", "formal/CanonicalPath.tla", 12, "Invariant MissingPathKeepsText is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/CanonicalPath-broken-owner.cfg", ".zig-cache/tlc-canonical-path-owner", "formal/CanonicalPath.tla", 12, "Invariant MissingPathIsArenaOwned is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/CanonicalPath-broken-existing.cfg", ".zig-cache/tlc-canonical-path-existing", "formal/CanonicalPath.tla", 12, "Invariant ExistingPathIsArenaOwned is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/CanonicalPath-broken-type.cfg", ".zig-cache/tlc-canonical-path-type", "formal/CanonicalPath.tla", 12, "Invariant TypeOK is violated.");

    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/JsonEscapeModel.lean");
    addLakeLean(b, formal, &lean_pin.step, "JsonEscape.lean");
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/JsonEscape.lean");
    addReadHashedLean(b, formal, &lean_pin.step, "JsonEscape-broken-tab.lean", "escape 9 = [92, 116]");
    addReadHashedLean(b, formal, &lean_pin.step, "JsonEscape-broken-delete.lean", "escape 127 = [92, 117, 48, 48, 55, 102]");
    addReadHashedLean(b, formal, &lean_pin.step, "JsonEscape-broken-latin.lean", "escape 233 = [92, 117, 48, 48, 101, 57]");
    addReadHashedLean(b, formal, &lean_pin.step, "JsonEscape-broken-pair.lean", "escape 128512 = [92, 117, 100, 56, 51, 100, 92, 117, 100, 101, 48, 48]");
    addReadHashedLean(b, formal, &lean_pin.step, "JsonEscape-broken-hex.lean", "escape 11 = [92, 117, 48, 48, 48, 98]");
    addReadHashedLean(b, formal, &lean_pin.step, "JsonEscape-broken-byte.lean", "encodeBytes [255] = [34, 92, 117, 48, 48, 102, 102, 34]");
    addReadHashedLean(b, formal, &lean_pin.step, "JsonEscape-broken-utf8.lean", "encodeBytes [195, 169] = [34] ++ escape 233 ++ [34]");
    addSpecTlc(b, formal, tla_jar, "formal/JsonEscape.cfg", ".zig-cache/tlc-json-escape", "formal/JsonEscape.tla", 0, "");
    addSpecTlc(b, formal, tla_jar, "formal/JsonEscape-broken-tab.cfg", ".zig-cache/tlc-json-escape-tab", "formal/JsonEscape.tla", 12, "Invariant ShortEscapes is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/JsonEscape-broken-delete.cfg", ".zig-cache/tlc-json-escape-delete", "formal/JsonEscape.tla", 12, "Invariant OtherControls is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/JsonEscape-broken-latin.cfg", ".zig-cache/tlc-json-escape-latin", "formal/JsonEscape.tla", 12, "Invariant NonAscii is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/JsonEscape-broken-pair.cfg", ".zig-cache/tlc-json-escape-pair", "formal/JsonEscape.tla", 12, "Invariant AstralPair is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/JsonEscape-broken-type.cfg", ".zig-cache/tlc-json-escape-type", "formal/JsonEscape.tla", 12, "Invariant TypeOK is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/JsonEscape-broken-hex.cfg", ".zig-cache/tlc-json-escape-hex", "formal/JsonEscape.tla", 12, "Invariant LowerHex is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/JsonEscape-broken-byte.cfg", ".zig-cache/tlc-json-escape-byte", "formal/JsonEscape.tla", 12, "Invariant InvalidBytes is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/JsonEscape-broken-utf8.cfg", ".zig-cache/tlc-json-escape-utf8", "formal/JsonEscape.tla", 12, "Invariant ByteWalk is violated.");

    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/PrepareContextModel.lean");
    addLakeLean(b, formal, &lean_pin.step, "PrepareContext.lean");
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/PrepareContext.lean");
    addReadHashedLean(b, formal, &lean_pin.step, "PrepareContext-broken-failure.lean", "(prepareContext [(true, 493), (false, 493)]).exit = 1");
    addReadHashedLean(b, formal, &lean_pin.step, "PrepareContext-broken-mode.lean", "(prepareContext [(true, 493)]).modes = [488]");
    addSpecTlc(b, formal, tla_jar, "formal/PrepareContext.cfg", ".zig-cache/tlc-prepare-context", "formal/PrepareContext.tla", 0, "");
    addSpecTlc(b, formal, tla_jar, "formal/PrepareContext-broken-failure.cfg", ".zig-cache/tlc-prepare-context-failure", "formal/PrepareContext.tla", 12, "Invariant FailedChmodFails is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/PrepareContext-broken-mode.cfg", ".zig-cache/tlc-prepare-context-mode", "formal/PrepareContext.tla", 12, "Invariant SuccessfulChmodSetsMode is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/PrepareContext-broken-type.cfg", ".zig-cache/tlc-prepare-context-type", "formal/PrepareContext.tla", 12, "Invariant TypeOK is violated.");

    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/StagedRuntimeModel.lean");
    addLakeLean(b, formal, &lean_pin.step, "StagedRuntime.lean");
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/StagedRuntime.lean");
    addReadHashedLean(b, formal, &lean_pin.step, "StagedRuntime-broken-dialect.lean", "lmodDialect = Dialect.python");
    addReadHashedLean(b, formal, &lean_pin.step, "StagedRuntime-broken-child.lean", "startsInterpreter Child.inuse = false");
    addReadHashedLean(b, formal, &lean_pin.step, "StagedRuntime-broken-load.lean", "loadAccepted true [Stmt.set lmfiles otherFile] = false");
    addReadHashedLean(b, formal, &lean_pin.step, "StagedRuntime-broken-ready.lean", "holderReady 0 = false");
    addReadHashedLean(b, formal, &lean_pin.step, "StagedRuntime-broken-builders.lean", "startsInterpreter Child.builders = false");
    addReadHashedLean(b, formal, &lean_pin.step, "StagedRuntime-broken-lmod.lean", "startsInterpreter Child.lmod = false");
    addReadHashedLean(b, formal, &lean_pin.step, "StagedRuntime-broken-short.lean", "holderReady holdSteps = true");
    addReadHashedLean(b, formal, &lean_pin.step, "StagedRuntime-broken-refused.lean", "loadAccepted true [Stmt.set lmfiles staged] = true");
    addReadHashedLean(b, formal, &lean_pin.step, "StagedRuntime-broken-failed.lean", "loadAccepted false [Stmt.set lmfiles staged] = false");
    addSpecTlc(b, formal, tla_jar, "formal/StagedRuntime.cfg", ".zig-cache/tlc-staged-runtime", "formal/StagedRuntime.tla", 0, "");
    addSpecTlc(b, formal, tla_jar, "formal/StagedRuntime-broken-dialect.cfg", ".zig-cache/tlc-staged-runtime-dialect", "formal/StagedRuntime.tla", 12, "Invariant PythonDialect is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/StagedRuntime-broken-child.cfg", ".zig-cache/tlc-staged-runtime-child", "formal/StagedRuntime.tla", 12, "Invariant NativeChildren is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/StagedRuntime-broken-load.cfg", ".zig-cache/tlc-staged-runtime-load", "formal/StagedRuntime.tla", 12, "Invariant AcceptedIsStaged is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/StagedRuntime-broken-ready.cfg", ".zig-cache/tlc-staged-runtime-ready", "formal/StagedRuntime.tla", 12, "Invariant ReadyNeedsLongPath is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/StagedRuntime-broken-hold.cfg", ".zig-cache/tlc-staged-runtime-hold", "formal/StagedRuntime.tla", 12, "Invariant ReadyAfterHold is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/StagedRuntime-broken-type.cfg", ".zig-cache/tlc-staged-runtime-type", "formal/StagedRuntime.tla", 12, "Invariant TypeOK is violated.");

    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/LuaQuoteModel.lean");
    addLakeLean(b, formal, &lean_pin.step, "LuaQuote.lean");
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/LuaQuote.lean");
    addReadHashedLean(b, formal, &lean_pin.step, "LuaQuote-broken-quote.lean", "decode (quote [113, 34, 98, 92, 99, 1, 100, 2, 49, 10, 102]) =");
    addReadHashedLean(b, formal, &lean_pin.step, "LuaQuote-broken-slash.lean", "decode (quote [113, 34, 98, 92, 99, 1, 100, 2, 49, 10, 102]) =");
    addReadHashedLean(b, formal, &lean_pin.step, "LuaQuote-broken-decimal.lean", "encode [2, 49] = [92, 48, 48, 50, 49]");
    addReadHashedLean(b, formal, &lean_pin.step, "LuaQuote-broken-module.lean", "relay moduleLiteral = some ([113, 34, 98, 92, 99, 1, 100, 2, 49, 101, 10, 102, 9, 103], [])");
    addReadHashedLean(b, formal, &lean_pin.step, "LuaQuote-broken-head.lean", "encode [2, 49] = [92, 48, 48, 50, 49]");
    addReadHashedLean(b, formal, &lean_pin.step, "LuaQuote-broken-stop.lean", "decode (quote [113, 34, 98, 92, 99, 1, 100, 2, 49, 10, 102]) =");
    addReadHashedLean(b, formal, &lean_pin.step, "LuaQuote-broken-three.lean", "decode (quote [113, 34, 98, 92, 99, 1, 100, 2, 49, 10, 102]) =");
    addReadHashedLean(b, formal, &lean_pin.step, "LuaQuote-broken-escape.lean", "decode (quote [113, 34, 98, 92, 99, 1, 100, 2, 49, 10, 102]) =");
    addReadHashedLean(b, formal, &lean_pin.step, "LuaQuote-broken-plain.lean", "decode (quote [113, 34, 98, 92, 99, 1, 100, 2, 49, 10, 102]) =");
    addReadHashedLean(b, formal, &lean_pin.step, "LuaQuote-broken-close.lean", "decode (quote [113, 34, 98, 92, 99, 1, 100, 2, 49, 10, 102]) =");
    addReadHashedLean(b, formal, &lean_pin.step, "LuaQuote-broken-decode.lean", "decode (quote [113, 34, 98, 92, 99, 1, 100, 2, 49, 10, 102]) =");
    addReadHashedLean(b, formal, &lean_pin.step, "LuaQuote-broken-letter.lean", "encode [1, 100] = [92, 49, 100]");
    addReadHashedLean(b, formal, &lean_pin.step, "LuaQuote-broken-newline.lean", "encode [10] = [92, 10]");
    addSpecTlc(b, formal, tla_jar, "formal/LuaQuote.cfg", ".zig-cache/tlc-lua-quote", "formal/LuaQuote.tla", 0, "");
    addSpecTlc(b, formal, tla_jar, "formal/LuaQuote-broken-quote.cfg", ".zig-cache/tlc-lua-quote-quote", "formal/LuaQuote.tla", 12, "Invariant RoundTrip is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/LuaQuote-broken-slash.cfg", ".zig-cache/tlc-lua-quote-slash", "formal/LuaQuote.tla", 12, "Invariant RoundTrip is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/LuaQuote-broken-decimal.cfg", ".zig-cache/tlc-lua-quote-decimal", "formal/LuaQuote.tla", 12, "Invariant RoundTrip is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/LuaQuote-broken-module.cfg", ".zig-cache/tlc-lua-quote-module", "formal/LuaQuote.tla", 12, "Invariant ModuleSurvives is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/LuaQuote-broken-type.cfg", ".zig-cache/tlc-lua-quote-type", "formal/LuaQuote.tla", 12, "Invariant TypeOK is violated.");

    const builders_child = b.addExecutable(.{
        .name = "builders-child",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/builders_child.zig"),
            .target = target,
            .optimize = .ReleaseSafe,
        }),
    });
    options.addOptionPath("builders_child", builders_child.getEmittedBin());
    const unit = b.addTest(.{ .root_module = mod });
    unit.step.dependOn(&builders_child.step);
    const test_step = b.step("test", "Run the Zig unit tests");
    test_step.dependOn(&b.addRunArtifact(unit).step);

    const golden_options = b.addOptions();
    golden_options.addOption([]const u8, "repo_root", ".");
    const double_mod = b.createModule(.{
        .root_source_file = b.path("tests/golden_double.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    });
    const double_exe = b.addExecutable(.{ .name = "golden-double", .root_module = double_mod });
    const host_common = b.dependency("zig_common", .{ .target = b.graph.host, .optimize = .ReleaseSafe, .@"test-ops" = test_ops });
    const fake_lmod_exe = b.addExecutable(.{
        .name = "fake-lmod",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/fake_lmod.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
            .imports = &.{.{ .name = "zig_common", .module = host_common.module("zig_common") }},
        }),
    });
    b.installArtifact(fake_lmod_exe);
    const fake_lmod_unit = b.addTest(.{ .root_module = fake_lmod_exe.root_module });
    test_step.dependOn(&b.addRunArtifact(fake_lmod_unit).step);
    golden_options.addOptionPath("double_path", double_exe.getEmittedBin());
    const tool_options = b.addOptions();
    tool_options.addOptionPath("tool_path", exe.getEmittedBin());
    const golden_mod = b.createModule(.{
        .root_source_file = b.path("tests/golden_cli.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
        .imports = &.{
            .{ .name = "build_options", .module = golden_options.createModule() },
            .{ .name = "tool_options", .module = tool_options.createModule() },
        },
    });
    const golden_exe = b.addExecutable(.{ .name = "golden-cli", .root_module = golden_mod });
    const golden_run = b.addRunArtifact(golden_exe);
    golden_run.setCwd(b.path("."));
    golden_run.step.dependOn(&double_exe.step);
    golden_run.has_side_effects = true;
    b.step("golden-cli", "Compare eb-staged-rebuild with the golden command-line files").dependOn(&golden_run.step);
    const golden_unit = b.addTest(.{ .root_module = golden_mod });
    test_step.dependOn(&b.addRunArtifact(golden_unit).step);
    const double_unit = b.addTest(.{ .root_module = double_mod });
    test_step.dependOn(&b.addRunArtifact(double_unit).step);

    const version_mod = b.createModule(.{
        .root_source_file = b.path("tests/build_version.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
        .imports = &.{.{ .name = "build_options", .module = golden_options.createModule() }},
    });
    const version_exe = b.addExecutable(.{ .name = "build-version", .root_module = version_mod });
    const version_run = b.addRunArtifact(version_exe);
    version_run.setCwd(b.path("."));
    version_run.has_side_effects = true;
    b.step("build-version", "Check that --version carries build.zig.zon's version and -Dcommit").dependOn(&version_run.step);
    const version_unit = b.addTest(.{ .root_module = version_mod });
    test_step.dependOn(&b.addRunArtifact(version_unit).step);

    const checker = b.addExecutable(.{
        .name = "formal-check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("zig/formal_check.zig"),
            .target = b.graph.host,
        }),
    });
    const run_formal = b.addRunArtifact(checker);
    run_formal.addArg(tla_jar);
    run_formal.setCwd(b.path("."));
    run_formal.step.dependOn(&lean_pin.step);
    formal.dependOn(&run_formal.step);

    addLakeLean(b, formal, &lean_pin.step, "FuzzInputs.lean");
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/Model.lean");
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/Scratch.lean");
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/FuzzStep.lean");
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/Module.lean");
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/Journal.lean");
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/Walk.lean");
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/ListSizeModel.lean");
    addLakeLean(b, formal, &lean_pin.step, "ListSize.lean");
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/ListSize.lean");
    addReadHashedLean(b, formal, &lean_pin.step, "ListSize-broken-link.lean", "unsolved goals");
    addReadHashedLean(b, formal, &lean_pin.step, "ListSize-broken-twice.lean", "unsolved goals");
    addReadHashedLean(b, formal, &lean_pin.step, "ListSize-broken-mount.lean", "unsolved goals");
    addReadHashedLean(b, formal, &lean_pin.step, "ListSize-broken-total.lean", "unsolved goals");
    addReadHashedLean(b, formal, &lean_pin.step, "ListSize-broken-plain.lean", "unsolved goals");
    addReadHashedLean(b, formal, &lean_pin.step, "ListSize-broken-short.lean", "is false");
    addSpecTlc(b, formal, tla_jar, "formal/ListSize.cfg", ".zig-cache/tlc-list-size", "formal/ListSize.tla", 0, "");
    addSpecTlc(b, formal, tla_jar, "formal/ListSize-broken-link.cfg", ".zig-cache/tlc-list-size-link", "formal/ListSize.tla", 12, "Invariant LinkAddsNothing is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/ListSize-broken-twice.cfg", ".zig-cache/tlc-list-size-twice", "formal/ListSize.tla", 12, "Invariant SecondNameCountedOnce is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/ListSize-broken-mount.cfg", ".zig-cache/tlc-list-size-mount", "formal/ListSize.tla", 12, "Invariant OtherMountAddsNothing is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/ListSize-broken-total.cfg", ".zig-cache/tlc-list-size-total", "formal/ListSize.tla", 12, "Invariant TotalIsSumOfListed is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/ListSize-broken-plain.cfg", ".zig-cache/tlc-list-size-plain", "formal/ListSize.tla", 12, "Invariant PlainListingWithoutSize is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/ListSize-broken-short.cfg", ".zig-cache/tlc-list-size-short", "formal/ListSize.tla", 12, "Invariant ShortSStaysStateRoot is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/ListSize-broken-type.cfg", ".zig-cache/tlc-list-size-type", "formal/ListSize.tla", 12, "Invariant TypeOK is violated.");
    addReadHashedLean(b, formal, &lean_pin.step, "ListSize-broken-walk.lean", "Type mismatch");
    addSpecTlc(b, formal, tla_jar, "formal/ListWalk.cfg", ".zig-cache/tlc-list-walk", "formal/ListWalk.tla", 0, "");
    addSpecTlc(b, formal, tla_jar, "formal/ListWalk-broken-keep.cfg", ".zig-cache/tlc-list-walk-keep", "formal/ListWalk.tla", 12, "Invariant FinishedWalksLeaveNoLedger is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/ListWalk-broken-type.cfg", ".zig-cache/tlc-list-walk-type", "formal/ListWalk.tla", 12, "Invariant TypeOK is violated.");
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/UnfinishedModel.lean");
    addLakeLean(b, formal, &lean_pin.step, "Unfinished.lean");
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/Unfinished.lean");
    addReadHashedLean(b, formal, &lean_pin.step, "Unfinished-broken-classify.lean", "unsolved goals");
    addReadHashedLean(b, formal, &lean_pin.step, "Unfinished-broken-resume.lean", "unsolved goals");
    addReadHashedLean(b, formal, &lean_pin.step, "Unfinished-broken-rollback.lean", "unsolved goals");
    addReadHashedLean(b, formal, &lean_pin.step, "Unfinished-broken-order.lean", "Type mismatch");
    addReadHashedLean(b, formal, &lean_pin.step, "Unfinished-broken-missing.lean", "unsolved goals");
    addReadHashedLean(b, formal, &lean_pin.step, "Unfinished-broken-plain.lean", "unsolved goals");
    addReadHashedLean(b, formal, &lean_pin.step, "Unfinished-broken-prefix.lean", "is false");
    addReadHashedLean(b, formal, &lean_pin.step, "Unfinished-broken-landed.lean", "unsolved goals");
    addReadHashedLean(b, formal, &lean_pin.step, "Unfinished-broken-held.lean", "unsolved goals");
    addReadHashedLean(b, formal, &lean_pin.step, "Unfinished-broken-shared.lean", "unsolved goals");
    addReadHashedLean(b, formal, &lean_pin.step, "Unfinished-broken-complete.lean", "unsolved goals");
    addSpecTlc(b, formal, tla_jar, "formal/Unfinished.cfg", ".zig-cache/tlc-unfinished", "formal/Unfinished.tla", 0, "");
    addSpecTlc(b, formal, tla_jar, "formal/Unfinished-broken-classify.cfg", ".zig-cache/tlc-unfinished-classify", "formal/Unfinished.tla", 12, "Invariant EveryStateIsClassified is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/Unfinished-broken-resume.cfg", ".zig-cache/tlc-unfinished-resume", "formal/Unfinished.tla", 12, "Invariant ResumeStatesNameResume is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/Unfinished-broken-rollback.cfg", ".zig-cache/tlc-unfinished-rollback", "formal/Unfinished.tla", 12, "Invariant InterruptedRollbackNamesRollback is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/Unfinished-broken-order.cfg", ".zig-cache/tlc-unfinished-order", "formal/Unfinished.tla", 12, "Invariant SelectedIsOrderedSubset is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/Unfinished-broken-missing.cfg", ".zig-cache/tlc-unfinished-missing", "formal/Unfinished.tla", 12, "Invariant SelectedHoldsEveryUnfinished is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/Unfinished-broken-plain.cfg", ".zig-cache/tlc-unfinished-plain", "formal/Unfinished.tla", 12, "Invariant PlainStatusWithoutUnfinished is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/Unfinished-broken-prefix.cfg", ".zig-cache/tlc-unfinished-prefix", "formal/Unfinished.tla", 12, "Invariant OnlyFullUnfinishedOption is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/Unfinished-broken-type.cfg", ".zig-cache/tlc-unfinished-type", "formal/Unfinished.tla", 12, "Invariant TypeOK is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/Unfinished-broken-landed.cfg", ".zig-cache/tlc-unfinished-landed", "formal/Unfinished.tla", 12, "Invariant LandedStopNamesIntervention is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/Unfinished-broken-held.cfg", ".zig-cache/tlc-unfinished-held", "formal/Unfinished.tla", 12, "Invariant HeldResumeNamesIntervention is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/Unfinished-broken-shared.cfg", ".zig-cache/tlc-unfinished-shared", "formal/Unfinished.tla", 12, "Invariant SharedLandedStopNamesIntervention is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/Unfinished-broken-complete.cfg", ".zig-cache/tlc-unfinished-complete", "formal/Unfinished.tla", 12, "Invariant CompleteLandedStopNamesIntervention is violated.");
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/UnpublishedModel.lean");
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/Unpublished.lean");
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/ModuleFileModel.lean");
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/ModuleFile.lean");
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/RecoverStopModel.lean");
    addLakeLean(b, formal, &lean_pin.step, "RecoverStop.lean");
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/RecoverStop.lean");
    addReadHashedLean(b, formal, &lean_pin.step, "RecoverStop-broken-plain.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "RecoverStop-broken-linked.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "RecoverStop-broken-preview.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "RecoverStop-broken-quiet.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "RecoverStop-broken-names.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "RecoverStop-broken-retry.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "RecoverStop-broken-record.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "RecoverStop-broken-again.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "RecoverStop-broken-undo.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "RecoverStop-broken-exit.lean", "Tactic `decide` proved");
    addSpecTlc(b, formal, tla_jar, "formal/RecoverStop.cfg", ".zig-cache/tlc-recover-stop", "formal/RecoverStop.tla", 0, "");
    addSpecTlc(b, formal, tla_jar, "formal/RecoverStop-broken-plain.cfg", ".zig-cache/tlc-recover-stop-plain", "formal/RecoverStop.tla", 12, "Invariant RefusedPlainRecoveryNeedsIntervention is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/RecoverStop-broken-linked.cfg", ".zig-cache/tlc-recover-stop-linked", "formal/RecoverStop.tla", 12, "Invariant RefusedLinkedRecoveryStaysFailed is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/RecoverStop-broken-preview.cfg", ".zig-cache/tlc-recover-stop-preview", "formal/RecoverStop.tla", 12, "Invariant PreviewGivesTheRecoveryOutcome is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/RecoverStop-broken-quiet.cfg", ".zig-cache/tlc-recover-stop-quiet", "formal/RecoverStop.tla", 12, "Invariant PreviewRecordsAndMovesNothing is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/RecoverStop-broken-names.cfg", ".zig-cache/tlc-recover-stop-names", "formal/RecoverStop.tla", 12, "Invariant RecoveryKeepsBothTrees is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/RecoverStop-broken-retry.cfg", ".zig-cache/tlc-recover-stop-retry", "formal/RecoverStop.tla", 12, "Invariant FailedRetryFlushNeedsIntervention is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/RecoverStop-broken-record.cfg", ".zig-cache/tlc-recover-stop-record", "formal/RecoverStop.tla", 12, "Invariant OnlyAPlainStopIsRecorded is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/RecoverStop-broken-again.cfg", ".zig-cache/tlc-recover-stop-again", "formal/RecoverStop.tla", 12, "Invariant RecordedStopKeepsTheNames is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/RecoverStop-broken-undo.cfg", ".zig-cache/tlc-recover-stop-undo", "formal/RecoverStop.tla", 12, "Invariant RecordedStopSkipsTheRestore is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/RecoverStop-broken-exit.cfg", ".zig-cache/tlc-recover-stop-exit", "formal/RecoverStop.tla", 12, "Invariant BothRefusalsExit2 is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/RecoverStop-broken-type.cfg", ".zig-cache/tlc-recover-stop-type", "formal/RecoverStop.tla", 12, "Invariant TypeOK is violated.");
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/ClosedParentModel.lean");
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/ClosedParent.lean");
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/FuzzSeedsModel.lean");
    addLakeLean(b, formal, &lean_pin.step, "FuzzSeeds.lean");
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/FuzzSeeds.lean");
    addReadHashedLean(b, formal, &lean_pin.step, "FuzzSeeds-broken-bytes.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "FuzzSeeds-broken-order.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "FuzzSeeds-broken-fit.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "FuzzSeeds-broken-name.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "FuzzSeeds-broken-content.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "FuzzSeeds-broken-other.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "FuzzSeeds-broken-plain.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "FuzzSeeds-broken-first.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "FuzzSeeds-broken-gate.lean", "Tactic `decide` proved");
    addSpecTlc(b, formal, tla_jar, "formal/FuzzSeeds.cfg", ".zig-cache/tlc-fuzz-seeds", "formal/FuzzSeeds.tla", 0, "");
    addSpecTlc(b, formal, tla_jar, "formal/FuzzSeeds-broken-bytes.cfg", ".zig-cache/tlc-fuzz-seeds-bytes", "formal/FuzzSeeds.tla", 12, "Invariant SeedsKept is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/FuzzSeeds-broken-order.cfg", ".zig-cache/tlc-fuzz-seeds-order", "formal/FuzzSeeds.tla", 12, "Invariant OrderKept is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/FuzzSeeds-broken-fit.cfg", ".zig-cache/tlc-fuzz-seeds-fit", "formal/FuzzSeeds.tla", 12, "Invariant SlicesFit is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/FuzzSeeds-broken-name.cfg", ".zig-cache/tlc-fuzz-seeds-name", "formal/FuzzSeeds.tla", 12, "Invariant BinaryNameRefused is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/FuzzSeeds-broken-content.cfg", ".zig-cache/tlc-fuzz-seeds-content", "formal/FuzzSeeds.tla", 12, "Invariant BinaryContentRefused is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/FuzzSeeds-broken-other.cfg", ".zig-cache/tlc-fuzz-seeds-other", "formal/FuzzSeeds.tla", 12, "Invariant OtherEntryRefused is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/FuzzSeeds-broken-plain.cfg", ".zig-cache/tlc-fuzz-seeds-plain", "formal/FuzzSeeds.tla", 12, "Invariant PlainCorpusAccepted is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/FuzzSeeds-broken-first.cfg", ".zig-cache/tlc-fuzz-seeds-first", "formal/FuzzSeeds.tla", 12, "Invariant StopsAtFirstRefusal is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/FuzzSeeds-broken-gate.cfg", ".zig-cache/tlc-fuzz-seeds-gate", "formal/FuzzSeeds.tla", 12, "Invariant EveryRunGated is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/FuzzSeeds-broken-type.cfg", ".zig-cache/tlc-fuzz-seeds-type", "formal/FuzzSeeds.tla", 12, "Invariant TypeOK is violated.");
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/CaptureFilesModel.lean");
    addLakeLean(b, formal, &lean_pin.step, "CaptureFiles.lean");
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/CaptureFiles.lean");
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/UnlinkIntentModel.lean");
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/UnlinkIntent.lean");
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/ReferenceScanModel.lean");
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/ReferenceScan.lean");
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/RollbackPreviewModel.lean");
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/RollbackPreview.lean");
    addReadHashedLean(b, formal, &lean_pin.step, "CaptureFiles-broken-own.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "CaptureFiles-broken-other.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "CaptureFiles-broken-order.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "CaptureFiles-broken-free.lean", "Tactic `decide` proved");
    addSpecTlc(b, formal, tla_jar, "formal/CaptureFiles.cfg", ".zig-cache/tlc-capture-files", "formal/CaptureFiles.tla", 0, "");
    addSpecTlc(b, formal, tla_jar, "formal/CaptureFiles-broken-own.cfg", ".zig-cache/tlc-capture-files-own", "formal/CaptureFiles.tla", 12, "Invariant OwnOutputOnly is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/CaptureFiles-broken-other.cfg", ".zig-cache/tlc-capture-files-other", "formal/CaptureFiles.tla", 12, "Invariant ContentIsOwn is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/CaptureFiles-broken-order.cfg", ".zig-cache/tlc-capture-files-order", "formal/CaptureFiles.tla", 12, "Invariant OrderKept is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/CaptureFiles-broken-free.cfg", ".zig-cache/tlc-capture-files-free", "formal/CaptureFiles.tla", 12, "Invariant OpenUntilClosed is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/CaptureFiles-broken-type.cfg", ".zig-cache/tlc-capture-files-type", "formal/CaptureFiles.tla", 12, "Invariant TypeOK is violated.");
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/InuseHoldersModel.lean");
    addLakeLean(b, formal, &lean_pin.step, "InuseHolders.lean");
    addLakeLean(b, formal, &lean_pin.step, "ComparatorChallenges/InuseHolders.lean");
    addReadHashedLean(b, formal, &lean_pin.step, "InuseHolders-broken-alive.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "InuseHolders-broken-wait.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "InuseHolders-broken-idle.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "InuseHolders-broken-finish.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "InuseHolders-broken-orphan.lean", "Tactic `decide` proved");
    addSpecTlc(b, formal, tla_jar, "formal/InuseHolders.cfg", ".zig-cache/tlc-inuse-holders", "formal/InuseHolders.tla", 0, "");
    addSpecTlc(b, formal, tla_jar, "formal/InuseHolders-broken-alive.cfg", ".zig-cache/tlc-inuse-holders-alive", "formal/InuseHolders.tla", 12, "Invariant HolderAliveAtScan is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/InuseHolders-broken-wait.cfg", ".zig-cache/tlc-inuse-holders-wait", "formal/InuseHolders.tla", 12, "Invariant ScanAfterStart is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/InuseHolders-broken-idle.cfg", ".zig-cache/tlc-inuse-holders-idle", "formal/InuseHolders.tla", 12, "Invariant ScanSeesOnlyOwn is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/InuseHolders-broken-finish.cfg", ".zig-cache/tlc-inuse-holders-finish", "formal/InuseHolders.tla", 12, "Invariant LockFreeWhenOutside is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/InuseHolders-broken-orphan.cfg", ".zig-cache/tlc-inuse-holders-orphan", "formal/InuseHolders.tla", 12, "Invariant KilledHoldsNothing is violated.");
    addSpecTlc(b, formal, tla_jar, "formal/InuseHolders-broken-type.cfg", ".zig-cache/tlc-inuse-holders-type", "formal/InuseHolders.tla", 12, "Invariant TypeOK is violated.");
    addReadHashedLean(b, formal, &lean_pin.step, "FuzzInputs-broken-gate.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "FuzzInputs-broken-link.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "FuzzInputs-broken-safe.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "FuzzInputs-broken-bound.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "FuzzInputs-broken-corpus.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "FuzzInputs-broken-root.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "FuzzInputs-broken-absent.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "FuzzInputs-broken-marker.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "FuzzInputs-broken-old.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "FuzzInputs-broken-schema.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "FuzzInputs-broken-ledger.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "FuzzInputs-broken-config.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "FuzzInputs-broken-climb.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "FuzzInputs-broken-follow.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "FuzzInputs-broken-octal.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "FuzzInputs-broken-length.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "FuzzInputs-broken-str.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "FuzzInputs-broken-repr.lean", "Tactic `decide` proved");
    addReadHashedLean(b, formal, &lean_pin.step, "FuzzInputs-broken-oracle.lean", "Tactic `decide` proved");
    addSpecTlc(b, formal, tla_jar, "formal/FuzzInputs.cfg", ".zig-cache/tlc-fuzz-inputs", "formal/FuzzInputs.tla", 0, "");
    addSpecTlc(b, formal, tla_jar, "formal/FuzzInputs-broken-type.cfg", ".zig-cache/tlc-fuzz-inputs-type", "formal/FuzzInputs.tla", 12, "Invariant TypeOK is violated");
    addSpecTlc(b, formal, tla_jar, "formal/FuzzInputs-broken-safe.cfg", ".zig-cache/tlc-fuzz-inputs-safe", "formal/FuzzInputs.tla", 12, "Invariant FuzzUsesSafe is violated");
    addSpecTlc(b, formal, tla_jar, "formal/FuzzInputs-broken-bound.cfg", ".zig-cache/tlc-fuzz-inputs-bound", "formal/FuzzInputs.tla", 12, "Invariant FuzzBounded is violated");
    addSpecTlc(b, formal, tla_jar, "formal/FuzzInputs-broken-corpus.cfg", ".zig-cache/tlc-fuzz-inputs-corpus", "formal/FuzzInputs.tla", 12, "Invariant CorpusReplayed is violated");
    addSpecTlc(b, formal, tla_jar, "formal/FuzzInputs-broken-gate.cfg", ".zig-cache/tlc-fuzz-inputs-gate", "formal/FuzzInputs.tla", 12, "Invariant GateStaysInside is violated");
    addSpecTlc(b, formal, tla_jar, "formal/FuzzInputs-broken-schema.cfg", ".zig-cache/tlc-fuzz-inputs-schema", "formal/FuzzInputs.tla", 12, "Invariant JournalAccepted is violated");
    addSpecTlc(b, formal, tla_jar, "formal/FuzzInputs-broken-config.cfg", ".zig-cache/tlc-fuzz-inputs-config", "formal/FuzzInputs.tla", 12, "Invariant ConfigAccepted is violated");
    addSpecTlc(b, formal, tla_jar, "formal/FuzzInputs-broken-marker.cfg", ".zig-cache/tlc-fuzz-inputs-marker", "formal/FuzzInputs.tla", 12, "Invariant MarkerKept is violated");
    addSpecTlc(b, formal, tla_jar, "formal/ReplaceOracle.cfg", ".zig-cache/tlc-replace-oracle", "formal/ReplaceOracle.tla", 0, "");
    addSpecTlc(b, formal, tla_jar, "formal/ReplaceOracle-broken-type.cfg", ".zig-cache/tlc-replace-oracle-type", "formal/ReplaceOracle.tla", 12, "Invariant TypeOK is violated");
    addSpecTlc(b, formal, tla_jar, "formal/ReplaceOracle-broken-agree.cfg", ".zig-cache/tlc-replace-oracle-agree", "formal/ReplaceOracle.tla", 12, "Invariant OracleAgrees is violated");
    addSpecTlc(b, formal, tla_jar, "formal/ReplaceOracle-broken-masked.cfg", ".zig-cache/tlc-replace-oracle-masked", "formal/ReplaceOracle.tla", 12, "Invariant MaskedBoundaryRewrites is violated");
    addSpecTlc(b, formal, tla_jar, "formal/ReplaceOracle-broken-path.cfg", ".zig-cache/tlc-replace-oracle-path", "formal/ReplaceOracle.tla", 12, "Invariant PathBoundaryKeeps is violated");

    const comparator_mode = b.option([]const u8, "comparator-mode", "auto, comparator or fallback") orelse "auto";
    if (!std.mem.eql(u8, comparator_mode, "auto") and !std.mem.eql(u8, comparator_mode, "comparator") and !std.mem.eql(u8, comparator_mode, "fallback")) {
        std.debug.print("-Dcomparator-mode must be auto, comparator or fallback, found {s}\n", .{comparator_mode});
        std.process.exit(1);
    }
    const comparator_mod = b.createModule(.{
        .root_source_file = b.path("formal/comparator_check.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    });
    const comparator_exe = b.addExecutable(.{ .name = "comparator-check", .root_module = comparator_mod });
    const comparator_run = b.addRunArtifact(comparator_exe);
    comparator_run.addArg(comparator_mode);
    comparator_run.setCwd(b.path("formal"));
    comparator_run.has_side_effects = true;
    comparator_run.expectExitCode(0);
    comparator_run.step.dependOn(&lean_pin.step);
    const comparator_unit = b.addRunArtifact(b.addTest(.{ .root_module = comparator_mod }));
    const comparator = b.step("comparator", "Check the Lean 4 solutions against formal/ComparatorChallenges/");
    comparator.dependOn(&comparator_unit.step);
    comparator.dependOn(&comparator_run.step);
    formal.dependOn(comparator);

    const corpus_mod = b.createModule(.{
        .root_source_file = b.path("zig/fuzz_corpus_check.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    });
    const corpus_exe = b.addExecutable(.{ .name = "fuzz-corpus-check", .root_module = corpus_mod });
    const corpus_run = b.addRunArtifact(corpus_exe);
    corpus_run.setCwd(b.path("."));
    corpus_run.has_side_effects = true;
    corpus_run.expectExitCode(0);
    b.step("fuzz-corpus-check", "Refuse a binary file, a .bin or .gz name in any letter case, a directory or a symlink in zig/fuzz_corpus/").dependOn(&corpus_run.step);

    const fuzz_replay = b.addTest(.{ .root_module = fuzzModule(b, target, optimize, test_ops, options.createModule()) });
    test_step.dependOn(&b.addRunArtifact(fuzz_replay).step);

    // Debug mode in Zig 0.17.1 can stop the fuzzer with "pcs_len was zero",
    // so the fuzz tests are compiled in safe optimization.
    const fuzz_tests = b.addTest(.{ .root_module = fuzzModule(b, target, .ReleaseSafe, test_ops, options.createModule()) });
    const run_fuzz_tests = b.addRunArtifact(fuzz_tests);
    b.step("fuzz-tests", "Run the fuzz tests in safe optimization, fuzzing under --fuzz").dependOn(&run_fuzz_tests.step);

    const size_common = b.dependency("zig_common", .{ .target = target, .optimize = .ReleaseSafe, .@"test-ops" = test_ops });
    const size_fuzz = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("zig/fuzz_size_test.zig"),
            .target = target,
            .optimize = .ReleaseSafe,
            .imports = &.{
                .{ .name = "zig_common", .module = size_common.module("zig_common") },
                .{ .name = "build_options", .module = options.createModule() },
            },
        }),
        .use_llvm = true,
    });
    const run_size_fuzz = b.addRunArtifact(size_fuzz);
    test_step.dependOn(&run_size_fuzz.step);
    b.step("fuzz-size", "Run the list --size accounting fuzz test, built with LLVM").dependOn(&run_size_fuzz.step);
    gateRuns(test_step, &corpus_run.step);
    run_fuzz_tests.step.dependOn(&corpus_run.step);

    const fuzz_limit = b.option(u32, "fuzz-limit", "Iterations of zig build fuzz, from 1 to 1000000") orelse 1000;
    if (fuzz_limit == 0 or fuzz_limit > 1_000_000) {
        std.debug.print("-Dfuzz-limit must be from 1 to 1000000, found {d}\n", .{fuzz_limit});
        std.process.exit(1);
    }
    // Zig 0.17.1 hides -Doptimize when preferred_optimize_mode is set.
    // --release=safe selects that preferred mode, which is safe.
    const fuzz_run = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build",
        "fuzz-tests",
        "--release=safe",
        b.fmt("--fuzz={d}", .{fuzz_limit}),
        "--summary",
        "all",
    });
    if (!target.query.isNative()) {
        const triple = target.result.zigTriple(b.allocator) catch @panic("out of memory");
        fuzz_run.addArg(b.fmt("-Dtarget={s}", .{triple}));
    }
    fuzz_run.setCwd(b.path("."));
    fuzz_run.has_side_effects = true;
    fuzz_run.expectExitCode(0);
    fuzz_run.step.dependOn(&corpus_run.step);
    b.step("fuzz", "Fuzz the eb-staged-rebuild parsers in safe optimization with a bounded --fuzz limit").dependOn(&fuzz_run.step);
}
