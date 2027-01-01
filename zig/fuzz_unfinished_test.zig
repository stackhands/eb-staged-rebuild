//! Fuzz test for the selection of status --unfinished in zig/unfinished.zig.
//! Each input byte string decodes to journals, and the listed journals must
//! be the unfinished ones in their order, each with the command that moves
//! it on or the text of the stop that holds it.
const std = @import("std");
const testing = std.testing;
const Smith = testing.Smith;
const common = @import("zig_common");
const corpus = @import("fuzz_corpus.zig");
const admin = @import("admin.zig");
const pyfmt = @import("pyfmt.zig");
const unfinished = @import("unfinished.zig");

const Py = common.json.Py;
const Allocator = std.mem.Allocator;

const max_input = 1024;

const seeds = [_][]const u8{
    corpus.entry(&.{""}),
    // Every state of a rebuild journal, then a complete one with a rollback under way.
    corpus.entry(&.{"\x00\x00\x01\x00\x02\x00\x03\x00\x04\x00\x05\x00\x05\x01\x06\x02\x06\x00\x07\x00\x08\x00\x09\x00\x0a\x00"}),
    // Retire records with and without a ledger policy.
    corpus.entry(&.{"\x18\x04\x18\x00\x19\x04\x17\x00"}),
    // Forward records: created, publishing, publishing under rollback, complete under rollback.
    corpus.entry(&.{"\x20\x04\x24\x04\x24\x05\x25\x05\x20\x00"}),
    // Recorded stops: landed, seal, scan, then a rollback --to that shares a landed stop.
    corpus.entry(&.{"\x05\x09\x04\x08\x03\x10\x02\x20\x06\x0a\x06\x02"}),
    // A later complete journal with landed_stopped holds rollback --to of r0.
    corpus.entry(&.{"\x05\x00\x05\x08\x06\x02"}),
};

const kinds = [_][]const u8{ "rebuild", "retire", "forward" };
const states = [_][]const u8{ "created", "building", "failed", "built", "publishing", "complete", "rolling_back", "rolled_back", "retiring", "retired", "done" };

const Case = struct { kind: []const u8, state: []const u8, open: bool, target: bool, repeat: bool, landed: bool, sealed: bool, scan: bool };

fn caseOf(x: u8, y: u8) Case {
    return .{
        .kind = kinds[(x >> 4) % kinds.len],
        .state = states[(x & 15) % states.len],
        .open = y & 1 != 0,
        .target = y & 2 != 0,
        .repeat = y & 4 != 0,
        .landed = y & 8 != 0,
        .sealed = y & 16 != 0,
        .scan = y & 32 != 0,
    };
}

