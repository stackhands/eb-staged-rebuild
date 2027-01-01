//! Publication to an eb-stack ledger: the configuration, one record per
//! published module file, a durable per-run outbox delivered in order, and
//! the bounded `eb-stack ledger append` (and `verify`) whose receipt is
//! checked against the head file it wrote and the log line it names. A
//! record without a receipt stays pending with the same bytes and event id,
//! so a retry is acknowledged once.
const std = @import("std");
const oom = @import("oom.zig").oom;
const pathwalk = @import("pathwalk.zig");
const linux = std.os.linux;
const common = @import("zig_common");
const main_mod = @import("main.zig");
const admin = @import("admin.zig");
const modulefile = @import("modulefile.zig");
const pyfmt = @import("pyfmt.zig");

const sys = common.sys;
const fsx = common.fsx;
const json = common.json;
const atomic = common.atomic;
const Allocator = std.mem.Allocator;
const Py = json.Py;

/// The exit status of a run whose required ledger records are still
/// pending.
pub const pending_exit: u8 = 75;
const output_limit = 64 * 1024;

/// Refused or NeedsIntervention, with the reason in the caller's `why`, or
/// out of memory.
pub const Error = error{ Refused, NeedsIntervention, OutOfMemory };

fn s(v: ?Py) []const u8 {
    const x = v orelse return "";
    return if (x == .str) x.str else "";
}

fn dictSet(a: Allocator, d: Py, key: []const u8, value: Py) Py {
    var out: std.ArrayList(Py.Entry) = .empty;
    var found = false;
    if (d == .dict) for (d.dict) |e| {
        if (std.mem.eql(u8, e.key, key)) {
            out.append(a, .{ .key = e.key, .value = value }) catch oom();
            found = true;
        } else out.append(a, e) catch oom();
    };
    if (!found) out.append(a, .{ .key = key, .value = value }) catch oom();
    return .{ .dict = out.items };
}

/// json.dumps(v, sort_keys=sort) with the default ", " and ": " separators
/// and no newlines.
pub fn dumpsInline(a: Allocator, v: Py, sort: bool) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try inline_(a, &out, v, sort);
    return out.items;
}

fn inline_(a: Allocator, out: *std.ArrayList(u8), v: Py, sort: bool) Allocator.Error!void {
    switch (v) {
        .list => |items| {
            try out.append(a, '[');
            for (items, 0..) |it, i| {
                if (i > 0) try out.appendSlice(a, ", ");
                try inline_(a, out, it, sort);
            }
            try out.append(a, ']');
        },
        .dict => |entries| {
            const e2 = try a.dupe(Py.Entry, entries);
            if (sort) std.mem.sort(Py.Entry, e2, {}, struct {
                fn lt(_: void, x: Py.Entry, y: Py.Entry) bool {
                    return json.pyTextLess(x.key, y.key);
                }
            }.lt);
            try out.append(a, '{');
            for (e2, 0..) |e, i| {
                if (i > 0) try out.appendSlice(a, ", ");
                try json.writeCacheString(out, a, e.key);
                try out.appendSlice(a, ": ");
                try inline_(a, out, e.value, sort);
            }
            try out.append(a, '}');
        },
        else => try out.appendSlice(a, try json.dumps(a, v, 0, false)),
    }
}

// ---- configuration --------------------------------------------------------

const fields = [_][]const u8{ "actor", "stack", "target" };
const actions = [_][]const u8{ "install", "rebuild-inplace", "rebuild-bump" };

fn mapConfigOpenError(err: anyerror) anyerror {
    return switch (err) {
        error.IsDir, error.NotRegularFile => error.InvalidArgument,
        else => err,
    };
}

/// load_config: the ledger configuration with its defaults and "path".
pub fn loadConfig(a: Allocator, path_in: []const u8, why: *[]const u8) Error!Py {
    const path = admin.abspath(a, path_in);
    const f = pathwalk.openFile(path, true) catch |err| {
        const mapped = mapConfigOpenError(err);
        why.* = try a.print("cannot read ledger config {s}: {s}", .{ path, main_mod.osError(a, mapped, path) });
        return error.Refused;
    };
    defer sys.close(f.fd);
    const raw = fsx.readAll(a, f.fd, 16 << 20) catch {
        why.* = try a.print("cannot read ledger config {s}: read error", .{path});
        return error.Refused;
    };
    const parsed = json.parse(a, raw) catch {
        why.* = try a.print("cannot read ledger config {s}: not valid JSON", .{path});
        return error.Refused;
    };
    var config = json.toPy(a, parsed) catch {
        why.* = try a.print("cannot read ledger config {s}: not valid JSON", .{path});
        return error.Refused;
    };
    if (config != .dict) {
        why.* = try a.print("ledger config {s} is not a JSON object", .{path});
        return error.Refused;
    }
    const delegated = pyfmt.get(config, "submitter") != null;
    if (delegated and pyfmt.get(config, "key") != null) {
        why.* = "ledger config submitter and key are mutually exclusive";
        return error.Refused;
    }
    const writer: []const u8 = if (delegated) "submitter" else "key";
    for ([_][]const u8{ "eb_stack", "log", writer, "head" }) |k| {
        const path_arg = s(pyfmt.get(config, k));
        if (!absoluteArgument(path_arg)) {
            why.* = try a.print("ledger config {s} must be an absolute path", .{k});
            return error.Refused;
        }
    }
    if (pyfmt.get(config, "public_key")) |pk| if (pk != .null) {
        var b: std.ArrayList(u8) = .empty;
        try pyfmt.str(&b, a, pk);
        if (b.items.len == 0 or b.items[0] != '/') {
            why.* = "ledger config public_key must be an absolute path";
            return error.Refused;
        }
    };
    for (fields) |k| {
        const v = pyfmt.get(config, k);
        if (v == null or v.? != .str or v.?.str.len == 0) {
            why.* = try a.print("ledger config {s} must be a non-empty string", .{k});
            return error.Refused;
        }
    }
    if (pyfmt.get(config, "action") == null) config = dictSet(a, config, "action", Py.s("rebuild-inplace"));
    const act = pyfmt.get(config, "action").?;
    var ok_action = false;
    if (act == .str) for (actions) |x| if (std.mem.eql(u8, x, act.str)) {
        ok_action = true;
    };
    if (!ok_action) {
        why.* = "ledger config action must be one of install, rebuild-inplace, rebuild-bump";
        return error.Refused;
    }
    if (pyfmt.get(config, "required") == null) config = dictSet(a, config, "required", .{ .bool = true });
    if (pyfmt.get(config, "required").? != .bool) {
        why.* = "ledger config required must be true or false";
        return error.Refused;
    }
    if (delegated) {
        if (!absoluteArgument(s(pyfmt.get(config, "public_key")))) {
            why.* = "ledger config submitter requires an absolute public_key";
            return error.Refused;
        }
        const origin = s(pyfmt.get(config, "origin"));
        if (origin.len == 0 or std.mem.findAny(u8, origin, "\x00\r\n") != null) {
            why.* = "ledger config submitter requires an origin";
            return error.Refused;
        }
        if (!pyfmt.get(config, "required").?.bool) {
            why.* = "ledger config submitter requires acknowledged publication";
            return error.Refused;
        }
    }
    if (pyfmt.get(config, "timeout") == null) config = dictSet(a, config, "timeout", .{ .int = 120 });
    const t = pyfmt.get(config, "timeout").?;
    if (!isPositiveTimeout(t)) {
        why.* = "ledger config timeout must be a positive number of seconds";
        return error.Refused;
    }
    config = dictSet(a, config, "path", Py.s(path));
    return config;
}

fn absoluteArgument(value: []const u8) bool {
    return value.len > 0 and value[0] == '/' and std.mem.indexOfScalar(u8, value, 0) == null;
}

