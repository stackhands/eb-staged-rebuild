//! The generations of each install path: its live tree and the hidden trees
//! beside it, as generations.py finds and prints them.
//!
//! A publication swaps the staged tree in and keeps the tree it replaced at
//! the run's hidden sibling (`.<version>.<run-id>`); a rollback swaps them
//! back and keeps the rolled-back tree there. Each tree names the run that
//! published it in its run marker. A tree without a marker predates
//! eb-staged-rebuild. A staged tree that was never published is not a
//! generation. Journal entries without the paths this needs are skipped.
//! `list --unpublished` lists each staged tree a run left under
//! `generations/` and that `list` leaves out.
//! That read leaves the state root unchanged.
const std = @import("std");
const common = @import("zig_common");
const oom = @import("oom.zig").oom;
const pyfmt = @import("pyfmt.zig");
const admin = @import("admin.zig");
const main_mod = @import("main.zig");
const run_mod = @import("run.zig");
const modulefile = @import("modulefile.zig");

const json = common.json;
const Allocator = std.mem.Allocator;
const Py = json.Py;

const checks = [_][]const u8{ "elf", "references", "modules", "access" };

/// One generation on disk: where the tree is, the run its marker names, its
/// state, when that run published it, and the verify record of that run.
pub const Row = struct {
    path: []const u8,
    run: ?[]const u8,
    state: []const u8,
    published_at: ?f64,
    verify: ?Py,
};

/// One install path, relative to the software tree and absolute, with its
/// generations: the live tree first, then the newest first.
pub const Group = struct { install: []const u8, live: []const u8, rows: []const Row };

/// One install path the journals name: relative to the software tree, and the
/// hidden siblings they record for it.
pub const Entry = struct { install: []const u8, hidden: std.ArrayList([]const u8) };

fn text(v: ?Py) ?[]const u8 {
    const s = admin.str(v) orelse return null;
    return if (s.len > 0) s else null;
}

fn number(v: ?Py) ?f64 {
    const x = v orelse return null;
    return switch (x) {
        .int => |n| @floatFromInt(n),
        .float => |f| f,
        else => null,
    };
}

fn published(state: ?[]const u8) ?[]const u8 {
    const s = state orelse return null;
    if (std.mem.eql(u8, s, "complete")) return "replaced";
    if (std.mem.eql(u8, s, "rolled_back")) return "rolled back";
    if (std.mem.eql(u8, s, "rolling_back")) return "rolling back";
    return null;
}

fn plan(a: Allocator, j: Py) []const Py {
    const v = pyfmt.get(j, "modules_plan") orelse return &.{};
    if (v != .list) return &.{};
    var out: std.ArrayList(Py) = .empty;
    for (v.list) |m| if (m == .dict) out.append(a, m) catch oom();
    return out.items;
}

const Paths = struct { live: []const u8, retired: []const u8 };

/// A plan entry's live path and hidden sibling, or null when it lacks either.
fn paths(a: Allocator, m: Py) ?Paths {
    const live = text(pyfmt.get(m, "live_software")) orelse return null;
    const retired = text(pyfmt.get(m, "retired")) orelse return null;
    return .{ .live = admin.abspath(a, live), .retired = admin.abspath(a, retired) };
}

fn isRun(j: Py) bool {
    return !admin.eqlStr(pyfmt.get(j, "kind"), "retire") and !admin.eqlStr(pyfmt.get(j, "kind"), "forward") and text(pyfmt.get(j, "software")) != null;
}

fn module(a: Allocator, j: Py, live: []const u8) ?Py {
    for (plan(a, j)) |m| if (paths(a, m)) |p| if (std.mem.eql(u8, p.live, live)) return m;
    return null;
}

/// Each install path the run journals name, with the hidden siblings they
/// record for it, in journal order.
pub fn installPaths(a: Allocator, journals: []const Py) std.StringArrayHashMapUnmanaged(Entry) {
    var found: std.StringArrayHashMapUnmanaged(Entry) = .empty;
    for (journals) |j| {
        if (!isRun(j)) continue;
        for (plan(a, j)) |m| {
            const p = paths(a, m) orelse continue;
            const got = found.getOrPut(a, p.live) catch oom();
            if (!got.found_existing) {
                const software = admin.abspath(a, text(pyfmt.get(j, "software")).?);
                got.value_ptr.* = .{ .install = modulefile.relpath(a, p.live, software), .hidden = .empty };
            }
            var seen = false;
            for (got.value_ptr.hidden.items) |h| seen = seen or std.mem.eql(u8, h, p.retired);
            if (!seen) got.value_ptr.hidden.append(a, p.retired) catch oom();
        }
    }
    return found;
}

