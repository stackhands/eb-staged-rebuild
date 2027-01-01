//! Seed inputs for the fuzz tests.
//! 9 seeds are byte literals and strings in this file.
//! 7 of them contain binary bytes. `empty.bin` and `module-masked.bin` are
//! here because their names end in `.bin`.
//! The other 23 seeds are plain text and are read from `zig/fuzz_corpus/`.
//! `std.testing.Smith.slice` reads a little-endian `u32` length before the
//! bytes, so each seed is framed with that length.
const std = @import("std");
const Io = std.Io;

/// One named seed input.
pub const Seed = struct {
    /// The name of the corpus file the bytes came from.
    name: []const u8,
    /// The unframed bytes.
    bytes: []const u8,
};

/// The seeds written in this file, in bytewise name order.
pub const inline_seeds = [_]Seed{
    .{
        .name = "elf-plain.bin",
        .bytes = &[_]u8{
            0x7f, 0x45, 0x4c, 0x46, 0x02, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x03, 0x00, 0x3e, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x40, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x40, 0x00, 0x38, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x01, 0x00, 0x00, 0x00, 0x05, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x40, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x40, 0x00, 0x00, 0x00, 0x00, 0x00,
            0xe1, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xe1, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x10, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x06, 0x00, 0x00, 0x00,
            0xb0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xb0, 0x00, 0x40, 0x00, 0x00, 0x00, 0x00, 0x00,
            0xb0, 0x00, 0x40, 0x00, 0x00, 0x00, 0x00, 0x00, 0x30, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x30, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x05, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xe0, 0x00, 0x40, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x0a, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00,
        },
    },
    .{
        .name = "elf-soname.bin",
        .bytes = &[_]u8{
            0x7f, 0x45, 0x4c, 0x46, 0x02, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x03, 0x00, 0x3e, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x40, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x40, 0x00, 0x38, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x01, 0x00, 0x00, 0x00, 0x05, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x40, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x40, 0x00, 0x00, 0x00, 0x00, 0x00,
            0xfe, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xfe, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x10, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x06, 0x00, 0x00, 0x00,
            0xb0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xb0, 0x00, 0x40, 0x00, 0x00, 0x00, 0x00, 0x00,
            0xb0, 0x00, 0x40, 0x00, 0x00, 0x00, 0x00, 0x00, 0x40, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x40, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x05, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xf0, 0x00, 0x40, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x0a, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x0e, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x0e, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x6c, 0x69, 0x62, 0x64, 0x65, 0x6d, 0x6f, 0x2e, 0x73, 0x6f, 0x2e, 0x31, 0x00,
        },
    },
    .{
        .name = "elf-truncated.bin",
        .bytes = &[_]u8{
            0x7f, 0x45, 0x4c, 0x46, 0x02, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x03, 0x00, 0x3e, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x40, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x40, 0x00, 0x38, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x01, 0x00, 0x00, 0x00, 0x05, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x40, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        },
    },
    .{ .name = "empty.bin", .bytes = "" },
    .{ .name = "module-joined.bin", .bytes = "\x00\x01AB\x01\x00" },
    .{ .name = "module-marker.lua", .bytes = "local root = \"/s/demo/1\"\n# \x00KEEP\x00\n" },
    .{ .name = "module-masked.bin", .bytes = "ABBA" },
    .{ .name = "path-nul.bin", .bytes = "d\x00/b" },
    .{ .name = "text-mixed.bin", .bytes = "\x00\xff\x80'\"\\\n\xc3\xa9\x7f" },
};

