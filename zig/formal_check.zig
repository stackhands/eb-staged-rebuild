const std = @import("std");

const Io = std.Io;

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

    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-reference-exact", "formal/ReferenceScan-exact-broken.cfg", "ExactLimitFullyCovered");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-reference-partial", "formal/ReferenceScan-partial-broken.cfg", "OnePastIsPartial");
    try expectTlcFail(gpa, io, jar, root, ".zig-cache/tlc-reference-short", "formal/ReferenceScan-short-broken.cfg", "ShorterIsWhole");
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

fn expectTlcFail(gpa: std.mem.Allocator, io: Io, jar: []const u8, cwd: []const u8, metadir: []const u8, cfg: []const u8, invariant: []const u8) !void {
    const res = try run(gpa, io, &.{
        "java",     "-cp",     jar,                 "tlc2.TLC",
        "-workers", "1",       "-noGenerateSpecTE", "-metadir",
        metadir,    "-config", cfg,                 "formal/ReferenceScan.tla",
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