fn rowLess(_: void, x: Row, y: Row) bool {
    const xl = !std.mem.eql(u8, x.state, "live");
    const yl = !std.mem.eql(u8, y.state, "live");
    if (xl != yl) return !xl;
    if ((x.published_at == null) != (y.published_at == null)) return x.published_at != null;
    const xp = x.published_at orelse 0;
    const yp = y.published_at orelse 0;
    if (xp != yp) return xp > yp;
    return json.pyTextLess(x.path, y.path);
}

const Keyed = struct { live: []const u8, entry: Entry };

fn groupLess(_: void, x: Keyed, y: Keyed) bool {
    if (!std.mem.eql(u8, x.entry.install, y.entry.install)) return json.pyTextLess(x.entry.install, y.entry.install);
    return json.pyTextLess(x.live, y.live);
}

/// Install paths by name, each with its generations on disk: the live tree,
/// then newest first.
pub fn collect(a: Allocator, journals: []const Py) []const Group {
    var runs: std.StringHashMapUnmanaged(Py) = .empty;
    for (journals) |j| {
        if (!isRun(j)) continue;
        const id = text(pyfmt.get(j, "run_id")) orelse continue;
        runs.put(a, id, j) catch oom();
    }
    const installs = installPaths(a, journals);
    var keyed: std.ArrayList(Keyed) = .empty;
    for (installs.keys(), installs.values()) |live, entry| keyed.append(a, .{ .live = live, .entry = entry }) catch oom();
    std.mem.sort(Keyed, keyed.items, {}, groupLess);
    var found: std.ArrayList(Group) = .empty;
    for (keyed.items) |k| {
        var rows: std.ArrayList(Row) = .empty;
        var candidates: std.ArrayList([]const u8) = .empty;
        candidates.append(a, k.live) catch oom();
        candidates.appendSlice(a, k.entry.hidden.items) catch oom();
        for (candidates.items) |path| {
            if (!std.mem.eql(u8, main_mod.lstatKind(path), "dir")) continue;
            const stamp = run_mod.treeRunId(a, path);
            const run: ?[]const u8 = if (stamp != null and stamp.?.len > 0) stamp else null;
            const source: ?Py = if (run) |r| runs.get(r) else null;
            const mod: ?Py = if (source) |s| module(a, s, k.live) else null;
            const when: ?f64 = if (mod) |m| number(pyfmt.get(m, "published_at")) else null;
            var state: []const u8 = undefined;
            if (std.mem.eql(u8, path, k.live)) {
                state = "live";
            } else if (run == null) {
                state = "original";
            } else if (mod == null) {
                state = "unknown";
            } else if (published(text(pyfmt.get(source.?, "state")))) |s| {
                if (when == null) continue;
                state = s;
            } else continue;
            rows.append(a, .{
                .path = path,
                .run = run,
                .state = state,
                .published_at = when,
                .verify = if (source) |s| pyfmt.get(s, "verify") else null,
            }) catch oom();
        }
        std.mem.sort(Row, rows.items, {}, rowLess);
        found.append(a, .{ .install = k.entry.install, .live = k.live, .rows = rows.items }) catch oom();
    }
    return found.items;
}

/// The source run's verify result: pass, fail or forced, with its problem
/// count.
pub fn verifyText(a: Allocator, record: ?Py) []const u8 {
    const r = record orelse return "-";
    if (r != .dict or r.dict.len == 0) return "-";
    const c = pyfmt.get(r, "checks");
    if (admin.eqlStr(pyfmt.get(r, "result"), "pass")) {
        var skipped: std.ArrayList([]const u8) = .empty;
        if (c != null and c.? == .dict) for (checks) |name| if (pyfmt.get(c.?, name)) |v| if (v == .null) skipped.append(a, name) catch oom();
        if (skipped.items.len == 0) return "pass";
        return a.print("pass ({s} skipped)", .{std.mem.join(a, ", ", skipped.items) catch oom()}) catch oom();
    }
    var problems: i64 = 0;
    if (c != null and c.? == .dict) for (checks) |name| {
        if (pyfmt.get(c.?, name)) |v| if (v == .int) {
            problems += v.int;
        };
    };
    const noun = if (problems == 1) "problem" else "problems";
    const forced = pyfmt.get(r, "forced");
    const word = if (forced != null and forced.? == .bool and forced.?.bool) "forced" else "fail";
    return a.print("{s} ({d} {s})", .{ word, problems, noun }) catch oom();
}

