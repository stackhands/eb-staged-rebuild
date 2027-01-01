//! Fuzz tests for the text parsers of eb-staged-rebuild: parseRoot, loads
//! and replacePath of zig/modulefile.zig, repr and str of zig/pyfmt.zig,
//! and the /proc text that readProcs of zig/inuse.zig parses.
const std = @import("std");
const testing = std.testing;
const Smith = testing.Smith;
const corpus = @import("fuzz_corpus.zig");
const common = @import("zig_common");
const modulefile = @import("modulefile.zig");
const pyfmt = @import("pyfmt.zig");
const inuse = @import("inuse.zig");

const json = common.json;
const max_input = 4096;

const module_seeds = [_][]const u8{
    corpus.seed("module-lua.lua"),
    corpus.seed("module-tcl.tcl"),
    corpus.seed("module-brace.tcl"),
    corpus.seed("module-escape.lua"),
    corpus.seed("module-marker.lua"),
    corpus.entry(&.{ corpus.raw("module-joined.bin"), "AB", "\x01\x01" }),
    corpus.entry(&.{ corpus.raw("module-masked.bin"), "A", "B" }),
    corpus.seed("text-mixed.bin"),
    corpus.seed("empty.bin"),
};

const json_seeds = [_][]const u8{
    corpus.seed("json-object.json"),
    corpus.seed("journal.json"),
    corpus.seed("journal-ledger.json"),
    corpus.seed("config.json"),
    corpus.seed("text-mixed.bin"),
    corpus.seed("empty.bin"),
};

const proc_seeds = [_][]const u8{
    corpus.seed("mountinfo.txt"),
    corpus.seed("proc-stat.txt"),
    corpus.seed("proc-status.txt"),
    corpus.seed("proc-maps.txt"),
    corpus.seed("proc-boot.txt"),
    corpus.seed("text-mixed.bin"),
    corpus.seed("empty.bin"),
};

fn pathByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '+' or c == '-';
}

fn overlapsSpan(start: usize, end: usize, locks: []const usize, span: usize) bool {
    for (locks) |s| if (start < s + span and end > s) return true;
    return false;
}

/// The rewrite replacePath makes, computed without a stand-in marker.
/// Null is a refusal. A marker byte has to be absent from the file, or the
/// function refuses, because a rewrite can join bytes into a marker it then restores.
/// An old root followed by an existing new root is rewritten, because the
/// marker that stands in for that new root begins with NUL.
fn expectedReplace(a: std.mem.Allocator, text: []const u8, old: []const u8, new: []const u8) !?[]const u8 {
    if (std.mem.eql(u8, old, new)) return text;
    if (old.len == 0 or std.mem.findScalar(u8, old, 0) != null) return null;
    if (new.len == 0 or std.mem.findAny(u8, new, "\n\"\x00") != null) return null;
    var free = false;
    var filler: u8 = 1;
    while (true) {
        if (std.mem.findScalar(u8, text, filler) == null and std.mem.findScalar(u8, old, filler) == null and std.mem.findScalar(u8, new, filler) == null) {
            free = true;
            break;
        }
        if (filler == 255) break;
        filler += 1;
    }
    if (!free) return null;

    var locks: std.ArrayList(usize) = .empty;
    var at: usize = 0;
    while (at + new.len <= text.len) {
        if (std.mem.startsWith(u8, text[at..], new)) {
            try locks.append(a, at);
            at += new.len;
        } else at += 1;
    }

    var out: std.ArrayList(u8) = .empty;
    var count: usize = 0;
    var i: usize = 0;
    var lock_at: usize = 0;
    while (i < text.len) {
        if (lock_at < locks.items.len and locks.items[lock_at] == i) {
            try out.appendSlice(a, new);
            i += new.len;
            lock_at += 1;
            continue;
        }
        const after = i + old.len;
        const masked = lock_at < locks.items.len and locks.items[lock_at] == after;
        if (after <= text.len and std.mem.startsWith(u8, text[i..], old) and !overlapsSpan(i, after, locks.items, new.len) and (after == text.len or masked or !pathByte(text[after]))) {
            try out.appendSlice(a, new);
            i = after;
            count += 1;
            continue;
        }
        try out.append(a, text[i]);
        i += 1;
    }
    if (count < 1) return null;
    return out.items;
}