fn isPositiveTimeout(t: Py) bool {
    return switch (t) {
        .int => |n| n > 0,
        .float => |x| std.math.isFinite(x) and x > 0,
        else => false,
    };
}

/// Whether two values dump to the same sorted JSON.
pub fn sameValue(a: Allocator, x: Py, y: Py) bool {
    const dx = json.dumps(a, x, 0, true) catch return false;
    const dy = json.dumps(a, y, 0, true) catch return false;
    return std.mem.eql(u8, dx, dy);
}

fn timeoutSeconds(config: Py) f64 {
    return switch (pyfmt.get(config, "timeout") orelse Py{ .int = 120 }) {
        .int => |n| @floatFromInt(n),
        .float => |x| x,
        else => 120,
    };
}

fn timeoutText(a: Allocator, config: Py) []const u8 {
    var b: std.ArrayList(u8) = .empty;
    pyfmt.str(&b, a, pyfmt.get(config, "timeout") orelse Py{ .int = 120 }) catch oom();
    return b.items;
}

// ---- records --------------------------------------------------------------

// Local writers keep their event names. A delegated receipt uses a stable
// 32-byte id bound to the repository, release, target and operation.
fn eventId(a: Allocator, config: Py, scope: []const u8, run_id: []const u8, rel: []const u8, stage: []const u8) Allocator.Error![]const u8 {
    const name = try a.print("eb-staged-rebuild/{s}/{s}/{s}/{s}", .{ scope, run_id, rel, stage });
    if (pyfmt.get(config, "submitter") == null) return name;
    const parts = [_]Py{ Py.s("eb-staged-rebuild/event/1"), pyfmt.get(config, "origin").?, pyfmt.get(config, "stack").?, pyfmt.get(config, "target").?, Py.s(name) };
    const digest = sha256HexText(try dumpsInline(a, .{ .list = &parts }, true));
    return a.dupe(u8, &digest);
}

fn utc(a: Allocator, t: f64) []const u8 {
    const secs: u64 = @intFromFloat(@max(@floor(t), 0));
    const es = std.time.epoch.EpochSeconds{ .secs = secs };
    const day = es.getEpochDay().calculateYearDay();
    const md = day.calculateMonthDay();
    const ds = es.getDaySeconds();
    return a.print("{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{ day.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute() }) catch "";
}

/// The `finished` records a rollback corrects, by module file.
pub const Corrects = std.StringArrayHashMapUnmanaged(Py);

/// publication_records: one record per published module file; with
/// `corrects`, the correction records of a rollback. Otherwise, when
/// `--force` published the run past a failed verify, `build.verify` holds
/// that result, `forced` and each check's count.
pub fn publicationRecords(a: Allocator, config: Py, journal: Py, stage: []const u8, now: f64, corrects: ?*const Corrects, why: *[]const u8) Error![]const Py {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(s(pyfmt.get(journal, "state_root")), &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    const scope = hex[0..16];
    const forced = try forcedVerify(a, journal);
    var records: std.ArrayList(Py) = .empty;
    const run_id = s(pyfmt.get(journal, "run_id"));
    const plan = pyfmt.get(journal, "modules_plan") orelse Py{ .list = &.{} };
    for (plan.list) |m| {
        if (pyfmt.get(m, "live_software") == null) {
            why.* = "ledger records require a directory-swap plan; a generation-pointer journal is not published to the ledger";
            return error.Refused;
        }
        const rel = s(pyfmt.get(m, "rel"));
        if (corrects) |c| if (!c.contains(rel)) continue;
        var new = pyfmt.get(m, "new_hash") orelse .null;
        var old = pyfmt.get(m, "old_hash") orelse .null;
        if (corrects != null) std.mem.swap(Py, &new, &old);
        if (corrects == null) {
            const prepared = s(pyfmt.get(m, "prepared"));
            if (prepared.len > 0) {
                const body = readNoFollow(a, prepared, 1 << 30) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        why.* = try a.print("cannot hash prepared module file {s}", .{prepared});
                        return error.Refused;
                    },
                };
                var file_digest: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(body, &file_digest, .{});
                const file_hex = std.fmt.bytesToHex(file_digest, .lower);
                const got = try a.dupe(u8, &file_hex);
                if (new == .str and new.str.len > 0 and !std.ascii.eqlIgnoreCase(new.str, got)) {
                    why.* = try a.print("prepared module file {s} sha256 {s} does not match journal new_hash", .{ rel, got });
                    return error.Refused;
                }
                new = Py.s(got);
            }
        }
        const name = if (corrects != null) try a.print("rollback-{s}", .{stage}) else stage;
        const live = s(pyfmt.get(m, "live_software"));
        var build: std.ArrayList(Py.Entry) = .empty;
        try build.appendSlice(a, &.{
            .{ .key = "event_id", .value = Py.s(try eventId(a, config, scope, run_id, rel, name)) },
            .{ .key = "run_id", .value = Py.s(run_id) },
            .{ .key = "module_file", .value = Py.s(rel) },
            .{ .key = "tool", .value = Py.s("eb-staged-rebuild") },
        });
        if (corrects == null) if (forced) |v| try build.append(a, .{ .key = "verify", .value = v });
        // A take over of a forwarder records what the link led to, what it
        // leads to now and the library digests of both, as a forward does.
        if (pyfmt.get(m, "new_libs")) |new_libs| {
            try build.appendSlice(a, &.{
                .{ .key = "old_target", .value = pyfmt.get(m, "old_target") orelse .null },
                .{ .key = "new_target", .value = pyfmt.get(m, "new_target") orelse .null },
                .{ .key = "old_libs", .value = pyfmt.get(m, "old_libs") orelse .null },
                .{ .key = "new_libs", .value = new_libs },
            });
            const end = s(pyfmt.get(journal, "end_condition"));
            if (end.len > 0) try build.append(a, .{ .key = "end_condition", .value = Py.s(end) });
            if (pyfmt.truthy(pyfmt.get(m, "abi_override"))) try build.append(a, .{ .key = "abi_override", .value = .{ .bool = true } });
        }
        var entries: std.ArrayList(Py.Entry) = .empty;
        try entries.appendSlice(a, &.{
            .{ .key = "ts", .value = Py.s(utc(a, now)) },
            .{ .key = "actor", .value = pyfmt.get(config, "actor").? },
            .{ .key = "stack", .value = pyfmt.get(config, "stack").? },
            .{ .key = "target", .value = pyfmt.get(config, "target").? },
            .{ .key = "module", .value = Py.s(modulefile.relpath(a, live, s(pyfmt.get(journal, "software")))) },
            .{ .key = "location", .value = Py.s(live) },
            .{ .key = "action", .value = if (corrects != null) Py.s("correction") else pyfmt.get(config, "action").? },
            .{ .key = "stage", .value = Py.s(stage) },
            .{ .key = "modulefile", .value = .{ .dict = try a.dupe(Py.Entry, &.{
                .{ .key = "path", .value = pyfmt.get(m, "live_module") orelse .null },
                .{ .key = "sha256", .value = new },
                .{ .key = "previous_sha256", .value = old },
            }) } },
            .{ .key = "build", .value = .{ .dict = build.items } },
        });
        if (corrects) |c| {
            try entries.append(a, .{ .key = "corrects", .value = c.get(rel).? });
            try entries.append(a, .{ .key = "reason", .value = Py.s(try a.print("run {s} was rolled back", .{run_id})) });
        }
        try records.append(a, .{ .dict = entries.items });
    }
    return records.items;
}

