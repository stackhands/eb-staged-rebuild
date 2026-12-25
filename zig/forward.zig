//! forward: make the stable path `software/NAME/VERSION` a link to the same
//! NAME/VERSION tree of another stack, and its module file a copy of that
//! stack's module file with the root replaced by the stable path.
//!
//! A consumer built against that module file records the stable path in its
//! RPATH. Which tree the path leads to is then decided by the link: a local
//! build exchanged for the link takes the package over, and the link
//! exchanged for the local build gives it back. The change is one journal,
//! `runs/RUN_ID/journal.json` with `kind` `forward`, shaped like a run's: its
//! one `modules_plan` entry names the stable path, the module file and the
//! hidden sibling `.VERSION.RUN_ID`, where `rollback` and `gc` look for the
//! tree that was replaced.
const std = @import("std");
const oom = @import("oom.zig").oom;
const linux = std.os.linux;
const common = @import("zig_common");
const main_mod = @import("main.zig");
const admin = @import("admin.zig");
const modulefile = @import("modulefile.zig");
const pyfmt = @import("pyfmt.zig");
const probe = @import("probe.zig");
const publish = @import("publish.zig");
const soname = @import("soname.zig");
const abi_mod = @import("abi.zig");
const swap = @import("swap.zig");
const run_mod = @import("run.zig");
const pathwalk = @import("pathwalk.zig");
const inuse = @import("inuse.zig");

const sys = common.sys;
const fsx = common.fsx;
const json = common.json;
const atomic = common.atomic;
const cli = common.cli;
const Allocator = std.mem.Allocator;
const Py = json.Py;

/// What `forward` is given.
pub const Options = struct {
    software: []const u8,
    modules: []const u8,
    state_root: []const u8,
    module: []const u8 = "",
    to: []const u8 = "",
    module_file: []const u8 = "",
    reason: []const u8 = "",
    base_roots: []const []const u8 = &.{},
    allow_foreign: bool = false,
    allow_mismatch: bool = false,
    convert_directory: bool = false,
    end_condition: []const u8 = "",
    check: bool = false,
    max_age_days: ?f64 = null,
    print_rpath_filter: bool = false,
    users: bool = false,
    list: bool = false,
    run_id: ?[]const u8 = null,
    dry_run: bool = false,
    json: bool = false,
    lock_timeout: f64 = 0,
    ledger_config: ?[]const u8 = null,
    allow_missing: []const []const u8 = &.{},
    allow_abi_change: bool = false,
    expect_lib_change: bool = false,
};

/// What a forward does to the stable path, by what the path is.
const Plan = struct {
    module: []const u8,
    live: []const u8,
    tree: []const u8,
    /// `--to` spelling replaced in the module file. `tree` is that directory with symlinks removed.
    written: []const u8 = "",
    module_rel: []const u8,
    live_module: []const u8,
    text: []const u8,
    old_kind: []const u8,
    old_target: ?[]const u8,
    action: []const u8,
    allowed: []const []const u8,
    unchanged: bool,
    base_sha: []const u8 = "",
    new_libs: []const soname.Digest = &.{},
    old_libs: []const soname.Digest = &.{},
    /// The hidden generation the old link led to, when it is one.
    old_generation: ?[]const u8 = null,
    /// The interface differences between the current provider and the tree.
    abi: abi_mod.Report = .{},
    /// Whether --allow-abi-change turned differences into warnings.
    abi_override: bool = false,
    /// For a give back to the base: whether the base libraries differ from
    /// the ones recorded when the take over replaced them; null when the
    /// action is no give back or no record names them.
    base_libs_changed: ?bool = null,
    /// The warnings and notes to print once the plan is chosen.
    notices: []const []const u8 = &.{},
};

/// The CPU target a path names: the components between `software/linux/`
/// and the next `software` component, such as `x86_64/amd/zen2` or
/// `x86_64/amd/zen2/accel/nvidia/cc80`. Null when the path has no
/// `software/linux/ARCH/software` part.
pub fn cpuTarget(path: []const u8) ?[]const u8 {
    const marker = "/software/linux/";
    const at = std.mem.find(u8, path, marker) orelse return null;
    const rest = path[at + marker.len ..];
    var pos: usize = 0;
    while (std.mem.findPos(u8, rest, pos, "software")) |at_sw| {
        const end = at_sw + "software".len;
        if (at_sw > 0 and rest[at_sw - 1] == '/' and (end == rest.len or rest[end] == '/')) return rest[0 .. at_sw - 1];
        pos = at_sw + 1;
    }
    return null;
}

/// Whether `target` lies under one of the trusted roots: a base root given
/// by --base-root, or a hidden generation beside the live path. A symlink is
/// not a root: both sides are resolved and the link text must already be the
/// real directory.
fn trusted(a: Allocator, o: Options, live: []const u8, target: []const u8) bool {
    const want = admin.abspath(a, target);
    const canon = resolveExisting(a, want) orelse return false;
    if (!std.mem.eql(u8, canon, want)) return false;
    if (!std.mem.eql(u8, kindOf(canon), "dir")) return false;
    for (o.base_roots) |root| {
        const root_canon = resolveExisting(a, admin.abspath(a, root)) orelse continue;
        if (pathWithin(root_canon, canon)) return true;
    }
    return isGeneration(live, target);
}

fn trimSlash(path: []const u8) []const u8 {
    if (path.len > 1 and path[path.len - 1] == '/') return path[0 .. path.len - 1];
    return path;
}

/// `child` is strictly inside `parent`. Both must already be absolute.
fn pathWithin(parent: []const u8, child: []const u8) bool {
    const p = trimSlash(parent);
    const c = trimSlash(child);
    if (p.len == 0 or std.mem.eql(u8, p, "/")) return false;
    if (c.len <= p.len) return false;
    return std.mem.startsWith(u8, c, p) and c[p.len] == '/';
}

fn hasDotComponent(path: []const u8) bool {
    var i: usize = 0;
    while (i < path.len) {
        while (i < path.len and path[i] == '/') : (i += 1) {}
        if (i >= path.len) break;
        const start = i;
        while (i < path.len and path[i] != '/') : (i += 1) {}
        const part = path[start..i];
        if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return true;
    }
    return false;
}

fn firstSymlink(path: []const u8) ?[]const u8 {
    if (path.len == 0 or path[0] != '/') return null;
    var i: usize = 1;
    while (i <= path.len) {
        const end = std.mem.findPos(u8, path, i, "/") orelse path.len;
        if (end > i and std.mem.eql(u8, kindOf(path[0..end]), "symlink")) return path[0..end];
        if (end == path.len) break;
        i = end + 1;
    }
    return null;
}

/// Absolute path with symlink components replaced. Null when the path is
/// missing, loops, or still contains `.` / `..` after normalization.
fn resolveExisting(a: Allocator, path: []const u8) ?[]const u8 {
    var current = admin.abspath(a, path);
    var hops: usize = 0;
    while (hops < 40) : (hops += 1) {
        if (hasDotComponent(current)) return null;
        if (std.mem.eql(u8, kindOf(current), "missing")) return null;
        const prefix = firstSymlink(current) orelse return current;
        const link = readLink(a, prefix) orelse return null;
        if (link.len == 0 or std.mem.findScalar(u8, link, 0) != null) return null;
        const rest = current[prefix.len..];
        const parent = std.fs.path.dirname(prefix) orelse "/";
        const linked = if (link[0] == '/')
            admin.abspath(a, link)
        else
            admin.abspath(a, std.fs.path.join(a, &.{ parent, link }) catch oom());
        if (rest.len == 0) {
            current = linked;
            continue;
        }
        const tail = if (rest[0] == '/') rest[1..] else rest;
        current = if (tail.len == 0) linked else admin.abspath(a, std.fs.path.join(a, &.{ linked, tail }) catch oom());
    }
    return null;
}

/// Whether `target` is a hidden generation of `live`: a sibling named
/// `.VERSION.RUN_ID` with a non-empty run id.
fn isGeneration(live: []const u8, target: []const u8) bool {
    const dir = std.fs.path.dirname(live) orelse return false;
    const tdir = std.fs.path.dirname(target) orelse return false;
    if (!std.mem.eql(u8, dir, tdir)) return false;
    const lbase = std.fs.path.basename(live);
    const tbase = std.fs.path.basename(target);
    if (!(tbase.len > lbase.len + 2 and
        tbase[0] == '.' and
        std.mem.eql(u8, tbase[1 .. 1 + lbase.len], lbase) and
        tbase[1 + lbase.len] == '.')) return false;
    // `.1.0.<run>` is version 1.0, not version 1 with a run id that starts `0.`.
    const run_id = tbase[lbase.len + 2 ..];
    if (std.mem.indexOfScalar(u8, run_id, '.')) |dot| {
        if (dot == 0) return false;
        for (run_id[0..dot]) |ch| if (ch < '0' or ch > '9') return true;
        return false;
    }
    return true;
}

test "isGeneration requires matching parent and non-empty run id" {
    try std.testing.expect(isGeneration("/sw/demo/1.0", "/sw/demo/.1.0.run-42"));
    try std.testing.expect(!isGeneration("/sw/demo/1.0", "/sw/demo/.1.0."));
    try std.testing.expect(!isGeneration("/sw/demo/1.0", "/sw/demo/.1.0"));
    try std.testing.expect(!isGeneration("/sw/demo/1.0", "/sw/other/.1.0.run-42"));
    try std.testing.expect(!isGeneration("/sw/demo/1.0", "/sw/demo/1.0.run-42"));
}

test "cpuTarget reads the arch parts between software/linux and the next software" {
    const e = std.testing.expectEqualStrings;
    try e("x86_64/amd/zen2", cpuTarget("/cvmfs/r/versions/2025.06/software/linux/x86_64/amd/zen2/software/demo/1").?);
    try e("x86_64/generic", cpuTarget("/opt/software/linux/x86_64/generic/software/demo/1").?);
    try e("aarch64/neoverse_v1", cpuTarget("/p/software/linux/aarch64/neoverse_v1/software/demo/1").?);
    try e("x86_64/amd/zen3/accel/nvidia/cc80", cpuTarget("/p/software/linux/x86_64/amd/zen3/accel/nvidia/cc80/software/demo/1").?);
    try std.testing.expect(cpuTarget("/opt/site/software/demo/1") == null);
    try std.testing.expect(cpuTarget("/p/software/linux/x86_64/amd/zen2/demo/1") == null);
    try std.testing.expect(cpuTarget("/p/software/linux/software/demo/1") == null);
}

test "isGeneration names the hidden siblings of the live path" {
    try std.testing.expect(isGeneration("/s/demo/1", "/s/demo/.1.fix"));
    try std.testing.expect(!isGeneration("/s/demo/1", "/s/demo/.1.0.forward-20251219T010405Z"));
    try std.testing.expect(isGeneration("/s/demo/1.0", "/s/demo/.1.0.forward-20251219T010405Z"));
    try std.testing.expect(!isGeneration("/s/demo/1", "/s/demo/.2.fix"));
    try std.testing.expect(!isGeneration("/s/demo/1", "/s/other/.1.fix"));
    try std.testing.expect(!isGeneration("/s/demo/1", "/s/demo/1"));
}

var quiet = false;

fn refuse(comptime f: []const u8, args: anytype) noreturn {
    main_mod.refuse(f, args);
}

fn log(comptime f: []const u8, args: anytype) void {
    if (quiet) return;
    cli.out("eb-staged-rebuild: " ++ f ++ "\n", args);
}

fn hit(c: *admin.Ctx, step: []const u8) void {
    if (c.faults().fails(step)) refuse("[Errno 5] injected failure at {s}", .{step});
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

fn text(v: ?Py) []const u8 {
    return admin.str(v) orelse "";
}

fn kindOf(p: []const u8) []const u8 {
    return main_mod.lstatKind(p);
}

fn sha256Hex(a: Allocator, data: []const u8) []const u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &out, .{});
    const hex = std.fmt.bytesToHex(out, .lower);
    return a.dupe(u8, &hex) catch oom();
}

fn readAll(c: *admin.Ctx, path: []const u8) []const u8 {
    const f = pathwalk.openFile(path, true) catch |err| refuse("{s}", .{main_mod.osError(c.a, err, path)});
    defer sys.close(f.fd);
    return fsx.readAll(c.a, f.fd, 64 << 20) catch |err| refuse("{s}", .{main_mod.osError(c.a, err, path)});
}

fn readLink(a: Allocator, path: []const u8) ?[]const u8 {
    var zb: [sys.path_max:0]u8 = undefined;
    var buf: [sys.path_max]u8 = undefined;
    const z = sys.z(&zb, path) catch return null;
    const n = sys.call(linux.readlinkat, .{ linux.AT.FDCWD, z.ptr, &buf, buf.len }) catch return null;
    return a.dupe(u8, buf[0..n]) catch oom();
}

fn makeLink(c: *admin.Ctx, target: []const u8, path: []const u8) void {
    const resolved = resolveExisting(c.a, target) orelse refuse("cannot resolve the link target {s}", .{target});
    if (!std.mem.eql(u8, resolved, target) or !std.mem.eql(u8, kindOf(resolved), "dir"))
        refuse("refusing to link {s} to {s}: it is not the real directory that was checked", .{ path, target });
    var zt: [sys.path_max:0]u8 = undefined;
    var zp: [sys.path_max:0]u8 = undefined;
    const t = sys.z(&zt, target) catch refuse("link target is too long: {s}", .{target});
    const p = sys.z(&zp, path) catch refuse("link path is too long: {s}", .{path});
    const rc = linux.symlinkat(t.ptr, linux.AT.FDCWD, p.ptr);
    if (linux.errno(rc) != .SUCCESS) refuse("cannot create the link {s}: {s}", .{ path, main_mod.errnoPath(c.a, linux.errno(rc), path) });
    flushParent(c, path);
}

fn flushParent(c: *admin.Ctx, path: []const u8) void {
    const parent = std.fs.path.dirname(path) orelse "/";
    atomic.fsyncDir(parent) catch |err| refuse("{s}", .{main_mod.osError(c.a, err, parent)});
}

fn unlink(c: *admin.Ctx, path: []const u8) void {
    sys.unlinkat(fsx.cwd, path, 0) catch |err| refuse("{s}", .{main_mod.osError(c.a, err, path)});
    flushParent(c, path);
}