fn iso(a: Allocator, when: ?f64) []const u8 {
    return if (when) |w| admin.gmtimeStamp(a, w, true) else "-";
}

/// The published time as `print` writes it, or `-` when there is none.
pub fn isoText(a: Allocator, when: ?f64) []const u8 {
    return iso(a, when);
}

/// One generation line of `print`, without its newline.
pub fn rowLine(a: Allocator, row: Row) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    out.print(a, "  {s:<12} {s:<20}  {s}  verify {s}", .{ row.state, iso(a, row.published_at), row.run orelse "-", verifyText(a, row.verify) }) catch oom();
    if (!std.mem.eql(u8, row.state, "live")) out.print(a, "  {s}", .{row.path}) catch oom();
    return out.items;
}

/// One line of `printUnpublished`, without its newline.
pub fn unpublishedLine(a: Allocator, row: Unpublished) []const u8 {
    return a.print("{s:<12} {s}  {s}", .{ row.state, row.run, row.path }) catch oom();
}

/// The lines `list` prints, as generations.py's format_generations prints
/// them: each install path, then one line for each of its generations.
pub fn print(a: Allocator, found: []const Group) []const u8 {
    if (found.len == 0) return "no generations\n";
    var out: std.ArrayList(u8) = .empty;
    for (found) |g| {
        out.print(a, "{s}  {s}\n", .{ g.install, g.live }) catch oom();
        for (g.rows) |row| {
            out.appendSlice(a, rowLine(a, row)) catch oom();
            out.append(a, '\n') catch oom();
        }
    }
    return out.items;
}

/// A generation a run left at `<state-root>/generations/<run-id>` and that
/// `list` leaves out because the run never published it.
pub const Unpublished = struct {
    run: []const u8,
    state: []const u8,
    path: []const u8,
};

fn publishedState(state: []const u8) bool {
    return std.mem.eql(u8, state, "complete") or
        std.mem.eql(u8, state, "rolled_back") or
        std.mem.eql(u8, state, "rolling_back");
}

fn unpublishedLess(_: void, x: Unpublished, y: Unpublished) bool {
    return json.pyTextLess(x.run, y.run);
}

/// Generations under `generations/` that `list` leaves out.
/// A run counts when its journal is a rebuild, its run id is one plain path
/// component, its state is not `complete`, `rolled_back` or `rolling_back`,
/// and `<state-root>/generations/<run-id>` is a real directory.
/// The path is that directory made absolute.
/// The rows are sorted by run id as text.
/// The read takes no lock and leaves the state root unchanged.
pub fn unpublished(a: Allocator, state_root: []const u8, journals: []const Py) []const Unpublished {
    const root = admin.abspath(a, state_root);
    var rows: std.ArrayList(Unpublished) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (journals) |j| {
        if (!isRun(j)) continue;
        const state = text(pyfmt.get(j, "state")) orelse continue;
        if (publishedState(state)) continue;
        const id = text(pyfmt.get(j, "run_id")) orelse continue;
        if (!admin.plainRunId(id)) continue;
        if (seen.contains(id)) continue;
        const path = std.fs.path.join(a, &.{ root, "generations", id }) catch oom();
        if (!std.mem.eql(u8, main_mod.lstatKind(path), "dir")) continue;
        seen.put(a, id, {}) catch oom();
        rows.append(a, .{ .run = id, .state = state, .path = path }) catch oom();
    }
    std.mem.sort(Unpublished, rows.items, {}, unpublishedLess);
    return rows.items;
}

/// The lines `list --unpublished` prints.
/// Each line is the journal state, left-aligned in a field of 12 columns,
/// then one space, the run id, two spaces, and the absolute path.
/// An empty list prints `no unpublished generations`.
pub fn printUnpublished(a: Allocator, rows: []const Unpublished) []const u8 {
    if (rows.len == 0) return "no unpublished generations\n";
    var out: std.ArrayList(u8) = .empty;
    for (rows) |row| {
        out.appendSlice(a, unpublishedLine(a, row)) catch oom();
        out.append(a, '\n') catch oom();
    }
    return out.items;
}