/// Derive the `Name/Version` module identifier for a retired module file.
pub fn retireModule(a: Allocator, module_path: []const u8, software_dir: []const u8) []const u8 {
    if (std.mem.endsWith(u8, module_path, ".lua")) {
        const stem = module_path[0 .. module_path.len - ".lua".len];
        if (std.mem.findLast(u8, stem, "/all/")) |idx| {
            const after = stem[idx + "/all/".len ..];
            if (after.len > 0) return after;
        }
    }
    const trimmed = std.mem.trimEnd(u8, software_dir, "/");
    if (std.fs.path.dirname(trimmed)) |parent| {
        const ver = std.fs.path.basename(trimmed);
        const name = std.fs.path.basename(parent);
        if (name.len > 0 and ver.len > 0) {
            return a.print("{s}/{s}", .{ name, ver }) catch ver;
        }
    }
    return std.fs.path.basename(trimmed);
}

/// retire_records: one `retire` record for a retired module file, or one
/// `unretire` record when rolling back a retirement (`unretire_corrects` names
/// the acknowledged `finished` `retire` record id).
pub fn retireRecords(
    a: Allocator,
    config: Py,
    journal: Py,
    stage: []const u8,
    now: f64,
    unretire_corrects: ?Py,
) Error![]const Py {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(s(pyfmt.get(journal, "state_root")), &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    const scope = hex[0..16];
    const run_id = s(pyfmt.get(journal, "run_id"));
    const mod_path = s(pyfmt.get(journal, "module_path"));
    const sw_dir = s(pyfmt.get(journal, "software_dir"));
    const mod_hash = pyfmt.get(journal, "module_hash") orelse .null;
    const mod_name = retireModule(a, mod_path, sw_dir);
    const event_stage = if (unretire_corrects != null) try a.print("rollback-{s}", .{stage}) else stage;

    var build: std.ArrayList(Py.Entry) = .empty;
    try build.appendSlice(a, &.{
        .{ .key = "event_id", .value = Py.s(try eventId(a, config, scope, run_id, mod_name, event_stage)) },
        .{ .key = "run_id", .value = Py.s(run_id) },
        .{ .key = "module_file", .value = Py.s(mod_path) },
        .{ .key = "tool", .value = Py.s("eb-staged-rebuild") },
    });

    var entries: std.ArrayList(Py.Entry) = .empty;
    try entries.appendSlice(a, &.{
        .{ .key = "ts", .value = Py.s(utc(a, now)) },
        .{ .key = "actor", .value = pyfmt.get(config, "actor").? },
        .{ .key = "stack", .value = pyfmt.get(config, "stack").? },
        .{ .key = "target", .value = pyfmt.get(config, "target").? },
        .{ .key = "module", .value = Py.s(mod_name) },
        .{ .key = "location", .value = Py.s(sw_dir) },
        .{ .key = "action", .value = if (unretire_corrects != null) Py.s("unretire") else Py.s("retire") },
        .{ .key = "stage", .value = Py.s(stage) },
        .{ .key = "modulefile", .value = .{ .dict = try a.dupe(Py.Entry, &.{
            .{ .key = "path", .value = Py.s(mod_path) },
            .{ .key = "sha256", .value = mod_hash },
        }) } },
        .{ .key = "build", .value = .{ .dict = build.items } },
    });
    if (unretire_corrects) |corr| {
        try entries.append(a, .{ .key = "corrects", .value = corr });
        try entries.append(a, .{ .key = "reason", .value = Py.s(try a.print("run {s} was rolled back", .{run_id})) });
    } else {
        const r = s(pyfmt.get(journal, "reason"));
        if (r.len > 0) try entries.append(a, .{ .key = "reason", .value = Py.s(r) });
    }
    const mt = s(pyfmt.get(journal, "moved_to"));
    if (mt.len > 0) try entries.append(a, .{ .key = "moved_to", .value = Py.s(mt) });

    var records: std.ArrayList(Py) = .empty;
    try records.append(a, .{ .dict = entries.items });
    return records.items;
}

/// The ledger records of a forward: action `forward`, or `unforward` that
/// corrects an acknowledged `forward` when the journal is rolled back. The
/// module, the stable path and the module file sit where retire records put
/// them; what the stable path was, and what it leads to, ride in `build`.
pub fn forwardRecords(
    a: Allocator,
    config: Py,
    journal: Py,
    stage: []const u8,
    now: f64,
    unforward_corrects: ?Py,
) Error![]const Py {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(s(pyfmt.get(journal, "state_root")), &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    const scope = hex[0..16];
    const run_id = s(pyfmt.get(journal, "run_id"));
    const mod_name = s(pyfmt.get(journal, "module"));
    const plan = pyfmt.get(journal, "modules_plan") orelse Py{ .list = &.{} };
    const entry: Py = if (plan == .list and plan.list.len > 0) plan.list[0] else .{ .dict = &.{} };
    const live = s(pyfmt.get(entry, "live_software"));
    const mod_path = s(pyfmt.get(entry, "live_module"));
    const event_stage = if (unforward_corrects != null) try a.print("rollback-{s}", .{stage}) else stage;

    var build: std.ArrayList(Py.Entry) = .empty;
    try build.appendSlice(a, &.{
        .{ .key = "event_id", .value = Py.s(try eventId(a, config, scope, run_id, mod_name, event_stage)) },
        .{ .key = "run_id", .value = Py.s(run_id) },
        .{ .key = "module_file", .value = Py.s(mod_path) },
        .{ .key = "tool", .value = Py.s("eb-staged-rebuild") },
        .{ .key = "old_kind", .value = pyfmt.get(journal, "old_kind") orelse .null },
        .{ .key = "old_target", .value = pyfmt.get(journal, "old_target") orelse .null },
        .{ .key = "new_target", .value = pyfmt.get(journal, "new_target") orelse .null },
        .{ .key = "old_libs", .value = pyfmt.get(journal, "old_libs") orelse .null },
        .{ .key = "new_libs", .value = pyfmt.get(journal, "new_libs") orelse .null },
        .{ .key = "base_module_sha256", .value = pyfmt.get(journal, "base_module_sha256") orelse .null },
        .{ .key = "end_condition", .value = pyfmt.get(journal, "end_condition") orelse .null },
    });
    if (pyfmt.truthy(pyfmt.get(journal, "abi_override"))) try build.append(a, .{ .key = "abi_override", .value = .{ .bool = true } });

    var entries: std.ArrayList(Py.Entry) = .empty;
    try entries.appendSlice(a, &.{
        .{ .key = "ts", .value = Py.s(utc(a, now)) },
        .{ .key = "actor", .value = pyfmt.get(config, "actor").? },
        .{ .key = "stack", .value = pyfmt.get(config, "stack").? },
        .{ .key = "target", .value = pyfmt.get(config, "target").? },
        .{ .key = "module", .value = Py.s(mod_name) },
        .{ .key = "location", .value = Py.s(live) },
        .{ .key = "action", .value = if (unforward_corrects != null) Py.s("unforward") else Py.s("forward") },
        .{ .key = "stage", .value = Py.s(stage) },
        .{ .key = "modulefile", .value = .{ .dict = try a.dupe(Py.Entry, &.{
            .{ .key = "path", .value = Py.s(mod_path) },
            .{ .key = "sha256", .value = pyfmt.get(entry, "new_hash") orelse .null },
        }) } },
        .{ .key = "build", .value = .{ .dict = build.items } },
    });
    if (unforward_corrects) |corr| {
        try entries.append(a, .{ .key = "corrects", .value = corr });
        try entries.append(a, .{ .key = "reason", .value = Py.s(try a.print("run {s} was rolled back", .{run_id})) });
    } else {
        const r = s(pyfmt.get(journal, "reason"));
        if (r.len > 0) try entries.append(a, .{ .key = "reason", .value = Py.s(r) });
    }
    var records: std.ArrayList(Py) = .empty;
    try records.append(a, .{ .dict = entries.items });
    return records.items;
}

fn forcedVerify(a: Allocator, journal: Py) Error!?Py {
    const verify = pyfmt.get(journal, "verify") orelse return null;
    const forced = pyfmt.get(verify, "forced") orelse return null;
    if (forced != .bool or !forced.bool) return null;
    return .{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "result", .value = pyfmt.get(verify, "result") orelse .null },
        .{ .key = "forced", .value = .{ .bool = true } },
        .{ .key = "checks", .value = pyfmt.get(verify, "checks") orelse .null },
    }) };
}