fn writeFileAt(c: *admin.Ctx, path: []const u8, data: []const u8, step: []const u8, metadata_from: ?[]const u8) void {
    var why: atomic.Why = .{};
    atomic.atomicWrite(c.a, path, data, .{ .faults = c.faults(), .step = step, .metadata_from = metadata_from }, &why) catch |err|
        if (err == error.Refused) refuse("{s}", .{why.msg}) else refuse("{s}", .{main_mod.osError(c.a, err, path)});
}

fn isPathChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '_' or ch == '+' or ch == '~' or ch == '-' or ch == '/';
}

fn identByte(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '_' or ch == '+' or ch == '~' or ch == '-';
}

/// Absolute path whose components are only `[A-Za-z0-9._+~-]`, with no `.` or `..`.
fn absoluteClean(path: []const u8) bool {
    if (path.len < 2 or path[0] != '/') return false;
    var i: usize = 0;
    while (i < path.len) {
        if (path[i] != '/') return false;
        i += 1;
        if (i >= path.len) return false;
        const start = i;
        while (i < path.len and path[i] != '/') : (i += 1) {}
        const part = path[start..i];
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
        for (part) |ch| if (!identByte(ch)) return false;
    }
    return true;
}

fn assertSafeComponent(part: []const u8, what: []const u8) void {
    if (part.len == 0) refuse("{s} is empty", .{what});
    for (part) |ch| if (!identByte(ch))
        refuse("{s} must use only [A-Za-z0-9._+~-]: {s}", .{ what, part });
}

/// `source` with each occurrence of the path `from` replaced by `to`. An
/// occurrence counts when it is a whole path or a directory above one: the
/// character before it is not part of a path name, and the one after it is
/// the end, a slash or not part of a path name. `count` receives how many.
fn redirect(a: Allocator, source: []const u8, from: []const u8, to: []const u8, count: *usize) []const u8 {
    if (!absoluteClean(to)) refuse("refusing to embed a module path that is not a safe absolute path: {s}", .{to});
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    count.* = 0;
    while (i < source.len) {
        const at = std.mem.findPos(u8, source, i, from) orelse break;
        const before_ok = at == 0 or !isPathChar(source[at - 1]);
        const end = at + from.len;
        const after_ok = end >= source.len or source[end] == '/' or !isPathChar(source[end]);
        out.appendSlice(a, source[i..at]) catch oom();
        if (before_ok and after_ok) {
            out.appendSlice(a, to) catch oom();
            count.* += 1;
        } else out.appendSlice(a, from) catch oom();
        i = end;
    }
    out.appendSlice(a, source[i..]) catch oom();
    return out.items;
}

/// The nearest ancestor of `path` that exists, or `path` itself.
fn existingAncestor(a: Allocator, path: []const u8) []const u8 {
    var current = path;
    while (std.mem.eql(u8, kindOf(current), "missing")) {
        const parent = std.fs.path.dirname(current) orelse break;
        if (parent.len == 0 or std.mem.eql(u8, parent, current)) break;
        current = parent;
    }
    return a.dupe(u8, current) catch oom();
}

fn deviceOf(c: *admin.Ctx, path: []const u8) u64 {
    const st = fsx.statAt(fsx.cwd, path, true) catch |err| refuse("{s}", .{main_mod.osError(c.a, err, path)});
    return st.dev;
}

fn splitModule(module: []const u8) ?struct { name: []const u8, version: []const u8 } {
    const slash = std.mem.findScalar(u8, module, '/') orelse return null;
    const name = module[0..slash];
    const version = module[slash + 1 ..];
    if (name.len == 0 or version.len == 0) return null;
    if (std.mem.findScalar(u8, version, '/') != null) return null;
    if (std.mem.findScalar(u8, module, 0) != null) return null;
    for ([_][]const u8{ name, version }) |part| {
        if (part[0] == '.') return null;
    }
    return .{ .name = name, .version = version };
}

fn linkTarget(a: Allocator, live: []const u8, link_text: []const u8) []const u8 {
    if (link_text.len > 0 and link_text[0] == '/') return admin.abspath(a, link_text);
    const joined = std.fs.path.join(a, &.{ std.fs.path.dirname(live) orelse "/", link_text }) catch oom();
    return admin.abspath(a, joined);
}

fn libsDoc(a: Allocator, libs: []const soname.Digest) Py {
    return soname.digestsPy(a, libs) catch oom();
}

fn stringList(a: Allocator, items: []const []const u8) Py {
    const out = a.alloc(Py, items.len) catch oom();
    for (items, out) |x, *slot| slot.* = Py.s(x);
    return .{ .list = out };
}

// ---- the checks -----------------------------------------------------------

/// The library digests recorded for the base tree that a take over replaced.
const Baseline = struct { libs: Py, run_id: []const u8 };

/// The journals a give back takes its baseline from. The recorded digests
/// decide whether --expect-lib-change refuses the give back, so a forward
/// that changes the tree reads them only from run directories and journals
/// that belong to the caller with no write access for group or others, and
/// refuses otherwise: a journal another user could write could record
/// other digests and let the give back through. A dry run changes nothing
/// and reads every journal, as the other reports do.
fn baselineJournals(a: Allocator, state_root: []const u8, dry_run: bool) []const Py {
    if (dry_run) return main_mod.listJournals(a, state_root);
    const listed = main_mod.ownedJournals(a, state_root);
    const out = a.alloc(Py, listed.len) catch oom();
    for (listed, out) |entry, *slot| slot.* = entry.journal;
    return out;
}

/// The digests of the libraries of the base tree `tree` as the take over that
/// made `generation` found them, from its record; when that record has none,
/// the digests the newest complete forward recorded for `tree`.
fn baselineLibs(c: *admin.Ctx, state_root: []const u8, live: []const u8, generation: []const u8, tree: []const u8, dry_run: bool) ?Baseline {
    const a = c.a;
    var adopt: ?Baseline = null;
    var adopt_at: f64 = -1;
    for (baselineJournals(a, state_root, dry_run)) |j| {
        if (!std.mem.eql(u8, text(pyfmt.get(j, "state")), "complete")) continue;
        const done = when(pyfmt.get(j, "completed_at")) orelse 0;
        if (admin.eqlStr(pyfmt.get(j, "kind"), "forward")) {
            if (!std.mem.eql(u8, text(pyfmt.get(entryOf(j), "live_software")), live)) continue;
            if (!std.mem.eql(u8, admin.abspath(a, text(pyfmt.get(j, "new_target"))), tree)) continue;
            const libs = pyfmt.get(j, "new_libs") orelse continue;
            if (done >= adopt_at) {
                adopt = .{ .libs = libs, .run_id = text(pyfmt.get(j, "run_id")) };
                adopt_at = done;
            }
            continue;
        }
        const plan = pyfmt.get(j, "modules_plan") orelse continue;
        if (plan != .list) continue;
        for (plan.list) |m| {
            if (!admin.eqlStr(pyfmt.get(m, "retired_kind"), "generation")) continue;
            if (!std.mem.eql(u8, text(pyfmt.get(m, "live_software")), live)) continue;
            if (!std.mem.eql(u8, admin.abspath(a, text(pyfmt.get(m, "retired"))), generation)) continue;
            if (!std.mem.eql(u8, admin.abspath(a, text(pyfmt.get(m, "old_target"))), tree)) continue;
            if (pyfmt.get(m, "old_libs")) |libs| return .{ .libs = libs, .run_id = text(pyfmt.get(j, "run_id")) };
        }
    }
    return adopt;
}

/// Whether the recorded digests `rec` name exactly the libraries `have`, with
/// the same bytes.
fn sameLibs(rec: Py, have: []const soname.Digest) bool {
    if (rec != .dict or rec.dict.len != have.len) return false;
    for (rec.dict) |e| {
        var same = false;
        for (have) |h| {
            if (std.mem.eql(u8, h.name, e.key)) same = std.mem.eql(u8, h.sha256, text(e.value));
        }
        if (!same) return false;
    }
    return true;
}

/// Every check that comes before a change. Each refusal names what failed
/// and exits with status 2.
fn inspect(c: *admin.Ctx, o: Options, state_root: []const u8) Plan {
    const a = c.a;
    if (!std.unicode.utf8ValidateSlice(o.module) or !std.unicode.utf8ValidateSlice(o.to) or !std.unicode.utf8ValidateSlice(o.module_file))
        refuse("--module, --to and --module-file must be UTF-8 text", .{});
    const parts = splitModule(o.module) orelse
        refuse("--module must be NAME/VERSION, two names with one slash between them: '{s}'", .{o.module});
    assertSafeComponent(parts.name, "module name");
    assertSafeComponent(parts.version, "module version");
    const software = admin.abspath(a, o.software);
    if (!absoluteClean(software))
        refuse("software path must be an absolute path of [A-Za-z0-9._+~-] components: {s}", .{software});
    const modules = admin.abspath(a, o.modules);
    if (!std.mem.eql(u8, kindOf(software), "dir")) refuse("software path is not a real directory: {s} ({s})", .{ software, kindOf(software) });
    if (!std.mem.eql(u8, kindOf(modules), "dir")) refuse("modules path is not a real directory: {s} ({s})", .{ modules, kindOf(modules) });
    const live = admin.abspath(a, std.fs.path.join(a, &.{ software, parts.name, parts.version }) catch oom());
    const written = admin.abspath(a, o.to);
    const tree = resolveExisting(a, written) orelse refuse("the provider tree {s} does not exist or is not a real directory", .{written});
    if (!std.mem.eql(u8, kindOf(tree), "dir")) refuse("the provider tree {s} is not a directory ({s})", .{ tree, kindOf(tree) });
    const tail = a.print("/{s}", .{o.module}) catch oom();
    if (!std.mem.endsWith(u8, tree, tail))
        refuse("the provider tree {s} resolves to {s}, which does not end in {s}; a forwarder leads to the same NAME/VERSION directory of another stack", .{ written, tree, o.module });
    if (std.mem.eql(u8, tree, live) or admin.isWithin(a, tree, live))
        refuse("the provider tree {s} is the live path {s} or inside it", .{ tree, live });

    const module_abs = admin.abspath(a, o.module_file);
    const module_real = resolveExisting(a, module_abs) orelse refuse("{s} is not a regular file", .{o.module_file});
    if (!std.mem.eql(u8, kindOf(module_real), "file")) refuse("{s} is not a regular file ({s})", .{ o.module_file, kindOf(module_real) });
    if (!o.allow_foreign) {
        var tree_rooted = false;
        var file_rooted = false;
        for (o.base_roots) |root| {
            const root_canon = resolveExisting(a, admin.abspath(a, root)) orelse continue;
            if (pathWithin(root_canon, tree)) tree_rooted = true;
            if (pathWithin(root_canon, module_real)) file_rooted = true;
        }
        if (tree_rooted and !file_rooted)
            refuse("module file {s} is outside the trusted root of {s}", .{ module_real, tree });
    }
    const source = readAll(c, module_real);
    if (!std.unicode.utf8ValidateSlice(source)) refuse("{s} is not UTF-8 text", .{o.module_file});
    var count: usize = 0;
    const redirected = redirect(a, source, written, live, &count);
    if (count == 0) refuse("{s} does not contain {s}, so its root cannot be redirected to {s}", .{ o.module_file, written, live });
    const new_root = modulefile.parseRoot(redirected) orelse
        refuse("{s} has no root assignment after the redirect, so the module file would not name {s}", .{ o.module_file, live });
    if (!absoluteClean(new_root.path) or !std.mem.eql(u8, new_root.path, live))
        refuse("the root assignment of {s} is {s}, not the absolute path {s}", .{ o.module_file, new_root.path, live });

    const ext: []const u8 = if (std.mem.endsWith(u8, o.module_file, ".lua")) ".lua" else "";
    const module_rel = a.print("all/{s}/{s}{s}", .{ parts.name, parts.version, ext }) catch oom();
    const live_module = std.fs.path.join(a, &.{ modules, module_rel }) catch oom();
    const mk = kindOf(live_module);
    if (std.mem.eql(u8, mk, "symlink")) refuse("refusing to replace module symlink {s}", .{live_module});
    if (!std.mem.eql(u8, mk, "missing") and !std.mem.eql(u8, mk, "file")) refuse("{s} is not a regular file ({s})", .{ live_module, mk });
    if (std.mem.eql(u8, mk, "file")) {
        const old = readAll(c, live_module);
        if (!std.unicode.utf8ValidateSlice(old)) refuse("{s} is not UTF-8 text", .{live_module});
        if (modulefile.parseRoot(old)) |pr| if (pr.path.len > 0 and !std.mem.eql(u8, admin.abspath(a, pr.path), live))
            refuse("live module {s} points at {s}, not its stable install path {s}", .{ live_module, pr.path, live });
    }

    const parent = std.fs.path.dirname(live) orelse "/";
    const parent_kind = kindOf(parent);
    if (!std.mem.eql(u8, parent_kind, "missing") and !std.mem.eql(u8, parent_kind, "dir"))
        refuse("{s} is {s}, not a real directory", .{ parent, parent_kind });
    if (deviceOf(c, existingAncestor(a, parent)) != deviceOf(c, existingAncestor(a, state_root)))
        refuse("{s} and the state root {s} are on different filesystems; forward keeps the tree it replaces beside the stable path, so put --state-root on the filesystem of the software tree", .{ live, state_root });

    if (!trusted(a, o, live, tree) and !o.allow_foreign)
        refuse("the target {s} is under no trusted root: pass --base-root with the base repository root that holds it, or --allow-foreign-target to accept it; whoever can write the target decides what every consumer of {s} runs", .{ tree, live });
    if (cpuTarget(live)) |lt| if (cpuTarget(tree)) |tt| if (!std.mem.eql(u8, lt, tt) and !o.allow_mismatch)
        refuse("the CPU target of {s} is {s} and the one of {s} is {s}; pass --allow-target-mismatch to forward across targets", .{ live, lt, tree, tt });

    const lk = kindOf(live);
    var old_kind: []const u8 = undefined;
    var old_target: ?[]const u8 = null;
    var action: []const u8 = undefined;
    var unchanged = false;
    var current_exists = false;
    var old_generation: ?[]const u8 = null;
    if (std.mem.eql(u8, lk, "missing")) {
        old_kind = "missing";
        action = "adopt";
    } else if (std.mem.eql(u8, lk, "dir")) {
        if (!o.convert_directory)
            refuse("{s} is a real directory. forward does not convert a directory to a link: no rename replaces a directory with a link, so the path would be missing while it is converted, and a process that starts then fails to load or falls through to a later run-path entry. Adopt the name while its path is absent, or stop every process that uses the path and pass --convert-directory", .{live});
        old_kind = "directory";
        action = "convert";
        current_exists = true;
    } else if (std.mem.eql(u8, lk, "symlink")) {
        old_kind = "link";
        action = "retarget";
        const link_text = readLink(a, live) orelse refuse("cannot read the link {s}", .{live});
        old_target = link_text;
        const resolved_old = linkTarget(a, live, link_text);
        if (isGeneration(live, resolved_old)) {
            old_generation = resolved_old;
            action = "give back";
        }
        if (std.mem.eql(u8, resolved_old, tree)) {
            unchanged = true;
            action = "unchanged";
        }
        if (fsx.statAt(fsx.cwd, live, true)) |st| current_exists = st.isDir() else |_| {}
    } else {
        refuse("{s} is {s}, not a directory or a link", .{ live, if (std.mem.eql(u8, lk, "file")) "a file" else "a special file" });
    }

    var allowed: std.ArrayList([]const u8) = .empty;
    if (current_exists and !unchanged) {
        const gone = abi_mod.missingSonames(a, live, tree) catch oom();
        var blocking: std.ArrayList([]const u8) = .empty;
        for (gone) |name| {
            var ok = false;
            for (o.allow_missing) |allow| ok = ok or std.mem.eql(u8, allow, name);
            if (ok) allowed.append(a, name) catch oom() else blocking.append(a, name) catch oom();
        }
        if (blocking.items.len > 0) {
            const listed = std.mem.join(a, ", ", blocking.items) catch oom();
            refuse("{s} lacks {d} shared-library SONAME(s) that {s} provides: {s}; pass --allow-missing-soname NAME for each one that no consumer needs", .{ tree, blocking.items.len, live, listed });
        }
    }
    var report: abi_mod.Report = .{};
    var notices: std.ArrayList([]const u8) = .empty;
    var abi_override = false;
    if (current_exists and !unchanged) {
        report = abi_mod.compare(a, live, tree) catch oom();
        const found = abi_mod.lines(a, report, live, tree) catch oom();
        if (found.len > 0 and !o.allow_abi_change and !o.dry_run) {
            const listed = std.mem.join(a, "; ", found) catch oom();
            refuse("the interface of {s} differs from the one of {s}: {s}; pass --allow-abi-change to accept the change", .{ tree, live, listed });
        }
        for (found) |line| notices.append(a, a.print("{s}: {s}", .{ if (o.allow_abi_change) "warning" else "would refuse", line }) catch oom()) catch oom();
        abi_override = o.allow_abi_change and found.len > 0;
        for (report.notes) |n| notices.append(a, a.print("note: {s}", .{n}) catch oom()) catch oom();
    }
    const have = soname.digests(a, tree) catch oom();
    const had: []const soname.Digest = if (current_exists) (soname.digests(a, live) catch oom()) else &.{};
    const give_back = old_generation != null and !isGeneration(live, tree) and !unchanged;
    var base_changed: ?bool = null;
    if (give_back) if (baselineLibs(c, state_root, live, old_generation.?, tree, o.dry_run)) |b| if (b.libs == .dict and b.libs.dict.len > 0) {
        const same = sameLibs(b.libs, have);
        base_changed = !same;
        if (same) {
            const what = a.print("the libraries of {s} are the bytes recorded when {s} was taken over (record {s}); the base stack does not hold a new library yet", .{ tree, live, b.run_id }) catch oom();
            if (o.expect_lib_change and !o.dry_run)
                refuse("{s}; give back after the base stack publishes new library files, or leave out --expect-lib-change", .{what});
            notices.append(a, a.print("{s}: {s}; pass --expect-lib-change to refuse such a give back", .{ if (o.expect_lib_change) "would refuse" else "warning", what }) catch oom()) catch oom();
        }
    };
    if (o.expect_lib_change and !give_back and !unchanged)
        notices.append(a, a.print("note: --expect-lib-change applies to a give back to the base; this forward is a {s}", .{action}) catch oom()) catch oom();
    return .{
        .abi = report,
        .abi_override = abi_override,
        .base_libs_changed = base_changed,
        .notices = notices.items,
        .base_sha = sha256Hex(a, source),
        .new_libs = have,
        .old_libs = had,
        .old_generation = old_generation,
        .module = o.module,
        .live = live,
        .tree = tree,
        .written = written,
        .module_rel = module_rel,
        .live_module = live_module,
        .text = redirected,
        .old_kind = old_kind,
        .old_target = old_target,
        .action = action,
        .allowed = allowed.items,
        .unchanged = unchanged,
    };
}