fn checkReplace(a: std.mem.Allocator, text: []const u8, old: []const u8, new: []const u8) !void {
    var why: []const u8 = "";
    const expect = try expectedReplace(a, text, old, new);
    if (modulefile.replacePath(a, text, old, new, &why)) |moved| {
        try testing.expectEqualStrings(expect orelse return error.TestUnexpectedResult, moved);
    } else |err| switch (err) {
        error.OutOfMemory => return err,
        error.Refused => {
            try testing.expect(expect == null);
            try testing.expect(why.len > 0);
        },
    }
}

fn subslice(outer: []const u8, inner: []const u8) bool {
    if (inner.len == 0) return true;
    const o = @intFromPtr(outer.ptr);
    const i = @intFromPtr(inner.ptr);
    return i >= o and i + inner.len <= o + outer.len;
}

fn fuzzModule(_: void, smith: *Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [max_input]u8 = undefined;
    const raw = buf[0..smith.slice(&buf)];

    if (modulefile.parseRoot(raw)) |root| {
        try testing.expect(subslice(raw, root.path));
        const again = modulefile.parseRoot(raw) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(root.syntax, again.syntax);
        try testing.expectEqualStrings(root.path, again.path);
        if (root.path.len > 0) try checkReplace(a, raw, root.path, "/fuzz/new");
    }

    const names = try modulefile.loads(a, raw);
    for (names) |name| {
        try testing.expect(name.len > 0);
        try testing.expect(subslice(raw, name));
    }

    var old_buf: [512]u8 = undefined;
    var new_buf: [512]u8 = undefined;
    const old = old_buf[0..smith.slice(&old_buf)];
    const new = new_buf[0..smith.slice(&new_buf)];
    try checkReplace(a, raw, old, new);
}

test "expectedReplace rewrites an old root before an existing new root" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const text = corpus.raw("module-masked.bin");
    var why: []const u8 = "";
    const expect = (try expectedReplace(a, text, "A", "B")) orelse return error.TestUnexpectedResult;
    const moved = try modulefile.replacePath(a, text, "A", "B", &why);
    try testing.expectEqualStrings("BBBB", expect);
    try testing.expectEqualStrings(moved, expect);
}

test "fuzz parseRoot, loads and replacePath read any module file bytes" {
    try testing.fuzz({}, fuzzModule, .{ .corpus = &module_seeds });
}

fn fuzzFormat(_: void, smith: *Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [max_input]u8 = undefined;
    const raw = buf[0..smith.slice(&buf)];

    var text: std.ArrayList(u8) = .empty;
    try pyfmt.str(&text, a, .{ .str = raw });
    try testing.expectEqualStrings(raw, text.items);
    var again: std.ArrayList(u8) = .empty;
    try pyfmt.str(&again, a, .{ .str = raw });
    try testing.expectEqualStrings(text.items, again.items);

    var quoted: std.ArrayList(u8) = .empty;
    try pyfmt.repr(&quoted, a, .{ .str = raw });
    var quoted_again: std.ArrayList(u8) = .empty;
    try pyfmt.repr(&quoted_again, a, .{ .str = raw });
    try testing.expectEqualStrings(quoted.items, quoted_again.items);
    try testing.expect(quoted.items.len >= 2);
    const q = quoted.items[0];
    try testing.expect(q == '\'' or q == '"');
    try testing.expectEqual(q, quoted.items[quoted.items.len - 1]);

    const parsed = json.parse(a, raw) catch return;
    const v = json.toPy(a, parsed) catch return;
    var r: std.ArrayList(u8) = .empty;
    var st: std.ArrayList(u8) = .empty;
    try pyfmt.repr(&r, a, v);
    try pyfmt.str(&st, a, v);
    try testing.expect(r.items.len > 0);
    if (v == .str) {
        try testing.expectEqualStrings(v.str, st.items);
    } else {
        try testing.expectEqualStrings(r.items, st.items);
    }
}

test "fuzz repr and str print any bytes and any JSON value" {
    try testing.fuzz({}, fuzzFormat, .{ .corpus = &json_seeds });
}

fn fuzzProcText(_: void, smith: *Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [max_input]u8 = undefined;
    const raw = buf[0..smith.slice(&buf)];

    const table = inuse.mounts(a, raw);
    for (table) |m| {
        try testing.expect(m.root.len <= raw.len);
        try testing.expect(m.point.len <= raw.len);
    }
    _ = inuse.source(a, "/fuzz/tree", table);

    const plain = inuse.unescape(a, raw);
    try testing.expect(plain.len <= raw.len);

    _ = inuse.parseStat(raw);
    if (inuse.parseStatus(raw)) |st| try testing.expect(subslice(raw, st.name));
    if (inuse.bootTime(raw)) |b| try testing.expect(std.math.isFinite(b) and b >= 0);

    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        if (inuse.mapped(line)) |path| {
            try testing.expect(path.len > 0);
            try testing.expect(subslice(line, path));
        }
        _ = inuse.mapDevIno(line);
    }
}