// ---- the outbox -------------------------------------------------------------

fn outboxPath(a: Allocator, run_dir: []const u8) []const u8 {
    return std.fs.path.join(a, &.{ run_dir, "outbox.json" }) catch "";
}

const flock_ex: usize = 2;
const flock_un: usize = 8;
const OpenFail = error{ NotFound, SymLink, Io, OutOfMemory };

fn flockCall(fd: i32, op: usize) error{Io}!void {
    while (true) {
        const rc = linux.syscall2(.flock, @as(usize, @bitCast(@as(isize, fd))), op);
        switch (linux.errno(rc)) {
            .SUCCESS => return,
            .INTR => continue,
            else => return error.Io,
        }
    }
}

fn holdOutbox(a: Allocator, run_dir: []const u8, why: *[]const u8) Error!i32 {
    const z = try a.dupeSentinel(u8, run_dir, 0);
    const rc = linux.openat(linux.AT.FDCWD, z.ptr, .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0);
    if (linux.errno(rc) != .SUCCESS) {
        why.* = try a.print("outbox lock cannot be taken: {s}", .{run_dir});
        return error.NeedsIntervention;
    }
    const fd: i32 = @intCast(rc);
    flockCall(fd, flock_ex) catch {
        sys.close(fd);
        why.* = try a.print("outbox lock cannot be taken: {s}", .{run_dir});
        return error.NeedsIntervention;
    };
    return fd;
}

fn releaseOutbox(fd: i32) void {
    flockCall(fd, flock_un) catch {};
    sys.close(fd);
}

fn openNoFollow(a: Allocator, path: []const u8) OpenFail!i32 {
    const base = std.fs.path.basename(path);
    if (base.len == 0) return error.Io;
    const parent_path = std.fs.path.dirname(path);
    var dirfd: i32 = linux.AT.FDCWD;
    var close_dir = false;
    errdefer if (close_dir) sys.close(dirfd);
    if (parent_path) |dir| if (dir.len != 0) {
        const dz = try a.dupeSentinel(u8, dir, 0);
        const rc = linux.openat(linux.AT.FDCWD, dz.ptr, .{
            .ACCMODE = .RDONLY,
            .DIRECTORY = true,
            .CLOEXEC = true,
        }, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                dirfd = @intCast(rc);
                close_dir = true;
            },
            .NOENT => return error.NotFound,
            .LOOP => return error.SymLink,
            else => return error.Io,
        }
    };
    const bz = try a.dupeSentinel(u8, base, 0);
    const rc = linux.openat(dirfd, bz.ptr, .{
        .ACCMODE = .RDONLY,
        .NOFOLLOW = true,
        .NONBLOCK = true,
        .CLOEXEC = true,
    }, 0);
    const fd: i32 = switch (linux.errno(rc)) {
        .SUCCESS => @intCast(rc),
        .NOENT => return error.NotFound,
        .LOOP => return error.SymLink,
        else => return error.Io,
    };
    if (close_dir) sys.close(dirfd);
    close_dir = false;
    return fd;
}

fn readNoFollow(a: Allocator, path: []const u8, limit: usize) OpenFail![]u8 {
    const fd = try openNoFollow(a, path);
    defer sys.close(fd);
    return fsx.readAll(a, fd, limit) catch return error.Io;
}

fn readJsonFile(a: Allocator, path: []const u8, limit: usize) error{ NotFound, SymLink, Io, OutOfMemory, BadJson }!Py {
    const raw = try readNoFollow(a, path, limit);
    const parsed = json.parse(a, raw) catch return error.BadJson;
    return json.toPy(a, parsed) catch return error.BadJson;
}

fn readLogObject(a: Allocator, log_path: []const u8, index: u64) error{ NotFound, SymLink, Io, OutOfMemory, BadJson }!Py {
    const raw = try readNoFollow(a, log_path, 1 << 30);
    var it = std.mem.splitScalar(u8, raw, '\n');
    var n: u64 = 0;
    while (it.next()) |line| : (n += 1) {
        if (n != index) continue;
        if (line.len == 0) return error.BadJson;
        const parsed = json.parse(a, line) catch return error.BadJson;
        return json.toPy(a, parsed) catch return error.BadJson;
    }
    return error.NotFound;
}

fn sameRecord(a: Allocator, x: Py, y: Py) error{OutOfMemory}!bool {
    const dx = json.dumps(a, x, 0, true) catch return error.OutOfMemory;
    const dy = json.dumps(a, y, 0, true) catch return error.OutOfMemory;
    return std.mem.eql(u8, dx, dy);
}

fn dictWithout(a: Allocator, obj: Py, keys: []const []const u8) Py {
    if (obj != .dict) return obj;
    var out: std.ArrayList(Py.Entry) = .empty;
    for (obj.dict) |e| {
        var drop = false;
        for (keys) |k| if (std.mem.eql(u8, e.key, k)) {
            drop = true;
        };
        if (!drop) out.append(a, e) catch oom();
    }
    return .{ .dict = out.items };
}

fn sha256HexText(data: []const u8) [64]u8 {
    var dig: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &dig, .{});
    return std.fmt.bytesToHex(dig, .lower);
}

/// The log leaf is the sealed record (the event plus the ledger's index, id,
/// and a ts the record did not carry) or the rfc9162 sidecar put-entry whose
/// `blob` is the sha256 of that record. It is not required to be the raw
/// event bytes.
fn logNamesRecord(a: Allocator, logged: Py, rec: Py, index: u64, receipt_id: []const u8) error{OutOfMemory}!bool {
    if (logged != .dict or rec != .dict) return false;
    if (pyfmt.get(logged, "op")) |op| if (op == .str and std.mem.eql(u8, op.str, "put")) {
        const blob = pyfmt.get(logged, "blob") orelse return false;
        if (blob != .str or !isHex64(blob.str)) return false;
        const canonical = try dumpsInline(a, rec, true);
        const bare = sha256HexText(canonical);
        if (std.mem.eql(u8, blob.str, &bare)) return true;
        const with_nl = try a.print("{s}\n", .{canonical});
        const lined = sha256HexText(with_nl);
        return std.mem.eql(u8, blob.str, &lined);
    };
    if (pyfmt.get(logged, "index")) |ix| {
        if (ix != .int or ix.int < 0 or @as(u64, @intCast(ix.int)) != index) return false;
    }
    if (receipt_id.len != 0) {
        const id = pyfmt.get(logged, "id") orelse return false;
        if (id != .str or !std.mem.eql(u8, id.str, receipt_id)) return false;
    }
    var keys: std.ArrayList([]const u8) = .empty;
    try keys.appendSlice(a, &.{ "index", "id", "sig" });
    if (pyfmt.get(rec, "ts") == null) try keys.append(a, "ts");
    return sameRecord(a, dictWithout(a, logged, keys.items), rec);
}

const OutboxPin = struct {
    data: Py,
    present: bool,
    digest: [32]u8,
};

fn emptyOutbox(a: Allocator) Error!Py {
    return .{ .dict = try a.dupe(Py.Entry, &.{ .{ .key = "schema", .value = .{ .int = 1 } }, .{ .key = "events", .value = .{ .list = &.{} } } }) };
}

