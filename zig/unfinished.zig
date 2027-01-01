//! The journals that status --unfinished lists, and the command that moves
//! each one on.
//! A rebuild journal in created, building, failed, built or publishing goes
//! on with resume, as resumeLocked in zig/run.zig does.
//! An interrupted rollback continues through rollback.
//! retire finishes a retiring record that has a ledger policy, and rollback
//! undoes one without.
//! forward finishes a created or publishing forward record.
//! A rebuild journal that records a stop no command gets past names
//! intervention instead of a command.
//! A landed stop on a complete journal that rollback --to would undo
//! holds the other rolling_back journals of that target.
const std = @import("std");
const common = @import("zig_common");
const oom = @import("oom.zig").oom;
const admin = @import("admin.zig");
const pyfmt = @import("pyfmt.zig");

const json = common.json;
const Allocator = std.mem.Allocator;
const Py = json.Py;

/// The kind of a journal. A journal that records no kind is a rebuild.
pub const Kind = enum { rebuild, retire, forward };

/// A journal state. Any other text, and a missing state, is unknown.
pub const State = enum {
    created,
    building,
    failed,
    built,
    publishing,
    complete,
    rolling_back,
    rolled_back,
    retiring,
    retired,
    unknown,
};

/// The command that moves a journal on.
pub const Next = enum {
    /// resume RUN_ID.
    resume_run,
    /// rollback RUN_ID.
    rollback_run,
    /// rollback --to the rollback_to target the journal records.
    rollback_to,
    /// retire --module-file MODULE_FILE.
    retire_again,
    /// forward with the arguments the journal records.
    forward_again,
    /// No command: resume and rollback stop at stopIfLanded in zig/run.zig.
    landed_stop,
    /// No command: publish in zig/run.zig stops at seal_stopped.
    seal_stop,
    /// No command: resumeLocked in zig/run.zig refuses stage_scan_error.
    scan_stop,
};

/// What decides the next command of one journal.
pub const Facts = struct {
    kind: Kind,
    state: State,
    /// The journal's rollback stopped part way.
    rollback_open: bool = false,
    /// The journal records a rollback_to target.
    has_target: bool = false,
    /// The journal records what retire or forward needs to run again.
    can_repeat: bool = false,
    /// The journal records landed_stopped, or rollback --to of its target
    /// stops on a landed stop recorded on another chosen journal.
    landed: bool = false,
    /// The journal records seal_stopped.
    sealed: bool = false,
    /// The journal records a stage_scan_error.
    scan_failed: bool = false,
};

/// The state that the text `name` names.
pub fn stateOf(name: []const u8) State {
    return std.meta.stringToEnum(State, name) orelse .unknown;
}

/// The kind of journal `j`.
pub fn kindOf(j: Py) Kind {
    const kind = pyfmt.get(j, "kind");
    if (admin.eqlStr(kind, "retire")) return .retire;
    if (admin.eqlStr(kind, "forward")) return .forward;
    return .rebuild;
}

/// The command that moves a journal with these facts on, the stop that
/// holds it, or null when the journal needs no operator.
pub fn next(f: Facts) ?Next {
    switch (f.kind) {
        .rebuild => {
            if (f.landed) return .landed_stop;
            switch (f.state) {
                .created, .building, .failed => return if (f.scan_failed) .scan_stop else .resume_run,
                .built, .publishing => return if (f.sealed) .seal_stop else .resume_run,
                .rolling_back => return if (f.has_target) .rollback_to else .rollback_run,
                .complete => return if (f.rollback_open) .rollback_run else null,
                .rolled_back, .retiring, .retired, .unknown => return null,
            }
        },
        .retire => switch (f.state) {
            .retiring => return if (f.can_repeat) .retire_again else .rollback_run,
            else => return null,
        },
        .forward => switch (f.state) {
            .created => return if (f.can_repeat) .forward_again else .rollback_run,
            .publishing => return if (f.can_repeat and !f.rollback_open) .forward_again else .rollback_run,
            .complete => return if (f.rollback_open) .rollback_run else null,
            else => return null,
        },
    }
}

