//! Crash-aware directory exchange delegated to `zig_common.swap`, using
//! `run.pinStageParent` to pin parent directories relative to the recorded
//! prefix.
const std = @import("std");
const pathwalk = @import("pathwalk.zig");
const linux = std.os.linux;
const common = @import("zig_common");
const main_mod = @import("main.zig");
const run_mod = @import("run.zig");
const prefix_mod = @import("prefix.zig");

const sys = common.sys;
const atomic = common.atomic;
const impl = common.swap;
const Allocator = std.mem.Allocator;

pub const fallback_hold_suffix = impl.fallback_hold_suffix;
pub const Method = impl.Method;
pub const Why = impl.Why;
pub const Error = impl.Error;
pub const Ops = impl.Ops;
pub const ops = impl.ops;

pub const landedStop = impl.landedStop;
pub const clearLandedStop = impl.clearLandedStop;
pub const armLandedRenameFlush = impl.armLandedRenameFlush;
pub const disarmLandedFault = impl.disarmLandedFault;
const realRename = impl.realRename;

fn kindOf(p: []const u8) []const u8 {
    return main_mod.lstatKind(p);
}

fn pinnedParentWrapper(path: []const u8) sys.Error!impl.PinnedParent {
    const p = run_mod.pinStageParent("/", path) catch |err| switch (err) {
        error.Outside => return error.NotDir,
        else => |e| return e,
    };
    return .{ .fd = p.fd, .name = p.name };
}

fn ensurePinOps() void {
    impl.setPinOps(.{ .pin_parent = pinnedParentWrapper });
}

fn fsyncPinned(path: []const u8) sys.Error!void {
    ensurePinOps();
    return impl.fsyncPinned(path);
}

pub fn recoverInterrupted(a: Allocator, live_in: []const u8, staged_in: []const u8, why: *Why) Error!void {
    ensurePinOps();
    return impl.recoverInterrupted(a, live_in, staged_in, why);
}

pub fn swapDirectories(a: Allocator, live_in: []const u8, staged_in: []const u8, allow_exchange: bool, allow_fallback: bool, faults: atomic.Faults, step_prefix: []const u8, why: *Why) Error!Method {
    ensurePinOps();
    return impl.swapDirectories(a, live_in, staged_in, allow_exchange, allow_fallback, faults, step_prefix, why);
}

fn isEntry(k: []const u8) bool {
    return std.mem.eql(u8, k, "dir") or std.mem.eql(u8, k, "symlink");
}

fn bothDirs(first: []const u8, second: []const u8) bool {
    return std.mem.eql(u8, kindOf(first), "dir") and std.mem.eql(u8, kindOf(second), "dir");
}

fn entryFail(a: Allocator, why: *Why, kind: Error, comptime f: []const u8, args: anytype) Error {
    why.msg = a.print(f, args) catch "swap failed";
    return kind;
}

fn entryText(a: Allocator, e: linux.E) []const u8 {
    return a.print("[Errno {d}] renameat2(RENAME_EXCHANGE): {s}", .{ @backingInt(e), sys.errnoText(e) orelse @tagName(e) }) catch "swap failed";
}

fn entryExchange(first: []const u8, second: []const u8) linux.E {
    var za: [sys.path_max:0]u8 = undefined;
    var zb: [sys.path_max:0]u8 = undefined;
    const x = sys.z(&za, first) catch return .NAMETOOLONG;
    const y = sys.z(&zb, second) catch return .NAMETOOLONG;
    return ops.exchange(x, y);
}

/// One rename of the hold sequence. The destination has to be missing.
fn entryRename(a: Allocator, from: []const u8, to: []const u8, why: *Why) Error!void {
    if (!std.mem.eql(u8, kindOf(to), "missing"))
        return entryFail(a, why, error.Failed, "refusing to replace an existing path: {s}", .{to});
    impl.clearLandedStop();
    ops.rename(from, to) catch |err| {
        const text = main_mod.osError(a, err, from);
        if (impl.landedStop()) return entryFail(a, why, error.NeedsIntervention, "rename landed but its close or flush failed for {s}: {s}", .{ from, text });
        return entryFail(a, why, error.Failed, "{s}", .{text});
    };
}