/// The JSON document `list --unpublished --json` prints.
/// It has `generations`, and each object has `path`, `run_id` and `state`.
pub fn unpublishedDocument(a: Allocator, rows: []const Unpublished) Py {
    var gens: std.ArrayList(Py) = .empty;
    for (rows) |row| {
        var obj: std.ArrayList(Py.Entry) = .empty;
        obj.append(a, .{ .key = "path", .value = Py.s(row.path) }) catch oom();
        obj.append(a, .{ .key = "run_id", .value = Py.s(row.run) }) catch oom();
        obj.append(a, .{ .key = "state", .value = Py.s(row.state) }) catch oom();
        gens.append(a, .{ .dict = obj.items }) catch oom();
    }
    var top: std.ArrayList(Py.Entry) = .empty;
    top.append(a, .{ .key = "generations", .value = .{ .list = gens.items } }) catch oom();
    return .{ .dict = top.items };
}

fn mkdirOne(path: []const u8) !void {
    var zb: [common.sys.path_max:0]u8 = undefined;
    const rc = std.os.linux.mkdirat(common.fsx.cwd, (try common.sys.z(&zb, path)).ptr, 0o755);
    if (std.os.linux.errno(rc) == .SUCCESS or std.os.linux.errno(rc) == .EXIST) return;
    return error.MakeDir;
}

fn writeJournal(a: Allocator, root: []const u8, dir: []const u8, body: []const u8) !void {
    try admin.makeRunDir(a, root, dir);
    const path = try std.fs.path.join(a, &.{ root, "runs", dir, "journal.json" });
    const fd = try common.sys.openat(common.fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    defer common.sys.close(fd);
    try common.sys.writeAll(fd, body);
}

fn generationDir(a: Allocator, root: []const u8, run: []const u8) ![]u8 {
    const parent = try std.fs.path.join(a, &.{ root, "generations" });
    const path = try std.fs.path.join(a, &.{ parent, run });
    try mkdirOne(parent);
    try mkdirOne(path);
    return path;
}

fn nameLess(_: void, x: []const u8, y: []const u8) bool {
    return json.pyTextLess(x, y);
}

fn readRegular(a: Allocator, path: []const u8) ![]u8 {
    const fd = common.sys.openat(common.fsx.cwd, path, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .CLOEXEC = true }, 0) catch return error.Unreadable;
    defer common.sys.close(fd);
    return common.fsx.readAll(a, fd, 1 << 20);
}

fn readLinkPath(a: Allocator, path: []const u8) ![]u8 {
    var path_z: [common.sys.path_max:0]u8 = undefined;
    var buf: [common.sys.path_max]u8 = undefined;
    const z = common.sys.z(&path_z, path) catch return error.Unreadable;
    const n = common.sys.call(std.os.linux.readlinkat, .{ common.fsx.cwd, z.ptr, &buf, buf.len }) catch return error.Unreadable;
    return a.dupe(u8, buf[0..n]);
}

// A read can update atime without moving ctime, so the record leaves atime out.
// An idempotent chmod to 0600 moves ctime and leaves mode and mtime unchanged,
// so the record keeps ctime.
fn stateText(a: Allocator, root: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try writeTree(a, root, "", &out);
    return out.items;
}

fn appendStateMeta(a: Allocator, out: *std.ArrayList(u8), path: []const u8) !void {
    const flags = std.os.linux.AT.SYMLINK_NOFOLLOW | std.os.linux.AT.NO_AUTOMOUNT | std.os.linux.AT.STATX_DONT_SYNC;
    const st = try common.fsx.statAtFlags(common.fsx.cwd, path, flags, common.fsx.default_statx_mask);
    try out.print(a, "{x} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d}\n", .{
        st.mode, st.nlink, st.uid, st.gid, st.size, st.ino, st.dev, st.mtime.sec, st.mtime.nsec, st.ctime.sec, st.ctime.nsec,
    });
}