fn loadPinned(a: Allocator, run_dir: []const u8, why: *[]const u8) Error!OutboxPin {
    const path = outboxPath(a, run_dir);
    const opened = openNoFollow(a, path) catch |err| switch (err) {
        error.NotFound => return .{
            .data = try emptyOutbox(a),
            .present = false,
            .digest = std.mem.zeroes([32]u8),
        },
        error.OutOfMemory => return error.OutOfMemory,
        error.SymLink => {
            why.* = try a.print("outbox cannot be read: {s}: symlink", .{path});
            return error.NeedsIntervention;
        },
        else => {
            why.* = try a.print("outbox cannot be read: {s}", .{path});
            return error.NeedsIntervention;
        },
    };
    defer sys.close(opened);
    const st = fsx.fstat(opened) catch |err| {
        why.* = try a.print("outbox cannot be read: {s}: {s}", .{ path, main_mod.osError(a, err, path) });
        return error.NeedsIntervention;
    };
    if (st.isDir()) {
        why.* = try a.print("outbox cannot be read: {s}: {s}", .{ path, main_mod.errnoPath(a, .ISDIR, path) });
        return error.NeedsIntervention;
    }
    const raw = fsx.readAll(a, opened, 256 << 20) catch |err| {
        why.* = try a.print("outbox cannot be read: {s}: {s}", .{ path, main_mod.osError(a, err, path) });
        return error.NeedsIntervention;
    };
    const data = json.toPy(a, json.parse(a, raw) catch {
        why.* = try a.print("outbox cannot be read: {s}: not valid JSON", .{path});
        return error.NeedsIntervention;
    }) catch {
        why.* = try a.print("outbox cannot be read: {s}: not valid JSON", .{path});
        return error.NeedsIntervention;
    };
    const sch = pyfmt.get(data, "schema");
    if (sch == null or sch.? != .int or sch.?.int != 1) {
        var b: std.ArrayList(u8) = .empty;
        try pyfmt.repr(&b, a, sch orelse .null);
        why.* = try a.print("outbox schema {s} is not 1", .{b.items});
        return error.NeedsIntervention;
    }
    if (pyfmt.get(data, "events")) |events| if (events != .list) {
        why.* = "outbox events is not a list";
        return error.NeedsIntervention;
    };
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
    return .{ .data = data, .present = true, .digest = digest };
}

/// load: the run's outbox, or an empty one when there is none yet; an
/// outbox that cannot be read, is a symlink, or whose schema is not 1,
/// needs intervention.
pub fn load(a: Allocator, run_dir: []const u8, why: *[]const u8) Error!Py {
    return (try loadPinned(a, run_dir, why)).data;
}

fn installNew(a: Allocator, path: []const u8, bytes: []const u8) OpenFail!void {
    const base = std.fs.path.basename(path);
    const parent = std.fs.path.dirname(path) orelse return error.Io;
    if (base.len == 0 or parent.len == 0) return error.Io;
    const parent_z = try a.dupeSentinel(u8, parent, 0);
    const prc = linux.openat(linux.AT.FDCWD, parent_z.ptr, .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .CLOEXEC = true,
    }, 0);
    if (linux.errno(prc) != .SUCCESS) return error.Io;
    const dirfd: i32 = @intCast(prc);
    defer sys.close(dirfd);
    const base_z = try a.dupeSentinel(u8, base, 0);
    const probe = linux.openat(dirfd, base_z.ptr, .{
        .ACCMODE = .RDONLY,
        .NOFOLLOW = true,
        .CLOEXEC = true,
        .NONBLOCK = true,
    }, 0);
    switch (linux.errno(probe)) {
        .NOENT => {},
        .SUCCESS => {
            sys.close(@intCast(probe));
            return error.Io;
        },
        .LOOP => return error.SymLink,
        else => return error.Io,
    }
    const temp: [*:0]const u8 = "outbox.json.tmp";
    _ = linux.unlinkat(dirfd, temp, 0);
    const trc = linux.openat(dirfd, temp, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .EXCL = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0o644);
    const tfd: i32 = switch (linux.errno(trc)) {
        .SUCCESS => @intCast(trc),
        .LOOP => return error.SymLink,
        else => return error.Io,
    };
    var renamed = false;
    defer if (!renamed) {
        _ = linux.unlinkat(dirfd, temp, 0);
    };
    defer sys.close(tfd);
    var off: usize = 0;
    while (off < bytes.len) {
        const n = linux.write(tfd, bytes[off..].ptr, bytes.len - off);
        switch (linux.errno(n)) {
            .SUCCESS => {
                if (n == 0) return error.Io;
                off += n;
            },
            .INTR => continue,
            else => return error.Io,
        }
    }
    while (true) {
        switch (linux.errno(linux.fsync(tfd))) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.Io,
        }
    }
    switch (linux.errno(linux.renameat(dirfd, temp, dirfd, base_z.ptr))) {
        .SUCCESS => renamed = true,
        .LOOP => return error.SymLink,
        else => return error.Io,
    }
    while (true) {
        switch (linux.errno(linux.fsync(dirfd))) {
            .SUCCESS => return,
            .INTR => continue,
            else => return error.Io,
        }
    }
}

fn commitOutbox(a: Allocator, run_dir: []const u8, pin: *OutboxPin, data: Py, faults: atomic.Faults, step: []const u8, why: *[]const u8) Error!void {
    const again = try loadPinned(a, run_dir, why);
    if (again.present != pin.present or !std.mem.eql(u8, &again.digest, &pin.digest)) {
        why.* = "outbox changed before it could be saved";
        return error.Refused;
    }
    const raw = try a.print("{s}\n", .{try json.dumps(a, data, 2, true)});
    const path = outboxPath(a, run_dir);
    if (!pin.present) {
        installNew(a, path, raw) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SymLink => {
                why.* = try a.print("outbox cannot be created: {s}: symlink", .{path});
                return error.Refused;
            },
            else => {
                why.* = try a.print("outbox cannot be created: {s}", .{path});
                return error.Refused;
            },
        };
    } else {
        if (openNoFollow(a, path)) |fd| {
            sys.close(fd);
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SymLink => {
                why.* = try a.print("outbox cannot be replaced: {s}: symlink", .{path});
                return error.Refused;
            },
            else => {
                why.* = try a.print("outbox cannot be replaced: {s}", .{path});
                return error.Refused;
            },
        }
        var w: atomic.Why = .{};
        atomic.atomicWrite(a, path, raw, .{ .faults = faults, .step = step }, &w) catch |err| {
            why.* = if (err == error.Refused) w.msg else main_mod.osError(a, err, path);
            return error.Refused;
        };
    }
    pin.* = try loadPinned(a, run_dir, why);
}

/// pending: the events of an outbox not yet acknowledged, in order.
pub fn pendingEvents(a: Allocator, data: Py) []const Py {
    var out: std.ArrayList(Py) = .empty;
    const events = pyfmt.get(data, "events") orelse return &.{};
    for (events.list) |e| if (!std.mem.eql(u8, s(pyfmt.get(e, "status")), "acknowledged")) out.append(a, e) catch oom();
    return out.items;
}

/// enqueue: add each record whose event id the outbox does not hold yet,
/// as pending, and save the outbox when one was added. The same id with
/// different record bytes is refused.
pub fn enqueue(a: Allocator, run_dir: []const u8, records: []const Py, faults: atomic.Faults, step: []const u8, why: *[]const u8) Error!void {
    const lock_fd = try holdOutbox(a, run_dir, why);
    defer releaseOutbox(lock_fd);
    var pin = try loadPinned(a, run_dir, why);
    const listed = pyfmt.get(pin.data, "events") orelse Py{ .list = &.{} };
    if (listed != .list) {
        why.* = "outbox events is not a list";
        return error.NeedsIntervention;
    }
    var events: std.ArrayList(Py) = .empty;
    try events.appendSlice(a, listed.list);
    var added = false;
    for (records) |rec| {
        const build = pyfmt.get(rec, "build") orelse {
            why.* = "publication record has no build";
            return error.Refused;
        };
        const id = s(pyfmt.get(build, "event_id"));
        if (id.len == 0) {
            why.* = "publication record has no event_id";
            return error.Refused;
        }
        var known = false;
        for (events.items) |e| {
            if (!std.mem.eql(u8, s(pyfmt.get(e, "event_id")), id)) continue;
            const have = pyfmt.get(e, "record") orelse {
                why.* = try a.print("outbox event {s} has no record", .{id});
                return error.Refused;
            };
            if (!try sameRecord(a, dictWithout(a, have, &.{"ts"}), dictWithout(a, rec, &.{"ts"}))) {
                why.* = try a.print("outbox event {s} does not match the publication record", .{id});
                return error.Refused;
            }
            known = true;
        }
        if (known) continue;
        try events.append(a, .{ .dict = try a.dupe(Py.Entry, &.{
            .{ .key = "seq", .value = .{ .int = @intCast(events.items.len) } },
            .{ .key = "event_id", .value = Py.s(id) },
            .{ .key = "record", .value = rec },
            .{ .key = "status", .value = Py.s("pending") },
            .{ .key = "attempts", .value = .{ .int = 0 } },
            .{ .key = "error", .value = .null },
            .{ .key = "receipt", .value = .null },
        }) });
        added = true;
    }
    if (added) try commitOutbox(a, run_dir, &pin, dictSet(a, pin.data, "events", .{ .list = events.items }), faults, step, why);
}