fn text(j: Py, key: []const u8) []const u8 {
    return admin.str(pyfmt.get(j, key)) orelse "";
}

const forward_fields = [_][]const u8{ "software", "modules", "module", "new_target", "module_file", "reason" };

fn canRepeat(j: Py, kind: Kind) bool {
    switch (kind) {
        .rebuild => return false,
        .retire => {
            if (text(j, "module_path").len == 0 or text(j, "ledger_config").len == 0) return false;
            const policy = pyfmt.get(j, "ledger_policy") orelse return false;
            return policy != .null;
        },
        .forward => {
            for (forward_fields) |k| if (text(j, k).len == 0) return false;
            return true;
        },
    }
}

fn restoring(j: Py) bool {
    const plan = pyfmt.get(j, "modules_plan") orelse return false;
    if (plan != .list) return false;
    for (plan.list) |m| if (admin.eqlStr(pyfmt.get(m, "status"), "restoring")) return true;
    return false;
}

fn landedStopped(j: Py) bool {
    return pyfmt.truthy(pyfmt.get(j, "landed_stopped"));
}

/// The facts of journal `j`.
/// Only a complete rebuild or forward journal without a landed stop reads
/// the .eb-staged-rebuild-complete files of its retired trees.
pub fn factsOf(c: *admin.Ctx, j: Py) Facts {
    const kind = kindOf(j);
    const state = stateOf(text(j, "state"));
    const landed = kind == .rebuild and landedStopped(j);
    var open = false;
    if (kind != .retire and state == .complete and !landed) open = admin.rollbackPending(c, j);
    if (kind == .forward and state == .publishing) open = restoring(j);
    return .{
        .kind = kind,
        .state = state,
        .rollback_open = open,
        .has_target = text(j, "rollback_to").len != 0,
        .can_repeat = canRepeat(j, kind),
        .landed = landed,
        .sealed = kind == .rebuild and pyfmt.truthy(pyfmt.get(j, "seal_stopped")),
        .scan_failed = kind == .rebuild and text(j, "stage_scan_error").len != 0,
    };
}

fn completedAt(j: Py) f64 {
    const v = pyfmt.get(j, "completed_at") orelse return 0;
    return switch (v) {
        .int => |n| @floatFromInt(n),
        .float => |f| f,
        else => 0,
    };
}

/// completedLess in zig/run.zig: earlier completion time, then run id.
fn completedBefore(earlier: Py, later: Py) bool {
    const xw = completedAt(earlier);
    const yw = completedAt(later);
    if (xw != yw) return xw < yw;
    return json.pyTextLess(text(earlier, "run_id"), text(later, "run_id"));
}

fn sharesLive(a: Allocator, x: Py, y: Py) bool {
    const left = pyfmt.get(x, "modules_plan") orelse return false;
    const right = pyfmt.get(y, "modules_plan") orelse return false;
    if (left != .list or right != .list) return false;
    for (left.list) |m| {
        const live = admin.abspath(a, text(m, "live_software"));
        for (right.list) |n| {
            if (std.mem.eql(u8, live, admin.abspath(a, text(n, "live_software")))) return true;
        }
    }
    return false;
}

/// Whether rollbackTo in zig/run.zig stops on a landed journal it would undo
/// for the target of `j`. That is another rolling_back journal of the same
/// rollback_to, or a later complete journal on one of the target's paths.
fn targetLanded(a: Allocator, j: Py, all: []const Py) bool {
    const to = text(j, "rollback_to");
    if (to.len == 0) return false;
    var target: ?Py = null;
    for (all) |other| {
        if (kindOf(other) != .rebuild) continue;
        if (stateOf(text(other, "state")) == .rolling_back and landedStopped(other) and
            std.mem.eql(u8, text(other, "rollback_to"), to)) return true;
        if (target == null and std.mem.eql(u8, text(other, "run_id"), to)) target = other;
    }
    const gen = target orelse return false;
    if (stateOf(text(gen, "state")) != .complete) return false;
    for (all) |other| {
        if (kindOf(other) != .rebuild or !landedStopped(other)) continue;
        if (std.mem.eql(u8, text(other, "run_id"), to)) continue;
        if (stateOf(text(other, "state")) != .complete) continue;
        if (!completedBefore(gen, other)) continue;
        if (sharesLive(a, gen, other)) return true;
    }
    return false;
}

