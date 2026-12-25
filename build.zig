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
    addReadHashedLean(b, formal, &lean_pin.step, "ReadHashed.lean", null);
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

    const unit = b.addTest(.{ .root_module = mod });
    b.step("test", "Run the Zig unit tests").dependOn(&b.addRunArtifact(unit).step);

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
}