test "fuzz the mountinfo, stat, status and maps text that readProcs parses" {
    try testing.fuzz({}, fuzzProcText, .{ .corpus = &proc_seeds });
}

test "the module, JSON and /proc seeds reach their parsers" {
    try corpus.replay(module_seeds[0..5], &.{max_input}, fuzzModule);
    try corpus.replay(module_seeds[5..7], &.{ max_input, 512, 512 }, fuzzModule);
    try corpus.replay(module_seeds[7..], &.{max_input}, fuzzModule);
    try corpus.replay(&json_seeds, &.{max_input}, fuzzFormat);
    try corpus.replay(&proc_seeds, &.{max_input}, fuzzProcText);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [max_input]u8 = undefined;
    var why: []const u8 = "";

    const lua = try corpus.payload(module_seeds[0], &buf);
    try testing.expectEqual(modulefile.Syntax.lua, modulefile.parseRoot(lua).?.syntax);
    try testing.expectEqualStrings("/opt/software/demo/1.0", modulefile.parseRoot(lua).?.path);
    try testing.expectEqual(@as(usize, 2), (try modulefile.loads(a, lua)).len);
    const tcl = try corpus.payload(module_seeds[1], &buf);
    try testing.expectEqual(modulefile.Syntax.tcl, modulefile.parseRoot(tcl).?.syntax);
    try testing.expectEqual(@as(usize, 2), (try modulefile.loads(a, tcl)).len);
    try testing.expectEqualStrings("/opt/a b", modulefile.parseRoot(try corpus.payload(module_seeds[2], &buf)).?.path);
    try testing.expectEqualStrings("/opt/a\\\"b", modulefile.parseRoot(try corpus.payload(module_seeds[3], &buf)).?.path);
    const marker = try corpus.payload(module_seeds[4], &buf);
    try testing.expectEqualStrings("/s/demo/1", modulefile.parseRoot(marker).?.path);
    try testing.expectEqualStrings("local root = \"/n\"\n# \x00KEEP\x00\n", try modulefile.replacePath(a, marker, "/s/demo/1", "/n", &why));

    var smith: Smith = .{ .in = module_seeds[5] };
    var old_buf: [512]u8 = undefined;
    var new_buf: [512]u8 = undefined;
    const joined = buf[0..smith.slice(&buf)];
    const old = old_buf[0..smith.slice(&old_buf)];
    const new = new_buf[0..smith.slice(&new_buf)];
    try testing.expectEqualSlices(u8, "\x00\x01\x01\x01\x01\x00", try modulefile.replacePath(a, joined, old, new, &why));
    try testing.expect(modulefile.parseRoot(try corpus.payload(module_seeds[7], &buf)) == null);

    const object = try json.toPy(a, try json.parse(a, try corpus.payload(json_seeds[0], &buf)));
    try testing.expect(object == .dict);
    try testing.expectError(error.Refused, modulefile.replacePath(a, try corpus.payload(module_seeds[8], &buf), "/a", "/b", &why));
    if (json.parse(a, try corpus.payload(json_seeds[4], &buf))) |_| return error.TestUnexpectedResult else |_| {}

    const table = inuse.mounts(a, try corpus.payload(proc_seeds[0], &buf));
    try testing.expectEqual(@as(usize, 2), table.len);
    try testing.expectEqualStrings("/mnt/a b", table[1].point);
    try testing.expectEqual(@as(u64, 12345), inuse.parseStat(try corpus.payload(proc_seeds[1], &buf)).?.start_ticks);
    const status = inuse.parseStatus(try corpus.payload(proc_seeds[2], &buf)).?;
    try testing.expectEqualStrings("demo", status.name);
    try testing.expectEqual(@as(u32, 1000), status.uid);
    var lines = std.mem.splitScalar(u8, try corpus.payload(proc_seeds[3], &buf), '\n');
    try testing.expectEqualStrings("/opt/lib/libdemo.so.1", inuse.mapped(lines.next().?).?);
    try testing.expect(inuse.mapped(lines.next().?) == null);
    try testing.expectEqual(@as(f64, 1700000000), inuse.bootTime(try corpus.payload(proc_seeds[4], &buf)).?);
    try testing.expect(inuse.parseStat(try corpus.payload(proc_seeds[5], &buf)) == null);
}