fn plainByte(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or std.mem.findScalar(u8, "_@%+=:,./-", ch) != null;
}

/// Appends `word` as one shell word, in single quotes when it needs them.
pub fn appendWord(a: Allocator, out: *std.ArrayList(u8), word: []const u8) void {
    var plain = word.len != 0;
    for (word) |ch| {
        if (!plainByte(ch)) plain = false;
    }
    if (plain) {
        out.appendSlice(a, word) catch oom();
        return;
    }
    out.append(a, '\'') catch oom();
    for (word) |ch| {
        if (ch == '\'') out.appendSlice(a, "'\\''") catch oom() else out.append(a, ch) catch oom();
    }
    out.append(a, '\'') catch oom();
}

fn appendOption(a: Allocator, out: *std.ArrayList(u8), name: []const u8, value: []const u8) void {
    out.append(a, ' ') catch oom();
    out.appendSlice(a, name) catch oom();
    out.append(a, if (std.mem.startsWith(u8, value, "-")) '=' else ' ') catch oom();
    appendWord(a, out, value);
}

fn appendRun(a: Allocator, out: *std.ArrayList(u8), run: []const u8) void {
    out.appendSlice(a, if (std.mem.startsWith(u8, run, "-")) " -- " else " ") catch oom();
    appendWord(a, out, run);
}

/// The text after next: for a landed stop, in the words of stopIfLanded.
pub const landed_text = "intervention: the run stops for intervention and keeps the landed names";
/// The text after next: for a seal stop, in the words of publish.
pub const seal_text = "intervention: staged directory needs intervention";
/// The text after next: for a failed stage scan.
pub const scan_text = "intervention: the journal records stage_scan_error, so resume refuses this run";

/// The command line of `step` for the journal `j` in the run directory
/// `run` under `state_root`, or the text of the stop that holds it.
pub fn commandLine(a: Allocator, step: Next, state_root: []const u8, run: []const u8, j: Py) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    const verb = switch (step) {
        .landed_stop => return landed_text,
        .seal_stop => return seal_text,
        .scan_stop => return scan_text,
        .resume_run => "resume",
        .rollback_run, .rollback_to => "rollback",
        .retire_again => "retire",
        .forward_again => "forward",
    };
    out.appendSlice(a, "eb-staged-rebuild ") catch oom();
    out.appendSlice(a, verb) catch oom();
    appendOption(a, &out, "--state-root", state_root);
    switch (step) {
        .landed_stop, .seal_stop, .scan_stop => {},
        .resume_run, .rollback_run => appendRun(a, &out, run),
        .rollback_to => appendOption(a, &out, "--to", text(j, "rollback_to")),
        .retire_again => appendOption(a, &out, "--module-file", text(j, "module_path")),
        .forward_again => {
            appendOption(a, &out, "--software", text(j, "software"));
            appendOption(a, &out, "--modules", text(j, "modules"));
            appendOption(a, &out, "--module", text(j, "module"));
            appendOption(a, &out, "--to", text(j, "new_target"));
            appendOption(a, &out, "--module-file", text(j, "module_file"));
            appendOption(a, &out, "--reason", text(j, "reason"));
        },
    }
    return out.items;
}

/// One journal that status --unfinished lists, with its next command line
/// or the text of its stop.
pub const Row = struct { journal: Py, command: []const u8 };