/// deliver: in order, stopping at the first event that cannot be acknowledged.
/// Returns the events still pending. An acknowledged event with a null
/// receipt stays pending; a receipt whose log line is not the record is refused.
pub fn deliver(a: Allocator, env_envp: common.proc.Envp, run_dir: []const u8, config: Py, faults: atomic.Faults, why: *[]const u8) Error![]const Py {
    const lock_fd = try holdOutbox(a, run_dir, why);
    defer releaseOutbox(lock_fd);
    var pin = try loadPinned(a, run_dir, why);
    var data = pin.data;
    const listed = pyfmt.get(data, "events") orelse Py{ .list = &.{} };
    if (listed != .list) {
        why.* = "outbox events is not a list";
        return error.NeedsIntervention;
    }
    const events = try a.dupe(Py, listed.list);
    for (events, 0..) |ev_in, i| {
        var ev = ev_in;
        if (std.mem.eql(u8, s(pyfmt.get(ev, "status")), "acknowledged")) {
            const receipt = pyfmt.get(ev, "receipt");
            if (receipt == null or receipt.? == .null) {
                ev = dictSet(a, ev, "status", Py.s("pending"));
            } else {
                try requireAck(a, config, ev, why);
                if (pyfmt.get(config, "submitter") != null) {
                    // A resumed exchange must not trust an editable acknowledgement.
                    const index = pyfmt.get(receipt.?, "index").?.int;
                    verifyAt(a, env_envp, config, @intCast(index)) catch |err| switch (err) {
                        error.Publisher => {
                            why.* = last_publisher_error;
                            return error.Refused;
                        },
                        error.OutOfMemory => return error.OutOfMemory,
                    };
                }
                continue;
            }
        }
        const id = s(pyfmt.get(ev, "event_id"));
        const record = pyfmt.get(ev, "record") orelse {
            why.* = try a.print("outbox event {s} has no record", .{id});
            return error.Refused;
        };
        const seq_v = pyfmt.get(ev, "seq") orelse Py{ .int = 0 };
        if (seq_v != .int or seq_v.int < 0) {
            why.* = try a.print("outbox event {s} seq is not a non-negative integer", .{id});
            return error.Refused;
        }
        const seq = seq_v.int;
        const record_path = try std.fs.path.join(a, &.{ run_dir, "events", try a.print("{d:0>4}.json", .{@as(u64, @intCast(seq))}) });
        const body = try a.print("{s}\n", .{try dumpsInline(a, record, true)});
        const same = blk: {
            const f = pathwalk.openFile(record_path, true) catch break :blk false;
            defer sys.close(f.fd);
            const cur = fsx.readAll(a, f.fd, 16 << 20) catch break :blk false;
            break :blk std.mem.eql(u8, cur, body);
        };
        if (!same) {
            var w: atomic.Why = .{};
            atomic.atomicWrite(a, record_path, body, .{ .faults = faults, .step = try a.print("outbox.record:{s}", .{id}) }, &w) catch |err| {
                why.* = if (err == error.Refused) w.msg else main_mod.osError(a, err, record_path);
                return error.Refused;
            };
        }
        faults.reach(try a.print("ledger.append:{s}", .{id}));
        const prev_attempts = pyfmt.get(ev, "attempts") orelse Py{ .int = 0 };
        const attempts: i64 = (if (prev_attempts == .int) prev_attempts.int else 0) + 1;
        ev = dictSet(a, ev, "attempts", .{ .int = attempts });
        const receipt = append(a, env_envp, config, record_path, record) catch |err| switch (err) {
            error.Publisher => {
                ev = dictSet(a, ev, "error", Py.s(last_publisher_error));
                events[i] = ev;
                data = dictSet(a, data, "events", .{ .list = events });
                try commitOutbox(a, run_dir, &pin, data, faults, try a.print("outbox.failed:{s}", .{id}), why);
                return pendingEvents(a, data);
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        faults.reach(try a.print("ledger.acked:{s}", .{id}));
        ev = dictSet(a, ev, "status", Py.s("acknowledged"));
        ev = dictSet(a, ev, "error", .null);
        ev = dictSet(a, ev, "receipt", receipt);
        events[i] = ev;
        data = dictSet(a, data, "events", .{ .list = events });
        try commitOutbox(a, run_dir, &pin, data, faults, try a.print("outbox.acked:{s}", .{id}), why);
    }
    return &.{};
}

/// previewLedger: the outbox of a run, read without delivering it.
/// An acknowledged event is checked against the ledger.
/// An event that is not acknowledged is marked acknowledged in the returned value and is not written back.
pub fn previewLedger(a: Allocator, run_dir: []const u8, config: Py, why: *[]const u8) Error!Py {
    const data = try load(a, run_dir, why);
    const listed = pyfmt.get(data, "events") orelse Py{ .list = &.{} };
    if (listed != .list) {
        why.* = "outbox events is not a list";
        return error.NeedsIntervention;
    }
    const events = try a.dupe(Py, listed.list);
    for (events) |*ev| {
        const receipt = pyfmt.get(ev.*, "receipt");
        if (std.mem.eql(u8, s(pyfmt.get(ev.*, "status")), "acknowledged") and receipt != null and receipt.? != .null) {
            try requireAck(a, config, ev.*, why);
            continue;
        }
        const id = s(pyfmt.get(ev.*, "event_id"));
        _ = pyfmt.get(ev.*, "record") orelse {
            why.* = try a.print("outbox event {s} has no record", .{id});
            return error.Refused;
        };
        const seq_v = pyfmt.get(ev.*, "seq") orelse Py{ .int = 0 };
        if (seq_v != .int or seq_v.int < 0) {
            why.* = try a.print("outbox event {s} seq is not a non-negative integer", .{id});
            return error.Refused;
        }
        ev.* = dictSet(a, ev.*, "status", Py.s("acknowledged"));
        if (receipt == null or receipt.? == .null) {
            const receipt_id = pyfmt.get(pyfmt.get(pyfmt.get(ev.*, "record") orelse Py{ .dict = &.{} }, "build") orelse Py{ .dict = &.{} }, "event_id") orelse Py.s(id);
            ev.* = dictSet(a, ev.*, "receipt", dictSet(a, .{ .dict = &.{} }, "id", receipt_id));
        }
    }
    return dictSet(a, data, "events", .{ .list = events });
}

fn requireAck(a: Allocator, config: Py, ev: Py, why: *[]const u8) Error!void {
    const id = s(pyfmt.get(ev, "event_id"));
    const receipt = pyfmt.get(ev, "receipt") orelse {
        why.* = try a.print("outbox event {s} acknowledgement has no receipt", .{id});
        return error.Refused;
    };
    if (receipt != .dict) {
        why.* = try a.print("outbox event {s} acknowledgement has no receipt", .{id});
        return error.Refused;
    }
    const index_v = pyfmt.get(receipt, "index") orelse {
        why.* = try a.print("outbox event {s} receipt has no index", .{id});
        return error.Refused;
    };
    if (index_v != .int or index_v.int < 0) {
        why.* = try a.print("outbox event {s} receipt index is not a ledger line", .{id});
        return error.Refused;
    }
    const record = pyfmt.get(ev, "record") orelse {
        why.* = try a.print("outbox event {s} has no record", .{id});
        return error.Refused;
    };
    const log_path = s(pyfmt.get(config, "log"));
    const logged = readLogObject(a, log_path, @intCast(index_v.int)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SymLink => {
            why.* = try a.print("outbox event {s} ledger is a symlink", .{id});
            return error.Refused;
        },
        else => {
            why.* = try a.print("outbox event {s} acknowledgement does not match the ledger", .{id});
            return error.Refused;
        },
    };
    const receipt_id = s(pyfmt.get(receipt, "id"));
    if (!try logNamesRecord(a, logged, record, @intCast(index_v.int), receipt_id)) {
        why.* = try a.print("outbox event {s} acknowledgement does not match the ledger", .{id});
        return error.Refused;
    }
}

// ---- eb-stack ledger append --------------------------------------------------

var last_publisher_error: []const u8 = "";

fn publisherError(a: Allocator, comptime f: []const u8, args: anytype) error{Publisher} {
    last_publisher_error = a.print(f, args) catch "publisher failed";
    return error.Publisher;
}

const Bounded = struct { code: u32, stdout: []const u8, stderr: []const u8 };

/// The process group of the running eb-stack call, 0 between calls; a stop
/// handler kills it, as _bounded's finally does.
pub var ledger_pgid = std.atomic.Value(i32).init(0);

/// _bounded: the program in its own process group with a deadline. The
/// first 64 KiB of each stream is kept and the rest read and dropped; the
/// call returns once the program exits, after its group is killed and every
/// member has exited. A writer that left the group gets EPIPE. A program
/// that cannot be executed is "cannot start", as Popen's OSError.
fn bounded(a: Allocator, envp: common.proc.Envp, argv: []const []const u8, config: Py) error{ Publisher, OutOfMemory }!Bounded {
    const secs = timeoutSeconds(config);
    const ms_raw: u32 = @intFromFloat(@min(@max(secs, 0) * 1000, 4.0e9));
    const ms: u32 = if (secs > 0 and ms_raw == 0) 1 else ms_raw;
    const r = common.proc.run(a, argv[0], argv, envp, .{
        .stdout_limit = output_limit,
        .stdout_overflow = .truncate,
        .stderr_limit = output_limit,
        .timeout_ms = ms,
        .grace_ms = 0,
        .end_with_leader = true,
        .wait_for_group = true,
        .exec_error = true,
        .pgid_out = &ledger_pgid,
    }) catch |err| switch (err) {
        error.TimedOut => return publisherError(a, "{s} {s} {s} timed out after {s}s", .{ argv[0], argv[1], argv[2], timeoutText(a, config) }),
        error.OutOfMemory => return error.OutOfMemory,
        else => return publisherError(a, "cannot start {s}: {s}", .{ argv[0], main_mod.osError(a, err, argv[0]) }),
    };
    return .{ .code = r.term.code(), .stdout = try common.pytext.decodeReplace(a, r.stdout), .stderr = try common.pytext.decodeReplace(a, r.stderr) };
}

fn lastChars(t: []const u8, n: usize) []const u8 {
    return if (t.len > n) t[t.len - n ..] else t;
}

pub fn isHex64(x: []const u8) bool {
    if (x.len != 64) return false;
    for (x) |c| if (!(std.ascii.isDigit(c) or (c >= 'a' and c <= 'f'))) return false;
    return true;
}

/// The summary line: "(appended|already recorded) record N id HEX; head
/// size N root HEX" with an optional "; ..." tail.
fn parseSummary(line: []const u8) ?struct { replayed: bool, index: u64, id: []const u8, size: u64, root: []const u8 } {
    var rest = line;
    var replayed = false;
    if (std.mem.startsWith(u8, rest, "appended record ")) {
        rest = rest["appended record ".len..];
    } else if (std.mem.startsWith(u8, rest, "already recorded record ")) {
        rest = rest["already recorded record ".len..];
        replayed = true;
    } else return null;
    const sp = std.mem.findScalar(u8, rest, ' ') orelse return null;
    const index = std.fmt.parseInt(u64, rest[0..sp], 10) catch return null;
    rest = rest[sp..];
    if (!std.mem.startsWith(u8, rest, " id ")) return null;
    rest = rest[4..];
    if (rest.len < 64 or !isHex64(rest[0..64])) return null;
    const id = rest[0..64];
    rest = rest[64..];
    if (!std.mem.startsWith(u8, rest, "; head size ")) return null;
    rest = rest["; head size ".len..];
    const sp2 = std.mem.findScalar(u8, rest, ' ') orelse return null;
    const size = std.fmt.parseInt(u64, rest[0..sp2], 10) catch return null;
    rest = rest[sp2..];
    if (!std.mem.startsWith(u8, rest, " root ")) return null;
    rest = rest[6..];
    if (rest.len < 64 or !isHex64(rest[0..64])) return null;
    const root = rest[0..64];
    rest = rest[64..];
    if (rest.len != 0 and !std.mem.startsWith(u8, rest, "; ")) return null;
    if (std.mem.findScalar(u8, rest, '\n') != null) return null;
    return .{ .replayed = replayed, .index = index, .id = id, .size = size, .root = root };
}

fn verifyAt(a: Allocator, envp: common.proc.Envp, config: Py, index: u64) error{ Publisher, OutOfMemory }!void {
    var pkb: std.ArrayList(u8) = .empty;
    try pyfmt.str(&pkb, a, pyfmt.get(config, "public_key"));
    const argv = [_][]const u8{ s(pyfmt.get(config, "eb_stack")), "ledger", "verify", "--log", s(pyfmt.get(config, "log")), "--public-key", pkb.items, "--record", try a.print("{d}", .{index}), "--head", s(pyfmt.get(config, "head")), "--origin", s(pyfmt.get(config, "origin")) };
    const n: usize = if (pyfmt.get(config, "submitter") != null) argv.len else argv.len - 2;
    const v = try bounded(a, envp, argv[0..n], config);
    if (v.code != 0) return publisherError(a, "eb-stack ledger verify exited {d}: {s}", .{ v.code, lastChars(std.mem.trim(u8, v.stderr, " \t\n\r"), 500) });
}

fn append(a: Allocator, envp: common.proc.Envp, config: Py, record_path: []const u8, expected: Py) error{ Publisher, OutOfMemory }!Py {
    const ebs = s(pyfmt.get(config, "eb_stack"));
    const head = s(pyfmt.get(config, "head"));
    const log_path = s(pyfmt.get(config, "log"));
    const local = [_][]const u8{ ebs, "ledger", "append", record_path, "--log", log_path, "--key", s(pyfmt.get(config, "key")), "--head-out", head };
    const remote = [_][]const u8{ s(pyfmt.get(config, "submitter")), "ledger", "append", record_path, "--log", log_path, "--head-out", head, "--origin", s(pyfmt.get(config, "origin")) };
    const delegated = pyfmt.get(config, "submitter") != null;
    const r = try bounded(a, envp, if (delegated) &remote else &local, config);
    if (delegated and r.code != 0) return publisherError(a, "ledger submitter exited {d}", .{r.code});
    if (r.code != 0) return publisherError(a, "eb-stack ledger append exited {d}: {s}", .{ r.code, lastChars(std.mem.trim(u8, r.stderr, " \t\n\r"), 500) });
    const out = std.mem.trim(u8, r.stdout, " \t\n\r");
    const first = out[0 .. std.mem.findAny(u8, out, "\n\r") orelse out.len];
    const m = parseSummary(first) orelse {
        if (delegated) return publisherError(a, "ledger submitter printed no receipt", .{});
        var rp: std.ArrayList(u8) = .empty;
        try common.pytext.reprStr(&rp, a, lastChars(out, 500));
        return publisherError(a, "eb-stack ledger append printed no receipt: {s}", .{rp.items});
    };
    const rec = readJsonFile(a, record_path, 64 << 20) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SymLink => return publisherError(a, "cannot read {s}: symlink", .{record_path}),
        else => return publisherError(a, "cannot read {s}", .{record_path}),
    };
    if (delegated and !try sameRecord(a, rec, expected))
        return publisherError(a, "ledger submission changed the pending record", .{});
    const logged = readLogObject(a, log_path, m.index) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SymLink => return publisherError(a, "cannot read ledger {s}: symlink", .{log_path}),
        else => return publisherError(a, "ledger record {d} is not the appended record", .{m.index}),
    };
    const head_v = readJsonFile(a, head, 64 << 20) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SymLink => return publisherError(a, "cannot read head {s}: symlink", .{head}),
        else => return publisherError(a, "cannot read head {s}: not valid JSON", .{head}),
    };
    const hs = pyfmt.get(head_v, "size");
    const hr = pyfmt.get(head_v, "root");
    const size_ok = hs != null and hs.? == .int and hs.?.int == @as(i64, @intCast(m.size));
    const root_ok = hr != null and hr.? == .str and std.mem.eql(u8, hr.?.str, m.root);
    if (!size_ok or !root_ok or m.index >= m.size) {
        var bs: std.ArrayList(u8) = .empty;
        var br: std.ArrayList(u8) = .empty;
        try pyfmt.str(&bs, a, hs);
        try pyfmt.str(&br, a, hr);
        return publisherError(a, "head {s} is size {s} root {s}, not the reported size {d} root {s} covering record {d}", .{ head, bs.items, br.items, m.size, m.root, m.index });
    }
    if (!try logNamesRecord(a, logged, rec, m.index, m.id)) return publisherError(a, "ledger record {d} is not the appended record", .{m.index});
    const pk = pyfmt.get(config, "public_key");
    const verified = pk != null and pyfmt.truthy(pk);
    if (verified) try verifyAt(a, envp, config, m.index);
    return .{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "index", .value = .{ .int = @intCast(m.index) } },
        .{ .key = "id", .value = Py.s(try a.dupe(u8, m.id)) },
        .{ .key = "head_size", .value = .{ .int = @intCast(m.size) } },
        .{ .key = "head_root", .value = Py.s(try a.dupe(u8, m.root)) },
        .{ .key = "replayed", .value = .{ .bool = m.replayed } },
        .{ .key = "verified", .value = .{ .bool = verified } },
    }) };
}

