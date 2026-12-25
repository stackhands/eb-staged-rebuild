//! Check the Lean 4 proofs and the Temporal Logic of Actions models.
const std = @import("std");

const Io = std.Io;

/// Check the Lean 4 proofs and the Temporal Logic of Actions models.
/// The argument is the path to tla2tools.jar.
pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.next();
    const jar = args.next() orelse {
        std.debug.print("usage: formal-check tla2tools.jar\n", .{});
        return error.CheckFailed;
    };

    const root = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(root);
    const formal = try std.fmt.allocPrint(gpa, "{s}/formal", .{root});
    defer gpa.free(formal);

    const version = try run(gpa, io, &.{ "lean", "--version" }, formal);
    defer gpa.free(version.stdout);
    defer gpa.free(version.stderr);
    if (!version.term.success()) return fail("lean --version failed", .{});
    const version_text = try std.mem.concat(gpa, u8, &.{ version.stdout, version.stderr });
    defer gpa.free(version_text);
    if (std.mem.indexOf(u8, version_text, "4.34.1") == null) {
        std.debug.print("lean --version did not report 4.34.1:\n{s}\n", .{version_text});
        return error.CheckFailed;
    }
    std.debug.print("lean --version ok\n", .{});

    try expectOk(gpa, io, &.{ "lean", "ReferenceScan.lean" }, formal, "ReferenceScan.lean");
    try expectFail(gpa, io, &.{ "lean", "ReferenceScan-exact-broken.lean" }, formal, "referencePartialAt scanLimit scanLimit = false");
    try expectFail(gpa, io, &.{ "lean", "ReferenceScan-covered-broken.lean" }, formal, "referenceCoveredShort scanLimit scanLimit = scanLimit");
    try expectFail(gpa, io, &.{ "lean", "ReferenceScan-one-past-broken.lean" }, formal, "referencePartialLate (scanLimit + 1) scanLimit = true");
    try expectFail(gpa, io, &.{ "lean", "ReferenceScan-short-broken.lean" }, formal, "referenceCoveredClip 1 scanLimit = 1");

    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-reference-good");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-reference-exact");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-reference-partial");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-reference-short");

    try expectOk(gpa, io, &.{
        "java",                          "-cp",     jar,                        "tlc2.TLC",
        "-workers",                      "1",       "-noGenerateSpecTE",        "-metadir",
        ".zig-cache/tlc-reference-good", "-config", "formal/ReferenceScan.cfg", "formal/ReferenceScan.tla",
    }, root, "ReferenceScan.cfg");

    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-reference-exact", "formal/ReferenceScan-exact-broken.cfg", "formal/ReferenceScan.tla", "ExactLimitFullyCovered");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-reference-partial", "formal/ReferenceScan-partial-broken.cfg", "formal/ReferenceScan.tla", "OnePastIsPartial");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-reference-short", "formal/ReferenceScan-short-broken.cfg", "formal/ReferenceScan.tla", "ShorterIsWhole");

    try expectOk(gpa, io, &.{ "lean", "ModuleFile.lean" }, formal, "ModuleFile.lean");
    try expectFail(gpa, io, &.{ "lean", "ModuleFile-exact-broken.lean" }, formal, "acceptShort 0 moduleByteLimit moduleByteLimit = true");
    try expectFail(gpa, io, &.{ "lean", "ModuleFile-past-broken.lean" }, formal, "acceptLate moduleByteLimit 1 moduleByteLimit = false");
    try expectFail(gpa, io, &.{ "lean", "ModuleFile-land-broken.lean" }, formal, "acceptLand (moduleByteLimit - moduleChunk) moduleChunk moduleByteLimit = true");
    try expectFail(gpa, io, &.{ "lean", "ModuleFile-pass-broken.lean" }, formal, "acceptPass (moduleByteLimit - moduleChunk + 1) moduleChunk moduleByteLimit = false");
    try expectFail(gpa, io, &.{ "lean", "ModuleFile-hash-broken.lean" }, formal, "hashChunks concatHasher [] [[1], [2]] = concatHasher.update [] [1, 2]");
    try expectFail(gpa, io, &.{ "lean", "ModuleFile-scan-broken.lean" }, formal, "dropChunk [] [1, 2] = [] ++ [1, 2]");

    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-module-good");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-module-exact");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-module-past");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-module-hash");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-module-scan");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-module-limit");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-module-type");

    try expectOk(gpa, io, &.{
        "java",                       "-cp",     jar,                     "tlc2.TLC",
        "-workers",                   "1",       "-noGenerateSpecTE",     "-metadir",
        ".zig-cache/tlc-module-good", "-config", "formal/ModuleFile.cfg", "formal/ModuleFile.tla",
    }, root, "ModuleFile.cfg");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-module-exact", "formal/ModuleFile-exact-broken.cfg", "formal/ModuleFile.tla", "ExactLimitAccepted");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-module-past", "formal/ModuleFile-past-broken.cfg", "formal/ModuleFile.tla", "OnePastRefused");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-module-hash", "formal/ModuleFile-hash-broken.cfg", "formal/ModuleFile.tla", "HashedIsPrefix");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-module-scan", "formal/ModuleFile-scan-broken.cfg", "formal/ModuleFile.tla", "ScannedIsPrefix");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-module-limit", "formal/ModuleFile-limit-broken.cfg", "formal/ModuleFile.tla", "WithinLimit");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-module-type", "formal/ModuleFile-type-broken.cfg", "formal/ModuleFile.tla", "TypeOK");

    try expectOk(gpa, io, &.{ "lean", "Unpublished.lean" }, formal, "Unpublished.lean");
    try expectFail(gpa, io, &.{ "lean", "Unpublished-listed-broken.lean" }, formal, "((listed sample).all fun g => unpublished g.state) = true");
    try expectFail(gpa, io, &.{ "lean", "Unpublished-path-broken.lean" }, formal, "unpublishedPath workCwd");
    try expectFail(gpa, io, &.{ "lean", "Unpublished-ctime-broken.lean" }, formal, "stateRecord");
    try expectFail(gpa, io, &.{ "lean", "Unpublished-atime-broken.lean" }, formal, "stateRecord");
    try expectFail(gpa, io, &.{ "lean", "Unpublished-prefix-broken.lean" }, formal, "listShowsNewOptions");
    try expectFail(gpa, io, &.{ "lean", "Unpublished-option-prefix-broken.lean" }, formal, "ListTok.helpPrefix");
    try expectFail(gpa, io, &.{ "lean", "Unpublished-root-broken.lean" }, formal, "unpublishedJournalDir");
    try expectFail(gpa, io, &.{ "lean", "Unpublished-plain-broken.lean" }, formal, "plainListJournalDir");

    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-unpublished-good");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-unpublished-write");
    try expectOk(gpa, io, &.{
        "java",                            "-cp",     jar,                      "tlc2.TLC",
        "-workers",                        "1",       "-noGenerateSpecTE",      "-metadir",
        ".zig-cache/tlc-unpublished-good", "-config", "formal/Unpublished.cfg", "formal/Unpublished.tla",
    }, root, "Unpublished.cfg");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-unpublished-write", "formal/Unpublished-broken-write.cfg", "formal/Unpublished.tla", "WritesNothing");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-unpublished-listed");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-unpublished-listed", "formal/Unpublished-broken-listed.cfg", "formal/Unpublished.tla", "EveryListedIsUnpublished");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-unpublished-type");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-unpublished-type", "formal/Unpublished-broken-type.cfg", "formal/Unpublished.tla", "TypeOK");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-unpublished-path");
    try expectOk(gpa, io, &.{
        "java",                            "-cp",     jar,                          "tlc2.TLC",
        "-workers",                        "1",       "-noGenerateSpecTE",          "-metadir",
        ".zig-cache/tlc-unpublished-path", "-config", "formal/UnpublishedPath.cfg", "formal/UnpublishedPath.tla",
    }, root, "UnpublishedPath.cfg");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-unpublished-path-relative");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-unpublished-path-relative", "formal/UnpublishedPath-broken-relative.cfg", "formal/UnpublishedPath.tla", "UnpublishedPathIsAbsolute");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-unpublished-record");
    try expectOk(gpa, io, &.{
        "java",                              "-cp",     jar,                            "tlc2.TLC",
        "-workers",                          "1",       "-noGenerateSpecTE",            "-metadir",
        ".zig-cache/tlc-unpublished-record", "-config", "formal/UnpublishedRecord.cfg", "formal/UnpublishedRecord.tla",
    }, root, "UnpublishedRecord.cfg");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-unpublished-record-ctime");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-unpublished-record-ctime", "formal/UnpublishedRecord-broken-ctime.cfg", "formal/UnpublishedRecord.tla", "CtimeMovesRecord");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-unpublished-record-atime");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-unpublished-record-atime", "formal/UnpublishedRecord-broken-atime.cfg", "formal/UnpublishedRecord.tla", "AtimeLeavesRecord");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-unpublished-prefix");
    try expectOk(gpa, io, &.{
        "java",                              "-cp",     jar,                            "tlc2.TLC",
        "-workers",                          "1",       "-noGenerateSpecTE",            "-metadir",
        ".zig-cache/tlc-unpublished-prefix", "-config", "formal/UnpublishedPrefix.cfg", "formal/UnpublishedPrefix.tla",
    }, root, "UnpublishedPrefix.cfg");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-unpublished-prefix-exact");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-unpublished-prefix-exact", "formal/UnpublishedPrefix-broken-exact.cfg", "formal/UnpublishedPrefix.tla", "PrefixTakesNextToken");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-unpublished-prefix-equals");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-unpublished-prefix-equals", "formal/UnpublishedPrefix-broken-equals.cfg", "formal/UnpublishedPrefix.tla", "EqualsKeepsNextOption");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-unpublished-prefix-option");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-unpublished-prefix-option", "formal/UnpublishedPrefix-broken-option.cfg", "formal/UnpublishedPrefix.tla", "OptionPrefixShowsNew");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-unpublished-root");
    try expectOk(gpa, io, &.{
        "java",                            "-cp",     jar,                          "tlc2.TLC",
        "-workers",                        "1",       "-noGenerateSpecTE",          "-metadir",
        ".zig-cache/tlc-unpublished-root", "-config", "formal/UnpublishedRoot.cfg", "formal/UnpublishedRoot.tla",
    }, root, "UnpublishedRoot.cfg");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-unpublished-root-given");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-unpublished-root-given", "formal/UnpublishedRoot-broken-given.cfg", "formal/UnpublishedRoot.tla", "JournalsFromAbsoluteRoot");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-unpublished-root-plain");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-unpublished-root-plain", "formal/UnpublishedRoot-broken-plain.cfg", "formal/UnpublishedRoot.tla", "PlainListKeepsGivenRoot");
    std.debug.print("formal checks passed\n", .{});
}