fn is(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

/// The verb and the tail that the next command of `c` must have.
fn oracle(c: Case) ?[]const u8 {
    if (is(c.kind, "retire")) {
        if (!is(c.state, "retiring")) return null;
        return if (c.repeat) "retire" else "rollback";
    }
    if (is(c.kind, "forward")) {
        if (is(c.state, "created")) return if (c.repeat) "forward" else "rollback";
        if (is(c.state, "publishing")) return if (c.repeat and !c.open) "forward" else "rollback";
        if (is(c.state, "complete") and c.open) return "rollback";
        return null;
    }
    if (c.landed) return "intervention: the run stops for intervention and keeps the landed names";
    for ([_][]const u8{ "created", "building", "failed" }) |s| if (is(c.state, s)) return if (c.scan) "intervention: the journal records stage_scan_error, so resume refuses this run" else "resume";
    for ([_][]const u8{ "built", "publishing" }) |s| if (is(c.state, s)) return if (c.sealed) "intervention: staged directory needs intervention" else "resume";
    if (is(c.state, "rolling_back")) return if (c.target) "rollback --to" else "rollback";
    if (is(c.state, "complete") and c.open) return "rollback";
    return null;
}

fn journalOf(a: Allocator, id: []const u8, c: Case) !Py {
    // The retired path is no sibling of the live one, so no tree is read.
    const module = try a.dupe(Py.Entry, &.{
        .{ .key = "live_software", .value = Py.s("/sw/demo/1") },
        .{ .key = "retired", .value = Py.s("/other/1") },
        .{ .key = "status", .value = Py.s(if (c.open) "restoring" else "published") },
    });
    const plan = try a.dupe(Py, &.{.{ .dict = module }});
    var fields: std.ArrayList(Py.Entry) = .empty;
    try fields.appendSlice(a, &.{
        .{ .key = "kind", .value = Py.s(c.kind) },
        .{ .key = "run_id", .value = Py.s(id) },
        .{ .key = "state", .value = Py.s(c.state) },
        .{ .key = "modules_plan", .value = .{ .list = plan } },
        .{ .key = "module_path", .value = Py.s("/m/demo/1.lua") },
        .{ .key = "software", .value = Py.s("/sw") },
        .{ .key = "modules", .value = Py.s("/m") },
        .{ .key = "module", .value = Py.s("demo/1") },
        .{ .key = "new_target", .value = Py.s("/base/demo/1") },
        .{ .key = "module_file", .value = Py.s("/base/m/demo/1.lua") },
    });
    if (c.target) try fields.append(a, .{ .key = "rollback_to", .value = Py.s("r0") });
    if (c.landed) try fields.append(a, .{ .key = "landed_stopped", .value = .{ .bool = true } });
    if (c.sealed) try fields.append(a, .{ .key = "seal_stopped", .value = .{ .bool = true } });
    if (c.scan) try fields.append(a, .{ .key = "stage_scan_error", .value = Py.s("stage scan failed") });
    if (c.repeat) try fields.appendSlice(a, &.{
        .{ .key = "ledger_config", .value = Py.s("/ledger.json") },
        .{ .key = "ledger_policy", .value = .{ .dict = &.{} } },
        .{ .key = "reason", .value = Py.s("moved") },
    });
    return .{ .dict = fields.items };
}

fn fuzzUnfinished(_: void, smith: *Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [max_input]u8 = undefined;
    const raw = buf[0..smith.slice(&buf)];
    var cases: std.ArrayList(Case) = .empty;
    var runs: std.ArrayList([]const u8) = .empty;
    var journals: std.ArrayList(Py) = .empty;
    var at: usize = 0;
    while (at + 2 <= raw.len) : (at += 2) {
        const c = caseOf(raw[at], raw[at + 1]);
        const id = try a.print("r{d}", .{at / 2});
        try cases.append(a, c);
        try runs.append(a, id);
        try journals.append(a, try journalOf(a, id, c));
    }
    var empty_env: [1:null]?[*:0]const u8 = .{null};
    var ctx: admin.Ctx = .{ .a = a, .env = .{ .envp = &empty_env }, .pause = .{ .env = .{ .envp = &empty_env } } };
    const rows = unfinished.select(&ctx, "/st", runs.items, journals.items);
    var shared = false;
    var target_complete = false;
    for (cases.items, runs.items) |c, id| {
        if (is(c.kind, "rebuild") and is(c.state, "rolling_back") and c.target and c.landed) shared = true;
        if (is(c.kind, "rebuild") and is(c.state, "complete") and is(id, "r0")) target_complete = true;
    }
    // Every fuzz journal records the same live path and no completed_at, so
    // runsOver orders those complete journals by run id alone.
    var covered = false;
    if (target_complete) {
        for (cases.items, runs.items) |c, id| {
            if (is(c.kind, "rebuild") and is(c.state, "complete") and c.landed and !is(id, "r0") and common.json.pyTextLess("r0", id))
                covered = true;
        }
    }
    var k: usize = 0;
    for (cases.items, runs.items) |c, id| {
        var want = oracle(c) orelse continue;
        if ((shared or covered) and is(want, "rollback --to")) want = "intervention: the run stops for intervention and keeps the landed names";
        try testing.expect(k < rows.len);
        const row = rows[k];
        k += 1;
        try testing.expectEqualStrings(id, pyfmt.get(row.journal, "run_id").?.str);
        if (std.mem.startsWith(u8, want, "intervention: ")) {
            try testing.expectEqualStrings(want, row.command);
            continue;
        }
        const verb = if (is(want, "rollback --to")) "rollback" else want;
        const head = try a.print("eb-staged-rebuild {s} --state-root /st ", .{verb});
        try testing.expect(std.mem.startsWith(u8, row.command, head));
        const tail = row.command[head.len..];
        if (is(want, "rollback --to")) {
            try testing.expectEqualStrings("--to r0", tail);
        } else if (is(want, "retire")) {
            try testing.expectEqualStrings("--module-file /m/demo/1.lua", tail);
        } else if (is(want, "forward")) {
            try testing.expect(std.mem.startsWith(u8, tail, "--software /sw "));
        } else {
            try testing.expectEqualStrings(id, tail);
        }
    }
    try testing.expectEqual(rows.len, k);

    const named = unfinished.stateOf(raw);
    if (named != .unknown) try testing.expectEqualStrings(@tagName(named), raw);

    var word: std.ArrayList(u8) = .empty;
    unfinished.appendWord(a, &word, raw);
    if (!is(word.items, raw)) {
        try testing.expect(word.items.len >= 2 and word.items[0] == '\'' and word.items[word.items.len - 1] == '\'');
    }
}

test "fuzz status --unfinished lists the unfinished journals in order" {
    try testing.fuzz({}, fuzzUnfinished, .{ .corpus = &seeds });
}

test "the seed bytes decode to the journals they name" {
    const r = caseOf(0x18, 0x04);
    try testing.expectEqualStrings("retire", r.kind);
    try testing.expectEqualStrings("retiring", r.state);
    try testing.expectEqualStrings("retire", oracle(r).?);
    const f = caseOf(0x24, 0x05);
    try testing.expectEqualStrings("forward", f.kind);
    try testing.expectEqualStrings("publishing", f.state);
    try testing.expectEqualStrings("rollback", oracle(f).?);
    try testing.expectEqualStrings("intervention: the run stops for intervention and keeps the landed names", oracle(caseOf(0x05, 0x09)).?);
    try testing.expectEqualStrings("intervention: staged directory needs intervention", oracle(caseOf(0x03, 0x10)).?);
    try testing.expectEqualStrings("intervention: the journal records stage_scan_error, so resume refuses this run", oracle(caseOf(0x02, 0x20)).?);
}