/// The journals of `runs` and `journals` that still need an operator, in
/// the order given. `runs[i]` is the run directory of `journals[i]`.
pub fn select(c: *admin.Ctx, state_root: []const u8, runs: []const []const u8, journals: []const Py) []const Row {
    return selectAmong(c, state_root, runs, journals, journals);
}

/// select for some of the journals of a state root. `all` holds every
/// journal of that state root, since a landed stop on one chosen run holds
/// the others that roll back to the same target.
pub fn selectAmong(c: *admin.Ctx, state_root: []const u8, runs: []const []const u8, journals: []const Py, all: []const Py) []const Row {
    var rows: std.ArrayList(Row) = .empty;
    for (runs, journals) |run, j| {
        var f = factsOf(c, j);
        if (f.kind == .rebuild and f.state == .rolling_back and !f.landed) f.landed = targetLanded(c.a, j, all);
        const step = next(f) orelse continue;
        rows.append(c.a, .{ .journal = j, .command = commandLine(c.a, step, state_root, run, j) }) catch oom();
    }
    return rows.items;
}

/// The line status --unfinished prints after a journal's own lines.
pub fn nextLine(a: Allocator, row: Row) []const u8 {
    return a.print("  next: {s}\n", .{row.command}) catch oom();
}

/// The JSON document status --unfinished --json prints.
/// `plain` is the status --json document of the journals of `rows`, and
/// each run object gains `next`.
pub fn document(a: Allocator, plain: Py, rows: []const Row) Py {
    var runs: std.ArrayList(Py) = .empty;
    for (plain.dict[0].value.list, rows) |r, row| {
        var obj: std.ArrayList(Py.Entry) = .empty;
        obj.appendSlice(a, r.dict) catch oom();
        obj.append(a, .{ .key = "next", .value = Py.s(row.command) }) catch oom();
        runs.append(a, .{ .dict = obj.items }) catch oom();
    }
    var top: std.ArrayList(Py.Entry) = .empty;
    top.append(a, .{ .key = "runs", .value = .{ .list = runs.items } }) catch oom();
    return .{ .dict = top.items };
}

fn parse(a: Allocator, body: []const u8) !Py {
    return json.toPy(a, try json.parse(a, body));
}

test "next follows the state table of resume for a rebuild journal" {
    const t = std.testing;
    for ([_]State{ .created, .building, .failed, .built, .publishing }) |s|
        try t.expectEqual(@as(?Next, .resume_run), next(.{ .kind = .rebuild, .state = s }));
    try t.expectEqual(@as(?Next, .rollback_to), next(.{ .kind = .rebuild, .state = .rolling_back, .has_target = true }));
    try t.expectEqual(@as(?Next, .rollback_run), next(.{ .kind = .rebuild, .state = .rolling_back }));
    try t.expectEqual(@as(?Next, null), next(.{ .kind = .rebuild, .state = .complete }));
    try t.expectEqual(@as(?Next, .rollback_run), next(.{ .kind = .rebuild, .state = .complete, .rollback_open = true }));
    for ([_]State{ .rolled_back, .retiring, .retired, .unknown }) |s|
        try t.expectEqual(@as(?Next, null), next(.{ .kind = .rebuild, .state = s, .rollback_open = true }));
}