fn writeTree(a: Allocator, root: []const u8, rel: []const u8, out: *std.ArrayList(u8)) !void {
    const path = if (rel.len == 0) root else try std.fs.path.join(a, &.{ root, rel });
    const kind = main_mod.lstatKind(path);
    try out.print(a, "{s} {s}\n", .{ kind, rel });
    if (!std.mem.eql(u8, kind, "missing")) try appendStateMeta(a, out, path);
    if (std.mem.eql(u8, kind, "file")) {
        const body = try readRegular(a, path);
        try out.print(a, "{d}\n", .{body.len});
        try out.appendSlice(a, body);
        try out.append(a, '\n');
        return;
    }
    if (std.mem.eql(u8, kind, "symlink")) {
        try out.print(a, "{s}\n", .{try readLinkPath(a, path)});
        return;
    }
    if (!std.mem.eql(u8, kind, "dir")) return;
    const fd = common.sys.openat(common.fsx.cwd, path, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0) catch return error.Unreadable;
    defer common.sys.close(fd);
    var names: std.ArrayList([]const u8) = .empty;
    var dir_buf: [64 * 1024]u8 align(8) = undefined;
    var it = common.fsx.DirIter.initBorrowed(fd, &dir_buf);
    defer it.deinit(a);
    while (try it.next()) |e| {
        if (e.name.len == 0 or std.mem.eql(u8, e.name, ".") or std.mem.eql(u8, e.name, "..")) continue;
        try names.append(a, try a.dupe(u8, e.name));
    }
    std.mem.sort([]const u8, names.items, {}, nameLess);
    for (names.items) |name| {
        const child = if (rel.len == 0) name else try std.fs.path.join(a, &.{ rel, name });
        try writeTree(a, root, child, out);
    }
}

test "unpublished lists each generation list leaves out" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try @import("scratch_test.zig").alloc(a, "esr-unpublished");
    defer common.fsx.deleteTree(a, common.fsx.cwd, root) catch {};

    const cases = [_]struct { run: []const u8, state: []const u8, dir: bool }{
        .{ .run = "r10", .state = "built", .dir = true },
        .{ .run = "r2", .state = "failed", .dir = true },
        .{ .run = "r3", .state = "publishing", .dir = true },
        .{ .run = "r4", .state = "created", .dir = true },
        .{ .run = "r5", .state = "building", .dir = true },
        .{ .run = "done", .state = "complete", .dir = true },
        .{ .run = "back", .state = "rolled_back", .dir = true },
        .{ .run = "mid", .state = "rolling_back", .dir = true },
        .{ .run = "gone", .state = "failed", .dir = false },
    };
    for (cases) |case| {
        const body = try std.fmt.allocPrint(a, "{{\"schema\":2,\"run_id\":\"{s}\",\"state\":\"{s}\",\"software\":\"/sw\"}}\n", .{ case.run, case.state });
        try writeJournal(a, root, case.run, body);
        if (case.dir) _ = try generationDir(a, root, case.run);
    }
    try writeJournal(a, root, "ret", "{\"schema\":2,\"kind\":\"retire\",\"run_id\":\"ret\",\"state\":\"retired\",\"software\":\"/sw\"}\n");
    _ = try generationDir(a, root, "ret");
    try writeJournal(a, root, "fwd", "{\"schema\":2,\"kind\":\"forward\",\"run_id\":\"fwd\",\"state\":\"failed\",\"software\":\"/sw\"}\n");
    _ = try generationDir(a, root, "fwd");
    try writeJournal(a, root, "bad", "{\"schema\":2,\"run_id\":\"a/b\",\"state\":\"failed\",\"software\":\"/sw\"}\n");
    _ = try generationDir(a, root, "bad");
    try writeJournal(a, root, "link", "{\"schema\":2,\"run_id\":\"link\",\"state\":\"failed\",\"software\":\"/sw\"}\n");
    const parent = try std.fs.path.join(a, &.{ root, "generations" });
    const link = try std.fs.path.join(a, &.{ parent, "link" });
    var target_z: [common.sys.path_max:0]u8 = undefined;
    var link_z: [common.sys.path_max:0]u8 = undefined;
    const rc = std.os.linux.symlinkat((try common.sys.z(&target_z, parent)).ptr, common.fsx.cwd, (try common.sys.z(&link_z, link)).ptr);
    try std.testing.expect(std.os.linux.errno(rc) == .SUCCESS);

    const rows = unpublished(a, root, main_mod.listJournals(a, root));
    try std.testing.expectEqual(@as(usize, 5), rows.len);
    const want = [_][]const u8{ "r10", "r2", "r3", "r4", "r5" };
    const states = [_][]const u8{ "built", "failed", "publishing", "created", "building" };
    for (want, states, rows) |run, state, row| {
        try std.testing.expectEqualStrings(run, row.run);
        try std.testing.expectEqualStrings(state, row.state);
        const path = try std.fs.path.join(a, &.{ root, "generations", run });
        try std.testing.expectEqualStrings(path, row.path);
        try std.testing.expect(std.mem.indexOf(u8, print(a, collect(a, main_mod.listJournals(a, root))), path) == null);
    }
    const text_out = printUnpublished(a, rows);
    const first = try std.fmt.allocPrint(a, "built        r10  {s}\n", .{rows[0].path});
    try std.testing.expect(std.mem.startsWith(u8, text_out, first));
    try std.testing.expect(std.fs.path.isAbsolute(rows[0].path));
    try std.testing.expect(std.mem.indexOf(u8, text_out, "done") == null);
    try std.testing.expect(std.mem.indexOf(u8, text_out, "link") == null);
    try std.testing.expectEqualStrings("no unpublished generations\n", printUnpublished(a, &.{}));

    const doc = try json.dumps(a, unpublishedDocument(a, rows[0..1]), 2, true);
    const path = rows[0].path;
    const expect = try std.fmt.allocPrint(a,
        \\{{
        \\  "generations": [
        \\    {{
        \\      "path": "{s}",
        \\      "run_id": "r10",
        \\      "state": "built"
        \\    }}
        \\  ]
        \\}}
    , .{path});
    try std.testing.expectEqualStrings(expect, doc);

    // admin.abspath resolves against the working directory without following links,
    // so the relative root sits under that directory.
    const rel = try std.fmt.allocPrint(a, ".zig-cache/esr-unpublished-rel-{d}", .{std.os.linux.getpid()});
    try mkdirOne(".zig-cache");
    common.fsx.deleteTree(a, common.fsx.cwd, rel) catch {};
    defer common.fsx.deleteTree(a, common.fsx.cwd, rel) catch {};
    try writeJournal(a, rel, "r10", "{\"schema\":2,\"run_id\":\"r10\",\"state\":\"built\",\"software\":\"/sw\"}\n");
    _ = try generationDir(a, rel, "r10");
    try std.testing.expect(!std.fs.path.isAbsolute(rel));
    const rel_rows = unpublished(a, rel, main_mod.listJournals(a, rel));
    try std.testing.expectEqual(@as(usize, 1), rel_rows.len);
    try std.testing.expectEqualStrings("r10", rel_rows[0].run);
    try std.testing.expectEqualStrings("built", rel_rows[0].state);
    const rel_path = try std.fs.path.join(a, &.{ admin.abspath(a, rel), "generations", "r10" });
    try std.testing.expectEqualStrings(rel_path, rel_rows[0].path);
    try std.testing.expect(std.fs.path.isAbsolute(rel_rows[0].path));
    const rel_text = printUnpublished(a, rel_rows);
    const rel_line = try std.fmt.allocPrint(a, "built        r10  {s}\n", .{rel_path});
    try std.testing.expectEqualStrings(rel_line, rel_text);
}

