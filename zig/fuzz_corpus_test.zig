//! Tests for the fuzz seeds in `zig/fuzz_corpus.zig` and for the check that
//! keeps binary files out of `zig/fuzz_corpus/`.
const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const Smith = testing.Smith;
const corpus = @import("fuzz_corpus.zig");
const Scratch = @import("fuzz_scratch.zig").Scratch;

/// SHA-256 of the 32 seeds in name order, each framed as one `Smith.slice`.
const seed_digest = "7dc6534d5a4ff62555a4fd5b42b598b973bf7cb72c11fae4dacee9a955ab1b98";

fn byName(_: void, a: corpus.Seed, b: corpus.Seed) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

test "the fuzz seeds keep their bytes" {
    try testing.expectEqual(@as(usize, 9), corpus.inline_seeds.len);
    try testing.expectEqual(@as(usize, 23), corpus.file_seeds.len);
    inline for (corpus.seeds) |s| try testing.expectEqualSlices(u8, s.bytes, corpus.raw(s.name));
    for ([_][]const corpus.Seed{ &corpus.inline_seeds, &corpus.file_seeds }) |group| {
        for (group[0 .. group.len - 1], group[1..]) |before, s| try testing.expect(byName({}, before, s));
    }
    var sorted = corpus.seeds;
    std.mem.sort(corpus.Seed, &sorted, {}, byName);
    try testing.expectEqual(@as(usize, 32), sorted.len);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    for (sorted, 0..) |s, i| {
        if (i > 0) try testing.expect(!std.mem.eql(u8, sorted[i - 1].name, s.name));
        var len: [4]u8 = undefined;
        std.mem.writeInt(u32, &len, @intCast(s.bytes.len), .little);
        hasher.update(&len);
        hasher.update(s.bytes);
    }
    const got = std.fmt.bytesToHex(hasher.finalResult(), .lower);
    try testing.expectEqualStrings(seed_digest, &got);
}

test "seed frames inline and file seeds alike" {
    try testing.expectEqualSlices(u8, "\x04\x00\x00\x00d\x00/b", corpus.seed("path-nul.bin"));
    try testing.expectEqualSlices(u8, "\x03\x00\x00\x00d/b", corpus.seed("path-rel.txt"));
    try testing.expectEqualSlices(u8, "\x00\x00\x00\x00", corpus.seed("empty.bin"));
}

fn readOne(_: void, smith: *Smith) anyerror!void {
    var buf: [4]u8 = undefined;
    _ = smith.slice(&buf);
}

fn readNothing(_: void, _: *Smith) anyerror!void {}

test "replay refuses a bad frame, an oversized slice and unread bytes" {
    const four = corpus.entry(&.{"abcd"});
    var buf: [4]u8 = undefined;
    try testing.expectEqualStrings("abcd", try corpus.payload(four, &buf));
    try corpus.replay(&.{four}, &.{4}, readOne);
    try testing.expectError(error.NoFrame, corpus.checkFrames("\x01\x00", &.{4}));
    try testing.expectError(error.BadFrame, corpus.checkFrames(four[0..7], &.{4}));
    try testing.expectError(error.SliceTooLong, corpus.replay(&.{corpus.entry(&.{"abcde"})}, &.{4}, readOne));
    try testing.expectError(error.UnreadSeedBytes, corpus.checkFrames(corpus.entry(&.{ "ab", "c" }), &.{4}));
    try testing.expectError(error.UnreadSeedBytes, corpus.replay(&.{four}, &.{4}, readNothing));
}

test "every file seed is plain text" {
    for (corpus.file_seeds) |s| try corpus.checkFile(s.name, s.bytes);
}

test "checkFile refuses binary names and binary content" {
    try corpus.checkFile("a.txt", "plain\ttext\r\ncaf\xc3\xa9");
    try corpus.checkFile("a.txt", "");
    try testing.expectError(error.BinaryName, corpus.checkFile("a.bin", "plain"));
    try testing.expectError(error.BinaryName, corpus.checkFile("a.Bin", "plain"));
    try testing.expectError(error.BinaryName, corpus.checkFile("a.GZ", "plain"));
    try testing.expect(!corpus.binaryName("a.binary"));
    try testing.expect(!corpus.binaryName("notes.gz.txt"));
    try testing.expectError(error.BinaryContent, corpus.checkFile("a.txt", "a\x00b"));
    try testing.expectError(error.BinaryContent, corpus.checkFile("a.txt", "\xff"));
    try testing.expectError(error.BinaryContent, corpus.checkFile("a.txt", "\x7f"));
    try testing.expectError(error.BinaryContent, corpus.checkFile("a.txt", "\xc2\x85"));
}

