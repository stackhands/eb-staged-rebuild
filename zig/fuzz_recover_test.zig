//! Fuzz test for the recovery of an interrupted fallback swap in zig/swap.zig.
//! Each input byte lays out the live, staged and hold names in a scratch
//! directory. Both previews must give the error and the message of the real
//! recovery, and a refused rename of a plain pair must stop for intervention.
const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const Smith = testing.Smith;
const common = @import("zig_common");
const corpus = @import("fuzz_corpus.zig");
const scratch = @import("fuzz_scratch.zig");
const swap = @import("swap.zig");

const sys = common.sys;
const fsx = common.fsx;
const Allocator = std.mem.Allocator;

const max_cases = 4;

// Bits 0-1, 2-3 and 4-5 are the live, staged and hold entries: 0 missing,
// 1 directory, 2 symbolic link, 3 file. Bit 6 closes the parent and bit 7
// refuses the second rename instead of the first.
const seeds = [_][]const u8{
    corpus.entry(&.{""}),
    // Plain pairs in a closed parent: aside, swapped, then an open aside and an open swapped.
    corpus.entry(&.{"\x54\x51\x14\x11"}),
    // The same plain pairs with the second rename refused.
    corpus.entry(&.{"\xd4\xd1\x94\x91"}),
    // A link at the hold, a link at the live name, a file at the hold, a file at the live name.
    corpus.entry(&.{"\x64\x52\x34\x57"}),
    // No hold, all three names taken, both names missing, and a link beside a missing name.
    corpus.entry(&.{"\x45\x55\x50\xe1"}),
};

const Entry = enum { missing, dir, link, file };
const entries = [_]Entry{ .missing, .dir, .link, .file };

const Case = struct { live: Entry, other: Entry, hold: Entry, closed: bool, second: bool };

fn caseOf(x: u8) Case {
    return .{
        .live = entries[x & 3],
        .other = entries[(x >> 2) & 3],
        .hold = entries[(x >> 4) & 3],
        .closed = x & 64 != 0,
        .second = x & 128 != 0,
    };
}

fn isEntry(e: Entry) bool {
    return e == .dir or e == .link;
}

fn isPlain(c: Case) bool {
    return c.hold == .dir and (c.live == .dir or c.live == .missing) and (c.other == .dir or c.other == .missing);
}

/// The renames a recovery of `c` makes, or null when it cannot tell the names apart.
fn renames(c: Case) ?usize {
    if (c.hold == .missing) return 0;
    if (!isEntry(c.hold)) return null;
    if (c.live == .missing and isEntry(c.other)) return 1;
    if (isEntry(c.live) and c.other == .missing) return 2;
    return null;
}

fn oracle(c: Case, refused: bool) ?swap.Error {
    const n = renames(c) orelse return error.NeedsIntervention;
    if (n == 0 or !refused) return null;
    return if (isPlain(c)) error.NeedsIntervention else error.Failed;
}

const Names = struct { live: []const u8, other: []const u8, hold: []const u8 };
const Laid = struct { fd: sys.fd_t, names: Names };

fn make(fd: sys.fd_t, name: [:0]const u8, e: Entry) !void {
    switch (e) {
        .missing => {},
        .dir => _ = try sys.call(linux.mkdirat, .{ fd, name.ptr, @as(linux.mode_t, 0o700) }),
        .link => try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.symlinkat("d", fd, name.ptr))),
        .file => sys.close(try sys.openat(fd, name, .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o600)),
    }
}

fn inode(fd: sys.fd_t, name: []const u8) u64 {
    const st = fsx.statAt(fd, name, false) catch return 0;
    return st.ino;
}

fn inodes(fd: sys.fd_t, n: Names) [3]u64 {
    return .{ inode(fd, n.live), inode(fd, n.other), inode(fd, n.hold) };
}

fn outcome(got: swap.Error!void) ?swap.Error {
    got catch |err| return err;
    return null;
}

fn previewOutcome(got: swap.Error!swap.PreviewPair) ?swap.Error {
    _ = got catch |err| return err;
    return null;
}

var calls: usize = 0;
var failing_call: usize = 0;

fn failingRename(from: []const u8, to: []const u8) sys.Error!void {
    calls += 1;
    if (calls == failing_call) return error.NoSpace;
    return sys.renameat(fsx.cwd, from, fsx.cwd, to);
}

