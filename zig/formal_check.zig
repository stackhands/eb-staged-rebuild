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

    try expectOk(gpa, io, &.{ "lake", "lean", "ReferenceScan.lean" }, formal, "ReferenceScan.lean");
    try expectFail(gpa, io, &.{ "lean", "ReferenceScan-exact-broken.lean" }, formal, "referencePartial scanLimit scanLimit = false");
    try expectFail(gpa, io, &.{ "lean", "ReferenceScan-covered-broken.lean" }, formal, "referenceCovered scanLimit scanLimit = scanLimit");
    try expectFail(gpa, io, &.{ "lean", "ReferenceScan-one-past-broken.lean" }, formal, "referencePartial (scanLimit + 1) scanLimit = true");
    try expectFailGoal(gpa, io, &.{ "lean", "ReferenceScan-short-broken.lean" }, formal, "min n scanLimit = n");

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

    try expectOk(gpa, io, &.{ "lake", "lean", "ModuleFile.lean" }, formal, "ModuleFile.lean");
    try expectFail(gpa, io, &.{ "lean", "ModuleFile-exact-broken.lean" }, formal, "accept 0 moduleByteLimit moduleByteLimit = true");
    try expectFail(gpa, io, &.{ "lean", "ModuleFile-past-broken.lean" }, formal, "accept moduleByteLimit 1 moduleByteLimit = false");
    try expectFail(gpa, io, &.{ "lean", "ModuleFile-land-broken.lean" }, formal, "accept (moduleByteLimit - moduleChunk) moduleChunk moduleByteLimit = true");
    try expectFail(gpa, io, &.{ "lean", "ModuleFile-pass-broken.lean" }, formal, "accept (moduleByteLimit - moduleChunk + 1) moduleChunk moduleByteLimit = false");
    try expectFailGoal(gpa, io, &.{ "lean", "ModuleFile-hash-broken.lean" }, formal, "h.update s cs.flatten = h.update s (c ++ cs.flatten)");
    try expectFailGoal(gpa, io, &.{ "lean", "ModuleFile-scan-broken.lean" }, formal, "c = []");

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

    try expectOk(gpa, io, &.{ "lake", "lean", "RollbackPreview.lean" }, formal, "RollbackPreview.lean");
    try expectFail(gpa, io, &.{ "lean", "RollbackPreview-exit-broken.lean" }, formal, "exitCode true true = 2");
    try expectFail(gpa, io, &.{ "lean", "RollbackPreview-write-broken.lean" }, formal, "previewWrites false = false");
    try expectFail(gpa, io, &.{ "lean", "RollbackPreview-name-broken.lean" }, formal, "namesRestore false = true");
    try expectFail(gpa, io, &.{ "lean", "RollbackPreview-lock-broken.lean" }, formal, "lockDisk true = Disk.untouched");
    try expectFail(gpa, io, &.{ "lean", "RollbackPreview-commit-lock-broken.lean" }, formal, "lockDisk false = Disk.written");
    try expectFail(gpa, io, &.{ "lean", "RollbackPreview-hold-broken.lean" }, formal, "recoveredLive Hold.liveMissing true");
    try expectFail(gpa, io, &.{ "lean", "RollbackPreview-other-broken.lean" }, formal, "recoveredOther Hold.otherMissing true");
    try expectFail(gpa, io, &.{ "lean", "RollbackPreview-outbox-broken.lean" }, formal, "previewStatus Outbox.pending = Outbox.acknowledged");
    try expectFail(gpa, io, &.{ "lean", "RollbackPreview-busy-broken.lean" }, formal, "lockRefusal true true = 2");
    try expectFailGoal(gpa, io, &.{ "lean", "RollbackPreview-chain-broken.lean" }, formal, "⊢ (if 1 < pairs then \"live\" else if pairs = 3 then \"live\" else \"hold\") = \"hold\"");
    try expectFail(gpa, io, &.{ "lean", "RollbackPreview-intent-broken.lean" }, formal, "chainIntent 2 Intent.unreadable false = 2");
    try expectFail(gpa, io, &.{ "lean", "RollbackPreview-clear-broken.lean" }, formal, "chainIntentWith 1 [Intent.directory, Intent.absent, Intent.absent] false false = 2");
    try expectFail(gpa, io, &.{ "lean", "RollbackPreview-intent-done-broken.lean" }, formal, "chainDone Intent.unreadable false = 0");
    try expectFail(gpa, io, &.{ "lean", "RollbackPreview-intent-hold-broken.lean" }, formal, "heldEntry Seat.hold = \"hold\"");
    try expectFail(gpa, io, &.{ "lean", "RollbackPreview-intent-exchange-broken.lean" }, formal, "exchangedEntry true = \"exchanged\"");
    try expectFail(gpa, io, &.{ "lean", "RollbackPreview-intent-disk-broken.lean" }, formal, "intentEntry true Seat.hold = \"exchanged\"");
    try expectFail(gpa, io, &.{ "lean", "RollbackPreview-intent-undo-broken.lean" }, formal, "chainUndo (chainIntent 2 Intent.unreadable false) = false");
    try expectFailGoal(gpa, io, &.{ "lean", "RollbackPreview-match-broken.lean" }, formal, "Intent.directory ∈ List.drop done intents");
    try expectFail(gpa, io, &.{ "lean", "RollbackPreview-intent-writes-broken.lean" }, formal, "chainIntentWrites true = false");
    try expectFail(gpa, io, &.{ "lean", "RollbackPreview-restored-broken.lean" }, formal, "restoredIntent Intent.directory false = 2");
    try expectFail(gpa, io, &.{ "lean", "RollbackPreview-refusal-broken.lean" }, formal, "previewRefusal true Intent.directory false = rollbackRefusal true Intent.directory");
    try expectFail(gpa, io, &.{ "lean", "RollbackPreview-stuck-broken.lean" }, formal, "previewStuck true true false = rollbackStuck true true");
    try expectOk(gpa, io, &.{ "lake", "lean", "UnlinkIntent.lean" }, formal, "UnlinkIntent.lean");
    try expectFailGoal(gpa, io, &.{ "lean", "UnlinkIntent-broken.lean" }, formal, "= unlinkErrno p n");
    try expectFailGoal(gpa, io, &.{ "lean", "UnlinkIntent-parent-broken.lean" }, formal, "case left");
    try expectFailGoal(gpa, io, &.{ "lean", "UnlinkIntent-missing-broken.lean" }, formal, "⊢ False");
    try expectFailGoal(gpa, io, &.{ "lean", "UnlinkIntent-rofs-broken.lean" }, formal, "p : Parent\n⊢ False");
    try expectOk(gpa, io, &.{ "lake", "lean", "ClosedParent.lean" }, formal, "ClosedParent.lean");
    try expectFailGoal(gpa, io, &.{ "lean", "ClosedParent-broken.lean" }, formal, "0 = rollbackErrno writable op");
    try expectFail(gpa, io, &.{ "lean", "ClosedParent-lock-broken.lean" }, formal, "lockLeft false true false = false");
    try expectFail(gpa, io, &.{ "lean", "ClosedParent-restore-broken.lean" }, formal, "previewRefusal true false false true false = Refusal.restore");

    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-rollback-good");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-rollback-write");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-rollback-accept");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-rollback-skip");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-rollback-commit");

    try expectOk(gpa, io, &.{
        "java",                         "-cp",     jar,                          "tlc2.TLC",
        "-workers",                     "1",       "-noGenerateSpecTE",          "-metadir",
        ".zig-cache/tlc-rollback-good", "-config", "formal/RollbackPreview.cfg", "formal/RollbackPreview.tla",
    }, root, "RollbackPreview.cfg");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-rollback-write", "formal/RollbackPreview-write.cfg", "formal/RollbackPreview.tla", "PreviewChangesNothing");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-rollback-accept", "formal/RollbackPreview-accept.cfg", "formal/RollbackPreview.tla", "PreviewMatchesRefusal");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-rollback-skip", "formal/RollbackPreview-skip.cfg", "formal/RollbackPreview.tla", "PreviewNamesRestore");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-rollback-commit", "formal/RollbackPreview-commit.cfg", "formal/RollbackPreview.tla", "CommitStillRollsBack");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-rollback-lock");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-rollback-hold");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-rollback-pending");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-rollback-lock", "formal/RollbackPreview-lock.cfg", "formal/RollbackPreview.tla", "PreviewKeepsLockFile");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-rollback-hold", "formal/RollbackPreview-hold.cfg", "formal/RollbackPreview.tla", "PreviewRecoversHold");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-rollback-pending", "formal/RollbackPreview-pending.cfg", "formal/RollbackPreview.tla", "PreviewAssumesDelivery");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-rollback-chain");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-rollback-chain-skip");
    try expectOk(gpa, io, &.{
        "java",                          "-cp",     jar,                        "tlc2.TLC",
        "-workers",                      "1",       "-noGenerateSpecTE",        "-metadir",
        ".zig-cache/tlc-rollback-chain", "-config", "formal/RollbackChain.cfg", "formal/RollbackChain.tla",
    }, root, "RollbackChain.cfg");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-rollback-chain-skip", "formal/RollbackChain-skip.cfg", "formal/RollbackChain.tla", "ChainPreviewRecoversLive");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-rollback-intent");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-rollback-intent-skip");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-rollback-intent-clear");
    try expectOk(gpa, io, &.{
        "java",                           "-cp",     jar,                         "tlc2.TLC",
        "-workers",                       "1",       "-noGenerateSpecTE",         "-metadir",
        ".zig-cache/tlc-rollback-intent", "-config", "formal/RollbackIntent.cfg", "formal/RollbackIntent.tla",
    }, root, "RollbackIntent.cfg");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-rollback-intent-skip", "formal/RollbackIntent-skip.cfg", "formal/RollbackIntent.tla", "ChainPreviewRefusesUnreadableIntent");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-rollback-intent-clear", "formal/RollbackIntent-clear.cfg", "formal/RollbackIntent.tla", "ChainPreviewRefusesUnclearableIntent");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-rollback-intent-done");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-rollback-intent-hold");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-rollback-intent-exchange");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-rollback-intent-undo");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-rollback-intent-done", "formal/RollbackIntent-done.cfg", "formal/RollbackIntent.tla", "ChainPreviewClearsUnreadableDoneIntent");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-rollback-intent-hold", "formal/RollbackIntent-hold.cfg", "formal/RollbackIntent.tla", "ChainPreviewReadsHold");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-rollback-intent-exchange", "formal/RollbackIntent-exchange.cfg", "formal/RollbackIntent.tla", "ChainPreviewReadsExchanged");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-rollback-intent-undo", "formal/RollbackIntent-undo.cfg", "formal/RollbackIntent.tla", "ChainPreviewRefusalNamesNoUndo");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-rollback-intent-match");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-rollback-intent-writes");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-rollback-intent-match", "formal/RollbackIntent-match.cfg", "formal/RollbackIntent.tla", "ChainPreviewMatchesRollback");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-rollback-intent-writes", "formal/RollbackIntent-writes.cfg", "formal/RollbackIntent.tla", "ChainPreviewIntentWritesNothing");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-restored-intent");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-restored-intent-broken");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-restored-intent-message");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-restored-intent-stuck");
    try expectOk(gpa, io, &.{
        "java",                           "-cp",     jar,                         "tlc2.TLC",
        "-workers",                       "1",       "-noGenerateSpecTE",         "-metadir",
        ".zig-cache/tlc-restored-intent", "-config", "formal/RestoredIntent.cfg", "formal/RestoredIntent.tla",
    }, root, "RestoredIntent.cfg");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-restored-intent-broken", "formal/RestoredIntent-broken.cfg", "formal/RestoredIntent.tla", "RestoredPreviewRefusesDirectoryIntent");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-restored-intent-message", "formal/RestoredIntent-message.cfg", "formal/RestoredIntent.tla", "OneRunPreviewMatchesRollback");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-restored-intent-stuck", "formal/RestoredIntent-stuck.cfg", "formal/RestoredIntent.tla", "OneRunPreviewMatchesRollback");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-unlink-intent");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-unlink-intent-broken");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-unlink-intent-parent");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-unlink-intent-rofs");
    try expectOk(gpa, io, &.{
        "java",                         "-cp",     jar,                       "tlc2.TLC",
        "-workers",                     "1",       "-noGenerateSpecTE",       "-metadir",
        ".zig-cache/tlc-unlink-intent", "-config", "formal/UnlinkIntent.cfg", "formal/UnlinkIntent.tla",
    }, root, "UnlinkIntent.cfg");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-unlink-intent-broken", "formal/UnlinkIntent-broken.cfg", "formal/UnlinkIntent.tla", "PreviewUnlinkMatchesUnlinkat");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-unlink-intent-parent", "formal/UnlinkIntent-parent.cfg", "formal/UnlinkIntent.tla", "MissingParentStaysSuccess");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-unlink-intent-rofs", "formal/UnlinkIntent-rofs-broken.cfg", "formal/UnlinkIntent.tla", "ReadOnlyMissingIntentIsErofs");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-unlink-intent-type");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-unlink-intent-type", "formal/UnlinkIntent-type-broken.cfg", "formal/UnlinkIntent.tla", "TypeOK");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-closed-parent");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-closed-parent-broken");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-closed-parent-refuses");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-closed-parent-lock");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-closed-parent-restore");
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tlc-closed-parent-type");
    try expectOk(gpa, io, &.{
        "java",                         "-cp",     jar,                       "tlc2.TLC",
        "-workers",                     "1",       "-noGenerateSpecTE",       "-metadir",
        ".zig-cache/tlc-closed-parent", "-config", "formal/ClosedParent.cfg", "formal/ClosedParent.tla",
    }, root, "ClosedParent.cfg");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-closed-parent-broken", "formal/ClosedParent-broken.cfg", "formal/ClosedParent.tla", "PreviewMatchesRollback");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-closed-parent-refuses", "formal/ClosedParent-refuses-broken.cfg", "formal/ClosedParent.tla", "ClosedParentRefuses");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-closed-parent-lock", "formal/ClosedParent-lock-broken.cfg", "formal/ClosedParent.tla", "MissingLockStaysMissing");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-closed-parent-restore", "formal/ClosedParent-restore-broken.cfg", "formal/ClosedParent.tla", "RestoreRefusalMatches");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-closed-parent-type", "formal/ClosedParent-type-broken.cfg", "formal/ClosedParent.tla", "TypeOK");

    try expectOk(gpa, io, &.{ "lake", "lean", "Unpublished.lean" }, formal, "Unpublished.lean");
    try expectFail(gpa, io, &.{ "lean", "Unpublished-broken-listed.lean" }, formal, "((listed sample).all fun g => unpublished g.state) = true");
    try expectFail(gpa, io, &.{ "lean", "Unpublished-broken-path.lean" }, formal, "unpublishedPath workCwd");
    try expectFail(gpa, io, &.{ "lean", "Unpublished-broken-ctime.lean" }, formal, "stateRecord");
    try expectFail(gpa, io, &.{ "lean", "Unpublished-broken-atime.lean" }, formal, "stateRecord");
    try expectFail(gpa, io, &.{ "lean", "Unpublished-broken-prefix.lean" }, formal, "listShowsNewOptions");
    try expectFail(gpa, io, &.{ "lean", "Unpublished-broken-option-prefix.lean" }, formal, "ListTok.helpPrefix");
    try expectFail(gpa, io, &.{ "lean", "Unpublished-broken-root.lean" }, formal, "unpublishedJournalDir");
    try expectFail(gpa, io, &.{ "lean", "Unpublished-broken-plain.lean" }, formal, "plainListJournalDir");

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

fn expectFailGoal(gpa: std.mem.Allocator, io: Io, argv: []const []const u8, cwd: []const u8, needle: []const u8) !void {
    const res = try run(gpa, io, argv, cwd);
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    const text = try std.mem.concat(gpa, u8, &.{ res.stdout, res.stderr });
    defer gpa.free(text);
    if (res.term.success()) {
        std.debug.print("{s} was accepted\n", .{needle});
        return error.CheckFailed;
    }
    const unsolved = std.mem.indexOf(u8, text, "unsolved goals") != null or std.mem.indexOf(u8, text, "Tactic `rewrite` failed") != null or std.mem.indexOf(u8, text, "Type mismatch") != null;
    if (std.mem.indexOf(u8, text, needle) == null or !unsolved) {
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