test "checkDir refuses a binary file, a directory and a symlink" {
    const gpa = testing.allocator;
    const io = testing.io;
    const s = try Scratch.init(gpa, "corpus");
    defer s.deinit();
    const path = (try s.join(gpa, "runs/r1")).?;
    defer gpa.free(path);
    const dir = try Io.Dir.cwd().openDir(io, path, .{});
    defer dir.close(io);

    try dir.deleteFile(io, "journal.json");
    try dir.writeFile(io, .{ .sub_path = "a.txt", .data = "plain" });
    try testing.expectEqual(@as(usize, 1), try corpus.checkDir(gpa, io, path, false));

    try dir.writeFile(io, .{ .sub_path = "b.txt", .data = corpus.raw("elf-soname.bin") });
    try testing.expectError(error.BinaryContent, corpus.checkDir(gpa, io, path, false));
    try dir.deleteFile(io, "b.txt");

    try dir.writeFile(io, .{ .sub_path = "c.bin", .data = "plain" });
    try testing.expectError(error.BinaryName, corpus.checkDir(gpa, io, path, false));
    try dir.deleteFile(io, "c.bin");

    try dir.writeFile(io, .{ .sub_path = "notes.GZ", .data = "plain" });
    try testing.expectError(error.BinaryName, corpus.checkDir(gpa, io, path, false));
    try dir.deleteFile(io, "notes.GZ");

    const big = try gpa.alloc(u8, corpus.max_file + 1);
    defer gpa.free(big);
    @memset(big, 'a');
    try dir.writeFile(io, .{ .sub_path = "big.txt", .data = big[0..corpus.max_file] });
    try testing.expectEqual(@as(usize, 2), try corpus.checkDir(gpa, io, path, false));
    try dir.writeFile(io, .{ .sub_path = "big.txt", .data = big });
    try testing.expectError(error.StreamTooLong, corpus.checkDir(gpa, io, path, false));
    try dir.deleteFile(io, "big.txt");

    try dir.createDirPath(io, "d");
    try testing.expectError(error.NotRegularFile, corpus.checkDir(gpa, io, path, false));
    try dir.deleteDir(io, "d");

    try dir.symLink(io, "a.txt", "link.txt", .{});
    try testing.expectError(error.NotRegularFile, corpus.checkDir(gpa, io, path, false));
    try dir.deleteFile(io, "link.txt");

    const file_path = (try s.join(gpa, "runs/r1/a.txt")).?;
    defer gpa.free(file_path);
    try testing.expectError(error.NotDirectory, corpus.checkDir(gpa, io, file_path, false));

    try testing.expectEqual(@as(usize, 1), try corpus.checkDir(gpa, io, path, false));
}

fn plainTextReference(bytes: []const u8) bool {
    const view = std.unicode.Utf8View.init(bytes) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        switch (cp) {
            '\t', '\n', '\r' => {},
            0...0x08, 0x0b, 0x0c, 0x0e...0x1f, 0x7f...0x9f => return false,
            else => {},
        }
    }
    return true;
}

fn fuzzCheckFile(_: void, smith: *Smith) anyerror!void {
    var name_buf: [32]u8 = undefined;
    var body_buf: [256]u8 = undefined;
    const name = name_buf[0..smith.slice(&name_buf)];
    const body = body_buf[0..smith.slice(&body_buf)];

    var lower: [32]u8 = undefined;
    const folded = std.ascii.lowerString(&lower, name);
    const named = std.mem.endsWith(u8, folded, ".bin") or std.mem.endsWith(u8, folded, ".gz");
    const text = plainTextReference(body);
    try testing.expectEqual(text, corpus.plainText(body));
    try testing.expectEqual(named, corpus.binaryName(name));
    if (named) {
        try testing.expectError(error.BinaryName, corpus.checkFile(name, body));
    } else if (!text) {
        try testing.expectError(error.BinaryContent, corpus.checkFile(name, body));
    } else {
        try corpus.checkFile(name, body);
    }
}

const check_seeds = [_][]const u8{
    corpus.entry(&.{ "a.json", corpus.raw("journal.json") }),
    corpus.entry(&.{ "a.txt", corpus.raw("proc-status.txt") }),
    corpus.entry(&.{ "a.bin", corpus.raw("module-masked.bin") }),
    corpus.entry(&.{ "a.GZ", corpus.raw("empty.bin") }),
    corpus.entry(&.{ "a.txt", corpus.raw("elf-soname.bin") }),
    corpus.entry(&.{ "a.lua", corpus.raw("module-marker.lua") }),
    corpus.entry(&.{ "a.txt", corpus.raw("text-mixed.bin") }),
    corpus.entry(&.{ "a.txt", "caf\xc3\xa9" }),
    corpus.entry(&.{ "a.txt", "a\xc2\x85" }),
    corpus.entry(&.{ ".bin", "x" }),
};

test "fuzz checkFile accepts only plain text under a plain name" {
    try testing.fuzz({}, fuzzCheckFile, .{ .corpus = &check_seeds });
}

test "every checkFile seed reaches checkFile whole" {
    try corpus.replay(&check_seeds, &.{ 32, 256 }, fuzzCheckFile);
}