fn fail(comptime text: []const u8, args: anytype) error{CheckFailed} {
    std.debug.print(text ++ "\n", args);
    return error.CheckFailed;
}

const Ran = struct {
    term: std.process.Child.Term,
    stdout: []u8,
    stderr: []u8,
};

fn run(gpa: std.mem.Allocator, io: Io, argv: []const []const u8, cwd: []const u8) !Ran {
    const res = try std.process.run(gpa, io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
    });
    return .{ .term = res.term, .stdout = res.stdout, .stderr = res.stderr };
}

fn expectOk(gpa: std.mem.Allocator, io: Io, argv: []const []const u8, cwd: []const u8, label: []const u8) !void {
    const res = try run(gpa, io, argv, cwd);
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    if (!res.term.success()) {
        std.debug.print("{s} failed:\n{s}{s}\n", .{ label, res.stdout, res.stderr });
        return error.CheckFailed;
    }
    std.debug.print("{s} ok\n", .{label});
}

fn expectFail(gpa: std.mem.Allocator, io: Io, argv: []const []const u8, cwd: []const u8, needle: []const u8) !void {
    const res = try run(gpa, io, argv, cwd);
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    const text = try std.mem.concat(gpa, u8, &.{ res.stdout, res.stderr });
    defer gpa.free(text);
    if (res.term.success()) {
        std.debug.print("{s} was accepted\n", .{needle});
        return error.CheckFailed;
    }
    if (std.mem.indexOf(u8, text, needle) == null or std.mem.indexOf(u8, text, "is false") == null) {
        std.debug.print("{s} failed without the refused claim:\n{s}\n", .{ needle, text });
        return error.CheckFailed;
    }
    std.debug.print("{s} rejected\n", .{needle});
}

fn expectTlcFail(gpa: std.mem.Allocator, io: Io, jar: []const u8, cwd: []const u8, metadir: []const u8, cfg: []const u8, spec: []const u8, invariant: []const u8) !void {
    const res = try run(gpa, io, &.{
        "java",     "-cp",     jar,                 "tlc2.TLC",
        "-workers", "1",       "-noGenerateSpecTE", "-metadir",
        metadir,    "-config", cfg,                 spec,
    }, cwd);
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    const text = try std.mem.concat(gpa, u8, &.{ res.stdout, res.stderr });
    defer gpa.free(text);
    if (res.term.success()) {
        std.debug.print("{s} was accepted\n", .{cfg});
        return error.CheckFailed;
    }
    const named = std.fmt.allocPrint(gpa, "Invariant {s} is violated", .{invariant}) catch return error.OutOfMemory;
    defer gpa.free(named);
    if (std.mem.indexOf(u8, text, named) == null or std.mem.indexOf(u8, text, "State 2:") == null) {
        std.debug.print("{s} did not violate {s} after a step:\n{s}\n", .{ cfg, invariant, text });
        return error.CheckFailed;
    }
    std.debug.print("{s} violated {s}\n", .{ cfg, invariant });
}