/// The seeds read from the plain-text files in `zig/fuzz_corpus/`, in bytewise name order.
pub const file_seeds = [_]Seed{
    .{ .name = "config-relative.json", .bytes = @embedFile("fuzz_corpus/config-relative.json") },
    .{ .name = "config.json", .bytes = @embedFile("fuzz_corpus/config.json") },
    .{ .name = "journal-ledger.json", .bytes = @embedFile("fuzz_corpus/journal-ledger.json") },
    .{ .name = "journal-old.json", .bytes = @embedFile("fuzz_corpus/journal-old.json") },
    .{ .name = "journal.json", .bytes = @embedFile("fuzz_corpus/journal.json") },
    .{ .name = "json-object.json", .bytes = @embedFile("fuzz_corpus/json-object.json") },
    .{ .name = "module-brace.tcl", .bytes = @embedFile("fuzz_corpus/module-brace.tcl") },
    .{ .name = "module-escape.lua", .bytes = @embedFile("fuzz_corpus/module-escape.lua") },
    .{ .name = "module-lua.lua", .bytes = @embedFile("fuzz_corpus/module-lua.lua") },
    .{ .name = "module-tcl.tcl", .bytes = @embedFile("fuzz_corpus/module-tcl.tcl") },
    .{ .name = "mountinfo.txt", .bytes = @embedFile("fuzz_corpus/mountinfo.txt") },
    .{ .name = "path-abs.txt", .bytes = @embedFile("fuzz_corpus/path-abs.txt") },
    .{ .name = "path-back.txt", .bytes = @embedFile("fuzz_corpus/path-back.txt") },
    .{ .name = "path-dir.txt", .bytes = @embedFile("fuzz_corpus/path-dir.txt") },
    .{ .name = "path-escape.txt", .bytes = @embedFile("fuzz_corpus/path-escape.txt") },
    .{ .name = "path-link.txt", .bytes = @embedFile("fuzz_corpus/path-link.txt") },
    .{ .name = "path-out.txt", .bytes = @embedFile("fuzz_corpus/path-out.txt") },
    .{ .name = "path-rel.txt", .bytes = @embedFile("fuzz_corpus/path-rel.txt") },
    .{ .name = "path-self.txt", .bytes = @embedFile("fuzz_corpus/path-self.txt") },
    .{ .name = "proc-boot.txt", .bytes = @embedFile("fuzz_corpus/proc-boot.txt") },
    .{ .name = "proc-maps.txt", .bytes = @embedFile("fuzz_corpus/proc-maps.txt") },
    .{ .name = "proc-stat.txt", .bytes = @embedFile("fuzz_corpus/proc-stat.txt") },
    .{ .name = "proc-status.txt", .bytes = @embedFile("fuzz_corpus/proc-status.txt") },
};

/// Every seed, the inline seeds first.
pub const seeds = inline_seeds ++ file_seeds;

/// The bytes of the seed `name`.
/// An unknown name is a compile error.
pub fn raw(comptime name: []const u8) []const u8 {
    return comptime found: {
        @setEvalBranchQuota(100_000);
        for (seeds) |s| {
            if (std.mem.eql(u8, s.name, name)) break :found s.bytes;
        }
        @compileError("no fuzz seed named " ++ name);
    };
}

/// One corpus entry: each part of `parts` framed as one `Smith.slice`.
pub fn entry(comptime parts: []const []const u8) []const u8 {
    const framed = comptime framed: {
        var total: usize = 0;
        for (parts) |p| total += 4 + p.len;
        var out: [total]u8 = undefined;
        var at: usize = 0;
        for (parts) |p| {
            std.mem.writeInt(u32, out[at..][0..4], @intCast(p.len), .little);
            @memcpy(out[at + 4 ..][0..p.len], p);
            at += 4 + p.len;
        }
        break :framed out;
    };
    return &framed;
}

/// One corpus entry holding the seed `name`.
pub fn seed(comptime name: []const u8) []const u8 {
    return entry(&.{raw(name)});
}