// ---- the journal ----------------------------------------------------------

fn runDir(a: Allocator, state_root: []const u8, run_id: []const u8) []const u8 {
    return std.fs.path.join(a, &.{ state_root, "runs", run_id }) catch oom();
}

fn journalPath(a: Allocator, state_root: []const u8, run_id: []const u8) []const u8 {
    return std.fs.path.join(a, &.{ state_root, "runs", run_id, "journal.json" }) catch oom();
}

fn hiddenOf(a: Allocator, live: []const u8, run_id: []const u8) []const u8 {
    return std.fs.path.join(a, &.{ std.fs.path.dirname(live) orelse "/", a.print(".{s}.{s}", .{ std.fs.path.basename(live), run_id }) catch oom() }) catch oom();
}

fn entryOf(j: Py) Py {
    const plan = pyfmt.get(j, "modules_plan") orelse return .{ .dict = &.{} };
    if (plan != .list or plan.list.len == 0) return .{ .dict = &.{} };
    return plan.list[0];
}

fn setEntry(a: Allocator, j: Py, field: []const u8, value: Py) Py {
    const items = a.alloc(Py, 1) catch oom();
    items[0] = dictSet(a, entryOf(j), field, value);
    return dictSet(a, j, "modules_plan", .{ .list = items });
}

fn pick(a: Allocator, run_id: []const u8, o: Options, p: Plan, state_root: []const u8) []const u8 {
    if (o.run_id) |id| return id;
    const stamp = admin.gmtimeStamp(a, admin.nowSeconds(), false);
    var name = a.print("forward-{s}", .{stamp}) catch oom();
    var count: usize = 1;
    while (!std.mem.eql(u8, kindOf(runDir(a, state_root, name)), "missing") or
        !std.mem.eql(u8, kindOf(hiddenOf(a, p.live, name)), "missing"))
    {
        count += 1;
        name = a.print("forward-{s}-{d}", .{ stamp, count }) catch oom();
    }
    _ = run_id;
    return name;
}

/// The journal of a forward that has changed nothing yet.
fn newJournal(c: *admin.Ctx, o: Options, p: Plan, state_root: []const u8, run_id: []const u8, policy: ?Py) Py {
    const a = c.a;
    const rdir = runDir(a, state_root, run_id);
    const hidden = hiddenOf(a, p.live, run_id);
    const software = admin.abspath(a, o.software);
    const modules = admin.abspath(a, o.modules);
    const existed = std.mem.eql(u8, kindOf(p.live_module), "file");
    var old_hash: Py = .null;
    var previous_root: Py = .null;
    if (existed) {
        const old = readAll(c, p.live_module);
        old_hash = Py.s(sha256Hex(a, old));
        if (modulefile.parseRoot(old)) |pr| if (pr.path.len > 0) {
            previous_root = Py.s(pr.path);
        };
    }
    const t = admin.nowSeconds();
    const entry: Py = .{ .dict = a.dupe(Py.Entry, &.{
        .{ .key = "rel", .value = Py.s(p.module_rel) },
        .{ .key = "live_module", .value = Py.s(p.live_module) },
        .{ .key = "prepared", .value = Py.s(std.fs.path.join(a, &.{ rdir, "prepared", p.module_rel }) catch oom()) },
        .{ .key = "staged", .value = Py.s(hidden) },
        .{ .key = "live_software", .value = Py.s(p.live) },
        .{ .key = "retired", .value = Py.s(hidden) },
        .{ .key = "backup", .value = Py.s(std.fs.path.join(a, &.{ rdir, "backups", p.module_rel }) catch oom()) },
        .{ .key = "new_hash", .value = Py.s(sha256Hex(a, p.text)) },
        .{ .key = "old_hash", .value = old_hash },
        .{ .key = "previous_root", .value = previous_root },
        .{ .key = "existed", .value = .{ .bool = existed } },
        .{ .key = "status", .value = Py.s("pending") },
        .{ .key = "swap_method", .value = .null },
        .{ .key = "published_at", .value = .null },
        .{ .key = "retired_kind", .value = if (p.old_generation != null) Py.s("generation") else .null },
        .{ .key = "old_link_target", .value = Py.opt(p.old_target) },
    }) catch oom() };
    const items = a.alloc(Py, 1) catch oom();
    items[0] = entry;
    var j: Py = .{ .dict = &.{} };
    const fields = [_]Py.Entry{
        .{ .key = "kind", .value = Py.s("forward") },
        .{ .key = "run_id", .value = Py.s(run_id) },
        .{ .key = "state", .value = Py.s("created") },
        .{ .key = "backend", .value = Py.s("forward") },
        .{ .key = "software", .value = Py.s(software) },
        .{ .key = "modules", .value = Py.s(modules) },
        .{ .key = "state_root", .value = Py.s(state_root) },
        .{ .key = "generation_root", .value = Py.s(std.fs.path.join(a, &.{ state_root, "generations", run_id }) catch oom()) },
        .{ .key = "module", .value = Py.s(p.module) },
        .{ .key = "module_file", .value = Py.s(admin.abspath(a, o.module_file)) },
        .{ .key = "reason", .value = Py.s(o.reason) },
        .{ .key = "old_kind", .value = Py.s(p.old_kind) },
        .{ .key = "old_target", .value = Py.opt(p.old_target) },
        .{ .key = "new_target", .value = Py.s(p.tree) },
        .{ .key = "redirect_from", .value = Py.s(if (p.written.len != 0) p.written else p.tree) },
        .{ .key = "allowed_missing_sonames", .value = stringList(a, p.allowed) },
        .{ .key = "end_condition", .value = Py.s(o.end_condition) },
        .{ .key = "base_module_sha256", .value = Py.s(p.base_sha) },
        .{ .key = "new_libs", .value = libsDoc(a, p.new_libs) },
        .{ .key = "old_libs", .value = libsDoc(a, p.old_libs) },
        .{ .key = "base_roots", .value = stringList(a, o.base_roots) },
        .{ .key = "created_at", .value = .{ .float = t } },
        .{ .key = "updated_at", .value = .{ .float = t } },
        .{ .key = "completed_at", .value = .null },
        .{ .key = "rolled_back_at", .value = .null },
        .{ .key = "message", .value = Py.s("") },
        .{ .key = "links_plan", .value = .{ .list = &.{} } },
        .{ .key = "modules_plan", .value = .{ .list = items } },
    };
    for (fields) |f| j = dictSet(a, j, f.key, f.value);
    if (p.abi_override) {
        j = dictSet(a, j, "abi_override", .{ .bool = true });
        j = dictSet(a, j, "abi_findings", abi_mod.toPy(a, p.abi) catch oom());
    }
    if (std.mem.eql(u8, p.old_kind, "directory")) {
        const exchange = probe.probeRenameExchange(a, p.live) catch |err| refuse("{s}", .{main_mod.osError(a, err, p.live)});
        j = dictSet(a, j, "probes", .{ .dict = a.dupe(Py.Entry, &.{.{ .key = "rename_exchange", .value = exchange }}) catch oom() });
    }
    if (policy) |pol| {
        j = dictSet(a, j, "ledger_config", pyfmt.get(pol, "path") orelse Py.s(o.ledger_config.?));
        j = dictSet(a, j, "ledger_policy", pol);
    }
    return j;
}

fn save(c: *admin.Ctx, path: []const u8, j: Py, step: []const u8) Py {
    var next = dictSet(c.a, j, "updated_at", .{ .float = admin.nowSeconds() });
    next = admin.saveJournal(c, path, next, step);
    return next;
}

// ---- the steps ------------------------------------------------------------

fn allowExchange(j: Py) bool {
    const probes = pyfmt.get(j, "probes") orelse return false;
    const ex = pyfmt.get(probes, "rename_exchange") orelse return false;
    return pyfmt.truthy(pyfmt.get(ex, "ok"));
}

fn linksTo(a: Allocator, path: []const u8, target: []const u8) bool {
    if (!std.mem.eql(u8, kindOf(path), "symlink")) return false;
    const got = readLink(a, path) orelse return false;
    return std.mem.eql(u8, got, target);
}

/// Refuse unless a lookup through `live` reaches the directory `target`
/// names. The link text is not enough: on a parallel file system the lookup
/// can lag the text by a few milliseconds, so the check retries for 2 s.
fn reaches(a: Allocator, live: []const u8, target: []const u8) void {
    const resolved = resolveExisting(a, target) orelse refuse("the provider tree {s} does not exist", .{target});
    if (!std.mem.eql(u8, resolved, target) or !std.mem.eql(u8, kindOf(resolved), "dir"))
        refuse("the provider tree {s} is not the real directory that was checked", .{target});
    const want = fsx.statAt(fsx.cwd, target, true) catch |err| refuse("{s}", .{main_mod.osError(a, err, target)});
    var tries: usize = 0;
    while (tries < 40) : (tries += 1) {
        if (fsx.statAt(fsx.cwd, live, true)) |got| {
            if (got.dev == want.dev and got.ino == want.ino) return;
        } else |_| {}
        var ts: std.os.linux.timespec = .{ .sec = 0, .nsec = 50_000_000 };
        _ = std.os.linux.nanosleep(&ts, null);
    }
    refuse("a lookup through {s} does not reach {s}", .{ live, target });
}

/// Whether the stable path already is the forwarder this journal makes.
fn installed(a: Allocator, j: Py) bool {
    const m = entryOf(j);
    const live = text(pyfmt.get(m, "live_software"));
    const hidden = text(pyfmt.get(m, "retired"));
    if (!linksTo(a, live, text(pyfmt.get(j, "new_target")))) return false;
    if (std.mem.eql(u8, text(pyfmt.get(j, "old_kind")), "directory")) return std.mem.eql(u8, kindOf(hidden), "dir");
    return true;
}