fn entrySync(a: Allocator, live: []const u8, why: *Why) Error!void {
    const parent = std.fs.path.dirname(live) orelse "/";
    impl.clearLandedStop();
    ops.sync_dir(parent) catch |err| {
        const text = main_mod.osError(a, err, parent);
        if (impl.landedStop()) return entryFail(a, why, error.NeedsIntervention, "swap landed but its close or flush failed for {s}: {s}", .{ live, text });
        return entryFail(a, why, error.Failed, "{s}", .{text});
    };
}

fn entryRestore(a: Allocator, live: []const u8, other: []const u8, hold: []const u8, why: *Why) Error!void {
    const lk = kindOf(live);
    const ok = kindOf(other);
    const hk = kindOf(hold);
    if (std.mem.eql(u8, hk, "missing")) return;
    if (!isEntry(hk)) return entryFail(a, why, error.NeedsIntervention, "fallback recovery path is neither a directory nor a link: {s}", .{hold});
    if (std.mem.eql(u8, lk, "missing") and isEntry(ok)) {
        try entryRename(a, hold, live, why);
    } else if (isEntry(lk) and std.mem.eql(u8, ok, "missing")) {
        try entryRename(a, live, other, why);
        try entryRename(a, hold, live, why);
    } else {
        return entryFail(a, why, error.NeedsIntervention, "cannot recover interrupted fallback swap: live={s}, other={s}, hold={s}", .{ lk, ok, hk });
    }
    try entrySync(a, live, why);
}

/// Repair a fallback exchange of two sibling entries, each a real directory
/// or a symbolic link, that a crash stopped half way: the names go back as
/// they were before the exchange began.
pub fn recoverEntries(a: Allocator, live_in: []const u8, other_in: []const u8, why: *Why) Error!void {
    const live = common.fsx.absPath(a, live_in) catch return entryFail(a, why, error.Failed, "cannot resolve {s}", .{live_in});
    const other = common.fsx.absPath(a, other_in) catch return entryFail(a, why, error.Failed, "cannot resolve {s}", .{other_in});
    const hold = a.print("{s}" ++ fallback_hold_suffix, .{other}) catch return error.Failed;
    const hk = kindOf(hold);
    if (std.mem.eql(u8, hk, "missing")) return;
    const lk = kindOf(live);
    const ok = kindOf(other);
    const plain = (std.mem.eql(u8, lk, "dir") or std.mem.eql(u8, lk, "missing")) and
        (std.mem.eql(u8, ok, "dir") or std.mem.eql(u8, ok, "missing")) and std.mem.eql(u8, hk, "dir");
    if (plain) return recoverInterrupted(a, live, other, why);
    ensurePinOps();
    defer ops.sync_dir(std.fs.path.dirname(live) orelse "/") catch {};
    try entryRestore(a, live, other, hold, why);
    if (!std.mem.eql(u8, kindOf(hold), "missing")) return entryFail(a, why, error.NeedsIntervention, "fallback recovery left its hold path behind: {s}", .{hold});
}

