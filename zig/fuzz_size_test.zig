//! Fuzz test for the size accounting of `list --size` in zig/listsize.zig.
//! Each input byte string decodes to directory entries, and the ledger
//! must equal the sum of the counted entries whose inode is new.
const std = @import("std");
const testing = std.testing;
const Smith = testing.Smith;
const corpus = @import("fuzz_corpus.zig");
const listsize = @import("listsize.zig");

const max_input = 1024;

const seeds = [_][]const u8{
    corpus.seed("empty.bin"),
    corpus.seed("text-mixed.bin"),
    corpus.entry(&.{"\x00\x01\x0a\x05\x00\x00\x01\x0a\x05\x00\x01\x01\x0b\x28\x00"}),
    // A mount-root regular file (flag bit 3) beside a counted file. The mount root adds nothing.
    corpus.entry(&.{"\x08\x00\x01\x09\x00\x00\x00\x02\x04\x00"}),
    // Two regular files of 127 << 56 bytes. The second sum fits in u64 and passes bytes_limit.
    corpus.entry(&.{"\x80\x00\x01\x7f\x00\x80\x00\x02\x7f\x00"}),
    // 1 << 56, then 255 << 56. The second sum is 2^64, so a wrapping add panics in ReleaseSafe.
    corpus.entry(&.{"\x80\x00\x01\x01\x00\x80\x00\x02\xff\x00"}),
};

fn decode(raw: []const u8, out: *std.ArrayList(listsize.Entry), a: std.mem.Allocator) !void {
    var at: usize = 0;
    while (at + 5 <= raw.len) : (at += 5) {
        const flags = raw[at];
        const kind: listsize.Kind = switch (flags & 3) {
            0 => .reg,
            1 => .dir,
            2 => .link,
            else => .other,
        };
        try out.append(a, .{
            .kind = kind,
            .dev = raw[at + 1] & 1,
            .ino = raw[at + 2] & 15,
            .size = if (flags & 0x80 != 0) @as(u64, raw[at + 3]) << 56 else raw[at + 3],
            .same_mount = flags & 4 == 0,
            .mount_root = flags & 8 != 0,
        });
    }
}

fn oracle(entries: []const listsize.Entry) ?u64 {
    var total: u64 = 0;
    for (entries, 0..) |e, i| {
        if (e.kind != .reg or !e.same_mount or e.mount_root) continue;
        var again = false;
        for (entries[0..i]) |f| {
            if (f.kind == .reg and f.same_mount and !f.mount_root and f.dev == e.dev and f.ino == e.ino) again = true;
        }
        if (again) continue;
        // ReleaseSafe panics on a wrapping add. The sum is checked before it is kept.
        total = std.math.add(u64, total, e.size) catch return null;
        if (total > listsize.bytes_limit) return null;
    }
    return total;
}

fn fuzzSize(_: void, smith: *Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [max_input]u8 = undefined;
    const raw = buf[0..smith.slice(&buf)];
    var list: std.ArrayList(listsize.Entry) = .empty;
    try decode(raw, &list, a);
    const got = listsize.ledgerOf(a, list.items);
    const want = oracle(list.items);
    if (want == null) {
        try testing.expect(got == null);
        return;
    }
    try testing.expect(got != null);
    try testing.expectEqual(want.?, got.?.bytes);

    var with_link: std.ArrayList(listsize.Entry) = .empty;
    try with_link.appendSlice(a, list.items);
    try with_link.append(a, .{ .kind = .link, .dev = 0, .ino = 99, .size = 1000, .same_mount = true, .mount_root = false });
    const linked = listsize.ledgerOf(a, with_link.items).?;
    try testing.expectEqual(want.?, linked.bytes);

    const parts = [_]u64{ want.?, 0 };
    try testing.expectEqual(want.?, listsize.addBytes(parts[0], parts[1]).?);
}

test "fuzz list --size accounting matches the counted entries" {
    try testing.fuzz({}, fuzzSize, .{ .corpus = &seeds });
}

test "a wrapping size sum is not a counted total" {
    const big: u64 = @as(u64, 255) << 56;
    const entries = [_]listsize.Entry{
        .{ .kind = .reg, .dev = 0, .ino = 1, .size = 1 << 56, .same_mount = true, .mount_root = false },
        .{ .kind = .reg, .dev = 0, .ino = 2, .size = big, .same_mount = true, .mount_root = false },
    };
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expect(oracle(&entries) == null);
    try testing.expect(listsize.ledgerOf(arena_state.allocator(), &entries) == null);
}