fn lay(a: Allocator, s: scratch.Scratch, tag: []const u8, c: Case) !Laid {
    const dir = try s.under(a, tag);
    try common.atomic.makedirs(dir);
    const fd = try fsx.openDir(fsx.cwd, dir, false);
    errdefer sys.close(fd);
    const hold = ".1.r1" ++ swap.fallback_hold_suffix;
    try make(fd, "1", c.live);
    try make(fd, ".1.r1", c.other);
    try make(fd, hold, c.hold);
    return .{ .fd = fd, .names = .{
        .live = try a.print("{s}/1", .{dir}),
        .other = try a.print("{s}/.1.r1", .{dir}),
        .hold = try a.print("{s}/{s}", .{ dir, hold }),
    } };
}

fn checkCase(a: Allocator, s: scratch.Scratch, c: Case, k: usize) !void {
    defer {
        swap.ops.* = .{};
        swap.clearLandedStop();
    }
    swap.clearLandedStop();
    const closed = c.closed and linux.geteuid() != 0;
    const want = oracle(c, closed);
    const n = renames(c) orelse 0;

    const one = try lay(a, s, try a.print("p{d}", .{k}), c);
    defer sys.close(one.fd);
    defer sys.fchmod(one.fd, 0o700) catch {};
    const before = inodes(one.fd, one.names);
    if (closed) try sys.fchmod(one.fd, 0o500);

    var preview_why: swap.Why = .{};
    var chain_why: swap.Why = .{};
    var real_why: swap.Why = .{};
    var disk: swap.PreviewDisk = .{ .a = a };
    try testing.expectEqual(want, previewOutcome(swap.previewRecover(a, one.names.live, one.names.other, &preview_why)));
    try testing.expectEqual(want, outcome(disk.recover(one.names.live, one.names.other, &chain_why)));
    try testing.expectEqual(before, inodes(one.fd, one.names));
    try testing.expect(!swap.landedStop());
    try testing.expectEqual(want, outcome(swap.recoverEntries(a, one.names.live, one.names.other, &real_why)));
    try testing.expectEqualStrings(real_why.msg, preview_why.msg);
    try testing.expectEqualStrings(real_why.msg, chain_why.msg);
    try testing.expectEqual(isPlain(c) and n != 0 and closed, swap.landedStop());
    const after: [3]u64 = if (want != null or n == 0) before else if (n == 1) .{ before[2], before[1], 0 } else .{ before[2], before[0], 0 };
    try testing.expectEqual(after, inodes(one.fd, one.names));

    if (n == 0) return;
    swap.clearLandedStop();
    const two = try lay(a, s, try a.print("q{d}", .{k}), c);
    defer sys.close(two.fd);
    const start = inodes(two.fd, two.names);
    calls = 0;
    failing_call = if (c.second) 2 else 1;
    swap.ops.rename = failingRename;
    var injected_why: swap.Why = .{};
    const injected = outcome(swap.recoverEntries(a, two.names.live, two.names.other, &injected_why));
    swap.ops.* = .{};
    const moved = failing_call == 2 and n == 2;
    const expected: ?swap.Error = if (failing_call > n) null else if (moved) error.NeedsIntervention else oracle(c, true);
    try testing.expectEqual(expected, injected);
    try testing.expectEqual(isPlain(c) and expected != null, swap.landedStop());
    const left: [3]u64 = if (expected == null) .{ start[2], start[1], 0 } else if (moved) .{ 0, start[0], start[2] } else start;
    try testing.expectEqual(left, inodes(two.fd, two.names));
}

fn fuzzRecover(_: void, smith: *Smith) anyerror!void {
    var buf: [max_cases]u8 = undefined;
    const raw = buf[0..smith.slice(&buf)];
    if (raw.len == 0) return;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const s = try scratch.Scratch.init(testing.allocator, "recover");
    defer s.deinit();
    for (raw, 0..) |x, k| try checkCase(a, s, caseOf(x), k);
}

test "fuzz recovery previews give the error of the real recovery" {
    try testing.fuzz({}, fuzzRecover, .{ .corpus = &seeds });
}

test "the seed bytes decode to the recoveries they name" {
    try testing.expectEqual(@as(?swap.Error, error.NeedsIntervention), oracle(caseOf(0x54), true));
    try testing.expectEqual(@as(?usize, 2), renames(caseOf(0x51)));
    try testing.expectEqual(@as(?swap.Error, null), oracle(caseOf(0x14), false));
    try testing.expect(caseOf(0xd1).second);
    try testing.expectEqual(@as(?swap.Error, error.Failed), oracle(caseOf(0x64), true));
    try testing.expectEqual(@as(?swap.Error, error.Failed), oracle(caseOf(0x52), true));
    try testing.expectEqual(@as(?swap.Error, error.NeedsIntervention), oracle(caseOf(0x34), false));
    try testing.expectEqual(@as(?usize, 0), renames(caseOf(0x45)));
}