test "next names retire and forward for their own records" {
    const t = std.testing;
    try t.expectEqual(@as(?Next, .rollback_run), next(.{ .kind = .retire, .state = .retiring }));
    try t.expectEqual(@as(?Next, .retire_again), next(.{ .kind = .retire, .state = .retiring, .can_repeat = true }));
    try t.expectEqual(@as(?Next, null), next(.{ .kind = .retire, .state = .retired, .can_repeat = true }));
    try t.expectEqual(@as(?Next, null), next(.{ .kind = .retire, .state = .rolled_back }));
    try t.expectEqual(@as(?Next, .forward_again), next(.{ .kind = .forward, .state = .created, .can_repeat = true }));
    try t.expectEqual(@as(?Next, .forward_again), next(.{ .kind = .forward, .state = .publishing, .can_repeat = true }));
    try t.expectEqual(@as(?Next, .rollback_run), next(.{ .kind = .forward, .state = .publishing, .can_repeat = true, .rollback_open = true }));
    try t.expectEqual(@as(?Next, .rollback_run), next(.{ .kind = .forward, .state = .created }));
    try t.expectEqual(@as(?Next, null), next(.{ .kind = .forward, .state = .complete, .can_repeat = true }));
    try t.expectEqual(@as(?Next, .rollback_run), next(.{ .kind = .forward, .state = .complete, .rollback_open = true }));
    try t.expectEqual(@as(?Next, null), next(.{ .kind = .forward, .state = .rolled_back }));
}

test "a recorded stop names intervention instead of resume or rollback" {
    const t = std.testing;
    for (std.enums.values(State)) |s|
        try t.expectEqual(@as(?Next, .landed_stop), next(.{ .kind = .rebuild, .state = s, .landed = true, .sealed = true, .scan_failed = true }));
    try t.expectEqual(@as(?Next, .landed_stop), next(.{ .kind = .rebuild, .state = .rolling_back, .has_target = true, .landed = true }));
    for ([_]State{ .created, .building, .failed }) |s| {
        try t.expectEqual(@as(?Next, .scan_stop), next(.{ .kind = .rebuild, .state = s, .scan_failed = true }));
        try t.expectEqual(@as(?Next, .resume_run), next(.{ .kind = .rebuild, .state = s, .sealed = true }));
    }
    for ([_]State{ .built, .publishing }) |s| {
        try t.expectEqual(@as(?Next, .seal_stop), next(.{ .kind = .rebuild, .state = s, .sealed = true }));
        try t.expectEqual(@as(?Next, .resume_run), next(.{ .kind = .rebuild, .state = s, .scan_failed = true }));
    }
    try t.expectEqual(@as(?Next, null), next(.{ .kind = .rebuild, .state = .complete, .sealed = true, .scan_failed = true }));
    try t.expectEqual(@as(?Next, .forward_again), next(.{ .kind = .forward, .state = .publishing, .can_repeat = true, .landed = true }));
}

test "select reads the stops a journal records" {
    const t = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var empty_env: [1:null]?[*:0]const u8 = .{null};
    var c: admin.Ctx = .{ .a = a, .env = .{ .envp = &empty_env }, .pause = .{ .env = .{ .envp = &empty_env } } };
    const journals = [_]Py{
        try parse(a, "{\"run_id\":\"a\",\"state\":\"complete\",\"landed_stopped\":true,\"modules_plan\":[{\"live_software\":\"/x/1\",\"retired\":\"/x/.1.a\",\"status\":\"restoring\"}]}"),
        try parse(a, "{\"run_id\":\"b\",\"state\":\"built\",\"seal_stopped\":true}"),
        try parse(a, "{\"run_id\":\"c\",\"state\":\"failed\",\"stage_scan_error\":\"cannot read /g/modules\"}"),
        try parse(a, "{\"run_id\":\"d\",\"state\":\"failed\",\"landed_stopped\":false,\"stage_scan_error\":\"\"}"),
        try parse(a, "{\"run_id\":\"e\",\"state\":\"rolling_back\",\"rollback_to\":\"r0\",\"landed_stopped\":true}"),
        try parse(a, "{\"run_id\":\"f\",\"state\":\"rolling_back\",\"rollback_to\":\"r0\"}"),
        try parse(a, "{\"run_id\":\"g\",\"state\":\"rolling_back\",\"rollback_to\":\"r9\"}"),
    };
    const runs = [_][]const u8{ "a", "b", "c", "d", "e", "f", "g" };
    const rows = select(&c, "/st", &runs, &journals);
    try t.expectEqual(@as(usize, 7), rows.len);
    const landed = "intervention: the run stops for intervention and keeps the landed names";
    try t.expectEqualStrings(landed, rows[0].command);
    try t.expectEqualStrings("intervention: staged directory needs intervention", rows[1].command);
    try t.expectEqualStrings("intervention: the journal records stage_scan_error, so resume refuses this run", rows[2].command);
    try t.expectEqualStrings("eb-staged-rebuild resume --state-root /st d", rows[3].command);
    try t.expectEqualStrings(landed, rows[4].command);
    try t.expectEqualStrings(landed, rows[5].command);
    try t.expectEqualStrings("eb-staged-rebuild rollback --state-root /st --to r9", rows[6].command);
    try t.expectEqualStrings("  next: intervention: the run stops for intervention and keeps the landed names\n", nextLine(a, rows[0]));
    const one = selectAmong(&c, "/st", runs[5..6], journals[5..6], &journals);
    try t.expectEqual(@as(usize, 1), one.len);
    try t.expectEqualStrings(landed, one[0].command);
}