fn armPins(j: Py) void {
    run_mod.armPaths(text(pyfmt.get(j, "software")), text(pyfmt.get(j, "state_root")));
}

fn swapFailure(why: swap.Why) noreturn {
    refuse("{s}", .{why.msg});
}

/// Write the new module file and the backup of the old one beside the
/// journal, where a resume finds them.
fn prepare(c: *admin.Ctx, j: Py, p_text: []const u8) void {
    const a = c.a;
    const m = entryOf(j);
    const prepared = text(pyfmt.get(m, "prepared"));
    const live_module = text(pyfmt.get(m, "live_module"));
    const existed = pyfmt.truthy(pyfmt.get(m, "existed"));
    const rel = text(pyfmt.get(m, "rel"));
    if (existed) {
        if (!std.mem.eql(u8, kindOf(live_module), "file")) refuse("{s} disappeared before the forward", .{live_module});
        const current = readAll(c, live_module);
        if (!std.mem.eql(u8, sha256Hex(a, current), text(pyfmt.get(m, "old_hash")))) {
            if (std.mem.eql(u8, sha256Hex(a, current), text(pyfmt.get(m, "new_hash")))) return;
            refuse("{s} changed after the forward was planned", .{live_module});
        }
        const backup = text(pyfmt.get(m, "backup"));
        const have = std.mem.eql(u8, kindOf(backup), "file") and std.mem.eql(u8, sha256Hex(a, readAll(c, backup)), text(pyfmt.get(m, "old_hash")));
        if (!have) writeFileAt(c, backup, current, a.print("forward.backup:{s}", .{rel}) catch oom(), live_module);
    }
    const prepared_ok = std.mem.eql(u8, kindOf(prepared), "file") and std.mem.eql(u8, sha256Hex(a, readAll(c, prepared)), text(pyfmt.get(m, "new_hash")));
    if (!prepared_ok) writeFileAt(c, prepared, p_text, a.print("forward.prepare:{s}", .{rel}) catch oom(), if (existed) live_module else null);
}

/// The module text a journal in state `created` stands for: the prepared
/// file when it was written, else the module file of the other stack read
/// again with its tree path replaced by the stable path.
fn preparedText(c: *admin.Ctx, j: Py) []const u8 {
    const m = entryOf(j);
    const prepared = text(pyfmt.get(m, "prepared"));
    if (std.mem.eql(u8, kindOf(prepared), "file")) return readAll(c, prepared);
    const source = text(pyfmt.get(j, "module_file"));
    if (!std.mem.eql(u8, kindOf(source), "file")) refuse("{s} is not a regular file; the forward cannot be continued", .{source});
    const raw = readAll(c, source);
    const recorded = text(pyfmt.get(j, "base_module_sha256"));
    if (recorded.len != 0 and !std.mem.eql(u8, sha256Hex(c.a, raw), recorded))
        refuse("{s} changed after it was inspected", .{source});
    const from = text(pyfmt.get(j, "redirect_from"));
    const needle = if (from.len != 0) from else text(pyfmt.get(j, "new_target"));
    const live = text(pyfmt.get(m, "live_software"));
    var count: usize = 0;
    const out = redirect(c.a, raw, needle, live, &count);
    if (count == 0) refuse("{s} no longer contains {s}", .{ source, needle });
    const new_root = modulefile.parseRoot(out) orelse
        refuse("{s} has no root assignment after the redirect, so the module file would not name {s}", .{ source, live });
    if (!absoluteClean(new_root.path) or !std.mem.eql(u8, new_root.path, live))
        refuse("the root assignment of {s} is {s}, not the absolute path {s}", .{ source, new_root.path, live });
    return out;
}

/// Linux `renameat2` flags: refuse if the destination exists, or swap the two names.
fn renameAtFlags(from: []const u8, to: []const u8, flags: linux.RENAME) linux.E {
    var zf: [sys.path_max:0]u8 = undefined;
    var zt: [sys.path_max:0]u8 = undefined;
    const sf = sys.z(&zf, from) catch refuse("path is too long: {s}", .{from});
    const st = sys.z(&zt, to) catch refuse("path is too long: {s}", .{to});
    return linux.errno(linux.renameat2(linux.AT.FDCWD, sf.ptr, linux.AT.FDCWD, st.ptr, flags));
}

/// Put the forwarder at the stable path. Safe to run again after a stop at
/// any step: what is on disk says how far the last attempt got.
fn install(c: *admin.Ctx, j_in: Py, path: []const u8) Py {
    const a = c.a;
    var j = j_in;
    const m = entryOf(j);
    const live = text(pyfmt.get(m, "live_software"));
    const hidden = text(pyfmt.get(m, "retired"));
    const tree = text(pyfmt.get(j, "new_target"));
    const old_kind = text(pyfmt.get(j, "old_kind"));
    const rel = text(pyfmt.get(m, "rel"));
    if (!std.mem.eql(u8, text(pyfmt.get(m, "status")), "pending")) return j;
    armPins(j);
    var why: swap.Why = .{};
    swap.recoverEntries(a, live, hidden, &why) catch swapFailure(why);
    var method: []const u8 = "none";
    if (!installed(a, j)) {
        const resolved = resolveExisting(a, tree) orelse refuse("the provider tree {s} does not exist", .{tree});
        if (!std.mem.eql(u8, resolved, tree) or !std.mem.eql(u8, kindOf(tree), "dir"))
            refuse("the provider tree {s} is not the real directory that was checked", .{tree});
        const parent = std.fs.path.dirname(live) orelse "/";
        atomic.makedirs(parent) catch |err| refuse("{s}", .{main_mod.osError(a, err, parent)});
        const hk = kindOf(hidden);
        if (std.mem.eql(u8, hk, "missing")) {
            hit(c, "forward.link");
            makeLink(c, tree, hidden);
        } else if (!(std.mem.eql(u8, hk, "symlink") and linksTo(a, hidden, tree))) {
            refuse("{s} is {s}, not the link to {s} that this forward stages", .{ hidden, hk, tree });
        }
        if (std.mem.eql(u8, old_kind, "directory")) {
            const how = swap.swapEntries(a, live, hidden, allowExchange(j), true, c.faults(), "forward.swap", &why) catch swapFailure(why);
            method = @tagName(how);
        } else if (std.mem.eql(u8, old_kind, "link")) {
            hit(c, "forward.rename");
            const old_target = text(pyfmt.get(j, "old_target"));
            if (!linksTo(a, live, old_target))
                refuse("{s} is no longer a link to {s}; roll back the later change first", .{ live, old_target });
            const err = renameAtFlags(hidden, live, .{ .EXCHANGE = true });
            if (err != .SUCCESS) refuse("{s}", .{main_mod.errnoPath(a, err, live)});
            flushParent(c, live);
            if (!linksTo(a, live, tree) or !linksTo(a, hidden, old_target)) {
                const back = renameAtFlags(hidden, live, .{ .EXCHANGE = true });
                if (back != .SUCCESS) refuse("the link {s} changed and could not be restored", .{live});
                refuse("{s} is no longer a link to {s}", .{ live, old_target });
            }
            // The exchange leaves the previous link at the hidden name. The
            // journal records that target; the directory keeps only the stable path.
            unlink(c, hidden);
            method = "renameat2-exchange";
        } else {
            hit(c, "forward.rename");
            const err = renameAtFlags(hidden, live, .{ .NOREPLACE = true });
            if (err == .EXIST) refuse("{s} appeared before the forward could create it", .{live});
            if (err != .SUCCESS) refuse("{s}", .{main_mod.errnoPath(a, err, live)});
            flushParent(c, live);
            method = "rename";
        }
    } else {
        method = if (std.mem.eql(u8, old_kind, "directory")) "renameat2-exchange" else "rename";
    }
    reaches(a, live, tree);
    j = setEntry(a, j, "status", Py.s("swapped"));
    j = setEntry(a, j, "swap_method", Py.s(method));
    j = setEntry(a, j, "published_at", .{ .float = admin.nowSeconds() });
    log("swapped {s} ({s})", .{ rel, method });
    return save(c, path, j, "journal.forward.swap");
}

fn commitModule(c: *admin.Ctx, live_module: []const u8, bytes: []const u8, prepared: []const u8, existed: bool, old_hash: []const u8, tmp: []const u8) void {
    const a = c.a;
    const parent = std.fs.path.dirname(live_module) orelse "/";
    atomic.makedirs(parent) catch |err| refuse("{s}", .{main_mod.osError(a, err, parent)});
    const tk = kindOf(tmp);
    if (std.mem.eql(u8, tk, "file") or std.mem.eql(u8, tk, "symlink")) unlink(c, tmp) else if (!std.mem.eql(u8, tk, "missing")) refuse("{s} is in the way of the module update", .{tmp});
    writeFileAt(c, tmp, bytes, "forward.module", prepared);
    if (!existed) {
        const err = renameAtFlags(tmp, live_module, .{ .NOREPLACE = true });
        if (err != .SUCCESS) {
            if (!std.mem.eql(u8, kindOf(tmp), "missing")) unlink(c, tmp);
            if (err == .EXIST) refuse("{s} appeared before it could be written", .{live_module});
            refuse("{s}", .{main_mod.errnoPath(a, err, live_module)});
        }
        flushParent(c, live_module);
        return;
    }
    if (!std.mem.eql(u8, kindOf(live_module), "file") or !std.mem.eql(u8, sha256Hex(a, readAll(c, live_module)), old_hash)) {
        unlink(c, tmp);
        refuse("{s} is not the previous module file", .{live_module});
    }
    const err = renameAtFlags(tmp, live_module, .{ .EXCHANGE = true });
    if (err != .SUCCESS) {
        if (!std.mem.eql(u8, kindOf(tmp), "missing")) unlink(c, tmp);
        refuse("{s}", .{main_mod.errnoPath(a, err, live_module)});
    }
    if (!std.mem.eql(u8, sha256Hex(a, readAll(c, tmp)), old_hash)) {
        const back = renameAtFlags(tmp, live_module, .{ .EXCHANGE = true });
        if (back != .SUCCESS) refuse("the module file {s} changed and the previous file could not be restored", .{live_module});
        unlink(c, tmp);
        refuse("{s} changed before it could be replaced", .{live_module});
    }
    unlink(c, tmp);
    flushParent(c, live_module);
}

/// Replace the module file with the prepared text.
fn publishModule(c: *admin.Ctx, j_in: Py, path: []const u8) Py {
    const a = c.a;
    var j = j_in;
    const m = entryOf(j);
    if (std.mem.eql(u8, text(pyfmt.get(m, "status")), "published")) return j;
    const live_module = text(pyfmt.get(m, "live_module"));
    const prepared = text(pyfmt.get(m, "prepared"));
    const bytes = readAll(c, prepared);
    if (!std.mem.eql(u8, sha256Hex(a, bytes), text(pyfmt.get(m, "new_hash")))) refuse("the prepared module file {s} changed", .{prepared});
    const k = kindOf(live_module);
    const current_is_new = std.mem.eql(u8, k, "file") and std.mem.eql(u8, sha256Hex(a, readAll(c, live_module)), text(pyfmt.get(m, "new_hash")));
    if (!current_is_new) {
        const tmp = a.print("{s}.{s}.tmp", .{ live_module, text(pyfmt.get(j, "run_id")) }) catch oom();
        commitModule(c, live_module, bytes, prepared, pyfmt.truthy(pyfmt.get(m, "existed")), text(pyfmt.get(m, "old_hash")), tmp);
    }
    j = setEntry(a, j, "status", Py.s("published"));
    log("published module {s}", .{live_module});
    return save(c, path, j, "journal.forward.module");
}

fn deliver(c: *admin.Ctx, state_root: []const u8, j: Py, stage: []const u8, step: ?[]const u8, corrects: ?Py) []const Py {
    const pol = pyfmt.get(j, "ledger_policy") orelse return &.{};
    if (!pyfmt.truthy(pol)) return &.{};
    const recs: []const Py = if (step != null)
        publish.forwardRecords(c.a, pol, j, stage, admin.nowSeconds(), corrects) catch oom()
    else
        &.{};
    return admin.retireDeliver(c, state_root, text(pyfmt.get(j, "run_id")), pol, recs, step);
}

fn policyOf(j: Py) ?Py {
    const pol = pyfmt.get(j, "ledger_policy") orelse return null;
    return if (pyfmt.truthy(pol)) pol else null;
}

fn pendingExit(c: *admin.Ctx, left: []const Py, what: []const u8, retry: []const u8, pol: ?Py) ?u8 {
    if (left.len == 0) return null;
    if (pol == null or !pyfmt.truthy(pyfmt.get(pol.?, "required"))) return null;
    log("{s}: {s}", .{ what, publish.pendingMessage(c.a, left, retry) });
    return publish.pending_exit;
}