/// Exchange two sibling entries `live_in` and `other_in`, each a real
/// directory or a symbolic link; afterwards `other_in` holds what `live_in`
/// held. Two real directories go through `swapDirectories`.
///
/// `renameat2(RENAME_EXCHANGE)` does it in one call. Where the filesystem
/// refuses the flag, three renames through the hold name
/// `<other>.fallback-old` do it: live to hold, other to live, hold to other.
/// rename(2) cannot put a directory over a link or a link over a directory,
/// so the live name is missing between the first two renames; a failure
/// before a rename restores the names, and `recoverEntries` finishes the
/// restoring after a crash.
pub fn swapEntries(a: Allocator, live_in: []const u8, other_in: []const u8, allow_exchange: bool, allow_fallback: bool, faults: atomic.Faults, step_prefix: []const u8, why: *Why) Error!Method {
    if (bothDirs(live_in, other_in)) return swapDirectories(a, live_in, other_in, allow_exchange, allow_fallback, faults, step_prefix, why);
    ensurePinOps();
    impl.clearLandedStop();
    const live = common.fsx.absPath(a, live_in) catch return entryFail(a, why, error.Failed, "cannot resolve {s}", .{live_in});
    const other = common.fsx.absPath(a, other_in) catch return entryFail(a, why, error.Failed, "cannot resolve {s}", .{other_in});
    try recoverEntries(a, live, other, why);
    if (!std.mem.eql(u8, std.fs.path.dirname(live) orelse "", std.fs.path.dirname(other) orelse ""))
        return entryFail(a, why, error.Refused, "the live and staged entries must be siblings", .{});
    for ([_][2][]const u8{ .{ "live", live }, .{ "staged", other } }) |pair| {
        const k = kindOf(pair[1]);
        if (!isEntry(k)) return entryFail(a, why, error.Refused, "{s} swap path is {s}, not a real directory or a symbolic link: {s}", .{ pair[0], k, pair[1] });
    }
    const parent = std.fs.path.dirname(live) orelse "/";
    if (allow_exchange) {
        const before = a.print("{s}.exchange.before", .{step_prefix}) catch step_prefix;
        if (faults.fails(before)) {
            why.msg = a.print("[Errno 5] injected failure at {s}", .{before}) catch "swap failed";
            return error.Failed;
        }
        const e = entryExchange(live, other);
        if (impl.landedStop()) {
            return entryFail(a, why, error.NeedsIntervention, "RENAME_EXCHANGE landed but its close or flush failed for {s}: {s}", .{ live, entryText(a, e) });
        }
        if (e == .SUCCESS) {
            const after = a.print("{s}.exchange.after", .{step_prefix}) catch step_prefix;
            if (faults.fails(after)) {
                ops.sync_dir(parent) catch {};
                why.msg = a.print("[Errno 5] injected failure at {s}", .{after}) catch "swap failed";
                return error.NeedsIntervention;
            }
            try entrySync(a, live, why);
            return .@"renameat2-exchange";
        }
        if (e != .INVAL and e != .NOSYS and e != .OPNOTSUPP) return entryFail(a, why, error.Failed, "{s}", .{entryText(a, e)});
        if (!allow_fallback) return entryFail(a, why, error.Failed, "{s}", .{entryText(a, e)});
    }
    if (!allow_fallback) return entryFail(a, why, error.Failed, "RENAME_EXCHANGE is required", .{});
    const hold = a.print("{s}" ++ fallback_hold_suffix, .{other}) catch return error.Failed;
    defer ops.sync_dir(parent) catch {};
    fallback: {
        const names = [_][]const u8{ "live-to-hold", "staged-to-live", "hold-to-staged" };
        const from = [_][]const u8{ live, other, hold };
        const to = [_][]const u8{ hold, live, other };
        for (names, from, to) |name, f, t| {
            const step = a.print("{s}.fallback.{s}", .{ step_prefix, name }) catch step_prefix;
            if (faults.fails(step)) {
                why.msg = a.print("[Errno 5] injected failure at {s}", .{step}) catch "swap failed";
                break :fallback;
            }
            entryRename(a, f, t, why) catch |err| {
                if (err == error.NeedsIntervention) return err;
                break :fallback;
            };
        }
        try entrySync(a, live, why);
        return .@"rename-fallback";
    }
    const first = why.msg;
    var inner: Why = .{};
    entryRestore(a, live, other, hold, &inner) catch
        return entryFail(a, why, error.NeedsIntervention, "fallback swap failed and could not restore {s}: {s}", .{ live, inner.msg });
    why.msg = first;
    return error.Failed;
}

test "swap exchanges two sibling directories and back" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const base = try a.print("/tmp/esr-swap-{d}", .{linux.getpid()});
    defer common.fsx.deleteTree(a, common.fsx.cwd, base) catch {};
    const live = try a.print("{s}/live", .{base});
    const staged = try a.print("{s}/.live.new", .{base});
    try atomic.makedirs(try a.print("{s}/L", .{live}));
    try atomic.makedirs(try a.print("{s}/S", .{staged}));
    var why: Why = .{};
    for ([_]bool{ true, false }) |allow| {
        _ = try swapDirectories(a, live, staged, allow, true, .{}, "swap", &why);
        try std.testing.expectEqualStrings("dir", kindOf(try a.print("{s}/S", .{live})));
        _ = try swapDirectories(a, live, staged, allow, true, .{}, "swap", &why);
        try std.testing.expectEqualStrings("dir", kindOf(try a.print("{s}/L", .{live})));
    }
    try std.testing.expectError(error.Refused, swapDirectories(a, live, base, true, true, .{}, "swap", &why));
}

// Ports of tests/test_swap.py. Each failure the Python test raises through
// its own rename or exchange_call (or a FaultInjector before that call) is
// the same call failing here through `ops`.
const testing = std.testing;