test "a landed stop on a later complete journal holds rollback --to" {
    const t = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var empty_env: [1:null]?[*:0]const u8 = .{null};
    var c: admin.Ctx = .{ .a = a, .env = .{ .envp = &empty_env }, .pause = .{ .env = .{ .envp = &empty_env } } };
    const journals = [_]Py{
        try parse(a, "{\"run_id\":\"t\",\"state\":\"complete\",\"completed_at\":1,\"modules_plan\":[{\"live_software\":\"/sw/1\"}]}"),
        try parse(a, "{\"run_id\":\"c\",\"state\":\"complete\",\"completed_at\":2,\"landed_stopped\":true,\"modules_plan\":[{\"live_software\":\"/sw/1\"}]}"),
        try parse(a, "{\"run_id\":\"b\",\"state\":\"rolling_back\",\"rollback_to\":\"t\",\"modules_plan\":[{\"live_software\":\"/sw/1\"}]}"),
        try parse(a, "{\"run_id\":\"old\",\"state\":\"complete\",\"completed_at\":0,\"landed_stopped\":true,\"modules_plan\":[{\"live_software\":\"/sw/z\"}]}"),
        try parse(a, "{\"run_id\":\"z\",\"state\":\"complete\",\"completed_at\":1,\"modules_plan\":[{\"live_software\":\"/sw/z\"}]}"),
        try parse(a, "{\"run_id\":\"q\",\"state\":\"rolling_back\",\"rollback_to\":\"z\"}"),
        try parse(a, "{\"run_id\":\"g\",\"state\":\"complete\",\"completed_at\":3,\"landed_stopped\":true,\"modules_plan\":[{\"live_software\":\"/sw/other\"}]}"),
        try parse(a, "{\"run_id\":\"h\",\"state\":\"complete\",\"completed_at\":1,\"landed_stopped\":true,\"modules_plan\":[{\"live_software\":\"/sw/h\"}]}"),
        try parse(a, "{\"run_id\":\"p\",\"state\":\"rolling_back\",\"rollback_to\":\"h\"}"),
    };
    const runs = [_][]const u8{ "t", "c", "b", "old", "z", "q", "g", "h", "p" };
    const rows = select(&c, "/st", &runs, &journals);
    const landed = "intervention: the run stops for intervention and keeps the landed names";
    try t.expectEqual(@as(usize, 7), rows.len);
    try t.expectEqualStrings(landed, rows[0].command);
    try t.expectEqualStrings(landed, rows[1].command);
    try t.expectEqualStrings("eb-staged-rebuild rollback --state-root /st --to z", rows[3].command);
    try t.expectEqualStrings(landed, rows[4].command);
    try t.expectEqualStrings(landed, rows[5].command);
    try t.expectEqualStrings("eb-staged-rebuild rollback --state-root /st --to h", rows[6].command);
}