/// Everything from a journal in any state to a complete forward.
fn drive(c: *admin.Ctx, state_root: []const u8, path: []const u8, j_in: Py, o: Options, plan_text: ?[]const u8) u8 {
    const a = c.a;
    var j = j_in;
    const run_id = text(pyfmt.get(j, "run_id"));
    const pol = policyOf(j);
    const state = text(pyfmt.get(j, "state"));
    if (std.mem.eql(u8, state, "complete")) {
        const left = deliver(c, state_root, j, "finished", null, null);
        if (left.len > 0) {
            log("forward {s} is complete; {s}", .{ run_id, publish.pendingMessage(a, left, "run forward again") });
            return publish.pending_exit;
        }
        log("forward {s} is already complete", .{run_id});
        return 0;
    }
    if (!std.mem.eql(u8, state, "created") and !std.mem.eql(u8, state, "publishing"))
        refuse("forward {s} is {s}; only a created or publishing forward continues", .{ run_id, state });
    if (std.mem.eql(u8, state, "created")) {
        if (pol != null) {
            const left = deliver(c, state_root, j, "started", "outbox.forward.started", null);
            if (pendingExit(c, left, "nothing was changed", "run forward again", pol)) |code| return code;
        }
        prepare(c, j, plan_text orelse preparedText(c, j));
        j = dictSet(a, j, "state", Py.s("publishing"));
        j = save(c, path, j, "journal.forward.publishing");
    } else if (pol != null) {
        const left = deliver(c, state_root, j, "started", null, null);
        if (pendingExit(c, left, "the forward was not continued", "run forward again", pol)) |code| return code;
    }
    _ = o;
    j = install(c, j, path);
    j = publishModule(c, j, path);
    const t = admin.nowSeconds();
    j = dictSet(a, j, "state", Py.s("complete"));
    j = dictSet(a, j, "completed_at", .{ .float = t });
    j = dictSet(a, j, "message", Py.s("forwarded"));
    j = save(c, path, j, "journal.forward.complete");
    const m = entryOf(j);
    const live = text(pyfmt.get(m, "live_software"));
    const tree = text(pyfmt.get(j, "new_target"));
    if (pol != null) {
        const left = deliver(c, state_root, j, "finished", "outbox.forward.finished", null);
        if (left.len > 0) {
            log("forwarded {s} -> {s}; {s}", .{ live, tree, publish.pendingMessage(a, left, "run rollback to undo, or run forward again to deliver") });
            return publish.pending_exit;
        }
    }
    const old_kind = text(pyfmt.get(j, "old_kind"));
    if (std.mem.eql(u8, old_kind, "directory")) {
        log("forwarded {s} -> {s}; the previous directory is kept at {s}", .{ live, tree, text(pyfmt.get(m, "retired")) });
    } else if (std.mem.eql(u8, old_kind, "link")) {
        log("forwarded {s} -> {s}; the link pointed at {s}", .{ live, tree, text(pyfmt.get(j, "old_target")) });
    } else {
        log("forwarded {s} -> {s}", .{ live, tree });
    }
    return 0;
}

// ---- output ---------------------------------------------------------------

fn document(a: Allocator, p: Plan, run_id: ?[]const u8, hidden: ?[]const u8, state: []const u8, dry: bool) Py {
    return .{ .dict = a.dupe(Py.Entry, &.{
        .{ .key = "abi", .value = abi_mod.toPy(a, p.abi) catch oom() },
        .{ .key = "abi_notes", .value = abi_mod.notesPy(a, p.abi) catch oom() },
        .{ .key = "action", .value = Py.s(p.action) },
        .{ .key = "base_libs_changed", .value = if (p.base_libs_changed) |b| .{ .bool = b } else .null },
        .{ .key = "dry_run", .value = .{ .bool = dry } },
        .{ .key = "live_path", .value = Py.s(p.live) },
        .{ .key = "module", .value = Py.s(p.module) },
        .{ .key = "module_file", .value = Py.s(p.live_module) },
        .{ .key = "new_target", .value = Py.s(p.tree) },
        .{ .key = "old_kind", .value = Py.s(p.old_kind) },
        .{ .key = "old_target", .value = Py.opt(p.old_target) },
        .{ .key = "retired_path", .value = Py.opt(hidden) },
        .{ .key = "run_id", .value = Py.opt(run_id) },
        .{ .key = "state", .value = Py.s(state) },
    }) catch oom() };
}

fn printDocument(a: Allocator, doc: Py) void {
    const out = json.dumps(a, doc, 2, true) catch oom();
    cli.put(1, out);
    cli.put(1, "\n");
}

fn dryRunLines(p: Plan, hidden: []const u8) void {
    if (p.unchanged) {
        log("{s}: {s} already links to {s}; nothing to change", .{ p.module, p.live, p.tree });
    } else if (std.mem.eql(u8, p.old_kind, "missing")) {
        log("would adopt {s}: {s} becomes a link to {s}", .{ p.module, p.live, p.tree });
    } else if (std.mem.eql(u8, p.old_kind, "directory")) {
        log("would give back {s}: the directory {s} moves to {s} and a link to {s} takes its place", .{ p.module, p.live, hidden, p.tree });
    } else {
        log("would retarget {s}: the link {s} changes from {s} to {s}", .{ p.module, p.live, p.old_target orelse "", p.tree });
    }
    if (!p.unchanged) log("would write the module file {s}", .{p.live_module});
    for (p.notices) |line| log("{s}", .{line});
}

// ---- the command ----------------------------------------------------------

/// An unfinished forward of the stable path `live`, or null.
fn unfinished(c: *admin.Ctx, state_root: []const u8, live: []const u8) ?Py {
    for (main_mod.listJournals(c.a, state_root)) |j| {
        if (!admin.eqlStr(pyfmt.get(j, "kind"), "forward")) continue;
        const st = text(pyfmt.get(j, "state"));
        if (!std.mem.eql(u8, st, "created") and !std.mem.eql(u8, st, "publishing")) continue;
        if (std.mem.eql(u8, text(pyfmt.get(entryOf(j), "live_software")), live)) return j;
    }
    return null;
}

/// The unfinished forward `listed`, read again as admin.loadRunJournal
/// reads a journal: continuing it moves trees and runs the ledger command
/// its journal records, so the journal and its run directory have to
/// belong to the caller, with no write access for group or others, and the
/// journal has to name its own directory. What is read has to be the
/// unfinished forward of `live` still.
fn ownUnfinished(c: *admin.Ctx, state_root: []const u8, listed: Py, live: []const u8) Py {
    const id = text(pyfmt.get(listed, "run_id"));
    const j = admin.loadRunJournal(c.a, state_root, id).journal;
    const st = text(pyfmt.get(j, "state"));
    const open = std.mem.eql(u8, st, "created") or std.mem.eql(u8, st, "publishing");
    if (!admin.eqlStr(pyfmt.get(j, "kind"), "forward") or !open or !std.mem.eql(u8, text(pyfmt.get(entryOf(j), "live_software")), live))
        refuse("the journal of run {s} is not the unfinished forward of {s}; check the journals under {s}/runs", .{ id, live, state_root });
    return j;
}

// ---- standing check and run-path filter -------------------------------------

/// One forwarder the state root records: the newest complete record for a
/// stable path, from a forward or from a run that took the link over.
const Standing = struct {
    live: []const u8,
    module: []const u8,
    expect_target: []const u8,
    module_file: []const u8,
    live_module: []const u8,
    module_hash: []const u8,
    base_source: []const u8,
    base_target: []const u8,
    base_hash: []const u8,
    base_roots: []const []const u8,
    when: f64,
    take_over_at: ?f64,
    run_id: []const u8,
    libs: Py,
};

fn when(v: ?Py) ?f64 {
    const x = v orelse return null;
    return switch (x) {
        .int => |n| @floatFromInt(n),
        .float => |f| f,
        else => null,
    };
}

/// The forwarders of a state root, one per stable path, newest record wins.
/// A rolled back or unfinished record names nothing.
fn standing(c: *admin.Ctx, state_root: []const u8) []const Standing {
    const a = c.a;
    var out: std.ArrayList(Standing) = .empty;
    for (main_mod.listJournals(a, state_root)) |j| {
        const kind = text(pyfmt.get(j, "kind"));
        const is_forward = std.mem.eql(u8, kind, "forward");
        if (!std.mem.eql(u8, text(pyfmt.get(j, "state")), "complete")) continue;
        const plan = pyfmt.get(j, "modules_plan") orelse continue;
        if (plan != .list) continue;
        const at = when(pyfmt.get(j, "completed_at")) orelse 0;
        for (plan.list) |m| {
            var s_: Standing = undefined;
            const live = text(pyfmt.get(m, "live_software"));
            if (is_forward) {
                s_ = .{
                    .live = live,
                    .module = text(pyfmt.get(j, "module")),
                    .expect_target = text(pyfmt.get(j, "new_target")),
                    .module_file = text(pyfmt.get(j, "module_file")),
                    .live_module = text(pyfmt.get(m, "live_module")),
                    .module_hash = text(pyfmt.get(m, "new_hash")),
                    .base_source = text(pyfmt.get(j, "module_file")),
                    .base_target = text(pyfmt.get(j, "new_target")),
                    .base_hash = text(pyfmt.get(j, "base_module_sha256")),
                    .base_roots = stringsOf(a, pyfmt.get(j, "base_roots")),
                    .when = at,
                    .take_over_at = null,
                    .run_id = text(pyfmt.get(j, "run_id")),
                    .libs = pyfmt.get(j, "new_libs") orelse .null,
                };
            } else if (admin.eqlStr(pyfmt.get(m, "retired_kind"), "generation")) {
                s_ = .{
                    .live = live,
                    .module = "",
                    .expect_target = text(pyfmt.get(m, "retired")),
                    .module_file = "",
                    .live_module = text(pyfmt.get(m, "live_module")),
                    .module_hash = text(pyfmt.get(m, "new_hash")),
                    .base_source = "",
                    .base_target = "",
                    .base_hash = "",
                    .base_roots = &.{},
                    .when = at,
                    .take_over_at = at,
                    .run_id = text(pyfmt.get(j, "run_id")),
                    .libs = pyfmt.get(m, "new_libs") orelse .null,
                };
            } else continue;
            var replaced = false;
            for (out.items) |*e| if (std.mem.eql(u8, e.live, live)) {
                replaced = true;
                if (e.when <= s_.when) {
                    // A take over keeps what the forward before it recorded.
                    if (s_.take_over_at != null) {
                        s_.module = e.module;
                        s_.module_file = e.module_file;
                        s_.base_source = e.base_source;
                        s_.base_target = e.base_target;
                        s_.base_hash = e.base_hash;
                        s_.base_roots = e.base_roots;
                    }
                    e.* = s_;
                }
            };
            if (!replaced) out.append(a, s_) catch oom();
        }
    }
    return out.items;
}

fn stringsOf(a: Allocator, v: ?Py) []const []const u8 {
    const l = v orelse return &.{};
    if (l != .list) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (l.list) |x| if (admin.str(x)) |sv| out.append(a, sv) catch oom();
    return out.items;
}

fn finding(a: Allocator, s_: Standing, what: []const u8, detail: []const u8) Py {
    return .{ .dict = a.dupe(Py.Entry, &.{
        .{ .key = "live", .value = Py.s(s_.live) },
        .{ .key = "module", .value = Py.s(s_.module) },
        .{ .key = "finding", .value = Py.s(what) },
        .{ .key = "detail", .value = Py.s(detail) },
        .{ .key = "run_id", .value = Py.s(s_.run_id) },
    }) catch oom() };
}

/// A finding for the recorded library digests of the tree `at` that no longer
/// match its files: `generation-libs-changed` for a hidden generation of the
/// stable path, `base-libs-changed` for any other target.
fn libsChanged(a: Allocator, findings: *std.ArrayList(Py), s_: Standing, at: []const u8) void {
    const now = soname.digests(a, at) catch oom();
    var bad: std.ArrayList([]const u8) = .empty;
    for (s_.libs.dict) |e| {
        var same = false;
        for (now) |d| {
            if (std.mem.eql(u8, d.name, e.key)) same = std.mem.eql(u8, d.sha256, text(e.value));
        }
        if (!same) bad.append(a, e.key) catch oom();
    }
    if (bad.items.len == 0) return;
    const what = if (isGeneration(s_.live, at)) "generation-libs-changed" else "base-libs-changed";
    const listed = abi_mod.joined(a, bad.items) catch oom();
    findings.append(a, finding(a, s_, what, a.print("{d} library file(s) of {s} differ from the recorded digests or are gone: {s}", .{ bad.items.len, at, listed }) catch oom())) catch oom();
}

/// The findings for one forwarder: what of its recorded state no longer holds.
fn rowFindings(c: *admin.Ctx, o: Options, s_: Standing, findings: *std.ArrayList(Py)) void {
    const a = c.a;
    const lk = kindOf(s_.live);
    if (!std.mem.eql(u8, lk, "symlink")) {
        findings.append(a, finding(a, s_, "not-a-link", a.print("{s} is {s}, not a link", .{ s_.live, lk }) catch oom())) catch oom();
        return;
    }
    const got = linkTarget(a, s_.live, readLink(a, s_.live) orelse "");
    if (!std.mem.eql(u8, got, admin.abspath(a, s_.expect_target)))
        findings.append(a, finding(a, s_, "target-changed", a.print("the link leads to {s}; the last record names {s}", .{ got, s_.expect_target }) catch oom())) catch oom();
    if (fsx.statAt(fsx.cwd, s_.live, true)) |st| {
        if (!st.isDir()) {
            findings.append(a, finding(a, s_, "target-missing", a.print("{s} does not lead to a directory", .{s_.live}) catch oom())) catch oom();
        } else if (s_.libs == .dict and std.mem.eql(u8, got, admin.abspath(a, s_.expect_target))) {
            libsChanged(a, findings, s_, got);
        }
    } else |_| findings.append(a, finding(a, s_, "target-missing", a.print("a lookup through {s} fails", .{s_.live}) catch oom())) catch oom();
    if (s_.live_module.len > 0) {
        if (!std.mem.eql(u8, kindOf(s_.live_module), "file")) {
            findings.append(a, finding(a, s_, "module-file-changed", a.print("{s} is not a file", .{s_.live_module}) catch oom())) catch oom();
        } else if (!std.mem.eql(u8, sha256Hex(a, readAll(c, s_.live_module)), s_.module_hash)) {
            findings.append(a, finding(a, s_, "module-file-changed", a.print("{s} differs from the recorded text", .{s_.live_module}) catch oom())) catch oom();
        }
    }
    if (s_.base_hash.len > 0 and s_.base_source.len > 0) {
        if (!std.mem.eql(u8, kindOf(s_.base_source), "file")) {
            findings.append(a, finding(a, s_, "base-module-changed", a.print("the base module file {s} is gone", .{s_.base_source}) catch oom())) catch oom();
        } else if (!std.mem.eql(u8, sha256Hex(a, readAll(c, s_.base_source)), s_.base_hash)) {
            findings.append(a, finding(a, s_, "base-module-changed", a.print("the base module file {s} differs from its digest at adopt time", .{s_.base_source}) catch oom())) catch oom();
        }
    }
    if (o.max_age_days) |days| if (s_.take_over_at) |at| {
        const age = (admin.nowSeconds() - at) / 86400.0;
        if (age > days) findings.append(a, finding(a, s_, "take-over-old", a.print("taken over {d:.1} days ago; the limit is {d}", .{ age, days }) catch oom())) catch oom();
    };
}