/// _pending_message: "N ledger event(s) not acknowledged (ERROR); RETRY",
/// with the error of the first pending event and the command that delivers
/// it, such as "run resume".
pub fn pendingMessage(a: Allocator, left: []const Py, retry: []const u8) []const u8 {
    var e: std.ArrayList(u8) = .empty;
    pyfmt.str(&e, a, pyfmt.get(left[0], "error")) catch oom();
    return a.print("{d} ledger event(s) not acknowledged ({s}); {s}", .{ left.len, e.items, retry }) catch "";
}

test "parseSummary" {
    const h = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const line = "appended record 3 id " ++ h ++ "; head size 4 root " ++ h ++ "; tiles 2";
    const m = parseSummary(line).?;
    try std.testing.expectEqual(@as(u64, 3), m.index);
    try std.testing.expect(!m.replayed);
    try std.testing.expect(parseSummary("appended record x id " ++ h) == null);
}

test "isPositiveTimeout rejects non-finite and non-positive values" {
    try std.testing.expect(isPositiveTimeout(.{ .int = 120 }));
    try std.testing.expect(isPositiveTimeout(.{ .float = 0.5 }));
    try std.testing.expect(!isPositiveTimeout(.{ .int = 0 }));
    try std.testing.expect(!isPositiveTimeout(.{ .float = 0.0 }));
    try std.testing.expect(!isPositiveTimeout(.{ .float = -1.0 }));
    try std.testing.expect(!isPositiveTimeout(.{ .float = std.math.nan(f64) }));
    try std.testing.expect(!isPositiveTimeout(.{ .float = std.math.inf(f64) }));
}