test "stateOf reads each journal state and nothing else" {
    const t = std.testing;
    try t.expectEqual(State.rolling_back, stateOf("rolling_back"));
    try t.expectEqual(State.retired, stateOf("retired"));
    try t.expectEqual(State.unknown, stateOf(""));
    try t.expectEqual(State.unknown, stateOf("done"));
    try t.expectEqual(State.unknown, stateOf("Complete"));
}

test "commandLine quotes words and keeps a leading dash from reading as an option" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const j = try parse(a, "{\"rollback_to\":\"r0\",\"module_path\":\"/m/it's here\"}");
    const t = std.testing;
    try t.expectEqualStrings("eb-staged-rebuild resume --state-root /st r1", commandLine(a, .resume_run, "/st", "r1", j));
    try t.expectEqualStrings("eb-staged-rebuild rollback --state-root '/my st' r1", commandLine(a, .rollback_run, "/my st", "r1", j));
    try t.expectEqualStrings("eb-staged-rebuild rollback --state-root /st --to r0", commandLine(a, .rollback_to, "/st", "r1", j));
    try t.expectEqualStrings("eb-staged-rebuild retire --state-root /st --module-file '/m/it'\\''s here'", commandLine(a, .retire_again, "/st", "r1", j));
    try t.expectEqualStrings("eb-staged-rebuild resume --state-root=-st -- -r1", commandLine(a, .resume_run, "-st", "-r1", j));
    var empty: std.ArrayList(u8) = .empty;
    appendWord(a, &empty, "");
    try t.expectEqualStrings("''", empty.items);
}

test "select keeps the unfinished journals in order" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var empty_env: [1:null]?[*:0]const u8 = .{null};
    var c: admin.Ctx = .{ .a = a, .env = .{ .envp = &empty_env }, .pause = .{ .env = .{ .envp = &empty_env } } };
    const journals = [_]Py{
        try parse(a, "{\"run_id\":\"a\",\"state\":\"failed\"}"),
        try parse(a, "{\"run_id\":\"b\",\"state\":\"complete\",\"modules_plan\":[{\"live_software\":\"/x/1\",\"retired\":\"/elsewhere\",\"status\":\"published\"}]}"),
        try parse(a, "{\"run_id\":\"c\",\"state\":\"complete\",\"modules_plan\":[{\"live_software\":\"/x/1\",\"retired\":\"/x/.1.c\",\"status\":\"restoring\"}]}"),
        try parse(a, "{\"run_id\":\"d\",\"state\":\"rolled_back\"}"),
        try parse(a, "{\"run_id\":\"e\",\"kind\":\"retire\",\"state\":\"retiring\",\"module_path\":\"/m/x\",\"ledger_config\":\"/l.json\",\"ledger_policy\":{}}"),
        try parse(a, "{\"run_id\":\"f\",\"kind\":\"forward\",\"state\":\"created\",\"software\":\"/s\",\"modules\":\"/m\",\"module\":\"x/1\",\"new_target\":\"/t\",\"module_file\":\"/m/x/1.lua\",\"reason\":\"moved on\"}"),
        try parse(a, "{\"run_id\":\"g\",\"state\":7}"),
    };
    const runs = [_][]const u8{ "a", "b", "c", "d", "e", "f", "g" };
    const rows = select(&c, "/st", &runs, &journals);
    try std.testing.expectEqual(@as(usize, 4), rows.len);
    try std.testing.expectEqualStrings("eb-staged-rebuild resume --state-root /st a", rows[0].command);
    try std.testing.expectEqualStrings("eb-staged-rebuild rollback --state-root /st c", rows[1].command);
    try std.testing.expectEqualStrings("eb-staged-rebuild retire --state-root /st --module-file /m/x", rows[2].command);
    try std.testing.expectEqualStrings("eb-staged-rebuild forward --state-root /st --software /s --modules /m --module x/1 --to /t --module-file /m/x/1.lua --reason 'moved on'", rows[3].command);
    try std.testing.expectEqualStrings("  next: eb-staged-rebuild resume --state-root /st a\n", nextLine(a, rows[0]));
}