/// forward --check: walk the recorded forwarders and report what drifted.
/// Returns 0 with no finding, 1 with any.
fn check(c: *admin.Ctx, o: Options, state_root: []const u8) u8 {
    const a = c.a;
    var findings: std.ArrayList(Py) = .empty;
    const rows = standing(c, state_root);
    for (rows) |s_| rowFindings(c, o, s_, &findings);
    if (o.json) {
        const doc: Py = .{ .dict = a.dupe(Py.Entry, &.{
            .{ .key = "state_root", .value = Py.s(state_root) },
            .{ .key = "forwarders", .value = .{ .int = @intCast(rows.len) } },
            .{ .key = "findings", .value = .{ .list = findings.items } },
        }) catch oom() };
        printDocument(a, doc);
    } else {
        for (findings.items) |f| log("{s}: {s}: {s}", .{ text(pyfmt.get(f, "live")), text(pyfmt.get(f, "finding")), text(pyfmt.get(f, "detail")) });
        log("{d} forwarder(s) checked, {d} finding(s)", .{ rows.len, findings.items.len });
    }
    return if (findings.items.len == 0) 0 else 1;
}

/// `path` as a regular expression that matches it literally.
fn regexEscape(a: std.mem.Allocator, path: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (path) |ch| {
        if (std.mem.indexOfScalar(u8, ".+*?()[]{}|^$\\", ch) != null) out.append(a, '\\') catch oom();
        out.append(a, ch) catch oom();
    }
    return out.items;
}

/// The value for EASYBUILD_RPATH_FILTER: the two default patterns, which the
/// option replaces, then one pattern per forwarder that matches every
/// directory under the base tree of that module and nothing else. A pattern
/// for a whole base root would drop the run-path entries of every base
/// library, forwarded or not.
fn printRpathFilter(c: *admin.Ctx, state_root: []const u8) u8 {
    const a = c.a;
    var parts: std.ArrayList([]const u8) = .empty;
    parts.append(a, "/lib.*") catch oom();
    parts.append(a, "/usr.*") catch oom();
    for (standing(c, state_root)) |s_| {
        if (s_.base_target.len == 0) continue;
        const abs = admin.abspath(a, s_.base_target);
        if (std.mem.indexOfScalar(u8, abs, ',') != null or std.mem.indexOfScalar(u8, abs, '\n') != null or std.mem.indexOfScalar(u8, abs, '\r') != null)
            refuse("the base tree {s} cannot be put in EASYBUILD_RPATH_FILTER: its path contains a comma or a newline", .{abs});
        const pattern = a.print("{s}/.*", .{regexEscape(a, abs)}) catch oom();
        var dup = false;
        for (parts.items) |q| dup = dup or std.mem.eql(u8, q, pattern);
        if (!dup) parts.append(a, pattern) catch oom();
    }
    const joined = std.mem.join(a, ",", parts.items) catch oom();
    cli.put(1, joined);
    cli.put(1, "\n");
    return 0;
}

/// Whether the journal `j` is a forward of `live`, or a run that took the link
/// at `live` over.
fn concerns(j: Py, live: []const u8) bool {
    if (admin.eqlStr(pyfmt.get(j, "kind"), "forward"))
        return std.mem.eql(u8, text(pyfmt.get(entryOf(j), "live_software")), live);
    const plan = pyfmt.get(j, "modules_plan") orelse return false;
    if (plan != .list) return false;
    for (plan.list) |m| {
        if (admin.eqlStr(pyfmt.get(m, "retired_kind"), "generation") and std.mem.eql(u8, text(pyfmt.get(m, "live_software")), live)) return true;
    }
    return false;
}

/// The non-empty `field` of the newest complete forward record of `live`, or
/// run record that took it over, that has one.
fn recordedText(c: *admin.Ctx, state_root: []const u8, live: []const u8, field: []const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    var at: f64 = -1;
    for (main_mod.listJournals(c.a, state_root)) |j| {
        if (!std.mem.eql(u8, text(pyfmt.get(j, "state")), "complete")) continue;
        if (!concerns(j, live)) continue;
        const value = text(pyfmt.get(j, field));
        const done = when(pyfmt.get(j, "completed_at")) orelse 0;
        if (value.len > 0 and done >= at) {
            best = value;
            at = done;
        }
    }
    return best;
}

/// The end condition of the newest complete forward record of `live`, or run
/// record that took it over, that has one.
fn recordedEndCondition(c: *admin.Ctx, state_root: []const u8, live: []const u8) ?[]const u8 {
    return recordedText(c, state_root, live, "end_condition");
}

// ---- list and users ---------------------------------------------------------

/// What the link at `live` leads to now, resolved, or null when `live` is no
/// link.
fn currentTarget(a: Allocator, live: []const u8) ?[]const u8 {
    if (!std.mem.eql(u8, kindOf(live), "symlink")) return null;
    return linkTarget(a, live, readLink(a, live) orelse return null);
}

/// How the forwarder `s_` relates to `target`: a hidden generation beside the
/// stable path, a tree under a base root its record names, or anything else.
fn targetKind(a: Allocator, s_: Standing, target: []const u8) []const u8 {
    if (isGeneration(s_.live, target)) return "generation";
    for (s_.base_roots) |root| if (admin.isWithin(a, target, admin.abspath(a, root))) return "base";
    return "other";
}

/// NAME/VERSION of a forwarder: the module its record names, else the last two
/// components of its stable path.
fn moduleOf(a: Allocator, s_: Standing) []const u8 {
    if (s_.module.len > 0) return s_.module;
    const dir = std.fs.path.dirname(s_.live) orelse return std.fs.path.basename(s_.live);
    return a.print("{s}/{s}", .{ std.fs.path.basename(dir), std.fs.path.basename(s_.live) }) catch oom();
}

fn lessStanding(_: void, x: Standing, y: Standing) bool {
    return std.mem.lessThan(u8, x.live, y.live);
}

fn isoTime(a: Allocator, t: f64) []const u8 {
    return admin.gmtimeStamp(a, t, true);
}

fn dash(v: []const u8) []const u8 {
    return if (v.len == 0) "-" else v;
}

/// The forwarders of a state root, by stable path.
fn sortedStanding(c: *admin.Ctx, state_root: []const u8) []const Standing {
    const rows = c.a.dupe(Standing, standing(c, state_root)) catch oom();
    std.mem.sort(Standing, rows, {}, lessStanding);
    return rows;
}

/// forward --list: one row for each recorded forwarder. Returns 0.
fn listForwarders(c: *admin.Ctx, o: Options, state_root: []const u8) u8 {
    const a = c.a;
    const rows = sortedStanding(c, state_root);
    const cells = a.alloc([8][]const u8, rows.len) catch oom();
    var docs: std.ArrayList(Py) = .empty;
    for (rows, cells) |s_, *cell| {
        var found: std.ArrayList(Py) = .empty;
        rowFindings(c, .{ .software = "", .modules = "", .state_root = state_root }, s_, &found);
        const target = currentTarget(a, s_.live);
        const kind: []const u8 = if (target) |t| targetKind(a, s_, t) else "none";
        const since: ?[]const u8 = if (s_.when > 0) isoTime(a, s_.when) else null;
        const reason = recordedText(c, state_root, s_.live, "reason") orelse "";
        const end = recordedText(c, state_root, s_.live, "end_condition") orelse "";
        cell.* = .{ moduleOf(a, s_), kind, dash(since orelse ""), if (found.items.len == 0) "ok" else "findings", s_.live, dash(target orelse ""), dash(reason), dash(end) };
        docs.append(a, .{ .dict = a.dupe(Py.Entry, &.{
            .{ .key = "module", .value = Py.s(moduleOf(a, s_)) },
            .{ .key = "live", .value = Py.s(s_.live) },
            .{ .key = "target", .value = Py.opt(target) },
            .{ .key = "target_kind", .value = Py.s(kind) },
            .{ .key = "since", .value = Py.opt(since) },
            .{ .key = "reason", .value = Py.s(reason) },
            .{ .key = "end_condition", .value = Py.s(end) },
            .{ .key = "check_findings", .value = .{ .bool = found.items.len > 0 } },
            .{ .key = "run_id", .value = Py.s(s_.run_id) },
        }) catch oom() }) catch oom();
    }
    if (o.json) {
        printDocument(a, .{ .dict = a.dupe(Py.Entry, &.{
            .{ .key = "state_root", .value = Py.s(state_root) },
            .{ .key = "forwarders", .value = .{ .list = docs.items } },
        }) catch oom() });
        return 0;
    }
    if (rows.len == 0) {
        cli.out("no forwarder is recorded in {s}\n", .{state_root});
        return 0;
    }
    const header = [8][]const u8{ "MODULE", "TARGET-KIND", "SINCE", "CHECK", "LIVE", "TARGET", "REASON", "END-CONDITION" };
    var width: [8]usize = @splat(0);
    for (header, 0..) |h, i| width[i] = h.len;
    for (cells) |cell| for (cell, 0..) |v, i| {
        width[i] = @max(width[i], v.len);
    };
    var lines: std.ArrayList([8][]const u8) = .empty;
    lines.append(a, header) catch oom();
    lines.appendSlice(a, cells) catch oom();
    for (lines.items) |cell| {
        var line: std.ArrayList(u8) = .empty;
        for (cell, 0..) |v, i| {
            line.appendSlice(a, v) catch oom();
            if (i + 1 < cell.len) line.appendNTimes(a, ' ', width[i] - v.len + 2) catch oom();
        }
        cli.out("{s}\n", .{line.items});
    }
    return 0;
}

/// Add `raw`, a link text or a path, as a tree the link at `live` led to.
fn addPast(a: Allocator, out: *std.ArrayList([]const u8), live: []const u8, raw: []const u8) void {
    if (raw.len == 0) return;
    const tree = linkTarget(a, live, raw);
    for (out.items) |x| if (std.mem.eql(u8, x, tree)) return;
    out.append(a, tree) catch oom();
}

/// The trees the link at `live` led to or was recorded to lead to, from the
/// forward records, the take over records and their rollbacks: the old and
/// the new target of each, and the directory a conversion moved aside.
fn pastTargets(c: *admin.Ctx, state_root: []const u8, live: []const u8) []const []const u8 {
    const a = c.a;
    var out: std.ArrayList([]const u8) = .empty;
    for (main_mod.listJournals(a, state_root)) |j| {
        const state = text(pyfmt.get(j, "state"));
        if (!std.mem.eql(u8, state, "complete") and !std.mem.eql(u8, state, "rolled_back")) continue;
        if (admin.eqlStr(pyfmt.get(j, "kind"), "forward")) {
            const entry = entryOf(j);
            if (!std.mem.eql(u8, text(pyfmt.get(entry, "live_software")), live)) continue;
            addPast(a, &out, live, text(pyfmt.get(j, "old_target")));
            addPast(a, &out, live, text(pyfmt.get(j, "new_target")));
            if (std.mem.eql(u8, text(pyfmt.get(j, "old_kind")), "directory")) addPast(a, &out, live, text(pyfmt.get(entry, "retired")));
            continue;
        }
        const plan = pyfmt.get(j, "modules_plan") orelse continue;
        if (plan != .list) continue;
        for (plan.list) |m| {
            if (!admin.eqlStr(pyfmt.get(m, "retired_kind"), "generation")) continue;
            if (!std.mem.eql(u8, text(pyfmt.get(m, "live_software")), live)) continue;
            addPast(a, &out, live, text(pyfmt.get(m, "old_target")));
            addPast(a, &out, live, text(pyfmt.get(m, "new_target")));
        }
    }
    return out.items;
}

/// One process under a tree of a forwarder.
const Process = struct {
    holder: inuse.Holder,
    /// The tree the process holds a path under.
    tree: []const u8,
};

/// What `forward --users` reports for one forwarder.
const UserRow = struct {
    s: Standing,
    target: ?[]const u8,
    stale: []const Process,
    current: []const Process,
};

fn processDoc(a: Allocator, p: Process) Py {
    return .{ .dict = a.dupe(Py.Entry, &.{
        .{ .key = "pid", .value = .{ .int = @intCast(p.holder.pid) } },
        .{ .key = "uid", .value = .{ .int = p.holder.uid } },
        .{ .key = "comm", .value = Py.s(p.holder.comm) },
        .{ .key = "start", .value = Py.s(isoTime(a, p.holder.start)) },
        .{ .key = "what", .value = Py.s(p.holder.what) },
        .{ .key = "path", .value = Py.s(p.holder.path) },
        .{ .key = "tree", .value = Py.s(p.tree) },
    }) catch oom() };
}

fn processList(a: Allocator, ps: []const Process) Py {
    const out = a.alloc(Py, ps.len) catch oom();
    for (ps, out) |p, *slot| slot.* = processDoc(a, p);
    return .{ .list = out };
}

fn processLine(a: Allocator, p: Process) []const u8 {
    return a.print("    pid {d} uid {d} {s} started {s}: {s} {s}", .{ p.holder.pid, p.holder.uid, p.holder.comm, isoTime(a, p.holder.start), p.holder.what, p.holder.path }) catch oom();
}

/// The first index of `real` in `trees`, appended when it is new.
fn treeSlot(a: Allocator, trees: *std.ArrayList([]const u8), real: []const u8) usize {
    for (trees.items, 0..) |t, i| if (std.mem.eql(u8, t, real)) return i;
    trees.append(a, real) catch oom();
    return trees.items.len - 1;
}

/// The processes of one tree slot, as a row's list: one entry for each pid not
/// in `seen`.
fn addProcesses(a: Allocator, out: *std.ArrayList(Process), found: []const inuse.Holder, tree: []const u8) void {
    for (found) |h| {
        var dup = false;
        for (out.items) |q| dup = dup or q.holder.pid == h.pid;
        if (!dup) out.append(a, .{ .holder = h, .tree = tree }) catch oom();
    }
}

