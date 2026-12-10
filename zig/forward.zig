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
const swap = @import("swap.zig");
const run_mod = @import("run.zig");
const pathwalk = @import("pathwalk.zig");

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
    module: []const u8,
    to: []const u8,
    module_file: []const u8,
    reason: []const u8,
    run_id: ?[]const u8 = null,
    dry_run: bool = false,
    json: bool = false,
    lock_timeout: f64 = 0,
    ledger_config: ?[]const u8 = null,
    allow_missing: []const []const u8 = &.{},
};

/// What a forward does to the stable path, by what the path is.
const Plan = struct {
    module: []const u8,
    live: []const u8,
    tree: []const u8,
    module_rel: []const u8,
    live_module: []const u8,
    text: []const u8,
    old_kind: []const u8,
    old_target: ?[]const u8,
    action: []const u8,
    allowed: []const []const u8,
    unchanged: bool,
};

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

/// `source` with each occurrence of the path `from` replaced by `to`. An
/// occurrence counts when it is a whole path or a directory above one: the
/// character before it is not part of a path name, and the one after it is
/// the end, a slash or not part of a path name. `count` receives how many.
fn redirect(a: Allocator, source: []const u8, from: []const u8, to: []const u8, count: *usize) []const u8 {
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

fn stringList(a: Allocator, items: []const []const u8) Py {
    const out = a.alloc(Py, items.len) catch oom();
    for (items, out) |x, *slot| slot.* = Py.s(x);
    return .{ .list = out };
}

// ---- the checks -----------------------------------------------------------

/// Every check that comes before a change. Each refusal names what failed
/// and exits with status 2.
fn inspect(c: *admin.Ctx, o: Options, state_root: []const u8) Plan {
    const a = c.a;
    if (!std.unicode.utf8ValidateSlice(o.module) or !std.unicode.utf8ValidateSlice(o.to) or !std.unicode.utf8ValidateSlice(o.module_file))
        refuse("--module, --to and --module-file must be UTF-8 text", .{});
    const parts = splitModule(o.module) orelse
        refuse("--module must be NAME/VERSION, two names with one slash between them: '{s}'", .{o.module});
    const software = admin.abspath(a, o.software);
    const modules = admin.abspath(a, o.modules);
    if (!std.mem.eql(u8, kindOf(software), "dir")) refuse("software path is not a real directory: {s} ({s})", .{ software, kindOf(software) });
    if (!std.mem.eql(u8, kindOf(modules), "dir")) refuse("modules path is not a real directory: {s} ({s})", .{ modules, kindOf(modules) });
    const live = admin.abspath(a, std.fs.path.join(a, &.{ software, parts.name, parts.version }) catch oom());
    const tree = admin.abspath(a, o.to);

    const tree_stat = fsx.statAt(fsx.cwd, tree, true) catch refuse("the provider tree {s} does not exist", .{tree});
    if (!tree_stat.isDir()) refuse("the provider tree {s} is not a directory", .{tree});
    const tail = a.print("/{s}", .{o.module}) catch oom();
    if (!std.mem.endsWith(u8, tree, tail))
        refuse("the provider tree {s} does not end in {s}; a forwarder leads to the same NAME/VERSION directory of another stack", .{ tree, o.module });
    if (std.mem.eql(u8, tree, live) or admin.isWithin(a, tree, live))
        refuse("the provider tree {s} is the live path {s} or inside it", .{ tree, live });

    const file_kind = kindOf(o.module_file);
    if (!std.mem.eql(u8, file_kind, "file")) refuse("{s} is not a regular file ({s})", .{ o.module_file, file_kind });
    const source = readAll(c, o.module_file);
    if (!std.unicode.utf8ValidateSlice(source)) refuse("{s} is not UTF-8 text", .{o.module_file});
    var count: usize = 0;
    const redirected = redirect(a, source, tree, live, &count);
    if (count == 0) refuse("{s} does not contain {s}, so its root cannot be redirected to {s}", .{ o.module_file, tree, live });
    const new_root = modulefile.parseRoot(redirected) orelse
        refuse("{s} has no root assignment after the redirect, so the module file would not name {s}", .{ o.module_file, live });
    if (!std.mem.eql(u8, admin.abspath(a, new_root.path), live))
        refuse("the root assignment of {s} is {s}, not {s}; the module file cannot be redirected to {s}", .{ o.module_file, new_root.path, tree, live });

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

    const lk = kindOf(live);
    var old_kind: []const u8 = undefined;
    var old_target: ?[]const u8 = null;
    var action: []const u8 = undefined;
    var unchanged = false;
    var current_exists = false;
    if (std.mem.eql(u8, lk, "missing")) {
        old_kind = "missing";
        action = "adopt";
    } else if (std.mem.eql(u8, lk, "dir")) {
        old_kind = "directory";
        action = "give back";
        current_exists = true;
    } else if (std.mem.eql(u8, lk, "symlink")) {
        old_kind = "link";
        action = "retarget";
        const link_text = readLink(a, live) orelse refuse("cannot read the link {s}", .{live});
        old_target = link_text;
        if (std.mem.eql(u8, linkTarget(a, live, link_text), tree)) {
            unchanged = true;
            action = "unchanged";
        }
        if (fsx.statAt(fsx.cwd, live, true)) |st| current_exists = st.isDir() else |_| {}
    } else {
        refuse("{s} is {s}, not a directory or a link", .{ live, if (std.mem.eql(u8, lk, "file")) "a file" else "a special file" });
    }

    var allowed: std.ArrayList([]const u8) = .empty;
    if (current_exists and !unchanged) {
        const want = soname.collect(a, live) catch oom();
        const have = soname.collect(a, tree) catch oom();
        const gone = soname.missing(a, want, have) catch oom();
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
    return .{
        .module = o.module,
        .live = live,
        .tree = tree,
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
        .{ .key = "allowed_missing_sonames", .value = stringList(a, p.allowed) },
        .{ .key = "created_at", .value = .{ .float = t } },
        .{ .key = "updated_at", .value = .{ .float = t } },
        .{ .key = "completed_at", .value = .null },
        .{ .key = "rolled_back_at", .value = .null },
        .{ .key = "message", .value = Py.s("") },
        .{ .key = "links_plan", .value = .{ .list = &.{} } },
        .{ .key = "modules_plan", .value = .{ .list = items } },
    };
    for (fields) |f| j = dictSet(a, j, f.key, f.value);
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
    var count: usize = 0;
    const out = redirect(c.a, readAll(c, source), text(pyfmt.get(j, "new_target")), text(pyfmt.get(m, "live_software")), &count);
    if (count == 0) refuse("{s} no longer contains {s}", .{ source, text(pyfmt.get(j, "new_target")) });
    return out;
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
            sys.renameat(fsx.cwd, hidden, fsx.cwd, live) catch |err| refuse("{s}", .{main_mod.osError(a, err, hidden)});
            flushParent(c, live);
            method = "rename-over";
        } else {
            hit(c, "forward.rename");
            if (!std.mem.eql(u8, kindOf(live), "missing")) refuse("{s} appeared before the forward could create it", .{live});
            sys.renameat(fsx.cwd, hidden, fsx.cwd, live) catch |err| refuse("{s}", .{main_mod.osError(a, err, hidden)});
            flushParent(c, live);
            method = "rename";
        }
    } else {
        method = if (std.mem.eql(u8, old_kind, "directory")) "renameat2-exchange" else "rename";
    }
    j = setEntry(a, j, "status", Py.s("swapped"));
    j = setEntry(a, j, "swap_method", Py.s(method));
    j = setEntry(a, j, "published_at", .{ .float = admin.nowSeconds() });
    log("swapped {s} ({s})", .{ rel, method });
    return save(c, path, j, "journal.forward.swap");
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
        if (pyfmt.truthy(pyfmt.get(m, "existed"))) {
            if (!std.mem.eql(u8, k, "file") or !std.mem.eql(u8, sha256Hex(a, readAll(c, live_module)), text(pyfmt.get(m, "old_hash"))))
                refuse("{s} is not the previous module file", .{live_module});
        } else if (!std.mem.eql(u8, k, "missing")) {
            refuse("{s} appeared before it could be written", .{live_module});
        }
        const parent = std.fs.path.dirname(live_module) orelse "/";
        atomic.makedirs(parent) catch |err| refuse("{s}", .{main_mod.osError(a, err, parent)});
        writeFileAt(c, live_module, bytes, "forward.module", prepared);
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
        .{ .key = "action", .value = Py.s(p.action) },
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
    if (unfinished(c, state_root, live)) |open| {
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
    const run_id = pick(a, "", o, p, state_root);
    o.run_id = run_id;
    atomic.makedirs(runDir(a, state_root, run_id)) catch |err| refuse("{s}", .{main_mod.osError(a, err, state_root)});
    const path = journalPath(a, state_root, run_id);
    var j = newJournal(c, o, p, state_root, run_id, policy);
    j = save(c, path, j, "journal.forward.created");
    log("forward {s}: {s} of {s}", .{ run_id, p.action, p.live });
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
    return document(a, p, text(pyfmt.get(open, "run_id")), if (std.mem.eql(u8, old_kind, "directory")) text(pyfmt.get(m, "retired")) else null, "complete", false);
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
        } else if (!std.mem.eql(u8, kindOf(live), "dir")) {
            refuse("{s} is {s}, not the link to {s} that forward {s} made; roll back the later change first", .{ live, kindOf(live), tree, run_id });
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