test "unpublished leaves the state root unchanged" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try @import("scratch_test.zig").alloc(a, "esr-unpublished-root");
    defer common.fsx.deleteTree(a, common.fsx.cwd, root) catch {};

    try writeJournal(a, root, "r10", "{\"schema\":2,\"run_id\":\"r10\",\"state\":\"built\",\"software\":\"/sw\"}\n");
    const gen = try generationDir(a, root, "r10");
    const payload = try std.fs.path.join(a, &.{ gen, "PAYLOAD" });
    const fd = try common.sys.openat(common.fsx.cwd, payload, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    try common.sys.writeAll(fd, "staged\n");
    common.sys.close(fd);
    try writeJournal(a, root, "done", "{\"schema\":2,\"run_id\":\"done\",\"state\":\"complete\",\"software\":\"/sw\"}\n");
    _ = try generationDir(a, root, "done");
    const parent = try std.fs.path.join(a, &.{ root, "generations" });
    const link = try std.fs.path.join(a, &.{ parent, "link" });
    var target_z: [common.sys.path_max:0]u8 = undefined;
    var link_z: [common.sys.path_max:0]u8 = undefined;
    const rc = std.os.linux.symlinkat((try common.sys.z(&target_z, parent)).ptr, common.fsx.cwd, (try common.sys.z(&link_z, link)).ptr);
    try std.testing.expect(std.os.linux.errno(rc) == .SUCCESS);

    const before = try stateText(a, root);
    const rows = unpublished(a, root, main_mod.listJournals(a, root));
    _ = printUnpublished(a, rows);
    _ = unpublishedDocument(a, rows);
    const after = try stateText(a, root);
    try std.testing.expectEqualStrings(before, after);
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expectEqualStrings("r10", rows[0].run);
}