/// forward --users: the processes on this node that hold a path under a tree
/// each forwarder led to before, and under the tree it leads to now. Returns
/// 0 when no forwarder has a stale process, 1 when one has.
fn userReport(c: *admin.Ctx, o: Options, state_root: []const u8) u8 {
    const a = c.a;
    const rows = sortedStanding(c, state_root);
    var trees: std.ArrayList([]const u8) = .empty;
    const Shape = struct { current: ?usize, stale: []const usize };
    const shapes = a.alloc(Shape, rows.len) catch oom();
    for (rows, shapes) |s_, *shape| {
        const target = currentTarget(a, s_.live);
        const real_current: ?[]const u8 = if (target) |t| inuse.realTree(a, t) else if (std.mem.eql(u8, kindOf(s_.live), "dir")) inuse.realTree(a, s_.live) else null;
        shape.current = if (real_current) |r| treeSlot(a, &trees, r) else null;
        var stale: std.ArrayList(usize) = .empty;
        for (pastTargets(c, state_root, s_.live)) |past| {
            const slot = treeSlot(a, &trees, inuse.realTree(a, past));
            if (shape.current != null and shape.current.? == slot) continue;
            var dup = false;
            for (stale.items) |x| dup = dup or x == slot;
            if (!dup) stale.append(a, slot) catch oom();
        }
        shape.stale = stale.items;
    }
    const found = inuse.holders(a, std.heap.page_allocator, trees.items);
    const out = a.alloc(UserRow, rows.len) catch oom();
    var stale_total: usize = 0;
    for (rows, shapes, out) |s_, shape, *row| {
        var stale: std.ArrayList(Process) = .empty;
        for (shape.stale) |slot| addProcesses(a, &stale, found.trees[slot], trees.items[slot]);
        var current: std.ArrayList(Process) = .empty;
        if (shape.current) |slot| addProcesses(a, &current, found.trees[slot], trees.items[slot]);
        stale_total += stale.items.len;
        row.* = .{ .s = s_, .target = currentTarget(a, s_.live), .stale = stale.items, .current = current.items };
    }
    if (o.json) {
        const docs = a.alloc(Py, out.len) catch oom();
        for (out, docs) |row, *slot| slot.* = .{ .dict = a.dupe(Py.Entry, &.{
            .{ .key = "module", .value = Py.s(moduleOf(a, row.s)) },
            .{ .key = "live", .value = Py.s(row.s.live) },
            .{ .key = "target", .value = Py.opt(row.target) },
            .{ .key = "stale", .value = processList(a, row.stale) },
            .{ .key = "current", .value = processList(a, row.current) },
        }) catch oom() };
        printDocument(a, .{ .dict = a.dupe(Py.Entry, &.{
            .{ .key = "state_root", .value = Py.s(state_root) },
            .{ .key = "scope", .value = Py.s("this node") },
            .{ .key = "forwarders", .value = .{ .list = docs } },
            .{ .key = "stale_processes", .value = .{ .int = @intCast(stale_total) } },
            .{ .key = "unreadable", .value = .{ .int = @intCast(found.unreadable) } },
        }) catch oom() });
        return if (stale_total == 0) 0 else 1;
    }
    for (out) |row| {
        cli.out("{s} ({s}) leads to {s}\n", .{ row.s.live, moduleOf(a, row.s), row.target orelse "no tree" });
        cli.out("  stale: {d} process(es)\n", .{row.stale.len});
        for (row.stale[0..@min(row.stale.len, users_shown)]) |p| cli.out("{s}\n", .{processLine(a, p)});
        if (row.stale.len > users_shown) cli.out("    and {d} more; --json lists all\n", .{row.stale.len - users_shown});
        cli.out("  current: {d} process(es)\n", .{row.current.len});
    }
    if (found.unreadable > 0)
        cli.out("unreadable: {d} process(es) could not be read, those of other users or with a path too long to read; they are in none of the counts above\n", .{found.unreadable});
    cli.out("{d} forwarder(s) checked on this node, {d} stale process(es)\n", .{ rows.len, stale_total });
    return if (stale_total == 0) 0 else 1;
}

/// How many stale processes the text lists for one forwarder.
const users_shown = 10;

/// forward: returns the exit status.
pub fn forward(a: Allocator, env: probe.Env, o_in: Options) u8 {
    var o = o_in;
    quiet = o.json;
    var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    const c = &ctx;
    if (o.run_id) |id| if (!admin.plainRunId(id)) refuse("run id is not a plain name: '{s}'", .{id});
    const policy: ?Py = if (o.ledger_config) |lc| blk: {
        var why: []const u8 = "";
        break :blk publish.loadConfig(a, lc, &why) catch |err| switch (err) {
            error.OutOfMemory => oom(),
            else => refuse("{s}", .{why}),
        };
    } else null;
    const state_root = admin.abspath(a, o.state_root);
    if (o.check) return check(c, o, state_root);
    if (o.print_rpath_filter) return printRpathFilter(c, state_root);
    if (o.list) return listForwarders(c, o, state_root);
    if (o.users) return userReport(c, o, state_root);
    if (o.dry_run) {
        const p = inspect(c, o, state_root);
        const hidden = hiddenOf(a, p.live, o.run_id orelse "RUN_ID");
        dryRunLines(p, hidden);
        if (o.json) printDocument(a, document(a, p, null, if (p.unchanged or !std.mem.eql(u8, p.old_kind, "directory")) null else hidden, "dry-run", true));
        return 0;
    }
    const parts = splitModule(o.module) orelse
        refuse("--module must be NAME/VERSION, two names with one slash between them: '{s}'", .{o.module});
    const live = admin.abspath(a, std.fs.path.join(a, &.{ o.software, parts.name, parts.version }) catch oom());
    // The checks run once before the lock, so a refusal leaves the state
    // root as it was, and again under it.
    if (unfinished(c, state_root, live) == null) _ = inspect(c, o, state_root);
    const l = admin.lock(c, state_root, o.lock_timeout);
    defer admin.release(l);
    if (unfinished(c, state_root, live)) |listed| {
        const open = ownUnfinished(c, state_root, listed, live);
        const same = std.mem.eql(u8, text(pyfmt.get(open, "new_target")), admin.abspath(a, o.to));
        if (!same) refuse("forward {s} of {s} is unfinished with another provider tree; run it again with --to {s}, or roll it back", .{ text(pyfmt.get(open, "run_id")), live, text(pyfmt.get(open, "new_target")) });
        const id = text(pyfmt.get(open, "run_id"));
        log("continuing forward {s}", .{id});
        const code = drive(c, state_root, journalPath(a, state_root, id), open, o, null);
        if (o.json and code == 0) printDocument(a, resultDocument(a, open, journalPath(a, state_root, id)));
        return code;
    }
    const p = inspect(c, o, state_root);
    if (p.unchanged) {
        log("{s}: {s} already links to {s}; nothing changed", .{ p.module, p.live, p.tree });
        if (o.json) printDocument(a, document(a, p, null, null, "unchanged", false));
        return 0;
    }
    for (p.notices) |line| log("{s}", .{line});
    const run_id = pick(a, "", o, p, state_root);
    o.run_id = run_id;
    admin.makeRunDir(a, state_root, run_id) catch |err| refuse("{s}", .{main_mod.osError(a, err, state_root)});
    const path = journalPath(a, state_root, run_id);
    var j = newJournal(c, o, p, state_root, run_id, policy);
    j = save(c, path, j, "journal.forward.created");
    log("forward {s}: {s} of {s}", .{ run_id, p.action, p.live });
    if (p.old_generation != null) {
        if (recordedEndCondition(c, state_root, p.live)) |end|
            log("end condition recorded for this take over: {s}", .{end})
        else
            log("no end condition was recorded for this take over", .{});
    }
    const code = drive(c, state_root, path, j, o, p.text);
    if (o.json and code == 0) {
        const hidden = if (std.mem.eql(u8, p.old_kind, "directory")) hiddenOf(a, p.live, run_id) else null;
        printDocument(a, document(a, p, run_id, hidden, "complete", false));
    }
    return code;
}

fn resultDocument(a: Allocator, open: Py, path: []const u8) Py {
    _ = path;
    const m = entryOf(open);
    const old_kind = text(pyfmt.get(open, "old_kind"));
    const p: Plan = .{
        .module = text(pyfmt.get(open, "module")),
        .live = text(pyfmt.get(m, "live_software")),
        .tree = text(pyfmt.get(open, "new_target")),
        .module_rel = text(pyfmt.get(m, "rel")),
        .live_module = text(pyfmt.get(m, "live_module")),
        .text = "",
        .old_kind = old_kind,
        .old_target = admin.str(pyfmt.get(open, "old_target")),
        .action = if (std.mem.eql(u8, old_kind, "missing")) "adopt" else if (std.mem.eql(u8, old_kind, "directory")) "give back" else "retarget",
        .allowed = &.{},
        .unchanged = false,
    };
    const doc = document(a, p, text(pyfmt.get(open, "run_id")), if (std.mem.eql(u8, old_kind, "directory")) text(pyfmt.get(m, "retired")) else null, "complete", false);
    return dictSet(a, doc, "abi", pyfmt.get(open, "abi_findings") orelse Py{ .dict = &.{} });
}

// ---- rollback -------------------------------------------------------------

fn restoreModule(c: *admin.Ctx, j: Py) void {
    const a = c.a;
    const m = entryOf(j);
    const live_module = text(pyfmt.get(m, "live_module"));
    const rel = text(pyfmt.get(m, "rel"));
    const k = kindOf(live_module);
    const new_hash = text(pyfmt.get(m, "new_hash"));
    const old_hash = text(pyfmt.get(m, "old_hash"));
    if (pyfmt.truthy(pyfmt.get(m, "existed"))) {
        const backup = text(pyfmt.get(m, "backup"));
        if (!std.mem.eql(u8, kindOf(backup), "file")) refuse("no backup to restore for {s}", .{rel});
        const previous = readAll(c, backup);
        if (!std.mem.eql(u8, sha256Hex(a, previous), old_hash)) refuse("backup for {s} changed", .{rel});
        if (std.mem.eql(u8, k, "file")) {
            const have = sha256Hex(a, readAll(c, live_module));
            if (std.mem.eql(u8, have, old_hash)) return;
            if (!std.mem.eql(u8, have, new_hash)) refuse("{s} is neither the old nor the new module file", .{live_module});
        } else refuse("{s} is {s}, not the module file this forward wrote", .{ live_module, k });
        writeFileAt(c, live_module, previous, "forward.restore.module", backup);
        return;
    }
    if (std.mem.eql(u8, k, "missing")) return;
    if (std.mem.eql(u8, k, "file") and std.mem.eql(u8, sha256Hex(a, readAll(c, live_module)), new_hash)) {
        hit(c, "forward.restore.remove");
        unlink(c, live_module);
        return;
    }
    refuse("{s} is not the module file this forward created", .{live_module});
}

/// Put the stable path back as it was, from what the disk shows.
fn undo(c: *admin.Ctx, j: Py) void {
    const a = c.a;
    const m = entryOf(j);
    const live = text(pyfmt.get(m, "live_software"));
    const hidden = text(pyfmt.get(m, "retired"));
    const tree = text(pyfmt.get(j, "new_target"));
    const old_kind = text(pyfmt.get(j, "old_kind"));
    const old_target = text(pyfmt.get(j, "old_target"));
    const run_id = text(pyfmt.get(j, "run_id"));
    armPins(j);
    var why: swap.Why = .{};
    swap.recoverEntries(a, live, hidden, &why) catch swapFailure(why);
    const is_new = linksTo(a, live, tree);
    if (std.mem.eql(u8, old_kind, "directory")) {
        if (is_new) {
            if (!std.mem.eql(u8, kindOf(hidden), "dir"))
                refuse("forward {s} cannot be rolled back: the directory it replaced, {s}, is gone", .{ run_id, hidden });
            const how = swap.swapEntries(a, live, hidden, allowExchange(j), true, c.faults(), "forward.rollback.swap", &why) catch swapFailure(why);
            log("restored the directory {s} ({s})", .{ live, @tagName(how) });
        } else if (std.mem.eql(u8, kindOf(live), "dir") and (std.mem.eql(u8, kindOf(hidden), "missing") or linksTo(a, hidden, tree))) {
            // The directory is already back: the retired slot is gone, or it is the staging link to the provider.
        } else if (!std.mem.eql(u8, kindOf(live), "dir")) {
            refuse("{s} is {s}, not the link to {s} that forward {s} made; roll back the later change first", .{ live, kindOf(live), tree, run_id });
        } else {
            refuse("forward {s} cannot be rolled back: {s} is a directory but not the link to {s}, and the replaced directory is still at {s} ({s})", .{ run_id, live, tree, hidden, kindOf(hidden) });
        }
        if (linksTo(a, hidden, tree)) {
            hit(c, "forward.rollback.unlink");
            unlink(c, hidden);
        }
    } else if (std.mem.eql(u8, old_kind, "link")) {
        if (is_new) {
            if (!std.mem.eql(u8, kindOf(hidden), "missing")) {
                if (!std.mem.eql(u8, kindOf(hidden), "symlink")) refuse("{s} is {s}, not a link", .{ hidden, kindOf(hidden) });
                unlink(c, hidden);
            }
            hit(c, "forward.rollback.link");
            makeLink(c, old_target, hidden);
            hit(c, "forward.rollback.rename");
            sys.renameat(fsx.cwd, hidden, fsx.cwd, live) catch |err| refuse("{s}", .{main_mod.osError(a, err, hidden)});
            flushParent(c, live);
            log("restored the link {s} -> {s}", .{ live, old_target });
        } else if (!linksTo(a, live, old_target)) {
            refuse("{s} is not the link to {s} that forward {s} made; roll back the later change first", .{ live, tree, run_id });
        }
        if (linksTo(a, hidden, tree) or linksTo(a, hidden, old_target)) unlink(c, hidden);
    } else {
        if (is_new) {
            hit(c, "forward.rollback.unlink");
            unlink(c, live);
            log("removed the link {s}", .{live});
        } else if (!std.mem.eql(u8, kindOf(live), "missing")) {
            refuse("{s} is not the link to {s} that forward {s} made; roll back the later change first", .{ live, tree, run_id });
        }
        if (linksTo(a, hidden, tree)) unlink(c, hidden);
    }
    restoreModule(c, j);
}