const Pair = struct { base: []const u8, live: []const u8, staged: []const u8 };

fn testPair(a: Allocator, name: []const u8) !Pair {
    const base = try a.print("/tmp/esr-swap-{s}-{d}", .{ name, linux.getpid() });
    common.fsx.deleteTree(a, common.fsx.cwd, base) catch {};
    const live = try a.print("{s}/live", .{base});
    const staged = try a.print("{s}/.live.staged", .{base});
    try atomic.makedirs(live);
    try atomic.makedirs(staged);
    var why: atomic.Why = .{};
    try atomic.atomicWrite(a, try a.print("{s}/PAYLOAD", .{live}), "old\n", .{}, &why);
    try atomic.atomicWrite(a, try a.print("{s}/PAYLOAD", .{staged}), "new\n", .{}, &why);
    return .{ .base = base, .live = live, .staged = staged };
}

fn payload(a: Allocator, dir: []const u8) ![]const u8 {
    const f = try pathwalk.openFile(try a.print("{s}/PAYLOAD", .{dir}), false);
    defer sys.close(f.fd);
    return common.fsx.readAll(a, f.fd, 64);
}

fn expectOriginal(a: Allocator, p: Pair) !void {
    try testing.expectEqualStrings("old\n", try payload(a, p.live));
    try testing.expectEqualStrings("new\n", try payload(a, p.staged));
    try testing.expectEqualStrings("missing", kindOf(try a.print("{s}" ++ fallback_hold_suffix, .{p.staged})));
}

fn expectSwapped(a: Allocator, p: Pair) !void {
    try testing.expectEqualStrings("new\n", try payload(a, p.live));
    try testing.expectEqualStrings("old\n", try payload(a, p.staged));
    try testing.expectEqualStrings("missing", kindOf(try a.print("{s}" ++ fallback_hold_suffix, .{p.staged})));
}

var failing_call: usize = 0;
var calls: usize = 0;

fn failingRename(from: []const u8, to: []const u8) sys.Error!void {
    calls += 1;
    if (calls == failing_call) return error.Unexpected;
    return realRename(from, to);
}

fn failingSync(path: []const u8) sys.Error!void {
    calls += 1;
    if (calls == failing_call) return error.Unexpected;
    return atomic.fsyncDir(path);
}

fn deniedExchange(_: [:0]const u8, _: [:0]const u8) linux.E {
    return .PERM;
}

var exchange_errno: linux.E = .NOSPC;

fn configuredExchange(_: [:0]const u8, _: [:0]const u8) linux.E {
    return exchange_errno;
}

fn unsupportedExchange(_: [:0]const u8, _: [:0]const u8) linux.E {
    return .OPNOTSUPP;
}

test "a failed parent flush names the parent directory" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try testPair(a, "parent");
    defer common.fsx.deleteTree(a, common.fsx.cwd, p.base) catch {};
    defer ops.* = .{};
    calls = 0;
    failing_call = 1;
    ops.sync_dir = failingSync;
    var why: Why = .{};
    try testing.expectError(error.NeedsIntervention, swapDirectories(a, p.live, p.staged, true, true, .{}, "swap", &why));
    const parent = std.fs.path.dirname(p.live).?;
    try testing.expect(std.mem.indexOf(u8, why.msg, parent) != null);
    try testing.expect(std.mem.indexOf(u8, why.msg, p.live) == null);
    ops.* = .{};
    try expectSwapped(a, p);
}

test "an exchange whose sync fails keeps the landed names" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try testPair(a, "after");
    defer common.fsx.deleteTree(a, common.fsx.cwd, p.base) catch {};
    defer ops.* = .{};
    calls = 0;
    failing_call = 1;
    ops.sync_dir = failingSync;
    var why: Why = .{};
    try testing.expectError(error.NeedsIntervention, swapDirectories(a, p.live, p.staged, true, true, .{}, "swap", &why));
    ops.* = .{};
    try expectSwapped(a, p);
}

test "a parent sync that fails after an exchange stops for intervention" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try testPair(a, "undo-flush-fail");
    defer common.fsx.deleteTree(a, common.fsx.cwd, p.base) catch {};
    defer ops.* = .{};
    calls = 0;
    failing_call = 1;
    ops.sync_dir = failingSync;
    var why: Why = .{};
    try testing.expectError(error.NeedsIntervention, swapDirectories(a, p.live, p.staged, true, true, .{}, "swap", &why));
    const parent = std.fs.path.dirname(p.live).?;
    try testing.expect(std.mem.indexOf(u8, why.msg, parent) != null);
    try testing.expect(std.mem.indexOf(u8, why.msg, p.live) == null);
    ops.* = .{};
    try expectSwapped(a, p);
}