test "loadConfig reports EINVAL for non-regular paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const root = try fsx.mkdtemp(a, "/tmp", "publish-load-config-");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};

    const dir_path = try a.print("{s}/dir", .{root});
    var zdir: [sys.path_max:0]u8 = undefined;
    try std.testing.expectEqual(
        linux.E.SUCCESS,
        linux.errno(linux.mkdirat(fsx.cwd, (try sys.z(&zdir, dir_path)).ptr, 0o700)),
    );

    const fifo_path = try a.print("{s}/fifo", .{root});
    var zfifo: [sys.path_max:0]u8 = undefined;
    try std.testing.expectEqual(
        linux.E.SUCCESS,
        linux.errno(linux.mknodat(linux.AT.FDCWD, (try sys.z(&zfifo, fifo_path)).ptr, linux.S.IFIFO | 0o600, 0)),
    );

    const dir_link = try a.print("{s}/dir-link", .{root});
    var ztarget: [sys.path_max:0]u8 = undefined;
    var zlink: [sys.path_max:0]u8 = undefined;
    try std.testing.expectEqual(
        linux.E.SUCCESS,
        linux.errno(linux.symlinkat((try sys.z(&ztarget, dir_path)).ptr, linux.AT.FDCWD, (try sys.z(&zlink, dir_link)).ptr)),
    );

    for ([_][]const u8{ dir_path, fifo_path, dir_link }) |p| {
        var why: []const u8 = "";
        try std.testing.expectError(error.Refused, loadConfig(a, p, &why));
        const expected = try a.print("cannot read ledger config {s}: [Errno 22] Invalid argument: '{s}'", .{ p, p });
        try std.testing.expectEqualStrings(expected, why);
    }
    try std.testing.expectEqual(error.SymLink, mapConfigOpenError(error.SymLink));
}

test "enqueue accepts same event across timestamps and refuses tampered record" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const root = try fsx.mkdtemp(a, "/tmp", "publish-enqueue-");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};

    const build_entry = Py{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "event_id", .value = Py.s("eb-staged-rebuild/scope/run1/all/demo/1.lua/started") },
    }) };
    const rec1 = Py{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "ts", .value = Py.s("2026-12-19T00:00:01Z") },
        .{ .key = "stage", .value = Py.s("started") },
        .{ .key = "build", .value = build_entry },
    }) };
    const rec2_new_ts = Py{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "ts", .value = Py.s("2026-12-19T00:00:09Z") },
        .{ .key = "stage", .value = Py.s("started") },
        .{ .key = "build", .value = build_entry },
    }) };
    const rec3_tampered = Py{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "ts", .value = Py.s("2026-12-19T00:00:09Z") },
        .{ .key = "stage", .value = Py.s("finished") },
        .{ .key = "build", .value = build_entry },
    }) };

    var why: []const u8 = "";
    try enqueue(a, root, &.{rec1}, .{}, "outbox.started", &why);
    try enqueue(a, root, &.{rec2_new_ts}, .{}, "outbox.started", &why);
    const loaded = try load(a, root, &why);
    const events = pyfmt.get(loaded, "events").?.list;
    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expectEqualStrings("2026-12-19T00:00:01Z", s(pyfmt.get(pyfmt.get(events[0], "record").?, "ts")));

    try std.testing.expectError(error.Refused, enqueue(a, root, &.{rec3_tampered}, .{}, "outbox.started", &why));
    try std.testing.expect(std.mem.indexOf(u8, why, "does not match the publication record") != null);
}