/// Check that the corpus entry `framed` is exactly one `Smith.slice` frame
/// for each size in `limits`, and that each slice fits a buffer of that size.
/// `Smith.slice` reads a slice longer than its buffer as empty.
pub fn checkFrames(framed: []const u8, limits: []const usize) !void {
    var at: usize = 0;
    for (limits) |limit| {
        if (framed.len - at < 4) return error.NoFrame;
        const len: usize = std.mem.readInt(u32, framed[at..][0..4], .little);
        if (len > framed.len - at - 4) return error.BadFrame;
        if (len > limit) return error.SliceTooLong;
        at += 4 + len;
    }
    if (at != framed.len) return error.UnreadSeedBytes;
}

/// The bytes that `Smith.slice` hands from the one-slice entry `framed` to `buf`.
pub fn payload(framed: []const u8, buf: []u8) ![]const u8 {
    try checkFrames(framed, &.{buf.len});
    var smith: std.testing.Smith = .{ .in = framed };
    return buf[0..smith.slice(buf)];
}

/// Run `testOne` on each entry of `entries` after `checkFrames`, and fail
/// when `testOne` leaves bytes unread.
pub fn replay(entries: []const []const u8, limits: []const usize, comptime testOne: fn (void, *std.testing.Smith) anyerror!void) !void {
    for (entries) |framed| {
        try checkFrames(framed, limits);
        var smith: std.testing.Smith = .{ .in = framed };
        try testOne({}, &smith);
        if (smith.in.?.len != 0) return error.UnreadSeedBytes;
    }
}

/// Why `checkFile` refuses a corpus file.
pub const FileError = error{ BinaryName, BinaryContent };

/// Whether `name` ends in `.bin` or `.gz`, in any letter case.
pub fn binaryName(name: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(name, ".bin") or std.ascii.endsWithIgnoreCase(name, ".gz");
}

/// Whether `bytes` is plain text: valid UTF-8 with no control character
/// other than tab, line feed and carriage return.
pub fn plainText(bytes: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(bytes)) return false;
    var i: usize = 0;
    while (i < bytes.len) {
        const c = bytes[i];
        if (c < 0x20 and c != '\t' and c != '\n' and c != '\r') return false;
        if (c == 0x7f) return false;
        // U+0080 to U+009F are the C1 control characters.
        if (c == 0xc2 and bytes[i + 1] < 0xa0) return false;
        i += 1;
    }
    return true;
}

/// Refuse a corpus file with a binary name or binary content.
pub fn checkFile(name: []const u8, bytes: []const u8) FileError!void {
    if (binaryName(name)) return error.BinaryName;
    if (!plainText(bytes)) return error.BinaryContent;
}

/// The most bytes one corpus file may have.
pub const max_file = 64 * 1024;

/// Check every entry of the corpus directory at `path` and return how many
/// files it holds.
/// `path` must name a directory and not a symlink. Each entry must be a
/// regular file of at most `max_file` bytes that `checkFile` accepts.
/// `report` prints the name of the refused entry.
pub fn checkDir(gpa: std.mem.Allocator, io: Io, path: []const u8, report: bool) !usize {
    const top = try Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false });
    if (top.kind != .directory) {
        if (report) std.debug.print("fuzz corpus: {s}: NotDirectory\n", .{path});
        return error.NotDirectory;
    }
    const dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var count: usize = 0;
    while (try it.next(io)) |e| {
        checkEntry(gpa, io, dir, e) catch |err| {
            if (report) std.debug.print("fuzz corpus: {s}/{s}: {s}\n", .{ path, e.name, @errorName(err) });
            return err;
        };
        count += 1;
    }
    return count;
}

fn checkEntry(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, e: Io.Dir.Entry) !void {
    const kind = if (e.kind == .unknown) (try dir.statFile(io, e.name, .{ .follow_symlinks = false })).kind else e.kind;
    if (kind != .file) return error.NotRegularFile;
    const bytes = try dir.readFileAlloc(io, e.name, gpa, .limited(max_file + 1));
    defer gpa.free(bytes);
    try checkFile(e.name, bytes);
}