test "an exchange error other than unsupported leaves live unchanged" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try testPair(a, "denied");
    defer common.fsx.deleteTree(a, common.fsx.cwd, p.base) catch {};
    defer ops.* = .{};
    ops.exchange = deniedExchange;
    var why: Why = .{};
    try testing.expectError(error.Failed, swapDirectories(a, p.live, p.staged, true, true, .{}, "swap", &why));
    try testing.expectEqualStrings("[Errno 1] renameat2(RENAME_EXCHANGE): Operation not permitted", why.msg);
    ops.* = .{};
    try expectOriginal(a, p);
}

test "a full or read-only exchange names the live directory" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    defer ops.* = .{};
    const cases = [_]linux.E{ .NOSPC, .ROFS, .DQUOT };
    for (cases) |errno_value| {
        const p = try testPair(a, "full");
        defer common.fsx.deleteTree(a, common.fsx.cwd, p.base) catch {};
        exchange_errno = errno_value;
        ops.exchange = configuredExchange;
        var why: Why = .{};
        try testing.expectError(error.Failed, swapDirectories(a, p.live, p.staged, true, true, .{}, "swap", &why));
        try testing.expect(std.mem.indexOf(u8, why.msg, "[Errno ") != null);
        try testing.expect(std.mem.indexOf(u8, why.msg, "renameat2(RENAME_EXCHANGE): ") != null);
        try testing.expect(std.mem.indexOf(u8, why.msg, p.live) != null);
        try testing.expect(std.mem.endsWith(u8, why.msg, "'"));
        ops.* = .{};
        try expectOriginal(a, p);
    }
}

test "an unsupported exchange uses the fallback" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try testPair(a, "unsupported");
    defer common.fsx.deleteTree(a, common.fsx.cwd, p.base) catch {};
    defer ops.* = .{};
    ops.exchange = unsupportedExchange;
    var why: Why = .{};
    try testing.expectEqual(Method.@"rename-fallback", try swapDirectories(a, p.live, p.staged, true, true, .{}, "swap", &why));
    ops.* = .{};
    try testing.expectEqualStrings("new\n", try payload(a, p.live));
    try testing.expectEqualStrings("old\n", try payload(a, p.staged));
}

test "an unsupported exchange is refused when fallback is disabled" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try testPair(a, "required");
    defer common.fsx.deleteTree(a, common.fsx.cwd, p.base) catch {};
    defer ops.* = .{};
    ops.exchange = unsupportedExchange;
    var why: Why = .{};
    try testing.expectError(error.Failed, swapDirectories(a, p.live, p.staged, true, false, .{}, "swap", &why));
    try testing.expectEqualStrings("[Errno 95] renameat2(RENAME_EXCHANGE): Operation not supported", why.msg);
    ops.* = .{};
    try expectOriginal(a, p);
}

test "every failed fallback rename or sync restores live" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    defer ops.* = .{};
    // Calls 1-3 are the three renames, call 4 the parent sync.
    for (1..5) |k| {
        const p = try testPair(a, "fallback");
        defer common.fsx.deleteTree(a, common.fsx.cwd, p.base) catch {};
        calls = 0;
        failing_call = k;
        ops.rename = failingRename;
        ops.sync_dir = if (k == 4) failingSync else atomic.fsyncDir;
        var why: Why = .{};
        // A flush after the three renames has landed keeps the new names.
        // An earlier rename failure still restores the original names.
        if (k == 4) {
            try testing.expectError(error.NeedsIntervention, swapDirectories(a, p.live, p.staged, false, true, .{}, "swap", &why));
            ops.* = .{};
            try expectSwapped(a, p);
        } else {
            try testing.expectError(error.Failed, swapDirectories(a, p.live, p.staged, false, true, .{}, "swap", &why));
            ops.* = .{};
            try expectOriginal(a, p);
        }
    }
}

test "recovery after the first fallback rename" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try testPair(a, "recover1");
    defer common.fsx.deleteTree(a, common.fsx.cwd, p.base) catch {};
    const hold = try a.print("{s}" ++ fallback_hold_suffix, .{p.staged});
    try realRename(p.live, hold);
    var why: Why = .{};
    try recoverInterrupted(a, p.live, p.staged, &why);
    try expectOriginal(a, p);
}