/// rollback of a forward journal: the stable path and the module file go back
/// as they were. Returns the exit status.
pub fn rollback(c: *admin.Ctx, state_root: []const u8, run_id: []const u8, path: []const u8, j_in: Py) u8 {
    const a = c.a;
    var j = j_in;
    const pol = admin.retirePublisher(c, j);
    var finished_id: ?Py = null;
    var started = false;
    if (pol) |p| {
        const left = admin.retireDeliver(c, state_root, run_id, p, &.{}, null);
        if (left.len > 0 and pyfmt.truthy(pyfmt.get(p, "required"))) {
            log("run {s} was not rolled back: {s}", .{ run_id, publish.pendingMessage(a, left, "run rollback again") });
            return publish.pending_exit;
        }
        var why: []const u8 = "";
        const data = publish.load(a, runDir(a, state_root, run_id), &why) catch |err| switch (err) {
            error.OutOfMemory => oom(),
            else => refuse("{s}", .{why}),
        };
        for ((pyfmt.get(data, "events") orelse Py{ .list = &.{} }).list) |ev| {
            const rec = pyfmt.get(ev, "record") orelse continue;
            const stage = text(pyfmt.get(rec, "stage"));
            const act = text(pyfmt.get(rec, "action"));
            if (std.mem.eql(u8, stage, "started") and std.mem.eql(u8, act, "forward")) started = true;
            if (admin.eqlStr(pyfmt.get(ev, "status"), "acknowledged") and std.mem.eql(u8, act, "forward") and std.mem.eql(u8, stage, "finished"))
                finished_id = pyfmt.get(pyfmt.get(ev, "receipt") orelse Py{ .dict = &.{} }, "id");
        }
    }
    const state = text(pyfmt.get(j, "state"));
    if (std.mem.eql(u8, state, "rolled_back")) {
        if (pol) |p| {
            var recs_stage: ?[]const u8 = null;
            if (finished_id != null) recs_stage = "finished" else if (started) recs_stage = "aborted";
            if (recs_stage) |stage| {
                const recs = publish.forwardRecords(a, p, j, stage, admin.nowSeconds(), if (finished_id != null) finished_id else null) catch oom();
                const left = admin.retireDeliver(c, state_root, run_id, p, recs, "outbox.forward.rollback_finished");
                if (left.len > 0) {
                    log("run {s} is already rolled back; {s}", .{ run_id, publish.pendingMessage(a, left, "run rollback again") });
                    return publish.pending_exit;
                }
            }
        }
        log("run {s} is already rolled back", .{run_id});
        return 0;
    }
    if (pol) |p| if (finished_id != null) {
        const recs = publish.forwardRecords(a, p, j, "started", admin.nowSeconds(), finished_id) catch oom();
        const left = admin.retireDeliver(c, state_root, run_id, p, recs, "outbox.forward.rollback_started");
        if (left.len > 0 and pyfmt.truthy(pyfmt.get(p, "required"))) {
            log("run {s} was not rolled back: {s}", .{ run_id, publish.pendingMessage(a, left, "run rollback again") });
            return publish.pending_exit;
        }
    };
    if (!std.mem.eql(u8, state, "created") and !std.mem.eql(u8, state, "publishing") and !std.mem.eql(u8, state, "complete"))
        refuse("run {s} is {s}; only a forward that has started can roll back", .{ run_id, state });
    if (!std.mem.eql(u8, state, "created")) {
        j = setEntry(a, j, "status", Py.s("restoring"));
        j = save(c, path, j, "journal.forward.restoring");
        undo(c, j);
    }
    const t = admin.nowSeconds();
    j = setEntry(a, j, "status", Py.s("restored"));
    j = dictSet(a, j, "state", Py.s("rolled_back"));
    j = dictSet(a, j, "rolled_back_at", .{ .float = t });
    j = dictSet(a, j, "message", Py.s("rolled back"));
    j = save(c, path, j, "journal.forward.rolled_back");
    if (pol) |p| {
        var recs_stage: ?[]const u8 = null;
        if (finished_id != null) recs_stage = "finished" else if (started) recs_stage = "aborted";
        if (recs_stage) |stage| {
            const recs = publish.forwardRecords(a, p, j, stage, admin.nowSeconds(), if (finished_id != null) finished_id else null) catch oom();
            const left = admin.retireDeliver(c, state_root, run_id, p, recs, "outbox.forward.rollback_finished");
            if (left.len > 0) {
                log("run {s} rolled back; {s}", .{ run_id, publish.pendingMessage(a, left, "run rollback again") });
                return publish.pending_exit;
            }
        }
    }
    const m = entryOf(j);
    log("run {s} rolled back; {s} restored", .{ run_id, text(pyfmt.get(m, "live_software")) });
    return 0;
}

fn previewRestoreModule(c: *admin.Ctx, j: Py) void {
    const a = c.a;
    const m = entryOf(j);
    const live_module = text(pyfmt.get(m, "live_module"));
    const rel = text(pyfmt.get(m, "rel"));
    const k = kindOf(live_module);
    const new_hash = text(pyfmt.get(m, "new_hash"));
    const old_hash = text(pyfmt.get(m, "old_hash"));
    if (pyfmt.truthy(pyfmt.get(m, "existed"))) {
        const backup = text(pyfmt.get(m, "backup"));
        if (!std.mem.eql(u8, kindOf(backup), "file")) refuse("no backup to restore for {s}", .{rel});
        const previous = readAll(c, backup);
        if (!std.mem.eql(u8, sha256Hex(a, previous), old_hash)) refuse("backup for {s} changed", .{rel});
        if (std.mem.eql(u8, k, "file")) {
            const have = sha256Hex(a, readAll(c, live_module));
            if (!std.mem.eql(u8, have, old_hash) and !std.mem.eql(u8, have, new_hash))
                refuse("{s} is neither the old nor the new module file", .{live_module});
            if (!std.mem.eql(u8, have, old_hash)) if (swap.previewCreateAt(a, live_module)) |e| refuse("{s}", .{main_mod.errnoPath(a, e, live_module)});
        } else refuse("{s} is {s}, not the module file this forward wrote", .{ live_module, k });
        log("would restore module {s}", .{rel});
        return;
    }
    if (std.mem.eql(u8, k, "missing")) {
        log("would restore module {s}", .{rel});
        return;
    }
    if (std.mem.eql(u8, k, "file") and std.mem.eql(u8, sha256Hex(a, readAll(c, live_module)), new_hash)) {
        if (swap.previewUnlinkAt(a, live_module)) |e| refuse("{s}", .{main_mod.errnoPath(a, e, live_module)});
        log("would remove module {s}", .{rel});
        return;
    }
    refuse("{s} is not the module file this forward created", .{live_module});
}

fn previewUndo(c: *admin.Ctx, j: Py) void {
    const a = c.a;
    const m = entryOf(j);
    const live = text(pyfmt.get(m, "live_software"));
    const hidden = text(pyfmt.get(m, "retired"));
    const tree = text(pyfmt.get(j, "new_target"));
    const old_kind = text(pyfmt.get(j, "old_kind"));
    const old_target = text(pyfmt.get(j, "old_target"));
    const run_id = text(pyfmt.get(j, "run_id"));
    armPins(j);
    var why: swap.Why = .{};
    const pair = swap.previewRecover(a, live, hidden, &why) catch swapFailure(why);
    const live_now = pair.live;
    const hidden_now = pair.other;
    const is_new = linksTo(a, live_now, tree);
    if (std.mem.eql(u8, old_kind, "directory")) {
        if (is_new) {
            if (!std.mem.eql(u8, kindOf(hidden_now), "dir"))
                refuse("forward {s} cannot be rolled back: the directory it replaced, {s}, is gone", .{ run_id, hidden });
            _ = swap.previewSwap(a, live, hidden, live_now, hidden_now, allowExchange(j), true, &why) catch swapFailure(why);
            log("would restore the directory {s}", .{live});
        } else if (std.mem.eql(u8, kindOf(live_now), "dir") and (std.mem.eql(u8, kindOf(hidden_now), "missing") or linksTo(a, hidden_now, tree))) {
            log("would restore the directory {s}", .{live});
        } else if (!std.mem.eql(u8, kindOf(live_now), "dir")) {
            refuse("{s} is {s}, not the link to {s} that forward {s} made; roll back the later change first", .{ live, kindOf(live_now), tree, run_id });
        } else {
            refuse("forward {s} cannot be rolled back: {s} is a directory but not the link to {s}, and the replaced directory is still at {s} ({s})", .{ run_id, live, tree, hidden, kindOf(hidden_now) });
        }
        if (linksTo(a, hidden_now, tree)) {
            if (swap.previewUnlinkNameAt(a, hidden)) |e| refuse("{s}", .{main_mod.errnoPath(a, e, hidden)});
            log("would remove the link {s}", .{hidden});
        }
    } else if (std.mem.eql(u8, old_kind, "link")) {
        if (is_new) {
            if (!std.mem.eql(u8, kindOf(hidden_now), "missing") and !std.mem.eql(u8, kindOf(hidden_now), "symlink"))
                refuse("{s} is {s}, not a link", .{ hidden, kindOf(hidden_now) });
            if (std.mem.eql(u8, kindOf(hidden_now), "symlink")) {
                if (swap.previewUnlinkNameAt(a, hidden)) |e| refuse("{s}", .{main_mod.errnoPath(a, e, hidden)});
            }
            const resolved = resolveExisting(a, old_target) orelse refuse("cannot resolve the link target {s}", .{old_target});
            if (!std.mem.eql(u8, resolved, old_target) or !std.mem.eql(u8, kindOf(resolved), "dir"))
                refuse("refusing to link {s} to {s}: it is not the real directory that was checked", .{ hidden, old_target });
            if (swap.previewCreateAt(a, hidden)) |e| refuse("cannot create the link {s}: {s}", .{ hidden, main_mod.errnoPath(a, e, hidden) });
            if (swap.previewRenameAt(a, hidden, live)) |e| refuse("{s}", .{main_mod.errnoPath(a, e, hidden)});
            log("would restore the link {s} -> {s}", .{ live, old_target });
        } else if (!linksTo(a, live_now, old_target)) {
            refuse("{s} is not the link to {s} that forward {s} made; roll back the later change first", .{ live, tree, run_id });
        } else log("would restore the link {s} -> {s}", .{ live, old_target });
        if (linksTo(a, hidden_now, tree) or linksTo(a, hidden_now, old_target)) {
            if (swap.previewUnlinkNameAt(a, hidden)) |e| refuse("{s}", .{main_mod.errnoPath(a, e, hidden)});
            log("would remove the link {s}", .{hidden});
        }
    } else {
        if (is_new) {
            if (swap.previewUnlinkNameAt(a, live)) |e| refuse("{s}", .{main_mod.errnoPath(a, e, live)});
            log("would remove the link {s}", .{live});
        } else if (!std.mem.eql(u8, kindOf(live_now), "missing")) {
            refuse("{s} is not the link to {s} that forward {s} made; roll back the later change first", .{ live, tree, run_id });
        }
        if (linksTo(a, hidden_now, tree)) {
            if (swap.previewUnlinkNameAt(a, hidden)) |e| refuse("{s}", .{main_mod.errnoPath(a, e, hidden)});
            log("would remove the link {s}", .{hidden});
        }
    }
    previewRestoreModule(c, j);
}

/// rollback --dry-run of a forward journal. The refusals match rollback, and
/// the stable path, the module file and the journal stay as they are.
pub fn previewRollback(c: *admin.Ctx, state_root: []const u8, run_id: []const u8, path: []const u8, j: Py) u8 {
    const a = c.a;
    const pol = admin.retirePublisher(c, j);
    if (pol) |p| {
        var why: []const u8 = "";
        _ = publish.previewLedger(a, runDir(a, state_root, run_id), p, &why) catch |err| switch (err) {
            error.OutOfMemory => oom(),
            else => refuse("{s}", .{why}),
        };
    }
    const state_name = text(pyfmt.get(j, "state"));
    if (std.mem.eql(u8, state_name, "rolled_back")) {
        log("run {s} is already rolled back", .{run_id});
        return 0;
    }
    if (!std.mem.eql(u8, state_name, "created") and !std.mem.eql(u8, state_name, "publishing") and !std.mem.eql(u8, state_name, "complete"))
        refuse("run {s} is {s}; only a forward that has started can roll back", .{ run_id, state_name });
    if (swap.previewCreateAt(a, path)) |e| refuse("{s}", .{main_mod.errnoPath(a, e, path)});
    if (!std.mem.eql(u8, state_name, "created")) {
        const was_quiet = quiet;
        quiet = true;
        previewUndo(c, j);
        quiet = was_quiet;
        log("would undo run {s}", .{run_id});
        previewUndo(c, j);
    } else {
        log("would undo run {s}", .{run_id});
        log("would restore {s}", .{text(pyfmt.get(entryOf(j), "live_software"))});
    }
    return 0;
}

// ---- status ---------------------------------------------------------------

/// What the stable path was before the forward, as one phrase.
fn before(a: Allocator, j: Py) []const u8 {
    const old_kind = text(pyfmt.get(j, "old_kind"));
    if (std.mem.eql(u8, old_kind, "directory")) return a.print("a directory, kept at {s}", .{text(pyfmt.get(entryOf(j), "retired"))}) catch oom();
    if (std.mem.eql(u8, old_kind, "link")) return a.print("a link to {s}", .{text(pyfmt.get(j, "old_target"))}) catch oom();
    return "missing";
}

/// The lines `status` prints for a forward journal.
pub fn statusText(a: Allocator, j: Py) []const u8 {
    const m = entryOf(j);
    return a.print("{s}  {s}  forward  {s}\n  live {s} -> {s}; before: {s}\n  reason: {s}\n", .{
        text(pyfmt.get(j, "run_id")),
        text(pyfmt.get(j, "state")),
        text(pyfmt.get(j, "module")),
        text(pyfmt.get(m, "live_software")),
        text(pyfmt.get(j, "new_target")),
        before(a, j),
        text(pyfmt.get(j, "reason")),
    }) catch oom();
}

/// The object `status --json` prints for a forward journal.
pub fn statusRow(a: Allocator, j: Py) Py {
    const m = entryOf(j);
    const get = struct {
        fn f(v: Py, k: []const u8) Py {
            return pyfmt.get(v, k) orelse .null;
        }
    }.f;
    return .{ .dict = a.dupe(Py.Entry, &.{
        .{ .key = "kind", .value = Py.s("forward") },
        .{ .key = "live_software", .value = get(m, "live_software") },
        .{ .key = "message", .value = get(j, "message") },
        .{ .key = "module", .value = get(j, "module") },
        .{ .key = "new_target", .value = get(j, "new_target") },
        .{ .key = "old_kind", .value = get(j, "old_kind") },
        .{ .key = "old_target", .value = get(j, "old_target") },
        .{ .key = "reason", .value = get(j, "reason") },
        .{ .key = "retired", .value = get(m, "retired") },
        .{ .key = "run_id", .value = get(j, "run_id") },
        .{ .key = "state", .value = get(j, "state") },
    }) catch oom() };
}