test "recovery after the second fallback rename" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try testPair(a, "recover2");
    defer common.fsx.deleteTree(a, common.fsx.cwd, p.base) catch {};
    const hold = try a.print("{s}" ++ fallback_hold_suffix, .{p.staged});
    try realRename(p.live, hold);
    try realRename(p.staged, p.live);
    var why: Why = .{};
    try recoverInterrupted(a, p.live, p.staged, &why);
    try expectOriginal(a, p);
}

fn linkTo(target: []const u8, link: []const u8) !void {
    var zt: [sys.path_max:0]u8 = undefined;
    var zl: [sys.path_max:0]u8 = undefined;
    const left = try sys.z(&zt, target);
    const right = try sys.z(&zl, link);
    try testing.expect(linux.errno(linux.symlinkat(left.ptr, linux.AT.FDCWD, right.ptr)) == .SUCCESS);
}

fn linkText(a: Allocator, path: []const u8) ![]const u8 {
    var zb: [sys.path_max:0]u8 = undefined;
    var buf: [sys.path_max]u8 = undefined;
    const z = try sys.z(&zb, path);
    const n = try sys.call(linux.readlinkat, .{ linux.AT.FDCWD, z.ptr, &buf, buf.len });
    return a.dupe(u8, buf[0..n]);
}

test "an occupied fallback hold is not an interrupted swap" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const outside = try a.print("/tmp/esr-outside-{d}", .{linux.getpid()});
    defer common.fsx.deleteTree(a, common.fsx.cwd, outside) catch {};
    try atomic.makedirs(outside);
    var note: atomic.Why = .{};
    try atomic.atomicWrite(a, try a.print("{s}/PAYLOAD", .{outside}), "kept\n", .{}, &note);

    const linked = try testPair(a, "hold-link");
    defer common.fsx.deleteTree(a, common.fsx.cwd, linked.base) catch {};
    const link_hold = try a.print("{s}" ++ fallback_hold_suffix, .{linked.staged});
    try linkTo(outside, link_hold);
    var why: Why = .{};
    try testing.expectEqual(Method.@"renameat2-exchange", try swapDirectories(a, linked.live, linked.staged, true, true, .{}, "swap", &why));
    try testing.expectEqualStrings("new\n", try payload(a, linked.live));
    try testing.expectEqualStrings("old\n", try payload(a, linked.staged));
    try testing.expectEqualStrings(outside, try linkText(a, link_hold));
    try testing.expectEqualStrings("kept\n", try payload(a, outside));

    const parked = try testPair(a, "hold-dir");
    defer common.fsx.deleteTree(a, common.fsx.cwd, parked.base) catch {};
    const dir_hold = try a.print("{s}" ++ fallback_hold_suffix, .{parked.staged});
    try atomic.makedirs(dir_hold);
    try atomic.atomicWrite(a, try a.print("{s}/PAYLOAD", .{dir_hold}), "kept\n", .{}, &note);
    try testing.expectEqual(Method.@"renameat2-exchange", try swapDirectories(a, parked.live, parked.staged, true, true, .{}, "swap", &why));
    try testing.expectEqualStrings("kept\n", try payload(a, dir_hold));
    try testing.expectEqualStrings("new\n", try payload(a, parked.live));

    const blocked = try testPair(a, "hold-fallback");
    defer common.fsx.deleteTree(a, common.fsx.cwd, blocked.base) catch {};
    const blocked_hold = try a.print("{s}" ++ fallback_hold_suffix, .{blocked.staged});
    try linkTo(outside, blocked_hold);
    try testing.expectError(error.Failed, swapDirectories(a, blocked.live, blocked.staged, false, true, .{}, "swap", &why));
    try testing.expect(std.mem.startsWith(u8, why.msg, "refusing to replace an existing path: "));
    try testing.expect(std.mem.indexOf(u8, why.msg, blocked_hold) != null);
    try testing.expectEqualStrings("old\n", try payload(a, blocked.live));
    try testing.expectEqualStrings("new\n", try payload(a, blocked.staged));
    try testing.expectEqualStrings(outside, try linkText(a, blocked_hold));
    try testing.expectEqualStrings("kept\n", try payload(a, outside));
}

test "an occupied directory hold fails the fallback before any rename" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try testPair(a, "hold-refuse");
    defer common.fsx.deleteTree(a, common.fsx.cwd, p.base) catch {};
    const hold = try a.print("{s}" ++ fallback_hold_suffix, .{p.staged});
    try atomic.makedirs(hold);
    var note: atomic.Why = .{};
    try atomic.atomicWrite(a, try a.print("{s}/PAYLOAD", .{hold}), "kept\n", .{}, &note);
    var why: Why = .{};
    try testing.expectError(error.Failed, swapDirectories(a, p.live, p.staged, false, true, .{}, "swap", &why));
    try testing.expect(std.mem.startsWith(u8, why.msg, "refusing to replace an existing path: "));
    try testing.expect(std.mem.indexOf(u8, why.msg, hold) != null);
    try testing.expectEqualStrings("old\n", try payload(a, p.live));
    try testing.expectEqualStrings("new\n", try payload(a, p.staged));
    try testing.expectEqualStrings("kept\n", try payload(a, hold));
    try testing.expectEqualStrings("dir", kindOf(p.live));
    try testing.expectEqualStrings("dir", kindOf(p.staged));
}

test "a parent flush uses the pinned directory and does not follow a symlink" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const base = try a.print("/tmp/esr-flush-pin-{d}", .{linux.getpid()});
    defer common.fsx.deleteTree(a, common.fsx.cwd, base) catch {};
    const real = try a.print("{s}/real", .{base});
    const other = try a.print("{s}/other", .{base});
    const link = try a.print("{s}/link", .{base});
    try atomic.makedirs(try a.print("{s}/child", .{real}));
    try atomic.makedirs(other);
    var zt: [sys.path_max:0]u8 = undefined;
    var zl: [sys.path_max:0]u8 = undefined;
    _ = try sys.call(linux.symlinkat, .{ (try sys.z(&zt, real)).ptr, linux.AT.FDCWD, (try sys.z(&zl, link)).ptr });
    try testing.expectError(error.NotDir, fsyncPinned(link));
    try fsyncPinned(real);
    try testing.expectEqualStrings("dir", kindOf(try a.print("{s}/child", .{real})));
    try testing.expectEqualStrings("dir", kindOf(other));
}

test "a directory flush returns an error when close fails" {
    try testing.expectError(error.InvalidArgument, prefix_mod.closeChecked(-1));
}

fn clearLandedFaults() void {
    disarmLandedFault();
}

test "a close after a landed exchange keeps the names" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try testPair(a, "ex-close");
    defer common.fsx.deleteTree(a, common.fsx.cwd, p.base) catch {};
    defer clearLandedFaults();
    impl.armLandedFault(.exchange_close, 0);
    var why: Why = .{};
    try testing.expectError(error.NeedsIntervention, swapDirectories(a, p.live, p.staged, true, false, .{}, "swap", &why));
    try expectSwapped(a, p);
}

test "a flush after a landed exchange stops for intervention" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try testPair(a, "ex-flush");
    defer common.fsx.deleteTree(a, common.fsx.cwd, p.base) catch {};
    defer clearLandedFaults();
    impl.armLandedFault(.exchange_fsync, 0);
    var why: Why = .{};
    try testing.expectError(error.NeedsIntervention, swapDirectories(a, p.live, p.staged, true, false, .{}, "swap", &why));
    try expectSwapped(a, p);
}

test "a close after a landed fallback rename keeps the names" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try testPair(a, "fb-close");
    defer common.fsx.deleteTree(a, common.fsx.cwd, p.base) catch {};
    defer clearLandedFaults();
    impl.armLandedFault(.rename_close, 3);
    var why: Why = .{};
    try testing.expectError(error.NeedsIntervention, swapDirectories(a, p.live, p.staged, false, true, .{}, "swap", &why));
    try expectSwapped(a, p);
}

test "a flush after a landed fallback rename stops for intervention" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try testPair(a, "fb-flush");
    defer common.fsx.deleteTree(a, common.fsx.cwd, p.base) catch {};
    defer clearLandedFaults();
    impl.armLandedFault(.rename_fsync, 3);
    var why: Why = .{};
    try testing.expectError(error.NeedsIntervention, swapDirectories(a, p.live, p.staged, false, true, .{}, "swap", &why));
    try expectSwapped(a, p);
}
