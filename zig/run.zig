//! run, resume, verify and rollback of a run journal: build into a
//! generation under the state root, check the live tree did not change,
//! plan each module, optionally run a publication-preparation program,
//! verify the stage (verify.zig), then exchange each staged tree with its
//! live directory and write the module files; with a ledger configuration,
//! publish.zig records each stage. Every step is journaled before it
//! happens. A failure while publishing puts the old live trees back.
//! Publish, resume, resume --verify and run --dry-run judge the generation
//! before any log, journal save, eb, or creation of the runs directory, on
//! every backend. A symlink above the generation is followed. Each existing
//! child of the generation is checked without following a link. A symlink
//! or a special file there is refused, and a regular file is left. software
//! and modules must be directories. The run refuses a symlink, a fifo, a
//! socket, or a regular file at each component under software. A dot-named
//! regular file is left. The walk opens every dot-named directory, up to
//! 32 components deep. A non-dot directory at version depth stays closed.
//! `Core`, `Compiler`, and `MPI` stay open through the name directory.
//! EasyBuild's install lock is left when it is a directory or a regular
//! file directly under software/.locks and the name ends with .lock. The
//! refusal exits 2. Every component that cannot be classified is refused.
//! A real `modules` directory that fits in one system call is opened by
//! that call. A longer one is opened one component at a time.
//! A component of a recorded stage path, from the generation through the
//! install directory, is refused when it is a symlink or a non-directory.
//! A link inside any install is left. Resume of a complete run reports
//! that the run is already complete before this judgment. A stage being
//! rebuilt is removed without following links before eb, at every path
//! length. A generation counts as complete only when its directory is
//! classified as a directory and a classified `PAYLOAD` file, a classified
//! `.eb-staged-rebuild-complete` file, or a classified `easybuild/*.eb`
//! file is present. An absent path rebuilds only when its existing
//! ancestors are real directories inside the generation. The
//! judge keeps at most three directories open at a time and reports too many
//! open files as a resource error. A swap
//! exchange or a fallback rename
//! whose close or flush fails after it landed keeps the new names, every
//! owning run's journal records that stop, and resume and rollback stop
//! for intervention.
//! rollbackTo undoes every run published over an earlier one in one pass,
//! and newestComplete names the run that rollback --latest undoes.
//! rollback --dry-run prints the runs a rollback would undo and the trees
//! and module files it would restore, and does not swap, write a journal,
//! write a ledger record, or create a lock file.
//! A parent of mode 0555 that cannot accept the write a rollback would make
//! is refused with the message and exit status of that rollback.
//! A missing lock file the state root cannot create is refused with Errno 13.
//! A missing lock file the state root can create stays missing.
const std = @import("std");
const oom = @import("oom.zig").oom;
const linux = std.os.linux;
const common = @import("zig_common");
const main_mod = @import("main.zig");
const admin = @import("admin.zig");
const engine = @import("engine.zig");
const probe = @import("probe.zig");
const pyfmt = @import("pyfmt.zig");
const swap = @import("swap.zig");
const livecheck = @import("livecheck.zig");
const discover = @import("discover.zig");
const modulefile = @import("modulefile.zig");
const builders = @import("builders.zig");
const publish_mod = @import("publish.zig");
const prefix_mod = @import("prefix.zig");
const dirseal = @import("dirseal.zig");
const faultmount = if (@import("builtin").is_test) @import("faultmount.zig") else struct {};
const verify_mod = @import("verify.zig");
const abi_mod = @import("abi.zig");
const soname = @import("soname.zig");

const sys = common.sys;
const fsx = common.fsx;
const json = common.json;
const atomic = common.atomic;
const state = common.state;
const rootlock = @import("rootlock.zig");
const pathwalk = @import("pathwalk.zig");
const cli = common.cli;
const Allocator = std.mem.Allocator;
const Py = json.Py;

/// Refused and NeedsIntervention are the Python tool's own errors; Os is an
/// OSError it does not catch on the way up, which the command line reports
/// the same way (exit 2) but which leaves the journal as it was.
pub const E = error{ Refused, NeedsIntervention, Os, OutOfMemory };

fn log(comptime f: []const u8, args: anytype) void {
    cli.out("eb-staged-rebuild: " ++ f ++ "\n", args);
}

/// A command's outcome: its exit status and, for a failure, its message.
pub const Result = struct { code: u8, message: []const u8 = "" };

/// One run in progress: its journal, kept as the Python tool keeps it.
pub const R = struct {
    a: Allocator,
    env: probe.Env,
    ctx: *admin.Ctx,
    spec: engine.Spec,
    journal: Py = .{ .dict = &.{} },
    path: []const u8 = "",
    why: []const u8 = "",

    fn faults(r: *R) atomic.Faults {
        return r.ctx.faults();
    }

    fn fail(r: *R, comptime which_err: E, comptime f: []const u8, args: anytype) E {
        r.why = r.a.print(f, args) catch "out of memory";
        return which_err;
    }

    fn refuse(r: *R, comptime f: []const u8, args: anytype) E {
        return r.fail(error.Refused, f, args);
    }

    fn osFail(r: *R, comptime f: []const u8, args: anytype) E {
        return r.fail(error.Os, f, args);
    }

    fn intervene(r: *R, comptime f: []const u8, args: anytype) E {
        return r.fail(error.NeedsIntervention, f, args);
    }

    /// The journal's value of `k`, or null.
    pub fn get(r: *R, k: []const u8) ?Py {
        return pyfmt.get(r.journal, k);
    }

    /// Set `k` in the journal held in memory; saving it is a step of its own.
    pub fn set(r: *R, k: []const u8, v: Py) void {
        r.journal = dictSet(r.a, r.journal, k, v);
    }

    fn str(r: *R, k: []const u8) []const u8 {
        const v = r.get(k) orelse return "";
        return if (v == .str) v.str else "";
    }

    fn list(r: *R, k: []const u8) []Py {
        const v = r.get(k) orelse return &.{};
        if (v != .list) return &.{};
        return @constCast(v.list);
    }

    fn setItem(r: *R, k: []const u8, i: usize, field: []const u8, v: Py) void {
        const items = r.a.dupe(Py, r.list(k)) catch return;
        items[i] = dictSet(r.a, items[i], field, v);
        r.set(k, .{ .list = items });
    }

    fn save(r: *R, step: []const u8) E!void {
        try saveJournal(r, r.path, step, r.faults());
    }

    /// The journal save on a restore path. Python passes a fresh
    /// FaultInjector() there, which records no steps but still reads the
    /// environment's pause and fail hooks; so does this.
    fn saveRestore(r: *R, step: []const u8) E!void {
        try saveJournal(r, r.path, step, r.faults());
    }
};

fn checkStageFilesystem(r: *R, rels: []const []const u8) E!void {
    for (rels) |rel| {
        const target = try std.fs.path.join(r.a, &.{ r.spec.software, rel });
        const target_parent = std.fs.path.dirname(target) orelse "/";
        if (!admin.sameFilesystem(r.ctx, r.spec.state_root, target_parent))
            return r.refuse(
                "the state root and live software tree are on different filesystems; place --state-root beside the software tree",
                .{},
            );
    }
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

fn s(v: ?Py) []const u8 {
    const x = v orelse return "";
    return if (x == .str) x.str else "";
}

fn now() f64 {
    // The release binary does not compile the test clock. A replaceable
    // build (zig build test, the -Dtest-ops artifact) may replace it.
    if (comptime common.atomic.replaceable) return @import("testnow.zig").now();
    return admin.nowSeconds();
}

/// Whether `root`, spelled otherwise, is the directory `live` on this node
/// once every link is resolved: the root of a module written through a link
/// that resolves per node.
fn aliasOf(a: Allocator, root: []const u8, live: []const u8) bool {
    if (root.len == 0 or std.mem.eql(u8, admin.abspath(a, root), admin.abspath(a, live))) return false;
    var rb: [sys.path_max]u8 = undefined;
    var lb: [sys.path_max]u8 = undefined;
    const rr = fsx.realpath(fsx.cwd, root, &rb) catch return false;
    const lr = fsx.realpath(fsx.cwd, live, &lb) catch return false;
    return std.mem.eql(u8, rr, lr);
}

fn kind(p: []const u8) []const u8 {
    return main_mod.lstatKind(p);
}

fn isKind(p: []const u8, k: []const u8) bool {
    return std.mem.eql(u8, kind(p), k);
}

const ReadFail = enum { refuse, os_fail };

fn readBytes(r: *R, p: []const u8, fail: ReadFail) E![]const u8 {
    const f = pathwalk.openFile(p, true) catch |err| switch (fail) {
        .refuse => return r.refuse("{s}", .{main_mod.osError(r.a, err, p)}),
        .os_fail => return r.osFail("{s}", .{main_mod.osError(r.a, err, p)}),
    };
    defer sys.close(f.fd);
    return fsx.readAll(r.a, f.fd, module_byte_limit) catch |err| switch (fail) {
        .refuse => r.refuse("{s}", .{main_mod.osError(r.a, err, p)}),
        .os_fail => r.osFail("{s}", .{main_mod.osError(r.a, err, p)}),
    };
}

const module_byte_limit: usize = 1 << 30;

const hash_chunk_len: usize = 64 * 1024;

fn mapRead(r: *R, err: anyerror, path: []const u8, fail: ReadFail) E {
    return switch (fail) {
        .refuse => r.refuse("{s}", .{main_mod.osError(r.a, err, path)}),
        .os_fail => r.osFail("{s}", .{main_mod.osError(r.a, err, path)}),
    };
}

const HashedFile = struct { bytes: []const u8, hash: []const u8 };

fn readHashed(r: *R, path: []const u8, limit: usize, fail: ReadFail, keep: bool) E!HashedFile {
    const f = pathwalk.openFile(path, true) catch |err| return mapRead(r, err, path, fail);
    defer sys.close(f.fd);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(r.a);
    var chunk: [hash_chunk_len]u8 = undefined;
    var total: usize = 0;
    while (true) {
        const n = sys.read(f.fd, &chunk) catch |err| return mapRead(r, err, path, fail);
        if (n == 0) break;
        if (total + n > limit) return mapRead(r, error.StreamTooLong, path, fail);
        total += n;
        hasher.update(chunk[0..n]);
        if (keep) list.appendSlice(r.a, chunk[0..n]) catch |err| return mapRead(r, err, path, fail);
    }
    var raw: [32]u8 = undefined;
    hasher.final(&raw);
    const hex = std.fmt.bytesToHex(raw, .lower);
    const bytes = if (keep) list.toOwnedSlice(r.a) catch |err| return mapRead(r, err, path, fail) else "";
    return .{ .bytes = bytes, .hash = r.a.dupe(u8, &hex) catch "" };
}

fn sha(a: Allocator, data: []const u8) []const u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &out, .{});
    const hex = std.fmt.bytesToHex(out, .lower);
    return a.dupe(u8, &hex) catch "";
}

/// Reach `step`; a step a test made fail is refused with the text of
/// Python's OSError(EIO, "injected failure at STEP").
fn hit(r: *R, faults: atomic.Faults, step: []const u8) E!void {
    if (faults.fails(step)) return r.osFail("[Errno 5] injected failure at {s}", .{step});
}

/// Resolve symlinks strictly above a recorded root (`software`, `modules`, or
/// `state_root`), leaving components inside that root verbatim so `O_NOFOLLOW`
/// checks still refuse every interior symlink.
fn resolveRecordedPrefix(r: *R, path: []const u8) []const u8 {
    const roots = [_][]const u8{
        r.spec.modules,
        r.str("modules"),
        r.spec.software,
        r.str("software"),
        r.spec.state_root,
        r.str("state_root"),
    };
    var best: []const u8 = "";
    for (roots) |raw| {
        const root = std.mem.trimEnd(u8, raw, "/");
        if (root.len == 0 or root.len <= best.len) continue;
        if (std.mem.eql(u8, path, root) or (path.len > root.len and std.mem.startsWith(u8, path, root) and path[root.len] == '/'))
            best = root;
    }
    if (best.len == 0 or !std.mem.eql(u8, kind(best), "dir")) return path;
    var buf: [sys.path_max]u8 = undefined;
    const real = fsx.realpath(fsx.cwd, best, &buf) catch return path;
    const suffix = path[best.len..];
    if (suffix.len == 0) return r.a.dupe(u8, real) catch path;
    return std.fmt.allocPrint(r.a, "{s}{s}", .{ real, suffix }) catch path;
}

fn write(r: *R, path: []const u8, data: []const u8, step: []const u8, metadata_from: ?[]const u8, faults: atomic.Faults) E!void {
    var why: atomic.Why = .{};
    const target = resolveRecordedPrefix(r, path);
    const meta = if (metadata_from) |mf| resolveRecordedPrefix(r, mf) else null;
    // atomic_write raises Refused for what it refuses and OSError for what
    // the system refused; a failure a test injected carries OSError's text.
    atomic.atomicWrite(r.a, target, data, .{ .faults = faults, .step = step, .metadata_from = meta }, &why) catch |err| {
        if (err == error.Refused and !std.mem.startsWith(u8, why.msg, "[Errno ")) return r.refuse("{s}", .{why.msg});
        return r.osFail("{s}", .{if (err == error.Refused) why.msg else main_mod.osError(r.a, err, path)});
    };
}

fn saveJournal(r: *R, path: []const u8, step: []const u8, faults: atomic.Faults) E!void {
    if (r.get("ledger_policy")) |lp| if (pyfmt.truthy(lp)) {
        r.set("schema", .{ .int = 4 });
        r.set("publication", Py.s("directory-swap"));
    } else {
        r.set("schema", .{ .int = 2 });
    } else r.set("schema", .{ .int = 2 });
    const p = r.get("publication");
    if (p == null or p.? == .null) r.set("publication", Py.s("directory-swap"));
    const body = json.dumps(r.a, r.journal, 2, true) catch return error.OutOfMemory;
    const raw = r.a.print("{s}\n", .{body}) catch return error.OutOfMemory;
    try write(r, path, raw, step, null, faults);
}

fn joinCmd(a: Allocator, cmd: []const []const u8) []const u8 {
    return std.mem.join(a, " ", cmd) catch "";
}

fn pyList(a: Allocator, items: []const []const u8) Py {
    const out = a.alloc(Py, items.len) catch oom();
    for (items, 0..) |x, i| out[i] = Py.s(x);
    return .{ .list = out };
}

fn nowStampRunId(a: Allocator) []const u8 {
    const t = now();
    const secs: u64 = @intFromFloat(@floor(t));
    const es = std.time.epoch.EpochSeconds{ .secs = secs };
    const day = es.getEpochDay().calculateYearDay();
    const md = day.calculateMonthDay();
    const ds = es.getDaySeconds();
    return a.print("{d:0>4}{d:0>2}{d:0>2}-{d:0>2}{d:0>2}{d:0>2}", .{ day.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute() }) catch "";
}

fn runDir(a: Allocator, state_root: []const u8, run_id: []const u8) []const u8 {
    return std.fs.path.join(a, &.{ state_root, "runs", run_id }) catch "";
}

// ---- the environment eb runs with -------------------------------------------

/// child_env: the install-path and ghost-removal variables replaced, and the
/// module files of the live module tree, all/ under it unless the eb
/// arguments or the environment give EasyBuild another suffix, first on
/// MODULEPATH. That directory is listed once. A component that is the same
/// path after lexical normalization is dropped, and every other component
/// is kept byte for byte, including an empty one. Running eb without these
/// would let it install into its default path, so an allocation failure is
/// an error, never a fallback to the parent environment.
fn childEnv(r: *R, env: probe.Env, software: []const u8, modules: []const u8, live_modules: []const u8) E!common.proc.Envp {
    var b = try childEnvBuilder(r, env, software, modules, live_modules, r.spec.build_dir != null);
    return envpOf(r, &b);
}

/// The environment of the dry runs: the build's, with
/// EASYBUILD_OUTPUT_STYLE=basic. With rich, EasyBuild wraps its output at
/// the console width and, once FORCE_COLOR is set and not empty, colours it
/// through a pipe too; basic output, which EasyBuild reads since 4.5.0, has
/// neither, and --output-style among the eb arguments still wins.
fn preflightScratch(r: *R) E![]const u8 {
    const scratch = fsx.mkdtemp(r.a, "/tmp", "ebsr-preflight-") catch |err| return r.refuse("{s}", .{main_mod.osError(r.a, err, "/tmp")});
    atomic.makedirs(try std.fs.path.join(r.a, &.{ scratch, "software" })) catch |err| return r.refuse("{s}", .{main_mod.osError(r.a, err, scratch)});
    atomic.makedirs(try std.fs.path.join(r.a, &.{ scratch, "modules" })) catch |err| return r.refuse("{s}", .{main_mod.osError(r.a, err, scratch)});
    return scratch;
}

/// Dry runs install into a private directory, not the live software tree.
/// MODULEPATH still lists the live module tree so EasyBuild can name modules.
fn dryRunEnv(r: *R, scratch: []const u8) E!common.proc.Envp {
    const software = try std.fs.path.join(r.a, &.{ scratch, "software" });
    const modules = try std.fs.path.join(r.a, &.{ scratch, "modules" });
    var b = try childEnvBuilder(r, r.env, software, modules, r.spec.modules, false);
    try b.set("EASYBUILD_OUTPUT_STYLE", "basic");
    return envpOf(r, &b);
}

/// fsx.absPath, with the error zig-common 0.14.0 added mapped back into E.
/// OutOfMemory stays OutOfMemory. A removed working directory leaves a
/// relative path normalized as written, as admin.abspath and
/// rootlock.acquire do, so that error is not added to E.
fn lexicalAbs(a: Allocator, path: []const u8) E![]u8 {
    return fsx.absPath(a, path) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => fsx.normPath(a, path),
    };
}

/// The environment childEnv gives, before it becomes an envp.
fn childEnvBuilder(r: *R, env: probe.Env, software: []const u8, modules: []const u8, live_modules: []const u8, drop_buildpath: bool) E!common.env.Builder {
    const a = r.a;
    var b = try common.env.Builder.fromEnv(a, common.env.Env.fromEnvp(env.envp));
    for ([_][]const u8{ "EASYBUILD_INSTALLPATH", "EASYBUILD_PREFIX", "EASYBUILD_REMOVE_GHOST_INSTALL_DIRS", "EASYBUILD_INSTALLPATH_SOFTWARE", "EASYBUILD_INSTALLPATH_MODULES" }) |k| b.unset(k);
    if (drop_buildpath) b.unset("EASYBUILD_BUILDPATH");
    try b.set("EASYBUILD_INSTALLPATH_SOFTWARE", software);
    try b.set("EASYBUILD_INSTALLPATH_MODULES", modules);
    const live = try engine.modulePath(a, live_modules, engine.modulesSuffix(r.spec.eb_args, b.get("EASYBUILD_SUFFIX_MODULES_PATH")));
    const mp = b.get("MODULEPATH") orelse "";
    const live_norm = try lexicalAbs(a, live);
    var parts: std.ArrayList([]const u8) = .empty;
    // An empty string has no components. Splitting it would yield one empty
    // component and leave a trailing colon on the live directory.
    if (mp.len != 0) {
        var it = std.mem.splitScalar(u8, mp, ':');
        while (it.next()) |x| {
            // An empty component is not a spelling of the live directory.
            if (x.len != 0 and std.mem.eql(u8, try lexicalAbs(a, x), live_norm)) continue;
            try parts.append(a, x);
        }
    }
    const joined = if (parts.items.len > 0) try a.print("{s}:{s}", .{ live, try std.mem.join(a, ":", parts.items) }) else live;
    try b.set("MODULEPATH", joined);
    return b;
}

fn envpOf(r: *R, b: *common.env.Builder) E!common.proc.Envp {
    return b.envp() catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        // Paths come from argv and the environment, which cannot hold NUL.
        error.InvalidArgument => r.refuse("eb's environment would hold a NUL byte", .{}),
    };
}

fn resolveExe(a: Allocator, env: probe.Env, name: []const u8) ?[]const u8 {
    if (std.mem.findScalar(u8, name, '/') != null) return admin.abspath(a, name);
    return common.proc.which(a, name, probe.searchPath(a, env)) catch null;
}

// ---- learning the module list ----------------------------------------------

/// strip_escapes: text without its ANSI CSI and OSC escape sequences. With
/// rich, EasyBuild colours its output once FORCE_COLOR is set and not empty,
/// through a pipe too, unless its output style is basic; the dry runs ask
/// for basic output, but --output-style among the eb arguments wins. A
/// sequence ends on its line, and one that does not end there is kept.
fn stripEscapes(a: Allocator, text: []const u8) []const u8 {
    const esc = std.ascii.control_code.esc;
    if (std.mem.findScalar(u8, text, esc) == null) return text;
    var out: std.ArrayList(u8) = .empty;
    out.ensureTotalCapacity(a, text.len) catch oom();
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == esc) if (escapeLen(text[i..])) |n| {
            i += n;
            continue;
        };
        out.appendAssumeCapacity(text[i]);
        i += 1;
    }
    return out.items;
}

/// The length of the CSI or OSC sequence rest starts with, as ECMA-48 has
/// them: ESC [, parameter bytes 0x30-0x3F, intermediate bytes 0x20-0x2F and
/// a final byte 0x40-0x7E; or ESC ], a string without a newline, and BEL or
/// ESC \.
fn escapeLen(rest: []const u8) ?usize {
    const cc = std.ascii.control_code;
    if (rest.len < 2 or rest[0] != cc.esc) return null;
    var i: usize = 2;
    switch (rest[1]) {
        '[' => {
            while (i < rest.len and rest[i] >= 0x30 and rest[i] <= 0x3f) i += 1;
            while (i < rest.len and rest[i] >= 0x20 and rest[i] <= 0x2f) i += 1;
            return if (i < rest.len and rest[i] >= 0x40 and rest[i] <= 0x7e) i + 1 else null;
        },
        ']' => while (i < rest.len) : (i += 1) switch (rest[i]) {
            cc.bel => return i + 1,
            cc.esc => return if (i + 1 < rest.len and rest[i + 1] == '\\') i + 2 else null,
            '\n' => return null,
            else => {},
        } else return null,
        else => return null,
    }
}

/// The status of a line that starts a dry-run entry: ^\s*\*\s+\[([ xFR-])\]
fn entryStatus(line: []const u8) ?u8 {
    var i: usize = 0;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    if (i >= line.len or line[i] != '*') return null;
    i += 1;
    const ws = i;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    if (i == ws or i + 3 > line.len or line[i] != '[' or std.mem.findScalar(u8, " xFR-", line[i + 1]) == null or line[i + 2] != ']') return null;
    return line[i + 1];
}

/// The module field of a whole entry:
/// ^\s*\*\s+\[[ xFR-]\]\s+.*\(module:\s*(.+)\)\s*$
fn moduleField(line: []const u8) ?[]const u8 {
    if (entryStatus(line) == null) return null;
    var i = (std.mem.findScalar(u8, line, ']') orelse return null) + 1;
    const ws = i;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    if (i == ws) return null;
    // .*\(module:\s*(.+)\)\s*$ : the last "(module:" whose tail closes.
    const trimmed = std.mem.trimEnd(u8, line, " \t");
    if (trimmed.len == 0 or trimmed[trimmed.len - 1] != ')') return null;
    const at = std.mem.findLast(u8, trimmed[i..], "(module:") orelse return null;
    const field = std.mem.trim(u8, trimmed[i + at + "(module:".len .. trimmed.len - 1], " \t");
    return if (field.len == 0) null else field;
}

const DryRunModule = struct { status: u8, rel: []const u8 };

/// The status and Name/version of each module line of eb --dry-run. Off a
/// terminal, EasyBuild's rich output wraps at the console width; the lines
/// after an entry are joined until it names its module, or until the next
/// entry, an EasyBuild log line or an empty line.
fn dryRunModules(a: Allocator, text: []const u8) []const DryRunModule {
    var modules: std.ArrayList(DryRunModule) = .empty;
    var entry: std.ArrayList(u8) = .empty;
    var open = false;
    var it = std.mem.splitScalar(u8, stripEscapes(a, text), '\n');
    while (true) {
        const raw = it.next();
        const line = std.mem.trimEnd(u8, raw orelse "", "\r");
        if (raw != null and open and line.len > 0 and !std.mem.startsWith(u8, line, "==") and entryStatus(line) == null and moduleField(entry.items) == null) {
            entry.appendSlice(a, line) catch oom();
            continue;
        }
        if (open) {
            if (moduleField(entry.items)) |field| {
                const status = entryStatus(entry.items).?;
                if (std.mem.find(u8, field, " | ")) |bar| {
                    const sub = std.mem.trim(u8, field[0..bar], " \t");
                    const short = std.mem.trim(u8, field[bar + 3 ..], " \t");
                    const rel = std.fs.path.join(a, &.{ sub, short }) catch oom();
                    modules.append(a, .{ .status = status, .rel = rel }) catch oom();
                } else modules.append(a, .{ .status = status, .rel = a.dupe(u8, field) catch oom() }) catch oom();
            }
        }
        if (raw == null) break;
        open = entryStatus(line) != null;
        entry.clearRetainingCapacity();
        if (open) entry.appendSlice(a, line) catch oom();
    }
    return modules.items;
}

/// software_rels_from_dry_run: Name/version of each module the build
/// replaces or installs. [x] marks an installed module the build leaves
/// alone, such as an EESSI dependency that --robot lists.
fn relsFromDryRun(a: Allocator, text: []const u8) []const []const u8 {
    return relsOf(a, dryRunModules(a, text));
}

fn relsOf(a: Allocator, modules: []const DryRunModule) []const []const u8 {
    var rels: std.ArrayList([]const u8) = .empty;
    for (modules) |m| if (m.status != 'x') rels.append(a, m.rel) catch oom();
    return rels.items;
}

const building = "== building and installing";

/// modules_built_by_extended_dry_run: Name/version of each module that eb
/// --extended-dry-run builds, in order. EasyBuild prints "== building and
/// installing NAME/VERSION..." for each easyconfig it builds. A line wider
/// than the console is wrapped as in the dry run, so the lines after one
/// that starts with "==" are joined while they can still make such a line,
/// and until the "...".
fn builtByExtendedDryRun(a: Allocator, text: []const u8) []const []const u8 {
    var built: std.ArrayList([]const u8) = .empty;
    var entry: std.ArrayList(u8) = .empty;
    var open = false;
    var it = std.mem.splitScalar(u8, stripEscapes(a, text), '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, line, "==")) {
            entry.clearRetainingCapacity();
            entry.appendSlice(a, line) catch oom();
            open = true;
        } else if (open and std.mem.trim(u8, line, " \t").len > 0) {
            entry.appendSlice(a, line) catch oom();
        } else {
            open = false;
            continue;
        }
        const e = entry.items;
        const tail = std.mem.trimEnd(u8, e, " \t");
        if (std.mem.startsWith(u8, e, building) and std.mem.endsWith(u8, tail, "...")) {
            built.append(a, a.dupe(u8, std.mem.trim(u8, tail[building.len .. tail.len - 3], " \t")) catch oom()) catch oom();
            open = false;
        } else if (!std.mem.startsWith(u8, e, building) and !std.mem.startsWith(u8, building, e)) open = false;
    }
    return built.items;
}

/// The modules the build replaces, and those the dry run lists that it
/// leaves out.
const Learned = struct { rels: []const []const u8, left_out: []const []const u8 = &.{} };

/// The modules of found that the build installs, and the others. With
/// --robot, the dry run marks [ ] the dependencies of installed modules
/// too, such as the build dependencies of an installed toolchain, which the
/// build leaves alone. eb --extended-dry-run resolves the dependencies as
/// the build does and names each module it would build.
fn leaveOutUnbuilt(r: *R, modules: []const DryRunModule, found: []const []const u8) E!Learned {
    const a = r.a;
    var cmd: std.ArrayList([]const u8) = .empty;
    try cmd.appendSlice(a, &.{ r.spec.eb_executable, "--extended-dry-run" });
    try cmd.appendSlice(a, engine.ensureRebuild(a, engine.filterEbArgs(a, r.spec.eb_args)));
    // EasyBuild 5.4.2 creates the install lock of each easyconfig in .locks
    // under the live software tree and, in this mode, does not remove it.
    try cmd.appendSlice(a, &.{ "--stop=fetch", "--ignore-locks" });
    const scratch = try preflightScratch(r);
    defer fsx.deleteTree(a, fsx.cwd, scratch) catch {};
    log("module preflight: {s}", .{joinCmd(a, cmd.items)});
    const envp = try dryRunEnv(r, scratch);
    const exe = resolveExe(a, r.env, r.spec.eb_executable) orelse return r.refuse("[Errno 2] No such file or directory: '{s}'", .{r.spec.eb_executable});
    const res = common.proc.run(a, exe, cmd.items, envp, .{ .stdout_limit = 256 << 20, .stderr_limit = 64 << 20, .timeout_ms = null, .new_session = true }) catch |err|
        return r.refuse("{s}", .{main_mod.osError(a, err, r.spec.eb_executable)});
    const code = res.term.code();
    if (code != 0) {
        const tail = std.mem.trim(u8, if (res.stderr.len > 0) res.stderr else res.stdout, " \t\n\r");
        return r.refuse("eb --extended-dry-run exited {d}, so it is not known which modules marked [ ] the build installs. {s}", .{ code, tail });
    }
    const built = builtByExtendedDryRun(a, try a.print("{s}\n{s}", .{ res.stdout, res.stderr }));
    var unnamed: std.ArrayList([]const u8) = .empty;
    for (modules) |m| if ((m.status == 'R' or m.status == 'F') and !contains(built, m.rel)) try unnamed.append(a, m.rel);
    if (built.len == 0 or unnamed.items.len > 0)
        return r.refuse("eb --extended-dry-run did not name {s} among the modules it builds; refusing to build for an unknown live path", .{if (unnamed.items.len > 0) try std.mem.join(a, ", ", unnamed.items) else "any module"});
    var kept: std.ArrayList([]const u8) = .empty;
    var left_out: std.ArrayList([]const u8) = .empty;
    for (found) |rel| try (if (unbuilt(modules, built, rel)) &left_out else &kept).append(a, rel);
    if (left_out.items.len > 0)
        log("module preflight: eb would not build {d} module(s) that the dry run marks [ ]: {s}", .{ left_out.items.len, try std.mem.join(a, ", ", left_out.items) });
    return .{ .rels = kept.items, .left_out = left_out.items };
}

fn unbuilt(modules: []const DryRunModule, built: []const []const u8, rel: []const u8) bool {
    if (contains(built, rel)) return false;
    for (modules) |m| if (m.status == ' ' and std.mem.eql(u8, m.rel, rel)) return true;
    return false;
}

fn learnRels(r: *R) E!Learned {
    const a = r.a;
    var rels: std.ArrayList([]const u8) = .empty;
    var left_out: []const []const u8 = &.{};
    for (r.spec.module_rels) |rel| if (!contains(rels.items, rel)) try rels.append(a, rel);
    var cmd: std.ArrayList([]const u8) = .empty;
    try cmd.appendSlice(a, &.{ r.spec.eb_executable, "--dry-run" });
    try cmd.appendSlice(a, engine.ensureRebuild(a, engine.filterEbArgs(a, r.spec.eb_args)));
    const scratch = try preflightScratch(r);
    defer fsx.deleteTree(a, fsx.cwd, scratch) catch {};
    log("module preflight: {s}", .{joinCmd(a, cmd.items)});
    const envp = try dryRunEnv(r, scratch);
    var modules: []const DryRunModule = &.{};
    var code: u32 = 0;
    var tail: []const u8 = "";
    if (resolveExe(a, r.env, r.spec.eb_executable)) |exe| {
        if (common.proc.run(a, exe, cmd.items, envp, .{ .stdout_limit = 256 << 20, .stderr_limit = 64 << 20, .timeout_ms = null, .new_session = true })) |res| {
            code = res.term.code();
            const both = try a.print("{s}\n{s}", .{ res.stdout, res.stderr });
            modules = dryRunModules(a, both);
            tail = std.mem.trim(u8, if (res.stderr.len > 0) res.stderr else res.stdout, " \t\n\r");
        } else |err| return r.refuse("{s}", .{main_mod.osError(a, err, r.spec.eb_executable)});
    } else return r.refuse("[Errno 2] No such file or directory: '{s}'", .{r.spec.eb_executable});
    var found = relsOf(a, modules);
    if (code != 0 and std.mem.eql(u8, r.spec.backend, "bwrap") and found.len == 0 and rels.items.len == 0)
        return r.refuse("bwrap backend did not get a module list from eb --dry-run, so it will not mount on an unknown path (eb exited {d}). {s}", .{ code, tail });
    for (modules) |m| {
        if (m.status == ' ' and !contains(rels.items, m.rel)) {
            const learned = try leaveOutUnbuilt(r, modules, found);
            found = learned.rels;
            left_out = learned.left_out;
            break;
        }
    }
    for (found) |rel| if (!contains(rels.items, rel)) try rels.append(a, rel);
    if (rels.items.len == 0) return r.refuse("run needs --module Name/version or an eb --dry-run module line; refusing to build for an unknown live path", .{});
    return .{ .rels = rels.items, .left_out = left_out };
}

/// The live paths EasyBuild's bubblewrap mode would leave behind. It
/// creates the live installation directory of each module its dry run
/// lists, as a mount point for the generation, including the modules the
/// build leaves out. Those paths under --software, and their parents, that
/// do not exist yet, deepest first.
fn mountPoints(r: *R, left_out: []const []const u8) E![]const []const u8 {
    const a = r.a;
    var absent: std.ArrayList([]const u8) = .empty;
    if (!std.mem.eql(u8, r.spec.backend, "bwrap")) return absent.items;
    for (left_out) |rel| {
        var parts = std.mem.splitScalar(u8, rel, '/');
        const sane = while (parts.next()) |part| {
            if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) break false;
        } else true;
        if (!sane) continue;
        var end = rel.len;
        while (true) {
            const sub = rel[0..end];
            const joined = try std.fs.path.join(a, &.{ r.spec.software, sub });
            const ancestor = kind(joined);
            if (std.mem.eql(u8, ancestor, "symlink")) return r.refuse("mount point parent is a symlink: {s}", .{joined});
            if (!std.mem.eql(u8, ancestor, "missing") and !std.mem.eql(u8, ancestor, "dir")) return r.refuse("mount point parent is not a directory: {s}", .{joined});
            if (!std.mem.eql(u8, ancestor, "missing")) break;
            if (!contains(absent.items, sub)) try absent.append(a, sub);
            end = std.mem.findScalarLast(u8, sub, '/') orelse break;
        }
    }
    std.mem.sort([]const u8, absent.items, {}, deeperFirst);
    return absent.items;
}

fn deeperFirst(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.countScalar(u8, x, '/') > std.mem.countScalar(u8, y, '/');
}

/// Remove the mount points of mountPoints that are still empty directories.
fn removeMountPoints(r: *R) void {
    const points = r.get("mount_points") orelse return;
    if (points != .list) return;
    for (points.list) |p| if (p == .str) {
        const path = std.fs.path.join(r.a, &.{ r.spec.software, p.str }) catch continue;
        if (livecheck.emptyRealDir(r.a, path)) sys.unlinkat(fsx.cwd, path, linux.AT.REMOVEDIR) catch {};
    };
}

fn contains(list: []const []const u8, x: []const u8) bool {
    for (list) |y| if (std.mem.eql(u8, x, y)) return true;
    return false;
}

/// Where `path` sits relative to the recorded `prefix`.
/// The walk opens `prefix`, following a component above it, then opens each
/// component below it with `openat` and `O_NOFOLLOW|O_DIRECTORY`.
const StagePlace = enum { inside, absent, refuse, limit };

/// `err` is EMFILE or ENFILE. Read `last_errno` before another call.
fn fileLimit(err: sys.Error) bool {
    return err == error.Unexpected and (sys.last_errno == .MFILE or sys.last_errno == .NFILE);
}

/// A descriptor limit, named from the errno just recorded. Null for any
/// other failure, which the caller judges as a path.
fn limitJudgment(a: Allocator, err: sys.Error, here: []const u8) ?StageJudgment {
    if (err != error.Unexpected) return null;
    const errno = sys.last_errno;
    if (errno != .MFILE and errno != .NFILE) return null;
    return .{ .place = .limit, .at = here, .why = main_mod.errnoPath(a, errno, here) };
}

const StageJudgment = struct {
    place: StagePlace,
    /// The component the walk stopped on.
    at: []const u8 = "",
    /// Set when `place` is `refuse`: what the walk found there.
    why: []const u8 = "",
};

fn stageWhy(a: Allocator, here: []const u8, kind_text: []const u8) []const u8 {
    return a.print("{s} {s}", .{ here, kind_text }) catch kind_text;
}

fn judgeOpenError(a: Allocator, parent_fd: sys.fd_t, comp: []const u8, here: []const u8, err: sys.Error) StageJudgment {
    if (err == error.NotFound) return .{ .place = .absent, .at = here };
    if (limitJudgment(a, err, here)) |limited| return limited;
    if (err == error.NotDir) {
        const st = fsx.statAt(parent_fd, comp, false) catch |sterr| {
            if (limitJudgment(a, sterr, here)) |limited| return limited;
            return .{ .place = .refuse, .at = here, .why = main_mod.osError(a, sterr, here) };
        };
        if (st.isLink()) return .{ .place = .refuse, .at = here, .why = stageWhy(a, here, "is a symlink") };
        if (st.isReg()) return .{ .place = .refuse, .at = here, .why = stageWhy(a, here, "is a file") };
        return .{ .place = .refuse, .at = here, .why = stageWhy(a, here, "is a special file") };
    }
    return .{ .place = .refuse, .at = here, .why = main_mod.osError(a, err, here) };
}

/// Judge `path` against the recorded `prefix`. Components above `prefix`
/// are followed. Each component at or below `prefix` is opened with
/// `O_NOFOLLOW` and `O_DIRECTORY`. `inside` means every component exists
/// and is a real directory. `absent` means the walk hit `ENOENT` and every
/// existing component was a real directory. `refuse` is a symlink, a
/// non-directory, or any other error at or below the prefix.
fn judgeStaged(a: Allocator, prefix_in: []const u8, path_in: []const u8) StageJudgment {
    const prefix_abs = admin.abspath(a, prefix_in);
    const path_abs = admin.abspath(a, path_in);
    const prefix = if (prefix_abs.len != 0 and std.mem.trimEnd(u8, prefix_abs, "/").len == 0) "/" else std.mem.trimEnd(u8, prefix_abs, "/");
    const path = if (path_abs.len != 0 and std.mem.trimEnd(u8, path_abs, "/").len == 0) "/" else std.mem.trimEnd(u8, path_abs, "/");
    if (prefix.len == 0 or path.len == 0 or !(std.mem.eql(u8, path, prefix) or (path.len > prefix.len and std.mem.startsWith(u8, path, prefix) and (prefix.len == 1 or path[prefix.len] == '/'))))
        return .{ .place = .refuse, .at = path, .why = stageWhy(a, path, "is outside the recorded prefix") };
    return finishStaged(a, path, openProtected(path, prefix));
}

fn finishStaged(a: Allocator, path: []const u8, opened: OpenStop) StageJudgment {
    switch (opened) {
        .fd => |fd| {
            sys.close(fd);
            return .{ .place = .inside, .at = path };
        },
        .root => |err| {
            if (limitJudgment(a, err, "/")) |limited| return limited;
            return .{ .place = .refuse, .at = "/", .why = main_mod.osError(a, err, "/") };
        },
        .outside => return .{ .place = .refuse, .at = path, .why = stageWhy(a, path, "is outside the recorded prefix") },
        .blocked => |b| {
            const judged = judgeOpenError(a, b.parent, b.comp, b.here, b.err);
            sys.close(b.parent);
            return judged;
        },
    }
}

/// Whether `path` is a forwarder: a symbolic link that leads to a directory
/// whose own path ends in `/REL`, the path of the link under its software
/// tree. `forward` makes such links; a link to any other place is not one.
fn hiddenSibling(live: []const u8, target: []const u8) bool {
    const dir = std.fs.path.dirname(live) orelse return false;
    const tdir = std.fs.path.dirname(target) orelse return false;
    if (!std.mem.eql(u8, dir, tdir)) return false;
    const lbase = std.fs.path.basename(live);
    const tbase = std.fs.path.basename(target);
    if (tbase.len <= lbase.len + 1 or tbase[0] != '.') return false;
    if (tbase[1 + lbase.len] != '.') return false;
    if (!std.mem.eql(u8, tbase[1 .. 1 + lbase.len], lbase)) return false;
    return tbase.len > lbase.len + 2;
}

pub fn isForwarder(a: Allocator, path: []const u8, rel: []const u8) bool {
    if (rel.len == 0 or !isKind(path, "symlink")) return false;
    const parent = std.fs.path.dirname(path) orelse return false;
    const name = std.fs.path.basename(path);
    const dir = fsx.openDir(fsx.cwd, parent, false) catch return false;
    defer sys.close(dir);
    var buf: [sys.path_max]u8 = undefined;
    var zb: [sys.path_max:0]u8 = undefined;
    const z = sys.z(&zb, name) catch return false;
    const n = sys.call(linux.readlinkat, .{ dir, z.ptr, &buf, buf.len }) catch return false;
    if (n == 0 or n >= buf.len) return false;
    const target = buf[0..n];
    // A `..` component is not a forwarder link. `forward` writes an absolute
    // path, and a relative escape is not one of those links.
    if (std.mem.indexOf(u8, target, "..") != null) return false;
    const joined = if (target.len > 0 and target[0] == '/') target else std.fs.path.join(a, &.{ parent, target }) catch return false;
    const resolved = admin.abspath(a, joined);
    const tail = std.fmt.allocPrint(a, "/{s}", .{std.mem.trim(u8, rel, "/")}) catch return false;
    // A forwarder ends in NAME/VERSION. A hidden generation sibling
    // (`.VERSION.RUN`) is the link a takeover leaves, and is one too.
    if (!std.mem.endsWith(u8, resolved, tail) and !hiddenSibling(path, resolved)) return false;
    const st = fsx.statAt(dir, name, true) catch return false;
    return st.isDir();
}

/// `--end-condition` is recorded for the forwarders among the modules of a
/// run; a run with none refuses it.
fn requireForwarderFor(r: *R, rels: []const []const u8) E!void {
    if (r.spec.end_condition.len == 0) return;
    const a = r.a;
    for (rels) |rel| {
        const path = admin.abspath(a, try std.fs.path.join(a, &.{ r.spec.software, rel }));
        if (isForwarder(a, path, rel)) return;
    }
    return r.refuse("--end-condition is for a take over of a forwarder, and none of the modules of this run ({s}) is a link made by forward at its install path", .{try std.mem.join(a, ", ", rels)});
}

fn guardLiveInstall(r: *R, rel: []const u8) E!void {
    const a = r.a;
    const path = admin.abspath(a, try std.fs.path.join(a, &.{ r.spec.software, rel }));
    if (std.mem.eql(u8, path, admin.abspath(a, r.spec.software)) or !admin.isWithin(a, path, r.spec.software))
        return r.refuse("module path escapes the software root: {s}", .{rel});
    if (isForwarder(a, path, rel)) {
        if (std.mem.eql(u8, r.spec.backend, "bwrap") or std.mem.eql(u8, r.spec.backend, "auto"))
            return r.refuse("{s} is a forwarder link; the bwrap backend cannot mount over a link, so take it over with --backend installpath or --backend userns", .{path});
        return;
    }
    const judged = judgeStaged(a, r.spec.software, path);
    switch (judged.place) {
        .inside => return,
        .limit => return r.refuse("{s}", .{judged.why}),
        .absent => return r.refuse("{s} is missing, not an existing rebuild directory", .{path}),
        .refuse => {
            if (std.mem.endsWith(u8, judged.why, "is a symlink") and std.mem.eql(u8, judged.at, path))
                return r.refuse("{s} is a symlink. Name/version must stay a real directory: bubblewrap 0.12 and later refuse to mount on a symlink, and bubblewrap 0.6.3 follows one. This tool depends on neither.", .{path});
            if (std.mem.endsWith(u8, judged.why, "is a symlink"))
                return r.refuse("{s}: {s} is a symlink. Name/version must stay a real directory", .{ rel, judged.at });
            if (std.mem.endsWith(u8, judged.why, "is a file"))
                return r.refuse("{s} is a file, not an existing rebuild directory", .{path});
            if (std.mem.endsWith(u8, judged.why, "is a special file"))
                return r.refuse("{s} is a special file, not an existing rebuild directory", .{path});
            return r.refuse("{s}", .{judged.why});
        },
    }
}

/// What a path of the kind `k`, not a directory, is, as a refusal says it.
fn notADirectory(k: []const u8) []const u8 {
    if (std.mem.eql(u8, k, "missing")) return "missing";
    if (std.mem.eql(u8, k, "file")) return "a file";
    if (std.mem.eql(u8, k, "symlink")) return "a symlink";
    return "a special file";
}

// ---- build ------------------------------------------------------------

fn removeGenerationModules(r: *R, generation_root: []const u8) E!void {
    switch (openGenerationDir(r.a, generation_root)) {
        .absent => return,
        .fd => |fd| sys.close(fd),
        .stop => |j| return r.refuse("generation entry escapes this run: {s}: {s}", .{ j.at, j.why }),
    }
    const modules = try std.fs.path.join(r.a, &.{ admin.abspath(r.a, generation_root), "modules" });
    switch (pathwalk.classify(modules)) {
        .kind => |k| {
            if (k == .symlink) return r.refuse("refusing to clear a symlinked module stage: {s}", .{modules});
            if (k != .dir) return;
        },
        .failed => |f| return r.refuse("{s} cannot be classified: {s}", .{ f.here, main_mod.osError(r.a, f.err, f.here) }),
    }
    // remove_generation_tree: owned directories on one filesystem, each
    // opened 0700 when a sealed build left it without write or search.
    admin.removeTree(r.ctx, modules, admin.abspath(r.a, generation_root));
}

/// Drop each recorded install directory before eb rebuilds it. `removeTree`
/// unlinks children and does not follow a link, so an interior symlink
/// cannot be written through. The software and modules roots stay. A real
/// directory is removed at every path length. A stat that cannot classify
/// the directory is refused, and is never treated as absent.
fn clearRebuiltStages(r: *R) E!void {
    const gen = r.str("generation_root");
    if (gen.len == 0) return;
    const roots = stageRootPaths(r, gen);
    var list: std.ArrayList([]const u8) = .empty;
    rememberKnownStages(r, roots.software, &list);
    try rememberModuleFiles(r, gen, roots.software, roots.modules, &list);
    const boundary = admin.abspath(r.a, gen);
    const software = admin.abspath(r.a, roots.software);
    const modules = admin.abspath(r.a, roots.modules);
    for (list.items) |path| {
        const abs = admin.abspath(r.a, path);
        if (std.mem.eql(u8, abs, boundary) or std.mem.eql(u8, abs, software) or std.mem.eql(u8, abs, modules)) continue;
        if (!admin.isWithin(r.a, abs, boundary)) continue;
        const entry_kind = switch (pathwalk.classify(abs)) {
            .kind => |k| k,
            .failed => |f| return r.refuse("{s} cannot be classified: {s}", .{ f.here, main_mod.osError(r.a, f.err, f.here) }),
        };
        if (entry_kind == .dir) admin.removeTree(r.ctx, abs, boundary);
        if (entry_kind == .dir or entry_kind == .missing) {
            if (std.fs.path.dirname(abs)) |parent_path| {
                const name = std.fs.path.basename(abs);
                if (name.len > 0 and admin.isWithin(r.a, parent_path, boundary)) {
                    switch (pathwalk.openProtected(parent_path, boundary)) {
                        .fd => |pfd| {
                            defer sys.close(pfd);
                            const seal_name = try std.fmt.allocPrint(r.a, ".{s}.ebsr-seal", .{name});
                            if (sys.unlinkat(pfd, seal_name, 0)) |_| {
                                sys.fsync(pfd) catch {};
                            } else |err| switch (err) {
                                error.NotFound => {},
                                else => return r.osFail("{s}", .{main_mod.osError(r.a, err, try std.fmt.allocPrint(r.a, "{s}/{s}", .{ parent_path, seal_name }))}),
                            }
                        },
                        .root => |err| switch (err) {
                            error.NotFound, error.NotDir => {},
                            else => return r.osFail("{s}", .{main_mod.osError(r.a, err, parent_path)}),
                        },
                        .outside => {},
                        .blocked => |b| {
                            sys.close(b.parent);
                            switch (b.err) {
                                error.NotFound, error.NotDir => {},
                                else => return r.osFail("{s}", .{main_mod.osError(r.a, b.err, b.here)}),
                            }
                        },
                    }
                }
            }
        }
    }
}

fn build(r: *R) E!u8 {
    const a = r.a;
    const gen = r.str("generation_root");
    switch (openGenerationDir(a, gen)) {
        .absent => {},
        .fd => |fd| sys.close(fd),
        .stop => |j| return r.refuse("generation entry escapes this run: {s}: {s}", .{ j.at, j.why }),
    }
    atomic.makedirs(resolveRecordedPrefix(r, gen)) catch |err| return r.refuse("{s}", .{main_mod.osError(a, err, gen)});
    switch (openGenerationDir(a, gen)) {
        .fd => |fd| sys.close(fd),
        .absent => return r.refuse("generation directory was not created: {s}", .{gen}),
        .stop => |j| return r.refuse("generation entry escapes this run: {s}: {s}", .{ j.at, j.why }),
    }
    r.set("state", Py.s("building"));
    if (r.get("generation_removed_at")) |v| if (v != .null) r.set("generation_removed_at", .null);
    try r.save("journal.building");
    try removeGenerationModules(r, gen);
    try clearRebuiltStages(r);
    try hit(r, r.faults(), "build.start");
    const filtered = engine.ensureRebuild(a, engine.filterEbArgsOpts(a, r.spec.eb_args, r.spec.build_dir != null));
    var cmd: std.ArrayList([]const u8) = .empty;
    var envp: common.proc.Envp = undefined;
    const software = try std.fs.path.join(a, &.{ gen, "software" });
    const modules = try std.fs.path.join(a, &.{ gen, "modules" });
    if (std.mem.eql(u8, r.spec.backend, "bwrap")) {
        try cmd.appendSlice(a, &.{ r.spec.eb_executable, "--experimental", "--bwrap", try a.print("--bwrap-installpath={s}", .{gen}), "--bwrap-options=--die-with-parent" });
        if (r.spec.build_dir) |bd| try cmd.append(a, try a.print("--buildpath={s}", .{bd}));
        try cmd.appendSlice(a, filtered);
        envp = try childEnv(r, r.env, software, modules, r.spec.modules);
    } else {
        atomic.makedirs(resolveRecordedPrefix(r, software)) catch |err| return r.refuse("{s}", .{main_mod.osError(a, err, software)});
        atomic.makedirs(resolveRecordedPrefix(r, modules)) catch |err| return r.refuse("{s}", .{main_mod.osError(a, err, modules)});
        var inner: std.ArrayList([]const u8) = .empty;
        try inner.appendSlice(a, &.{ r.spec.eb_executable, try a.print("--installpath-software={s}", .{software}), try a.print("--installpath-modules={s}", .{modules}) });
        if (r.spec.build_dir) |bd| try inner.append(a, try a.print("--buildpath={s}", .{bd}));
        try inner.appendSlice(a, filtered);
        envp = try childEnv(r, r.env, software, modules, r.spec.modules);
        if (std.mem.eql(u8, r.spec.backend, "userns")) {
            const probes = r.get("probes") orelse Py{ .dict = &.{} };
            const unshare = blk: {
                if (pyfmt.get(probes, "userns_sandbox")) |u| if (pyfmt.get(u, "path")) |p| if (p == .str and p.str.len > 0) break :blk p.str;
                break :blk resolveExe(a, r.env, "unshare") orelse "unshare";
            };
            try cmd.appendSlice(a, &.{ unshare, "--user", "--map-root-user", "--mount", "--fork", "--kill-child", selfExe(a), probe.sandbox_command, "--read-only", r.spec.software, "--read-only", r.spec.modules, "--" });
            try cmd.appendSlice(a, inner.items);
        } else try cmd.appendSlice(a, inner.items);
    }
    r.set("eb_command", pyList(a, cmd.items));
    log("running {s}", .{joinCmd(a, cmd.items)});
    const exe = resolveExe(a, r.env, cmd.items[0]) orelse return r.refuse("[Errno 2] No such file or directory: '{s}'", .{cmd.items[0]});
    const bwrap_backend = std.mem.eql(u8, r.spec.backend, "bwrap");
    defer if (bwrap_backend) removeMountPoints(r);
    const rc = builders.runCommand(a, exe, cmd.items, envp, r.faults(), "build.invoke") catch |err| switch (err) {
        error.Refused => return r.refuse("external commands require /proc to confirm their process group stopped", .{}),
        error.CannotStart => return r.refuse("could not start {s}", .{cmd.items[0]}),
        error.ExecFailed => if (builders.injected_at) |st|
            return r.refuse("[Errno 5] injected failure at {s}", .{st})
        else
            return r.refuse("[Errno {d}] {s}: '{s}'", .{ @backingInt(builders.exec_errno), builders.strerror(builders.exec_errno), cmd.items[0] }),
    };
    try hit(r, r.faults(), "build.finish");
    r.set("eb_returncode", .{ .int = rc });
    return rc;
}

const selfExe = probe.selfExe;

fn countKey(entries: []const Py.Entry, key: []const u8) usize {
    var count: usize = 0;
    for (entries) |entry| if (std.mem.eql(u8, entry.key, key)) {
        count += 1;
    };
    return count;
}

fn enforceManifest(r: *R) E!void {
    if (r.spec.skip_live_check) return;
    const a = r.a;
    var changed: std.ArrayList([]const u8) = .empty;
    const rels = r.get("module_rels") orelse
        return r.intervene("journal manifests do not match its module relations", .{});
    const manifests = r.get("manifests") orelse
        return r.intervene("journal manifests do not match its module relations", .{});
    if (rels != .list or manifests != .dict or rels.list.len != manifests.dict.len)
        return r.intervene("journal manifests do not match its module relations", .{});
    for (rels.list) |rel| {
        if (rel != .str or countKey(manifests.dict, rel.str) != 1)
            return r.intervene("journal manifests do not match its module relations", .{});
        const path = try std.fs.path.join(a, &.{ r.spec.software, rel.str });
        if (std.mem.eql(u8, admin.abspath(a, path), admin.abspath(a, r.spec.software)) or
            !admin.isWithin(a, path, r.spec.software))
            return r.intervene("journal module relation escapes the software root", .{});
    }
    for (manifests.dict) |e| {
        var rel_count: usize = 0;
        for (rels.list) |rel| if (rel == .str and std.mem.eql(u8, rel.str, e.key)) {
            rel_count += 1;
        };
        if (rel_count != 1)
            return r.intervene("journal manifests do not match its module relations", .{});
        if (!livecheck.validSnapshot(e.value))
            return r.intervene("journal manifest for {s} is malformed", .{e.key});
        const path = try std.fs.path.join(a, &.{ r.spec.software, e.key });
        if (std.mem.eql(u8, r.spec.backend, "bwrap")) {
            const ex = pyfmt.get(e.value, "exists");
            if (ex != null and ex.? == .bool and !ex.?.bool and livecheck.emptyRealDir(a, path))
                sys.unlinkat(fsx.cwd, path, linux.AT.REMOVEDIR) catch {};
        }
        const after = livecheck.snapshot(a, path) catch return r.refuse("cannot snapshot {s}", .{path});
        if (!livecheck.same(a, e.value, after)) try changed.append(a, e.key);
    }
    if (changed.items.len > 0) return r.refuse("live software directory changed during the build; not published: {s}", .{std.mem.join(a, ", ", changed.items) catch ""});
}

// ---- plan ---------------------------------------------------------------

/// The software and modules paths `build` passes to eb, for every backend.
/// `bwrap_info.json` must not replace or narrow them.
fn stageRootPaths(r: *R, gen: []const u8) struct { software: []const u8, modules: []const u8 } {
    const a = r.a;
    return .{
        .software = std.fs.path.join(a, &.{ gen, "software" }) catch oom(),
        .modules = std.fs.path.join(a, &.{ gen, "modules" }) catch oom(),
    };
}

fn refuseStageRoot(r: *R, gen: []const u8, path: []const u8, label: []const u8) E!void {
    const judged = judgeStaged(r.a, gen, path);
    if (judged.place == .limit) return r.refuse("{s}", .{judged.why});
    if (judged.place != .refuse) return;
    return r.refuse("stage {s} path escapes this run: {s}: {s}", .{ label, path, judged.why });
}

fn rememberStage(a: Allocator, list: *std.ArrayList([]const u8), path: []const u8) void {
    if (path.len == 0) return;
    const abs = admin.abspath(a, path);
    if (abs.len == 0) return;
    for (list.items) |have| if (std.mem.eql(u8, have, abs)) return;
    list.append(a, abs) catch oom();
}

/// Software installs for every `module_rels` entry, every `modules_plan`
/// staged path, and every path recorded when eb returned.
fn rememberKnownStages(r: *R, stage_software: []const u8, list: *std.ArrayList([]const u8)) void {
    const a = r.a;
    if (stage_software.len != 0) {
        var from_journal = false;
        if (r.get("module_rels")) |v| if (v == .list) {
            from_journal = true;
            for (v.list) |x| if (x == .str and x.str.len != 0) {
                const path = std.fs.path.join(a, &.{ stage_software, x.str }) catch oom();
                rememberStage(a, list, path);
            };
        };
        if (!from_journal) for (r.spec.module_rels) |rel| {
            if (rel.len == 0) continue;
            const path = std.fs.path.join(a, &.{ stage_software, rel }) catch oom();
            rememberStage(a, list, path);
        };
    }
    for (r.list("modules_plan")) |m| rememberStage(a, list, s(pyfmt.get(m, "staged")));
    if (r.get("staged_paths")) |v| if (v == .list) for (v.list) |x| if (x == .str) rememberStage(a, list, x.str);
}

/// Staged installs named by module files under a real modules directory.
/// An absent modules root adds nothing. Every readable file is recorded.
/// The first file that cannot be read, or is not UTF-8, is reported after
/// those paths are kept.
fn rememberModuleFiles(r: *R, gen: []const u8, stage_software: []const u8, modules: []const u8, list: *std.ArrayList([]const u8)) E!void {
    if (gen.len == 0 or modules.len == 0 or stage_software.len == 0) return;
    const judged = judgeStaged(r.a, gen, modules);
    if (judged.place == .limit) return r.refuse("{s}", .{judged.why});
    if (judged.place == .absent) return;
    if (judged.place == .refuse) return r.refuse("stage modules path escapes this run: {s}: {s}", .{ modules, judged.why });
    var why: []const u8 = "";
    const tree = discover.walkModuleTree(r.a, modules, &why) catch |err| switch (err) {
        error.Refused => return r.refuse("{s}", .{why}),
        else => |e| return e,
    };
    if (tree.files.len == 0) return;
    const read = discover.readModuleTexts(r.a, tree.files) catch |err| return err;
    var parse_why: []const u8 = "";
    for (read.files) |path| {
        const text = read.texts.get(path) orelse continue;
        const found = discover.stagedInstallPath(r.a, text, stage_software, r.spec.software, &why) catch |err| switch (err) {
            error.Refused => {
                if (parse_why.len == 0) parse_why = why;
                continue;
            },
            else => |e| return e,
        };
        rememberStage(r.a, list, found.staged);
    }
    if (read.why.len != 0) return r.refuse("{s}", .{read.why});
    if (parse_why.len != 0) return r.refuse("{s}", .{parse_why});
}

/// Write the staged-path list into the journal. Called as soon as eb
/// returns, including from `failRun`, so a later resume can judge the
/// paths after the module files are gone. A scan failure is kept on the
/// journal after every path that could be named.
fn recordStagedPaths(r: *R) E!void {
    const gen = r.str("generation_root");
    if (gen.len == 0) return;
    const roots = stageRootPaths(r, gen);
    var list: std.ArrayList([]const u8) = .empty;
    rememberKnownStages(r, roots.software, &list);
    rememberModuleFiles(r, gen, roots.software, roots.modules, &list) catch |err| {
        const why = if (r.why.len != 0) r.why else "stage scan failed";
        r.set("stage_scan_error", Py.s(why));
        // Paths named before the unreadable file stay recorded, so resume
        // can judge them after the module files are gone.
        r.set("staged_paths", pyList(r.a, list.items));
        return err;
    };
    r.set("staged_paths", pyList(r.a, list.items));
}

/// An open or a directory read that ran out of descriptors is the errno
/// text. Any other failure of that call is the same kind of operating-system
/// error. Neither is a stage escape.
fn resourceOrOs(r: *R, err: sys.Error, path: []const u8) E {
    if (fileLimit(err)) {
        const errno = sys.last_errno;
        return r.refuse("{s}", .{main_mod.errnoPath(r.a, errno, path)});
    }
    return r.refuse("{s}", .{main_mod.osError(r.a, err, path)});
}

fn dotName(name: []const u8) bool {
    return name.len > 0 and name[0] == '.';
}

/// Components under `software` the walk will list. A deeper chain is refused.
const software_walk_depth: usize = 32;

/// EasyBuild hierarchy roots. The version directory is the third component
/// under one of these, and the second component under any other name.
fn hierarchyRoot(name: []const u8) bool {
    return std.mem.eql(u8, name, "Core") or std.mem.eql(u8, name, "Compiler") or std.mem.eql(u8, name, "MPI");
}

/// `non_dot` is the non-dot components under `software`, including this
/// directory. A name/version install closes the second component. Core,
/// Compiler, and MPI close the third.
fn atVersionDepth(non_dot: []const []const u8) bool {
    if (non_dot.len < 2) return false;
    if (hierarchyRoot(non_dot[0])) return non_dot.len >= 3;
    return true;
}

const SoftwareChild = struct {
    name: []const u8,
    st: fsx.Stat,
};

/// Classify `st` from the parent descriptor. A directory is left to the
/// caller. A dot-named regular file is left. Any other symlink, fifo,
/// socket, or regular file is refused.
fn refuseClassified(r: *R, path: []const u8, name: []const u8, st: fsx.Stat) E!void {
    if (st.isLink())
        return r.refuse("staged installation escapes this run: {s}: {s}", .{ path, stageWhy(r.a, path, "is a symlink") });
    if (st.isReg()) {
        if (dotName(name)) return;
        return r.refuse("staged installation escapes this run: {s}: {s}", .{ path, stageWhy(r.a, path, "is a file") });
    }
    if (st.isDir()) return;
    return r.refuse("staged installation escapes this run: {s}: {s}", .{ path, stageWhy(r.a, path, "is a special file") });
}

fn refuseStat(r: *R, path: []const u8, err: sys.Error) E {
    if (limitJudgment(r.a, err, path)) |limited| return r.refuse("{s}", .{limited.why});
    return r.refuse("staged installation escapes this run: {s}: {s}", .{ path, main_mod.osError(r.a, err, path) });
}

/// EasyBuild's install lock: a directory or a regular file directly under
/// `software/.locks` whose name ends with `.lock`. A symlink, a fifo, or a
/// socket with that name is not a lock. `st` comes from the parent descriptor.
fn easybuildLock(in_software_locks: bool, child: []const u8, st: fsx.Stat) bool {
    if (!in_software_locks) return false;
    if (!std.mem.endsWith(u8, child, ".lock")) return false;
    return st.isDir() or st.isReg();
}

/// Children of `fd`, classified with `statAt` on that descriptor. A failed
/// stat refuses: the component cannot be classified.
fn readSoftwareChildren(r: *R, fd: sys.fd_t, dir: []const u8) E![]const SoftwareChild {
    var dir_buf: [64 * 1024]u8 align(8) = undefined;
    var it = fsx.DirIter.initBorrowed(fd, &dir_buf);
    defer it.deinit(r.a);
    var kids: std.ArrayList(SoftwareChild) = .empty;
    while (it.next() catch |err| return resourceOrOs(r, err, dir)) |e| {
        if (e.name.len == 0) continue;
        const name = r.a.dupe(u8, e.name) catch return error.OutOfMemory;
        const here = try std.fs.path.join(r.a, &.{ dir, name });
        const st = fsx.statAtFlags(fd, name, linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT | linux.AT.STATX_DONT_SYNC, fsx.type_statx_mask) catch |err| return refuseStat(r, here, err);
        kids.append(r.a, .{ .name = name, .st = st }) catch return error.OutOfMemory;
    }
    return kids.items;
}

fn openSoftwareRel(r: *R, software_fd: sys.fd_t, rel: []const u8, path: []const u8) E!sys.fd_t {
    return prefix_mod.openDirComponents(software_fd, rel) catch |err| switch (err) {
        error.Outside => return r.refuse("staged installation escapes this run: {s}: {s}", .{ path, stageWhy(r.a, path, "is outside the recorded prefix") }),
        else => |e| return refuseStat(r, path, e),
    };
}

/// One walk on directory descriptors. `software_fd` stays open. Each listed
/// directory is opened from it with `openDirComponents`, which opens the next
/// component before it closes the current one. A known rel does the same from
/// `software_fd`. Three descriptors are open across that call. A dot-named
/// directory is opened at any depth. A non-dot directory at version depth
/// stays closed: the node was judged from the parent descriptor. Core,
/// Compiler, and MPI stay open through the name directory, so a symlink at
/// `Core/GCC/13` or `Compiler/GCCcore/system` is refused. A link inside the
/// closed install is left.
fn guardInstallComponents(r: *R, software: []const u8) E!void {
    const abs = admin.abspath(r.a, software);
    const protected = std.fs.path.dirname(abs) orelse abs;
    const fd = switch (openProtected(abs, protected)) {
        .fd => |opened| opened,
        .root => |err| return refuseStat(r, abs, err),
        .outside => return r.refuse("staged installation escapes this run: {s}: {s}", .{ abs, stageWhy(r.a, abs, "is outside the recorded prefix") }),
        .blocked => |b| {
            const judged = judgeOpenError(r.a, b.parent, b.comp, b.here, b.err);
            sys.close(b.parent);
            if (judged.place == .limit) return r.refuse("{s}", .{judged.why});
            if (judged.place == .absent) return;
            return r.refuse("staged installation escapes this run: {s}: {s}", .{ abs, judged.why });
        },
    };
    defer sys.close(fd);
    try guardSoftwareTree(r, fd, abs, "", &.{}, 0, true, false);
    try guardKnownRels(r, fd, abs);
}

fn guardSoftwareTree(
    r: *R,
    software_fd: sys.fd_t,
    dir_path: []const u8,
    rel: []const u8,
    non_dot: []const []const u8,
    depth: usize,
    is_software: bool,
    in_software_locks: bool,
) E!void {
    if (depth > software_walk_depth)
        return r.refuse("staged installation escapes this run: {s}: the path has more than {d} components under software", .{ dir_path, software_walk_depth });
    const owned = rel.len != 0;
    const fd = if (!owned) software_fd else try openSoftwareRel(r, software_fd, rel, dir_path);
    const kids = readSoftwareChildren(r, fd, dir_path) catch |err| {
        if (owned) sys.close(fd);
        return err;
    };
    if (owned) sys.close(fd);
    for (kids) |kid| {
        const here = try std.fs.path.join(r.a, &.{ dir_path, kid.name });
        if (easybuildLock(in_software_locks, kid.name, kid.st)) continue;
        const child_rel = if (rel.len == 0) kid.name else try std.fs.path.join(r.a, &.{ rel, kid.name });
        if (kid.st.isLink() and isForwarder(r.a, here, child_rel)) continue;
        try refuseClassified(r, here, kid.name, kid.st);
        if (!kid.st.isDir()) continue;
        if (depth + 1 > software_walk_depth)
            return r.refuse("staged installation escapes this run: {s}: the path has more than {d} components under software", .{ here, software_walk_depth });
        if (dotName(kid.name)) {
            const next_locks = is_software and std.mem.eql(u8, kid.name, ".locks");
            try guardSoftwareTree(r, software_fd, here, child_rel, non_dot, depth + 1, false, next_locks);
            continue;
        }
        if (non_dot.len >= software_walk_depth)
            return r.refuse("staged installation escapes this run: {s}: the path has more than {d} components under software", .{ here, software_walk_depth });
        var next_names: [software_walk_depth][]const u8 = undefined;
        for (non_dot, 0..) |part, i| next_names[i] = part;
        next_names[non_dot.len] = kid.name;
        const next_non_dot = next_names[0 .. non_dot.len + 1];
        if (atVersionDepth(next_non_dot)) continue;
        try guardSoftwareTree(r, software_fd, here, child_rel, next_non_dot, depth + 1, false, false);
    }
}

/// Each component of a known module rel, classified from the parent
/// descriptor. The final component is left closed when it is a real directory.
/// A stat that cannot classify the component refuses. An absent component stops
/// the walk.
fn guardKnownRels(r: *R, software_fd: sys.fd_t, software: []const u8) E!void {
    if (r.get("module_rels")) |v| if (v == .list) {
        for (v.list) |x| if (x == .str and x.str.len != 0) try guardOneRel(r, software_fd, software, x.str);
        return;
    };
    for (r.spec.module_rels) |rel| if (rel.len != 0) try guardOneRel(r, software_fd, software, rel);
}

fn guardOneRel(r: *R, software_fd: sys.fd_t, software: []const u8, rel: []const u8) E!void {
    var fd = software_fd;
    var owned = false;
    defer if (owned) sys.close(fd);
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |part| parts.append(r.a, part) catch return error.OutOfMemory;
    var acc = software;
    for (parts.items, 0..) |part, i| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, ".."))
            return r.refuse("staged installation escapes this run: {s}: {s}", .{ rel, stageWhy(r.a, rel, "is outside the recorded prefix") });
        if (i >= software_walk_depth)
            return r.refuse("staged installation escapes this run: {s}: the path has more than {d} components under software", .{ rel, software_walk_depth });
        acc = try std.fs.path.join(r.a, &.{ acc, part });
        const st = fsx.statAt(fd, part, false) catch |err| switch (err) {
            error.NotFound => return,
            else => |e| return refuseStat(r, acc, e),
        };
        const last = i + 1 == parts.items.len;
        if (last and st.isLink() and isForwarder(r.a, acc, rel)) return;
        try refuseClassified(r, acc, part, st);
        if (last or !st.isDir()) return;
        const next = fsx.openDir(fd, part, false) catch |err| return refuseStat(r, acc, err);
        if (owned) sys.close(fd);
        fd = next;
        owned = true;
    }
}

const GenDir = union(enum) { absent, stop: StageJudgment, fd: sys.fd_t };

/// Open the generation. Components above it are followed. The generation
/// itself is opened with `O_NOFOLLOW`. An absent generation is allowed.
/// The caller closes the returned descriptor.
fn openGenerationDir(a: Allocator, gen_in: []const u8) GenDir {
    const gen_abs = admin.abspath(a, gen_in);
    const trimmed = std.mem.trimEnd(u8, gen_abs, "/");
    const gen = if (gen_abs.len != 0 and trimmed.len == 0) "/" else trimmed;
    if (gen.len == 0) return .{ .stop = .{ .place = .refuse, .at = gen, .why = stageWhy(a, gen, "is outside the recorded prefix") } };
    switch (openProtected(gen, gen)) {
        .fd => |fd| return .{ .fd = fd },
        .root => |err| {
            if (limitJudgment(a, err, "/")) |limited| return .{ .stop = limited };
            return .{ .stop = .{ .place = .refuse, .at = "/", .why = main_mod.osError(a, err, "/") } };
        },
        .outside => return .{ .stop = .{ .place = .refuse, .at = gen, .why = stageWhy(a, gen, "is outside the recorded prefix") } },
        .blocked => |b| {
            const judged = judgeOpenError(a, b.parent, b.comp, b.here, b.err);
            sys.close(b.parent);
            if (judged.place == .absent) return .absent;
            return .{ .stop = judged };
        },
    }
}

/// Every existing child of the generation, checked with `lstat` from the
/// generation descriptor. A symlink or a special file is refused. A
/// regular file is left, including `bwrap_info.json`. A directory is left
/// for the software and modules checks.
fn guardGenerationChildren(r: *R) E!void {
    const gen = admin.abspath(r.a, r.str("generation_root"));
    if (gen.len == 0) return;
    const fd = switch (openGenerationDir(r.a, gen)) {
        .absent => return,
        .stop => |j| {
            if (j.place == .limit) return r.refuse("{s}", .{j.why});
            return r.refuse("generation entry escapes this run: {s}: {s}", .{ j.at, j.why });
        },
        .fd => |opened| opened,
    };
    defer sys.close(fd);
    var dir_buf: [64 * 1024]u8 align(8) = undefined;
    var it = fsx.DirIter.initBorrowed(fd, &dir_buf);
    defer it.deinit(r.a);
    var bad_path: []const u8 = "";
    var bad_why: []const u8 = "";
    while (it.next() catch |err| return resourceOrOs(r, err, gen)) |e| {
        if (e.name.len == 0) continue;
        const here = try std.fs.path.join(r.a, &.{ gen, e.name });
        const st = fsx.statAtFlags(fd, e.name, linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT | linux.AT.STATX_DONT_SYNC, fsx.type_statx_mask) catch |err| return resourceOrOs(r, err, here);
        if (st.isLink() or (!st.isDir() and !st.isReg())) {
            if (bad_path.len != 0) continue;
            bad_path = here;
            bad_why = stageWhy(r.a, here, if (st.isLink()) "is a symlink" else "is a special file");
        }
    }
    if (bad_path.len == 0) return;
    return r.refuse("generation entry escapes this run: {s}: {s}", .{ bad_path, bad_why });
}

/// Judge the software root, the modules root, each child of the generation,
/// and every recorded stage path. One call, before a journal save, a log
/// line, or eb. A link inside any install is left. A component that cannot
/// be classified is refused.
/// Only an absent path, whose existing ancestors are real directories
/// inside the generation, may be rebuilt. A module file that cannot be
/// read is reported ahead of an install component.
fn guardRecordedStage(r: *R) E!void {
    const a = r.a;
    const gen = r.str("generation_root");
    if (gen.len == 0) return;
    const roots = stageRootPaths(r, gen);
    try refuseStageRoot(r, gen, roots.software, "software");
    try refuseStageRoot(r, gen, roots.modules, "modules");
    try guardGenerationChildren(r);
    var component_why: []const u8 = "";
    guardInstallComponents(r, roots.software) catch |err| switch (err) {
        error.Refused => component_why = r.why,
        else => |e| return e,
    };
    var list: std.ArrayList([]const u8) = .empty;
    rememberKnownStages(r, roots.software, &list);
    var file_why: []const u8 = "";
    var file_err = false;
    rememberModuleFiles(r, gen, roots.software, roots.modules, &list) catch |err| switch (err) {
        error.Refused => {
            file_err = true;
            file_why = r.why;
        },
        else => |e| return e,
    };
    var stage_why: []const u8 = "";
    var stage_err = false;
    for (list.items) |path| {
        if (stage_err) break;
        const judged = judgeStaged(a, gen, path);
        if (judged.place == .limit) {
            stage_err = true;
            stage_why = judged.why;
        } else if (judged.place == .refuse) {
            stage_err = true;
            stage_why = a.print("staged installation escapes this run: {s}: {s}", .{ path, judged.why }) catch judged.why;
        }
    }
    if (file_err) return r.refuse("{s}", .{file_why});
    if (component_why.len != 0) return r.refuse("{s}", .{component_why});
    if (stage_err) return r.refuse("{s}", .{stage_why});
}

fn stageRoots(r: *R, gen: []const u8) E!struct { software: []const u8, modules: []const u8, how: []const u8 } {
    const a = r.a;
    if (!std.mem.eql(u8, r.spec.backend, "bwrap")) {
        const software = try std.fs.path.join(a, &.{ gen, "software" });
        const modules = try std.fs.path.join(a, &.{ gen, "modules" });
        try refuseStageRoot(r, gen, software, "software");
        try refuseStageRoot(r, gen, modules, "modules");
        return .{ .software = software, .modules = modules, .how = "installpath" };
    }
    const info_path = try std.fs.path.join(a, &.{ gen, "bwrap_info.json" });
    if (!isKind(info_path, "file")) return r.refuse("bwrap backend finished without {s}; nothing was published", .{info_path});
    const raw = try readBytes(r, info_path, .refuse);
    const parsed = json.parse(a, raw) catch return r.refuse("cannot read {s}: not valid JSON", .{info_path});
    const info = json.toPy(a, parsed) catch return r.refuse("cannot read {s}: not valid JSON", .{info_path});
    if (info != .dict) return r.refuse("bwrap_info.json is not an object", .{});
    const command = pyfmt.get(info, "bwrap_cmd");
    if (command) |c| if (c == .list) for (c.list) |x| if (x == .str and std.mem.eql(u8, x.str, "--overlay"))
        return r.refuse("bwrap used overlayfs for this install; the stage directory is an upper layer, not a complete generation, so it was not published", .{});
    var software = s(pyfmt.get(info, "bwrap_installpath_software"));
    var modules = s(pyfmt.get(info, "bwrap_installpath_modules"));
    var how: []const u8 = "bwrap_info";
    if (software.len == 0 or modules.len == 0) {
        const probes = r.get("probes") orelse Py{ .dict = &.{} };
        const eb = pyfmt.get(probes, "easybuild") orelse Py{ .dict = &.{} };
        const v = pyfmt.get(eb, "framework_version");
        var legacy = false;
        if (v) |vv| if (vv == .list and vv.list.len == 3) {
            const x = vv.list;
            legacy = x[0] == .int and x[1] == .int and x[2] == .int and x[0].int == 5 and x[1].int == 3 and (x[2].int == 0 or x[2].int == 1);
        };
        if (!legacy) {
            var keys: std.ArrayList([]const u8) = .empty;
            for (info.dict) |e| try keys.append(a, e.key);
            std.mem.sort([]const u8, keys.items, {}, struct {
                fn lt(_: void, x: []const u8, y: []const u8) bool {
                    return json.pyTextLess(x, y);
                }
            }.lt);
            const shown = if (keys.items.len > 0) try std.mem.join(a, ", ", keys.items) else "none";
            return r.refuse("bwrap_info.json has no bwrap_installpath_software (keys: {s}). EasyBuild 5.3.0 and 5.3.1 omit it; this version was not identified as either, so the stage was kept and not published", .{shown});
        }
        const root = if (s(pyfmt.get(info, "bwrap_installpath")).len > 0) s(pyfmt.get(info, "bwrap_installpath")) else gen;
        software = try std.fs.path.join(a, &.{ root, "software" });
        modules = try std.fs.path.join(a, &.{ root, "modules" });
        how = "easybuild-5.3-layout";
    }
    for ([_][2][]const u8{ .{ "software", software }, .{ "modules", modules } }) |p| {
        try refuseStageRoot(r, gen, p[1], p[0]);
    }
    return .{ .software = software, .modules = modules, .how = how };
}

fn mapSeal(r: *R, err: dirseal.Error, why: []const u8) E {
    return switch (err) {
        error.Refused => r.refuse("{s}", .{why}),
        error.OutOfMemory => error.OutOfMemory,
    };
}

fn chmodAt(dir: sys.fd_t, name: []const u8, mode: u32) sys.Error!void {
    var zb: [sys.path_max:0]u8 = undefined;
    const z = try sys.z(&zb, name);
    while (true) {
        if (try sys.result(linux.fchmodat(dir, z.ptr, @intCast(mode)))) |_| return;
    }
}

fn chmod(p: []const u8, mode: u32) sys.Error!void {
    return chmodAt(linux.AT.FDCWD, p, mode);
}

/// Whether `path` is under the directory `top` and is not `top` itself. A
/// swap exchanges the live directory with a staged one and leaves the old
/// one beside it, so the software root is never the live directory of a
/// plan: every installed package is under it.
fn strictlyInside(a: Allocator, path: []const u8, top: []const u8) bool {
    if (std.mem.eql(u8, admin.abspath(a, path), admin.abspath(a, top))) return false;
    return admin.isWithin(a, path, top);
}

/// Whether `live` is the install path of one of the module relations
/// `rels` of a run: `software` joined to a relation, compared after both
/// are made absolute and normalized. An entry that is not text names
/// nothing, and an empty list matches nothing.
fn liveAmongRels(a: Allocator, live: []const u8, software: []const u8, rels: []const Py) bool {
    const want = admin.abspath(a, live);
    for (rels) |rel| {
        if (rel != .str or rel.str.len == 0) continue;
        const path = std.fs.path.join(a, &.{ software, rel.str }) catch oom();
        if (!strictlyInside(a, path, software)) continue;
        if (std.mem.eql(u8, admin.abspath(a, path), want)) return true;
    }
    return false;
}

/// The module relations `rels` as a refusal lists them, or `none recorded`.
fn relsText(a: Allocator, rels: []const Py) []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for (rels) |rel| if (rel == .str and rel.str.len != 0) names.append(a, rel.str) catch oom();
    if (names.items.len == 0) return "none recorded";
    return std.mem.join(a, ", ", names.items) catch oom();
}

fn plan(r: *R) E!void {
    const a = r.a;
    const gen = r.str("generation_root");
    const roots = try stageRoots(r, gen);
    r.set("stage_software", Py.s(admin.abspath(a, roots.software)));
    r.set("stage_modules", Py.s(admin.abspath(a, roots.modules)));
    r.set("stage_how", Py.s(roots.how));
    if (!isKind(roots.software, "dir")) return r.refuse("stage software tree is not a real directory: {s}", .{roots.software});
    var why: []const u8 = "";
    const tree = discover.walkModuleTree(a, roots.modules, &why) catch |err| return if (err == error.Refused) r.refuse("{s}", .{why}) else error.OutOfMemory;
    if (tree.files.len == 0) return r.refuse("no module files under {s}", .{roots.modules});
    const ordered = discover.orderModuleFiles(a, tree.files, roots.modules, &why) catch |err| return if (err == error.Refused) r.refuse("{s}", .{why}) else error.OutOfMemory;
    const Draft = struct { rel: []const u8, staged: []const u8, live: []const u8, retired: []const u8, text: []const u8, live_module: []const u8, path: []const u8, old_link: ?[]const u8, old: ?[]const u8 };
    var drafted: std.ArrayList(Draft) = .empty;
    const run_id = r.str("run_id");
    for (ordered.order) |path| {
        const rel = modulefile.relpath(a, path, roots.modules);
        const inst = discover.swapInstallFor(a, ordered.texts.get(path).?, roots.software, r.spec.software, &why) catch |err| return if (err == error.Refused) r.refuse("{s}", .{why}) else error.OutOfMemory;
        const staged_place = judgeStaged(a, gen, inst.staged);
        if (staged_place.place == .limit) return r.refuse("{s}", .{staged_place.why});
        if (staged_place.place == .refuse) return r.refuse("staged installation escapes this run: {s}: {s}", .{ inst.staged, staged_place.why });
        if (!generationComplete(a, inst.staged)) return r.refuse("{s} is not a complete staged installation", .{inst.staged});
        if (isKind(inst.staged, "symlink")) return r.refuse("staged installation {s} is a symlink", .{inst.staged});
        const forwarder = isForwarder(a, inst.live, modulefile.relpath(a, inst.live, r.spec.software));
        if (isKind(inst.live, "symlink") and !forwarder) return r.refuse("{s} is a symlink. Name/version must stay a real directory", .{inst.live});
        if (!forwarder and !isKind(inst.live, "dir")) return r.refuse("staged rebuild target must already be a real directory: {s}", .{inst.live});
        const retired = try std.fs.path.join(a, &.{ std.fs.path.dirname(inst.live) orelse "/", try a.print(".{s}.{s}", .{ std.fs.path.basename(inst.live), run_id }) });
        if (!admin.isWithin(a, inst.live, r.spec.software)) return r.refuse("live software escapes the software root: {s}", .{inst.live});
        if (!strictlyInside(a, inst.live, r.spec.software)) return r.refuse("live software is the software root itself, which is never a swap target: {s}", .{inst.live});
        // The root text of a staged module file selects the live directory.
        // A run replaces only the installations its journal records as
        // module_rels, so a module file that names any other directory
        // under the software root, such as another installed package, is
        // refused before a swap is planned.
        if (!liveAmongRels(a, inst.live, r.spec.software, r.list("module_rels"))) {
            const named = modulefile.relpath(a, admin.abspath(a, inst.live), admin.abspath(a, r.spec.software));
            return r.refuse("module file {s} names {s}, which is not one of the modules of this run ({s}); nothing is exchanged. If this build is meant to replace it, start a new run that names it with --module {s}", .{ rel, inst.live, relsText(a, r.list("module_rels")), named });
        }
        if (!admin.isWithin(a, retired, r.spec.software)) return r.refuse("retired path escapes the software root: {s}", .{retired});
        if (!isKind(retired, "missing")) return r.refuse("retired path already exists: {s}", .{retired});
        const live_module = try std.fs.path.join(a, &.{ r.spec.modules, rel });
        if (!admin.isWithin(a, live_module, r.spec.modules)) return r.refuse("module path escapes the module root: {s}", .{rel});
        if (isKind(live_module, "symlink")) return r.refuse("refusing to replace module symlink {s}. The module file that is the pointer must be a regular file", .{live_module});
        const module_parent = std.fs.path.dirname(live_module) orelse "/";
        const module_place = judgeStaged(a, r.spec.modules, module_parent);
        if (module_place.place == .limit) return r.refuse("{s}", .{module_place.why});
        if (module_place.place == .refuse) {
            if (std.mem.endsWith(u8, module_place.why, "is a symlink")) return r.refuse("{s} is a symlink", .{module_place.at});
            return r.refuse("{s}", .{module_place.why});
        }
        const lk = kind(live_module);
        if (!std.mem.eql(u8, lk, "missing") and !std.mem.eql(u8, lk, "file")) return r.refuse("{s} is not a regular file", .{live_module});
        // A live module whose root names the stable install path through a
        // link keeps that spelling: a site writes its roots through a link
        // that resolves per node, such as /sw/arch, and hands the run the
        // physical tree, which would pin the module to one node's view.
        const old: ?[]const u8 = if (std.mem.eql(u8, lk, "file")) try readBytes(r, live_module, .os_fail) else null;
        var text = inst.text;
        if (old) |o| if (modulefile.parseRoot(o)) |pr| if (aliasOf(a, pr.path, inst.live)) {
            text = modulefile.rewriteRoot(a, inst.text, pr.path, &why) catch |err| return if (err == error.Refused) r.refuse("{s}", .{why}) else error.OutOfMemory;
        };
        const old_link: ?[]const u8 = if (forwarder) readlinkText(a, inst.live) catch return r.refuse("cannot read symbolic link {s}", .{inst.live}) else null;
        try drafted.append(a, .{ .rel = rel, .staged = inst.staged, .live = inst.live, .retired = retired, .text = text, .live_module = live_module, .path = path, .old_link = old_link, .old = old });
    }
    const rdir = runDir(a, r.spec.state_root, run_id);
    var plan_items: std.ArrayList(Py) = .empty;
    for (drafted.items) |d| {
        const prepared = try std.fs.path.join(a, &.{ rdir, "prepared", d.rel });
        const metadata_source = if (isKind(d.live_module, "file")) d.live_module else d.path;
        try write(r, prepared, d.text, try a.print("prepare:{s}", .{d.rel}), metadata_source, r.faults());
        const stamp = Py{ .dict = &.{
            .{ .key = "run_id", .value = Py.s(run_id) },
            .{ .key = "staged", .value = Py.s(d.staged) },
            .{ .key = "live", .value = Py.s(d.live) },
            .{ .key = "module", .value = Py.s(d.rel) },
            .{ .key = "sha256", .value = Py.s(sha(a, d.text)) },
        } };
        const stamp_text = try a.print("{s}\n", .{try json.dumps(a, stamp, 2, true)});
        const stamp_path = try std.fs.path.join(a, &.{ d.staged, ".eb-staged-rebuild-complete" });
        const stamp_step = try a.print("stamp:{s}", .{d.rel});
        var seal_why: []const u8 = "";
        var held = dirseal.holdDirectory(a, d.staged, &seal_why) catch |err| return mapSeal(r, err, seal_why);
        // atomicWrite flushes the parent. A held directory is still in the
        // replaced mode, so the completion file is written without that
        // flush and the directory is flushed after the lists are restored.
        const res: E!void = if (held == null)
            write(r, stamp_path, stamp_text, stamp_step, null, r.faults())
        else
            dirseal.writeHeld(a, held.?.fd, stamp_path, stamp_text, stamp_step, r.faults(), &seal_why) catch |err| mapSeal(r, err, seal_why);
        if (held) |*h| dirseal.Hold.finish(h, d.staged, &seal_why) catch |err| return mapSeal(r, err, seal_why);
        try res;
        const existed = d.old != null;
        var old_hash: Py = .null;
        var previous_root: Py = .null;
        if (d.old) |old| {
            old_hash = Py.s(sha(a, old));
            if (!std.unicode.utf8ValidateSlice(old)) return r.refuse("{s} is not UTF-8 text", .{d.live_module});
            if (modulefile.parseRoot(old)) |pr| if (pr.path.len > 0) {
                previous_root = Py.s(pr.path);
                if (!std.mem.eql(u8, admin.abspath(a, pr.path), admin.abspath(a, d.live)) and !aliasOf(a, pr.path, d.live))
                    return r.refuse("live module {s} points at {s}, not its stable install path {s}", .{ d.live_module, pr.path, d.live });
            };
        }
        try plan_items.append(a, .{ .dict = try a.dupe(Py.Entry, &.{
            .{ .key = "rel", .value = Py.s(d.rel) },
            .{ .key = "live_module", .value = Py.s(d.live_module) },
            .{ .key = "prepared", .value = Py.s(prepared) },
            .{ .key = "staged", .value = Py.s(d.staged) },
            .{ .key = "live_software", .value = Py.s(d.live) },
            .{ .key = "retired", .value = Py.s(d.retired) },
            .{ .key = "backup", .value = Py.s(try std.fs.path.join(a, &.{ rdir, "backups", d.rel })) },
            .{ .key = "new_hash", .value = Py.s(sha(a, d.text)) },
            .{ .key = "old_hash", .value = old_hash },
            .{ .key = "previous_root", .value = previous_root },
            .{ .key = "existed", .value = .{ .bool = existed } },
            .{ .key = "status", .value = Py.s("pending") },
            .{ .key = "swap_method", .value = .null },
            .{ .key = "published_at", .value = .null },
        }) });
        if (d.old_link) |old| plan_items.items[plan_items.items.len - 1] = .{ .dict = try std.mem.concat(a, Py.Entry, &.{ plan_items.items[plan_items.items.len - 1].dict, &.{
            .{ .key = "retired_kind", .value = Py.s("generation") },
            .{ .key = "old_link_target", .value = Py.s(old) },
        } }) };
    }
    var link_items: std.ArrayList(Py) = .empty;
    for (tree.links) |l| {
        try link_items.append(a, .{ .dict = try a.dupe(Py.Entry, &.{
            .{ .key = "rel", .value = Py.s(l.rel) },
            .{ .key = "live_path", .value = Py.s(try std.fs.path.join(a, &.{ r.spec.modules, l.rel })) },
            .{ .key = "target", .value = Py.s(discover.mapLinkTarget(a, l.target, roots.modules, r.spec.modules)) },
            .{ .key = "status", .value = Py.s("pending") },
            .{ .key = "created", .value = .{ .bool = false } },
        }) });
    }
    r.set("modules_plan", .{ .list = plan_items.items });
    r.set("links_plan", .{ .list = link_items.items });
}

fn generationComplete(a: Allocator, path: []const u8) bool {
    if (!isKind(path, "dir")) return false;
    for ([_][]const u8{ "PAYLOAD", ".eb-staged-rebuild-complete" }) |n| {
        const child = std.fs.path.join(a, &.{ path, n }) catch return false;
        if (isKind(child, "file")) return true;
    }
    return installCompleteMeta(a, path);
}

fn installCompleteMeta(a: Allocator, path: []const u8) bool {
    const meta = std.fs.path.join(a, &.{ path, "easybuild" }) catch return false;
    if (!isKind(meta, "dir")) return false;
    const fd = pathwalk.openDir(meta, false) catch return false;
    defer sys.close(fd);
    var dir_buf: [64 * 1024]u8 align(8) = undefined;
    var it = fsx.DirIter.initBorrowed(fd, &dir_buf);
    while (it.next() catch null) |e| {
        if (!std.mem.endsWith(u8, e.name, ".eb")) continue;
        const child = std.fs.path.join(a, &.{ meta, e.name }) catch continue;
        if (isKind(child, "file")) return true;
    }
    return false;
}

/// install_complete: PAYLOAD, or a readable easybuild/*.eb; the tool's own
/// stamp is not build evidence.
fn installComplete(a: Allocator, path: []const u8) bool {
    if (!isKind(path, "dir")) return false;
    const payload = std.fs.path.join(a, &.{ path, "PAYLOAD" }) catch return false;
    if (isKind(payload, "file")) return true;
    return installCompleteMeta(a, path);
}

// ---- publish --------------------------------------------------------------

/// The run that the .eb-staged-rebuild-complete in the tree at `path` names,
/// or null when the tree has none or it cannot be read.
pub fn treeRunId(a: Allocator, path: []const u8) ?[]const u8 {
    const stamp = std.fs.path.join(a, &.{ path, ".eb-staged-rebuild-complete" }) catch return null;
    if (!isKind(stamp, "file")) return null;
    const f = pathwalk.openFile(stamp, true) catch return null;
    defer sys.close(f.fd);
    const raw = fsx.readAll(a, f.fd, 1 << 20) catch return null;
    const v = json.toPy(a, json.parse(a, raw) catch return null) catch return null;
    const id = pyfmt.get(v, "run_id") orelse return null;
    return if (id == .str) id.str else null;
}

fn allowExchange(r: *R) bool {
    const probes = r.get("probes") orelse return false;
    const ex = pyfmt.get(probes, "rename_exchange") orelse return false;
    return pyfmt.truthy(pyfmt.get(ex, "ok"));
}

fn requireExchange(r: *R) bool {
    return pyfmt.truthy(r.get("require_exchange"));
}

fn swapPair(r: *R, live: []const u8, retired: []const u8, faults: atomic.Faults, step: []const u8) E![]const u8 {
    try stopIfLanded(r);
    armRun(r);
    var why: swap.Why = .{};
    const m = swap.swapEntries(r.a, live, retired, allowExchange(r), !requireExchange(r), faults, step, &why) catch |err| switch (err) {
        error.Refused => return r.refuse("{s}", .{why.msg}),
        error.NeedsIntervention => {
            if (swap.landedStop() and ownsEither(r, live, retired)) try persistLandedStop(r);
            return r.intervene("{s}", .{why.msg});
        },
        error.Failed => return r.refuse("{s}", .{why.msg}),
    };
    return @tagName(m);
}

fn recoverPair(r: *R, live: []const u8, retired: []const u8) E!void {
    try stopIfLanded(r);
    armRun(r);
    var why: swap.Why = .{};
    swap.recoverEntries(r.a, live, retired, &why) catch |err| switch (err) {
        error.Refused, error.Failed => return r.refuse("{s}", .{why.msg}),
        error.NeedsIntervention => {
            if (swap.landedStop() and ownsEither(r, live, retired)) try persistLandedStop(r);
            return r.intervene("{s}", .{why.msg});
        },
    };
}

fn clearSwapIntent(r: *R, staged: []const u8) E!void {
    var why: swap.Why = .{};
    swap.clearIntent(r.a, staged, &why) catch |err| switch (err) {
        error.Refused, error.Failed => return r.refuse("{s}", .{why.msg}),
        error.NeedsIntervention => return r.intervene("{s}", .{why.msg}),
    };
}

fn sameAccess(a: Allocator, left: []const u8, right: []const u8) bool {
    var why: atomic.Why = .{};
    const x = atomic.readMetadata(a, left, &why) catch return false;
    const y = atomic.readMetadata(a, right, &why) catch return false;
    return x.info.uid == y.info.uid and x.info.gid == y.info.gid and x.info.perm() == y.info.perm() and x.acls.eql(y.acls);
}

fn fileHash(r: *R, p: []const u8) E![]const u8 {
    return (try readHashed(r, p, module_byte_limit, .refuse, false)).hash;
}

fn prepareBackup(r: *R, m: Py) E!void {
    const a = r.a;
    const live = s(pyfmt.get(m, "live_module"));
    const rel = s(pyfmt.get(m, "rel"));
    const k = kind(live);
    if (std.mem.eql(u8, k, "symlink")) return r.refuse("refusing to replace module symlink {s}", .{live});
    if (pyfmt.truthy(pyfmt.get(m, "existed"))) {
        if (!std.mem.eql(u8, k, "file")) return r.intervene("{s} disappeared before publish", .{live});
        const current = try readBytes(r, live, .refuse);
        const current_hash = sha(a, current);
        const backup = s(pyfmt.get(m, "backup"));
        if (std.mem.eql(u8, current_hash, s(pyfmt.get(m, "new_hash"))) and isKind(backup, "file")) {
            if (!std.mem.eql(u8, try fileHash(r, backup), s(pyfmt.get(m, "old_hash")))) return r.intervene("backup for {s} does not match the previous module file", .{rel});
            return;
        }
        if (!std.mem.eql(u8, current_hash, s(pyfmt.get(m, "old_hash")))) return r.intervene("{s} changed after the build", .{live});
        if (isKind(backup, "missing")) {
            try write(r, backup, current, try a.print("publish.backup:{s}", .{rel}), live, r.faults());
        } else if (!isKind(backup, "file") or !std.mem.eql(u8, try fileHash(r, backup), s(pyfmt.get(m, "old_hash")))) {
            return r.intervene("backup for {s} does not match the previous module file", .{rel});
        }
    } else if (std.mem.eql(u8, k, "file") and std.mem.eql(u8, try fileHash(r, live), s(pyfmt.get(m, "new_hash")))) {
        return;
    } else if (!std.mem.eql(u8, k, "missing")) {
        return r.intervene("new module path appeared before publish: {s}", .{live});
    }
}

pub const StageParent = struct { fd: sys.fd_t, name: []const u8 };

/// The parent of `path`, opened from `/` one component at a time.
/// `root` is only the lexical bound: `path` must name a child of `root`.
/// A symlink above the recorded software prefix or state root is followed.
/// A symlink inside either tree is `error.NotDir`. With nothing recorded,
/// every symlink is `error.NotDir`, including one above `root`.
pub fn pinStageParent(root: []const u8, path: []const u8) (sys.Error || error{Outside})!StageParent {
    const trimmed = std.mem.trimEnd(u8, root, "/");
    const base = if (trimmed.len == 0 and root.len != 0) "/" else trimmed;
    if (base.len == 0) return error.Outside;
    const rest = if (std.mem.eql(u8, base, "/")) blk: {
        if (path.len < 2 or path[0] != '/') return error.Outside;
        break :blk path[1..];
    } else blk: {
        if (path.len <= base.len or !std.mem.startsWith(u8, path, base) or path[base.len] != '/') return error.Outside;
        break :blk path[base.len + 1 ..];
    };
    const cut = std.mem.findScalarLast(u8, rest, '/');
    const name = if (cut) |i| rest[i + 1 ..] else rest;
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.Outside;
    // The parent is a slice of `path`. Opening it does not copy the path
    // into a PATH_MAX buffer, so a parent of any length still yields a
    // descriptor for renameat.
    const parent_path = if (cut == null) base else blk: {
        const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return error.Outside;
        break :blk if (slash == 0) "/" else path[0..slash];
    };
    const fd = try openFollowing(parent_path, protectedFor(parent_path));
    return .{ .fd = fd, .name = name };
}

/// Software prefixes and state roots whose interior is opened with
/// `O_NOFOLLOW`. Components above those paths are followed. A command
/// records the paths it is publishing or rolling back; tests that never
/// record one keep the old refusal of every symlink. The bytes are copied
/// so a caller's arena can be freed while the pins remain.
const pin_slots = 8;
threadlocal var pin_store: [pin_slots][sys.path_max]u8 = undefined;
threadlocal var pin_len: [pin_slots]usize = .{ 0, 0, 0, 0, 0, 0, 0, 0 };

fn pinAt(i: usize) []const u8 {
    return pin_store[i][0..pin_len[i]];
}

fn pinCount() usize {
    var n: usize = 0;
    for (pin_len) |len| if (len != 0) {
        n += 1;
    };
    return n;
}

fn pinHolds(path: []const u8) bool {
    if (path.len == 0) return false;
    for (0..pin_slots) |i| if (pin_len[i] == path.len and std.mem.eql(u8, pinAt(i), path)) return true;
    return false;
}

fn clearPinRoots() void {
    pin_len = .{ 0, 0, 0, 0, 0, 0, 0, 0 };
}

fn rememberPin(path: []const u8) void {
    const trimmed = std.mem.trimEnd(u8, path, "/");
    if (trimmed.len == 0 or trimmed.len >= sys.path_max) return;
    if (pinHolds(trimmed)) return;
    for (0..pin_slots) |i| if (pin_len[i] == 0) {
        @memcpy(pin_store[i][0..trimmed.len], trimmed);
        pin_len[i] = trimmed.len;
        return;
    };
}

/// Record the software prefix and state root a command works in, so the
/// parents of paths inside them open without following symlinks.
pub fn armPaths(software: []const u8, state_root: []const u8) void {
    const sw = std.mem.trimEnd(u8, software, "/");
    const st = std.mem.trimEnd(u8, state_root, "/");
    if (!pinHolds(sw) and !pinHolds(st) and pinCount() != 0) clearPinRoots();
    rememberPin(sw);
    rememberPin(st);
}

fn armRun(r: *R) void {
    const software = if (r.spec.software.len != 0) r.spec.software else r.str("software");
    const modules = if (r.spec.modules.len != 0) r.spec.modules else r.str("modules");
    const state_root = if (r.spec.state_root.len != 0) r.spec.state_root else r.str("state_root");
    const sw = std.mem.trimEnd(u8, software, "/");
    const mod = std.mem.trimEnd(u8, modules, "/");
    const st = std.mem.trimEnd(u8, state_root, "/");
    if (sw.len == 0 and mod.len == 0 and st.len == 0) return;
    // Pins left by another command in this process name other trees.
    if (!pinHolds(sw) and !pinHolds(mod) and !pinHolds(st) and pinCount() != 0) clearPinRoots();
    rememberPin(sw);
    rememberPin(mod);
    rememberPin(st);
}

fn underPath(path: []const u8, root: []const u8) bool {
    if (root.len == 0) return false;
    if (std.mem.eql(u8, path, root)) return true;
    return path.len > root.len and std.mem.startsWith(u8, path, root) and path[root.len] == '/';
}

fn protectedFor(path: []const u8) []const u8 {
    var best: []const u8 = "";
    for (0..pin_slots) |i| {
        const root = pinAt(i);
        if (underPath(path, root) and root.len > best.len) best = root;
    }
    return best;
}

const OpenStop = pathwalk.OpenStop;

/// Open `path` from `/`, one component at a time. `pathwalk.openProtected`
/// follows a component while its parent is strictly above `protected` and
/// refuses `..`. Two descriptors are open across that call.
fn openProtected(path: []const u8, protected: []const u8) OpenStop {
    return pathwalk.openProtected(path, protected);
}

fn openFollowing(path: []const u8, protected: []const u8) (sys.Error || error{Outside})!sys.fd_t {
    switch (openProtected(path, protected)) {
        .fd => |fd| return fd,
        .root => |err| return err,
        .outside => return error.Outside,
        .blocked => |b| {
            sys.close(b.parent);
            return b.err;
        },
    }
}

/// Open `path` itself. A symlink above a recorded prefix is followed.
/// A symlink inside the software tree or the state root is `error.NotDir`.
pub fn openPinnedDir(path: []const u8) sys.Error!sys.fd_t {
    return openFollowing(path, protectedFor(path)) catch |err| switch (err) {
        error.Outside => error.NotDir,
        else => |e| e,
    };
}

fn openStageParent(r: *R, staged: []const u8) E!StageParent {
    armRun(r);
    return pinStageParent(r.str("generation_root"), staged) catch |err| switch (err) {
        error.Outside => r.refuse("staged installation escapes this run: {s}", .{staged}),
        else => r.refuse("{s}", .{main_mod.osError(r.a, err, staged)}),
    };
}

fn closeFd(fd: sys.fd_t) sys.Error!void {
    return prefix_mod.closeChecked(fd);
}

fn fsyncClose(r: *R, fd: sys.fd_t, path: []const u8) E!void {
    if (comptime atomic.replaceable) {
        if (test_fsync_close_fail.len != 0 and std.mem.eql(u8, path, test_fsync_close_fail)) {
            sys.close(fd);
            sys.last_errno = .IO;
            return r.refuse("{s}", .{main_mod.osError(r.a, error.Unexpected, path)});
        }
    }
    prefix_mod.fsyncCloseFd(fd) catch |err| return r.refuse("{s}", .{main_mod.osError(r.a, err, path)});
}

/// Write back a journal that names `path`. The journal stays, and `fd` stays
/// open. The live mode stays. False when there is no journal.
fn restoreParentJournal(r: *R, fd: sys.fd_t, path: []const u8) E!bool {
    var why: []const u8 = "";
    const holder = pinStageParent("/", path) catch |err| switch (err) {
        error.Outside => return r.refuse("parent escapes the prefix: {s}", .{path}),
        else => return r.refuse("{s}", .{main_mod.osError(r.a, err, path)}),
    };
    defer sys.close(holder.fd);
    // The list goes back. The live mode stays, so the kernel does not refuse a
    // later rename or journal unlink in this parent with EACCES when the
    // journal recorded mode 0555.
    return dirseal.restoreOwnJournal(r.a, fd, path, &why) catch |err| mapSeal(r, err, why);
}

/// Put a journal that names `path` back onto the open directory, then flush
/// and close it. The journal stays when the flush fails, so a retry can put
/// the list back again. `fd` is closed on every path.
fn fsyncParentRestored(r: *R, fd: sys.fd_t, path: []const u8) E!void {
    var why: []const u8 = "";
    const holder = pinStageParent("/", path) catch |err| {
        sys.close(fd);
        return switch (err) {
            error.Outside => r.refuse("parent escapes the prefix: {s}", .{path}),
            else => r.refuse("{s}", .{main_mod.osError(r.a, err, path)}),
        };
    };
    defer sys.close(holder.fd);
    const restored = dirseal.restoreNamed(r.a, fd, holder.fd, holder.name, path, &why) catch |err| {
        sys.close(fd);
        return mapSeal(r, err, why);
    };
    try fsyncClose(r, fd, path);
    if (!restored) return;
    const parent_path = std.fs.path.dirname(path) orelse "/";
    dirseal.dropNamed(r.a, holder.fd, holder.name, parent_path, &why) catch |err| return mapSeal(r, err, why);
}

fn moveSealed(r: *R, parent: StageParent, source: []const u8, destination: []const u8) E!sys.fd_t {
    const fd = fsx.openDir(parent.fd, parent.name, false) catch |err| return r.refuse("{s}", .{main_mod.osError(r.a, err, source)});
    const dest_fd = moveSealedOpened(r, parent, fd, source, destination) catch |err| {
        sys.close(fd);
        return err;
    };
    closeFd(fd) catch |err| {
        sys.close(dest_fd);
        return r.refuse("{s}", .{main_mod.osError(r.a, err, destination)});
    };
    return dest_fd;
}

/// Test-only: force the same-file check to fail, fail the mode restore,
/// fail the reverse rename, and fail the Nth flush of the undo (1 is the
/// directory, then each pinned parent). `test_fsync_close_fail` is a
/// directory path whose fsyncClose fails after closing the descriptor.
var test_mismatch: bool = false;
var test_restore_mode_fail: bool = false;
var test_restore_list_fail: bool = false;
var test_reverse_rename_fail: bool = false;
var undo_flush_fail_at: usize = 0;
var undo_flush_count: usize = 0;
var test_fsync_close_fail: []const u8 = "";

fn mismatchInjected() bool {
    if (comptime !atomic.replaceable) return false;
    return test_mismatch;
}

fn relinkHeld(fd: sys.fd_t, parent: StageParent) void {
    var zname: [sys.path_max:0]u8 = undefined;
    const name = sys.z(&zname, parent.name) catch return;
    _ = linux.linkat(fd, "", parent.fd, name.ptr, linux.AT.EMPTY_PATH);
}

fn flushFd(fd: sys.fd_t) sys.Error!void {
    if (comptime atomic.replaceable) {
        undo_flush_count += 1;
        if (undo_flush_fail_at != 0 and undo_flush_count == undo_flush_fail_at) {
            sys.last_errno = .IO;
            return error.Unexpected;
        }
    }
    // The same fsync a test replaces, so a parent flush records the access
    // list that was durable at that call. A release build's ops are the
    // real call.
    while (true) {
        if (try sys.result(atomic.ops.fsync(fd))) |_| return;
    }
}

fn reverseBlocked() bool {
    if (comptime !atomic.replaceable) return false;
    return test_reverse_rename_fail;
}

fn restoreMode(fd: sys.fd_t, mode: u32) sys.Error!void {
    if (comptime atomic.replaceable) {
        if (test_restore_mode_fail) {
            sys.last_errno = .IO;
            return error.Unexpected;
        }
    }
    return sys.fchmod(fd, @intCast(mode));
}

fn sealIntervene(r: *R, comptime f: []const u8, args: anytype) E {
    r.set("seal_stopped", .{ .bool = true });
    if (r.path.len != 0) r.save("journal.seal_stopped") catch return r.intervene(f, args);
    return r.intervene(f, args);
}

fn landedStopped(r: *R) bool {
    return pyfmt.truthy(r.get("landed_stopped"));
}

/// The in-memory stop dies with the process. The journal keeps it, the
/// same way `seal_stopped` is kept.
fn persistLandedStop(r: *R) E!void {
    if (landedStopped(r)) return;
    r.set("landed_stopped", .{ .bool = true });
    if (r.path.len != 0) try r.save("journal.landed_stopped");
}

fn stopIfLanded(r: *R) E!void {
    if (!landedStopped(r)) return;
    return r.intervene("the run stops for intervention and keeps the landed names", .{});
}

fn moveSealedOpened(r: *R, parent: StageParent, fd: sys.fd_t, source: []const u8, destination: []const u8) E!sys.fd_t {
    armRun(r);
    const st = fsx.fstat(fd) catch |err| return r.refuse("{s}", .{main_mod.osError(r.a, err, source)});
    // Pin the destination parent from the root, one component at a time.
    // A path rename would follow a symlink in any parent and land the tree there.
    const dest_parent = pinStageParent("/", destination) catch |err| switch (err) {
        error.Outside => return r.refuse("live destination escapes the prefix: {s}", .{destination}),
        else => return r.refuse("{s}", .{main_mod.osError(r.a, err, destination)}),
    };
    errdefer sys.close(dest_parent.fd);
    var seal_why: []const u8 = "";
    var ticket = dirseal.arm(r.a, fd, parent.fd, parent.name, source, &seal_why) catch |err| return mapSeal(r, err, seal_why);
    defer if (ticket) |*t| t.deinit();
    const source_parent = std.fs.path.dirname(source) orelse "/";
    sys.renameat(parent.fd, parent.name, dest_parent.fd, dest_parent.name) catch |err| {
        if (ticket) |*t| {
            dirseal.restore(r.a, fd, t, source, &seal_why) catch |restore| return mapSeal(r, restore, seal_why);
            dirseal.syncFd(fd, source, &seal_why) catch |sync_err| return mapSeal(r, sync_err, seal_why);
            dirseal.dropNamed(r.a, parent.fd, parent.name, source_parent, &seal_why) catch |restore| return mapSeal(r, restore, seal_why);
        }
        if (err == error.CrossDevice) return r.refuse("the stage and live software tree are on different filesystems; place --state-root beside the software tree", .{});
        return r.refuse("{s}", .{main_mod.osError(r.a, err, source)});
    };
    const dest = fsx.statAt(dest_parent.fd, dest_parent.name, false) catch {
        relinkHeld(fd, parent);
        return sealIntervene(r, "staged directory {s} changed before the rename", .{source});
    };
    if (dest.dev != st.dev or dest.ino != st.ino) {
        relinkHeld(fd, parent);
        return sealIntervene(r, "staged directory {s} changed before the rename", .{source});
    }
    if (mismatchInjected()) {
        if (reverseBlocked()) {
            if (ticket) |*t| dirseal.restore(r.a, fd, t, source, &seal_why) catch return sealIntervene(r, "{s}", .{seal_why});
            sys.last_errno = .IO;
            return sealIntervene(r, "{s}", .{main_mod.osError(r.a, error.Unexpected, destination)});
        }
        sys.renameat(dest_parent.fd, dest_parent.name, parent.fd, parent.name) catch |back| {
            if (ticket) |*t| dirseal.restore(r.a, fd, t, source, &seal_why) catch return sealIntervene(r, "{s}", .{seal_why});
            return sealIntervene(r, "{s}", .{main_mod.osError(r.a, back, destination)});
        };
        // Put the mode and the access list back before any flush. The
        // directory and both parents are flushed even when that restore
        // fails, and even when the first flush fails. A parent that has
        // its own journal is written back before that parent's flush. A
        // failed write-back skips the flush and leaves the seal journal.
        var mode_err: ?sys.Error = null;
        var list_err = false;
        if (ticket) |*t| {
            const skip_list = if (comptime atomic.replaceable) test_restore_list_fail else false;
            if (skip_list) {
                list_err = true;
            } else if (dirseal.writeListsBack(r.a, fd, t.acls, source, &seal_why)) |_| {} else |_| {
                list_err = true;
            }
            restoreMode(fd, t.mode) catch |restore| {
                mode_err = restore;
            };
            if (skip_list) {
                list_err = true;
            } else if (dirseal.writeListsBack(r.a, fd, t.acls, source, &seal_why)) |_| {} else |_| {
                list_err = true;
            }
        }
        var flush_err: ?sys.Error = null;
        var flush_path: []const u8 = source;
        flushFd(fd) catch |err| {
            if (flush_err == null) {
                flush_err = err;
                flush_path = source;
            }
        };
        _ = restoreParentJournal(r, parent.fd, source_parent) catch |err| return err;
        flushFd(parent.fd) catch |err| {
            if (flush_err == null) {
                flush_err = err;
                flush_path = source;
            }
        };
        const dest_dir = std.fs.path.dirname(destination) orelse "/";
        _ = restoreParentJournal(r, dest_parent.fd, dest_dir) catch |err| return err;
        flushFd(dest_parent.fd) catch |err| {
            if (flush_err == null) {
                flush_err = err;
                flush_path = destination;
            }
        };
        if (flush_err == null and mode_err == null and !list_err) {
            if (ticket != null) {
                dirseal.dropNamed(r.a, parent.fd, parent.name, source_parent, &seal_why) catch {
                    return sealIntervene(r, "{s}", .{seal_why});
                };
            }
        }
        if (flush_err) |err| return sealIntervene(r, "{s}", .{main_mod.osError(r.a, err, flush_path)});
        if (mode_err) |err| return r.refuse("{s}", .{main_mod.osError(r.a, err, source)});
        if (list_err) return r.refuse("{s}", .{seal_why});
        return r.refuse("staged directory {s} changed before the rename", .{source});
    }
    if (ticket) |*t| {
        dirseal.restore(r.a, fd, t, destination, &seal_why) catch |err| return mapSeal(r, err, seal_why);
        dirseal.syncFd(fd, destination, &seal_why) catch |err| return mapSeal(r, err, seal_why);
    }
    return dest_parent.fd;
}

fn flushStageParent(r: *R, staged: []const u8) E!void {
    const parent = try openStageParent(r, staged);
    const source = std.fs.path.dirname(staged) orelse "/";
    try fsyncClose(r, parent.fd, source);
}

fn prepareSwapSource(r: *R, m: Py, run_id: []const u8) E!void {
    armRun(r);
    if (pyfmt.truthy(r.get("seal_stopped")))
        return r.intervene("staged directory {s} needs intervention", .{s(pyfmt.get(m, "rel"))});
    const staged = s(pyfmt.get(m, "staged"));
    const retired = s(pyfmt.get(m, "retired"));
    const sk = kind(staged);
    const rk = kind(retired);
    // The staged tree still holds the generation path. Rewrite it before the
    // directory moves, so the bytes that land at the stable path name that path.
    if (staged.len != 0) {
        const staged_place = judgeStaged(r.a, r.str("generation_root"), staged);
        if (staged_place.place == .limit) return r.refuse("{s}", .{staged_place.why});
        if (staged_place.place == .refuse) return r.refuse("staged installation escapes this run: {s}: {s}", .{ staged, staged_place.why });
    }
    if (std.mem.eql(u8, sk, "dir")) {
        const held = try openStageParent(r, staged);
        const opened = fsx.openDir(held.fd, held.name, false) catch |err| {
            sys.close(held.fd);
            return r.refuse("{s}", .{main_mod.osError(r.a, err, staged)});
        };
        var why: []const u8 = "";
        prefix_mod.rewriteInstallPinned(r.a, opened, staged, s(pyfmt.get(m, "live_software")), &why) catch |err| {
            sys.close(opened);
            sys.close(held.fd);
            return switch (err) {
                error.Refused => r.refuse("{s}", .{why}),
                else => err,
            };
        };
        sys.close(opened);
        if (!std.mem.eql(u8, rk, "missing")) {
            sys.close(held.fd);
            return r.intervene("cannot prepare {s}: staged={s}, retired={s}", .{ s(pyfmt.get(m, "rel")), sk, rk });
        }
        const step = r.a.print("stage.move:{s}", .{s(pyfmt.get(m, "rel"))}) catch |err| {
            sys.close(held.fd);
            return err;
        };
        hit(r, r.faults(), step) catch |err| {
            sys.close(held.fd);
            return err;
        };
        const dest_fd = moveSealed(r, held, staged, retired) catch |err| {
            sys.close(held.fd);
            return err;
        };
        // A cross-directory rename is durable only after both parents are
        // flushed: the destination gained the retired name, and the source
        // lost the staged name. Flush the pinned destination descriptor so
        // a symlink in that path cannot redirect the flush.
        const parent = std.fs.path.dirname(retired) orelse "/";
        fsyncParentRestored(r, dest_fd, parent) catch |err| {
            sys.close(held.fd);
            return err;
        };
        // The seal journal still names the staged directory. Remove it only
        // after the destination parent has the restored tree, then flush the
        // source parent that lost the journal.
        const source = std.fs.path.dirname(staged) orelse "/";
        var seal_why: []const u8 = "";
        // dropNamed flushes the source parent. Put its list back first.
        _ = restoreParentJournal(r, held.fd, source) catch |err| {
            sys.close(held.fd);
            return err;
        };
        dirseal.dropNamed(r.a, held.fd, held.name, source, &seal_why) catch |err| {
            sys.close(held.fd);
            return mapSeal(r, err, seal_why);
        };
        try fsyncParentRestored(r, held.fd, source);
    } else if (std.mem.eql(u8, sk, "missing") and std.mem.eql(u8, rk, "dir")) {
        // The rename already happened. A failed flush left it uncommitted,
        // so a retry flushes both parents again before publishing. Pin the
        // retired parent from `/` and flush that descriptor; reopening the
        // path would follow a symlink planted on a parent.
        const pinned = pinStageParent("/", retired) catch |err| switch (err) {
            error.Outside => return r.refuse("live destination escapes the prefix: {s}", .{retired}),
            else => return r.refuse("{s}", .{main_mod.osError(r.a, err, retired)}),
        };
        const parent = std.fs.path.dirname(retired) orelse "/";
        const source_parent = openStageParent(r, staged) catch |err| {
            sys.close(pinned.fd);
            return err;
        };
        const retired_fd = sys.openat(pinned.fd, pinned.name, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true }, 0) catch |err| {
            sys.close(pinned.fd);
            sys.close(source_parent.fd);
            return r.refuse("{s}", .{main_mod.osError(r.a, err, retired)});
        };
        var seal_why: []const u8 = "";
        _ = dirseal.restoreMovedNamed(r.a, retired_fd, source_parent.fd, source_parent.name, retired, &seal_why) catch |err| {
            sys.close(retired_fd);
            sys.close(pinned.fd);
            sys.close(source_parent.fd);
            return mapSeal(r, err, seal_why);
        };
        sys.close(retired_fd);
        fsyncParentRestored(r, pinned.fd, parent) catch |err| {
            sys.close(source_parent.fd);
            return err;
        };
        const source = std.fs.path.dirname(staged) orelse "/";
        // dropNamed flushes the source parent. The destination parent was
        // flushed above. Put this parent's list back before that flush.
        _ = restoreParentJournal(r, source_parent.fd, source) catch |err| {
            sys.close(source_parent.fd);
            return err;
        };
        dirseal.dropNamed(r.a, source_parent.fd, source_parent.name, source, &seal_why) catch |err| {
            sys.close(source_parent.fd);
            return mapSeal(r, err, seal_why);
        };
        try fsyncParentRestored(r, source_parent.fd, source);
    } else {
        return r.intervene("cannot prepare {s}: staged={s}, retired={s}", .{ s(pyfmt.get(m, "rel")), sk, rk });
    }
    // After an exchange the journal did not record, the run's tree is live
    // and the retired name holds the old tree; the baseline step swaps them
    // back.
    const tid = treeRunId(r.a, retired);
    const lid = treeRunId(r.a, s(pyfmt.get(m, "live_software")));
    const retired_ours = tid != null and std.mem.eql(u8, tid.?, run_id);
    const live_ours = lid != null and std.mem.eql(u8, lid.?, run_id);
    if (!retired_ours and !live_ours) return r.intervene("prepared tree does not belong to run {s}: {s}", .{ run_id, retired });
}

fn writeNewModule(r: *R, m: Py, faults: atomic.Faults) E!void {
    const a = r.a;
    const rel = s(pyfmt.get(m, "rel"));
    const loaded = try readHashed(r, s(pyfmt.get(m, "prepared")), module_byte_limit, .refuse, true);
    const prepared = loaded.bytes;
    if (!std.mem.eql(u8, loaded.hash, s(pyfmt.get(m, "new_hash")))) return r.intervene("prepared module bytes for {s} changed", .{rel});
    const live = s(pyfmt.get(m, "live_module"));
    const k = kind(live);
    if (std.mem.eql(u8, k, "file") and std.mem.eql(u8, try fileHash(r, live), s(pyfmt.get(m, "new_hash")))) {
        if (sameAccess(a, live, s(pyfmt.get(m, "prepared")))) return;
    }
    if (pyfmt.truthy(pyfmt.get(m, "existed"))) {
        if (!std.mem.eql(u8, k, "file") or !std.mem.eql(u8, try fileHash(r, live), s(pyfmt.get(m, "old_hash"))))
            return r.intervene("{s} is not the previous module file", .{live});
    } else if (!std.mem.eql(u8, k, "missing")) {
        return r.intervene("{s} appeared before it could be published", .{live});
    }
    try write(r, live, prepared, try a.print("publish.file:{s}", .{rel}), s(pyfmt.get(m, "prepared")), faults);
}

fn restoreOldModule(r: *R, m: Py, faults: atomic.Faults) E!void {
    const a = r.a;
    const rel = s(pyfmt.get(m, "rel"));
    const live = s(pyfmt.get(m, "live_module"));
    const k = kind(live);
    if (pyfmt.truthy(pyfmt.get(m, "existed"))) {
        const backup = s(pyfmt.get(m, "backup"));
        if (!isKind(backup, "file")) return r.intervene("no backup to restore for {s}", .{rel});
        const previous = try readBytes(r, backup, .refuse);
        if (!std.mem.eql(u8, sha(a, previous), s(pyfmt.get(m, "old_hash")))) return r.intervene("backup for {s} changed", .{rel});
        if (std.mem.eql(u8, k, "file") and std.mem.eql(u8, try fileHash(r, live), s(pyfmt.get(m, "old_hash")))) {
            // The backup carries the previous access policy; the same bytes
            // under a published policy still have to go back.
            if (sameAccess(a, live, backup)) return;
        }
        if (!std.mem.eql(u8, k, "file") or !std.mem.eql(u8, try fileHash(r, live), s(pyfmt.get(m, "new_hash"))))
            return r.intervene("{s} is neither the old nor new module file", .{live});
        try write(r, live, previous, try a.print("restore.file:{s}", .{rel}), backup, faults);
        return;
    }
    const parent = std.fs.path.dirname(live) orelse "/";
    if (std.mem.eql(u8, k, "missing")) {
        // A retry after a failed flush finds the file already removed and
        // still has to flush. A module never written may have no directory.
        if (!isKind(parent, "dir")) return;
    } else if (std.mem.eql(u8, k, "file") and std.mem.eql(u8, try fileHash(r, live), s(pyfmt.get(m, "new_hash")))) {
        try hit(r, faults, try a.print("restore.remove:{s}", .{rel}));
        sys.unlinkat(fsx.cwd, live, 0) catch |err| return r.refuse("{s}", .{main_mod.osError(a, err, live)});
    } else {
        return r.intervene("{s} is not the module file this run created", .{live});
    }
    atomic.fsyncDir(resolveRecordedPrefix(r, parent)) catch |err| return r.refuse("{s}", .{main_mod.osError(a, err, parent)});
}

fn linkMatches(a: Allocator, path: []const u8, target: []const u8) E!bool {
    if (!isKind(path, "symlink")) return false;
    return std.mem.eql(u8, try readlinkText(a, path), target);
}

fn readlinkText(a: Allocator, p: []const u8) E![]const u8 {
    var zb: [sys.path_max:0]u8 = undefined;
    var buf: [sys.path_max]u8 = undefined;
    const z = sys.z(&zb, p) catch return error.Os;
    const n = sys.call(linux.readlinkat, .{ linux.AT.FDCWD, z.ptr, &buf, buf.len }) catch return error.Os;
    if (n == 0 or n >= buf.len) return error.Os;
    return a.dupe(u8, buf[0..n]) catch return error.OutOfMemory;
}

fn createLinks(r: *R, faults: atomic.Faults) E!void {
    const a = r.a;
    for (r.list("links_plan"), 0..) |l, i| {
        const path = s(pyfmt.get(l, "live_path"));
        const target = s(pyfmt.get(l, "target"));
        const k = kind(path);
        if (std.mem.eql(u8, k, "symlink") and std.mem.eql(u8, readlinkText(a, path) catch return r.refuse("cannot read symbolic link {s}", .{path}), target)) {
            r.setItem("links_plan", i, "status", Py.s("present"));
            continue;
        }
        if (!std.mem.eql(u8, k, "missing")) {
            r.setItem("links_plan", i, "status", Py.s("kept"));
            continue;
        }
        const parent = std.fs.path.dirname(path) orelse "/";
        // Rollback records the live modules directory on the journal and
        // leaves the spec's modules root empty.
        const modules_root = if (r.spec.modules.len != 0) r.spec.modules else r.str("modules");
        const parent_place = judgeStaged(a, modules_root, parent);
        if (parent_place.place == .limit) return r.refuse("{s}", .{parent_place.why});
        if (parent_place.place == .refuse) {
            if (std.mem.endsWith(u8, parent_place.why, "is a symlink")) return r.refuse("{s} is a symlink", .{parent_place.at});
            return r.refuse("{s}", .{parent_place.why});
        }
        atomic.makedirs(resolveRecordedPrefix(r, parent)) catch |err| return r.refuse("{s}", .{main_mod.osError(a, err, parent)});
        const held = pinStageParent(if (modules_root.len != 0) modules_root else "/", path) catch |err| switch (err) {
            error.Outside => return r.refuse("module link escapes the module root: {s}", .{path}),
            else => return r.osFail("{s}", .{main_mod.osError(a, err, path)}),
        };
        defer sys.close(held.fd);
        try hit(r, faults, try a.print("links.create:{s}", .{s(pyfmt.get(l, "rel"))}));
        var zt: [sys.path_max:0]u8 = undefined;
        var zn: [sys.path_max:0]u8 = undefined;
        const zt_ = sys.z(&zt, target) catch return r.refuse("bad link target", .{});
        const zn_ = sys.z(&zn, held.name) catch return r.refuse("bad link path", .{});
        if (linux.errno(linux.symlinkat(zt_.ptr, held.fd, zn_.ptr)) != .SUCCESS) return r.refuse("cannot create {s}", .{path});
        if (linux.errno(linux.fsync(held.fd)) != .SUCCESS) return r.osFail("{s}", .{main_mod.osError(a, error.Unexpected, path)});
        r.setItem("links_plan", i, "created", .{ .bool = true });
        r.setItem("links_plan", i, "status", Py.s("created"));
    }
}

fn removeCreatedLinks(r: *R) E!void {
    const links = r.list("links_plan");
    var i = links.len;
    while (i > 0) {
        i -= 1;
        const l = r.list("links_plan")[i];
        if (!pyfmt.truthy(pyfmt.get(l, "created"))) continue;
        const path = s(pyfmt.get(l, "live_path"));
        if (isKind(path, "symlink")) {
            const text = readlinkText(r.a, path) catch return r.osFail("cannot read symbolic link {s}", .{path});
            if (std.mem.eql(u8, text, s(pyfmt.get(l, "target")))) {
                sys.unlinkat(fsx.cwd, path, 0) catch |err| return r.osFail("{s}", .{main_mod.osError(r.a, err, path)});
            }
        } else if (!isKind(path, "missing")) {
            return r.osFail("cannot remove module link {s}", .{path});
        }
        // The link is gone only once its parent has been flushed. A retry
        // that finds it already absent or replaced still has to flush.
        const parent = std.fs.path.dirname(path) orelse "/";
        atomic.fsyncDir(resolveRecordedPrefix(r, parent)) catch |err| return r.osFail("{s}", .{main_mod.osError(r.a, err, parent)});
        r.setItem("links_plan", i, "created", .{ .bool = false });
        r.setItem("links_plan", i, "status", Py.s("pending"));
    }
}

/// Whether the plan entry publishes by pointing a forwarder link at the
/// hidden generation instead of exchanging two directories.
fn linkMode(m: Py) bool {
    return admin.eqlStr(pyfmt.get(m, "retired_kind"), "generation");
}

/// Make the link at `live` lead to `target`: a temporary link beside it is
/// renamed over it, which names one entry or the other at every instant. The
/// result is read through the live path, since the link text can be seen
/// before the lookup through it follows on a parallel file system.
fn retargetLive(r: *R, live: []const u8, target: []const u8, step: []const u8) E!void {
    const a = r.a;
    if (target.len == 0) return r.refuse("{s}: the plan records no link target", .{live});
    const root = if (r.spec.software.len != 0) r.spec.software else if (r.str("software").len != 0) r.str("software") else "/";
    const held = pinStageParent(root, live) catch |err| switch (err) {
        error.Outside => return r.refuse("live destination escapes the prefix: {s}", .{live}),
        else => return r.osFail("{s}", .{main_mod.osError(a, err, live)}),
    };
    defer sys.close(held.fd);
    const same = blk: {
        const st = fsx.statAt(held.fd, held.name, false) catch break :blk false;
        if (!st.isLink()) break :blk false;
        break :blk std.mem.eql(u8, readlinkText(a, live) catch return r.osFail("cannot read symbolic link {s}", .{live}), target);
    };
    if (!same) {
        const next_name = try a.print(".{s}.next", .{held.name});
        if (fsx.statAt(held.fd, next_name, false)) |_| {
            sys.unlinkat(held.fd, next_name, 0) catch |err| return r.osFail("{s}", .{main_mod.osError(a, err, next_name)});
        } else |err| if (err != error.NotFound) return r.osFail("{s}", .{main_mod.osError(a, err, next_name)});
        try hit(r, r.faults(), try a.print("{s}.link", .{step}));
        var zt: [sys.path_max:0]u8 = undefined;
        var zn: [sys.path_max:0]u8 = undefined;
        const zt_ = sys.z(&zt, target) catch return r.refuse("bad link target", .{});
        const zn_ = sys.z(&zn, next_name) catch return r.refuse("bad link path", .{});
        if (linux.errno(linux.symlinkat(zt_.ptr, held.fd, zn_.ptr)) != .SUCCESS) return r.refuse("cannot create {s}", .{next_name});
        try hit(r, r.faults(), try a.print("{s}.rename", .{step}));
        sys.renameat(held.fd, next_name, held.fd, held.name) catch |err| return r.osFail("{s}", .{main_mod.osError(a, err, live)});
    }
    const flushed = while (true) {
        const rc = linux.fsync(held.fd);
        if (linux.errno(rc) == .INTR) continue;
        break linux.errno(rc);
    };
    if (flushed != .SUCCESS) return r.osFail("{s}", .{main_mod.osError(a, error.Unexpected, live)});
    try lookupReaches(r, live, target);
}

/// Refuse unless a lookup through `live` reaches the directory `target`
/// names, retrying for a short time: the same inode on both names.
pub fn lookupReaches(r: *R, live: []const u8, target: []const u8) E!void {
    const want = fsx.statAt(fsx.cwd, target, true) catch |err| return r.osFail("{s}", .{main_mod.osError(r.a, err, target)});
    var tries: usize = 0;
    while (tries < 40) : (tries += 1) {
        if (fsx.statAt(fsx.cwd, live, true)) |got| {
            if (got.dev == want.dev and got.ino == want.ino) return;
        } else |_| {}
        var ts: linux.timespec = .{ .sec = 0, .nsec = 50_000_000 };
        _ = linux.nanosleep(&ts, null);
    }
    return r.osFail("a lookup through {s} does not reach {s}", .{ live, target });
}

fn normalizeBaseline(r: *R) E!void {
    if (pyfmt.truthy(r.get("seal_stopped"))) return r.intervene("staged directory needs intervention", .{});
    try stopIfLanded(r);
    const run_id = r.str("run_id");
    const mods = r.list("modules_plan");
    var i = mods.len;
    while (i > 0) {
        i -= 1;
        const m = r.list("modules_plan")[i];
        const live = s(pyfmt.get(m, "live_software"));
        const retired = s(pyfmt.get(m, "retired"));
        try recoverPair(r, live, retired);
        if (linkMode(m)) {
            try retargetLive(r, live, s(pyfmt.get(m, "old_link_target")), try r.a.print("recover:{s}", .{s(pyfmt.get(m, "rel"))}));
        } else {
            const lr = treeRunId(r.a, live);
            const rr = treeRunId(r.a, retired);
            const live_is = lr != null and std.mem.eql(u8, lr.?, run_id);
            const retired_is = rr != null and std.mem.eql(u8, rr.?, run_id);
            if (live_is and !retired_is) {
                if (swap.landedStop()) return r.intervene("{s}", .{r.why});
                try clearSwapIntent(r, retired);
                _ = try swapPair(r, live, retired, .{}, try r.a.print("recover:{s}", .{s(pyfmt.get(m, "rel"))}));
            } else if (!(!live_is and retired_is)) {
                return r.intervene("cannot identify old and staged trees for {s}: live run={s}, retired run={s}", .{ s(pyfmt.get(m, "rel")), reprOpt(r.a, lr), reprOpt(r.a, rr) });
            } else {
                try clearSwapIntent(r, retired);
            }
        }
        try restoreOldModule(r, m, .{});
        r.setItem("modules_plan", i, "status", Py.s("pending"));
        r.setItem("modules_plan", i, "swap_method", .null);
        r.setItem("modules_plan", i, "published_at", .null);
    }
    try removeCreatedLinks(r);
}

fn reprOpt(a: Allocator, v: ?[]const u8) []const u8 {
    const x = v orelse return "None";
    var out: std.ArrayList(u8) = .empty;
    common.pytext.reprStr(&out, a, x) catch return x;
    return out.items;
}

fn requirePublicationFields(r: *R) E!void {
    for (r.list("modules_plan")) |m| {
        const rel = s(pyfmt.get(m, "rel"));
        const prepared = s(pyfmt.get(m, "prepared"));
        const new_hash = s(pyfmt.get(m, "new_hash"));
        if (rel.len == 0 or prepared.len == 0 or new_hash.len == 0)
            return r.intervene("journal module plan does not record rel, prepared and new_hash", .{});
    }
}

fn validatePublicationSet(r: *R) E!void {
    try requirePublicationFields(r);
    for (r.list("modules_plan")) |m| {
        const rel = s(pyfmt.get(m, "rel"));
        const prepared = s(pyfmt.get(m, "prepared"));
        const new_hash = s(pyfmt.get(m, "new_hash"));
        const f = pathwalk.openFile(prepared, true) catch |err| return r.refuse("cannot validate publication for {s}: {s}", .{ rel, main_mod.osError(r.a, err, prepared) });
        defer sys.close(f.fd);
        const bytes = fsx.readAll(r.a, f.fd, 1 << 30) catch |err| return r.refuse("cannot validate publication for {s}: {s}", .{ rel, main_mod.osError(r.a, err, prepared) });
        if (!std.mem.eql(u8, sha(r.a, bytes), new_hash)) return r.intervene("prepared module bytes for {s} changed", .{rel});
        var why: atomic.Why = .{};
        _ = atomic.readMetadata(r.a, prepared, &why) catch |err| return r.refuse("cannot validate publication for {s}: {s}", .{ rel, if (err == error.Refused) why.msg else main_mod.osError(r.a, err, prepared) });
    }
}

/// One recorded manifest against the directory at `path`. A stamp of
/// this run, or the same contents, is the tree resume may still publish.
/// Another run's stamp is refused, and so is any other change. Device
/// and inode are not the match.
/// True when a staged directory recorded for `live` disagrees with the
/// snapshot already taken of that live tree. No staged directory means the
/// exchange already moved this run's tree to `live`; the stamp is then the
/// record of what this run published.
fn stagedAgrees(r: *R, live: []const u8, after: Py) bool {
    for (r.list("modules_plan")) |m| {
        if (!std.mem.eql(u8, s(pyfmt.get(m, "live_software")), live)) continue;
        const staged = s(pyfmt.get(m, "staged"));
        if (!std.mem.eql(u8, kind(staged), "dir")) continue;
        const snap = livecheck.snapshot(r.a, staged) catch return false;
        if (!livecheck.contentsSame(r.a, snap, after)) return false;
    }
    return true;
}

fn refuseStaleAt(r: *R, key: []const u8, recorded: Py, path: []const u8) E!void {
    if (!livecheck.validSnapshot(recorded))
        return r.intervene("journal manifest for {s} is malformed", .{key});
    const run_id = r.str("run_id");
    const after = livecheck.snapshot(r.a, path) catch return r.refuse("cannot snapshot {s}", .{key});
    if (livecheck.contentsSame(r.a, recorded, after)) return;
    if (treeRunId(r.a, path)) |other| if (std.mem.eql(u8, other, run_id)) {
        if (stagedAgrees(r, path, after)) return;
        return r.refuse("live software directory changed after run {s} was built; not published: {s}", .{ run_id, key });
    };
    const recorded_ino = pyfmt.get(recorded, "inode");
    const now_ino = pyfmt.get(after, "inode");
    const replaced = recorded_ino != null and recorded_ino.? == .int and now_ino != null and now_ino.? == .int and recorded_ino.?.int != now_ino.?.int;
    if (replaced) if (treeRunId(r.a, path)) |other| {
        if (!std.mem.eql(u8, other, run_id))
            return r.refuse("run {s} cannot publish {s}: {s} holds the tree of run {s}; roll back {s} before resuming {s}", .{ run_id, key, path, other, other, run_id });
    };
    return r.refuse("live software directory changed after run {s} was built; not published: {s}", .{ run_id, key });
}

/// The live tree recorded at the start must still match, or this run
/// must already have exchanged it. A later run's tree is refused before
/// any directory moves, and so is any other change. Device and inode are
/// not the match. The module-file hash can match either tree.
fn refuseStaleLive(r: *R) E!void {
    if (r.spec.skip_live_check) return;
    const manifests = r.get("manifests") orelse return;
    if (manifests != .dict) return;
    for (manifests.dict) |e| {
        const path = try std.fs.path.join(r.a, &.{ r.spec.software, e.key });
        try refuseStaleAt(r, e.key, e.value, path);
    }
}

/// Recovery renames an existing live directory away when the fallback
/// hold exists and the retired path is missing. Refuse first when that
/// directory's stamp or recorded manifest names another run. The manifest
/// key is the software path of the live tree, the same path the recorder
/// stores. A missing live directory is left alone, so recovery can still
/// restore it from the hold.
fn refuseStaleBeforeRecovery(r: *R, live: []const u8, retired: []const u8) E!void {
    if (r.spec.skip_live_check) return;
    if (!isKind(live, "dir")) return;
    if (!isKind(retired, "missing")) return;
    const hold = try r.a.print("{s}" ++ swap.fallback_hold_suffix, .{retired});
    if (!isKind(hold, "dir")) return;
    const manifests = r.get("manifests") orelse return;
    if (manifests != .dict) return;
    const software = if (r.spec.software.len != 0) r.spec.software else r.str("software");
    const key = modulefile.relpath(r.a, admin.abspath(r.a, live), admin.abspath(r.a, software));
    const recorded = pyfmt.get(manifests, key) orelse return r.refuse("live software directory changed after run {s} was built; not published: {s}", .{ r.str("run_id"), live });
    try refuseStaleAt(r, key, recorded, live);
}

fn publish(r: *R) E!void {
    const a = r.a;
    if (pyfmt.truthy(r.get("seal_stopped"))) return r.intervene("staged directory needs intervention", .{});
    try stopIfLanded(r);
    swap.clearLandedStop();
    for (r.list("modules_plan")) |m| {
        const live = s(pyfmt.get(m, "live_software"));
        const retired = s(pyfmt.get(m, "retired"));
        if (live.len > 0 and retired.len > 0) {
            try refuseStaleBeforeRecovery(r, live, retired);
            try recoverPair(r, live, retired);
        }
    }
    try refuseStaleLive(r);
    try validatePublicationSet(r);
    try checkInterfaces(r);
    const run_id = r.str("run_id");
    for (r.list("modules_plan")) |m| {
        try prepareBackup(r, m);
        try prepareSwapSource(r, m, run_id);
    }
    try r.save("journal.prepared");
    r.set("state", Py.s("publishing"));
    try r.save("journal.publishing");
    publishSteps(r) catch |err| {
        if (err == error.NeedsIntervention and (swap.landedStop() or landedStopped(r))) return err;
        const first = r.why;
        const kind_err = err;
        removeCreatedLinks(r) catch {
            return r.intervene("publish failed and the old live tree could not be restored: {s}", .{r.why});
        };
        normalizeBaseline(r) catch {
            return r.intervene("publish failed and the old live tree could not be restored: {s}", .{r.why});
        };
        r.set("state", Py.s("built"));
        r.set("message", Py.s("publish interrupted; old live tree restored"));
        // As in Python, a failure to record the restore replaces the error.
        try r.saveRestore("journal.restored");
        r.why = first;
        return kind_err;
    };
    _ = a;
}

/// The tree a link at `live` led to when the plan was made, as an absolute
/// path: the recorded link text, resolved against the directory of `live`.
fn recordedProvider(a: Allocator, live: []const u8, link_text: []const u8) []const u8 {
    if (link_text.len > 0 and link_text[0] == '/') return admin.abspath(a, link_text);
    const joined = std.fs.path.join(a, &.{ std.fs.path.dirname(live) orelse "/", link_text }) catch return link_text;
    return admin.abspath(a, joined);
}

/// Set the exported interface of the provider a forwarder link leads to
/// against the one of the generation that will replace it, before any
/// directory moves. A difference refuses the run unless --allow-abi-change is
/// given; with it, the journal keeps the findings.
fn checkInterfaces(r: *R) E!void {
    const a = r.a;
    for (r.list("modules_plan"), 0..) |m, i| {
        if (!linkMode(m)) continue;
        const old = recordedProvider(a, s(pyfmt.get(m, "live_software")), s(pyfmt.get(m, "old_link_target")));
        const staged = s(pyfmt.get(m, "staged"));
        const generation = if (isKind(staged, "dir")) staged else s(pyfmt.get(m, "retired"));
        const report = try abi_mod.compare(a, old, generation);
        const found = try abi_mod.lines(a, report, old, generation);
        for (report.notes) |n| log("note: {s}", .{n});
        if (found.len == 0 and report.notes.len == 0) continue;
        if (!r.spec.allow_abi_change) {
            var parts: std.ArrayList([]const u8) = .empty;
            try parts.appendSlice(a, found);
            for (report.notes) |n| try parts.append(a, try a.print("note: {s}", .{n}));
            const listed = try std.mem.join(a, "; ", parts.items);
            return r.refuse("the interface of the generation {s} differs from the one of {s}: {s}; pass --allow-abi-change to take over anyway", .{ generation, old, listed });
        }
        for (found) |line| log("warning: {s}", .{line});
        r.setItem("modules_plan", i, "abi_override", .{ .bool = true });
        r.setItem("modules_plan", i, "abi_findings", try abi_mod.toPy(a, report));
    }
}

/// Record the old and the new target of a take over and the digests of the
/// library files of both, as `forward` records them.
fn recordTakeOver(r: *R, i: usize, m: Py) E!void {
    const a = r.a;
    const old = recordedProvider(a, s(pyfmt.get(m, "live_software")), s(pyfmt.get(m, "old_link_target")));
    const new = s(pyfmt.get(m, "retired"));
    r.setItem("modules_plan", i, "old_target", Py.s(old));
    r.setItem("modules_plan", i, "new_target", Py.s(new));
    r.setItem("modules_plan", i, "old_libs", try soname.digestsPy(a, try soname.digests(a, old)));
    r.setItem("modules_plan", i, "new_libs", try soname.digestsPy(a, try soname.digests(a, new)));
}

fn publishSteps(r: *R) E!void {
    const a = r.a;
    try normalizeBaseline(r);
    for (r.list("modules_plan"), 0..) |m, i| {
        const rel = s(pyfmt.get(m, "rel"));
        const method = if (linkMode(m)) blk: {
            try recordTakeOver(r, i, m);
            try retargetLive(r, s(pyfmt.get(m, "live_software")), s(pyfmt.get(m, "retired")), try a.print("swap:{s}", .{rel}));
            break :blk "link-retarget";
        } else try swapPair(r, s(pyfmt.get(m, "live_software")), s(pyfmt.get(m, "retired")), r.faults(), try a.print("swap:{s}", .{rel}));
        r.setItem("modules_plan", i, "status", Py.s("swapped"));
        r.setItem("modules_plan", i, "swap_method", Py.s(method));
        r.setItem("modules_plan", i, "published_at", .{ .float = now() });
        log("swapped {s} ({s})", .{ rel, method });
        try r.save(try a.print("journal.swap:{s}", .{rel}));
    }
    for (r.list("modules_plan"), 0..) |m, i| {
        const rel = s(pyfmt.get(m, "rel"));
        try writeNewModule(r, m, r.faults());
        r.setItem("modules_plan", i, "status", Py.s("published"));
        log("published module {s}", .{rel});
        try r.save(try a.print("journal.module:{s}", .{rel}));
    }
    try createLinks(r, r.faults());
    r.set("state", Py.s("complete"));
    r.set("completed_at", .{ .float = now() });
    r.set("message", Py.s("published"));
    try r.save("journal.complete");
}

// ---- preparation and the run as a whole ------------------------------------

fn preparationFailure(r: *R, message: []const u8, code: u8) E!u8 {
    r.set("message", Py.s(message));
    r.set("prepare_returncode", .{ .int = code });
    r.set("updated_at", .{ .float = now() });
    try r.save("journal.prepare_failed");
    log("{s}", .{message});
    return code;
}

fn preparePublication(r: *R) E!u8 {
    const a = r.a;
    const exe = r.spec.prepare_executable orelse return 0;
    if (exe.len == 0 or pyfmt.truthy(r.get("prepare_complete"))) return 0;
    const context_path = try std.fs.path.join(a, &.{ runDir(a, r.spec.state_root, r.str("run_id")), "prepare-context.json" });
    var mods: std.ArrayList(Py) = .empty;
    for (r.list("modules_plan")) |m| {
        var entries: std.ArrayList(Py.Entry) = .empty;
        for ([_][]const u8{ "rel", "staged", "live_software", "retired", "live_module", "prepared" }) |k| try entries.append(a, .{ .key = k, .value = pyfmt.get(m, k) orelse .null });
        try entries.append(a, .{ .key = "generation", .value = pyfmt.get(m, "staged") orelse .null });
        try mods.append(a, .{ .dict = entries.items });
    }
    const context = Py{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "run_id", .value = Py.s(r.str("run_id")) },
        .{ .key = "publication", .value = Py.s("directory-swap") },
        .{ .key = "generation_root", .value = Py.s(r.str("generation_root")) },
        .{ .key = "state_root", .value = Py.s(r.spec.state_root) },
        .{ .key = "live_software", .value = Py.s(r.spec.software) },
        .{ .key = "live_modules", .value = Py.s(r.spec.modules) },
        .{ .key = "stage_software", .value = Py.s(r.str("stage_software")) },
        .{ .key = "stage_modules", .value = Py.s(r.str("stage_modules")) },
        .{ .key = "modules", .value = .{ .list = mods.items } },
    }) };
    try write(r, context_path, try a.print("{s}\n", .{try json.dumps(a, context, 2, true)}), "prepare.context", null, r.faults());
    log("preparing publication permissions: {s} {s}", .{ exe, context_path });
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(a, exe);
    try argv.appendSlice(a, r.spec.prepare_args);
    try argv.append(a, context_path);
    const rc = builders.runCommand(a, exe, argv.items, r.env.envp, r.faults(), "prepare.invoke") catch |err| {
        if (err == error.Refused) return r.refuse("external commands require /proc to confirm their process group stopped", .{});
        if (builders.injected_at) |st| return preparationFailure(r, try a.print("publication preparation failed: [Errno 5] injected failure at {s}", .{st}), 2);
        const e: linux.E = if (err == error.ExecFailed) builders.exec_errno else .NOENT;
        return preparationFailure(r, try a.print("publication preparation failed: [Errno {d}] {s}: '{s}'", .{ @backingInt(e), builders.strerror(e), exe }), 2);
    };
    r.set("prepare_returncode", .{ .int = rc });
    if (rc != 0) return preparationFailure(r, try a.print("publication preparation exited {d}; the live directory was not swapped", .{rc}), rc);
    for (r.list("modules_plan")) |m| {
        if (!installComplete(a, s(pyfmt.get(m, "staged"))))
            return preparationFailure(r, try a.print("publication preparation left {s} incomplete at {s}; the live directory was not swapped", .{ s(pyfmt.get(m, "rel")), s(pyfmt.get(m, "staged")) }), 2);
    }
    validatePublicationSet(r) catch |err| switch (err) {
        error.Refused, error.NeedsIntervention => return preparationFailure(r, r.why, 2),
        else => |e| return e,
    };
    r.set("message", Py.s(""));
    r.set("prepare_complete", .{ .bool = true });
    try r.save("journal.prepared");
    return 0;
}

fn failRun(r: *R, message: []const u8, code: u8) E!Result {
    const recorded = recordStagedPaths(r);
    r.set("state", Py.s("failed"));
    r.set("message", Py.s(message));
    r.set("updated_at", .{ .float = now() });
    try r.save("journal.failed");
    log("{s}", .{message});
    recorded catch |err| switch (err) {
        error.Refused => log("{s}", .{r.str("stage_scan_error")}),
        else => |e| return e,
    };
    return .{ .code = code, .message = message };
}

/// _publisher: the ledger configuration a journal recorded, checked against
/// the file it came from; null without a ledger.
fn publisher(r: *R) E!?Py {
    const path = r.str("ledger_config");
    if (path.len == 0) return null;
    const policy = r.get("ledger_policy");
    if (policy == null or policy.? == .null) return r.refuse("ledger policy is missing from the journal; inspect the publication before resuming", .{});
    var why: []const u8 = "";
    const now_config = publish_mod.loadConfig(r.a, path, &why) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => r.refuse("{s}", .{why}),
    };
    if (!publish_mod.sameValue(r.a, now_config, policy.?)) return r.refuse("ledger policy changed; restore the recorded configuration before resuming", .{});
    return policy.?;
}

/// _record: queue records in the outbox of the journal's run under the
/// caller's state root, and deliver what is queued.
fn record(r: *R, config: Py, recs_in: []const Py, step: ?[]const u8) E![]const Py {
    const rdir = runDir(r.a, r.spec.state_root, r.str("run_id"));
    var why: []const u8 = "";
    if (recs_in.len > 0) publish_mod.enqueue(r.a, rdir, recs_in, r.faults(), step.?, &why) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NeedsIntervention => r.intervene("{s}", .{why}),
        error.Refused => r.refuse("{s}", .{why}),
    };
    return publish_mod.deliver(r.a, r.env.envp, rdir, config, r.faults(), &why) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NeedsIntervention => r.intervene("{s}", .{why}),
        error.Refused => r.refuse("{s}", .{why}),
    };
}

fn records(r: *R, config: Py, stage: []const u8, corrects: ?*const publish_mod.Corrects) E![]const Py {
    var why: []const u8 = "";
    return publish_mod.publicationRecords(r.a, config, r.journal, stage, now(), corrects, &why) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => r.refuse("{s}", .{why}),
    };
}

fn required(config: Py) bool {
    return pyfmt.truthy(pyfmt.get(config, "required"));
}

/// _record_finished: deliver the finished records, then print the message
/// once, with what is left.
fn recordFinished(r: *R, config: ?Py, message: []const u8) E!Result {
    if (config) |c| {
        const left = try record(r, c, try records(r, c, "finished", null), "outbox.finished");
        if (left.len > 0) {
            const m = try r.a.print("{s}; {s}", .{ message, publish_mod.pendingMessage(r.a, left, "run resume") });
            log("{s}", .{m});
            return .{ .code = publish_mod.pending_exit, .message = m };
        }
    }
    log("{s}", .{message});
    return .{ .code = 0, .message = message };
}

/// _publish_recorded: swap only after a required ledger acknowledged every
/// started record.
/// Each module's staged tree: at its stage name, or at its hidden name
/// after a restored publish.
fn verifyTrees(r: *R) E![]const []const u8 {
    var trees: std.ArrayList([]const u8) = .empty;
    for (r.list("modules_plan")) |m| {
        const staged = s(pyfmt.get(m, "staged"));
        const retired = s(pyfmt.get(m, "retired"));
        const owner = if (isKind(retired, "dir")) treeRunId(r.a, retired) else null;
        if (isKind(staged, "dir")) {
            try trees.append(r.a, admin.abspath(r.a, staged));
        } else if (owner != null and std.mem.eql(u8, owner.?, r.str("run_id"))) {
            try trees.append(r.a, admin.abspath(r.a, retired));
        } else {
            return r.refuse("the staged tree of {s} is missing: {s}", .{ s(pyfmt.get(m, "rel")), staged });
        }
    }
    return trees.items;
}

/// Check the stage, write verify.json beside the journal, and return the
/// record the journal keeps.
fn verifyStage(r: *R, faults: atomic.Faults) E!Py {
    const a = r.a;
    const trees = try verifyTrees(r);
    const outcome = verify_mod.check(a, r.env, r.journal, trees, r.str("prepare_executable").len != 0);
    const at = now();
    const path = try std.fs.path.join(a, &.{ runDir(a, r.spec.state_root, r.str("run_id")), verify_mod.report_name });
    const rep = verify_mod.report(a, r.str("run_id"), outcome, at, path);
    try write(r, path, rep.text, "verify.report", null, faults);
    verify_mod.logReport(a, r.str("run_id"), outcome, path);
    return rep.record;
}

/// Whether the stage may be published: it passes verify, or --force
/// overrides a failure.
fn verifyGate(r: *R) E!bool {
    const verified = try verifyStage(r, r.faults());
    const failed = !std.mem.eql(u8, s(pyfmt.get(verified, "result")), "pass");
    r.set("verify", dictSet(r.a, verified, "forced", .{ .bool = failed and r.spec.force }));
    r.set("updated_at", pyfmt.get(verified, "at").?);
    const message = if (failed and !r.spec.force)
        try r.a.print("verify failed; the live directory was not swapped. Fix the stage and resume {s}, or resume it with --force to publish it anyway", .{r.str("run_id")})
    else
        "";
    r.set("message", Py.s(message));
    try r.save("journal.verified");
    if (failed) {
        if (r.spec.force) log("verify failed; publishing run {s} anyway (--force)", .{r.str("run_id")}) else log("{s}", .{message});
    }
    return !failed or r.spec.force;
}

/// verify: check a built run's stage and record the result; nothing is
/// published. 0 when it passes, 1 when it fails.
pub fn verifyCommand(r: *R) E!u8 {
    const verified = try verifyStage(r, r.faults());
    r.set("verify", verified);
    try r.save("journal.verified");
    return if (std.mem.eql(u8, s(pyfmt.get(verified, "result")), "pass")) 0 else 1;
}

/// Without a --prepare program nothing states the access that the site
/// intends for the new tree, so the live tree's is the limit: a staged tree
/// that would open the installation further is refused before a ledger
/// record or a directory moves, whether or not the run verifies its stage.
/// A module that has no live directory, or whose live directory this run
/// already put there, has nothing to compare.
fn refuseOpenerAccess(r: *R) E!void {
    const a = r.a;
    if (r.str("prepare_executable").len != 0) return;
    for (r.list("modules_plan")) |m| {
        if (linkMode(m)) continue;
        const live = s(pyfmt.get(m, "live_software"));
        if (!isKind(live, "dir")) continue;
        const run_id = r.str("run_id");
        if (treeRunId(a, live)) |id| if (std.mem.eql(u8, id, run_id)) continue;
        const staged = s(pyfmt.get(m, "staged"));
        const tree = if (isKind(staged, "dir")) staged else s(pyfmt.get(m, "retired"));
        if (!isKind(tree, "dir")) continue;
        const rel = s(pyfmt.get(m, "rel"));
        const mine = verify_mod.topAccess(a, tree) catch |err| return r.refuse("cannot read access metadata: {s}", .{main_mod.osError(a, err, tree)});
        const theirs = verify_mod.topAccess(a, live) catch |err| return r.refuse("cannot read access metadata: {s}", .{main_mod.osError(a, err, live)});
        if (verify_mod.opens(a, mine, theirs)) |why|
            return r.refuse("refusing to publish {s}: {s}. Give the staged tree {s} the access of the live tree {s}, or set the intended access with --prepare", .{ rel, why, tree, live });
    }
}

fn publishRecorded(r: *R) E!Result {
    try requirePublicationFields(r);
    const rc = try preparePublication(r);
    if (rc != 0) return .{ .code = rc, .message = r.str("message") };
    const gated = std.mem.eql(u8, r.str("state"), "built") and pyfmt.truthy(r.get("verify_before_swap"));
    if (gated and !try verifyGate(r)) return .{ .code = 2, .message = r.str("message") };
    try refuseOpenerAccess(r);
    const config = try publisher(r);
    if (config) |c| {
        try validatePublicationSet(r);
        const left = try record(r, c, try records(r, c, "started", null), "outbox.started");
        if (left.len > 0 and required(c)) {
            const m = try r.a.print("the live directory was not swapped: {s}", .{publish_mod.pendingMessage(r.a, left, "run resume")});
            r.set("message", Py.s(m));
            try r.save("journal.ledger_pending");
            log("{s}", .{m});
            return .{ .code = publish_mod.pending_exit, .message = m };
        }
    }
    try publish(r);
    const message = try r.a.print("run {s} published {d} module(s)", .{ r.str("run_id"), r.list("modules_plan").len });
    return recordFinished(r, config, message);
}

fn runLocked(r: *R, fresh_build: bool) E!Result {
    if (fresh_build) {
        const rc = try build(r);
        if (rc != 0) return failRun(r, try r.a.print("eb exited {d}; live modules were not changed", .{rc}), rc);
        enforceManifest(r) catch |err| switch (err) {
            error.Refused => return failRun(r, r.why, 2),
            else => |e| return e,
        };
        plan(r) catch |err| switch (err) {
            error.Refused => return failRun(r, r.why, 2),
            else => |e| return e,
        };
        // After the module walk that refuses an unreadable tree. A scan
        // error stays on the journal for resume, and this run has already
        // named the modules it will publish.
        recordStagedPaths(r) catch |err| switch (err) {
            error.Refused => {},
            else => |e| return e,
        };
        r.set("state", Py.s("built"));
        r.set("updated_at", .{ .float = now() });
        try r.save("journal.built");
    }
    return publishRecorded(r);
}

fn lockRoot(r: *R) E!state.RootLock {
    const ms: ?u32 = if (r.spec.lock_timeout) |t| @intFromFloat(@min(@max(t, 0) * 1000, 4.0e9)) else null;
    var detail: []const u8 = r.spec.state_root;
    return rootlock.acquire(r.a, r.spec.state_root, ms, &detail) catch |err| switch (err) {
        error.Busy => r.refuse("another eb-staged-rebuild holds the lock at {s}", .{rootlock.joinPath(r.a, r.spec.state_root, ".lock")}),
        error.NotPrivate => r.refuse("record lock requires a private regular file: {s}", .{rootlock.joinPath(r.a, r.spec.state_root, ".lock.posix")}),
        error.Gate => r.refuse("lock file must be a private regular file: {s}", .{rootlock.joinPath(r.a, r.spec.state_root, ".lock")}),
        error.Unsafe => r.refuse("state root is unsafe: {s} is a symlink", .{detail}),
        else => r.refuse("{s}", .{main_mod.osError(r.a, err, r.spec.state_root)}),
    };
}

pub const StatFs = extern struct {
    fs_type: isize,
    block_size: isize,
    blocks: isize,
    blocks_free: isize,
    blocks_available: isize,
    files: isize,
    files_free: isize,
    fs_id: [2]i32,
    name_length: isize,
    fragment_size: isize,
    flags: isize,
    spare: [4]isize,
};

fn availableBytes(info: StatFs) u128 {
    const blocks: u128 = if (info.blocks_available > 0) @intCast(info.blocks_available) else 0;
    const unit: u128 = if (info.fragment_size > 0)
        @intCast(info.fragment_size)
    else if (info.block_size > 0)
        @intCast(info.block_size)
    else
        0;
    return blocks * unit;
}

/// The refusal `--min-free-bytes` would print, or null when `path` has room.
/// `path` must already exist. The dry run passes the nearest existing
/// ancestor so it can answer without creating the state root.
pub fn freeSpaceRefusal(a: Allocator, path: []const u8, minimum: u128) ?[]const u8 {
    var path_buf: [sys.path_max:0]u8 = undefined;
    const zpath = sys.z(&path_buf, path) catch
        return a.print("path is too long: {s}", .{path}) catch "path is too long";
    var info: StatFs = undefined;
    const result = linux.syscall2(.statfs, @intFromPtr(zpath.ptr), @intFromPtr(&info));
    if (linux.errno(result) != .SUCCESS)
        return a.print("cannot inspect free space on {s}", .{path}) catch "cannot inspect free space";
    const available = availableBytes(info);
    if (available < minimum)
        return a.print(
            "generation filesystem has {d} bytes available; --min-free-bytes requires {d}",
            .{ available, minimum },
        ) catch "generation filesystem is short";
    return null;
}

fn checkFreeSpace(r: *R) E!void {
    const minimum = r.spec.min_free_bytes orelse return;
    if (freeSpaceRefusal(r.a, r.spec.state_root, minimum)) |msg|
        return r.refuse("{s}", .{msg});
}

/// run without --dry-run.
pub fn run(r: *R, probes: Py, ledger_policy: Py) E!Result {
    const a = r.a;
    if (std.mem.eql(u8, r.spec.backend, "bwrap") and !usable(probes, "bwrap")) {
        const b = pyfmt.get(probes, "bwrap") orelse Py{ .dict = &.{} };
        const reason = if (pyfmt.truthy(pyfmt.get(b, "reason"))) s(pyfmt.get(b, "reason")) else "bwrap is not usable";
        return r.refuse("{s}; refusing to rebuild in place", .{reason});
    }
    if (std.mem.eql(u8, r.spec.backend, "userns") and !usable(probes, "userns_sandbox")) {
        const u = pyfmt.get(probes, "userns_sandbox") orelse Py{ .dict = &.{} };
        const reason = if (pyfmt.truthy(pyfmt.get(u, "reason"))) s(pyfmt.get(u, "reason")) else "the user-namespace sandbox is not usable";
        return r.refuse("{s}; refusing to run the userns backend", .{reason});
    }
    const policy: Py = ledger_policy;
    const learned = try learnRels(r);
    const rels = learned.rels;
    for (rels) |rel| try guardLiveInstall(r, rel);
    try requireForwarderFor(r, rels);
    const run_id = chooseRunId(a, r.spec);
    const l = try lockRoot(r);
    return released(r, l, startLocked(r, learned, run_id, probes, policy));
}

/// The outcome of a command that held `l`, once `l` is released. After a
/// command that succeeded, a failed release is its error, as the Python
/// tool's `finally: lock.release()` lets the OSError out. After another
/// error the release is dropped, so that error is the one reported.
fn released(r: *R, l: state.RootLock, outcome: E!Result) E!Result {
    const res = outcome catch |err| {
        rootlock.releaseAfterError(l);
        return err;
    };
    if (rootlock.release(l)) |why| return r.osFail("{s}", .{why});
    return res;
}

/// The run id publish will use. A caller that already chose one, including
/// the judge that runs before eb, keeps it.
pub fn chooseRunId(a: Allocator, spec: engine.Spec) []const u8 {
    if (spec.run_id) |id| if (id.len != 0) return id;
    const base = a.print("{s}-{d}", .{ nowStampRunId(a), linux.getpid() }) catch oom();
    var run_id = base;
    var n: usize = 0;
    while (true) {
        if (fsx.statAt(fsx.cwd, runDir(a, spec.state_root, run_id), true)) |_| {
            n += 1;
            run_id = a.print("{s}-{d}", .{ base, n }) catch oom();
        } else |err| switch (err) {
            error.NotFound => break,
            else => main_mod.refuse("{s}", .{main_mod.osError(a, err, runDir(a, spec.state_root, run_id))}),
        }
    }
    return run_id;
}

/// Judge the generation `run_id` names before probeAll or learnRels. An
/// absent generation is allowed. `why` receives the refusal text.
pub fn judgeKnownGeneration(a: Allocator, env: probe.Env, spec: engine.Spec, run_id: []const u8, why: *[]const u8) E!void {
    const gen = admin.abspath(a, std.fs.path.join(a, &.{ spec.state_root, "generations", run_id }) catch oom());
    var spec_now = spec;
    spec_now.run_id = run_id;
    const entries = a.dupe(Py.Entry, &.{
        .{ .key = "generation_root", .value = Py.s(gen) },
        .{ .key = "run_id", .value = Py.s(run_id) },
        .{ .key = "backend", .value = Py.s(spec.backend) },
        .{ .key = "software", .value = Py.s(spec.software) },
        .{ .key = "modules", .value = Py.s(spec.modules) },
        .{ .key = "state_root", .value = Py.s(spec.state_root) },
        .{ .key = "module_rels", .value = pyList(a, spec.module_rels) },
        .{ .key = "modules_plan", .value = .{ .list = &.{} } },
    }) catch return error.OutOfMemory;
    var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    var judged: R = .{
        .a = a,
        .env = env,
        .ctx = &ctx,
        .spec = spec_now,
        .journal = .{ .dict = entries },
    };
    guardRecordedStage(&judged) catch |err| {
        why.* = judged.why;
        return err;
    };
}

/// run under the state root's lock: write the new journal, then build and
/// publish.
fn startLocked(r: *R, learned: Learned, run_id: []const u8, probes: Py, policy: Py) E!Result {
    const a = r.a;
    const rels = learned.rels;
    try checkStageFilesystem(r, rels);
    try checkFreeSpace(r);
    r.path = try std.fs.path.join(a, &.{ runDir(a, r.spec.state_root, run_id), "journal.json" });
    if (fsx.statAt(fsx.cwd, r.path, true)) |_| {
        return r.refuse("run {s} already exists; resume it or choose another --run-id", .{run_id});
    } else |err| switch (err) {
        error.NotFound => {},
        else => return r.osFail("{s}", .{main_mod.osError(a, err, r.path)}),
    }
    const t = now();
    var manifests: std.ArrayList(Py.Entry) = .empty;
    if (!r.spec.skip_live_check) for (rels) |rel| {
        const snap = livecheck.snapshot(a, try std.fs.path.join(a, &.{ r.spec.software, rel })) catch return r.refuse("cannot snapshot {s}", .{rel});
        try manifests.append(a, .{ .key = rel, .value = snap });
    };
    const gen = admin.abspath(a, try std.fs.path.join(a, &.{ r.spec.state_root, "generations", run_id }));
    var j_entries: std.ArrayList(Py.Entry) = .empty;
    try j_entries.appendSlice(a, &.{
        .{ .key = "schema", .value = .{ .int = 2 } },
        .{ .key = "run_id", .value = Py.s(run_id) },
        .{ .key = "state", .value = Py.s("created") },
        .{ .key = "backend", .value = Py.s(r.spec.backend) },
        .{ .key = "software", .value = Py.s(admin.abspath(a, r.spec.software)) },
        .{ .key = "modules", .value = Py.s(admin.abspath(a, r.spec.modules)) },
        .{ .key = "state_root", .value = Py.s(admin.abspath(a, r.spec.state_root)) },
        .{ .key = "generation_root", .value = Py.s(gen) },
        .{ .key = "eb_args", .value = pyList(a, r.spec.eb_args) },
        .{ .key = "eb_executable", .value = Py.s(r.spec.eb_executable) },
        .{ .key = "grace_hours", .value = .{ .float = r.spec.grace_hours } },
        .{ .key = "skip_live_check", .value = .{ .bool = r.spec.skip_live_check } },
        .{ .key = "require_exchange", .value = .{ .bool = r.spec.require_exchange } },
        .{ .key = "prepare_executable", .value = Py.opt(r.spec.prepare_executable) },
        .{ .key = "ledger_config", .value = Py.opt(r.spec.ledger_config) },
        .{ .key = "ledger_policy", .value = policy },
        .{ .key = "prepare_complete", .value = .{ .bool = false } },
        .{ .key = "prepare_returncode", .value = .null },
        .{ .key = "publication", .value = Py.s("directory-swap") },
        .{ .key = "module_rels", .value = pyList(a, rels) },
        .{ .key = "mount_points", .value = pyList(a, try mountPoints(r, learned.left_out)) },
        .{ .key = "created_at", .value = .{ .float = t } },
        .{ .key = "updated_at", .value = .{ .float = t } },
        .{ .key = "manifests", .value = .{ .dict = manifests.items } },
        .{ .key = "probes", .value = probes },
        .{ .key = "modules_plan", .value = .{ .list = &.{} } },
        .{ .key = "links_plan", .value = .{ .list = &.{} } },
        .{ .key = "message", .value = Py.s("") },
        .{ .key = "eb_returncode", .value = .null },
        .{ .key = "eb_command", .value = .null },
        .{ .key = "retired_at", .value = .null },
        .{ .key = "generation_removed_at", .value = .null },
    });
    if (r.spec.build_dir) |bd| try j_entries.append(a, .{ .key = "build_dir", .value = Py.s(admin.abspath(a, bd)) });
    if (r.spec.end_condition.len > 0) try j_entries.append(a, .{ .key = "end_condition", .value = Py.s(r.spec.end_condition) });
    if (r.spec.allow_abi_change) try j_entries.append(a, .{ .key = "allow_abi_change", .value = .{ .bool = true } });
    // A resumed run calls the preparation program with the same argv.
    if (r.spec.prepare_args.len > 0) try j_entries.append(a, .{ .key = "prepare_args", .value = pyList(a, r.spec.prepare_args) });
    r.journal = .{ .dict = j_entries.items };
    try guardRecordedStage(r);
    admin.makeRunDir(a, r.spec.state_root, run_id) catch |err| return r.refuse("{s}", .{main_mod.osError(a, err, r.spec.state_root)});
    if (r.spec.verify) {
        r.set("verify_before_swap", .{ .bool = true });
        r.set("verify_context", verify_mod.context(a, r.spec.eb_args, r.env));
        r.set("verify", .null);
    }
    try r.save("journal.created");
    log("run {s} backend {s} generation {s}", .{ run_id, r.spec.backend, gen });
    return runLocked(r, true);
}

fn usable(probes: Py, key: []const u8) bool {
    const x = pyfmt.get(probes, key) orelse return false;
    return pyfmt.truthy(pyfmt.get(x, "usable"));
}

/// The spec a journal records, for resume, under the caller's state root
/// and run id.
fn specFromJournal(a: Allocator, state_root: []const u8, run_id: []const u8, j: Py, lock_timeout: ?f64) engine.Spec {
    var rels: std.ArrayList([]const u8) = .empty;
    if (pyfmt.get(j, "module_rels")) |v| if (v == .list) for (v.list) |x| if (x == .str) rels.append(a, x.str) catch oom();
    var args: std.ArrayList([]const u8) = .empty;
    if (pyfmt.get(j, "eb_args")) |v| if (v == .list) for (v.list) |x| if (x == .str) args.append(a, x.str) catch oom();
    var prepare_args: std.ArrayList([]const u8) = .empty;
    if (pyfmt.get(j, "prepare_args")) |v| if (v == .list) for (v.list) |x| if (x == .str) prepare_args.append(a, x.str) catch oom();
    const grace = pyfmt.get(j, "grace_hours");
    return .{
        .software = s(pyfmt.get(j, "software")),
        .modules = s(pyfmt.get(j, "modules")),
        .state_root = state_root,
        .eb_args = args.items,
        .backend = s(pyfmt.get(j, "backend")),
        .grace_hours = if (grace) |g| switch (g) {
            .float => |f| if (f != 0) f else admin.default_grace_hours,
            .int => |n| if (n != 0) @floatFromInt(n) else admin.default_grace_hours,
            else => admin.default_grace_hours,
        } else admin.default_grace_hours,
        .module_rels = rels.items,
        .eb_executable = if (s(pyfmt.get(j, "eb_executable")).len > 0) s(pyfmt.get(j, "eb_executable")) else "eb",
        .run_id = run_id,
        .skip_live_check = pyfmt.truthy(pyfmt.get(j, "skip_live_check")),
        .require_exchange = pyfmt.truthy(pyfmt.get(j, "require_exchange")),
        .lock_timeout = lock_timeout,
        .prepare_executable = if (pyfmt.get(j, "prepare_executable")) |p| (if (p == .str) p.str else null) else null,
        .prepare_args = prepare_args.items,
        .ledger_config = if (pyfmt.get(j, "ledger_config")) |p| (if (p == .str and p.str.len > 0) p.str else null) else null,
        .build_dir = if (pyfmt.get(j, "build_dir")) |p| (if (p == .str and p.str.len > 0) p.str else null) else null,
        .end_condition = s(pyfmt.get(j, "end_condition")),
        .allow_abi_change = pyfmt.truthy(pyfmt.get(j, "allow_abi_change")),
    };
}

/// resume: finish or undo the run the journal names, as its state says,
/// under the state root's lock. A run started with --verify, or resumed
/// with `verify`, has its stage checked before the swap; the journal keeps
/// that, with the directories the checks judge the stage against, so a
/// later resume checks it the same way. With `force` as well, a stage that
/// fails is published anyway, and the journal records that it was forced.
pub fn resumeRun(a: Allocator, env: probe.Env, ctx: *admin.Ctx, state_root: []const u8, run_id: []const u8, lock_timeout: ?f64, verify: bool, force: bool) E!Result {
    const loaded = admin.loadRunJournal(a, state_root, run_id);
    const path = loaded.path;
    const j = loaded.journal;
    if (std.mem.eql(u8, s(pyfmt.get(j, "kind")), "retire")) main_mod.refuse("run {s} is a retire record; rollback restores the module file", .{run_id});
    if (std.mem.eql(u8, s(pyfmt.get(j, "kind")), "forward")) main_mod.refuse("run {s} is a forward record; run forward again with the same arguments to finish it, or roll it back", .{run_id});
    var r: R = .{ .a = a, .env = env, .ctx = ctx, .spec = specFromJournal(a, state_root, run_id, j, lock_timeout), .path = path };
    r.spec.force = force;
    defer main_mod.last_why = r.why;
    engine.checkRoots(a, r.spec);
    const l = try lockRoot(&r);
    return released(&r, l, resumeLocked(&r, run_id, verify, force));
}

/// resume under the state root's lock, from the journal as it is once the
/// lock is held.
fn resumeLocked(r: *R, run_id: []const u8, verify: bool, force: bool) E!Result {
    const a = r.a;
    const env = r.env;
    const state_root = r.spec.state_root;
    const j = admin.loadRunJournal(a, state_root, run_id).journal;
    r.journal = j;
    try stopIfLanded(r);
    const state_name = r.str("state");
    const gated = pyfmt.truthy(r.get("verify_before_swap"));
    if (force and !(verify or gated)) return r.refuse("--force needs --verify; run {s} does not check its stage before the swap", .{run_id});
    // Before any judgment of the generation. A complete run stays complete
    // when its module tree holds a file symlink.
    if (std.mem.eql(u8, state_name, "complete")) {
        for (r.list("modules_plan")) |m| {
            if (std.mem.eql(u8, s(pyfmt.get(m, "status")), "restoring")) {
                return r.refuse("run {s} has an interrupted rollback; run rollback again", .{run_id});
            }
        }
        const m = try a.print("run {s} is already complete", .{run_id});
        return recordFinished(r, try publisher(r), m);
    }
    // A scan that could not name every staged path must not rebuild.
    if ((std.mem.eql(u8, state_name, "created") or std.mem.eql(u8, state_name, "building") or std.mem.eql(u8, state_name, "failed")) and r.str("stage_scan_error").len != 0)
        return r.refuse("{s}", .{r.str("stage_scan_error")});
    // Before a journal save, a log line, or eb. Only an absent path may rebuild.
    try guardRecordedStage(r);
    if ((verify or gated) and (std.mem.eql(u8, state_name, "built") or std.mem.eql(u8, state_name, "publishing"))) admin.requireStageModules(env, j);
    if (verify and !gated) for ([_][]const u8{ "created", "building", "failed", "built" }) |unpublished| {
        if (!std.mem.eql(u8, state_name, unpublished)) continue;
        r.set("verify_before_swap", .{ .bool = true });
        r.set("verify_context", verify_mod.context(a, r.spec.eb_args, r.env));
        try r.save("journal.verify_before_swap");
        break;
    };
    r.spec.verify = pyfmt.truthy(r.get("verify_before_swap"));
    var published = false;
    for (r.list("modules_plan")) |m| if (std.mem.eql(u8, s(pyfmt.get(m, "status")), "published")) {
        published = true;
    };
    if (std.mem.eql(u8, state_name, "rolled_back")) return r.refuse("run {s} was rolled back; start a new run", .{run_id});
    if (std.mem.eql(u8, state_name, "rolling_back")) return r.refuse("{s}", .{rollingBack(a, j)});
    if (std.mem.eql(u8, state_name, "created") or std.mem.eql(u8, state_name, "building") or std.mem.eql(u8, state_name, "failed")) {
        if (published) return r.intervene("run {s} is {s} but a module was already published", .{ run_id, state_name });
        if (std.mem.eql(u8, r.spec.backend, "bwrap")) {
            const b = probe.probeBwrap(a, env);
            if (!pyfmt.truthy(pyfmt.get(b, "usable"))) {
                const reason = if (pyfmt.truthy(pyfmt.get(b, "reason"))) s(pyfmt.get(b, "reason")) else "bwrap is not usable";
                return r.refuse("{s}; refusing to rebuild in place", .{reason});
            }
        }
        if (std.mem.eql(u8, r.spec.backend, "userns")) {
            const u = probe.probeUsernsSandbox(a, env);
            if (!pyfmt.truthy(pyfmt.get(u, "usable"))) {
                const reason = if (pyfmt.truthy(pyfmt.get(u, "reason"))) s(pyfmt.get(u, "reason")) else "the user-namespace sandbox is not usable";
                return r.refuse("{s}; refusing to run the userns backend", .{reason});
            }
        }
        log("resume {s} from {s}: rebuilding the unpublished generation", .{ run_id, state_name });
        return runLocked(r, true);
    }
    if (std.mem.eql(u8, state_name, "built") or std.mem.eql(u8, state_name, "publishing")) {
        log("resume {s} from {s}: publishing", .{ run_id, state_name });
        return publishRecorded(r);
    }
    return r.intervene("run {s} is in an unknown state {s}", .{ run_id, state_name });
}

/// rollback of a complete run journal, without a ledger.
pub fn rollbackRun(r: *R) E!Result {
    try stopIfLanded(r);
    const a = r.a;
    const run_id = r.str("run_id");
    if (std.mem.eql(u8, r.str("state"), "rolling_back")) return r.refuse("{s}", .{rollingBack(a, r.journal)});
    const config = try publisher(r);
    var finished: publish_mod.Corrects = .empty;
    var started = false;
    if (config) |c| {
        const left = try record(r, c, &.{}, null);
        if (left.len > 0 and required(c)) {
            const m = try a.print("run {s} was not rolled back: {s}", .{ run_id, publish_mod.pendingMessage(a, left, "run rollback again") });
            log("{s}", .{m});
            return .{ .code = publish_mod.pending_exit, .message = m };
        }
        var why: []const u8 = "";
        const data = publish_mod.load(a, runDir(a, r.spec.state_root, run_id), &why) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.NeedsIntervention => r.intervene("{s}", .{why}),
            error.Refused => r.refuse("{s}", .{why}),
        };
        for ((pyfmt.get(data, "events") orelse Py{ .list = &.{} }).list) |ev| {
            const rec = pyfmt.get(ev, "record") orelse continue;
            const stage = s(pyfmt.get(rec, "stage"));
            if (std.mem.eql(u8, stage, "started")) started = true;
            if (std.mem.eql(u8, s(pyfmt.get(ev, "status")), "acknowledged") and !std.mem.eql(u8, s(pyfmt.get(rec, "action")), "correction") and std.mem.eql(u8, stage, "finished")) {
                const mf = s(pyfmt.get(pyfmt.get(rec, "build") orelse Py{ .dict = &.{} }, "module_file"));
                const id = pyfmt.get(pyfmt.get(ev, "receipt") orelse Py{ .dict = &.{} }, "id") orelse .null;
                try finished.put(a, mf, id);
            }
        }
    }
    if (std.mem.eql(u8, r.str("state"), "rolled_back")) {
        var all = true;
        for (r.list("modules_plan")) |m| if (!std.mem.eql(u8, s(pyfmt.get(m, "status")), "restored")) {
            all = false;
        };
        if (all) {
            const m = try a.print("run {s} is already rolled back", .{run_id});
            return recordRollback(r, config, &finished, started, m);
        }
    }
    if (!std.mem.eql(u8, r.str("state"), "complete")) return r.refuse("run {s} is {s}; only a complete run can roll back", .{ run_id, r.str("state") });
    try checkLiveTrees(r);
    if (config) |c| if (finished.count() > 0) {
        const left = try record(r, c, try records(r, c, "started", &finished), "outbox.rollback_started");
        if (left.len > 0 and required(c)) {
            const m = try a.print("run {s} was not rolled back: {s}", .{ run_id, publish_mod.pendingMessage(a, left, "run rollback again") });
            log("{s}", .{m});
            return .{ .code = publish_mod.pending_exit, .message = m };
        }
    };
    rollbackSteps(r) catch |err| {
        if (swap.landedStop() or landedStopped(r)) {
            if (swap.landedStop()) persistLandedStop(r) catch return r.intervene("the run stops for intervention and keeps the landed names", .{});
            return err;
        }
        const first = r.why;
        restorePublished(r) catch return r.intervene("rollback failed and the published tree could not be restored: {s}", .{r.why});
        r.set("state", Py.s("complete"));
        r.set("message", Py.s("rollback interrupted; published tree restored"));
        r.saveRestore("journal.rollback-restored") catch
            return r.intervene("rollback failed and the published tree could not be restored: {s}", .{r.why});
        r.why = first;
        return err;
    };
    const m = try a.print("run {s} rolled back; replacement kept at its retired path", .{run_id});
    return recordRollback(r, config, &finished, started, m);
}

/// _check_live_trees: refuse to roll back a run whose tree is no longer the
/// live one. Each live tree has to be the run's, or the run's tree has to be
/// at its retired name already, where an exchange the journal did not
/// record put it. A later run that replaced the tree is rolled back first.
fn checkLiveTrees(r: *R) E!void {
    const a = r.a;
    const run_id = r.str("run_id");
    for (r.list("modules_plan")) |m| {
        const rel = s(pyfmt.get(m, "rel"));
        const live = s(pyfmt.get(m, "live_software"));
        const retired = s(pyfmt.get(m, "retired"));
        try recoverPair(r, live, retired);
        const live_run = treeRunId(a, live);
        const retired_run = treeRunId(a, retired);
        if (live_run) |other| if (!std.mem.eql(u8, other, run_id)) return r.refuse("run {s} cannot roll back {s}: {s} holds the tree of run {s}; roll back {s} first", .{ run_id, rel, live, other, other });
        if (live_run != null and std.mem.eql(u8, live_run.?, run_id)) continue;
        if (retired_run != null and std.mem.eql(u8, retired_run.?, run_id)) continue;
        if (live_run) |other| return r.refuse("run {s} cannot roll back {s}: {s} holds the tree of run {s}; roll back {s} first", .{ run_id, rel, live, other, other });
        return r.refuse("run {s} cannot roll back {s}: {s} is not the tree it published", .{ run_id, rel, live });
    }
}

/// _record_rollback: finish the correction, or abort a publication that
/// never finished. Then print the message once, with what is left.
fn recordRollback(r: *R, config: ?Py, finished: *const publish_mod.Corrects, started: bool, message: []const u8) E!Result {
    const c = config orelse {
        log("{s}", .{message});
        return .{ .code = 0, .message = message };
    };
    var recs: []const Py = &.{};
    if (finished.count() > 0) {
        recs = try records(r, c, "finished", finished);
    } else if (started) {
        recs = try records(r, c, "aborted", null);
    }
    const left = try record(r, c, recs, "outbox.rollback_finished");
    if (left.len > 0) {
        const m = try r.a.print("{s}; {s}", .{ message, publish_mod.pendingMessage(r.a, left, "run rollback again") });
        log("{s}", .{m});
        return .{ .code = publish_mod.pending_exit, .message = m };
    }
    log("{s}", .{message});
    return .{ .code = 0, .message = message };
}

fn rollbackSteps(r: *R) E!void {
    try stopIfLanded(r);
    const a = r.a;
    // State stays complete until rolled_back. rollback --to records
    // rolling_back and rollback_to itself; a plain rollback must not,
    // or an interrupted one is reported as rolling back to None.
    const mods = r.list("modules_plan");
    var i = mods.len;
    while (i > 0) {
        i -= 1;
        const m = r.list("modules_plan")[i];
        const rel = s(pyfmt.get(m, "rel"));
        const live = s(pyfmt.get(m, "live_software"));
        const retired = s(pyfmt.get(m, "retired"));
        try recoverPair(r, live, retired);
        // A landed exchange that was not flushed is not done. Recording it
        // would leave the journal ahead of the names.
        if (landedStopped(r)) return r.intervene("the run stops for intervention and keeps the landed names", .{});
        // An exchange the journal did not record already put the old tree
        // back: this run's tree is at the retired name.
        const lr = treeRunId(a, live);
        const rr = treeRunId(a, retired);
        const run_id = r.str("run_id");
        const done_already = if (linkMode(m))
            try linkMatches(a, live, s(pyfmt.get(m, "old_link_target")))
        else
            !(lr != null and std.mem.eql(u8, lr.?, run_id)) and (rr != null and std.mem.eql(u8, rr.?, run_id));
        // The status is durable before the directories move, and state stays
        // complete. rollback --to saves rolling_back the same way.
        if (!done_already) {
            r.setItem("modules_plan", i, "status", Py.s("restoring"));
            try r.save(try a.print("journal.restoring:{s}", .{rel}));
        } else if (!linkMode(m)) {
            try clearSwapIntent(r, retired);
        }
        const method = if (done_already)
            (if (s(pyfmt.get(m, "rollback_method")).len > 0) s(pyfmt.get(m, "rollback_method")) else "recovered")
        else if (linkMode(m)) blk: {
            try retargetLive(r, live, s(pyfmt.get(m, "old_link_target")), try a.print("rollback.swap:{s}", .{rel}));
            break :blk "link-retarget";
        } else try swapPair(r, live, retired, r.faults(), try a.print("rollback.swap:{s}", .{rel}));
        r.setItem("modules_plan", i, "status", Py.s("restoring"));
        r.setItem("modules_plan", i, "rollback_method", Py.s(method));
        try r.save(try a.print("journal.rollback-swap:{s}", .{rel}));
    }
    i = mods.len;
    while (i > 0) {
        i -= 1;
        const m = r.list("modules_plan")[i];
        const rel = s(pyfmt.get(m, "rel"));
        try restoreOldModule(r, m, r.faults());
        r.setItem("modules_plan", i, "status", Py.s("restored"));
        log("restored {s}", .{rel});
        try r.save(try a.print("journal.restore:{s}", .{rel}));
    }
    for (r.list("links_plan"), 0..) |l, k| {
        if (!pyfmt.truthy(pyfmt.get(l, "created"))) continue;
        const path = s(pyfmt.get(l, "live_path"));
        if (try linkMatches(a, path, s(pyfmt.get(l, "target")))) {
            try hit(r, r.faults(), try a.print("rollback.unlink:{s}", .{s(pyfmt.get(l, "rel"))}));
            sys.unlinkat(fsx.cwd, path, 0) catch |err| return r.osFail("{s}", .{main_mod.osError(a, err, path)});
        }
        const parent = std.fs.path.dirname(path) orelse ".";
        atomic.fsyncDir(resolveRecordedPrefix(r, parent)) catch |err| return r.osFail("{s}", .{main_mod.osError(a, err, parent)});
        r.setItem("links_plan", k, "created", .{ .bool = false });
        r.setItem("links_plan", k, "status", Py.s("removed"));
    }
    r.set("state", Py.s("rolled_back"));
    r.set("rolled_back_at", .{ .float = now() });
    r.set("message", Py.s("rolled back"));
    try r.save("journal.rolled_back");
}

fn restorePublished(r: *R) E!void {
    try stopIfLanded(r);
    const run_id = r.str("run_id");
    for (r.list("modules_plan"), 0..) |m, i| {
        const live = s(pyfmt.get(m, "live_software"));
        const retired = s(pyfmt.get(m, "retired"));
        try recoverPair(r, live, retired);
        const lr = treeRunId(r.a, live);
        const rr = treeRunId(r.a, retired);
        const live_is = lr != null and std.mem.eql(u8, lr.?, run_id);
        const retired_is = rr != null and std.mem.eql(u8, rr.?, run_id);
        if (linkMode(m)) {
            const published = s(pyfmt.get(m, "new_target"));
            if (published.len != 0) {
                const current = readlinkText(r.a, live) catch return r.osFail("cannot read symbolic link {s}", .{live});
                if (!std.mem.eql(u8, current, published)) try retargetLive(r, live, published, try r.a.print("rollback-recover:{s}", .{s(pyfmt.get(m, "rel"))}));
            }
        } else if (!live_is and retired_is) {
            try clearSwapIntent(r, retired);
            _ = try swapPair(r, live, retired, .{}, try r.a.print("rollback-recover:{s}", .{s(pyfmt.get(m, "rel"))}));
        } else if (!(live_is and !retired_is)) {
            return r.intervene("cannot restore published tree for {s}", .{s(pyfmt.get(m, "rel"))});
        } else {
            try clearSwapIntent(r, retired);
        }
        try writeNewModule(r, m, .{});
        r.setItem("modules_plan", i, "status", Py.s("published"));
    }
    try createLinks(r, .{});
}

/// _rolling_back: the refusal for a run an interrupted rollback --to marked.
/// A missing target is not the string None: only a recorded generation name
/// is a --to resume.
fn rollingBack(a: Allocator, j: Py) []const u8 {
    const to = pyfmt.get(j, "rollback_to");
    if (to == null or to.? != .str or to.?.str.len == 0)
        return a.print("run {s} has an interrupted rollback; run rollback again", .{s(pyfmt.get(j, "run_id"))}) catch oom();
    return a.print("run {s} is rolling back to {s}; run rollback --to {s} to finish", .{ s(pyfmt.get(j, "run_id")), to.?.str, to.?.str }) catch oom();
}

fn pyStr(a: Allocator, v: ?Py) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    pyfmt.str(&out, a, v) catch oom();
    return out.items;
}

/// _when: a recorded time, or null for anything that is not a number.
fn when(v: ?Py) ?f64 {
    const x = v orelse return null;
    return switch (x) {
        .int => |n| @floatFromInt(n),
        .float => |f| f,
        else => null,
    };
}

/// _completed: runs order by completion time, then run id.
fn completedLess(x: Py, y: Py) bool {
    const xw = when(pyfmt.get(x, "completed_at")) orelse 0;
    const yw = when(pyfmt.get(y, "completed_at")) orelse 0;
    if (xw != yw) return xw < yw;
    return json.pyTextLess(s(pyfmt.get(x, "run_id")), s(pyfmt.get(y, "run_id")));
}

fn isRetire(j: Py) bool {
    return admin.eqlStr(pyfmt.get(j, "kind"), "retire") or admin.eqlStr(pyfmt.get(j, "kind"), "forward");
}

/// _newest_complete: the run rollback --latest undoes.
pub fn newestComplete(r: *R) E![]const u8 {
    var best: ?Py = null;
    for (main_mod.runJournals(r.a, r.spec.state_root)) |j| {
        if (isRetire(j) or !admin.eqlStr(pyfmt.get(j, "state"), "complete")) continue;
        if (best == null or completedLess(best.?, j)) best = j;
    }
    const b = best orelse return r.refuse("no complete run to roll back", .{});
    return s(pyfmt.get(b, "run_id"));
}

fn livePaths(a: Allocator, j: Py) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const v = pyfmt.get(j, "modules_plan") orelse return &.{};
    if (v != .list) return &.{};
    for (v.list) |m| out.append(a, admin.abspath(a, s(pyfmt.get(m, "live_software")))) catch oom();
    return out.items;
}

fn holds(items: []const []const u8, x: []const u8) bool {
    for (items) |y| if (std.mem.eql(u8, x, y)) return true;
    return false;
}

fn completedLessCtx(_: void, x: Run, y: Run) bool {
    return completedLess(x.journal, y.journal);
}

/// One run rollback --to undoes: its journal as this pass changes it.
const Run = struct { path: []const u8, journal: Py };

/// _runs_over: the complete runs published after `target` on one of its
/// install paths, and the runs an interrupted rollback --to marked; oldest
/// first.
fn runsOver(r: *R, journals: []const Py, target: Py) E![]Run {
    const a = r.a;
    const gen = s(pyfmt.get(target, "run_id"));
    const ours = livePaths(a, target);
    var chosen: std.ArrayList(Run) = .empty;
    for (journals) |j| {
        if (isRetire(j) or std.mem.eql(u8, s(pyfmt.get(j, "run_id")), gen)) continue;
        const state_name = pyfmt.get(j, "state");
        // A finished rolled_back run stays finished. Only rolling_back is
        // an interrupted --to that the same command must resume.
        const pick = if (admin.eqlStr(state_name, "rolling_back"))
            true
        else if (admin.eqlStr(state_name, "complete") and completedLess(target, j)) blk: {
            for (livePaths(a, j)) |live| if (holds(ours, live)) break :blk true;
            break :blk false;
        } else false;
        if (pick) chosen.append(a, .{ .path = runJournal(a, r.spec.state_root, s(pyfmt.get(j, "run_id"))), .journal = j }) catch oom();
    }
    std.mem.sort(Run, chosen.items, {}, completedLessCtx);
    for (chosen.items) |undo| {
        for (livePaths(a, undo.journal)) |live| for (journals) |later| {
            if (isRetire(later) or !admin.eqlStr(pyfmt.get(later, "state"), "complete")) continue;
            var named = false;
            for (chosen.items) |c| named = named or std.mem.eql(u8, s(pyfmt.get(c.journal, "run_id")), s(pyfmt.get(later, "run_id")));
            if (named or !completedLess(undo.journal, later) or !holds(livePaths(a, later), live)) continue;
            const id = s(pyfmt.get(later, "run_id"));
            return r.refuse("run {s} published {s} after run {s}; roll back run {s} first", .{ id, live, s(pyfmt.get(undo.journal, "run_id")), id });
        };
    }
    return chosen.items;
}

fn runJournal(a: Allocator, state_root: []const u8, run_id: []const u8) []const u8 {
    return std.fs.path.join(a, &.{ state_root, "runs", run_id, "journal.json" }) catch oom();
}

/// A plan entry of one chosen run: indices, so that it is read back after
/// the journal changes.
const Link = struct { run: usize, mod: usize };

fn planItem(runs: []const Run, l: Link) Py {
    return pyfmt.get(runs[l.run].journal, "modules_plan").?.list[l.mod];
}

fn runId(runs: []const Run, l: Link) []const u8 {
    return s(pyfmt.get(runs[l.run].journal, "run_id"));
}

/// generationRetired: the retired path `gen` recorded for `live`, when that path is a sibling of `oldest` and its fallback hold is present.
fn generationRetired(r: *R, gen: []const u8, live: []const u8, oldest: []const u8) ?[]const u8 {
    const a = r.a;
    const loaded = admin.loadRunJournal(a, r.spec.state_root, gen);
    const modules = pyfmt.get(loaded.journal, "modules_plan") orelse return null;
    if (modules != .list) return null;
    const want = admin.abspath(a, live);
    const first = admin.abspath(a, oldest);
    for (modules.list) |m| {
        if (!std.mem.eql(u8, admin.abspath(a, s(pyfmt.get(m, "live_software"))), want)) continue;
        const retired = s(pyfmt.get(m, "retired"));
        if (retired.len == 0) return null;
        const kept = admin.abspath(a, retired);
        if (std.mem.eql(u8, kept, first)) return null;
        const kept_parent = std.fs.path.dirname(kept) orelse return null;
        const first_parent = std.fs.path.dirname(first) orelse return null;
        if (!std.mem.eql(u8, kept_parent, first_parent)) return null;
        const hold = a.print("{s}" ++ swap.fallback_hold_suffix, .{kept}) catch return null;
        const held = kind(hold);
        if (std.mem.eql(u8, held, "missing")) return null;
        return retired;
    }
    return null;
}

/// _rotation_stage: how many runs of `chain` already hold their own tree at
/// their retired path, read from the run markers.
fn rotationStage(r: *R, gen: []const u8, live: []const u8, chain: []const Link, runs: []const Run, ours: bool) E!usize {
    const a = r.a;
    const n = chain.len;
    var i: usize = 0;
    // Recovery reads the chain's newest journal. selectOwners does not
    // change that. A flush that lands is saved on every run that owns the pair.
    if (n != 0) select(r, &runs[chain[n - 1].run]);
    // Recover the target generation's retired path before the newer pairs, so a hold there is not read as two missing names.
    if (n != 0) {
        const first = s(pyfmt.get(planItem(runs, chain[0]), "retired"));
        if (generationRetired(r, gen, live, first)) |kept| {
            const owners = selectOwners(r, runs, first, kept);
            select(r, &runs[chain[n - 1].run]);
            recoverPair(r, first, kept) catch |err| {
                if (err == error.NeedsIntervention) try saveOwnerStop(r, runs, owners);
                return err;
            };
        }
    }
    while (i + 1 < n) : (i += 1) {
        const newer = s(pyfmt.get(planItem(runs, chain[i + 1]), "retired"));
        const older = s(pyfmt.get(planItem(runs, chain[i]), "retired"));
        const owners = selectOwners(r, runs, newer, older);
        select(r, &runs[chain[n - 1].run]);
        recoverPair(r, newer, older) catch |err| {
            if (err == error.NeedsIntervention) try saveOwnerStop(r, runs, owners);
            return err;
        };
    }
    const last = chain[n - 1];
    const last_retired = s(pyfmt.get(planItem(runs, last), "retired"));
    const last_owners = selectOwners(r, runs, live, last_retired);
    select(r, &runs[last.run]);
    recoverPair(r, live, last_retired) catch |err| {
        if (err == error.NeedsIntervention) try saveOwnerStop(r, runs, last_owners);
        return err;
    };
    var kept: std.ArrayList([]const u8) = .empty;
    for (chain) |l| kept.append(a, s(pyfmt.get(planItem(runs, l), "retired"))) catch oom();
    kept.append(a, live) catch oom();
    for (kept.items) |p| {
        const k = kind(p);
        if (!std.mem.eql(u8, k, "dir")) return r.refuse("cannot roll back to {s}: {s} is {s}, not a kept tree", .{ gen, p, k });
    }
    const names = a.alloc([]const u8, n) catch oom();
    const held = a.alloc(?[]const u8, n) catch oom();
    for (chain, 0..) |l, k| {
        names[k] = runId(runs, l);
        held[k] = treeRunId(a, kept.items[k]);
    }
    const live_id = treeRunId(a, live);
    var stage: usize = 0;
    while (stage < n and held[stage] != null and std.mem.eql(u8, held[stage].?, names[stage])) stage += 1;
    var first: ?[]const u8 = live_id;
    var placed = true;
    if (stage < n) {
        first = held[stage];
        placed = live_id != null and std.mem.eql(u8, live_id.?, names[n - 1]);
        for (stage + 1..n) |k| placed = placed and held[k] != null and std.mem.eql(u8, held[k].?, names[k - 1]);
    }
    const named = first != null and holds(names, first.?);
    const not_gen = first == null or !std.mem.eql(u8, first.?, gen);
    if (named or !placed or (ours and not_gen)) return r.intervene("cannot roll back {s} to {s}: its trees are not where the journals put them", .{ live, gen });
    return stage;
}

/// Point `r` at one chosen run, so that its journal methods act on it.
fn select(r: *R, undo: *const Run) void {
    r.journal = undo.journal;
    r.path = undo.path;
}

fn ownsPath(a: Allocator, journal: Py, path: []const u8) bool {
    const want = admin.abspath(a, path);
    if (want.len == 0) return false;
    const mods = pyfmt.get(journal, "modules_plan") orelse return false;
    if (mods != .list) return false;
    for (mods.list) |m| {
        const live = admin.abspath(a, s(pyfmt.get(m, "live_software")));
        const retired = admin.abspath(a, s(pyfmt.get(m, "retired")));
        if (live.len != 0 and std.mem.eql(u8, want, live)) return true;
        if (retired.len != 0 and std.mem.eql(u8, want, retired)) return true;
        if (retired.len != 0) {
            const hold = a.print("{s}{s}", .{ retired, swap.fallback_hold_suffix }) catch continue;
            if (std.mem.eql(u8, want, hold)) return true;
        }
    }
    return false;
}

/// Every run in `runs` whose journal owns `p` or `q`, including the run
/// whose retired path holds the `.fallback-old` hold.
fn pairOwners(a: Allocator, runs: []const Run, p: []const u8, q: []const u8) []const usize {
    var out: std.ArrayList(usize) = .empty;
    for (runs, 0..) |undo, i| {
        if (ownsPath(a, undo.journal, p) or ownsPath(a, undo.journal, q)) out.append(a, i) catch oom();
    }
    return out.items;
}

fn ownsEither(r: *R, p: []const u8, q: []const u8) bool {
    return ownsPath(r.a, r.journal, p) or ownsPath(r.a, r.journal, q);
}

fn selectOwners(r: *R, runs: []const Run, p: []const u8, q: []const u8) []const usize {
    // The list is only for saveOwnerStop. swapPair and recoverPair keep
    // reading the chain's newest journal.
    return pairOwners(r.a, runs, p, q);
}

fn saveOwnerStop(r: *R, runs: []const Run, owners: []const usize) E!void {
    if (!swap.landedStop()) return;
    if (owners.len == 0) {
        try persistLandedStop(r);
        return;
    }
    for (owners) |i| {
        select(r, &runs[i]);
        try persistLandedStop(r);
    }
}

/// _rollback_to: undo every run published over generation `gen`. Each
/// install path switches once, straight to the tree `gen` left there, and
/// each undone run's tree ends at its own retired path. The runs are marked
/// rolling_back first, so running the same command again finishes an
/// interrupted pass.
pub fn rollbackTo(r: *R, gen: []const u8) E!Result {
    const a = r.a;
    const state_root = r.spec.state_root;
    const journals = main_mod.runJournals(a, state_root);
    const target = admin.loadRunJournal(a, state_root, gen).journal;
    if (isRetire(target)) return r.refuse("run {s} is a retire record, not a published generation", .{gen});
    if (!admin.eqlStr(pyfmt.get(target, "state"), "complete")) return r.refuse("run {s} is {s}; rollback --to returns to a complete run", .{ gen, pyStr(a, pyfmt.get(target, "state")) });
    for (journals) |j| if (admin.eqlStr(pyfmt.get(j, "state"), "rolling_back") and !admin.eqlStr(pyfmt.get(j, "rollback_to"), gen)) return r.refuse("{s}", .{rollingBack(a, j)});
    const runs = try runsOver(r, journals, target);
    for (runs) |over| {
        const plan_v = pyfmt.get(over.journal, "modules_plan") orelse continue;
        if (plan_v == .list) for (plan_v.list) |m| if (linkMode(m))
            return r.refuse("run {s} took over a forwarder; roll it back with rollback {s}, one run at a time", .{ s(pyfmt.get(over.journal, "run_id")), s(pyfmt.get(over.journal, "run_id")) });
    }
    if (runs.len == 0) {
        for (livePaths(a, target)) |live| {
            const holder = treeRunId(a, live);
            if (holder != null and std.mem.eql(u8, holder.?, gen)) continue;
            const why = if (holder != null and holder.?.len > 0) try a.print("run {s} replaced it", .{holder.?}) else "the tree there has no run marker";
            return r.refuse("run {s} is not live at {s}: {s}; finish or roll back that run first", .{ gen, live, why });
        }
        const m = try a.print("run {s} is already live", .{gen});
        log("{s}", .{m});
        return .{ .code = 0, .message = m };
    }
    if (runs.len == 1 and admin.eqlStr(pyfmt.get(runs[0].journal, "state"), "complete")) {
        const loaded = admin.loadRunJournal(a, state_root, s(pyfmt.get(runs[0].journal, "run_id")));
        r.path = loaded.path;
        r.journal = loaded.journal;
        return rollbackRun(r);
    }
    // A landed stop already saved on a chosen run stops before recovery.
    // rotationStage selects the owning run before it recovers, so a flush
    // that fails after a fallback rename lands is saved on that journal.
    for (runs) |undo| if (pyfmt.truthy(pyfmt.get(undo.journal, "landed_stopped")))
        return r.intervene("the run stops for intervention and keeps the landed names", .{});
    clearPinRoots();
    for (runs) |undo| rememberPin(s(pyfmt.get(undo.journal, "software")));
    rememberPin(s(pyfmt.get(target, "software")));
    rememberPin(state_root);
    var ledgered: std.ArrayList([]const u8) = .empty;
    for (runs) |undo| if (pyfmt.truthy(pyfmt.get(undo.journal, "ledger_config"))) ledgered.append(a, s(pyfmt.get(undo.journal, "run_id"))) catch oom();
    if (ledgered.items.len > 0) return r.refuse("rollback --to {s} would pass over runs that record to a ledger ({s}); roll them back one at a time", .{ gen, std.mem.join(a, ", ", ledgered.items) catch oom() });
    const ours = livePaths(a, target);
    var chains: std.StringArrayHashMapUnmanaged(std.ArrayList(Link)) = .empty;
    for (runs, 0..) |undo, k| {
        const mods = pyfmt.get(undo.journal, "modules_plan") orelse continue;
        if (mods != .list) continue;
        for (mods.list, 0..) |m, i| {
            const got = chains.getOrPut(a, admin.abspath(a, s(pyfmt.get(m, "live_software")))) catch oom();
            if (!got.found_existing) got.value_ptr.* = .empty;
            got.value_ptr.append(a, .{ .run = k, .mod = i }) catch oom();
        }
    }
    for (chains.keys(), chains.values()) |live, chain| {
        const one = admin.abspath(a, s(pyfmt.get(planItem(runs, chain.items[0]), "live_module")));
        for (chain.items[1..]) |l| if (!std.mem.eql(u8, admin.abspath(a, s(pyfmt.get(planItem(runs, l), "live_module"))), one))
            return r.refuse("cannot roll back {s} to {s}: the runs over it wrote different module files", .{ live, gen });
    }
    const stages = a.alloc(usize, chains.count()) catch oom();
    for (chains.keys(), chains.values(), 0..) |live, chain, k| stages[k] = try rotationStage(r, gen, live, chain.items, runs, holds(ours, live));
    // The chain's newest journal decides require_exchange, before any save.
    for (chains.values()) |chain| {
        if (chain.items.len == 0) continue;
        select(r, &runs[chain.items[chain.items.len - 1].run]);
        if (requireExchange(r) and !allowExchange(r)) return r.refuse("RENAME_EXCHANGE is required", .{});
    }
    for (runs) |*undo| {
        if (admin.eqlStr(pyfmt.get(undo.journal, "state"), "rolling_back")) continue;
        select(r, undo);
        r.set("state", Py.s("rolling_back"));
        r.set("rollback_to", Py.s(gen));
        r.set("message", Py.s(try a.print("rolling back to {s}", .{gen})));
        try r.save(try a.print("journal.rolling_back:{s}", .{r.str("run_id")}));
        undo.journal = r.journal;
    }
    var methods: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (chains.keys(), chains.values(), 0..) |live, chain, k| {
        const items = chain.items;
        for (0..stages[k]) |done_idx| {
            const done_m = planItem(runs, items[done_idx]);
            try clearSwapIntent(r, s(pyfmt.get(done_m, "retired")));
        }
        for (stages[k]..items.len) |index| {
            const m = planItem(runs, items[index]);
            const rel = s(pyfmt.get(m, "rel"));
            const left = if (index + 1 < items.len)
                s(pyfmt.get(planItem(runs, items[index + 1]), "retired"))
            else
                live;
            const right = s(pyfmt.get(m, "retired"));
            const owners = selectOwners(r, runs, left, right);
            select(r, &runs[items[items.len - 1].run]);
            const step = if (index + 1 < items.len)
                try a.print("rollback.rotate:{s}:{s}", .{ rel, runId(runs, items[index]) })
            else
                try a.print("rollback.swap:{s}", .{rel});
            const method = swapPair(r, left, right, r.faults(), step) catch |err| {
                if (err == error.NeedsIntervention) try saveOwnerStop(r, runs, owners);
                return err;
            };
            methods.put(a, try a.print("{s}\x00{s}", .{ runId(runs, items[index]), live }), method) catch oom();
        }
        const first = planItem(runs, items[0]);
        const last = planItem(runs, items[items.len - 1]);
        try restoreOldModule(r, dictSet(a, first, "new_hash", pyfmt.get(last, "new_hash") orelse .null), r.faults());
        log("restored {s}", .{s(pyfmt.get(first, "rel"))});
    }
    var undone: std.ArrayList([]const u8) = .empty;
    var k = runs.len;
    while (k > 0) {
        k -= 1;
        select(r, &runs[k]);
        for (r.list("links_plan"), 0..) |l, i| {
            if (!pyfmt.truthy(pyfmt.get(l, "created"))) continue;
            const path = s(pyfmt.get(l, "live_path"));
            if (try linkMatches(a, path, s(pyfmt.get(l, "target")))) {
                try hit(r, r.faults(), try a.print("rollback.unlink:{s}", .{s(pyfmt.get(l, "rel"))}));
                sys.unlinkat(fsx.cwd, path, 0) catch |err| return r.osFail("{s}", .{main_mod.osError(a, err, path)});
            }
            const parent = std.fs.path.dirname(path) orelse ".";
            atomic.fsyncDir(resolveRecordedPrefix(r, parent)) catch |err| return r.osFail("{s}", .{main_mod.osError(a, err, parent)});
            r.setItem("links_plan", i, "created", .{ .bool = false });
            r.setItem("links_plan", i, "status", Py.s("removed"));
        }
        const id = r.str("run_id");
        for (r.list("modules_plan"), 0..) |m, i| {
            const previous = s(pyfmt.get(m, "rollback_method"));
            const recorded = methods.get(try a.print("{s}\x00{s}", .{ id, admin.abspath(a, s(pyfmt.get(m, "live_software"))) }));
            r.setItem("modules_plan", i, "status", Py.s("restored"));
            r.setItem("modules_plan", i, "rollback_method", Py.s(recorded orelse if (previous.len > 0) previous else "recovered"));
        }
        r.set("state", Py.s("rolled_back"));
        r.set("rolled_back_at", .{ .float = now() });
        r.set("message", Py.s(try a.print("rolled back to {s}", .{gen})));
        try r.save(try a.print("journal.rolled_back:{s}", .{id}));
        runs[k].journal = r.journal;
        undone.append(a, id) catch oom();
    }
    const m = try a.print("rolled back to {s}: runs {s} rolled back; replacements kept at their retired paths", .{ gen, std.mem.join(a, ", ", undone.items) catch oom() });
    log("{s}", .{m});
    return .{ .code = 0, .message = m };
}

fn say(a: Allocator, lines: []const []const u8) E!Result {
    const message = std.mem.join(a, "\n", lines) catch return error.OutOfMemory;
    for (lines) |line| log("{s}", .{line});
    return .{ .code = 0, .message = message };
}

/// previewPending: the outbox of a run, read without delivering it.
/// Undelivered events are read as delivered, so the preview applies the
/// outbox's structural refusals and leaves the outbox as it is.
fn previewPending(r: *R, config: ?Py) E!?Result {
    const c = config orelse return null;
    var why: []const u8 = "";
    _ = publish_mod.previewLedger(r.a, runDir(r.a, r.spec.state_root, r.str("run_id")), c, &why) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NeedsIntervention => r.intervene("{s}", .{why}),
        error.Refused => r.refuse("{s}", .{why}),
    };
    return null;
}

fn previewRecover(r: *R, live: []const u8, retired: []const u8) E!swap.PreviewPair {
    try stopIfLanded(r);
    var why: swap.Why = .{};
    return swap.previewRecover(r.a, live, retired, &why) catch |err| switch (err) {
        error.Refused, error.Failed => return r.refuse("{s}", .{why.msg}),
        error.NeedsIntervention => return r.intervene("{s}", .{why.msg}),
    };
}

fn previewLiveTrees(r: *R) E!void {
    const a = r.a;
    const run_id = r.str("run_id");
    for (r.list("modules_plan")) |m| {
        const rel = s(pyfmt.get(m, "rel"));
        const live = s(pyfmt.get(m, "live_software"));
        const retired = s(pyfmt.get(m, "retired"));
        const pair = try previewRecover(r, live, retired);
        const live_run = treeRunId(a, pair.live);
        const retired_run = treeRunId(a, pair.other);
        if (live_run) |other| if (!std.mem.eql(u8, other, run_id)) return r.refuse("run {s} cannot roll back {s}: {s} holds the tree of run {s}; roll back {s} first", .{ run_id, rel, live, other, other });
        if (live_run != null and std.mem.eql(u8, live_run.?, run_id)) continue;
        if (retired_run != null and std.mem.eql(u8, retired_run.?, run_id)) continue;
        if (live_run) |other| return r.refuse("run {s} cannot roll back {s}: {s} holds the tree of run {s}; roll back {s} first", .{ run_id, rel, live, other, other });
        return r.refuse("run {s} cannot roll back {s}: {s} is not the tree it published", .{ run_id, rel, live });
    }
}

fn previewRetarget(r: *R, live: []const u8, target: []const u8) E!void {
    const a = r.a;
    if (target.len == 0) return r.refuse("{s}: the plan records no link target", .{live});
    const root = if (r.spec.software.len != 0) r.spec.software else if (r.str("software").len != 0) r.str("software") else "/";
    const held = pinStageParent(root, live) catch |err| switch (err) {
        error.Outside => return r.refuse("live destination escapes the prefix: {s}", .{live}),
        else => return r.osFail("{s}", .{main_mod.osError(a, err, live)}),
    };
    sys.close(held.fd);
    _ = fsx.statAt(fsx.cwd, target, true) catch |err| return r.osFail("{s}", .{main_mod.osError(a, err, target)});
}

fn previewJournalWrite(r: *R) E!void {
    if (r.path.len == 0) return;
    if (swap.previewCreateAt(r.a, resolveRecordedPrefix(r, r.path))) |e| return r.osFail("{s}", .{main_mod.errnoPath(r.a, e, r.path)});
}

fn previewRetargetWrite(r: *R, live: []const u8, target: []const u8) E!void {
    const a = r.a;
    const root = if (r.spec.software.len != 0) r.spec.software else if (r.str("software").len != 0) r.str("software") else "/";
    const held = pinStageParent(root, live) catch return;
    defer sys.close(held.fd);
    const same = blk: {
        const st = fsx.statAt(held.fd, held.name, false) catch break :blk false;
        if (!st.isLink()) break :blk false;
        break :blk std.mem.eql(u8, readlinkText(a, live) catch return, target);
    };
    if (same) return;
    const next_name = try a.print(".{s}.next", .{held.name});
    if (fsx.statAt(held.fd, next_name, false)) |_| {
        const next_path = try a.print("{s}/{s}", .{ std.fs.path.dirname(live) orelse "/", next_name });
        if (swap.previewUnlinkAt(a, next_path)) |e| return r.osFail("{s}", .{main_mod.errnoPath(a, e, next_name)});
    } else |err| if (err != error.NotFound) return;
    if (swap.previewCreateAt(a, live) != null) return r.refuse("cannot create {s}", .{next_name});
}

/// The refusals of swapPair for one recovered pair.
fn previewSwapPair(r: *R, live: []const u8, retired: []const u8, pair: swap.PreviewPair) E!void {
    var why: swap.Why = .{};
    _ = swap.previewSwap(r.a, live, retired, pair.live, pair.other, allowExchange(r), !requireExchange(r), &why) catch |err| switch (err) {
        error.Refused, error.Failed => return r.refuse("{s}", .{why.msg}),
        error.NeedsIntervention => return r.intervene("{s}", .{why.msg}),
    };
}

fn previewTreeLine(r: *R, m: Py) E![]const u8 {
    const a = r.a;
    const live = s(pyfmt.get(m, "live_software"));
    const retired = s(pyfmt.get(m, "retired"));
    const pair = try previewRecover(r, live, retired);
    if (landedStopped(r)) return r.intervene("the run stops for intervention and keeps the landed names", .{});
    if (linkMode(m)) {
        const target = s(pyfmt.get(m, "old_link_target"));
        try previewJournalWrite(r);
        if (!try linkMatches(a, pair.live, target)) {
            if (target.len != 0) try previewRetargetWrite(r, live, target);
            try previewRetarget(r, pair.live, target);
        }
        return a.print("would retarget {s} to {s}", .{ live, target });
    }
    const run_id = r.str("run_id");
    const lr = treeRunId(a, pair.live);
    const rr = treeRunId(a, pair.other);
    const done_already = !(lr != null and std.mem.eql(u8, lr.?, run_id)) and (rr != null and std.mem.eql(u8, rr.?, run_id));
    try previewClearSwapIntent(r, retired);
    try previewJournalWrite(r);
    if (done_already) return a.print("tree {s} is already restored", .{live});
    try previewSwapPair(r, live, retired, pair);
    return a.print("would restore tree {s} from {s}", .{ live, retired });
}

fn previewModuleLine(r: *R, m: Py) E![]const u8 {
    const a = r.a;
    const rel = s(pyfmt.get(m, "rel"));
    const live = s(pyfmt.get(m, "live_module"));
    const k = kind(live);
    if (pyfmt.truthy(pyfmt.get(m, "existed"))) {
        const backup = s(pyfmt.get(m, "backup"));
        if (!isKind(backup, "file")) return r.intervene("no backup to restore for {s}", .{rel});
        const previous = try readBytes(r, backup, .refuse);
        if (!std.mem.eql(u8, sha(a, previous), s(pyfmt.get(m, "old_hash")))) return r.intervene("backup for {s} changed", .{rel});
        if (std.mem.eql(u8, k, "file") and std.mem.eql(u8, try fileHash(r, live), s(pyfmt.get(m, "old_hash")))) {
            if (sameAccess(a, live, backup)) return a.print("would restore module {s}", .{rel});
        }
        if (!std.mem.eql(u8, k, "file") or !std.mem.eql(u8, try fileHash(r, live), s(pyfmt.get(m, "new_hash"))))
            return r.intervene("{s} is neither the old nor new module file", .{live});
        if (swap.previewCreateAt(a, resolveRecordedPrefix(r, live))) |e| return r.osFail("{s}", .{main_mod.errnoPath(a, e, live)});
        return a.print("would restore module {s}", .{rel});
    }
    if (std.mem.eql(u8, k, "missing")) return a.print("would restore module {s}", .{rel});
    if (std.mem.eql(u8, k, "file") and std.mem.eql(u8, try fileHash(r, live), s(pyfmt.get(m, "new_hash")))) {
        if (swap.previewUnlinkAt(a, live)) |e| return r.refuse("{s}", .{main_mod.errnoPath(a, e, live)});
        return a.print("would remove module {s}", .{rel});
    }
    return r.intervene("{s} is not the module file this run created", .{live});
}

fn previewLinkLine(r: *R, l: Py) E!?[]const u8 {
    if (!pyfmt.truthy(pyfmt.get(l, "created"))) return null;
    const path = s(pyfmt.get(l, "live_path"));
    if (try linkMatches(r.a, path, s(pyfmt.get(l, "target")))) {
        if (swap.previewUnlinkAt(r.a, path)) |e| return r.osFail("{s}", .{main_mod.errnoPath(r.a, e, path)});
        return try r.a.print("would remove link {s}", .{s(pyfmt.get(l, "rel"))});
    }
    return null;
}

/// rollback --dry-run of one run journal: the same refusals as rollbackRun,
/// and no swap, journal write, or ledger record.
pub fn previewRollbackRun(r: *R) E!Result {
    try stopIfLanded(r);
    const a = r.a;
    const run_id = r.str("run_id");
    if (std.mem.eql(u8, r.str("state"), "rolling_back")) return r.refuse("{s}", .{rollingBack(a, r.journal)});
    const config = try publisher(r);
    if (try previewPending(r, config)) |held| return held;
    if (std.mem.eql(u8, r.str("state"), "rolled_back")) {
        var all = true;
        for (r.list("modules_plan")) |m| if (!std.mem.eql(u8, s(pyfmt.get(m, "status")), "restored")) {
            all = false;
        };
        if (all) {
            const m = try a.print("run {s} is already rolled back", .{run_id});
            log("{s}", .{m});
            return .{ .code = 0, .message = m };
        }
    }
    if (!std.mem.eql(u8, r.str("state"), "complete")) return r.refuse("run {s} is {s}; only a complete run can roll back", .{ run_id, r.str("state") });
    try previewLiveTrees(r);
    var lines: std.ArrayList([]const u8) = .empty;
    lines.append(a, try a.print("would undo run {s}", .{run_id})) catch return error.OutOfMemory;
    previewRollbackSteps(r, &lines) catch |err| {
        if (err == error.OutOfMemory or landedStopped(r)) return err;
        const first = r.why;
        previewRestorePublished(r) catch |restore_err| switch (restore_err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return r.intervene("rollback failed and the published tree could not be restored: {s}", .{r.why}),
        };
        previewJournalWrite(r) catch return r.intervene("rollback failed and the published tree could not be restored: {s}", .{r.why});
        r.why = first;
        return err;
    };
    return say(a, lines.items);
}

fn previewRollbackSteps(r: *R, lines: *std.ArrayList([]const u8)) E!void {
    const a = r.a;
    const mods = r.list("modules_plan");
    var i = mods.len;
    while (i > 0) {
        i -= 1;
        lines.append(a, try previewTreeLine(r, mods[i])) catch return error.OutOfMemory;
    }
    i = mods.len;
    while (i > 0) {
        i -= 1;
        lines.append(a, try previewModuleLine(r, mods[i])) catch return error.OutOfMemory;
    }
    for (r.list("links_plan")) |l| {
        if (try previewLinkLine(r, l)) |line| lines.append(a, line) catch return error.OutOfMemory;
    }
}

/// The refusal clearSwapIntent returns when it cannot resolve retired or
/// cannot clear the resolved <retired>.swap-intent.
fn previewClearSwapIntent(r: *R, retired: []const u8) E!void {
    var why: swap.Why = .{};
    swap.previewUnlinkIntent(r.a, retired, &why) catch |err| switch (err) {
        error.Refused, error.Failed => return r.refuse("{s}", .{why.msg}),
        error.NeedsIntervention => return r.intervene("{s}", .{why.msg}),
    };
}

/// The refusals of restorePublished after a failed rollbackSteps.
/// restorePublished recovers every pair in plan order, and a directory at a
/// directory pair's swap intent stops it.
/// A pair that is already restored is swapped back.
/// Its intent is cleared first, so a missing intent is the only one that swap meets.
fn previewRestorePublished(r: *R) E!void {
    try stopIfLanded(r);
    const a = r.a;
    const run_id = r.str("run_id");
    for (r.list("modules_plan")) |m| {
        if (linkMode(m)) continue;
        const live = s(pyfmt.get(m, "live_software"));
        const retired = s(pyfmt.get(m, "retired"));
        const pair = try previewRecover(r, live, retired);
        const lr = treeRunId(a, pair.live);
        const rr = treeRunId(a, pair.other);
        const live_is = lr != null and std.mem.eql(u8, lr.?, run_id);
        const retired_is = rr != null and std.mem.eql(u8, rr.?, run_id);
        if ((!live_is and retired_is) or (live_is and !retired_is)) {
            try previewClearSwapIntent(r, retired);
            if (retired_is and isKind(try a.print("{s}.swap-intent", .{retired}), "missing")) try previewSwapPair(r, live, retired, pair);
        } else {
            return r.intervene("cannot restore published tree for {s}", .{s(pyfmt.get(m, "rel"))});
        }
    }
}

fn previewRecoverOn(r: *R, disk: *swap.PreviewDisk, live: []const u8, retired: []const u8) E!void {
    try stopIfLanded(r);
    var why: swap.Why = .{};
    disk.recover(live, retired, &why) catch |err| switch (err) {
        error.Refused, error.Failed => return r.refuse("{s}", .{why.msg}),
        error.NeedsIntervention => return r.intervene("{s}", .{why.msg}),
    };
}

fn previewKept(disk: *const swap.PreviewDisk, path: []const u8) []const u8 {
    return disk.readAt(path);
}

/// previewSwapOn: the refusals of swapPair for one pair, read through the
/// recovered entries on the preview disk.
/// When that pair would exchange, the disk holds the exchanged entries.
fn previewSwapOn(r: *R, disk: *swap.PreviewDisk, live: []const u8, retired: []const u8) E!void {
    try stopIfLanded(r);
    var why: swap.Why = .{};
    disk.previewSwapPair(live, retired, allowExchange(r), !requireExchange(r), &why) catch |err| switch (err) {
        error.Refused => return r.refuse("{s}", .{why.msg}),
        error.NeedsIntervention => return r.intervene("{s}", .{why.msg}),
        error.Failed => return r.refuse("{s}", .{why.msg}),
    };
}

fn previewClearOn(r: *R, disk: *const swap.PreviewDisk, retired: []const u8) E!void {
    var why: swap.Why = .{};
    disk.previewClearIntent(retired, &why) catch |err| switch (err) {
        error.Refused, error.Failed => return r.refuse("{s}", .{why.msg}),
        error.NeedsIntervention => return r.intervene("{s}", .{why.msg}),
    };
}

/// How many runs of a recovered chain already hold their own tree at
/// their retired path, read from the preview disk.
fn previewChainStage(a: Allocator, disk: *const swap.PreviewDisk, chain: []const Link, runs: []const Run) usize {
    var stage: usize = 0;
    while (stage < chain.len) : (stage += 1) {
        const retired = s(pyfmt.get(planItem(runs, chain[stage]), "retired"));
        const held = if (disk.missing(retired)) null else treeRunId(a, previewKept(disk, retired));
        if (held == null or !std.mem.eql(u8, held.?, runId(runs, chain[stage]))) break;
    }
    return stage;
}

fn previewStage(r: *R, gen: []const u8, live: []const u8, chain: []const Link, runs: []const Run, ours: bool) E!swap.PreviewDisk {
    const a = r.a;
    const n = chain.len;
    var disk: swap.PreviewDisk = .{ .a = a };
    if (n == 0) return disk;
    var i: usize = 0;
    // Recover the target generation's retired path before the newer pairs, so a hold there is not read as two missing names.
    const oldest = s(pyfmt.get(planItem(runs, chain[0]), "retired"));
    if (generationRetired(r, gen, live, oldest)) |kept| try previewRecoverOn(r, &disk, oldest, kept);
    while (i + 1 < n) : (i += 1) {
        const newer = s(pyfmt.get(planItem(runs, chain[i + 1]), "retired"));
        const older = s(pyfmt.get(planItem(runs, chain[i]), "retired"));
        try previewRecoverOn(r, &disk, newer, older);
    }
    const last_retired = s(pyfmt.get(planItem(runs, chain[n - 1]), "retired"));
    try previewRecoverOn(r, &disk, live, last_retired);
    var kept: std.ArrayList([]const u8) = .empty;
    for (chain) |l| {
        const retired = s(pyfmt.get(planItem(runs, l), "retired"));
        kept.append(a, previewKept(&disk, retired)) catch return error.OutOfMemory;
    }
    kept.append(a, previewKept(&disk, live)) catch return error.OutOfMemory;
    for (kept.items, 0..) |p, at| {
        const name = if (at < n) s(pyfmt.get(planItem(runs, chain[at]), "retired")) else live;
        const knd = if (disk.missing(name)) "missing" else kind(p);
        if (!std.mem.eql(u8, knd, "dir")) return r.refuse("cannot roll back to {s}: {s} is {s}, not a kept tree", .{ gen, p, knd });
    }
    const names = try a.alloc([]const u8, n);
    const held = try a.alloc(?[]const u8, n);
    for (chain, 0..) |l, k| {
        names[k] = runId(runs, l);
        const retired = s(pyfmt.get(planItem(runs, l), "retired"));
        held[k] = if (disk.missing(retired)) null else treeRunId(a, kept.items[k]);
    }
    const live_id = if (disk.missing(live)) null else treeRunId(a, kept.items[n]);
    var stage: usize = 0;
    while (stage < n and held[stage] != null and std.mem.eql(u8, held[stage].?, names[stage])) stage += 1;
    var first: ?[]const u8 = live_id;
    var placed = true;
    if (stage < n) {
        first = held[stage];
        placed = live_id != null and std.mem.eql(u8, live_id.?, names[n - 1]);
        for (stage + 1..n) |k| placed = placed and held[k] != null and std.mem.eql(u8, held[k].?, names[k - 1]);
    }
    const named = first != null and holds(names, first.?);
    const not_gen = first == null or !std.mem.eql(u8, first.?, gen);
    if (named or !placed or (ours and not_gen)) return r.intervene("cannot roll back {s} to {s}: its trees are not where the journals put them", .{ live, gen });
    return disk;
}

fn restoredFrom(a: Allocator, disk: *const swap.PreviewDisk, gen: []const u8, live: []const u8, chain: []const Link, runs: []const Run) []const u8 {
    for (chain) |l| {
        const retired = s(pyfmt.get(planItem(runs, l), "retired"));
        if (!disk.missing(retired)) if (treeRunId(a, disk.readAt(retired))) |id| if (std.mem.eql(u8, id, gen)) return retired;
    }
    if (!disk.missing(live)) if (treeRunId(a, disk.readAt(live))) |id| if (std.mem.eql(u8, id, gen)) return live;
    if (chain.len == 0) return live;
    return s(pyfmt.get(planItem(runs, chain[0]), "retired"));
}

/// rollback --dry-run of rollback --to: the runs a rollback would undo and
/// the trees and module files it would restore, with the same refusals and no write.
pub fn previewRollbackTo(r: *R, gen: []const u8) E!Result {
    const a = r.a;
    const state_root = r.spec.state_root;
    const journals = main_mod.runJournals(a, state_root);
    const target = admin.loadRunJournal(a, state_root, gen).journal;
    if (isRetire(target)) return r.refuse("run {s} is a retire record, not a published generation", .{gen});
    if (!admin.eqlStr(pyfmt.get(target, "state"), "complete")) return r.refuse("run {s} is {s}; rollback --to returns to a complete run", .{ gen, pyStr(a, pyfmt.get(target, "state")) });
    for (journals) |j| if (admin.eqlStr(pyfmt.get(j, "state"), "rolling_back") and !admin.eqlStr(pyfmt.get(j, "rollback_to"), gen)) return r.refuse("{s}", .{rollingBack(a, j)});
    const runs = try runsOver(r, journals, target);
    for (runs) |over| {
        const plan_v = pyfmt.get(over.journal, "modules_plan") orelse continue;
        if (plan_v == .list) for (plan_v.list) |m| if (linkMode(m))
            return r.refuse("run {s} took over a forwarder; roll it back with rollback {s}, one run at a time", .{ s(pyfmt.get(over.journal, "run_id")), s(pyfmt.get(over.journal, "run_id")) });
    }
    if (runs.len == 0) {
        for (livePaths(a, target)) |live| {
            const holder = treeRunId(a, live);
            if (holder != null and std.mem.eql(u8, holder.?, gen)) continue;
            const why = if (holder != null and holder.?.len > 0) try a.print("run {s} replaced it", .{holder.?}) else "the tree there has no run marker";
            return r.refuse("run {s} is not live at {s}: {s}; finish or roll back that run first", .{ gen, live, why });
        }
        const m = try a.print("run {s} is already live", .{gen});
        log("{s}", .{m});
        return .{ .code = 0, .message = m };
    }
    if (runs.len == 1 and admin.eqlStr(pyfmt.get(runs[0].journal, "state"), "complete")) {
        const loaded = admin.loadRunJournal(a, state_root, s(pyfmt.get(runs[0].journal, "run_id")));
        r.path = loaded.path;
        r.journal = loaded.journal;
        return previewRollbackRun(r);
    }
    for (runs) |undo| if (pyfmt.truthy(pyfmt.get(undo.journal, "landed_stopped")))
        return r.intervene("the run stops for intervention and keeps the landed names", .{});
    var ledgered: std.ArrayList([]const u8) = .empty;
    for (runs) |undo| if (pyfmt.truthy(pyfmt.get(undo.journal, "ledger_config"))) ledgered.append(a, s(pyfmt.get(undo.journal, "run_id"))) catch return error.OutOfMemory;
    if (ledgered.items.len > 0) return r.refuse("rollback --to {s} would pass over runs that record to a ledger ({s}); roll them back one at a time", .{ gen, std.mem.join(a, ", ", ledgered.items) catch return error.OutOfMemory });
    const ours = livePaths(a, target);
    var chains: std.StringArrayHashMapUnmanaged(std.ArrayList(Link)) = .empty;
    for (runs, 0..) |undo, k| {
        const mods = pyfmt.get(undo.journal, "modules_plan") orelse continue;
        if (mods != .list) continue;
        for (mods.list, 0..) |m, i| {
            const got = chains.getOrPut(a, admin.abspath(a, s(pyfmt.get(m, "live_software")))) catch return error.OutOfMemory;
            if (!got.found_existing) got.value_ptr.* = .empty;
            got.value_ptr.append(a, .{ .run = k, .mod = i }) catch return error.OutOfMemory;
        }
    }
    for (chains.keys(), chains.values()) |live, chain| {
        if (chain.items.len == 0) continue;
        const one = admin.abspath(a, s(pyfmt.get(planItem(runs, chain.items[0]), "live_module")));
        for (chain.items[1..]) |l| if (!std.mem.eql(u8, admin.abspath(a, s(pyfmt.get(planItem(runs, l), "live_module"))), one))
            return r.refuse("cannot roll back {s} to {s}: the runs over it wrote different module files", .{ live, gen });
    }
    var disks: std.StringArrayHashMapUnmanaged(swap.PreviewDisk) = .empty;
    for (chains.keys(), chains.values()) |live, chain| {
        const disk = try previewStage(r, gen, live, chain.items, runs, holds(ours, live));
        disks.put(a, live, disk) catch return error.OutOfMemory;
    }
    for (chains.values()) |chain| {
        if (chain.items.len == 0) continue;
        select(r, &runs[chain.items[chain.items.len - 1].run]);
        if (requireExchange(r) and !allowExchange(r)) return r.refuse("RENAME_EXCHANGE is required", .{});
    }
    for (runs) |*undo| {
        if (admin.eqlStr(pyfmt.get(undo.journal, "state"), "rolling_back")) continue;
        select(r, undo);
        try previewJournalWrite(r);
    }
    // rollbackTo clears the done pairs' intents, swaps and restores the module
    // file of one chain before the next, so the first refusal is the same.
    var chain_lines: std.ArrayList([]const u8) = .empty;
    for (chains.keys(), chains.values()) |live, chain| {
        const items = chain.items;
        if (items.len == 0) continue;
        const recovered = disks.get(live).?;
        var sim = recovered.copy() catch return r.refuse("out of memory", .{});
        const stage = previewChainStage(a, &recovered, items, runs);
        for (0..stage) |done_idx| try previewClearOn(r, &sim, s(pyfmt.get(planItem(runs, items[done_idx]), "retired")));
        // The chain's newest journal decides allow_exchange for these pairs.
        for (stage..items.len) |index| {
            const m = planItem(runs, items[index]);
            const left = if (index + 1 < items.len)
                s(pyfmt.get(planItem(runs, items[index + 1]), "retired"))
            else
                live;
            const right = s(pyfmt.get(m, "retired"));
            select(r, &runs[items[items.len - 1].run]);
            try previewSwapOn(r, &sim, left, right);
        }
        const from = restoredFrom(a, &recovered, gen, live, items, runs);
        const tree_line = if (std.mem.eql(u8, from, live))
            try a.print("would restore tree {s}", .{live})
        else
            try a.print("would restore tree {s} from {s}", .{ live, from });
        chain_lines.append(a, tree_line) catch return error.OutOfMemory;
        const first = planItem(runs, items[0]);
        const last = planItem(runs, items[items.len - 1]);
        const patched = dictSet(a, first, "new_hash", pyfmt.get(last, "new_hash") orelse .null);
        chain_lines.append(a, try previewModuleLine(r, patched)) catch return error.OutOfMemory;
    }
    var lines: std.ArrayList([]const u8) = .empty;
    var k = runs.len;
    while (k > 0) {
        k -= 1;
        const undo_line = try a.print("would undo run {s}", .{s(pyfmt.get(runs[k].journal, "run_id"))});
        lines.append(a, undo_line) catch return error.OutOfMemory;
    }
    lines.appendSlice(a, chain_lines.items) catch return error.OutOfMemory;
    k = runs.len;
    while (k > 0) {
        k -= 1;
        select(r, &runs[k]);
        for (r.list("links_plan")) |l| {
            if (try previewLinkLine(r, l)) |line| lines.append(a, line) catch return error.OutOfMemory;
        }
    }
    return say(a, lines.items);
}

const ClosedParent = enum { tree, module, created_module, link, hold, run_dir, restored };

test "a one-run preview names Errno 13 for a parent of mode 0555" {
    if (linux.geteuid() == 0) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for (std.enums.values(ClosedParent)) |gate| {
        const root = try a.print("/tmp/esr-closed-parent-{d}-{s}", .{ linux.getpid(), @tagName(gate) });
        const run_dir = try std.fs.path.join(a, &.{ root, "state", "runs", "r1" });
        const software = try std.fs.path.join(a, &.{ root, "software" });
        const modules = try std.fs.path.join(a, &.{ root, "modules" });
        const state_root = try std.fs.path.join(a, &.{ root, "state" });
        const gen = try std.fs.path.join(a, &.{ state_root, "generations", "r1" });
        const demo = try std.fs.path.join(a, &.{ software, "demo" });
        const live = try std.fs.path.join(a, &.{ demo, "1" });
        const retired = try std.fs.path.join(a, &.{ demo, ".1.r1" });
        const hold = try a.print("{s}" ++ swap.fallback_hold_suffix, .{retired});
        const journal_path = try std.fs.path.join(a, &.{ run_dir, "journal.json" });
        const mod_parent = try std.fs.path.join(a, &.{ modules, "demo" });
        const mod_live = try std.fs.path.join(a, &.{ mod_parent, "1.lua" });
        const link_parent = try std.fs.path.join(a, &.{ modules, "tools" });
        const link_live = try std.fs.path.join(a, &.{ link_parent, "1.lua" });
        const backup = try std.fs.path.join(a, &.{ run_dir, "backup.lua" });
        const prepared = try std.fs.path.join(a, &.{ gen, "1.lua" });
        try atomic.makedirs(live);
        try atomic.makedirs(retired);
        try atomic.makedirs(mod_parent);
        try atomic.makedirs(link_parent);
        try atomic.makedirs(gen);
        try atomic.makedirs(run_dir);
        defer {
            swap.clearLandedStop();
            chmod(demo, 0o755) catch {};
            chmod(mod_parent, 0o755) catch {};
            chmod(link_parent, 0o755) catch {};
            chmod(run_dir, 0o755) catch {};
            fsx.deleteTree(a, fsx.cwd, root) catch {};
        }
        try writeBytes(try std.fs.path.join(a, &.{ live, "PAYLOAD" }), "new\n");
        try writeBytes(try std.fs.path.join(a, &.{ if (gate == .restored) retired else live, ".eb-staged-rebuild-complete" }), "{\"run_id\":\"r1\"}\n");
        try writeBytes(try std.fs.path.join(a, &.{ retired, "PAYLOAD" }), "old\n");
        if (gate == .hold) try sys.renameat(fsx.cwd, live, fsx.cwd, hold);
        try writeBytes(mod_live, "new-module\n");
        try writeBytes(prepared, "new-module\n");
        try writeBytes(backup, "old-module\n");
        try writeBytes(journal_path, "UNCHANGED\n");
        var zl: [sys.path_max:0]u8 = undefined;
        var zt: [sys.path_max:0]u8 = undefined;
        try std.testing.expect(linux.errno(linux.symlinkat((try sys.z(&zt, mod_live)).ptr, linux.AT.FDCWD, (try sys.z(&zl, link_live)).ptr)) == .SUCCESS);
        const exchange = Py{ .dict = try a.dupe(Py.Entry, &.{
            .{ .key = "ok", .value = .{ .bool = true } },
        }) };
        const item = Py{ .dict = try a.dupe(Py.Entry, &.{
            .{ .key = "rel", .value = Py.s("demo/1.lua") },
            .{ .key = "live_module", .value = Py.s(mod_live) },
            .{ .key = "backup", .value = Py.s(backup) },
            .{ .key = "prepared", .value = Py.s(prepared) },
            .{ .key = "existed", .value = .{ .bool = gate != .created_module } },
            .{ .key = "old_hash", .value = Py.s(sha(a, "old-module\n")) },
            .{ .key = "new_hash", .value = Py.s(sha(a, "new-module\n")) },
            .{ .key = "live_software", .value = Py.s(live) },
            .{ .key = "retired", .value = Py.s(retired) },
            .{ .key = "status", .value = Py.s("published") },
        }) };
        const link_item = Py{ .dict = try a.dupe(Py.Entry, &.{
            .{ .key = "rel", .value = Py.s("tools/1.lua") },
            .{ .key = "live_path", .value = Py.s(link_live) },
            .{ .key = "target", .value = Py.s(mod_live) },
            .{ .key = "created", .value = .{ .bool = true } },
        }) };
        const journal = Py{ .dict = try a.dupe(Py.Entry, &.{
            .{ .key = "run_id", .value = Py.s("r1") },
            .{ .key = "state", .value = Py.s("complete") },
            .{ .key = "software", .value = Py.s(software) },
            .{ .key = "modules", .value = Py.s(modules) },
            .{ .key = "state_root", .value = Py.s(state_root) },
            .{ .key = "probes", .value = .{ .dict = try a.dupe(Py.Entry, &.{
                .{ .key = "rename_exchange", .value = exchange },
            }) } },
            .{ .key = "modules_plan", .value = .{ .list = try a.dupe(Py, &.{item}) } },
            .{ .key = "links_plan", .value = .{ .list = try a.dupe(Py, &.{link_item}) } },
        }) };
        const closed = switch (gate) {
            .tree, .hold, .restored => demo,
            .module, .created_module => mod_parent,
            .link => link_parent,
            .run_dir => run_dir,
        };
        try chmod(closed, 0o555);
        // The closed module parent stops the undo, and restorePublished then swaps the restored tree back.
        if (gate == .restored) try chmod(mod_parent, 0o555);
        const env: probe.Env = .{ .envp = empty_envp };
        var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
        const log_fd = try sys.openat(fsx.cwd, try std.fs.path.join(a, &.{ root, "rollback.log" }), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
        defer sys.close(log_fd);
        const saved_out = linux.dup(1);
        try std.testing.expect(linux.errno(saved_out) == .SUCCESS);
        defer _ = linux.close(@intCast(saved_out));
        var why: [2][]const u8 = undefined;
        var errs: [2]E = undefined;
        for (0..2) |pass| {
            var rolling = testRun(a, &ctx, env, journal);
            rolling.path = journal_path;
            rolling.spec.state_root = state_root;
            rolling.spec.software = software;
            rolling.spec.modules = modules;
            try std.testing.expect(linux.errno(linux.dup2(@intCast(log_fd), 1)) == .SUCCESS);
            const got = if (pass == 0) previewRollbackRun(&rolling) else rollbackRun(&rolling);
            try std.testing.expect(linux.errno(linux.dup2(@intCast(saved_out), 1)) == .SUCCESS);
            if (got) |_| return error.TestUnexpectedResult else |err| {
                if (err == error.OutOfMemory) return err;
                errs[pass] = err;
            }
            why[pass] = rolling.why;
            if (pass == 0) {
                try std.testing.expectEqualStrings("UNCHANGED\n", try fileText(a, journal_path));
                const kept = if (gate == .hold) hold else live;
                try std.testing.expectEqualStrings("new\n", try fileText(a, try std.fs.path.join(a, &.{ kept, "PAYLOAD" })));
                try std.testing.expectEqualStrings("old\n", try fileText(a, try std.fs.path.join(a, &.{ retired, "PAYLOAD" })));
                try std.testing.expectEqualStrings("new-module\n", try fileText(a, mod_live));
                try std.testing.expect(std.mem.eql(u8, kind(try a.print("{s}.swap-intent", .{retired})), "missing"));
                try std.testing.expect(std.mem.eql(u8, kind(link_live), "symlink"));
            } else if (gate == .hold) {
                try std.testing.expectEqual(@as(E, error.NeedsIntervention), errs[0]);
                try std.testing.expect(landedStopped(&rolling));
                try std.testing.expect(std.mem.indexOf(u8, try fileText(a, journal_path), "\"landed_stopped\": true") != null);
                swap.clearLandedStop();
                try chmod(demo, 0o755);
                var again = testRun(a, &ctx, env, rolling.journal);
                again.path = journal_path;
                again.spec.state_root = state_root;
                again.spec.software = software;
                again.spec.modules = modules;
                try std.testing.expectError(error.NeedsIntervention, previewRollbackRun(&again));
                try std.testing.expectEqualStrings("the run stops for intervention and keeps the landed names", again.why);
                again.why = "";
                try std.testing.expectError(error.NeedsIntervention, rollbackRun(&again));
                try std.testing.expectEqualStrings("the run stops for intervention and keeps the landed names", again.why);
                try std.testing.expectEqualStrings("new\n", try fileText(a, try std.fs.path.join(a, &.{ hold, "PAYLOAD" })));
            }
        }
        const want = switch (gate) {
            .tree => "cannot create .1.r1.swap-intent: [Errno 13] Permission denied: '.1.r1.swap-intent'",
            .module, .created_module => try a.print("[Errno 13] Permission denied: '{s}'", .{mod_live}),
            .link => try a.print("[Errno 13] Permission denied: '{s}'", .{link_live}),
            .hold => try a.print("[Errno 13] Permission denied: '{s}'", .{hold}),
            .run_dir => try a.print("rollback failed and the published tree could not be restored: [Errno 13] Permission denied: '{s}'", .{journal_path}),
            .restored => "rollback failed and the published tree could not be restored: cannot create .1.r1.swap-intent: [Errno 13] Permission denied: '.1.r1.swap-intent'",
        };
        try std.testing.expectEqualStrings(want, why[0]);
        try std.testing.expectEqualStrings(why[1], why[0]);
        try std.testing.expectEqual(errs[1], errs[0]);
    }
}

test "rollback --dry-run names the restore and leaves the trees" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try a.print("/tmp/esr-rollback-preview-{d}", .{linux.getpid()});
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const software = try std.fs.path.join(a, &.{ root, "software" });
    const modules = try std.fs.path.join(a, &.{ root, "modules" });
    const state_root = try std.fs.path.join(a, &.{ root, "state" });
    const gen = try std.fs.path.join(a, &.{ state_root, "generations", "r1" });
    const live = try std.fs.path.join(a, &.{ software, "demo", "1" });
    const retired = try std.fs.path.join(a, &.{ software, "demo", ".1.r1" });
    const journal_path = try std.fs.path.join(a, &.{ state_root, "runs", "r1", "journal.json" });
    const mod_live = try std.fs.path.join(a, &.{ modules, "demo", "1.lua" });
    const backup = try std.fs.path.join(a, &.{ state_root, "runs", "r1", "backup.lua" });
    try atomic.makedirs(live);
    try atomic.makedirs(retired);
    try atomic.makedirs(std.fs.path.dirname(mod_live).?);
    try atomic.makedirs(gen);
    try atomic.makedirs(std.fs.path.dirname(journal_path).?);
    try writeBytes(try std.fs.path.join(a, &.{ live, "PAYLOAD" }), "new\n");
    try writeBytes(try std.fs.path.join(a, &.{ live, ".eb-staged-rebuild-complete" }), "{\"run_id\":\"r1\"}\n");
    try writeBytes(try std.fs.path.join(a, &.{ retired, "PAYLOAD" }), "old\n");
    try writeBytes(mod_live, "new-module\n");
    try writeBytes(backup, "old-module\n");
    try writeBytes(journal_path, "UNCHANGED\n");
    const exchange = Py{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "ok", .value = .{ .bool = true } },
    }) };
    const item = Py{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "rel", .value = Py.s("demo/1.lua") },
        .{ .key = "live_module", .value = Py.s(mod_live) },
        .{ .key = "backup", .value = Py.s(backup) },
        .{ .key = "existed", .value = .{ .bool = true } },
        .{ .key = "old_hash", .value = Py.s(sha(a, "old-module\n")) },
        .{ .key = "new_hash", .value = Py.s(sha(a, "new-module\n")) },
        .{ .key = "live_software", .value = Py.s(live) },
        .{ .key = "retired", .value = Py.s(retired) },
        .{ .key = "status", .value = Py.s("published") },
    }) };
    const journal = Py{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "run_id", .value = Py.s("r1") },
        .{ .key = "state", .value = Py.s("complete") },
        .{ .key = "software", .value = Py.s(software) },
        .{ .key = "modules", .value = Py.s(modules) },
        .{ .key = "state_root", .value = Py.s(state_root) },
        .{ .key = "probes", .value = .{ .dict = try a.dupe(Py.Entry, &.{
            .{ .key = "rename_exchange", .value = exchange },
        }) } },
        .{ .key = "modules_plan", .value = .{ .list = try a.dupe(Py, &.{item}) } },
        .{ .key = "links_plan", .value = .{ .list = &.{} } },
    }) };
    const env: probe.Env = .{ .envp = empty_envp };
    var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    var rolling = testRun(a, &ctx, env, journal);
    rolling.path = journal_path;
    rolling.spec.state_root = state_root;
    rolling.spec.software = software;
    rolling.spec.modules = modules;
    const log_fd = try sys.openat(fsx.cwd, try std.fs.path.join(a, &.{ root, "rollback.log" }), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    defer sys.close(log_fd);
    const saved_out = linux.dup(1);
    try std.testing.expect(linux.errno(saved_out) == .SUCCESS);
    defer _ = linux.close(@intCast(saved_out));
    try std.testing.expect(linux.errno(linux.dup2(@intCast(log_fd), 1)) == .SUCCESS);
    defer _ = linux.dup2(@intCast(saved_out), 1);
    const preview = try previewRollbackRun(&rolling);
    try std.testing.expect(std.mem.indexOf(u8, preview.message, "would undo run r1") != null);
    try std.testing.expect(std.mem.indexOf(u8, preview.message, "would restore tree ") != null);
    try std.testing.expect(std.mem.indexOf(u8, preview.message, "would restore module demo/1.lua") != null);
    try std.testing.expectEqualStrings("complete", rolling.str("state"));
    try std.testing.expectEqualStrings("UNCHANGED\n", try fileText(a, journal_path));
    try std.testing.expectEqualStrings("new\n", try fileText(a, try std.fs.path.join(a, &.{ live, "PAYLOAD" })));
    try std.testing.expectEqualStrings("new-module\n", try fileText(a, mod_live));
    try std.testing.expect(std.mem.eql(u8, kind(try std.fs.path.join(a, &.{ state_root, "runs", "r1", "outbox.json" })), "missing"));
    const done = try rollbackRun(&rolling);
    try std.testing.expectEqual(@as(u8, 0), done.code);
    try std.testing.expectEqualStrings("old\n", try fileText(a, try std.fs.path.join(a, &.{ live, "PAYLOAD" })));
    try std.testing.expectEqualStrings("old-module\n", try fileText(a, mod_live));
}

test "rollback --dry-run refuses a directory at a restored tree's swap intent" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try a.print("/tmp/esr-rollback-restored-intent-{d}", .{linux.getpid()});
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const software = try std.fs.path.join(a, &.{ root, "software" });
    const modules = try std.fs.path.join(a, &.{ root, "modules" });
    const state_root = try std.fs.path.join(a, &.{ root, "state" });
    const gen = try std.fs.path.join(a, &.{ state_root, "generations", "r1" });
    const live = try std.fs.path.join(a, &.{ software, "demo", "1" });
    const retired = try std.fs.path.join(a, &.{ software, "demo", ".1.r1" });
    const journal_path = try std.fs.path.join(a, &.{ state_root, "runs", "r1", "journal.json" });
    const mod_live = try std.fs.path.join(a, &.{ modules, "demo", "1.lua" });
    const backup = try std.fs.path.join(a, &.{ state_root, "runs", "r1", "backup.lua" });
    try atomic.makedirs(live);
    try atomic.makedirs(retired);
    try atomic.makedirs(std.fs.path.dirname(mod_live).?);
    try atomic.makedirs(gen);
    try atomic.makedirs(std.fs.path.dirname(journal_path).?);
    try writeBytes(try std.fs.path.join(a, &.{ live, "PAYLOAD" }), "old\n");
    try writeBytes(try std.fs.path.join(a, &.{ retired, "PAYLOAD" }), "new\n");
    try stampRun(a, retired, "r1");
    try writeBytes(mod_live, "old-module\n");
    try writeBytes(backup, "old-module\n");
    try writeBytes(journal_path, "UNCHANGED\n");
    const intent = try a.print("{s}.swap-intent", .{retired});
    try atomic.makedirs(intent);
    const item = Py{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "rel", .value = Py.s("demo/1.lua") },
        .{ .key = "live_module", .value = Py.s(mod_live) },
        .{ .key = "backup", .value = Py.s(backup) },
        .{ .key = "existed", .value = .{ .bool = true } },
        .{ .key = "old_hash", .value = Py.s(sha(a, "old-module\n")) },
        .{ .key = "new_hash", .value = Py.s(sha(a, "new-module\n")) },
        .{ .key = "live_software", .value = Py.s(live) },
        .{ .key = "retired", .value = Py.s(retired) },
        .{ .key = "status", .value = Py.s("published") },
    }) };
    const journal = Py{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "run_id", .value = Py.s("r1") },
        .{ .key = "state", .value = Py.s("complete") },
        .{ .key = "software", .value = Py.s(software) },
        .{ .key = "modules", .value = Py.s(modules) },
        .{ .key = "state_root", .value = Py.s(state_root) },
        .{ .key = "modules_plan", .value = .{ .list = try a.dupe(Py, &.{item}) } },
        .{ .key = "links_plan", .value = .{ .list = &.{} } },
    }) };
    const env: probe.Env = .{ .envp = empty_envp };
    var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    var rolling = testRun(a, &ctx, env, journal);
    rolling.path = journal_path;
    rolling.spec.state_root = state_root;
    rolling.spec.software = software;
    rolling.spec.modules = modules;
    try std.testing.expectError(error.NeedsIntervention, previewRollbackRun(&rolling));
    const preview_why = try a.dupe(u8, rolling.why);
    const want = try a.print("rollback failed and the published tree could not be restored: cannot clear swap intent {s}: [Errno 21] Is a directory: '{s}'", .{ intent, intent });
    try std.testing.expectEqualStrings(want, preview_why);
    try std.testing.expectError(error.NeedsIntervention, rollbackRun(&rolling));
    try std.testing.expectEqualStrings(preview_why, rolling.why);
    try std.testing.expectEqualStrings("dir", kind(intent));
    try std.testing.expectEqualStrings("UNCHANGED\n", try fileText(a, journal_path));
    try std.testing.expectEqualStrings("old\n", try fileText(a, try std.fs.path.join(a, &.{ live, "PAYLOAD" })));
}

const IntentGate = enum { plain_dir, closed_dir, closed_file, sticky_dir, immutable_file, append_file, immutable_dir, immutable_parent };

const fs_ioc_getflags: u32 = 0x80086601;
const fs_ioc_setflags: u32 = 0x40086602;
const inode_lock_bits: u64 = 0x10 | 0x20;

/// SETFLAGS can return EOPNOTSUPP after those bits are already stored, so the
/// flags word is what decides, because that is what unlinkat will see.
fn setInodeFlags(path: []const u8, bits: u32) bool {
    const st = fsx.statAt(fsx.cwd, path, false) catch return false;
    const fd = sys.openat(fsx.cwd, path, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .DIRECTORY = st.isDir() }, 0) catch return false;
    defer sys.close(fd);
    var got: u64 = 0;
    if (linux.errno(linux.ioctl(fd, fs_ioc_getflags, @intFromPtr(&got))) != .SUCCESS) return false;
    var flag: u64 = if (bits == 0) got & ~inode_lock_bits else got | bits;
    _ = linux.ioctl(fd, fs_ioc_setflags, @intFromPtr(&flag));
    got = 0;
    if (linux.errno(linux.ioctl(fd, fs_ioc_getflags, @intFromPtr(&got))) != .SUCCESS) return false;
    return if (bits == 0) (got & inode_lock_bits) == 0 else (got & bits) == bits;
}

/// Preview and then roll back run a over t, with the entry `gate` names at the
/// swap intent of a's retired path. When `restored`, a's tree is already at that
/// retired path and the live tree has no run marker.
fn oneRunIntentWhy(a: Allocator, root: []const u8, restored: bool, to: bool, gate: IntentGate) ![2][]const u8 {
    const software = try std.fs.path.join(a, &.{ root, "software" });
    const modules = try std.fs.path.join(a, &.{ root, "modules" });
    const state_root = try std.fs.path.join(a, &.{ root, "state" });
    const demo = try std.fs.path.join(a, &.{ software, "demo" });
    const live = try std.fs.path.join(a, &.{ demo, "1" });
    const kept = try std.fs.path.join(a, &.{ demo, ".1.t" });
    const retired = try std.fs.path.join(a, &.{ demo, ".1.a" });
    const module_parent = try std.fs.path.join(a, &.{ modules, "all", "demo" });
    const module = try std.fs.path.join(a, &.{ module_parent, "1.lua" });
    try atomic.makedirs(module_parent);
    try atomic.makedirs(live);
    try atomic.makedirs(retired);
    try stampRun(a, if (restored) retired else live, "a");
    try writeRunJournal(a, state_root, "t", try ownerJournal(a, "t", state_root, software, modules, live, kept, module, 1, 0, false));
    try writeRunJournal(a, state_root, "a", try ownerJournal(a, "a", state_root, software, modules, live, retired, module, 2, 0, false));
    const journal_path = try std.fs.path.join(a, &.{ state_root, "runs", "a", "journal.json" });
    const journal_text = try fileText(a, journal_path);
    const intent = try a.print("{s}.swap-intent", .{retired});
    const file_intent = gate == .closed_file or gate == .immutable_file or gate == .append_file;
    if (file_intent) {
        try writeBytes(intent, "exchange\n");
    } else {
        try atomic.makedirs(intent);
    }
    var clear_flags: ?[]const u8 = null;
    switch (gate) {
        .plain_dir => {},
        .closed_dir, .closed_file => try chmod(demo, 0o555),
        .immutable_file, .immutable_dir => {
            if (!setInodeFlags(intent, 0x10)) return error.SkipZigTest;
            clear_flags = intent;
        },
        .append_file => {
            if (!setInodeFlags(intent, 0x20)) return error.SkipZigTest;
            clear_flags = intent;
        },
        .immutable_parent => {
            if (!setInodeFlags(demo, 0x10)) return error.SkipZigTest;
            clear_flags = demo;
        },
        .sticky_dir => {
            try chmod(demo, 0o1777);
            try std.testing.expect(giveAway(demo, 1) and giveAway(intent, 1) and effectiveCaps(false));
        },
    }
    defer chmod(demo, 0o755) catch {};
    defer if (clear_flags) |flagged| {
        _ = setInodeFlags(flagged, 0);
    };
    const env = testEnv();
    var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    const log_path = try std.fs.path.join(a, &.{ root, "rollback.log" });
    const log_fd = try sys.openat(fsx.cwd, log_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    defer sys.close(log_fd);
    const saved_out = linux.dup(1);
    try std.testing.expect(linux.errno(saved_out) == .SUCCESS);
    defer _ = linux.close(@intCast(saved_out));
    var why: [2][]const u8 = undefined;
    for (0..2) |pass| {
        var r = testRun(a, &ctx, env, .{ .dict = &.{} });
        r.spec.state_root = state_root;
        r.spec.software = software;
        r.spec.modules = modules;
        if (!to) {
            const loaded = admin.loadRunJournal(a, state_root, "a");
            r.path = loaded.path;
            r.journal = loaded.journal;
        }
        try std.testing.expect(linux.errno(linux.dup2(@intCast(log_fd), 1)) == .SUCCESS);
        const got = if (to)
            (if (pass == 0) previewRollbackTo(&r, "t") else rollbackTo(&r, "t"))
        else
            (if (pass == 0) previewRollbackRun(&r) else rollbackRun(&r));
        try std.testing.expect(linux.errno(linux.dup2(@intCast(saved_out), 1)) == .SUCCESS);
        try std.testing.expectError(error.NeedsIntervention, got);
        if (pass == 0) {
            try std.testing.expectEqual(@as(usize, 0), (try fileText(a, log_path)).len);
            try std.testing.expectEqualStrings(journal_text, try fileText(a, journal_path));
        }
        why[pass] = r.why;
    }
    try std.testing.expectEqualStrings(if (file_intent) "file" else "dir", kind(intent));
    return why;
}

test "a one-run preview names the errno unlinkat would give for a swap intent" {
    if (linux.geteuid() == 0) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_]IntentGate{ .closed_dir, .closed_file }) |gate| for ([_]bool{ true, false }) |restored| for ([_]bool{ false, true }) |to| {
        const root = try a.print("/tmp/esr-one-run-gate-{d}-{s}-{}-{}", .{ linux.getpid(), @tagName(gate), restored, to });
        defer fsx.deleteTree(a, fsx.cwd, root) catch {};
        const why = try oneRunIntentWhy(a, root, restored, to, gate);
        const intent = try a.print("{s}/software/demo/.1.a.swap-intent", .{root});
        const want = try a.print("rollback failed and the published tree could not be restored: cannot clear swap intent {s}: [Errno 13] Permission denied: '{s}'", .{ intent, intent });
        try std.testing.expectEqualStrings(want, why[0]);
        try std.testing.expectEqualStrings(why[1], why[0]);
    };
}

fn mapChild(a: Allocator, pid: linux.pid_t) bool {
    const zp = a.printSentinel("{d}", .{pid}, 0) catch return false;
    const zu = a.printSentinel("{d}", .{linux.getuid()}, 0) catch return false;
    const zg = a.printSentinel("{d}", .{linux.getgid()}, 0) catch return false;
    const maps = [_]struct { tool: [*:0]const u8, id: [*:0]const u8 }{
        .{ .tool = "/usr/bin/newuidmap", .id = zu.ptr },
        .{ .tool = "/usr/bin/newgidmap", .id = zg.ptr },
    };
    for (maps) |m| {
        const rc = linux.fork();
        if (linux.errno(rc) != .SUCCESS) return false;
        if (rc == 0) {
            const argv = [_:null]?[*:0]const u8{ m.tool, zp.ptr, "0", m.id, "1", "1", "100000", "1" };
            const envp = [_:null]?[*:0]const u8{"PATH=/usr/bin:/bin"};
            _ = linux.execve(m.tool, &argv, &envp);
            linux.exit_group(127);
        }
        var status: i32 = 0;
        _ = linux.waitpid(@intCast(rc), &status, 0);
        if (status != 0) return false;
    }
    return true;
}

fn giveAway(path: []const u8, owner: u32) bool {
    var buf: [sys.path_max:0]u8 = undefined;
    const z = sys.z(&buf, path) catch return false;
    return linux.errno(linux.fchownat(linux.AT.FDCWD, z.ptr, owner, owner, linux.AT.SYMLINK_NOFOLLOW)) == .SUCCESS;
}

fn effectiveCaps(on: bool) bool {
    const header: swap.CapHeader = .{};
    var caps: [2]linux.cap_user_data_t = undefined;
    if (linux.errno(linux.syscall2(.capget, @intFromPtr(&header), @intFromPtr(&caps))) != .SUCCESS) return false;
    for (&caps) |*c| c.effective = if (on) c.permitted else 0;
    return linux.errno(linux.syscall2(.capset, @intFromPtr(&header), @intFromPtr(&caps))) == .SUCCESS;
}

/// Exit 0 when the preview and the rollback both name Errno 1.
/// Exit 77 when this process cannot enter a user namespace.
fn stickyChild(a: Allocator, root: []const u8, restored: bool, to: bool, ready: linux.fd_t, go: linux.fd_t) noreturn {
    if (linux.errno(linux.unshare(linux.CLONE.NEWUSER)) != .SUCCESS) linux.exit_group(77);
    _ = linux.write(ready, "r", 1);
    var b: [1]u8 = undefined;
    if (linux.read(go, &b, 1) != 1 or b[0] != 'g') linux.exit_group(77);
    const demo = std.fs.path.join(a, &.{ root, "software", "demo" }) catch linux.exit_group(1);
    const intent = a.print("{s}/.1.a.swap-intent", .{demo}) catch linux.exit_group(1);
    const got = oneRunIntentWhy(a, root, restored, to, .sticky_dir);
    _ = effectiveCaps(true);
    _ = giveAway(demo, 0);
    _ = giveAway(intent, 0);
    chmod(demo, 0o755) catch {};
    const why = got catch linux.exit_group(1);
    const want = a.print("rollback failed and the published tree could not be restored: cannot clear swap intent {s}: [Errno 1] Operation not permitted: '{s}'", .{ intent, intent }) catch linux.exit_group(1);
    linux.exit_group(if (std.mem.eql(u8, want, why[0]) and std.mem.eql(u8, why[1], why[0])) 0 else 1);
}

test "a one-run preview names Errno 1 for a sticky swap-intent parent owned by another user" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_]bool{ true, false }) |restored| for ([_]bool{ false, true }) |to| {
        const root = try a.print("/tmp/esr-one-run-sticky-{d}-{}-{}", .{ linux.getpid(), restored, to });
        defer fsx.deleteTree(a, fsx.cwd, root) catch {};
        var ready: [2]linux.fd_t = undefined;
        var go: [2]linux.fd_t = undefined;
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&ready, .{ .CLOEXEC = true })));
        defer sys.close(ready[0]);
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&go, .{ .CLOEXEC = true })));
        defer sys.close(go[0]);
        defer sys.close(go[1]);
        const rc = linux.fork();
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
        if (rc == 0) stickyChild(a, root, restored, to, ready[1], go[0]);
        sys.close(ready[1]);
        var b: [1]u8 = undefined;
        const entered = linux.read(ready[0], &b, 1) == 1;
        const mapped = entered and mapChild(a, @intCast(rc));
        _ = linux.write(go[1], if (mapped) "g" else "n", 1);
        var status: i32 = 0;
        _ = linux.waitpid(@intCast(rc), &status, 0);
        const bits: u32 = @bitCast(status);
        if (bits == 77 << 8) return error.SkipZigTest;
        try std.testing.expectEqual(@as(u32, 0), bits);
    };
}

test "a one-run preview names Errno 1 for an immutable or append-only swap intent" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const flag_probe = try a.print("/tmp/esr-flag-probe-{d}", .{linux.getpid()});
    defer {
        _ = setInodeFlags(flag_probe, 0);
        fsx.deleteTree(a, fsx.cwd, flag_probe) catch {};
    }
    try writeBytes(flag_probe, "x");
    if (!setInodeFlags(flag_probe, 0x10)) return error.SkipZigTest;
    if (!setInodeFlags(flag_probe, 0)) return error.SkipZigTest;
    for ([_]IntentGate{ .immutable_file, .append_file, .immutable_dir, .immutable_parent }) |gate| for ([_]bool{ true, false }) |restored| for ([_]bool{ false, true }) |to| {
        const root = try a.print("/tmp/esr-one-run-flag-{d}-{s}-{}-{}", .{ linux.getpid(), @tagName(gate), restored, to });
        defer fsx.deleteTree(a, fsx.cwd, root) catch {};
        const why = try oneRunIntentWhy(a, root, restored, to, gate);
        const intent = try a.print("{s}/software/demo/.1.a.swap-intent", .{root});
        const want = try a.print("rollback failed and the published tree could not be restored: cannot clear swap intent {s}: [Errno 1] Operation not permitted: '{s}'", .{ intent, intent });
        try std.testing.expectEqualStrings(want, why[0]);
        try std.testing.expectEqualStrings(why[1], why[0]);
    };
}

test "a one-run preview refuses a directory swap intent as rollback does" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_]bool{ true, false }) |restored| for ([_]bool{ false, true }) |to| {
        const root = try a.print("/tmp/esr-one-run-intent-{d}-{}-{}", .{ linux.getpid(), restored, to });
        defer fsx.deleteTree(a, fsx.cwd, root) catch {};
        const why = try oneRunIntentWhy(a, root, restored, to, .plain_dir);
        try std.testing.expect(std.mem.startsWith(u8, why[0], "rollback failed and the published tree could not be restored: cannot clear swap intent "));
        try std.testing.expectEqualStrings(why[1], why[0]);
    };
}

const rofs_ms_rdonly: u32 = 1;
const rofs_ms_nosuid: u32 = 1 << 1;
const rofs_ms_nodev: u32 = 1 << 2;
const rofs_ms_noexec: u32 = 1 << 3;
const rofs_ms_remount: u32 = 1 << 5;
const rofs_ms_noatime: u32 = 1 << 10;
const rofs_ms_nodiratime: u32 = 1 << 11;
const rofs_ms_bind: u32 = 1 << 12;
const rofs_ms_rec: u32 = 1 << 14;
const rofs_ms_private: u32 = 1 << 18;
const rofs_ms_relatime: u32 = 1 << 21;

fn rofsMount(source: ?[*:0]const u8, target: [*:0]const u8, flags: u32) bool {
    return linux.errno(linux.mount(source, target, null, flags, 0)) == .SUCCESS;
}

fn rofsWriteMap(path: []const u8, text: []const u8) bool {
    writeBytes(path, text) catch return false;
    return true;
}

/// Enter a user and mount namespace and bind the demo directory onto itself read-only.
/// Returns false when this process cannot set that mount up.
fn enterReadOnlyDemo(a: Allocator, demo: []const u8) bool {
    const uid = linux.getuid();
    const gid = linux.getgid();
    if (linux.errno(linux.unshare(linux.CLONE.NEWUSER)) != .SUCCESS) return false;
    if (!rofsWriteMap("/proc/self/setgroups", "deny")) return false;
    const uid_map = a.print("0 {d} 1\n", .{uid}) catch return false;
    const gid_map = a.print("0 {d} 1\n", .{gid}) catch return false;
    if (!rofsWriteMap("/proc/self/uid_map", uid_map)) return false;
    if (!rofsWriteMap("/proc/self/gid_map", gid_map)) return false;
    if (linux.errno(linux.unshare(linux.CLONE.NEWNS)) != .SUCCESS) return false;
    if (!rofsMount(null, "/", rofs_ms_rec | rofs_ms_private)) return false;
    var zb: [sys.path_max:0]u8 = undefined;
    const z = sys.z(&zb, demo) catch return false;
    if (!rofsMount(z.ptr, z.ptr, rofs_ms_bind | rofs_ms_rec)) return false;
    const sf = fsx.statfs(demo) catch return false;
    const flags: u64 = @bitCast(sf.flags);
    const ST = common.fsprofile.ST;
    var locked: u32 = 0;
    if (flags & ST.nosuid != 0) locked |= rofs_ms_nosuid;
    if (flags & ST.nodev != 0) locked |= rofs_ms_nodev;
    if (flags & ST.noexec != 0) locked |= rofs_ms_noexec;
    if (flags & ST.noatime != 0) locked |= rofs_ms_noatime;
    if (flags & ST.nodiratime != 0) locked |= rofs_ms_nodiratime;
    if (flags & ST.relatime != 0) locked |= rofs_ms_relatime;
    if (!rofsMount(z.ptr, z.ptr, rofs_ms_bind | rofs_ms_remount | rofs_ms_rdonly | locked)) return false;
    const again = fsx.statfs(demo) catch return false;
    if (again.flags & 0x1 == 0) return false;
    if (linux.errno(linux.unshare(linux.CLONE.NEWUSER)) != .SUCCESS) return false;
    if (!rofsWriteMap("/proc/self/setgroups", "deny")) return false;
    const back_uid = a.print("{d} 0 1\n", .{uid}) catch return false;
    const back_gid = a.print("{d} 0 1\n", .{gid}) catch return false;
    if (!rofsWriteMap("/proc/self/uid_map", back_uid)) return false;
    if (!rofsWriteMap("/proc/self/gid_map", back_gid)) return false;
    return true;
}

/// Preview the run named a and then roll it back, with software/demo bind-mounted read-only.
/// The retired path has no swap intent.
fn oneRunReadOnlyIntentWhy(a: Allocator, root: []const u8, restored: bool, to: bool) ![2][]const u8 {
    const software = try std.fs.path.join(a, &.{ root, "software" });
    const modules = try std.fs.path.join(a, &.{ root, "modules" });
    const state_root = try std.fs.path.join(a, &.{ root, "state" });
    const demo = try std.fs.path.join(a, &.{ software, "demo" });
    const live = try std.fs.path.join(a, &.{ demo, "1" });
    const kept = try std.fs.path.join(a, &.{ demo, ".1.t" });
    const retired = try std.fs.path.join(a, &.{ demo, ".1.a" });
    const module_parent = try std.fs.path.join(a, &.{ modules, "all", "demo" });
    const module = try std.fs.path.join(a, &.{ module_parent, "1.lua" });
    try atomic.makedirs(module_parent);
    try atomic.makedirs(live);
    try atomic.makedirs(retired);
    try stampRun(a, if (restored) retired else live, "a");
    try writeRunJournal(a, state_root, "t", try ownerJournal(a, "t", state_root, software, modules, live, kept, module, 1, 0, false));
    try writeRunJournal(a, state_root, "a", try ownerJournal(a, "a", state_root, software, modules, live, retired, module, 2, 0, false));
    const journal_path = try std.fs.path.join(a, &.{ state_root, "runs", "a", "journal.json" });
    const journal_text = try fileText(a, journal_path);
    const intent = try a.print("{s}.swap-intent", .{retired});
    try std.testing.expectEqualStrings("missing", kind(intent));
    if (!enterReadOnlyDemo(a, demo)) return error.SkipZigTest;
    const env = testEnv();
    var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    const log_path = try std.fs.path.join(a, &.{ root, "rollback.log" });
    const log_fd = try sys.openat(fsx.cwd, log_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    defer sys.close(log_fd);
    const saved_out = linux.dup(1);
    try std.testing.expect(linux.errno(saved_out) == .SUCCESS);
    defer _ = linux.close(@intCast(saved_out));
    var why: [2][]const u8 = undefined;
    for (0..2) |pass| {
        var r = testRun(a, &ctx, env, .{ .dict = &.{} });
        r.spec.state_root = state_root;
        r.spec.software = software;
        r.spec.modules = modules;
        if (!to) {
            const loaded = admin.loadRunJournal(a, state_root, "a");
            r.path = loaded.path;
            r.journal = loaded.journal;
        }
        try std.testing.expect(linux.errno(linux.dup2(@intCast(log_fd), 1)) == .SUCCESS);
        const got = if (to)
            (if (pass == 0) previewRollbackTo(&r, "t") else rollbackTo(&r, "t"))
        else
            (if (pass == 0) previewRollbackRun(&r) else rollbackRun(&r));
        try std.testing.expect(linux.errno(linux.dup2(@intCast(saved_out), 1)) == .SUCCESS);
        try std.testing.expectError(error.NeedsIntervention, got);
        if (pass == 0) {
            try std.testing.expectEqual(@as(usize, 0), (try fileText(a, log_path)).len);
            try std.testing.expectEqualStrings(journal_text, try fileText(a, journal_path));
        }
        why[pass] = r.why;
    }
    try std.testing.expectEqualStrings("missing", kind(intent));
    return why;
}

/// The child exits 0 when the preview and the rollback both name Errno 30.
/// It exits 77 when this process cannot bind software/demo read-only.
fn readOnlyIntentChild(a: Allocator, root: []const u8, restored: bool, to: bool) noreturn {
    const intent = a.print("{s}/software/demo/.1.a.swap-intent", .{root}) catch linux.exit_group(1);
    const why = oneRunReadOnlyIntentWhy(a, root, restored, to) catch |err| {
        linux.exit_group(if (err == error.SkipZigTest) 77 else 1);
    };
    const want = a.print("rollback failed and the published tree could not be restored: cannot clear swap intent {s}: [Errno 30] Read-only file system: '{s}'", .{ intent, intent }) catch linux.exit_group(1);
    linux.exit_group(if (std.mem.eql(u8, want, why[0]) and std.mem.eql(u8, why[1], why[0])) 0 else 1);
}

test "a one-run preview names Errno 30 for a missing swap intent on a read-only mount" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_]bool{ true, false }) |restored| for ([_]bool{ false, true }) |to| {
        const root = try a.print("/tmp/esr-one-run-rofs-{d}-{}-{}", .{ linux.getpid(), restored, to });
        defer fsx.deleteTree(a, fsx.cwd, root) catch {};
        const rc = linux.fork();
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
        if (rc == 0) readOnlyIntentChild(a, root, restored, to);
        var status: i32 = 0;
        _ = linux.waitpid(@intCast(rc), &status, 0);
        const bits: u32 = @bitCast(status);
        if (bits == 77 << 8) return error.SkipZigTest;
        try std.testing.expectEqual(@as(u32, 0), bits);
    };
}

test "rollback --dry-run refuses a run that is not complete" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const journal = Py{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "run_id", .value = Py.s("r1") },
        .{ .key = "state", .value = Py.s("failed") },
    }) };
    const env: probe.Env = .{ .envp = empty_envp };
    var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    var r = testRun(a, &ctx, env, journal);
    try std.testing.expectError(error.Refused, previewRollbackRun(&r));
    try std.testing.expect(std.mem.indexOf(u8, r.why, "only a complete run can roll back") != null);
}

test "relsFromDryRun" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const rels = relsFromDryRun(a, " * [ ] /x/zlib-1.3.eb (module: zlib/1.3)\n * [R] /x/GCC.eb (module: Core | GCC/13)\nnoise\n * [F] /y.eb (module: a/b) \n");
    try std.testing.expectEqual(@as(usize, 3), rels.len);
    try std.testing.expectEqualStrings("Core/GCC/13", rels[1]);
}

// EasyBuild 5.4.2 on EESSI 2026.06, eb --dry-run [--robot] --rebuild
// pigz-2.8-GCCcore-15.2.0.eb; off a terminal, rich wraps at 80 columns.
const eessi_ecs = "/cvmfs/software.eessi.io/versions/2026.06/software/linux/x86_64/intel/sapphirerapids/software/EasyBuild/5.4.2/easybuild/easyconfigs";
const eessi_tail = "== Temporary log file(s) /tmp/eb-o62b5_19/easybuild-q30ibs1n.log* have been \nremoved.\n== Temporary directory /tmp/eb-o62b5_19 has been removed.\n";
const eessi_fold = "/cvmfs/software.eessi.io/versions/2026.06/software/linux/x86_64/intel/sapphirera\npids/software/EasyBuild/5.4.2/easybuild/easyconfigs/";

test "relsFromDryRun reads a wrapped entry whole" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const text = "Dry run: printing build status of easyconfigs\n * [R] \n" ++ eessi_fold ++
        "p/pigz/pigz-2.8-GCCcore-15.2\n.0.eb (module: pigz/2.8-GCCcore-15.2.0)\n" ++ eessi_tail;
    const rels = relsFromDryRun(arena_state.allocator(), text);
    try std.testing.expectEqual(@as(usize, 1), rels.len);
    try std.testing.expectEqualStrings("pigz/2.8-GCCcore-15.2.0", rels[0]);
}

test "strictlyInside leaves out the top directory itself" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const top = "/apps/demo/software";
    for ([_][]const u8{ top, top ++ "/", top ++ "/.", top ++ "/zlib/..", "/apps/demo/./software", "/apps/demo", "/apps/demo/softwarex", top ++ "/../other", "/" }) |path| {
        try std.testing.expect(!strictlyInside(a, path, top));
        try std.testing.expect(!strictlyInside(a, path, top ++ "/"));
    }
    for ([_][]const u8{ top ++ "/zlib", top ++ "/zlib/1", top ++ "/zlib/./1/" }) |path| {
        try std.testing.expect(strictlyInside(a, path, top));
        try std.testing.expect(strictlyInside(a, path, top ++ "/"));
    }
    try std.testing.expect(!strictlyInside(a, "/", "/"));
    try std.testing.expect(strictlyInside(a, "/apps", "/"));
}

test "liveAmongRels matches only the install path of a recorded module" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const software = "/apps/demo/software";
    const rels = [_]Py{ Py.s("zlib/1.3.1"), Py.s("demo/1/"), .null, Py.s(""), Py.s("."), Py.s("../other/1") };
    try std.testing.expect(liveAmongRels(a, software ++ "/zlib/1.3.1", software, &rels));
    try std.testing.expect(liveAmongRels(a, software ++ "/zlib/./1.3.1/", software ++ "/", &rels));
    try std.testing.expect(liveAmongRels(a, software ++ "/demo/1", software, &rels));
    try std.testing.expect(!liveAmongRels(a, software ++ "/other/2", software, &rels));
    try std.testing.expect(!liveAmongRels(a, software ++ "/zlib", software, &rels));
    try std.testing.expect(!liveAmongRels(a, software ++ "/zlib/1.3.1/lib", software, &rels));
    try std.testing.expect(!liveAmongRels(a, software, software, &rels));
    try std.testing.expect(!liveAmongRels(a, "/apps/demo/other/1", software, &rels));
    try std.testing.expect(!liveAmongRels(a, software ++ "/zlib/1.3.1", software, &.{}));
    try std.testing.expectEqualStrings("zlib/1.3.1, demo/1/, ., ../other/1", relsText(a, &rels));
    try std.testing.expectEqualStrings("none recorded", relsText(a, &.{}));
}

test "relsFromDryRun leaves out installed dependencies" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const header = "Dry run: printing build status of easyconfigs and dependencies\n";
    const whole = header ++
        " * [x] " ++ eessi_ecs ++ "/m/M4/M4-1.4.20.eb (module: M4/1.4.20)\n" ++
        " * [x] " ++ eessi_ecs ++ "/g/GCCcore/GCCcore-15.2.0.eb (module: GCCcore/15.2.0)\n" ++
        " * [R] " ++ eessi_ecs ++ "/p/pigz/pigz-2.8-GCCcore-15.2.0.eb (module: pigz/2.8-GCCcore-15.2.0)\n" ++ eessi_tail;
    const wrapped = header ++
        " * [x] \n" ++ eessi_fold ++ "m/M4/M4-1.4.20.eb (module: \nM4/1.4.20)\n" ++
        " * [x] \n" ++ eessi_fold ++ "g/GCCcore/GCCcore-15.2.0.eb \n(module: GCCcore/15.2.0)\n" ++
        " * [R] \n" ++ eessi_fold ++ "p/pigz/pigz-2.8-GCCcore-15.2\n.0.eb (module: pigz/2.8-GCCcore-15.2.0)\n" ++ eessi_tail;
    for ([_][]const u8{ whole, wrapped }) |text| {
        const rels = relsFromDryRun(a, text);
        try std.testing.expectEqual(@as(usize, 1), rels.len);
        try std.testing.expectEqualStrings("pigz/2.8-GCCcore-15.2.0", rels[0]);
    }
}

test "relsFromDryRun ends an entry at the next entry or log line" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const rels = relsFromDryRun(arena_state.allocator(), " * [R] /x/a.eb (module: a/1\n * [ ] /x/b.eb (module: \nb/1)\n * [F] /x/c.eb\n== done\n(module: c/1)\n");
    try std.testing.expectEqual(@as(usize, 1), rels.len);
    try std.testing.expectEqualStrings("b/1", rels[0]);
}

// EasyBuild 5.4.2, eb --extended-dry-run Top-1.0-GCCcore-15.2.0.eb
// --robot=$HOME/easyconfigs: --rebuild --stop=fetch --ignore-locks, where Top
// needs Dep and neither is installed: the output of each easyconfig up to its
// first step, and the summary; whole, and wrapped at 24 columns.
const extended_whole =
    "== resolving dependencies ...\n" ++
    "\n" ++
    "== processing EasyBuild easyconfig /home/alice/easyconfigs/Dep-1.0-GCCcore-15.2.0.eb\n" ++
    "\n" ++
    "Important note: the actual build & install procedure that will be performed may diverge\n" ++
    "(slightly) from what is outlined below, due to conditions in the easyblock which are\n" ++
    "incorrectly handled in a dry run.\n" ++
    "Any errors that may occur are ignored and reported as warnings, on a per-step basis.\n" ++
    "Please be aware of this, and only use the information below for quick debugging purposes.\n" ++
    "\n" ++
    "*** DRY RUN using 'Binary' easyblock (easybuild.easyblocks.generic.binary @ /opt/easybuild/lib/python3.12/site-packages/easybuild/easyblocks/generic/binary.py) ***\n" ++
    "\n" ++
    "== building and installing Dep/1.0-GCCcore-15.2.0...\n" ++
    "  >> installation prefix: /tmp/eb-0yw4vdhi/__ROOT__/opt/site/software/Dep/1.0-GCCcore-15.2.0\n" ++
    "fetching files and verifying checksums... [DRY RUN]\n" ++
    "\n" ++
    "== processing EasyBuild easyconfig /home/alice/easyconfigs/Top-1.0-GCCcore-15.2.0.eb\n" ++
    "\n" ++
    "Important note: the actual build & install procedure that will be performed may diverge\n" ++
    "(slightly) from what is outlined below, due to conditions in the easyblock which are\n" ++
    "incorrectly handled in a dry run.\n" ++
    "Any errors that may occur are ignored and reported as warnings, on a per-step basis.\n" ++
    "Please be aware of this, and only use the information below for quick debugging purposes.\n" ++
    "\n" ++
    "*** DRY RUN using 'Binary' easyblock (easybuild.easyblocks.generic.binary @ /opt/easybuild/lib/python3.12/site-packages/easybuild/easyblocks/generic/binary.py) ***\n" ++
    "\n" ++
    "== building and installing Top/1.0-GCCcore-15.2.0...\n" ++
    "  >> installation prefix: /tmp/eb-0yw4vdhi/__ROOT__/opt/site/software/Top/1.0-GCCcore-15.2.0\n" ++
    "fetching files and verifying checksums... [DRY RUN]\n" ++
    "\n" ++
    "== Build succeeded for 2 out of 2 (total: 0 secs)\n" ++
    "== Summary:\n" ++
    "   * [SUCCESS] Dep/1.0-GCCcore-15.2.0\n" ++
    "   * [SUCCESS] Top/1.0-GCCcore-15.2.0\n";
const extended_24 =
    "== resolving \ndependencies ...\n" ++
    "\n" ++
    "== processing EasyBuild \neasyconfig \n/home/alice/easyconfigs/\nDep-1.0-GCCcore-15.2.0.e\nb\n" ++
    "\n" ++
    "Important note: the \nactual build & install \nprocedure that will be \nperformed may diverge\n" ++
    "(slightly) from what is \noutlined below, due to \nconditions in the \neasyblock which are\n" ++
    "incorrectly handled in a \ndry run.\n" ++
    "Any errors that may \noccur are ignored and \nreported as warnings, on \na per-step basis.\n" ++
    "Please be aware of this, \nand only use the \ninformation below for \nquick debugging \npurposes.\n" ++
    "\n" ++
    "*** DRY RUN using \n'Binary' easyblock \n(easybuild.easyblocks.ge\nneric.binary @ \n/opt/easybuild/lib/pytho\nn3.12/site-packages/easy\nbuild/easyblocks/generic\n/binary.py) ***\n" ++
    "\n" ++
    "== building and \ninstalling \nDep/1.0-GCCcore-15.2.0..\n.\n" ++
    "  >> installation \nprefix: \n/tmp/eb-0yw4vdhi/__ROOT_\n_/opt/site/software/Dep/\n1.0-GCCcore-15.2.0\n" ++
    "fetching files and \nverifying checksums... \n[DRY RUN]\n" ++
    "\n" ++
    "== processing EasyBuild \neasyconfig \n/home/alice/easyconfigs/\nTop-1.0-GCCcore-15.2.0.e\nb\n" ++
    "\n" ++
    "Important note: the \nactual build & install \nprocedure that will be \nperformed may diverge\n" ++
    "(slightly) from what is \noutlined below, due to \nconditions in the \neasyblock which are\n" ++
    "incorrectly handled in a \ndry run.\n" ++
    "Any errors that may \noccur are ignored and \nreported as warnings, on \na per-step basis.\n" ++
    "Please be aware of this, \nand only use the \ninformation below for \nquick debugging \npurposes.\n" ++
    "\n" ++
    "*** DRY RUN using \n'Binary' easyblock \n(easybuild.easyblocks.ge\nneric.binary @ \n/opt/easybuild/lib/pytho\nn3.12/site-packages/easy\nbuild/easyblocks/generic\n/binary.py) ***\n" ++
    "\n" ++
    "== building and \ninstalling \nTop/1.0-GCCcore-15.2.0..\n.\n" ++
    "  >> installation \nprefix: \n/tmp/eb-0yw4vdhi/__ROOT_\n_/opt/site/software/Top/\n1.0-GCCcore-15.2.0\n" ++
    "fetching files and \nverifying checksums... \n[DRY RUN]\n" ++
    "\n" ++
    "== Build succeeded for 2 \nout of 2 (total: 0 secs)\n" ++
    "== Summary:\n" ++
    "   * [SUCCESS] \nDep/1.0-GCCcore-15.2.0\n" ++
    "   * [SUCCESS] \nTop/1.0-GCCcore-15.2.0\n";

test "builtByExtendedDryRun names the modules it builds" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_][]const u8{ extended_whole, extended_24 }) |text| {
        const built = builtByExtendedDryRun(a, text);
        try std.testing.expectEqual(@as(usize, 2), built.len);
        try std.testing.expectEqualStrings("Dep/1.0-GCCcore-15.2.0", built[0]);
        try std.testing.expectEqualStrings("Top/1.0-GCCcore-15.2.0", built[1]);
    }
    try std.testing.expectEqual(@as(usize, 0), builtByExtendedDryRun(a, "== building and installing a/1\n== done\n").len);
}

test "dryRunModules keeps the status of each entry" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const modules = dryRunModules(arena_state.allocator(), " * [x] /x/M4.eb (module: M4/1.4.20)\n * [ ] /x/zlib.eb (module: \nzlib/1.3.1)\n * [R] /x/a.eb (module: a/1)\n");
    try std.testing.expectEqual(@as(usize, 3), modules.len);
    try std.testing.expectEqual(@as(u8, 'x'), modules[0].status);
    try std.testing.expectEqual(@as(u8, ' '), modules[1].status);
    try std.testing.expectEqualStrings("zlib/1.3.1", modules[1].rel);
    try std.testing.expectEqual(@as(u8, 'R'), modules[2].status);
}

// EasyBuild 5.4.2 with rich 15.0.0, FORCE_COLOR=1 and TERM=xterm-256color,
// the output that tests/test_dry_run_lines.py has as COLOR_REBUILD,
// COLOR_ROBOT and COLOR_EXTENDED. Once FORCE_COLOR is set and not empty,
// rich writes ANSI escape sequences to a pipe too, and still wraps the lines
// at 80 columns.
const color_rebuild =
    "== Temporary log file in case of crash /tmp/eb-0uh_10us/easybuild-vkclmi_q.log\n" ++
    "== found valid index for \x1b[35m/opt/easybuild/easybuild/\x1b[0m\x1b[95measyconfigs\x1b[0m, so using it\x1b[33m...\x1b[0m\n" ++
    "== found valid index for \x1b[35m/opt/easybuild/easybuild/\x1b[0m\x1b[95measyconfigs\x1b[0m, so using it\x1b[33m...\x1b[0m\n" ++
    "Dry run: printing build status of easyconfigs\n" ++
    " * \x1b[1m[\x1b[0mR\x1b[1m]\x1b[0m \x1b[35m/home/alice/easyconfigs/\x1b[0m\x1b[95mExample-1.0-GCCcore-15.2.0.eb\x1b[0m \x1b[1m(\x1b[0mmodule: \n" ++
    "Example/\x1b[1;36m1.0\x1b[0m-GCCcore-\x1b[1;36m15.2\x1b[0m.\x1b[1;36m0\x1b[0m\x1b[1m)\x1b[0m\n" ++
    "== Temporary log \x1b[1;35mfile\x1b[0m\x1b[1m(\x1b[0ms\x1b[1m)\x1b[0m \x1b[35m/tmp/eb-0uh_10us/\x1b[0m\x1b[95measybuild-vkclmi_q.log\x1b[0m* have been \n" ++
    "removed.\n" ++
    "== Temporary directory \x1b[35m/tmp/\x1b[0m\x1b[95meb-0uh_10us\x1b[0m has been removed.\n";
const color_robot =
    "== Temporary log file in case of crash /tmp/eb-x1zw5cqf/easybuild-4u5bzs64.log\n" ++
    "== found valid index for \x1b[35m/opt/easybuild/easybuild/\x1b[0m\x1b[95measyconfigs\x1b[0m, so using it\x1b[33m...\x1b[0m\n" ++
    "== found valid index for \x1b[35m/opt/easybuild/easybuild/\x1b[0m\x1b[95measyconfigs\x1b[0m, so using it\x1b[33m...\x1b[0m\n" ++
    "Dry run: printing build status of easyconfigs and dependencies\n" ++
    " * \x1b[1m[\x1b[0m \x1b[1m]\x1b[0m \x1b[35m/opt/easybuild/easybuild/easyconfigs/m/M4/\x1b[0m\x1b[95mM4-1.4.20.eb\x1b[0m \x1b[1m(\x1b[0mmodule: \n" ++
    "M4/\x1b[1;36m1.4\x1b[0m.\x1b[1;36m20\x1b[0m\x1b[1m)\x1b[0m\n" ++
    " * \x1b[1m[\x1b[0m \x1b[1m]\x1b[0m \x1b[35m/opt/easybuild/easybuild/easyconfigs/z/zlib/\x1b[0m\x1b[95mzlib-1.3.1.eb\x1b[0m \x1b[1m(\x1b[0mmodule: \n" ++
    "zlib/\x1b[1;36m1.3\x1b[0m.\x1b[1;36m1\x1b[0m\x1b[1m)\x1b[0m\n" ++
    " * \x1b[1m[\x1b[0m \x1b[1m]\x1b[0m \x1b[35m/opt/easybuild/easybuild/easyconfigs/m/M4/\x1b[0m\x1b[95mM4-1.4.19.eb\x1b[0m \x1b[1m(\x1b[0mmodule: \n" ++
    "M4/\x1b[1;36m1.4\x1b[0m.\x1b[1;36m19\x1b[0m\x1b[1m)\x1b[0m\n" ++
    " * \x1b[1m[\x1b[0m \x1b[1m]\x1b[0m \x1b[35m/opt/easybuild/easybuild/easyconfigs/b/Bison/\x1b[0m\x1b[95mBison-3.8.2.eb\x1b[0m \x1b[1m(\x1b[0mmodule: \n" ++
    "Bison/\x1b[1;36m3.8\x1b[0m.\x1b[1;36m2\x1b[0m\x1b[1m)\x1b[0m\n" ++
    " * \x1b[1m[\x1b[0m \x1b[1m]\x1b[0m \x1b[35m/opt/easybuild/easybuild/easyconfigs/f/flex/\x1b[0m\x1b[95mflex-2.6.4.eb\x1b[0m \x1b[1m(\x1b[0mmodule: \n" ++
    "flex/\x1b[1;36m2.6\x1b[0m.\x1b[1;36m4\x1b[0m\x1b[1m)\x1b[0m\n" ++
    " * \x1b[1m[\x1b[0m \x1b[1m]\x1b[0m \x1b[35m/opt/easybuild/easybuild/easyconfigs/b/binutils/\x1b[0m\x1b[95mbinutils-2.45.eb\x1b[0m \x1b[1m(\x1b[0mmodule:\n" ++
    "binutils/\x1b[1;36m2.45\x1b[0m\x1b[1m)\x1b[0m\n" ++
    " * \x1b[1m[\x1b[0m \x1b[1m]\x1b[0m \x1b[35m/opt/easybuild/easybuild/easyconfigs/g/GCCcore/\x1b[0m\x1b[95mGCCcore-15.2.0.eb\x1b[0m \x1b[1m(\x1b[0mmodule:\n" ++
    "GCCcore/\x1b[1;36m15.2\x1b[0m.\x1b[1;36m0\x1b[0m\x1b[1m)\x1b[0m\n" ++
    " * \x1b[1m[\x1b[0mR\x1b[1m]\x1b[0m \x1b[35m/home/alice/easyconfigs/\x1b[0m\x1b[95mExample-1.0-GCCcore-15.2.0.eb\x1b[0m \x1b[1m(\x1b[0mmodule: \n" ++
    "Example/\x1b[1;36m1.0\x1b[0m-GCCcore-\x1b[1;36m15.2\x1b[0m.\x1b[1;36m0\x1b[0m\x1b[1m)\x1b[0m\n" ++
    "== Temporary log \x1b[1;35mfile\x1b[0m\x1b[1m(\x1b[0ms\x1b[1m)\x1b[0m \x1b[35m/tmp/eb-x1zw5cqf/\x1b[0m\x1b[95measybuild-4u5bzs64.log\x1b[0m* have been \n" ++
    "removed.\n" ++
    "== Temporary directory \x1b[35m/tmp/\x1b[0m\x1b[95meb-x1zw5cqf\x1b[0m has been removed.\n";
const color_extended =
    "== Temporary log file in case of crash /tmp/eb-tz2pzp7y/easybuild-_v17l6i5.log\n" ++
    "file \x1b[35m/tmp/eb-tz2pzp7y/\x1b[0m\x1b[95mfake_vsc_mleiqnwz\x1b[0m removed\n" ++
    "== found valid index for \x1b[35m/opt/easybuild/easybuild/\x1b[0m\x1b[95measyconfigs\x1b[0m, so using it\x1b[33m...\x1b[0m\n" ++
    "== found valid index for \x1b[35m/opt/easybuild/easybuild/\x1b[0m\x1b[95measyconfigs\x1b[0m, so using it\x1b[33m...\x1b[0m\n" ++
    "== resolving dependencies \x1b[33m...\x1b[0m\n" ++
    "\n" ++
    "== processing EasyBuild easyconfig \n" ++
    "\x1b[35m/opt/easybuild/easybuild/easyconfigs/m/M4/\x1b[0m\x1b[95mM4-1.4.20.eb\x1b[0m\n" ++
    "\n" ++
    "Important note: the actual build & install procedure that will be performed may \n" ++
    "diverge\n" ++
    "\x1b[1m(\x1b[0mslightly\x1b[1m)\x1b[0m from what is outlined below, due to conditions in the easyblock which\n" ++
    "are\n" ++
    "incorrectly handled in a dry run.\n" ++
    "Any errors that may occur are ignored and reported as warnings, on a per-step \n" ++
    "basis.\n" ++
    "Please be aware of this, and only use the information below for quick debugging \n" ++
    "purposes.\n" ++
    "\n" ++
    "*** DRY RUN using \x1b[32m'ConfigureMake'\x1b[0m easyblock \n" ++
    "\x1b[1m(\x1b[0measybuild.easyblocks.generic.configuremake @ \n" ++
    "\x1b[35m/opt/easybuild/lib/python3.12/site-packages/easybuild/easyblocks/generic/\x1b[0m\x1b[95mconfigu\x1b[0m\n" ++
    "\x1b[95mremake.py\x1b[0m\x1b[1m)\x1b[0m ***\n" ++
    "\n" ++
    "== building and installing M4/\x1b[1;36m1.4\x1b[0m.\x1b[1;36m20\x1b[0m\x1b[33m...\x1b[0m\n" ++
    "  >> installation prefix: \x1b[35m/tmp/eb-tz2pzp7y/__ROOT__/opt/site/software/M4/\x1b[0m\x1b[95m1.4.20\x1b[0m\n" ++
    "fetching files and verifying checksums\x1b[33m...\x1b[0m \x1b[1m[\x1b[0mDRY RUN\x1b[1m]\x1b[0m\n" ++
    "== processing EasyBuild easyconfig \n" ++
    "\x1b[35m/home/alice/easyconfigs/\x1b[0m\x1b[95mExample-1.0-GCCcore-15.2.0.eb\x1b[0m\n" ++
    "\n" ++
    "Important note: the actual build & install procedure that will be performed may \n" ++
    "diverge\n" ++
    "\x1b[1m(\x1b[0mslightly\x1b[1m)\x1b[0m from what is outlined below, due to conditions in the easyblock which\n" ++
    "are\n" ++
    "incorrectly handled in a dry run.\n" ++
    "Any errors that may occur are ignored and reported as warnings, on a per-step \n" ++
    "basis.\n" ++
    "Please be aware of this, and only use the information below for quick debugging \n" ++
    "purposes.\n" ++
    "\n" ++
    "*** DRY RUN using \x1b[32m'Binary'\x1b[0m easyblock \x1b[1m(\x1b[0measybuild.easyblocks.generic.binary @ \n" ++
    "\x1b[35m/opt/easybuild/lib/python3.12/site-packages/easybuild/easyblocks/generic/\x1b[0m\x1b[95mbinary.\x1b[0m\n" ++
    "\x1b[95mpy\x1b[0m\x1b[1m)\x1b[0m ***\n" ++
    "\n" ++
    "== building and installing Example/\x1b[1;36m1.0\x1b[0m-GCCcore-\x1b[1;36m15.2\x1b[0m.\x1b[1;36m0\x1b[0m\x1b[33m...\x1b[0m\n" ++
    "  >> installation prefix: \n" ++
    "\x1b[35m/tmp/eb-tz2pzp7y/__ROOT__/opt/site/software/Example/\x1b[0m\x1b[95m1.0-GCCcore-15.2.0\x1b[0m\n" ++
    "fetching files and verifying checksums\x1b[33m...\x1b[0m \x1b[1m[\x1b[0mDRY RUN\x1b[1m]\x1b[0m\n" ++
    "== Build succeeded for \x1b[1;36m8\x1b[0m out of \x1b[1;36m8\x1b[0m \x1b[1m(\x1b[0mtotal: \x1b[1;36m7\x1b[0m mins \x1b[1;36m0\x1b[0m secs\x1b[1m)\x1b[0m\n" ++
    "== Summary:\n" ++
    "   * \x1b[1m[\x1b[0mSUCCESS\x1b[1m]\x1b[0m M4/\x1b[1;36m1.4\x1b[0m.\x1b[1;36m20\x1b[0m\n" ++
    "   * \x1b[1m[\x1b[0mSUCCESS\x1b[1m]\x1b[0m zlib/\x1b[1;36m1.3\x1b[0m.\x1b[1;36m1\x1b[0m\n" ++
    "   * \x1b[1m[\x1b[0mSUCCESS\x1b[1m]\x1b[0m M4/\x1b[1;36m1.4\x1b[0m.\x1b[1;36m19\x1b[0m\n" ++
    "   * \x1b[1m[\x1b[0mSUCCESS\x1b[1m]\x1b[0m Bison/\x1b[1;36m3.8\x1b[0m.\x1b[1;36m2\x1b[0m\n" ++
    "   * \x1b[1m[\x1b[0mSUCCESS\x1b[1m]\x1b[0m flex/\x1b[1;36m2.6\x1b[0m.\x1b[1;36m4\x1b[0m\n" ++
    "   * \x1b[1m[\x1b[0mSUCCESS\x1b[1m]\x1b[0m binutils/\x1b[1;36m2.45\x1b[0m\n" ++
    "   * \x1b[1m[\x1b[0mSUCCESS\x1b[1m]\x1b[0m GCCcore/\x1b[1;36m15.2\x1b[0m.\x1b[1;36m0\x1b[0m\n" ++
    "   * \x1b[1m[\x1b[0mSUCCESS\x1b[1m]\x1b[0m Example/\x1b[1;36m1.0\x1b[0m-GCCcore-\x1b[1;36m15.2\x1b[0m.\x1b[1;36m0\x1b[0m\n" ++
    "== Temporary log \x1b[1;35mfile\x1b[0m\x1b[1m(\x1b[0ms\x1b[1m)\x1b[0m \x1b[35m/tmp/eb-tz2pzp7y/\x1b[0m\x1b[95measybuild-_v17l6i5.log\x1b[0m* have been \n" ++
    "removed.\n" ++
    "== Temporary directory \x1b[35m/tmp/\x1b[0m\x1b[95meb-tz2pzp7y\x1b[0m has been removed.\n";

test "relsFromDryRun and builtByExtendedDryRun read rich's coloured output" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const rebuild = relsFromDryRun(a, color_rebuild);
    try std.testing.expectEqual(@as(usize, 1), rebuild.len);
    try std.testing.expectEqualStrings("Example/1.0-GCCcore-15.2.0", rebuild[0]);
    const want = [_][]const u8{ "M4/1.4.20", "zlib/1.3.1", "M4/1.4.19", "Bison/3.8.2", "flex/2.6.4", "binutils/2.45", "GCCcore/15.2.0", "Example/1.0-GCCcore-15.2.0" };
    const robot = dryRunModules(a, color_robot);
    try std.testing.expectEqual(want.len, robot.len);
    for (want, robot, 1..) |rel, m, n| {
        try std.testing.expectEqualStrings(rel, m.rel);
        try std.testing.expectEqual(@as(u8, if (n < want.len) ' ' else 'R'), m.status);
    }
    const built = builtByExtendedDryRun(a, color_extended);
    try std.testing.expectEqual(@as(usize, 2), built.len);
    try std.testing.expectEqualStrings("M4/1.4.20", built[0]);
    try std.testing.expectEqualStrings("Example/1.0-GCCcore-15.2.0", built[1]);
}

test "stripEscapes leaves out whole CSI and OSC sequences only" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // The cases of ESCAPES in tests/test_dry_run_lines.py.
    const cases = [_][2][]const u8{
        .{ "", "" },
        .{ "plain", "plain" },
        .{ "\x1b[1m[\x1b[0mR\x1b[1m]\x1b[0m", "[R]" },
        .{ "\x1b[4;94mhttps://x\x1b[0m", "https://x" },
        .{ "a\x1b[ qb", "ab" },
        .{ "\x1b]8;;file:///a\x1b\\a\x1b]8;;\x1b\\", "a" },
        .{ "\x1b]0;title\x07x", "x" },
        .{ "a\x1b[12", "a\x1b[12" },
        .{ "a\x1b[1\nm", "a\x1b[1\nm" },
        .{ "a\x1b]8;;x", "a\x1b]8;;x" },
        .{ "\x1b]8;;x\ny\x07", "\x1b]8;;x\ny\x07" },
        .{ "\x1b(B", "\x1b(B" },
        .{ "\x1b", "\x1b" },
        .{ "\x1b\x1b[1mx", "\x1bx" },
        .{ "\x1b]x\x1b[1my\x07", "\x1b]xy\x07" },
        .{ "\x1b[1m\u{e9}\x1b[0m", "\u{e9}" },
    };
    for (cases) |c| try std.testing.expectEqualStrings(c[1], stripEscapes(a, c[0]));
    const rels = relsFromDryRun(a, " * [R] \x1b]8;;file:///x/a.eb\x1b\\/x/a.eb\x1b]8;;\x1b\\ (module: \x1b]8;;x\x07a/1\x1b]8;;\x07)\n");
    try std.testing.expectEqual(@as(usize, 1), rels.len);
    try std.testing.expectEqualStrings("a/1", rels[0]);
}

test "dryRunEnv asks EasyBuild for basic output, and the build keeps the caller's" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const T = struct {
        fn style(envp: common.proc.Envp) ?[]const u8 {
            var i: usize = 0;
            while (envp[i]) |entry| : (i += 1) {
                const line = std.mem.span(entry);
                if (std.mem.startsWith(u8, line, "EASYBUILD_OUTPUT_STYLE=")) return line["EASYBUILD_OUTPUT_STYLE=".len..];
            }
            return null;
        }
    };
    const parent: common.proc.Envp = &[_:null]?[*:0]const u8{ "PATH=/bin", "FORCE_COLOR=0", "EASYBUILD_OUTPUT_STYLE=rich" };
    const env: probe.Env = .{ .envp = parent };
    var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    var r: R = .{ .a = a, .env = env, .ctx = &ctx, .spec = .{ .software = "/s", .modules = "/m", .state_root = "/st", .eb_args = &.{} } };
    try std.testing.expectEqualStrings("basic", T.style(try dryRunEnv(&r, "/tmp")).?);
    try std.testing.expectEqualStrings("rich", T.style(try childEnv(&r, env, "/gen/software", "/gen/modules", "/m")).?);
}

test "childEnv puts the live module files first on MODULEPATH" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const T = struct {
        fn modulepath(alloc: Allocator, parent: common.proc.Envp, eb_args: []const []const u8) !?[]const u8 {
            const env: probe.Env = .{ .envp = parent };
            var ctx: admin.Ctx = .{ .a = alloc, .env = env, .pause = .{ .env = env } };
            var r: R = .{ .a = alloc, .env = env, .ctx = &ctx, .spec = .{ .software = "/s", .modules = "/live/modules", .state_root = "/st", .eb_args = eb_args } };
            const envp = try childEnv(&r, env, "/gen/software", "/gen/modules", "/live/modules");
            var i: usize = 0;
            while (envp[i]) |entry| : (i += 1) {
                const line = std.mem.span(entry);
                if (std.mem.startsWith(u8, line, "MODULEPATH=")) return line["MODULEPATH=".len..];
            }
            return null;
        }
    };
    const expect = std.testing.expectEqualStrings;
    try expect("/live/modules/all:/m", (try T.modulepath(a, &[_:null]?[*:0]const u8{"MODULEPATH=/m"}, &.{"demo-1.eb"})).?);
    try expect("/live/modules/all", (try T.modulepath(a, &[_:null]?[*:0]const u8{"PATH=/bin"}, &.{})).?);
    try expect("/live/modules/all:/m", (try T.modulepath(a, &[_:null]?[*:0]const u8{"MODULEPATH=/live/modules/all:/m"}, &.{})).?);
    // The live directory is already on MODULEPATH, but a directory listed
    // earlier is searched first. The live entry moves to the front.
    try expect("/live/modules/all:/m:/other", (try T.modulepath(a, &[_:null]?[*:0]const u8{"MODULEPATH=/m:/live/modules/all:/other"}, &.{})).?);
    try expect("/live/modules/mods:/m", (try T.modulepath(a, &[_:null]?[*:0]const u8{ "MODULEPATH=/m:/live/modules/mods", "EASYBUILD_SUFFIX_MODULES_PATH=mods" }, &.{})).?);
    try expect("/live/modules/mods:/m", (try T.modulepath(a, &[_:null]?[*:0]const u8{ "MODULEPATH=/m", "EASYBUILD_SUFFIX_MODULES_PATH=mods" }, &.{})).?);
    try expect("/live/modules:/m", (try T.modulepath(a, &[_:null]?[*:0]const u8{ "MODULEPATH=/m", "EASYBUILD_SUFFIX_MODULES_PATH=" }, &.{})).?);
    try expect("/abs/two:/m", (try T.modulepath(a, &[_:null]?[*:0]const u8{ "MODULEPATH=/m", "EASYBUILD_SUFFIX_MODULES_PATH=mods" }, &.{ "demo-1.eb", "--suffix-modules-path", "one", "--suffix-modules-path=/abs/two" })).?);
    try expect("/live/modules/one:/m", (try T.modulepath(a, &[_:null]?[*:0]const u8{"MODULEPATH=/m"}, &.{ "--suffix-modules-path", "one" })).?);
    // EasyBuild never sees this one: filter_eb_args drops it as the value of --prefix.
    try expect("/live/modules/all:/m", (try T.modulepath(a, &[_:null]?[*:0]const u8{"MODULEPATH=/m"}, &.{ "--prefix", "--suffix-modules-path=x" })).?);
}

test "childEnv drops every live MODULEPATH copy and keeps empty components" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const T = struct {
        fn modulepath(alloc: Allocator, parent: common.proc.Envp) !?[]const u8 {
            const env: probe.Env = .{ .envp = parent };
            var ctx: admin.Ctx = .{ .a = alloc, .env = env, .pause = .{ .env = env } };
            var r: R = .{ .a = alloc, .env = env, .ctx = &ctx, .spec = .{ .software = "/s", .modules = "/live/modules", .state_root = "/st", .eb_args = &.{} } };
            const envp = try childEnv(&r, env, "/gen/software", "/gen/modules", "/live/modules");
            var i: usize = 0;
            while (envp[i]) |entry| : (i += 1) {
                const line = std.mem.span(entry);
                if (std.mem.startsWith(u8, line, "MODULEPATH=")) return line["MODULEPATH=".len..];
            }
            return null;
        }
    };
    const cases = [_]struct { line: [:0]const u8, want: []const u8 }{
        .{ .line = "MODULEPATH=/live/modules/all:/m:/live/modules/all", .want = "/live/modules/all:/m" },
        .{ .line = "MODULEPATH=/m:/live/modules/./all", .want = "/live/modules/all:/m" },
        .{ .line = "MODULEPATH=/live/modules/all/:/other", .want = "/live/modules/all:/other" },
        .{ .line = "MODULEPATH=a::b:", .want = "/live/modules/all:a::b:" },
        .{ .line = "MODULEPATH=/m/./x:", .want = "/live/modules/all:/m/./x:" },
    };
    var bad: usize = 0;
    for (cases) |c| {
        var entry = [_:null]?[*:0]const u8{c.line.ptr};
        const got = (try T.modulepath(a, &entry)).?;
        if (!std.mem.eql(u8, got, c.want)) {
            std.debug.print("MODULEPATH {s}\n  got  {s}\n  want {s}\n", .{ c.line, got, c.want });
            bad += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), bad);
}

test "childEnv fails rather than fall back to the parent environment" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const parent: common.proc.Envp = &[_:null]?[*:0]const u8{ "PATH=/bin", "EASYBUILD_PREFIX=/default", "MODULEPATH=/m" };
    const env: probe.Env = .{ .envp = parent };
    var ctx: admin.Ctx = .{ .a = arena_state.allocator(), .env = env, .pause = .{ .env = env } };
    // Every allocation failure point either fails the call or still yields
    // an environment that names the staged install paths.
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(arena_state.allocator(), .{ .fail_index = fail_index });
        var r: R = .{ .a = failing.allocator(), .env = env, .ctx = &ctx, .spec = .{ .software = "/s", .modules = "/m2", .state_root = "/st", .eb_args = &.{} } };
        const envp = childEnv(&r, env, "/gen/software", "/gen/modules", "/live/modules") catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        try std.testing.expect(envp != parent);
        var saw = false;
        var i: usize = 0;
        while (envp[i]) |entry| : (i += 1) {
            const line = std.mem.span(entry);
            if (std.mem.eql(u8, line, "EASYBUILD_INSTALLPATH_SOFTWARE=/gen/software")) saw = true;
            try std.testing.expect(!std.mem.startsWith(u8, line, "EASYBUILD_PREFIX="));
        }
        try std.testing.expect(saw);
        if (!failing.has_induced_failure) break;
    }
}

test "childEnvBuilder unsets EASYBUILD_BUILDPATH only when drop_buildpath is true" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const parent: common.proc.Envp = &[_:null]?[*:0]const u8{ "PATH=/bin", "EASYBUILD_BUILDPATH=/keep/me" };
    const env: probe.Env = .{ .envp = parent };
    var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    var r_keep: R = .{ .a = a, .env = env, .ctx = &ctx, .spec = .{ .software = "/s", .modules = "/m", .state_root = "/st", .eb_args = &.{} } };
    const b_keep = try childEnvBuilder(&r_keep, env, "/gen/software", "/gen/modules", "/m", false);
    try std.testing.expectEqualStrings("/keep/me", b_keep.get("EASYBUILD_BUILDPATH").?);
    const b_drop = try childEnvBuilder(&r_keep, env, "/gen/software", "/gen/modules", "/m", true);
    try std.testing.expect(b_drop.get("EASYBUILD_BUILDPATH") == null);
}

test "notADirectory says what the path is instead" {
    try std.testing.expectEqualStrings("missing", notADirectory("missing"));
    try std.testing.expectEqualStrings("a file", notADirectory("file"));
    try std.testing.expectEqualStrings("a symlink", notADirectory("symlink"));
    try std.testing.expectEqualStrings("a special file", notADirectory("other"));
}

test "availableBytes falls back to block_size and multiplies in u128 without overflow" {
    var info = std.mem.zeroes(StatFs);
    info.blocks_available = 10;
    info.block_size = 4096;
    info.fragment_size = 0;
    try std.testing.expectEqual(@as(u128, 40960), availableBytes(info));

    info.fragment_size = 1 << 30;
    info.blocks_available = 1 << 40;
    try std.testing.expectEqual(@as(u128, 1) << 70, availableBytes(info));
}

test "removeCreatedLinks surfaces unlink errors and keeps created true" {
    if (linux.geteuid() == 0) return;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try a.print("/tmp/esr-link-unlink-{d}", .{linux.getpid()});
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const dir = try std.fs.path.join(a, &.{ root, "tools", "demo" });
    try atomic.makedirs(dir);
    const target = try std.fs.path.join(a, &.{ root, "all", "demo", "1.lua" });
    const link = try std.fs.path.join(a, &.{ dir, "1.lua" });
    {
        var zt: [sys.path_max:0]u8 = undefined;
        var zl: [sys.path_max:0]u8 = undefined;
        _ = try sys.call(linux.symlinkat, .{ (try sys.z(&zt, target)).ptr, linux.AT.FDCWD, (try sys.z(&zl, link)).ptr });
    }
    try chmod(dir, 0o555);
    defer chmod(dir, 0o755) catch {};

    const parent: common.proc.Envp = &[_:null]?[*:0]const u8{};
    const env: probe.Env = .{ .envp = parent };
    var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    const link_item = Py{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "rel", .value = Py.s("tools/demo/1.lua") },
        .{ .key = "live_path", .value = Py.s(link) },
        .{ .key = "target", .value = Py.s(target) },
        .{ .key = "status", .value = Py.s("created") },
        .{ .key = "created", .value = .{ .bool = true } },
    }) };
    var r: R = .{
        .a = a,
        .env = env,
        .ctx = &ctx,
        .spec = .{ .software = "/s", .modules = "/m", .state_root = "/st", .eb_args = &.{} },
        .journal = .{ .dict = try a.dupe(Py.Entry, &.{
            .{ .key = "links_plan", .value = .{ .list = try a.dupe(Py, &.{link_item}) } },
        }) },
    };
    try std.testing.expectError(error.Os, removeCreatedLinks(&r));
    try std.testing.expect(std.mem.indexOf(u8, r.why, "[Errno 13] Permission denied:") != null);
    try std.testing.expect(pyfmt.truthy(pyfmt.get(r.list("links_plan")[0], "created")));
    try std.testing.expect(isKind(link, "symlink"));
}

fn writeBytes(path: []const u8, data: []const u8) !void {
    const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    defer sys.close(fd);
    try sys.writeAll(fd, data);
}

/// Journal version 2, bound to `dir`'s device and inode. `acl1` is `-` or
/// the hex of one access-list value.
fn writeSealAt(journal_path: []const u8, dir: []const u8, mode: u32, acl1: []const u8) !void {
    const st = try fsx.statAt(fsx.cwd, dir, false);
    var buf: [192]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "ebsr-seal 2\nmode {d}\ndev {d}\nino {d}\n0 -\n1 {s}\n2 -\n", .{ mode, st.dev, st.ino, acl1 });
    try writeBytes(journal_path, text);
}

const seal_acl_nfs4 = "736974652d6e6673342d61636c";

fn linkTo(target: []const u8, path: []const u8) !void {
    var zt: [sys.path_max:0]u8 = undefined;
    var zp: [sys.path_max:0]u8 = undefined;
    _ = try sys.call(linux.symlinkat, .{ (try sys.z(&zt, target)).ptr, linux.AT.FDCWD, (try sys.z(&zp, path)).ptr });
}

fn testRun(a: Allocator, ctx: *admin.Ctx, env: probe.Env, journal: Py) R {
    return .{
        .a = a,
        .env = env,
        .ctx = ctx,
        .spec = .{ .software = "/s", .modules = "/m", .state_root = "/st", .eb_args = &.{} },
        .journal = journal,
    };
}

const empty_envp: common.proc.Envp = &[_:null]?[*:0]const u8{};

fn testEnv() probe.Env {
    return .{ .envp = empty_envp };
}

test "a module file is hashed in chunks and a short limit is refused" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const dir = try fsx.mkdtemp(a, "/tmp", "ebsr-hash-");
    defer fsx.deleteTree(a, fsx.cwd, dir) catch {};
    const body = try a.alloc(u8, 70 * 1024);
    for (body, 0..) |*b, i| b.* = @truncate(i);
    const path = try std.fs.path.join(a, &.{ dir, "mod.lua" });
    try writeBytes(path, body);
    const env = testEnv();
    var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    var r = testRun(a, &ctx, env, .{ .dict = &.{} });
    const hashed = try readHashed(&r, path, module_byte_limit, .refuse, false);
    try std.testing.expectEqualStrings("", hashed.bytes);
    try std.testing.expectEqualStrings(sha(a, body), hashed.hash);
    try std.testing.expectEqualStrings(sha(a, body), try fileHash(&r, path));
    const empty = try std.fs.path.join(a, &.{ dir, "empty.lua" });
    try writeBytes(empty, "");
    try std.testing.expectEqualStrings(sha(a, ""), try fileHash(&r, empty));
    const small = try std.fs.path.join(a, &.{ dir, "small.lua" });
    try writeBytes(small, "01234567");
    try std.testing.expectError(error.Refused, readHashed(&r, small, 4, .refuse, true));
    try std.testing.expectEqualStrings(main_mod.osError(a, error.StreamTooLong, small), r.why);
    const live = try std.fs.path.join(a, &.{ dir, "live.lua" });
    const item = Py{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "rel", .value = Py.s("demo/1.lua") },
        .{ .key = "prepared", .value = Py.s(path) },
        .{ .key = "live_module", .value = Py.s(live) },
        .{ .key = "new_hash", .value = Py.s(sha(a, body)) },
        .{ .key = "existed", .value = .{ .bool = false } },
    }) };
    try writeNewModule(&r, item, .{});
    try std.testing.expectEqualStrings(sha(a, body), try fileHash(&r, live));
    const other = try std.fs.path.join(a, &.{ dir, "other.lua" });
    const bad = Py{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "rel", .value = Py.s("demo/1.lua") },
        .{ .key = "prepared", .value = Py.s(path) },
        .{ .key = "live_module", .value = Py.s(other) },
        .{ .key = "new_hash", .value = Py.s("00") },
        .{ .key = "existed", .value = .{ .bool = false } },
    }) };
    try std.testing.expectError(error.NeedsIntervention, writeNewModule(&r, bad, .{}));
    try std.testing.expect(isKind(other, "missing"));
}

fn fillPattern(body: []u8) void {
    for (body, 0..) |*b, i| b.* = @truncate(i *% 17 +% 3);
}

fn expectHashed(r: *R, path: []const u8, body: []const u8, limit: usize, keep: bool) !void {
    const hashed = try readHashed(r, path, limit, .refuse, keep);
    const digest = sha(r.a, body);
    try std.testing.expectEqualStrings(digest, hashed.hash);
    if (keep) {
        try std.testing.expectEqualSlices(u8, body, hashed.bytes);
        try std.testing.expectEqualStrings(digest, sha(r.a, hashed.bytes));
    } else {
        try std.testing.expectEqual(@as(usize, 0), hashed.bytes.len);
    }
}

fn expectTooLong(r: *R, path: []const u8, limit: usize, keep: bool, fail: ReadFail) !void {
    const want = if (fail == .refuse) error.Refused else error.Os;
    try std.testing.expectError(want, readHashed(r, path, limit, fail, keep));
    try std.testing.expectEqualStrings(main_mod.osError(r.a, error.StreamTooLong, path), r.why);
}

test "kept bytes match the hashed bytes and a chunk past the limit is refused" {
    try std.testing.expectEqual(@as(usize, 64 * 1024), hash_chunk_len);
    try std.testing.expectEqual(@as(usize, 1 << 30), module_byte_limit);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const dir = try fsx.mkdtemp(a, "/tmp", "ebsr-keep-");
    defer fsx.deleteTree(a, fsx.cwd, dir) catch {};
    const env = testEnv();
    var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    var r = testRun(a, &ctx, env, .{ .dict = &.{} });
    const lengths = [_]usize{
        0,
        1,
        hash_chunk_len - 1,
        hash_chunk_len,
        hash_chunk_len + 1,
        hash_chunk_len * 2,
    };
    for (lengths) |n| {
        const body = try a.alloc(u8, n);
        fillPattern(body);
        const path = try std.fmt.allocPrint(a, "{s}/n{d}.lua", .{ dir, n });
        try writeBytes(path, body);
        try expectHashed(&r, path, body, module_byte_limit, false);
        try expectHashed(&r, path, body, module_byte_limit, true);
        try std.testing.expectEqualStrings(sha(a, body), try fileHash(&r, path));
        if (n > 1) {
            const rev = try a.alloc(u8, n);
            for (body, 0..) |b, i| rev[n - 1 - i] = b;
            try std.testing.expect(!std.mem.eql(u8, sha(a, body), sha(a, rev)));
        }
        if (n > hash_chunk_len) {
            const full = sha(a, body);
            try std.testing.expect(!std.mem.eql(u8, full, sha(a, body[0..hash_chunk_len])));
            try std.testing.expect(!std.mem.eql(u8, full, sha(a, body[hash_chunk_len..])));
        }
    }
    const eight = "01234567";
    const small = try std.fs.path.join(a, &.{ dir, "eight.lua" });
    try writeBytes(small, eight);
    try expectHashed(&r, small, eight, eight.len, true);
    try expectHashed(&r, small, eight, eight.len, false);
    try expectTooLong(&r, small, eight.len - 1, true, .refuse);
    try expectTooLong(&r, small, 0, false, .os_fail);
    const one = try a.alloc(u8, hash_chunk_len);
    fillPattern(one);
    const one_path = try std.fs.path.join(a, &.{ dir, "one.lua" });
    try writeBytes(one_path, one);
    try expectHashed(&r, one_path, one, hash_chunk_len, true);
    try expectTooLong(&r, one_path, hash_chunk_len - 1, false, .refuse);
    const cross_n = hash_chunk_len + 10;
    const cross = try a.alloc(u8, cross_n);
    fillPattern(cross);
    const cross_path = try std.fs.path.join(a, &.{ dir, "cross.lua" });
    try writeBytes(cross_path, cross);
    try expectHashed(&r, cross_path, cross, cross_n, true);
    try expectHashed(&r, cross_path, cross, cross_n, false);
    try expectTooLong(&r, cross_path, cross_n - 1, true, .refuse);
    try expectTooLong(&r, cross_path, hash_chunk_len, false, .os_fail);
    const live = try std.fs.path.join(a, &.{ dir, "live.lua" });
    const item = Py{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "rel", .value = Py.s("demo/1.lua") },
        .{ .key = "prepared", .value = Py.s(cross_path) },
        .{ .key = "live_module", .value = Py.s(live) },
        .{ .key = "new_hash", .value = Py.s(sha(a, cross)) },
        .{ .key = "existed", .value = .{ .bool = false } },
    }) };
    try writeNewModule(&r, item, .{});
    const written = try readHashed(&r, live, module_byte_limit, .refuse, true);
    try std.testing.expectEqualSlices(u8, cross, written.bytes);
    try std.testing.expectEqualStrings(sha(a, cross), written.hash);
}

test "a hash-only read allocates only the digest" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const dir = try fsx.mkdtemp(a, "/tmp", "ebsr-drop-");
    defer fsx.deleteTree(a, fsx.cwd, dir) catch {};
    const body = try a.alloc(u8, hash_chunk_len * 3 + 5);
    fillPattern(body);
    const path = try std.fs.path.join(a, &.{ dir, "drop.lua" });
    try writeBytes(path, body);
    var counting = std.testing.FailingAllocator.init(a, .{});
    const env = testEnv();
    var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    var r = testRun(counting.allocator(), &ctx, env, .{ .dict = &.{} });
    const hashed = try readHashed(&r, path, module_byte_limit, .refuse, false);
    try std.testing.expectEqualStrings(sha(a, body), hashed.hash);
    try std.testing.expectEqual(@as(usize, 64), counting.allocated_bytes);
}

fn expectFlush(why: []const u8, dir: []const u8) !void {
    try std.testing.expect(std.mem.indexOf(u8, why, "Input/output error") != null);
    try std.testing.expect(std.mem.indexOf(u8, why, dir) != null);
}

test "a failed directory flush after a staged tree is renamed is reported" {
    try std.testing.expect(linux.geteuid() != 0);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var fused = try faultmount.mount(a, "stage", "/software");
    defer fused.stop();
    const staged = try std.fs.path.join(a, &.{ fused.mnt, "generations/r1/software/demo/1" });
    const live = try std.fs.path.join(a, &.{ fused.mnt, "software/demo/1" });
    const retired = try std.fs.path.join(a, &.{ fused.mnt, "software/.1.retired" });
    try atomic.makedirs(staged);
    try atomic.makedirs(std.fs.path.dirname(retired).?);
    try writeBytes(try std.fs.path.join(a, &.{ staged, ".eb-staged-rebuild-complete" }), "{\"run_id\":\"r1\"}\n");
    const env = testEnv();
    var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    const item = Py{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "rel", .value = Py.s("demo/1") },
        .{ .key = "staged", .value = Py.s(staged) },
        .{ .key = "retired", .value = Py.s(retired) },
        .{ .key = "live_software", .value = Py.s(live) },
    }) };
    const gen = std.fs.path.dirname(std.fs.path.dirname(std.fs.path.dirname(staged).?).?).?;
    var r = testRun(a, &ctx, env, .{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "generation_root", .value = Py.s(gen) },
    }) });
    try std.testing.expectError(error.Refused, prepareSwapSource(&r, item, "r1"));
    try expectFlush(r.why, std.fs.path.dirname(retired).?);
    try std.testing.expect(isKind(staged, "missing"));
    try std.testing.expect(isKind(retired, "dir"));
}

test "a failed flush of the source parent after a cross-directory rename is reported" {
    try std.testing.expect(linux.geteuid() != 0);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var fused = try faultmount.mountSkipping(a, "stage-source", "/generations/r1/software/demo", 1);
    defer fused.stop();
    const staged = try std.fs.path.join(a, &.{ fused.mnt, "generations/r1/software/demo/1" });
    const live = try std.fs.path.join(a, &.{ fused.mnt, "software/demo/1" });
    const retired = try std.fs.path.join(a, &.{ fused.mnt, "software/.1.retired" });
    try atomic.makedirs(staged);
    try atomic.makedirs(std.fs.path.dirname(retired).?);
    try writeBytes(try std.fs.path.join(a, &.{ staged, ".eb-staged-rebuild-complete" }), "{\"run_id\":\"r1\"}\n");
    const env = testEnv();
    var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    const item = Py{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "rel", .value = Py.s("demo/1") },
        .{ .key = "staged", .value = Py.s(staged) },
        .{ .key = "retired", .value = Py.s(retired) },
        .{ .key = "live_software", .value = Py.s(live) },
    }) };
    const gen = std.fs.path.dirname(std.fs.path.dirname(std.fs.path.dirname(staged).?).?).?;
    var r = testRun(a, &ctx, env, .{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "generation_root", .value = Py.s(gen) },
    }) });
    const source = std.fs.path.dirname(staged).?;
    try std.testing.expectError(error.Refused, prepareSwapSource(&r, item, "r1"));
    try expectFlush(r.why, source);
    try std.testing.expect(std.mem.indexOf(u8, r.why, std.fs.path.dirname(retired).?) == null);
    try std.testing.expect(isKind(staged, "missing"));
    try std.testing.expect(isKind(retired, "dir"));
}

test "a failed directory flush after a created module file is unlinked is reported" {
    try std.testing.expect(linux.geteuid() != 0);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var fused = try faultmount.mount(a, "module", "/modules");
    defer fused.stop();
    const dir = try std.fs.path.join(a, &.{ fused.mnt, "modules" });
    try atomic.makedirs(dir);
    const live = try std.fs.path.join(a, &.{ dir, "1.lua" });
    const body = "created-module\n";
    try writeBytes(live, body);
    const env = testEnv();
    var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    const item = Py{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "rel", .value = Py.s("demo/1.lua") },
        .{ .key = "live_module", .value = Py.s(live) },
        .{ .key = "new_hash", .value = Py.s(sha(a, body)) },
        .{ .key = "existed", .value = .{ .bool = false } },
    }) };
    var r = testRun(a, &ctx, env, .{ .dict = &.{} });
    try std.testing.expectError(error.Refused, restoreOldModule(&r, item, .{}));
    try expectFlush(r.why, dir);
    try std.testing.expect(isKind(live, "missing"));
}

test "a failed directory flush after a created link is unlinked is reported" {
    try std.testing.expect(linux.geteuid() != 0);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var fused = try faultmount.mount(a, "links", "/links");
    defer fused.stop();
    const dir = try std.fs.path.join(a, &.{ fused.mnt, "links" });
    try atomic.makedirs(dir);
    const target = try std.fs.path.join(a, &.{ fused.mnt, "all/1.lua" });
    const created = try std.fs.path.join(a, &.{ dir, "a.lua" });
    const rolled = try std.fs.path.join(a, &.{ dir, "b.lua" });
    try linkTo(target, created);
    try linkTo(target, rolled);
    const env = testEnv();
    var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    const first = Py{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "rel", .value = Py.s("links/a.lua") },
        .{ .key = "live_path", .value = Py.s(created) },
        .{ .key = "target", .value = Py.s(target) },
        .{ .key = "status", .value = Py.s("created") },
        .{ .key = "created", .value = .{ .bool = true } },
    }) };
    var removing = testRun(a, &ctx, env, .{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "links_plan", .value = .{ .list = try a.dupe(Py, &.{first}) } },
    }) });
    try std.testing.expectError(error.Os, removeCreatedLinks(&removing));
    try expectFlush(removing.why, dir);
    try std.testing.expect(pyfmt.truthy(pyfmt.get(removing.list("links_plan")[0], "created")));
    try std.testing.expect(isKind(created, "missing"));

    const second = Py{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "rel", .value = Py.s("links/b.lua") },
        .{ .key = "live_path", .value = Py.s(rolled) },
        .{ .key = "target", .value = Py.s(target) },
        .{ .key = "status", .value = Py.s("created") },
        .{ .key = "created", .value = .{ .bool = true } },
    }) };
    var rolling = testRun(a, &ctx, env, .{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "links_plan", .value = .{ .list = try a.dupe(Py, &.{second}) } },
    }) });
    try std.testing.expectError(error.Os, rollbackSteps(&rolling));
    try expectFlush(rolling.why, dir);
    try std.testing.expect(pyfmt.truthy(pyfmt.get(rolling.list("links_plan")[0], "created")));
    try std.testing.expect(isKind(rolled, "missing"));
}

test "a retry flushes the source parent again after the rename" {
    try std.testing.expect(linux.geteuid() != 0);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var fused = try faultmount.mountSkipping(a, "stage-retry", "/generations/r1/software/demo", 1);
    defer fused.stop();
    const staged = try std.fs.path.join(a, &.{ fused.mnt, "generations/r1/software/demo/1" });
    const live = try std.fs.path.join(a, &.{ fused.mnt, "software/demo/1" });
    const retired = try std.fs.path.join(a, &.{ fused.mnt, "software/.1.retired" });
    try atomic.makedirs(staged);
    try atomic.makedirs(std.fs.path.dirname(retired).?);
    try writeBytes(try std.fs.path.join(a, &.{ staged, ".eb-staged-rebuild-complete" }), "{\"run_id\":\"r1\"}\n");
    const env = testEnv();
    var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    const item = Py{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "rel", .value = Py.s("demo/1") },
        .{ .key = "staged", .value = Py.s(staged) },
        .{ .key = "retired", .value = Py.s(retired) },
        .{ .key = "live_software", .value = Py.s(live) },
    }) };
    const gen = std.fs.path.dirname(std.fs.path.dirname(std.fs.path.dirname(staged).?).?).?;
    var r = testRun(a, &ctx, env, .{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "generation_root", .value = Py.s(gen) },
    }) });
    const source = std.fs.path.dirname(staged).?;
    try std.testing.expectError(error.Refused, prepareSwapSource(&r, item, "r1"));
    try expectFlush(r.why, source);
    r.why = "";
    try std.testing.expectError(error.Refused, prepareSwapSource(&r, item, "r1"));
    try expectFlush(r.why, source);
    try std.testing.expect(isKind(staged, "missing"));
    try std.testing.expect(isKind(retired, "dir"));
}

test "a retry flushes the parent of a created link that is already gone" {
    try std.testing.expect(linux.geteuid() != 0);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var fused = try faultmount.mount(a, "link-retry", "/links");
    defer fused.stop();
    const dir = try std.fs.path.join(a, &.{ fused.mnt, "links" });
    try atomic.makedirs(dir);
    const target = try std.fs.path.join(a, &.{ fused.mnt, "all/1.lua" });
    const created = try std.fs.path.join(a, &.{ dir, "a.lua" });
    try linkTo(target, created);
    const env = testEnv();
    var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    const item = Py{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "rel", .value = Py.s("links/a.lua") },
        .{ .key = "live_path", .value = Py.s(created) },
        .{ .key = "target", .value = Py.s(target) },
        .{ .key = "status", .value = Py.s("created") },
        .{ .key = "created", .value = .{ .bool = true } },
    }) };
    var removing = testRun(a, &ctx, env, .{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "links_plan", .value = .{ .list = try a.dupe(Py, &.{item}) } },
    }) });
    try std.testing.expectError(error.Os, removeCreatedLinks(&removing));
    try expectFlush(removing.why, dir);
    try std.testing.expect(pyfmt.truthy(pyfmt.get(removing.list("links_plan")[0], "created")));
    try std.testing.expect(isKind(created, "missing"));
    removing.why = "";
    try std.testing.expectError(error.Os, removeCreatedLinks(&removing));
    try expectFlush(removing.why, dir);
    try std.testing.expect(pyfmt.truthy(pyfmt.get(removing.list("links_plan")[0], "created")));
}

const ResumePaths = struct {
    root: []const u8,
    software: []const u8,
    live: []const u8,
    staged: []const u8,
    retired: []const u8,
    modules: []const u8,
};

fn resumePaths(a: Allocator, label: []const u8) !ResumePaths {
    const root = try a.print("/tmp/esr-resume-{s}-{d}", .{ label, linux.getpid() });
    const software = try std.fs.path.join(a, &.{ root, "software" });
    return .{
        .root = root,
        .software = software,
        .live = try std.fs.path.join(a, &.{ software, "demo", "1" }),
        .staged = try std.fs.path.join(a, &.{ root, "generations", "r1", "software", "demo", "1" }),
        .retired = try std.fs.path.join(a, &.{ software, "demo", ".1.r1" }),
        .modules = try std.fs.path.join(a, &.{ root, "modules" }),
    };
}

test "an undone sealed rename restores the mode and flushes both parents" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try a.print("/tmp/esr-undo-flush-{d}", .{linux.getpid()});
    const gen = try std.fs.path.join(a, &.{ root, "gen" });
    const staged = try std.fs.path.join(a, &.{ gen, "software", "demo", "1" });
    const dest = try std.fs.path.join(a, &.{ root, "dest", "moved" });
    defer {
        chmod(staged, 0o755) catch {};
        chmod(dest, 0o755) catch {};
        fsx.deleteTree(a, fsx.cwd, root) catch {};
        test_mismatch = false;
        test_restore_mode_fail = false;
        test_reverse_rename_fail = false;
        undo_flush_fail_at = 0;
        undo_flush_count = 0;
    }
    try atomic.makedirs(staged);
    try atomic.makedirs(std.fs.path.dirname(dest).?);
    try chmod(staged, 0o555);
    const env = testEnv();
    var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    var r = testRun(a, &ctx, env, .{ .dict = &.{} });
    const held = try pinStageParent(gen, staged);
    defer sys.close(held.fd);
    test_mismatch = true;
    undo_flush_fail_at = 1;
    undo_flush_count = 0;
    const failed = moveSealed(&r, held, staged, dest);
    const st = try fsx.statAt(fsx.cwd, staged, false);
    try std.testing.expectEqual(@as(u32, 0o555), st.perm());
    try std.testing.expect(isKind(dest, "missing"));
    try std.testing.expectError(error.NeedsIntervention, failed);
    try std.testing.expectEqual(@as(usize, 3), undo_flush_count);
}

test "a failed mode restore still flushes and a failed reverse rename does not publish" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    defer {
        test_mismatch = false;
        test_restore_mode_fail = false;
        test_reverse_rename_fail = false;
        undo_flush_fail_at = 0;
        undo_flush_count = 0;
    }

    {
        const root = try a.print("/tmp/esr-mode-flush-{d}", .{linux.getpid()});
        const gen = try std.fs.path.join(a, &.{ root, "gen" });
        const staged = try std.fs.path.join(a, &.{ gen, "software", "demo", "1" });
        const dest = try std.fs.path.join(a, &.{ root, "dest", "moved" });
        defer {
            chmod(staged, 0o755) catch {};
            chmod(dest, 0o755) catch {};
            fsx.deleteTree(a, fsx.cwd, root) catch {};
        }
        try atomic.makedirs(staged);
        try atomic.makedirs(std.fs.path.dirname(dest).?);
        try chmod(staged, 0o555);
        const env = testEnv();
        var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
        var r = testRun(a, &ctx, env, .{ .dict = &.{} });
        const held = try pinStageParent(gen, staged);
        defer sys.close(held.fd);
        test_mismatch = true;
        test_restore_mode_fail = true;
        undo_flush_count = 0;
        const failed = moveSealed(&r, held, staged, dest);
        const st = try fsx.statAt(fsx.cwd, staged, false);
        try std.testing.expectEqual(@as(u32, 0o755), st.perm());
        try std.testing.expectEqual(@as(usize, 3), undo_flush_count);
        try std.testing.expect(isKind(dest, "missing"));
        try std.testing.expect(isKind(staged, "dir"));
        try std.testing.expectError(error.Refused, failed);
        test_mismatch = false;
        test_restore_mode_fail = false;
    }

    {
        const root = try a.print("/tmp/esr-rev-rename-{d}", .{linux.getpid()});
        defer fsx.deleteTree(a, fsx.cwd, root) catch {};
        const gen = try std.fs.path.join(a, &.{ root, "gen" });
        const staged = try std.fs.path.join(a, &.{ gen, "software", "demo", "1" });
        const live = try std.fs.path.join(a, &.{ root, "software", "demo", "1" });
        const retired = try std.fs.path.join(a, &.{ root, "software", ".1.retired" });
        try atomic.makedirs(staged);
        try atomic.makedirs(std.fs.path.dirname(live).?);
        try atomic.makedirs(std.fs.path.dirname(retired).?);
        try writeBytes(try std.fs.path.join(a, &.{ staged, ".eb-staged-rebuild-complete" }), "{\"run_id\":\"r1\"}\n");
        try writeBytes(try std.fs.path.join(a, &.{ staged, "PAYLOAD" }), "staged\n");
        const env = testEnv();
        var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
        const item = Py{ .dict = try a.dupe(Py.Entry, &.{
            .{ .key = "rel", .value = Py.s("demo/1") },
            .{ .key = "staged", .value = Py.s(staged) },
            .{ .key = "retired", .value = Py.s(retired) },
            .{ .key = "live_software", .value = Py.s(live) },
        }) };
        var r = testRun(a, &ctx, env, .{ .dict = try a.dupe(Py.Entry, &.{
            .{ .key = "generation_root", .value = Py.s(gen) },
        }) });
        test_mismatch = true;
        test_reverse_rename_fail = true;
        try std.testing.expectError(error.NeedsIntervention, prepareSwapSource(&r, item, "r1"));
        try std.testing.expect(isKind(staged, "missing"));
        try std.testing.expect(isKind(retired, "dir"));
        try std.testing.expect(isKind(live, "missing"));
        r.why = "";
        try std.testing.expectError(error.NeedsIntervention, prepareSwapSource(&r, item, "r1"));
        try std.testing.expect(isKind(live, "missing"));
        try std.testing.expect(isKind(retired, "dir"));
        try std.testing.expect(isKind(try std.fs.path.join(a, &.{ retired, "PAYLOAD" }), "file"));
    }
}

test "a final name swapped for a symlink leaves the outside directory mode unchanged" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try a.print("/tmp/esr-final-link-{d}", .{linux.getpid()});
    const victim = try std.fs.path.join(a, &.{ root, "outside", "victim" });
    defer {
        chmod(victim, 0o755) catch {};
        fsx.deleteTree(a, fsx.cwd, root) catch {};
    }
    const gen = try std.fs.path.join(a, &.{ root, "gen" });
    const staged = try std.fs.path.join(a, &.{ gen, "software", "demo", "1" });
    const dest = try std.fs.path.join(a, &.{ root, "dest", "moved" });
    try atomic.makedirs(std.fs.path.dirname(staged).?);
    try atomic.makedirs(victim);
    try atomic.makedirs(std.fs.path.dirname(dest).?);
    try chmod(victim, 0o555);
    // From software/demo, this names root/outside/victim. After the rename
    // the same relative text is resolved from root/dest and misses victim.
    try linkTo("../../../outside/victim", staged);
    const env = testEnv();
    var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    var r = testRun(a, &ctx, env, .{ .dict = &.{} });
    const held = try pinStageParent(gen, staged);
    defer sys.close(held.fd);
    const failed = moveSealed(&r, held, staged, dest);
    const st = try fsx.statAt(fsx.cwd, victim, false);
    try std.testing.expectEqual(@as(u32, 0o555), st.perm());
    try std.testing.expectError(error.Refused, failed);
}

test "pinStageParent does not follow a symlink above the generation" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try a.print("/tmp/esr-pin-gen-{d}", .{linux.getpid()});
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const staged = try std.fs.path.join(a, &.{ root, "outside", "r1", "software", "demo", "1" });
    try atomic.makedirs(staged);
    try writeBytes(try std.fs.path.join(a, &.{ staged, "PAYLOAD" }), "outside\n");
    const state_dir = try std.fs.path.join(a, &.{ root, "state" });
    try atomic.makedirs(state_dir);
    const outside = try std.fs.path.join(a, &.{ root, "outside" });
    const generations = try std.fs.path.join(a, &.{ state_dir, "generations" });
    try linkTo(outside, generations);
    const gen = try std.fs.path.join(a, &.{ generations, "r1" });
    const through = try std.fs.path.join(a, &.{ gen, "software", "demo", "1" });
    try std.testing.expectError(error.NotDir, pinStageParent(gen, through));
    try std.testing.expect(isKind(staged, "dir"));
    try std.testing.expect(isKind(generations, "symlink"));
}

fn fileText(a: Allocator, path: []const u8) ![]const u8 {
    const f = try pathwalk.openFile(path, true);
    defer sys.close(f.fd);
    return fsx.readAll(a, f.fd, 1 << 20);
}

test "a landed stop reloaded from the journal stops resume and rollback" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try a.print("/tmp/esr-landed-stop-{d}", .{linux.getpid()});
    defer {
        swap.clearLandedStop();
        fsx.deleteTree(a, fsx.cwd, root) catch {};
    }
    const software = try std.fs.path.join(a, &.{ root, "software" });
    const modules = try std.fs.path.join(a, &.{ root, "modules" });
    const state_root = try std.fs.path.join(a, &.{ root, "state" });
    const gen = try std.fs.path.join(a, &.{ state_root, "generations", "r1" });
    const live = try std.fs.path.join(a, &.{ software, "demo", "1" });
    const retired = try std.fs.path.join(a, &.{ software, "demo", ".1.r1" });
    const journal_path = try std.fs.path.join(a, &.{ state_root, "runs", "r1", "journal.json" });
    try atomic.makedirs(live);
    try atomic.makedirs(retired);
    try atomic.makedirs(modules);
    try atomic.makedirs(gen);
    try atomic.makedirs(std.fs.path.dirname(journal_path).?);
    try writeBytes(try std.fs.path.join(a, &.{ live, "PAYLOAD" }), "new\n");
    try writeBytes(try std.fs.path.join(a, &.{ live, ".eb-staged-rebuild-complete" }), "{\"run_id\":\"r1\"}\n");
    try writeBytes(try std.fs.path.join(a, &.{ retired, "PAYLOAD" }), "old\n");
    const exchange = Py{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "ok", .value = .{ .bool = true } },
    }) };
    const item = Py{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "rel", .value = Py.s("demo/1") },
        .{ .key = "live_module", .value = Py.s(try std.fs.path.join(a, &.{ modules, "demo", "1.lua" })) },
        .{ .key = "prepared", .value = Py.s(try std.fs.path.join(a, &.{ state_root, "runs", "r1", "prepared.lua" })) },
        .{ .key = "staged", .value = Py.s(try std.fs.path.join(a, &.{ gen, "software", "demo", "1" })) },
        .{ .key = "live_software", .value = Py.s(live) },
        .{ .key = "retired", .value = Py.s(retired) },
        .{ .key = "status", .value = Py.s("published") },
    }) };
    const journal = Py{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "run_id", .value = Py.s("r1") },
        .{ .key = "state", .value = Py.s("complete") },
        .{ .key = "backend", .value = Py.s("installpath") },
        .{ .key = "software", .value = Py.s(software) },
        .{ .key = "modules", .value = Py.s(modules) },
        .{ .key = "state_root", .value = Py.s(state_root) },
        .{ .key = "generation_root", .value = Py.s(gen) },
        .{ .key = "probes", .value = .{ .dict = try a.dupe(Py.Entry, &.{
            .{ .key = "rename_exchange", .value = exchange },
        }) } },
        .{ .key = "modules_plan", .value = .{ .list = try a.dupe(Py, &.{item}) } },
        .{ .key = "links_plan", .value = .{ .list = &.{} } },
    }) };
    var fail_env = [_:null]?[*:0]const u8{"EB_STAGED_REBUILD_FAIL_AT=rollback.swap:demo/1.exchange.after"};
    const env: probe.Env = .{ .envp = &fail_env };
    var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    var rolling = testRun(a, &ctx, env, journal);
    rolling.path = journal_path;
    rolling.spec.state_root = state_root;
    rolling.spec.software = software;
    rolling.spec.modules = modules;
    try std.testing.expectError(error.NeedsIntervention, rollbackRun(&rolling));
    const live_payload = try std.fs.path.join(a, &.{ live, "PAYLOAD" });
    const retired_payload = try std.fs.path.join(a, &.{ retired, "PAYLOAD" });
    try std.testing.expectEqualStrings("old\n", try fileText(a, live_payload));
    try std.testing.expectEqualStrings("new\n", try fileText(a, retired_payload));
    swap.clearLandedStop();
    const quiet_env: probe.Env = .{ .envp = empty_envp };
    ctx.env = quiet_env;
    ctx.pause = .{ .env = quiet_env };
    const loaded = admin.loadRunJournal(a, state_root, "r1");
    try std.testing.expect(pyfmt.truthy(pyfmt.get(loaded.journal, "landed_stopped")));
    const mods = pyfmt.get(loaded.journal, "modules_plan").?;
    try std.testing.expectEqualStrings("restoring", s(pyfmt.get(mods.list[0], "status")));
    try std.testing.expectError(error.NeedsIntervention, resumeRun(a, quiet_env, &ctx, state_root, "r1", null, false, false));
    try std.testing.expectEqualStrings("old\n", try fileText(a, live_payload));
    try std.testing.expectEqualStrings("new\n", try fileText(a, retired_payload));
    var again = testRun(a, &ctx, quiet_env, admin.loadRunJournal(a, state_root, "r1").journal);
    again.path = journal_path;
    again.spec.state_root = state_root;
    again.spec.software = software;
    again.spec.modules = modules;
    try std.testing.expectError(error.NeedsIntervention, rollbackRun(&again));
    try std.testing.expectEqualStrings("old\n", try fileText(a, live_payload));
    try std.testing.expectEqualStrings("new\n", try fileText(a, retired_payload));
}

fn multiJournal(
    a: Allocator,
    run_id: []const u8,
    state_root: []const u8,
    software: []const u8,
    modules: []const u8,
    live: []const u8,
    retired: []const u8,
    module: []const u8,
    completed: i64,
    landed: bool,
) ![]const u8 {
    return a.print(
        \\{{
        \\  "schema": 2,
        \\  "publication": "directory-swap",
        \\  "run_id": "{s}",
        \\  "state": "complete",
        \\  "state_root": "{s}",
        \\  "software": "{s}",
        \\  "modules": "{s}",
        \\  "generation_root": "{s}/generations/{s}",
        \\  "backend": "installpath",
        \\  "completed_at": {d},
        \\  "landed_stopped": {s},
        \\  "modules_plan": [{{
        \\    "rel": "demo/1",
        \\    "live_module": "{s}",
        \\    "prepared": "{s}/runs/{s}/prepared.lua",
        \\    "staged": "{s}/generations/{s}/software/demo/1",
        \\    "live_software": "{s}",
        \\    "retired": "{s}",
        \\    "status": "published"
        \\  }}],
        \\  "links_plan": []
        \\}}
        \\
    , .{
        run_id,                          state_root, software,   modules, state_root, run_id, completed,
        if (landed) "true" else "false", module,     state_root, run_id,  state_root, run_id, live,
        retired,
    });
}

test "rollback --to stops before it undoes a landed stop across runs" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try a.print("/tmp/esr-rollback-to-landed-{d}", .{linux.getpid()});
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const software = try std.fs.path.join(a, &.{ root, "software" });
    const modules = try std.fs.path.join(a, &.{ root, "modules" });
    const state_root = try std.fs.path.join(a, &.{ root, "state" });
    const live = try std.fs.path.join(a, &.{ software, "demo", "1" });
    const retired_a = try std.fs.path.join(a, &.{ software, "demo", ".1.a" });
    const retired_b = try std.fs.path.join(a, &.{ software, "demo", ".1.b" });
    const module = try std.fs.path.join(a, &.{ modules, "all", "demo", "1.lua" });
    try atomic.makedirs(live);
    try atomic.makedirs(retired_a);
    try atomic.makedirs(retired_b);
    try atomic.makedirs(std.fs.path.dirname(module).?);
    try writeBytes(try std.fs.path.join(a, &.{ live, "PAYLOAD" }), "old\n");
    try writeBytes(try std.fs.path.join(a, &.{ live, ".eb-staged-rebuild-complete" }), "{\"run_id\":\"t\"}\n");
    try writeBytes(try std.fs.path.join(a, &.{ retired_a, ".eb-staged-rebuild-complete" }), "{\"run_id\":\"a\"}\n");
    try writeBytes(try std.fs.path.join(a, &.{ retired_b, ".eb-staged-rebuild-complete" }), "{\"run_id\":\"b\"}\n");
    const runs = [_]struct { id: []const u8, retired: []const u8, completed: i64, landed: bool }{
        .{ .id = "t", .retired = try std.fs.path.join(a, &.{ software, "demo", ".1.t" }), .completed = 1, .landed = false },
        .{ .id = "a", .retired = retired_a, .completed = 2, .landed = true },
        .{ .id = "b", .retired = retired_b, .completed = 3, .landed = false },
    };
    var before_a: []const u8 = "";
    for (runs) |one| {
        const path = try std.fs.path.join(a, &.{ state_root, "runs", one.id, "journal.json" });
        try atomic.makedirs(std.fs.path.dirname(path).?);
        const text = try multiJournal(a, one.id, state_root, software, modules, live, one.retired, module, one.completed, one.landed);
        try writeBytes(path, text);
        if (std.mem.eql(u8, one.id, "a")) before_a = text;
    }
    const env = testEnv();
    var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    var rolling = testRun(a, &ctx, env, .{ .dict = &.{} });
    rolling.spec.state_root = state_root;
    rolling.spec.software = software;
    rolling.spec.modules = modules;
    try std.testing.expectError(error.NeedsIntervention, rollbackTo(&rolling, "t"));
    try std.testing.expect(std.mem.indexOf(u8, rolling.why, "stops for intervention") != null);
    const kept = try fileText(a, try std.fs.path.join(a, &.{ state_root, "runs", "a", "journal.json" }));
    try std.testing.expectEqualStrings(before_a, kept);
    try std.testing.expectEqualStrings("old\n", try fileText(a, try std.fs.path.join(a, &.{ live, "PAYLOAD" })));
    try std.testing.expect(isKind(retired_a, "dir"));
    try std.testing.expect(isKind(retired_b, "dir"));
}

test "a landed fallback rename saves the stop on the owning run" {
    try std.testing.expect(linux.geteuid() != 0);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try a.print("/tmp/esr-fallback-landed-{d}", .{linux.getpid()});
    defer {
        swap.disarmLandedFault();
        swap.clearLandedStop();
        fsx.deleteTree(a, fsx.cwd, root) catch {};
    }
    swap.armLandedRenameFlush(1);
    const software = try std.fs.path.join(a, &.{ root, "software" });
    const modules = try std.fs.path.join(a, &.{ root, "modules" });
    const state_root = try std.fs.path.join(a, &.{ root, "state" });
    const demo = try std.fs.path.join(a, &.{ software, "demo" });
    const live = try std.fs.path.join(a, &.{ demo, "1" });
    const retired_a = try std.fs.path.join(a, &.{ demo, ".1.a" });
    const retired_b = try std.fs.path.join(a, &.{ demo, ".1.b" });
    const hold = try a.print("{s}.fallback-old", .{retired_b});
    const module = try std.fs.path.join(a, &.{ modules, "all", "demo", "1.lua" });
    try atomic.makedirs(demo);
    try atomic.makedirs(retired_a);
    try atomic.makedirs(retired_b);
    try atomic.makedirs(hold);
    try atomic.makedirs(std.fs.path.dirname(module).?);
    try writeBytes(try std.fs.path.join(a, &.{ hold, "PAYLOAD" }), "held\n");
    try writeBytes(try std.fs.path.join(a, &.{ retired_b, "PAYLOAD" }), "bee\n");
    const runs = [_]struct { id: []const u8, retired: []const u8, completed: i64 }{
        .{ .id = "t", .retired = try std.fs.path.join(a, &.{ demo, ".1.t" }), .completed = 1 },
        .{ .id = "a", .retired = retired_a, .completed = 2 },
        .{ .id = "b", .retired = retired_b, .completed = 3 },
    };
    for (runs) |one| {
        const path = try std.fs.path.join(a, &.{ state_root, "runs", one.id, "journal.json" });
        try atomic.makedirs(std.fs.path.dirname(path).?);
        try writeBytes(path, try multiJournal(a, one.id, state_root, software, modules, live, one.retired, module, one.completed, false));
    }
    const env = testEnv();
    var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    var rolling = testRun(a, &ctx, env, .{ .dict = &.{} });
    rolling.spec.state_root = state_root;
    rolling.spec.software = software;
    rolling.spec.modules = modules;
    try std.testing.expectError(error.NeedsIntervention, rollbackTo(&rolling, "t"));
    const saved = admin.loadRunJournal(a, state_root, "b");
    try std.testing.expect(pyfmt.truthy(pyfmt.get(saved.journal, "landed_stopped")));
    const other = admin.loadRunJournal(a, state_root, "a");
    try std.testing.expect(pyfmt.truthy(pyfmt.get(other.journal, "landed_stopped")));
    const payload = try std.fs.path.join(a, &.{ live, "PAYLOAD" });
    try std.testing.expectEqualStrings("held\n", try fileText(a, payload));
    try std.testing.expectEqualStrings("bee\n", try fileText(a, try std.fs.path.join(a, &.{ retired_b, "PAYLOAD" })));
    swap.clearLandedStop();
    var again = testRun(a, &ctx, env, .{ .dict = &.{} });
    again.spec.state_root = state_root;
    again.spec.software = software;
    again.spec.modules = modules;
    try std.testing.expectError(error.NeedsIntervention, rollbackTo(&again, "t"));
    try std.testing.expect(std.mem.indexOf(u8, again.why, "stops for intervention") != null);
    try std.testing.expectEqualStrings("held\n", try fileText(a, payload));
    try std.testing.expectEqualStrings("bee\n", try fileText(a, try std.fs.path.join(a, &.{ retired_b, "PAYLOAD" })));
    try std.testing.expect(isKind(hold, "missing"));
}

test "rollback --to keeps the newest run's require_exchange" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try a.print("/tmp/esr-require-newest-{d}", .{linux.getpid()});
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const software = try std.fs.path.join(a, &.{ root, "software" });
    const modules = try std.fs.path.join(a, &.{ root, "modules" });
    const state_root = try std.fs.path.join(a, &.{ root, "state" });
    const outside = try std.fs.path.join(a, &.{ root, "outside" });
    const demo = try std.fs.path.join(a, &.{ software, "demo" });
    const live = try std.fs.path.join(a, &.{ demo, "1" });
    const retired_a = try std.fs.path.join(a, &.{ demo, ".1.a" });
    const retired_b = try std.fs.path.join(a, &.{ demo, ".1.b" });
    const retired_c = try std.fs.path.join(a, &.{ demo, ".1.c" });
    const module_parent = try std.fs.path.join(a, &.{ modules, "all", "demo" });
    const module = try std.fs.path.join(a, &.{ module_parent, "1.lua" });
    try atomic.makedirs(live);
    try atomic.makedirs(retired_a);
    try atomic.makedirs(retired_b);
    try atomic.makedirs(retired_c);
    try atomic.makedirs(module_parent);
    try atomic.makedirs(outside);
    try stampRun(a, retired_a, "t");
    try stampRun(a, retired_b, "a");
    try stampRun(a, retired_c, "b");
    try stampRun(a, live, "c");
    try writeBytes(try std.fs.path.join(a, &.{ retired_a, "PAYLOAD" }), "ta\n");
    try writeBytes(try std.fs.path.join(a, &.{ retired_b, "PAYLOAD" }), "ay\n");
    try writeBytes(try std.fs.path.join(a, &.{ retired_c, "PAYLOAD" }), "be\n");
    try writeBytes(try std.fs.path.join(a, &.{ live, "PAYLOAD" }), "ce\n");
    const ids = [_]struct { id: []const u8, retired: []const u8, completed: i64, require: bool }{
        .{ .id = "t", .retired = try std.fs.path.join(a, &.{ demo, ".1.t" }), .completed = 1, .require = false },
        .{ .id = "a", .retired = retired_a, .completed = 2, .require = false },
        .{ .id = "b", .retired = retired_b, .completed = 3, .require = false },
        .{ .id = "c", .retired = retired_c, .completed = 4, .require = true },
    };
    for (ids) |one| try writeRunJournal(a, state_root, one.id, try ownerJournal(a, one.id, state_root, software, modules, live, one.retired, module, one.completed, 0, one.require));
    var before: [4][]const u8 = undefined;
    for (ids, 0..) |one, i| before[i] = try fileText(a, try std.fs.path.join(a, &.{ state_root, "runs", one.id, "journal.json" }));
    const env = testEnv();
    var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    var rolling = testRun(a, &ctx, env, .{ .dict = &.{} });
    rolling.spec.state_root = state_root;
    rolling.spec.software = software;
    rolling.spec.modules = modules;
    const log_path = try std.fs.path.join(a, &.{ root, "rollback.log" });
    const log_fd = try sys.openat(fsx.cwd, log_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    const saved_out = linux.dup(1);
    try std.testing.expect(linux.errno(saved_out) == .SUCCESS);
    try std.testing.expect(linux.errno(linux.dup2(@intCast(log_fd), 1)) == .SUCCESS);
    const failed = rollbackTo(&rolling, "t");
    try std.testing.expect(linux.errno(linux.dup2(@intCast(saved_out), 1)) == .SUCCESS);
    _ = linux.close(@intCast(saved_out));
    sys.close(log_fd);
    try std.testing.expectError(error.Refused, failed);
    try std.testing.expectEqualStrings("RENAME_EXCHANGE is required", rolling.why);
    try std.testing.expectEqual(@as(usize, 0), (try fileText(a, log_path)).len);
    for (ids, 0..) |one, i| {
        const now_text = try fileText(a, try std.fs.path.join(a, &.{ state_root, "runs", one.id, "journal.json" }));
        try std.testing.expectEqualStrings(before[i], now_text);
    }
    try std.testing.expectEqualStrings("ce\n", try fileText(a, try std.fs.path.join(a, &.{ live, "PAYLOAD" })));
    try std.testing.expectEqualStrings("ta\n", try fileText(a, try std.fs.path.join(a, &.{ retired_a, "PAYLOAD" })));
    try std.testing.expectEqualStrings("ay\n", try fileText(a, try std.fs.path.join(a, &.{ retired_b, "PAYLOAD" })));
    try std.testing.expectEqualStrings("be\n", try fileText(a, try std.fs.path.join(a, &.{ retired_c, "PAYLOAD" })));
    const outside_fd = try pathwalk.openDir(outside, false);
    defer sys.close(outside_fd);
    var outside_buf: [64 * 1024]u8 align(8) = undefined;
    var outside_it = fsx.DirIter.initBorrowed(outside_fd, &outside_buf);
    try std.testing.expect((try outside_it.next()) == null);
}

test "a chain preview refuses an unreadable swap intent on a later retired path" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try a.print("/tmp/esr-chain-intent-{d}", .{linux.getpid()});
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const software = try std.fs.path.join(a, &.{ root, "software" });
    const modules = try std.fs.path.join(a, &.{ root, "modules" });
    const state_root = try std.fs.path.join(a, &.{ root, "state" });
    const demo = try std.fs.path.join(a, &.{ software, "demo" });
    const live = try std.fs.path.join(a, &.{ demo, "1" });
    const retired_a = try std.fs.path.join(a, &.{ demo, ".1.a" });
    const retired_b = try std.fs.path.join(a, &.{ demo, ".1.b" });
    const retired_c = try std.fs.path.join(a, &.{ demo, ".1.c" });
    const module_parent = try std.fs.path.join(a, &.{ modules, "all", "demo" });
    const module = try std.fs.path.join(a, &.{ module_parent, "1.lua" });
    try atomic.makedirs(live);
    try atomic.makedirs(retired_a);
    try atomic.makedirs(retired_b);
    try atomic.makedirs(retired_c);
    try atomic.makedirs(module_parent);
    try stampRun(a, retired_a, "t");
    try stampRun(a, retired_b, "a");
    try stampRun(a, retired_c, "b");
    try stampRun(a, live, "c");
    try writeBytes(try std.fs.path.join(a, &.{ retired_a, "PAYLOAD" }), "ta\n");
    try writeBytes(try std.fs.path.join(a, &.{ retired_b, "PAYLOAD" }), "ay\n");
    try writeBytes(try std.fs.path.join(a, &.{ retired_c, "PAYLOAD" }), "be\n");
    try writeBytes(try std.fs.path.join(a, &.{ live, "PAYLOAD" }), "ce\n");
    const ids = [_]struct { id: []const u8, retired: []const u8, completed: i64 }{
        .{ .id = "t", .retired = try std.fs.path.join(a, &.{ demo, ".1.t" }), .completed = 1 },
        .{ .id = "a", .retired = retired_a, .completed = 2 },
        .{ .id = "b", .retired = retired_b, .completed = 3 },
        .{ .id = "c", .retired = retired_c, .completed = 4 },
    };
    for (ids) |one| try writeRunJournal(a, state_root, one.id, try ownerJournal(a, one.id, state_root, software, modules, live, one.retired, module, one.completed, 0, false));
    const intent = try a.print("{s}.swap-intent", .{retired_c});
    try writeBytes(intent, "nope\n");
    var before: [4][]const u8 = undefined;
    for (ids, 0..) |one, i| before[i] = try fileText(a, try std.fs.path.join(a, &.{ state_root, "runs", one.id, "journal.json" }));
    const env = testEnv();
    var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    var previewing = testRun(a, &ctx, env, .{ .dict = &.{} });
    previewing.spec.state_root = state_root;
    previewing.spec.software = software;
    previewing.spec.modules = modules;
    const log_path = try std.fs.path.join(a, &.{ root, "rollback.log" });
    const log_fd = try sys.openat(fsx.cwd, log_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    const saved_out = linux.dup(1);
    try std.testing.expect(linux.errno(saved_out) == .SUCCESS);
    try std.testing.expect(linux.errno(linux.dup2(@intCast(log_fd), 1)) == .SUCCESS);
    const preview = previewRollbackTo(&previewing, "t");
    try std.testing.expect(linux.errno(linux.dup2(@intCast(saved_out), 1)) == .SUCCESS);
    _ = linux.close(@intCast(saved_out));
    sys.close(log_fd);
    try std.testing.expectError(error.NeedsIntervention, preview);
    const want = try a.print("unreadable swap intent for {s}", .{retired_c});
    try std.testing.expectEqualStrings(want, previewing.why);
    try std.testing.expectEqual(@as(usize, 0), (try fileText(a, log_path)).len);
    for (ids, 0..) |one, i| {
        const now_text = try fileText(a, try std.fs.path.join(a, &.{ state_root, "runs", one.id, "journal.json" }));
        try std.testing.expectEqualStrings(before[i], now_text);
    }
    try std.testing.expectEqualStrings("nope\n", try fileText(a, intent));
    try std.testing.expectEqualStrings("ce\n", try fileText(a, try std.fs.path.join(a, &.{ live, "PAYLOAD" })));
    try std.testing.expectEqualStrings("ta\n", try fileText(a, try std.fs.path.join(a, &.{ retired_a, "PAYLOAD" })));
    try std.testing.expectEqualStrings("ay\n", try fileText(a, try std.fs.path.join(a, &.{ retired_b, "PAYLOAD" })));
    try std.testing.expectEqualStrings("be\n", try fileText(a, try std.fs.path.join(a, &.{ retired_c, "PAYLOAD" })));
    var rolling = testRun(a, &ctx, env, .{ .dict = &.{} });
    rolling.spec.state_root = state_root;
    rolling.spec.software = software;
    rolling.spec.modules = modules;
    const real_fd = try sys.openat(fsx.cwd, log_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    const real_saved = linux.dup(1);
    try std.testing.expect(linux.errno(real_saved) == .SUCCESS);
    try std.testing.expect(linux.errno(linux.dup2(@intCast(real_fd), 1)) == .SUCCESS);
    const real = rollbackTo(&rolling, "t");
    try std.testing.expect(linux.errno(linux.dup2(@intCast(real_saved), 1)) == .SUCCESS);
    _ = linux.close(@intCast(real_saved));
    sys.close(real_fd);
    try std.testing.expectError(error.NeedsIntervention, real);
    try std.testing.expectEqualStrings(rolling.why, previewing.why);
}

test "a chain preview reads a later swap intent when the live tree sits on a hold" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try a.print("/tmp/esr-chain-intent-hold-{d}", .{linux.getpid()});
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const software = try std.fs.path.join(a, &.{ root, "software" });
    const modules = try std.fs.path.join(a, &.{ root, "modules" });
    const state_root = try std.fs.path.join(a, &.{ root, "state" });
    const demo = try std.fs.path.join(a, &.{ software, "demo" });
    const live = try std.fs.path.join(a, &.{ demo, "1" });
    const retired_a = try std.fs.path.join(a, &.{ demo, ".1.a" });
    const retired_b = try std.fs.path.join(a, &.{ demo, ".1.b" });
    const retired_c = try std.fs.path.join(a, &.{ demo, ".1.c" });
    const module_parent = try std.fs.path.join(a, &.{ modules, "all", "demo" });
    const module = try std.fs.path.join(a, &.{ module_parent, "1.lua" });
    try atomic.makedirs(live);
    try atomic.makedirs(retired_a);
    try atomic.makedirs(retired_b);
    try atomic.makedirs(retired_c);
    try atomic.makedirs(module_parent);
    try stampRun(a, retired_a, "t");
    try stampRun(a, retired_b, "a");
    try stampRun(a, retired_c, "b");
    try stampRun(a, live, "c");
    try writeBytes(try std.fs.path.join(a, &.{ retired_a, "PAYLOAD" }), "ta\n");
    try writeBytes(try std.fs.path.join(a, &.{ retired_b, "PAYLOAD" }), "ay\n");
    try writeBytes(try std.fs.path.join(a, &.{ retired_c, "PAYLOAD" }), "be\n");
    try writeBytes(try std.fs.path.join(a, &.{ live, "PAYLOAD" }), "ce\n");
    const ids = [_]struct { id: []const u8, retired: []const u8, completed: i64 }{
        .{ .id = "t", .retired = try std.fs.path.join(a, &.{ demo, ".1.t" }), .completed = 1 },
        .{ .id = "a", .retired = retired_a, .completed = 2 },
        .{ .id = "b", .retired = retired_b, .completed = 3 },
        .{ .id = "c", .retired = retired_c, .completed = 4 },
    };
    for (ids) |one| try writeRunJournal(a, state_root, one.id, try ownerJournal(a, one.id, state_root, software, modules, live, one.retired, module, one.completed, 0, false));
    const hold = try a.print("{s}{s}", .{ retired_c, swap.fallback_hold_suffix });
    try sys.renameat(fsx.cwd, live, fsx.cwd, hold);
    const intent = try a.print("{s}.swap-intent", .{retired_c});
    try writeBytes(intent, "nope\n");
    const env = testEnv();
    var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    var previewing = testRun(a, &ctx, env, .{ .dict = &.{} });
    previewing.spec.state_root = state_root;
    previewing.spec.software = software;
    previewing.spec.modules = modules;
    const log_path = try std.fs.path.join(a, &.{ root, "rollback.log" });
    const log_fd = try sys.openat(fsx.cwd, log_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    const saved_out = linux.dup(1);
    try std.testing.expect(linux.errno(saved_out) == .SUCCESS);
    try std.testing.expect(linux.errno(linux.dup2(@intCast(log_fd), 1)) == .SUCCESS);
    const preview = previewRollbackTo(&previewing, "t");
    try std.testing.expect(linux.errno(linux.dup2(@intCast(saved_out), 1)) == .SUCCESS);
    try std.testing.expectError(error.NeedsIntervention, preview);
    const want = try a.print("unreadable swap intent for {s}", .{retired_c});
    try std.testing.expectEqualStrings(want, previewing.why);
    try std.testing.expectEqual(@as(usize, 0), (try fileText(a, log_path)).len);
    try std.testing.expectEqualStrings("missing", kind(live));
    try std.testing.expectEqualStrings("dir", kind(hold));
    try std.testing.expectEqualStrings("nope\n", try fileText(a, intent));
    var rolling = testRun(a, &ctx, env, .{ .dict = &.{} });
    rolling.spec.state_root = state_root;
    rolling.spec.software = software;
    rolling.spec.modules = modules;
    try std.testing.expect(linux.errno(linux.dup2(@intCast(log_fd), 1)) == .SUCCESS);
    const real = rollbackTo(&rolling, "t");
    try std.testing.expect(linux.errno(linux.dup2(@intCast(saved_out), 1)) == .SUCCESS);
    _ = linux.close(@intCast(saved_out));
    sys.close(log_fd);
    try std.testing.expectError(error.NeedsIntervention, real);
    try std.testing.expectEqualStrings(rolling.why, previewing.why);
}

const IntentKind = enum { symlink, directory };

/// Preview and then roll back to t over runs a, b and c, whose retired paths
/// hold the trees `stamps` names, with a bad intent beside retired path `at`.
fn chainIntentWhy(a: Allocator, root: []const u8, stamps: [4][]const u8, at: usize, bad: IntentKind) ![2][]const u8 {
    const software = try std.fs.path.join(a, &.{ root, "software" });
    const modules = try std.fs.path.join(a, &.{ root, "modules" });
    const state_root = try std.fs.path.join(a, &.{ root, "state" });
    const demo = try std.fs.path.join(a, &.{ software, "demo" });
    const live = try std.fs.path.join(a, &.{ demo, "1" });
    const retired = [_][]const u8{
        try std.fs.path.join(a, &.{ demo, ".1.a" }),
        try std.fs.path.join(a, &.{ demo, ".1.b" }),
        try std.fs.path.join(a, &.{ demo, ".1.c" }),
    };
    const module_parent = try std.fs.path.join(a, &.{ modules, "all", "demo" });
    const module = try std.fs.path.join(a, &.{ module_parent, "1.lua" });
    try atomic.makedirs(module_parent);
    for ([_][]const u8{ retired[0], retired[1], retired[2], live }, stamps) |dir, id| {
        try atomic.makedirs(dir);
        try stampRun(a, dir, id);
    }
    const ids = [_]struct { id: []const u8, retired: []const u8, completed: i64 }{
        .{ .id = "t", .retired = try std.fs.path.join(a, &.{ demo, ".1.t" }), .completed = 1 },
        .{ .id = "a", .retired = retired[0], .completed = 2 },
        .{ .id = "b", .retired = retired[1], .completed = 3 },
        .{ .id = "c", .retired = retired[2], .completed = 4 },
    };
    for (ids) |one| try writeRunJournal(a, state_root, one.id, try ownerJournal(a, one.id, state_root, software, modules, live, one.retired, module, one.completed, 0, false));
    const intent = try a.print("{s}.swap-intent", .{retired[at]});
    switch (bad) {
        .symlink => try linkTo("/nonexistent", intent),
        .directory => try atomic.makedirs(intent),
    }
    const env = testEnv();
    var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    const log_path = try std.fs.path.join(a, &.{ root, "rollback.log" });
    const log_fd = try sys.openat(fsx.cwd, log_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    defer sys.close(log_fd);
    const saved_out = linux.dup(1);
    try std.testing.expect(linux.errno(saved_out) == .SUCCESS);
    defer _ = linux.close(@intCast(saved_out));
    var why: [2][]const u8 = undefined;
    for (0..2) |pass| {
        var r = testRun(a, &ctx, env, .{ .dict = &.{} });
        r.spec.state_root = state_root;
        r.spec.software = software;
        r.spec.modules = modules;
        try std.testing.expect(linux.errno(linux.dup2(@intCast(log_fd), 1)) == .SUCCESS);
        const got = if (pass == 0) previewRollbackTo(&r, "t") else rollbackTo(&r, "t");
        try std.testing.expect(linux.errno(linux.dup2(@intCast(saved_out), 1)) == .SUCCESS);
        try std.testing.expectError(error.NeedsIntervention, got);
        if (pass == 0) try std.testing.expectEqual(@as(usize, 0), (try fileText(a, log_path)).len);
        why[pass] = r.why;
    }
    try std.testing.expectEqualStrings(if (bad == .symlink) "symlink" else "dir", kind(intent));
    return why;
}

test "a chain preview refuses a swap intent it cannot read and one it cannot clear" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const linked = try a.print("/tmp/esr-chain-intent-link-{d}", .{linux.getpid()});
    defer fsx.deleteTree(a, fsx.cwd, linked) catch {};
    const read = try chainIntentWhy(a, linked, .{ "t", "a", "b", "c" }, 2, .symlink);
    try std.testing.expect(std.mem.startsWith(u8, read[0], "cannot read swap intent "));
    try std.testing.expect(std.mem.indexOf(u8, read[0], "[Errno ") != null);
    try std.testing.expectEqualStrings(read[1], read[0]);
    // Run a already sits at its retired path, so rollbackTo clears that pair's intent instead of swapping it.
    const done = try a.print("/tmp/esr-chain-intent-done-{d}", .{linux.getpid()});
    defer fsx.deleteTree(a, fsx.cwd, done) catch {};
    const cleared = try chainIntentWhy(a, done, .{ "a", "t", "b", "c" }, 0, .directory);
    try std.testing.expect(std.mem.startsWith(u8, cleared[0], "cannot clear swap intent "));
    try std.testing.expectEqualStrings(cleared[1], cleared[0]);
}

fn ownerJournal(
    a: Allocator,
    run_id: []const u8,
    state_root: []const u8,
    software: []const u8,
    modules: []const u8,
    live: []const u8,
    retired: []const u8,
    module: []const u8,
    completed: i64,
    published: i64,
    require_exchange: bool,
) ![]const u8 {
    return a.print(
        \\{{
        \\  "schema": 2,
        \\  "publication": "directory-swap",
        \\  "run_id": "{s}",
        \\  "state": "complete",
        \\  "state_root": "{s}",
        \\  "software": "{s}",
        \\  "modules": "{s}",
        \\  "generation_root": "{s}/generations/{s}",
        \\  "backend": "installpath",
        \\  "completed_at": {d},
        \\  "require_exchange": {s},
        \\  "probes": {{"rename_exchange": {{"ok": false}}}},
        \\  "modules_plan": [{{
        \\    "rel": "demo/1",
        \\    "live_module": "{s}",
        \\    "prepared": "{s}/runs/{s}/prepared.lua",
        \\    "staged": "{s}/generations/{s}/software/demo/1",
        \\    "live_software": "{s}",
        \\    "retired": "{s}",
        \\    "status": "published",
        \\    "published_at": {d}
        \\  }}],
        \\  "links_plan": []
        \\}}
        \\
    , .{
        run_id,                                    state_root, software,   modules, state_root, run_id, completed,
        if (require_exchange) "true" else "false", module,     state_root, run_id,  state_root, run_id, live,
        retired,                                   published,
    });
}

fn writeRunJournal(a: Allocator, state_root: []const u8, run_id: []const u8, text: []const u8) !void {
    const path = try std.fs.path.join(a, &.{ state_root, "runs", run_id, "journal.json" });
    try atomic.makedirs(std.fs.path.dirname(path).?);
    try writeBytes(path, text);
}

fn stampRun(a: Allocator, dir: []const u8, run_id: []const u8) !void {
    try writeBytes(try std.fs.path.join(a, &.{ dir, ".eb-staged-rebuild-complete" }), try a.print("{{\"run_id\":\"{s}\"}}\n", .{run_id}));
}

/// A built run whose manifest is `manifest`, ready for `publish`.
fn builtResume(a: Allocator, ctx: *admin.Ctx, env: probe.Env, p: ResumePaths, manifest: Py) !R {
    const live_module = try std.fs.path.join(a, &.{ p.modules, "all", "demo", "1.lua" });
    const prepared = try std.fs.path.join(a, &.{ p.root, "state", "runs", "r1", "prepared", "all", "demo", "1.lua" });
    const journal = try std.fs.path.join(a, &.{ p.root, "state", "runs", "r1", "journal.json" });
    const gen = try std.fs.path.join(a, &.{ p.root, "generations", "r1" });
    const module_text = "module\n";
    try atomic.makedirs(std.fs.path.dirname(prepared).?);
    try writeBytes(prepared, module_text);
    const item = Py{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "rel", .value = Py.s("all/demo/1.lua") },
        .{ .key = "live_module", .value = Py.s(live_module) },
        .{ .key = "prepared", .value = Py.s(prepared) },
        .{ .key = "staged", .value = Py.s(p.staged) },
        .{ .key = "live_software", .value = Py.s(p.live) },
        .{ .key = "retired", .value = Py.s(p.retired) },
        .{ .key = "backup", .value = Py.s(try std.fs.path.join(a, &.{ p.root, "state", "runs", "r1", "backups", "demo", "1.lua" })) },
        .{ .key = "new_hash", .value = Py.s(sha(a, module_text)) },
        .{ .key = "old_hash", .value = .null },
        .{ .key = "previous_root", .value = .null },
        .{ .key = "existed", .value = .{ .bool = false } },
        .{ .key = "status", .value = Py.s("pending") },
        .{ .key = "swap_method", .value = .null },
        .{ .key = "published_at", .value = .null },
    }) };
    var r = testRun(a, ctx, env, .{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "run_id", .value = Py.s("r1") },
        .{ .key = "state", .value = Py.s("built") },
        .{ .key = "generation_root", .value = Py.s(gen) },
        .{ .key = "backend", .value = Py.s("installpath") },
        .{ .key = "manifests", .value = .{ .dict = try a.dupe(Py.Entry, &.{.{ .key = "demo/1", .value = manifest }}) } },
        .{ .key = "module_rels", .value = .{ .list = try a.dupe(Py, &.{Py.s("demo/1")}) } },
        .{ .key = "modules_plan", .value = .{ .list = try a.dupe(Py, &.{item}) } },
        .{ .key = "links_plan", .value = .{ .list = &.{} } },
        .{ .key = "skip_live_check", .value = .{ .bool = false } },
    }) });
    r.spec.software = p.software;
    r.spec.modules = p.modules;
    r.spec.state_root = try std.fs.path.join(a, &.{ p.root, "state" });
    r.path = journal;
    return r;
}

fn expectPublished(a: Allocator, r: *R, live: []const u8, payload: []const u8) !void {
    // Status lines go to stdout. The test runner's protocol uses that
    // descriptor, so the lines for this call go to /dev/null.
    const saved_rc = linux.dup(1);
    if (linux.errno(saved_rc) != .SUCCESS) return error.Unexpected;
    const saved: linux.fd_t = @intCast(saved_rc);
    const null_rc = linux.open("/dev/null", .{ .ACCMODE = .WRONLY }, 0);
    if (linux.errno(null_rc) != .SUCCESS) {
        _ = linux.close(saved);
        return error.Unexpected;
    }
    const null_fd: linux.fd_t = @intCast(null_rc);
    if (linux.errno(linux.dup2(null_fd, 1)) != .SUCCESS) return error.Unexpected;
    _ = linux.close(null_fd);
    defer {
        _ = linux.dup2(saved, 1);
        _ = linux.close(saved);
    }
    publish(r) catch |err| {
        std.debug.print("resume publish: {s}: {s}\n", .{ @errorName(err), r.why });
        return err;
    };
    try std.testing.expectEqualStrings("complete", r.str("state"));
    try std.testing.expectEqualStrings(payload, try fileText(a, try std.fs.path.join(a, &.{ live, "PAYLOAD" })));
}

fn manifestDevice(a: Allocator, snap: Py, device: i64) !Py {
    const entries = try a.dupe(Py.Entry, snap.dict);
    var found = false;
    for (entries) |*e| if (std.mem.eql(u8, e.key, "device")) {
        e.value = .{ .int = device };
        found = true;
    };
    if (!found) return error.TestUnexpectedResult;
    return .{ .dict = entries };
}

test "resume publishes when the live stamp is this run" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try resumePaths(a, "stamp");
    defer fsx.deleteTree(a, fsx.cwd, p.root) catch {};
    try atomic.makedirs(p.live);
    try writeBytes(try std.fs.path.join(a, &.{ p.live, "PAYLOAD" }), "baseline\n");
    const baseline = try livecheck.snapshot(a, p.live);
    sys.renameat(fsx.cwd, p.live, fsx.cwd, p.retired) catch return error.Unexpected;
    try atomic.makedirs(p.live);
    try writeBytes(try std.fs.path.join(a, &.{ p.live, "PAYLOAD" }), "staged\n");
    try stampRun(a, p.live, "r1");
    try atomic.makedirs(std.fs.path.dirname(p.staged).?);
    const env = testEnv();
    var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    var r = try builtResume(a, &ctx, env, p, baseline);
    try std.testing.expectEqualStrings("r1", treeRunId(a, p.live).?);
    try expectPublished(a, &r, p.live, "staged\n");
}

test "resume publishes when the manifest device id differs" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try resumePaths(a, "device");
    defer fsx.deleteTree(a, fsx.cwd, p.root) catch {};
    try atomic.makedirs(p.live);
    try writeBytes(try std.fs.path.join(a, &.{ p.live, "PAYLOAD" }), "baseline\n");
    const baseline = try livecheck.snapshot(a, p.live);
    const recorded = (pyfmt.get(baseline, "device") orelse return error.TestUnexpectedResult).int;
    const other: i64 = if (recorded == 7) 8 else 7;
    const manifest = try manifestDevice(a, baseline, other);
    try std.testing.expect(!livecheck.same(a, baseline, manifest));
    try atomic.makedirs(p.staged);
    try writeBytes(try std.fs.path.join(a, &.{ p.staged, "PAYLOAD" }), "staged\n");
    try stampRun(a, p.staged, "r1");
    const env = testEnv();
    var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    var r = try builtResume(a, &ctx, env, p, manifest);
    try std.testing.expect(treeRunId(a, p.live) == null);
    try expectPublished(a, &r, p.live, "staged\n");
}

test "resume refuses to publish over a later run's tree" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try resumePaths(a, "later");
    defer fsx.deleteTree(a, fsx.cwd, p.root) catch {};
    try atomic.makedirs(p.live);
    try writeBytes(try std.fs.path.join(a, &.{ p.live, "PAYLOAD" }), "baseline\n");
    const baseline = try livecheck.snapshot(a, p.live);
    const held = try std.fs.path.join(a, &.{ p.software, "demo", ".1.held" });
    sys.renameat(fsx.cwd, p.live, fsx.cwd, held) catch return error.Unexpected;
    try atomic.makedirs(p.live);
    try writeBytes(try std.fs.path.join(a, &.{ p.live, "PAYLOAD" }), "later\n");
    try stampRun(a, p.live, "later");
    try atomic.makedirs(p.staged);
    try writeBytes(try std.fs.path.join(a, &.{ p.staged, "PAYLOAD" }), "staged\n");
    try stampRun(a, p.staged, "r1");
    const env = testEnv();
    var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    var r = try builtResume(a, &ctx, env, p, baseline);
    // Status lines go to stdout. The test runner's protocol uses that
    // descriptor, so the lines for this call go to /dev/null.
    const saved_rc = linux.dup(1);
    if (linux.errno(saved_rc) != .SUCCESS) return error.Unexpected;
    const saved: linux.fd_t = @intCast(saved_rc);
    const null_rc = linux.open("/dev/null", .{ .ACCMODE = .WRONLY }, 0);
    if (linux.errno(null_rc) != .SUCCESS) {
        _ = linux.close(saved);
        return error.Unexpected;
    }
    const null_fd: linux.fd_t = @intCast(null_rc);
    if (linux.errno(linux.dup2(null_fd, 1)) != .SUCCESS) return error.Unexpected;
    _ = linux.close(null_fd);
    defer {
        _ = linux.dup2(saved, 1);
        _ = linux.close(saved);
    }
    try std.testing.expectError(error.Refused, publish(&r));
    try std.testing.expect(std.mem.indexOf(u8, r.why, "holds the tree of run later") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.why, "roll back later before resuming r1") != null);
    try std.testing.expectEqualStrings("later\n", try fileText(a, try std.fs.path.join(a, &.{ p.live, "PAYLOAD" })));
    try std.testing.expect(std.mem.eql(u8, kind(p.staged), "dir"));
}

test "resume refuses to recover a fallback hold over a later run's tree" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try resumePaths(a, "hold");
    defer fsx.deleteTree(a, fsx.cwd, p.root) catch {};
    try atomic.makedirs(p.live);
    try writeBytes(try std.fs.path.join(a, &.{ p.live, "PAYLOAD" }), "baseline\n");
    const baseline = try livecheck.snapshot(a, p.live);
    const hold = try a.print("{s}" ++ swap.fallback_hold_suffix, .{p.retired});
    sys.renameat(fsx.cwd, p.live, fsx.cwd, hold) catch return error.Unexpected;
    try atomic.makedirs(p.live);
    try writeBytes(try std.fs.path.join(a, &.{ p.live, "PAYLOAD" }), "later\n");
    try stampRun(a, p.live, "later");
    try atomic.makedirs(p.staged);
    try writeBytes(try std.fs.path.join(a, &.{ p.staged, "PAYLOAD" }), "staged\n");
    try stampRun(a, p.staged, "r1");
    const env = testEnv();
    var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    var r = try builtResume(a, &ctx, env, p, baseline);
    const live_ino = (try fsx.statAt(fsx.cwd, p.live, false)).ino;
    // Status lines go to stdout. The test runner's protocol uses that
    // descriptor, so the lines for this call go to /dev/null.
    const saved_rc = linux.dup(1);
    if (linux.errno(saved_rc) != .SUCCESS) return error.Unexpected;
    const saved: linux.fd_t = @intCast(saved_rc);
    const null_rc = linux.open("/dev/null", .{ .ACCMODE = .WRONLY }, 0);
    if (linux.errno(null_rc) != .SUCCESS) {
        _ = linux.close(saved);
        return error.Unexpected;
    }
    const null_fd: linux.fd_t = @intCast(null_rc);
    if (linux.errno(linux.dup2(null_fd, 1)) != .SUCCESS) return error.Unexpected;
    _ = linux.close(null_fd);
    defer {
        _ = linux.dup2(saved, 1);
        _ = linux.close(saved);
    }
    try std.testing.expectError(error.Refused, publish(&r));
    try std.testing.expect(std.mem.indexOf(u8, r.why, "holds the tree of run later") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.why, "roll back later before resuming r1") != null);
    try std.testing.expectEqualStrings("later\n", try fileText(a, try std.fs.path.join(a, &.{ p.live, "PAYLOAD" })));
    try std.testing.expectEqualStrings("later", treeRunId(a, p.live).?);
    try std.testing.expectEqual(live_ino, (try fsx.statAt(fsx.cwd, p.live, false)).ino);
    try std.testing.expect(isKind(p.retired, "missing"));
    try std.testing.expect(isKind(hold, "dir"));
    try std.testing.expectEqualStrings("baseline\n", try fileText(a, try std.fs.path.join(a, &.{ hold, "PAYLOAD" })));
}

// A kill during rollbackSteps leaves state complete. These counters and
// hooks belong to the test below: the first exchange or the first three
// fallback renames succeed, and the undo that follows a failed flush does
// not, so the names stay exchanged when the command exits.
var kill_exchanges: usize = 0;
var kill_renames: usize = 0;
var kill_syncs: usize = 0;

fn killExchangeOnce(first: [:0]const u8, second: [:0]const u8) linux.E {
    kill_exchanges += 1;
    if (kill_exchanges == 1) return linux.errno(linux.renameat2(linux.AT.FDCWD, first.ptr, linux.AT.FDCWD, second.ptr, .{ .EXCHANGE = true }));
    return .PERM;
}

fn killDenySync(_: []const u8) sys.Error!void {
    return error.Unexpected;
}

fn killRenameFailUndo(from: []const u8, to: []const u8) sys.Error!void {
    kill_renames += 1;
    if (kill_renames >= 4) return error.Unexpected;
    return sys.renameat(fsx.cwd, from, fsx.cwd, to);
}

fn killSyncFailFirst(path: []const u8) sys.Error!void {
    kill_syncs += 1;
    if (kill_syncs == 1) return error.Unexpected;
    return atomic.fsyncDir(path);
}

fn zEnv(a: Allocator, comptime fmt: []const u8, args: anytype) [*:0]const u8 {
    const text = std.fmt.allocPrint(a, fmt, args) catch linux.exit_group(2);
    const mem = a.allocSentinel(u8, text.len, 0) catch linux.exit_group(2);
    @memcpy(mem[0..text.len], text);
    return mem.ptr;
}

fn pauseMs(ms: u64) void {
    var req: linux.timespec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * 1_000_000) };
    var rem: linux.timespec = undefined;
    while (linux.errno(linux.nanosleep(&req, &rem)) == .INTR) req = rem;
}

fn silenceStdout() void {
    const sink = sys.openat(fsx.cwd, "/dev/null", .{ .ACCMODE = .WRONLY }, 0) catch linux.exit_group(2);
    _ = linux.dup2(@intCast(sink), 1);
    _ = linux.dup2(@intCast(sink), 2);
    sys.close(sink);
}

const KillPoint = enum {
    exchange_after,
    journal_write,
    journal_fsync,
    journal_rename,
    fallback_staged_to_live,
    exchange_undo,
    fallback_undo,

    fn pauseAt(self: KillPoint) ?[]const u8 {
        return switch (self) {
            .exchange_after => "rollback.swap:all/demo/1.lua.exchange.after",
            .journal_write => "journal.rollback-swap:all/demo/1.lua.write",
            .journal_fsync => "journal.rollback-swap:all/demo/1.lua.fsync",
            .journal_rename => "journal.rollback-swap:all/demo/1.lua.rename",
            .fallback_staged_to_live => "rollback.swap:all/demo/1.lua.fallback.staged-to-live",
            .exchange_undo, .fallback_undo => null,
        };
    }

    fn usesFallback(self: KillPoint) bool {
        return self == .fallback_staged_to_live or self == .fallback_undo;
    }
};

fn waitChild(child: linux.pid_t, status: *i32, flags: u32) !usize {
    while (true) {
        const wr = linux.waitpid(child, status, flags);
        switch (linux.errno(wr)) {
            .SUCCESS => return wr,
            .INTR => continue,
            else => return error.Wait,
        }
    }
}

fn stopChild(child: linux.pid_t, status: *i32) void {
    _ = linux.kill(-child, linux.SIG.KILL);
    _ = linux.kill(child, linux.SIG.KILL);
    while (linux.errno(linux.waitpid(child, status, 0)) == .INTR) {}
}

fn childRollback(a: Allocator, state_root: []const u8, point: KillPoint, ready: []const u8) void {
    _ = linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @intCast(@backingInt(linux.SIG.KILL)), 0, 0, 0);
    if (linux.getppid() == 1) linux.exit_group(2);
    _ = linux.setsid();
    silenceStdout();
    switch (point) {
        .exchange_undo => {
            kill_exchanges = 0;
            swap.ops.exchange = killExchangeOnce;
            swap.ops.sync_dir = killDenySync;
        },
        .fallback_undo => {
            kill_renames = 0;
            kill_syncs = 0;
            swap.ops.rename = killRenameFailUndo;
            swap.ops.sync_dir = killSyncFailFirst;
        },
        else => {},
    }
    var ctx: admin.Ctx = undefined;
    if (point.pauseAt()) |step| {
        const at = zEnv(a, "EB_STAGED_REBUILD_PAUSE_AT={s}", .{step});
        const rd = zEnv(a, "EB_STAGED_REBUILD_PAUSE_READY={s}", .{ready});
        const secs = zEnv(a, "EB_STAGED_REBUILD_PAUSE_SECONDS=60", .{});
        var items = [_:null]?[*:0]const u8{ at, rd, secs };
        const env: probe.Env = .{ .envp = &items };
        ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
        linux.exit_group(admin.rollback(&ctx, state_root, "r1", null, false, null, false));
    }
    const env = testEnv();
    ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    linux.exit_group(admin.rollback(&ctx, state_root, "r1", null, false, null, false));
}

fn reap(child: linux.pid_t, status: *i32) !void {
    var spins: usize = 0;
    while (spins < 4000) : (spins += 1) {
        const wr = waitChild(child, status, linux.W.NOHANG) catch return error.Wait;
        if (wr == child) return;
        if (wr != 0) return error.Wait;
        pauseMs(10);
    }
    stopChild(child, status);
    return error.ChildHung;
}

fn forkRollback(a: Allocator, state_root: []const u8, point: KillPoint, ready: []const u8) !void {
    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) return error.Fork;
    if (pid_rc == 0) childRollback(a, state_root, point, ready);
    const child: linux.pid_t = @intCast(pid_rc);
    var status: i32 = 0;
    if (point.pauseAt() != null) {
        var spins: usize = 0;
        const paused = while (spins < 4000) : (spins += 1) {
            if (std.mem.eql(u8, kind(ready), "file")) break true;
            const wr = waitChild(child, &status, linux.W.NOHANG) catch return error.Wait;
            if (wr == child) break false;
            if (wr != 0) return error.Wait;
            pauseMs(10);
        } else false;
        if (!paused) {
            stopChild(child, &status);
            std.debug.print("{s}: rollback never paused\n", .{@tagName(point)});
            return error.NeverPaused;
        }
        stopChild(child, &status);
        const bits: u32 = @bitCast(status);
        if (bits & 0x7f != @backingInt(linux.SIG.KILL)) return error.NotKilled;
        return;
    }
    try reap(child, &status);
    const bits: u32 = @bitCast(status);
    if (bits & 0x7f != 0) return error.Signaled;
    if ((bits >> 8) & 0xff != 2) {
        std.debug.print("{s}: exit {d}\n", .{ @tagName(point), (bits >> 8) & 0xff });
        return error.ExitCode;
    }
}

fn expectKind(path: []const u8, want: []const u8) !void {
    const got = kind(path);
    if (std.mem.eql(u8, got, want)) return;
    std.debug.print("{s}: expected {s}, found {s}\n", .{ path, want, got });
    return error.Kind;
}

fn modulePlan(a: Allocator, rel: []const u8, live_module: []const u8, staged: []const u8, live: []const u8, retired: []const u8, hash: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a,
        \\{{"rel":"{s}","live_module":"{s}","prepared":"{s}","staged":"{s}","live_software":"{s}","retired":"{s}","status":"published","existed":false,"new_hash":"{s}","published_at":1}}
    , .{ rel, live_module, live_module, staged, live, retired, hash });
}

/// `swapped_demo` plants the directories a crash after the exchange leaves:
/// this run's tree is already at demo's retired path and the journal still
/// says published.
fn plantRun(a: Allocator, root: []const u8, exchange_ok: bool, swapped_demo: bool) !struct { state: []const u8, demo_live: []const u8, demo_retired: []const u8, lib_retired: []const u8, hold: []const u8, generation: []const u8 } {
    const software = try std.fs.path.join(a, &.{ root, "software" });
    const modules = try std.fs.path.join(a, &.{ root, "modules" });
    const state_root = try std.fs.path.join(a, &.{ root, "state" });
    const demo_live = try std.fs.path.join(a, &.{ software, "demo/1" });
    const demo_retired = try std.fs.path.join(a, &.{ software, "demo/.1.r1" });
    const lib_live = try std.fs.path.join(a, &.{ software, "lib/1" });
    const lib_retired = try std.fs.path.join(a, &.{ software, "lib/.1.r1" });
    const generation = try std.fs.path.join(a, &.{ state_root, "generations/r1" });
    const hold = try std.fmt.allocPrint(a, "{s}.fallback-old", .{demo_retired});
    try atomic.makedirs(demo_live);
    try atomic.makedirs(demo_retired);
    try atomic.makedirs(lib_live);
    try atomic.makedirs(lib_retired);
    try atomic.makedirs(generation);
    try atomic.makedirs(try std.fs.path.join(a, &.{ modules, "all/demo" }));
    try atomic.makedirs(try std.fs.path.join(a, &.{ modules, "all/lib" }));
    try atomic.makedirs(try std.fs.path.join(a, &.{ state_root, "runs/r1" }));
    try atomic.makedirs(try std.fs.path.join(a, &.{ state_root, "staged" }));
    const demo_ours = if (swapped_demo) demo_retired else demo_live;
    const demo_prev = if (swapped_demo) demo_live else demo_retired;
    try writeBytes(try std.fs.path.join(a, &.{ demo_ours, "PAYLOAD" }), "ours\n");
    try writeBytes(try std.fs.path.join(a, &.{ demo_ours, ".eb-staged-rebuild-complete" }), "{\"run_id\":\"r1\"}\n");
    try writeBytes(try std.fs.path.join(a, &.{ demo_prev, "PAYLOAD" }), "prev\n");
    // swapped_demo is the stamp test: both trees already sit at the retired
    // names. The run id is on those directories only, so a gc that read the
    // live path would not keep them.
    const lib_ours = if (swapped_demo) lib_retired else lib_live;
    const lib_prev = if (swapped_demo) lib_live else lib_retired;
    try writeBytes(try std.fs.path.join(a, &.{ lib_ours, "PAYLOAD" }), "ours\n");
    try writeBytes(try std.fs.path.join(a, &.{ lib_ours, ".eb-staged-rebuild-complete" }), "{\"run_id\":\"r1\"}\n");
    try writeBytes(try std.fs.path.join(a, &.{ lib_prev, "PAYLOAD" }), "prev\n");
    const demo_mod = try std.fs.path.join(a, &.{ modules, "all/demo/1.lua" });
    const lib_mod = try std.fs.path.join(a, &.{ modules, "all/lib/1.lua" });
    // The module root stays a directory the swap does not rename, so gc can
    // decide the hidden trees when a fallback rename has taken the live name.
    const demo_text = try std.fmt.allocPrint(a, "local root = \"{s}\"\n", .{software});
    const lib_text = try std.fmt.allocPrint(a, "local root = \"{s}\"\n", .{software});
    try writeBytes(demo_mod, demo_text);
    try writeBytes(lib_mod, lib_text);
    var draw: [32]u8 = undefined;
    var lraw: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(demo_text, &draw, .{});
    std.crypto.hash.sha2.Sha256.hash(lib_text, &lraw, .{});
    const dhash = std.fmt.bytesToHex(draw, .lower);
    const lhash = std.fmt.bytesToHex(lraw, .lower);
    const demo_staged = try std.fs.path.join(a, &.{ state_root, "staged/demo" });
    const lib_staged = try std.fs.path.join(a, &.{ state_root, "staged/lib" });
    const demo = try modulePlan(a, "all/demo/1.lua", demo_mod, demo_staged, demo_live, demo_retired, &dhash);
    const lib = try modulePlan(a, "all/lib/1.lua", lib_mod, lib_staged, lib_live, lib_retired, &lhash);
    const body = try std.fmt.allocPrint(a,
        \\{{"schema":2,"publication":"directory-swap","run_id":"r1","state":"complete","state_root":"{s}","software":"{s}","modules":"{s}","generation_root":"{s}","backend":"installpath","grace_hours":144,"probes":{{"rename_exchange":{{"ok":{s}}}}},"links_plan":[],"modules_plan":[{s},{s}]}}
        \\
    , .{ state_root, software, modules, generation, if (exchange_ok) "true" else "false", lib, demo });
    try writeBytes(try std.fs.path.join(a, &.{ state_root, "runs/r1/journal.json" }), body);
    return .{ .state = state_root, .demo_live = demo_live, .demo_retired = demo_retired, .lib_retired = lib_retired, .hold = hold, .generation = generation };
}

fn quiet(command: *const fn (*admin.Ctx) u8, ctx: *admin.Ctx) !u8 {
    const sink = try sys.openat(fsx.cwd, "/dev/null", .{ .ACCMODE = .WRONLY }, 0);
    const saved = linux.dup(1);
    try std.testing.expect(linux.errno(saved) == .SUCCESS);
    try std.testing.expect(linux.errno(linux.dup2(@intCast(sink), 1)) == .SUCCESS);
    defer {
        _ = linux.dup2(@intCast(saved), 1);
        _ = linux.close(@intCast(saved));
        sys.close(sink);
    }
    return command(ctx);
}

fn runGc(ctx: *admin.Ctx) u8 {
    return admin.gc(ctx, gc_state, 0, false, false, null, false, null, "eb-keep-logs", null, false, null, false);
}

fn runRollback(ctx: *admin.Ctx) u8 {
    return admin.rollback(ctx, gc_state, "r1", null, false, null, false);
}

var gc_state: []const u8 = "";

fn gcKeeps(a: Allocator, point: KillPoint) !void {
    const root = try std.fmt.allocPrint(a, "/tmp/esr-gc-kill-{s}-{d}", .{ @tagName(point), linux.getpid() });
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    fsx.deleteTree(a, fsx.cwd, root) catch {};
    const site = try plantRun(a, root, !point.usesFallback(), false);
    const ready = try std.fs.path.join(a, &.{ root, "ready" });
    try forkRollback(a, site.state, point, ready);
    const env = testEnv();
    var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    gc_state = site.state;
    try std.testing.expectEqual(@as(u8, 0), try quiet(runGc, &ctx));
    try expectKind(site.demo_retired, "dir");
    try expectKind(site.lib_retired, "dir");
    try expectKind(site.generation, "dir");
    if (point == .fallback_staged_to_live) {
        try std.testing.expectEqualStrings("prev\n", try fileText(a, try std.fs.path.join(a, &.{ site.demo_retired, "PAYLOAD" })));
        try expectKind(site.hold, "dir");
        try std.testing.expectEqualStrings("ours\n", try fileText(a, try std.fs.path.join(a, &.{ site.hold, "PAYLOAD" })));
    } else {
        try std.testing.expectEqualStrings("ours\n", try fileText(a, try std.fs.path.join(a, &.{ site.demo_retired, "PAYLOAD" })));
    }
    try std.testing.expectEqualStrings("prev\n", try fileText(a, try std.fs.path.join(a, &.{ site.lib_retired, "PAYLOAD" })));
    try std.testing.expectEqual(@as(u8, 0), try quiet(runRollback, &ctx));
    const loaded = admin.loadRunJournal(a, site.state, "r1");
    try std.testing.expect(admin.eqlStr(pyfmt.get(loaded.journal, "state"), "rolled_back"));
    try expectKind(site.generation, "dir");
    try std.testing.expectEqualStrings("ours\n", try fileText(a, try std.fs.path.join(a, &.{ site.demo_retired, "PAYLOAD" })));
}

test "gc keeps the hidden trees when rollback is killed before it records rolled_back" {
    const points = [_]KillPoint{
        .exchange_after,
        .journal_write,
        .journal_fsync,
        .journal_rename,
        .fallback_staged_to_live,
        .exchange_undo,
        .fallback_undo,
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var failed: usize = 0;
    for (points) |point| {
        gcKeeps(a, point) catch |err| {
            std.debug.print("FAIL {s}: {s}\n", .{ @tagName(point), @errorName(err) });
            failed += 1;
        };
    }
    try std.testing.expectEqual(@as(usize, 0), failed);
}

/// A retired stamp that does not name this run expires at grace 0, including
/// when the live tree's stamp does. `linked` makes the stamp a symlink to a
/// file that names this run.
fn gcDropsStamp(a: Allocator, label: []const u8, stamp: []const u8, linked: bool) !void {
    const root = try std.fmt.allocPrint(a, "/tmp/esr-gc-bad-{s}-{d}", .{ label, linux.getpid() });
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    fsx.deleteTree(a, fsx.cwd, root) catch {};
    const live = try std.fs.path.join(a, &.{ root, "software/demo/1" });
    const retired = try std.fs.path.join(a, &.{ root, "software/demo/.1.r1" });
    const state_root = try std.fs.path.join(a, &.{ root, "state" });
    const generation = try std.fs.path.join(a, &.{ state_root, "generations/r1" });
    try atomic.makedirs(live);
    try atomic.makedirs(retired);
    try atomic.makedirs(generation);
    try atomic.makedirs(try std.fs.path.join(a, &.{ state_root, "runs/r1" }));
    try writeBytes(try std.fs.path.join(a, &.{ live, "PAYLOAD" }), "live\n");
    try writeBytes(try std.fs.path.join(a, &.{ live, ".eb-staged-rebuild-complete" }), "{\"run_id\":\"r1\"}\n");
    try writeBytes(try std.fs.path.join(a, &.{ retired, "PAYLOAD" }), "prev\n");
    const stamp_path = try std.fs.path.join(a, &.{ retired, ".eb-staged-rebuild-complete" });
    if (linked) {
        const target = try std.fs.path.join(a, &.{ root, "stamp-target" });
        try writeBytes(target, "{\"run_id\":\"r1\"}\n");
        try linkTo(target, stamp_path);
    } else try writeBytes(stamp_path, stamp);
    const body = try std.fmt.allocPrint(a,
        \\{{"schema":2,"run_id":"r1","state":"complete","modules_plan":[{{"rel":"demo/1","live_software":"{s}","retired":"{s}","status":"published","published_at":1}}]}}
        \\
    , .{ live, retired });
    try writeBytes(try std.fs.path.join(a, &.{ state_root, "runs/r1/journal.json" }), body);
    const env = testEnv();
    var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    gc_state = state_root;
    try std.testing.expectEqual(@as(u8, 0), try quiet(runGc, &ctx));
    try expectKind(retired, "missing");
    try expectKind(generation, "missing");
    try expectKind(live, "dir");
    try std.testing.expectEqualStrings("live\n", try fileText(a, try std.fs.path.join(a, &.{ live, "PAYLOAD" })));
}

test "gc keeps every hidden tree when a retired completion stamp names the run" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try gcDropsStamp(a, "foreign", "{\"run_id\":\"other\"}\n", false);
    try gcDropsStamp(a, "corrupt", "not-json\n", false);
    try gcDropsStamp(a, "empty", "", false);
    try gcDropsStamp(a, "blank", "   \n", false);
    try gcDropsStamp(a, "symlink", "", true);
    const root = try std.fmt.allocPrint(a, "/tmp/esr-gc-stamp-{d}", .{linux.getpid()});
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    fsx.deleteTree(a, fsx.cwd, root) catch {};
    const site = try plantRun(a, root, true, true);
    const env = testEnv();
    var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    gc_state = site.state;
    try std.testing.expectEqual(@as(u8, 0), try quiet(runGc, &ctx));
    try expectKind(site.demo_retired, "dir");
    try expectKind(site.lib_retired, "dir");
    try expectKind(site.generation, "dir");
    try std.testing.expectEqualStrings("ours\n", try fileText(a, try std.fs.path.join(a, &.{ site.demo_retired, "PAYLOAD" })));
    try std.testing.expectEqual(@as(u8, 0), try quiet(runRollback, &ctx));
    const loaded = admin.loadRunJournal(a, site.state, "r1");
    try std.testing.expect(admin.eqlStr(pyfmt.get(loaded.journal, "state"), "rolled_back"));
    try expectKind(site.generation, "dir");
    try std.testing.expectEqualStrings("ours\n", try fileText(a, try std.fs.path.join(a, &.{ site.lib_retired, "PAYLOAD" })));
}

fn expectLandedStop(a: Allocator, state_root: []const u8, run_id: []const u8) !void {
    const loaded = admin.loadRunJournal(a, state_root, run_id);
    try std.testing.expect(pyfmt.truthy(pyfmt.get(loaded.journal, "landed_stopped")));
}

fn rollbackStops(a: Allocator, ctx: *admin.Ctx, env: probe.Env, state_root: []const u8, run_id: []const u8, software: []const u8, modules: []const u8) !void {
    swap.clearLandedStop();
    const loaded = admin.loadRunJournal(a, state_root, run_id);
    var again = testRun(a, ctx, env, loaded.journal);
    again.path = loaded.path;
    again.spec.state_root = state_root;
    again.spec.software = software;
    again.spec.modules = modules;
    try std.testing.expectError(error.NeedsIntervention, rollbackRun(&again));
    try std.testing.expect(std.mem.indexOf(u8, again.why, "stops for intervention") != null);
}

fn stageGcKeeps(a: Allocator, ctx: *admin.Ctx, state_root: []const u8, retired: []const []const u8) !void {
    const sink = try sys.openat(fsx.cwd, "/dev/null", .{ .ACCMODE = .WRONLY }, 0);
    const saved = linux.dup(1);
    try std.testing.expect(linux.errno(saved) == .SUCCESS);
    try std.testing.expect(linux.errno(linux.dup2(@intCast(sink), 1)) == .SUCCESS);
    defer {
        _ = linux.dup2(@intCast(saved), 1);
        _ = linux.close(@intCast(saved));
        sys.close(sink);
    }
    try std.testing.expectEqual(@as(u8, 0), admin.gc(ctx, state_root, 0, false, false, null, false, null, "eb-keep-logs", null, false, null, false));
    for (retired) |path| try std.testing.expect(isKind(path, "dir"));
    _ = a;
}

test "rotationStage saves a landed flush on both owners" {
    try std.testing.expect(linux.geteuid() != 0);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try a.print("/tmp/esr-rotate-owners-{d}", .{linux.getpid()});
    defer {
        swap.disarmLandedFault();
        swap.clearLandedStop();
        fsx.deleteTree(a, fsx.cwd, root) catch {};
    }
    const software = try std.fs.path.join(a, &.{ root, "software" });
    const modules = try std.fs.path.join(a, &.{ root, "modules" });
    const state_root = try std.fs.path.join(a, &.{ root, "state" });
    const demo = try std.fs.path.join(a, &.{ software, "demo" });
    const live = try std.fs.path.join(a, &.{ demo, "1" });
    const retired_a = try std.fs.path.join(a, &.{ demo, ".1.a" });
    const retired_b = try std.fs.path.join(a, &.{ demo, ".1.b" });
    const retired_c = try std.fs.path.join(a, &.{ demo, ".1.c" });
    const hold = try a.print("{s}.fallback-old", .{retired_a});
    const module = try std.fs.path.join(a, &.{ modules, "all", "demo", "1.lua" });
    try atomic.makedirs(demo);
    try atomic.makedirs(retired_b);
    try atomic.makedirs(retired_c);
    try atomic.makedirs(live);
    try atomic.makedirs(hold);
    try atomic.makedirs(std.fs.path.dirname(module).?);
    try writeBytes(try std.fs.path.join(a, &.{ retired_b, "PAYLOAD" }), "bee\n");
    try writeBytes(try std.fs.path.join(a, &.{ hold, "PAYLOAD" }), "held\n");
    try writeBytes(module, try a.print("local root = \"{s}\"\n", .{live}));
    const ids = [_]struct { id: []const u8, retired: []const u8, completed: i64, published: i64 }{
        .{ .id = "t", .retired = try std.fs.path.join(a, &.{ demo, ".1.t" }), .completed = 1, .published = 0 },
        .{ .id = "a", .retired = retired_a, .completed = 2, .published = 0 },
        .{ .id = "b", .retired = retired_b, .completed = 3, .published = 0 },
        .{ .id = "c", .retired = retired_c, .completed = 4, .published = 4_000_000_000 },
    };
    for (ids) |one| try writeRunJournal(a, state_root, one.id, try ownerJournal(a, one.id, state_root, software, modules, live, one.retired, module, one.completed, one.published, false));
    swap.armLandedRenameFlush(2);
    const env = testEnv();
    var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    var rolling = testRun(a, &ctx, env, .{ .dict = &.{} });
    rolling.spec.state_root = state_root;
    rolling.spec.software = software;
    rolling.spec.modules = modules;
    try std.testing.expectError(error.NeedsIntervention, rollbackTo(&rolling, "t"));
    try expectLandedStop(a, state_root, "a");
    try expectLandedStop(a, state_root, "b");
    const newest = admin.loadRunJournal(a, state_root, "c");
    try std.testing.expect(!pyfmt.truthy(pyfmt.get(newest.journal, "landed_stopped")));
    try rollbackStops(a, &ctx, env, state_root, "a", software, modules);
    try rollbackStops(a, &ctx, env, state_root, "b", software, modules);
    try std.testing.expect(isKind(retired_a, "dir"));
    try std.testing.expect(isKind(retired_b, "dir"));
    try stageGcKeeps(a, &ctx, state_root, &.{ retired_a, retired_b, retired_c });
    try std.testing.expect(isKind(retired_a, "dir"));
    try std.testing.expect(isKind(retired_b, "dir"));
    try std.testing.expectEqualStrings("bee\n", try fileText(a, try std.fs.path.join(a, &.{ retired_a, "PAYLOAD" })));
    try std.testing.expectEqualStrings("held\n", try fileText(a, try std.fs.path.join(a, &.{ retired_b, "PAYLOAD" })));
}

test "rollback --to saves a landed flush on the older pair's owners" {
    try std.testing.expect(linux.geteuid() != 0);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try a.print("/tmp/esr-rollback-owners-{d}", .{linux.getpid()});
    defer {
        swap.disarmLandedFault();
        swap.clearLandedStop();
        fsx.deleteTree(a, fsx.cwd, root) catch {};
    }
    const software = try std.fs.path.join(a, &.{ root, "software" });
    const modules = try std.fs.path.join(a, &.{ root, "modules" });
    const state_root = try std.fs.path.join(a, &.{ root, "state" });
    const demo = try std.fs.path.join(a, &.{ software, "demo" });
    const live = try std.fs.path.join(a, &.{ demo, "1" });
    const retired_a = try std.fs.path.join(a, &.{ demo, ".1.a" });
    const retired_b = try std.fs.path.join(a, &.{ demo, ".1.b" });
    const retired_c = try std.fs.path.join(a, &.{ demo, ".1.c" });
    const module = try std.fs.path.join(a, &.{ modules, "all", "demo", "1.lua" });
    try atomic.makedirs(live);
    try atomic.makedirs(retired_a);
    try atomic.makedirs(retired_b);
    try atomic.makedirs(retired_c);
    try atomic.makedirs(std.fs.path.dirname(module).?);
    try stampRun(a, retired_a, "t");
    try stampRun(a, retired_b, "a");
    try stampRun(a, retired_c, "b");
    try stampRun(a, live, "c");
    try writeBytes(try std.fs.path.join(a, &.{ retired_a, "PAYLOAD" }), "ta\n");
    try writeBytes(try std.fs.path.join(a, &.{ retired_b, "PAYLOAD" }), "ay\n");
    try writeBytes(try std.fs.path.join(a, &.{ retired_c, "PAYLOAD" }), "be\n");
    try writeBytes(try std.fs.path.join(a, &.{ live, "PAYLOAD" }), "ce\n");
    try writeBytes(module, try a.print("local root = \"{s}\"\n", .{live}));
    const ids = [_]struct { id: []const u8, retired: []const u8, completed: i64 }{
        .{ .id = "t", .retired = try std.fs.path.join(a, &.{ demo, ".1.t" }), .completed = 1 },
        .{ .id = "a", .retired = retired_a, .completed = 2 },
        .{ .id = "b", .retired = retired_b, .completed = 3 },
        .{ .id = "c", .retired = retired_c, .completed = 4 },
    };
    for (ids) |one| try writeRunJournal(a, state_root, one.id, try ownerJournal(a, one.id, state_root, software, modules, live, one.retired, module, one.completed, 0, false));
    swap.armLandedRenameFlush(2);
    const env = testEnv();
    var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    var rolling = testRun(a, &ctx, env, .{ .dict = &.{} });
    rolling.spec.state_root = state_root;
    rolling.spec.software = software;
    rolling.spec.modules = modules;
    try std.testing.expectError(error.NeedsIntervention, rollbackTo(&rolling, "t"));
    try expectLandedStop(a, state_root, "a");
    try expectLandedStop(a, state_root, "b");
    const newest = admin.loadRunJournal(a, state_root, "c");
    try std.testing.expect(!pyfmt.truthy(pyfmt.get(newest.journal, "landed_stopped")));
    try rollbackStops(a, &ctx, env, state_root, "a", software, modules);
    try rollbackStops(a, &ctx, env, state_root, "b", software, modules);
    try stageGcKeeps(a, &ctx, state_root, &.{ retired_b, retired_c });
    try std.testing.expect(isKind(retired_b, "dir"));
    try std.testing.expect(isKind(retired_c, "dir"));
    try std.testing.expectEqualStrings("ta\n", try fileText(a, try std.fs.path.join(a, &.{ retired_b, "PAYLOAD" })));
}

test "a symlink ancestor of the software prefix is followed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try a.print("/tmp/esr-prefix-link-{d}", .{linux.getpid()});
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const real = try std.fs.path.join(a, &.{ root, "real" });
    const software = try std.fs.path.join(a, &.{ root, "link", "software" });
    const state_root = try std.fs.path.join(a, &.{ root, "state" });
    const gen = try std.fs.path.join(a, &.{ state_root, "generations", "r1" });
    const live = try std.fs.path.join(a, &.{ software, "demo", "1" });
    const retired = try std.fs.path.join(a, &.{ software, "demo", ".1.r1" });
    const staged = try std.fs.path.join(a, &.{ gen, "software", "demo", "1" });
    const outside = try std.fs.path.join(a, &.{ root, "outside" });
    try atomic.makedirs(try std.fs.path.join(a, &.{ real, "software", "demo", "1" }));
    try atomic.makedirs(staged);
    try atomic.makedirs(outside);
    try linkTo(real, try std.fs.path.join(a, &.{ root, "link" }));
    try writeBytes(try std.fs.path.join(a, &.{ live, "PAYLOAD" }), "old\n");
    try writeBytes(try std.fs.path.join(a, &.{ staged, "PAYLOAD" }), "new\n");
    try writeBytes(try std.fs.path.join(a, &.{ staged, ".eb-staged-rebuild-complete" }), "{\"run_id\":\"r1\"}\n");
    const env = testEnv();
    var ctx: admin.Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    const item = Py{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "rel", .value = Py.s("demo/1") },
        .{ .key = "staged", .value = Py.s(staged) },
        .{ .key = "retired", .value = Py.s(retired) },
        .{ .key = "live_software", .value = Py.s(live) },
    }) };
    var r = testRun(a, &ctx, env, .{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "generation_root", .value = Py.s(gen) },
        .{ .key = "software", .value = Py.s(software) },
        .{ .key = "state_root", .value = Py.s(state_root) },
        .{ .key = "run_id", .value = Py.s("r1") },
    }) });
    r.spec.software = software;
    r.spec.state_root = state_root;
    try prepareSwapSource(&r, item, "r1");
    try std.testing.expectEqualStrings("new\n", try fileText(a, try std.fs.path.join(a, &.{ retired, "PAYLOAD" })));
    try std.testing.expectEqualStrings("old\n", try fileText(a, try std.fs.path.join(a, &.{ live, "PAYLOAD" })));
    const escape = try std.fs.path.join(a, &.{ software, "escape" });
    try linkTo(outside, escape);
    try std.testing.expectError(error.NotDir, pinStageParent("/", try std.fs.path.join(a, &.{ escape, "child" })));
    const hole = try std.fs.path.join(a, &.{ state_root, "hole" });
    try linkTo(outside, hole);
    try std.testing.expectError(error.NotDir, pinStageParent("/", try std.fs.path.join(a, &.{ hole, "r1" })));
    var why: swap.Why = .{};
    _ = try swap.swapDirectories(a, live, retired, true, true, .{}, "swap", &why);
    try std.testing.expectEqualStrings("new\n", try fileText(a, try std.fs.path.join(a, &.{ live, "PAYLOAD" })));
    try std.testing.expectEqualStrings("old\n", try fileText(a, try std.fs.path.join(a, &.{ retired, "PAYLOAD" })));
    try std.testing.expect(isKind(try std.fs.path.join(a, &.{ root, "link" }), "symlink"));
}

const SealedPaths = struct {
    root: []const u8,
    gen: []const u8,
    staged: []const u8,
    dest: []const u8,
};

fn sealedPaths(a: Allocator, label: []const u8) !SealedPaths {
    const root = try a.print("/tmp/esr-{s}-{d}", .{ label, linux.getpid() });
    const gen = try std.fs.path.join(a, &.{ root, "gen" });
    const staged = try std.fs.path.join(a, &.{ gen, "software", "demo", "1" });
    const dest = try std.fs.path.join(a, &.{ root, "dest", "moved" });
    try atomic.makedirs(staged);
    try atomic.makedirs(std.fs.path.dirname(dest).?);
    return .{ .root = root, .gen = gen, .staged = staged, .dest = dest };
}

fn releaseSealed(a: Allocator, tree: SealedPaths) void {
    chmod(tree.staged, 0o755) catch {};
    chmod(tree.dest, 0o755) catch {};
    fsx.deleteTree(a, fsx.cwd, tree.root) catch {};
}

fn journalBeside(a: Allocator, path: []const u8) ![]u8 {
    const parent = std.fs.path.dirname(path) orelse "/";
    const base = std.fs.path.basename(path);
    return std.fmt.allocPrint(a, "{s}/.{s}.ebsr-seal", .{ parent, base });
}

fn freshRun(a: Allocator, ctx: *admin.Ctx, journal: Py) R {
    return testRun(a, ctx, testEnv(), journal);
}

var acl_saved: atomic.Ops = .{};
var acl_installed: bool = false;
var acl_watch: u64 = 0;
var acl_saw_writable: bool = false;
var acl_saw_restored: bool = false;
var acl_fail_sync: bool = false;
var acl_sync_ino: [16]u64 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
var acl_sync_len: usize = 0;
var acl_sample_ino: u64 = 0;
var acl_sample_path: []const u8 = "";
var acl_sample_writable: ?bool = null;

fn sealErrno(e: linux.E) usize {
    return @as(usize, @bitCast(@as(isize, -@as(isize, @backingInt(e)))));
}

fn aclNote(fd: sys.fd_t) void {
    if (acl_watch == 0) return;
    const st = fsx.fstat(fd) catch return;
    if (st.ino != acl_watch) return;
    if (st.perm() & 0o200 != 0) acl_saw_writable = true else if (acl_saw_writable) acl_saw_restored = true;
}

fn aclGet(fd: sys.fd_t, name: [:0]const u8, buf: []u8) usize {
    aclNote(fd);
    return acl_saved.fgetxattr(fd, name, buf);
}

fn aclSet(fd: sys.fd_t, name: [:0]const u8, value: []const u8) usize {
    aclNote(fd);
    return acl_saved.fsetxattr(fd, name, value);
}

fn noteSync(fd: sys.fd_t) void {
    const st = fsx.fstat(fd) catch return;
    if (acl_sync_len < acl_sync_ino.len) {
        acl_sync_ino[acl_sync_len] = st.ino;
        acl_sync_len += 1;
    }
    if (acl_sample_writable != null or acl_sample_ino == 0 or st.ino != acl_sample_ino or acl_sample_path.len == 0) return;
    const child = fsx.statAt(fsx.cwd, acl_sample_path, false) catch return;
    acl_sample_writable = child.perm() & 0o200 != 0;
}

fn aclSync(fd: sys.fd_t) usize {
    noteSync(fd);
    if (acl_fail_sync and acl_watch != 0) {
        if (fsx.fstat(fd)) |st| {
            if (st.ino == acl_watch and st.perm() & 0o200 == 0) return sealErrno(.IO);
        } else |_| {}
    }
    return acl_saved.fsync(fd);
}

fn sawSync(ino: u64) bool {
    for (acl_sync_ino[0..acl_sync_len]) |got| if (got == ino) return true;
    return false;
}

fn installSealWatch() void {
    if (comptime !atomic.replaceable) return;
    if (acl_installed) return;
    acl_saved = atomic.ops.*;
    atomic.ops.fgetxattr = aclGet;
    atomic.ops.fsetxattr = aclSet;
    atomic.ops.fsync = aclSync;
    acl_installed = true;
}

fn endSealWatch() void {
    test_mismatch = false;
    test_restore_mode_fail = false;
    test_reverse_rename_fail = false;
    undo_flush_fail_at = 0;
    undo_flush_count = 0;
    test_fsync_close_fail = "";
    acl_watch = 0;
    acl_saw_writable = false;
    acl_saw_restored = false;
    acl_fail_sync = false;
    test_restore_list_fail = false;
    acl_sync_len = 0;
    acl_sample_ino = 0;
    acl_sample_path = "";
    acl_sample_writable = null;
    if (comptime !atomic.replaceable) return;
    if (!acl_installed) return;
    atomic.ops.* = acl_saved;
    acl_installed = false;
}

test "an undone sealed rename writes the access list before and after the mode restore" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    endSealWatch();
    defer endSealWatch();
    const tree = try sealedPaths(a, "acl-phases");
    defer releaseSealed(a, tree);
    try chmod(tree.staged, 0o555);
    var ctx: admin.Ctx = .{ .a = a, .env = testEnv(), .pause = .{ .env = testEnv() } };
    var r = freshRun(a, &ctx, .{ .dict = &.{} });
    const held = try pinStageParent(tree.gen, tree.staged);
    defer sys.close(held.fd);
    acl_watch = (try fsx.statAt(fsx.cwd, tree.staged, false)).ino;
    installSealWatch();
    test_mismatch = true;
    const failed = moveSealed(&r, held, tree.staged, tree.dest);
    try std.testing.expectError(error.Refused, failed);
    try std.testing.expect(isKind(tree.dest, "missing"));
    try std.testing.expectEqual(@as(u32, 0o555), (try fsx.statAt(fsx.cwd, tree.staged, false)).perm());
    if (!acl_saw_writable or !acl_saw_restored) {
        std.debug.print("access-list phases writable={} restored={}\n", .{ acl_saw_writable, acl_saw_restored });
        return error.TestUnexpectedResult;
    }
}

test "a failed source-parent flush of an undone sealed rename keeps the journal" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    endSealWatch();
    defer endSealWatch();
    const tree = try sealedPaths(a, "keep-journal");
    defer releaseSealed(a, tree);
    try chmod(tree.staged, 0o555);
    var ctx: admin.Ctx = .{ .a = a, .env = testEnv(), .pause = .{ .env = testEnv() } };
    var r = freshRun(a, &ctx, .{ .dict = &.{} });
    const held = try pinStageParent(tree.gen, tree.staged);
    defer sys.close(held.fd);
    const journal = try journalBeside(a, tree.staged);
    test_mismatch = true;
    undo_flush_fail_at = 2;
    undo_flush_count = 0;
    const failed = moveSealed(&r, held, tree.staged, tree.dest);
    try std.testing.expectError(error.NeedsIntervention, failed);
    try std.testing.expect(isKind(tree.dest, "missing"));
    try std.testing.expectEqual(@as(u32, 0o555), (try fsx.statAt(fsx.cwd, tree.staged, false)).perm());
    if (!isKind(journal, "file")) {
        std.debug.print("journal removed {s}: {s}\n", .{ journal, r.why });
        return error.TestUnexpectedResult;
    }
}

test "a failed mode restore of an undone sealed rename keeps the journal" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    endSealWatch();
    defer endSealWatch();
    const tree = try sealedPaths(a, "mode-keeps-journal");
    defer releaseSealed(a, tree);
    defer {
        test_mismatch = false;
        test_restore_mode_fail = false;
    }
    try chmod(tree.staged, 0o555);
    var ctx: admin.Ctx = .{ .a = a, .env = testEnv(), .pause = .{ .env = testEnv() } };
    var r = freshRun(a, &ctx, .{ .dict = &.{} });
    const held = try pinStageParent(tree.gen, tree.staged);
    defer sys.close(held.fd);
    const journal = try journalBeside(a, tree.staged);
    test_mismatch = true;
    test_restore_mode_fail = true;
    const failed = moveSealed(&r, held, tree.staged, tree.dest);
    try std.testing.expectError(error.Refused, failed);
    try std.testing.expectEqual(@as(u32, 0o755), (try fsx.statAt(fsx.cwd, tree.staged, false)).perm());
    if (!isKind(journal, "file")) {
        std.debug.print("journal removed after a failed mode restore {s}: {s}\n", .{ journal, r.why });
        return error.TestUnexpectedResult;
    }
}

test "a failed list restore of an undone sealed rename keeps the journal" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    endSealWatch();
    defer endSealWatch();
    const tree = try sealedPaths(a, "list-keeps-journal");
    defer releaseSealed(a, tree);
    defer {
        test_mismatch = false;
        test_restore_list_fail = false;
    }
    try chmod(tree.staged, 0o555);
    var ctx: admin.Ctx = .{ .a = a, .env = testEnv(), .pause = .{ .env = testEnv() } };
    var r = freshRun(a, &ctx, .{ .dict = &.{} });
    const held = try pinStageParent(tree.gen, tree.staged);
    defer sys.close(held.fd);
    const journal = try journalBeside(a, tree.staged);
    test_mismatch = true;
    test_restore_list_fail = true;
    const failed = moveSealed(&r, held, tree.staged, tree.dest);
    try std.testing.expectError(error.Refused, failed);
    if (!isKind(journal, "file")) {
        std.debug.print("journal removed after a failed list restore {s}: {s}\n", .{ journal, r.why });
        return error.TestUnexpectedResult;
    }
}

test "a failed directory flush of a failed sealed rename keeps the journal" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    endSealWatch();
    defer endSealWatch();
    const tree = try sealedPaths(a, "rename-sync-keeps");
    defer releaseSealed(a, tree);
    defer {
        acl_fail_sync = false;
        acl_watch = 0;
    }
    try chmod(tree.staged, 0o555);
    try atomic.makedirs(tree.dest);
    try writeBytes(try std.fs.path.join(a, &.{ tree.dest, "busy" }), "x\n");
    var ctx: admin.Ctx = .{ .a = a, .env = testEnv(), .pause = .{ .env = testEnv() } };
    var r = freshRun(a, &ctx, .{ .dict = &.{} });
    const held = try pinStageParent(tree.gen, tree.staged);
    defer sys.close(held.fd);
    const journal = try journalBeside(a, tree.staged);
    const ino = (try fsx.statAt(fsx.cwd, tree.staged, false)).ino;
    installSealWatch();
    acl_watch = ino;
    acl_fail_sync = true;
    const failed = moveSealed(&r, held, tree.staged, tree.dest);
    try std.testing.expectError(error.Refused, failed);
    if (!isKind(journal, "file")) {
        std.debug.print("journal removed after a failed rename flush {s}: {s}\n", .{ journal, r.why });
        return error.TestUnexpectedResult;
    }
}

test "a failed flush after a sealed rename is refused" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    endSealWatch();
    defer endSealWatch();
    const tree = try sealedPaths(a, "sync-refused");
    defer releaseSealed(a, tree);
    try chmod(tree.staged, 0o555);
    var ctx: admin.Ctx = .{ .a = a, .env = testEnv(), .pause = .{ .env = testEnv() } };
    var r = freshRun(a, &ctx, .{ .dict = &.{} });
    const held = try pinStageParent(tree.gen, tree.staged);
    defer sys.close(held.fd);
    acl_watch = (try fsx.statAt(fsx.cwd, tree.staged, false)).ino;
    acl_fail_sync = true;
    installSealWatch();
    const failed = moveSealed(&r, held, tree.staged, tree.dest);
    try std.testing.expectError(error.Refused, failed);
    try expectFlush(r.why, tree.dest);
    try std.testing.expectEqual(@as(u32, 0o555), (try fsx.statAt(fsx.cwd, tree.dest, false)).perm());
}

test "a resume restores a sealed directory from its journal" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    endSealWatch();
    defer endSealWatch();
    const tree = try sealedPaths(a, "resume-mode");
    defer releaseSealed(a, tree);
    // Move the staged directory to the retired name. It stays owner-writable.
    // The journal left in the staged parent records mode 0555.
    try writeBytes(try std.fs.path.join(a, &.{ tree.staged, "PAYLOAD" }), "x\n");
    try writeBytes(try std.fs.path.join(a, &.{ tree.staged, ".eb-staged-rebuild-complete" }), "{\"run_id\":\"r1\"}\n");
    sys.renameat(fsx.cwd, tree.staged, fsx.cwd, tree.dest) catch |err| return err;
    try writeSealAt(try journalBeside(a, tree.staged), tree.dest, 365, "-");
    var ctx: admin.Ctx = .{ .a = a, .env = testEnv(), .pause = .{ .env = testEnv() } };
    const item = Py{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "rel", .value = Py.s("demo/1") },
        .{ .key = "staged", .value = Py.s(tree.staged) },
        .{ .key = "retired", .value = Py.s(tree.dest) },
        .{ .key = "live_software", .value = Py.s(try std.fs.path.join(a, &.{ tree.root, "software", "demo", "1" })) },
    }) };
    var r = freshRun(a, &ctx, .{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "generation_root", .value = Py.s(tree.gen) },
        .{ .key = "run_id", .value = Py.s("r1") },
    }) });
    prepareSwapSource(&r, item, "r1") catch |err| {
        std.debug.print("resume {s}: {s}\n", .{ @errorName(err), r.why });
        return err;
    };
    try std.testing.expectEqual(@as(u32, 0o555), (try fsx.statAt(fsx.cwd, tree.dest, false)).perm());
}

test "a sealed rename drops the journal only after the destination parent is flushed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    endSealWatch();
    defer endSealWatch();
    const tree = try sealedPaths(a, "drop-after-dest");
    defer releaseSealed(a, tree);
    try writeBytes(try std.fs.path.join(a, &.{ tree.staged, "PAYLOAD" }), "x\n");
    try chmod(tree.staged, 0o555);
    const live = try std.fs.path.join(a, &.{ tree.root, "software", "demo", "1" });
    var ctx: admin.Ctx = .{ .a = a, .env = testEnv(), .pause = .{ .env = testEnv() } };
    const item = Py{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "rel", .value = Py.s("demo/1") },
        .{ .key = "staged", .value = Py.s(tree.staged) },
        .{ .key = "retired", .value = Py.s(tree.dest) },
        .{ .key = "live_software", .value = Py.s(live) },
    }) };
    var r = freshRun(a, &ctx, .{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "generation_root", .value = Py.s(tree.gen) },
        .{ .key = "run_id", .value = Py.s("r1") },
    }) });
    const journal = try journalBeside(a, tree.staged);
    test_fsync_close_fail = std.fs.path.dirname(tree.dest).?;
    const failed = prepareSwapSource(&r, item, "r1");
    try std.testing.expectError(error.Refused, failed);
    try expectFlush(r.why, test_fsync_close_fail);
    if (!isKind(journal, "file")) {
        std.debug.print("journal removed before dest flush {s}: {s}\n", .{ journal, r.why });
        return error.TestUnexpectedResult;
    }
}

test "an undone sealed rename flushes the source parent before the destination parent" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    endSealWatch();
    defer endSealWatch();
    const tree = try sealedPaths(a, "undo-parent-order");
    defer releaseSealed(a, tree);
    try chmod(tree.staged, 0o555);
    var ctx: admin.Ctx = .{ .a = a, .env = testEnv(), .pause = .{ .env = testEnv() } };
    var r = freshRun(a, &ctx, .{ .dict = &.{} });
    const held = try pinStageParent(tree.gen, tree.staged);
    defer sys.close(held.fd);
    test_mismatch = true;
    undo_flush_fail_at = 2;
    undo_flush_count = 0;
    const failed = moveSealed(&r, held, tree.staged, tree.dest);
    try std.testing.expectError(error.NeedsIntervention, failed);
    try std.testing.expectEqual(@as(usize, 3), undo_flush_count);
    try expectFlush(r.why, tree.staged);
    if (std.mem.indexOf(u8, r.why, tree.dest) != null) {
        std.debug.print("destination flushed before the source parent: {s}\n", .{r.why});
        return error.TestUnexpectedResult;
    }
}

test "a sealed rename flushes the destination parent before the source parent" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    endSealWatch();
    defer endSealWatch();
    const tree = try sealedPaths(a, "dest-before-source");
    defer releaseSealed(a, tree);
    try writeBytes(try std.fs.path.join(a, &.{ tree.staged, "PAYLOAD" }), "x\n");
    try chmod(tree.staged, 0o555);
    const live = try std.fs.path.join(a, &.{ tree.root, "software", "demo", "1" });
    var ctx: admin.Ctx = .{ .a = a, .env = testEnv(), .pause = .{ .env = testEnv() } };
    const item = Py{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "rel", .value = Py.s("demo/1") },
        .{ .key = "staged", .value = Py.s(tree.staged) },
        .{ .key = "retired", .value = Py.s(tree.dest) },
        .{ .key = "live_software", .value = Py.s(live) },
    }) };
    var r = freshRun(a, &ctx, .{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "generation_root", .value = Py.s(tree.gen) },
        .{ .key = "run_id", .value = Py.s("r1") },
    }) });
    const journal = try journalBeside(a, tree.staged);
    const dir_ino = (try fsx.statAt(fsx.cwd, tree.staged, false)).ino;
    installSealWatch();
    test_fsync_close_fail = std.fs.path.dirname(tree.staged).?;
    const failed = prepareSwapSource(&r, item, "r1");
    try std.testing.expectError(error.Refused, failed);
    try expectFlush(r.why, test_fsync_close_fail);
    try std.testing.expectEqual(@as(u32, 0o555), (try fsx.statAt(fsx.cwd, tree.dest, false)).perm());
    if (!sawSync(dir_ino)) {
        std.debug.print("directory inode {d} was not flushed before the source parent\n", .{dir_ino});
        return error.TestUnexpectedResult;
    }
    if (isKind(journal, "file")) {
        std.debug.print("source parent flushed before the destination parent {s}: {s}\n", .{ journal, r.why });
        return error.TestUnexpectedResult;
    }
}

test "a resumed seal flushes the journal parent before the write bit returns" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    endSealWatch();
    defer endSealWatch();
    const tree = try sealedPaths(a, "arm-parent-sync");
    defer releaseSealed(a, tree);
    try chmod(tree.staged, 0o555);
    try writeSealAt(try journalBeside(a, tree.staged), tree.staged, 365, "-");
    const held = try pinStageParent(tree.gen, tree.staged);
    defer sys.close(held.fd);
    const fd = try fsx.openDir(held.fd, held.name, false);
    defer sys.close(fd);
    const parent_ino = (try fsx.fstat(held.fd)).ino;
    acl_sample_ino = parent_ino;
    acl_sample_path = tree.staged;
    installSealWatch();
    var why: []const u8 = "";
    var ticket = dirseal.arm(a, fd, held.fd, held.name, tree.staged, &why) catch |err| {
        std.debug.print("arm {s}: {s}\n", .{ @errorName(err), why });
        return err;
    };
    defer if (ticket) |*t| t.deinit();
    try std.testing.expect((try fsx.fstat(fd)).perm() & 0o200 != 0);
    const sampled = acl_sample_writable orelse {
        std.debug.print("journal parent {d} was not flushed, syncs {d}\n", .{ parent_ino, acl_sync_len });
        return error.TestUnexpectedResult;
    };
    if (sampled) {
        std.debug.print("journal parent flushed after the write bit returned\n", .{});
        return error.TestUnexpectedResult;
    }
}

test "a new seal flushes the journal parent before the write bit returns" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    endSealWatch();
    defer endSealWatch();
    const tree = try sealedPaths(a, "new-seal-parent-sync");
    defer releaseSealed(a, tree);
    try chmod(tree.staged, 0o555);
    const held = try pinStageParent(tree.gen, tree.staged);
    defer sys.close(held.fd);
    const fd = try fsx.openDir(held.fd, held.name, false);
    defer sys.close(fd);
    const parent_ino = (try fsx.fstat(held.fd)).ino;
    acl_sample_ino = parent_ino;
    acl_sample_path = tree.staged;
    installSealWatch();
    var why: []const u8 = "";
    var ticket = dirseal.arm(a, fd, held.fd, held.name, tree.staged, &why) catch |err| {
        std.debug.print("arm {s}: {s}\n", .{ @errorName(err), why });
        return err;
    };
    defer if (ticket) |*t| t.deinit();
    try std.testing.expect(ticket != null);
    try std.testing.expect((try fsx.fstat(fd)).perm() & 0o200 != 0);
    const sampled = acl_sample_writable orelse {
        std.debug.print("journal parent {d} was not flushed, syncs {d}\n", .{ parent_ino, acl_sync_len });
        return error.TestUnexpectedResult;
    };
    if (sampled) {
        std.debug.print("journal parent flushed after the write bit returned\n", .{});
        return error.TestUnexpectedResult;
    }
}

test "a resume restores the sealed directory before the destination parent is flushed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    endSealWatch();
    defer endSealWatch();
    const tree = try sealedPaths(a, "resume-before-flush");
    defer releaseSealed(a, tree);
    try writeBytes(try std.fs.path.join(a, &.{ tree.staged, "PAYLOAD" }), "x\n");
    try chmod(tree.staged, 0o755);
    sys.renameat(fsx.cwd, tree.staged, fsx.cwd, tree.dest) catch |err| return err;
    try writeSealAt(try journalBeside(a, tree.staged), tree.dest, 365, "-");
    var ctx: admin.Ctx = .{ .a = a, .env = testEnv(), .pause = .{ .env = testEnv() } };
    const item = Py{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "rel", .value = Py.s("demo/1") },
        .{ .key = "staged", .value = Py.s(tree.staged) },
        .{ .key = "retired", .value = Py.s(tree.dest) },
        .{ .key = "live_software", .value = Py.s(try std.fs.path.join(a, &.{ tree.root, "software", "demo", "1" })) },
    }) };
    var r = freshRun(a, &ctx, .{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "generation_root", .value = Py.s(tree.gen) },
        .{ .key = "run_id", .value = Py.s("r1") },
    }) });
    const journal = try journalBeside(a, tree.staged);
    const dir_ino = (try fsx.statAt(fsx.cwd, tree.dest, false)).ino;
    installSealWatch();
    test_fsync_close_fail = std.fs.path.dirname(tree.dest).?;
    const failed = prepareSwapSource(&r, item, "r1");
    try std.testing.expectError(error.Refused, failed);
    try expectFlush(r.why, test_fsync_close_fail);
    if (!isKind(journal, "file")) {
        std.debug.print("resume dropped the journal early {s}: {s}\n", .{ journal, r.why });
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqual(@as(u32, 0o555), (try fsx.statAt(fsx.cwd, tree.dest, false)).perm());
    if (!sawSync(dir_ino)) {
        std.debug.print("directory inode {d} was not flushed before the destination parent, syncs {d}: {s}\n", .{ dir_ino, acl_sync_len, r.why });
        return error.TestUnexpectedResult;
    }
}

test "a resume drops the journal only after the destination parent is flushed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    endSealWatch();
    defer endSealWatch();
    const tree = try sealedPaths(a, "resume-drop");
    defer releaseSealed(a, tree);
    try writeBytes(try std.fs.path.join(a, &.{ tree.staged, "PAYLOAD" }), "x\n");
    sys.renameat(fsx.cwd, tree.staged, fsx.cwd, tree.dest) catch |err| return err;
    try writeSealAt(try journalBeside(a, tree.staged), tree.dest, 365, "-");
    var ctx: admin.Ctx = .{ .a = a, .env = testEnv(), .pause = .{ .env = testEnv() } };
    const item = Py{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "rel", .value = Py.s("demo/1") },
        .{ .key = "staged", .value = Py.s(tree.staged) },
        .{ .key = "retired", .value = Py.s(tree.dest) },
        .{ .key = "live_software", .value = Py.s(try std.fs.path.join(a, &.{ tree.root, "software", "demo", "1" })) },
    }) };
    var r = freshRun(a, &ctx, .{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "generation_root", .value = Py.s(tree.gen) },
        .{ .key = "run_id", .value = Py.s("r1") },
    }) });
    const journal = try journalBeside(a, tree.staged);
    test_fsync_close_fail = std.fs.path.dirname(tree.dest).?;
    const failed = prepareSwapSource(&r, item, "r1");
    try std.testing.expectError(error.Refused, failed);
    try expectFlush(r.why, test_fsync_close_fail);
    if (!isKind(journal, "file")) {
        std.debug.print("resume dropped the journal early {s}: {s}\n", .{ journal, r.why });
        return error.TestUnexpectedResult;
    }
}

test "a sealed rename does not follow a final symlink" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    endSealWatch();
    defer endSealWatch();
    const root = try a.print("/tmp/esr-nofollow-rename-{d}", .{linux.getpid()});
    const gen = try std.fs.path.join(a, &.{ root, "gen" });
    const staged = try std.fs.path.join(a, &.{ gen, "software", "demo", "1" });
    const victim = try std.fs.path.join(a, &.{ gen, "software", "demo", "victim" });
    const dest = try std.fs.path.join(a, &.{ root, "dest", "moved" });
    defer {
        chmod(victim, 0o755) catch {};
        fsx.deleteTree(a, fsx.cwd, root) catch {};
        endSealWatch();
    }
    try atomic.makedirs(victim);
    try atomic.makedirs(std.fs.path.dirname(dest).?);
    try chmod(victim, 0o555);
    try linkTo("victim", staged);
    var ctx: admin.Ctx = .{ .a = a, .env = testEnv(), .pause = .{ .env = testEnv() } };
    var r = freshRun(a, &ctx, .{ .dict = &.{} });
    const held = try pinStageParent(gen, staged);
    defer sys.close(held.fd);
    const journal = try journalBeside(a, staged);
    undo_flush_fail_at = 1;
    undo_flush_count = 0;
    const failed = moveSealed(&r, held, staged, dest);
    try std.testing.expectError(error.Refused, failed);
    try std.testing.expectEqual(@as(u32, 0o555), (try fsx.statAt(fsx.cwd, victim, false)).perm());
    if (isKind(journal, "file")) {
        std.debug.print("symlink rename wrote a journal {s}: {s}\n", .{ journal, r.why });
        return error.TestUnexpectedResult;
    }
}

test "a sealed completion stamp keeps the directory mode" {
    try std.testing.expect(linux.geteuid() != 0);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try a.print("/tmp/esr-stamp-mode-{d}", .{linux.getpid()});
    const gen = try std.fs.path.join(a, &.{ root, "gen" });
    const staged = try std.fs.path.join(a, &.{ gen, "software", "demo", "1" });
    const modules = try std.fs.path.join(a, &.{ gen, "modules" });
    const live_root = try std.fs.path.join(a, &.{ root, "software" });
    const live = try std.fs.path.join(a, &.{ live_root, "demo", "1" });
    const state_root = try std.fs.path.join(a, &.{ root, "state" });
    const spec_modules = try std.fs.path.join(a, &.{ root, "modules" });
    defer {
        chmod(staged, 0o755) catch {};
        fsx.deleteTree(a, fsx.cwd, root) catch {};
    }
    try atomic.makedirs(staged);
    try atomic.makedirs(try std.fs.path.join(a, &.{ modules, "demo" }));
    try atomic.makedirs(live);
    try atomic.makedirs(state_root);
    try atomic.makedirs(spec_modules);
    try atomic.makedirs(try std.fs.path.join(a, &.{ state_root, "runs", "r1", "prepared", "demo" }));
    try writeBytes(try std.fs.path.join(a, &.{ staged, "PAYLOAD" }), "x\n");
    const lua = try a.print("local root = \"{s}\"\n", .{staged});
    try writeBytes(try std.fs.path.join(a, &.{ modules, "demo", "1.lua" }), lua);
    try chmod(staged, 0o555);
    var ctx: admin.Ctx = .{ .a = a, .env = testEnv(), .pause = .{ .env = testEnv() } };
    var r = freshRun(a, &ctx, .{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "generation_root", .value = Py.s(gen) },
        .{ .key = "module_rels", .value = .{ .list = try a.dupe(Py, &.{Py.s("demo/1")}) } },
        .{ .key = "run_id", .value = Py.s("r1") },
    }) });
    r.spec.software = live_root;
    r.spec.modules = spec_modules;
    r.spec.state_root = state_root;
    plan(&r) catch |err| {
        std.debug.print("plan {s}: {s}\n", .{ @errorName(err), r.why });
        return err;
    };
    try std.testing.expectEqual(@as(u32, 0o555), (try fsx.statAt(fsx.cwd, staged, false)).perm());
    try std.testing.expect(isKind(try std.fs.path.join(a, &.{ staged, ".eb-staged-rebuild-complete" }), "file"));
}

test "a sealed completion stamp flushes the directory only after its mode returns" {
    try std.testing.expect(linux.geteuid() != 0);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // The first flush of the sealed directory succeeds. A flush before the
    // mode returns consumes that allowance, and the flush after the restore
    // is then refused.
    var fused = try faultmount.mountSkipping(a, "stamp-order", "/gen/software/demo/1", 1);
    defer fused.stop();
    const root = fused.mnt;
    const gen = try std.fs.path.join(a, &.{ root, "gen" });
    const staged = try std.fs.path.join(a, &.{ gen, "software", "demo", "1" });
    const modules = try std.fs.path.join(a, &.{ gen, "modules" });
    const live_root = try std.fs.path.join(a, &.{ root, "software" });
    const live = try std.fs.path.join(a, &.{ live_root, "demo", "1" });
    const state_root = try std.fs.path.join(a, &.{ root, "state" });
    const spec_modules = try std.fs.path.join(a, &.{ root, "modules" });
    defer chmod(staged, 0o755) catch {};
    try atomic.makedirs(staged);
    try atomic.makedirs(try std.fs.path.join(a, &.{ modules, "demo" }));
    try atomic.makedirs(live);
    try atomic.makedirs(state_root);
    try atomic.makedirs(spec_modules);
    try atomic.makedirs(try std.fs.path.join(a, &.{ state_root, "runs", "r1", "prepared", "demo" }));
    try writeBytes(try std.fs.path.join(a, &.{ staged, "PAYLOAD" }), "x\n");
    const lua = try a.print("local root = \"{s}\"\n", .{staged});
    try writeBytes(try std.fs.path.join(a, &.{ modules, "demo", "1.lua" }), lua);
    try chmod(staged, 0o555);
    var ctx: admin.Ctx = .{ .a = a, .env = testEnv(), .pause = .{ .env = testEnv() } };
    var r = freshRun(a, &ctx, .{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "generation_root", .value = Py.s(gen) },
        .{ .key = "module_rels", .value = .{ .list = try a.dupe(Py, &.{Py.s("demo/1")}) } },
        .{ .key = "run_id", .value = Py.s("r1") },
    }) });
    r.spec.software = live_root;
    r.spec.modules = spec_modules;
    r.spec.state_root = state_root;
    plan(&r) catch |err| {
        std.debug.print("plan {s}: {s}\n", .{ @errorName(err), r.why });
        return err;
    };
    try std.testing.expectEqual(@as(u32, 0o555), (try fsx.statAt(fsx.cwd, staged, false)).perm());
    try std.testing.expect(isKind(try std.fs.path.join(a, &.{ staged, ".eb-staged-rebuild-complete" }), "file"));
}

const ParentFlush = struct {
    var real: *const fn (sys.fd_t) usize = undefined;
    var dest_dev: u64 = 0;
    var dest_ino: u64 = 0;
    var source_dev: u64 = 0;
    var source_ino: u64 = 0;
    var bad: bool = false;

    fn arm(dest: fsx.Stat, source: fsx.Stat) void {
        dest_dev = dest.dev;
        dest_ino = dest.ino;
        source_dev = source.dev;
        source_ino = source.ino;
        bad = false;
        real = atomic.ops.fsync;
        atomic.ops.fsync = on;
    }

    fn on(fd: sys.fd_t) usize {
        if (fsx.fstat(fd)) |st| {
            const watched = st.isDir() and ((st.dev == dest_dev and st.ino == dest_ino) or (st.dev == source_dev and st.ino == source_ino));
            if (watched) {
                var buf: [80]u8 = undefined;
                const n = atomic.ops.fgetxattr(fd, atomic.acl_attributes[1], &buf);
                const restored = linux.errno(n) == .SUCCESS and std.mem.eql(u8, buf[0..n], "site-nfs4-acl");
                if (!restored) bad = true;
            }
        } else |_| {}
        return real(fd);
    }
};

fn installNfs4(store: []const u8) void {
    const Env = struct {
        store: []const u8,
        pub fn get(self: @This(), name: []const u8) ?[]const u8 {
            if (std.mem.eql(u8, name, "EB_STAGED_REBUILD_ACL_MODEL")) return "nfs4-generic";
            if (std.mem.eql(u8, name, "EB_STAGED_REBUILD_ACL_STORE")) return self.store;
            return null;
        }
    };
    @import("aclmodel.zig").installFromEnv(Env{ .store = store });
}

fn plantParentJournal(dir: []const u8, journal_path: []const u8) !void {
    const fd = try sys.openat(fsx.cwd, dir, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
    defer sys.close(fd);
    try std.testing.expect(linux.errno(atomic.ops.fsetxattr(fd, atomic.acl_attributes[1], "site-nfs4-acl")) == .SUCCESS);
    try std.testing.expect(linux.errno(atomic.ops.fchmod(fd, 0o755)) == .SUCCESS);
    var buf: [80]u8 = undefined;
    const n = atomic.ops.fgetxattr(fd, atomic.acl_attributes[1], &buf);
    try std.testing.expect(linux.errno(n) == .SUCCESS);
    try std.testing.expect(!std.mem.eql(u8, buf[0..n], "site-nfs4-acl"));
    try writeSealAt(journal_path, dir, 493, seal_acl_nfs4);
}

fn parentAcl(dir: []const u8, buf: *[80]u8) ![]const u8 {
    const fd = try sys.openat(fsx.cwd, dir, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
    defer sys.close(fd);
    const n = atomic.ops.fgetxattr(fd, atomic.acl_attributes[1], buf);
    try std.testing.expect(linux.errno(n) == .SUCCESS);
    return buf[0..n];
}

const ParentCase = enum { rename, retry_gone, retry_open, retry_sealed, rename_flush_fail };

/// `retry_gone` is the retry with the child journal already removed.
/// `retry_open` keeps that journal and leaves the directory owner-writable.
/// `retry_sealed` keeps it and clears the owner write bit, so the resume
/// flushes the source parent before it rewrites the directory.
fn parentJournals(a: Allocator, label: []const u8, case: ParentCase) !void {
    var pb: [96]u8 = undefined;
    const root = try std.fmt.bufPrint(&pb, "/tmp/esr-parents-{s}-{d}", .{ label, linux.getpid() });
    const staged = try std.fs.path.join(a, &.{ root, "generations/r1/software/demo/1" });
    const live = try std.fs.path.join(a, &.{ root, "software/demo/1" });
    const retired = try std.fs.path.join(a, &.{ root, "software/.1.retired" });
    const source = std.fs.path.dirname(staged).?;
    const dest = std.fs.path.dirname(retired).?;
    const source_seal = try std.fs.path.join(a, &.{ std.fs.path.dirname(source).?, ".demo.ebsr-seal" });
    const dest_seal = try std.fs.path.join(a, &.{ root, ".software.ebsr-seal" });
    var store_buf: [96]u8 = undefined;
    const store = try std.fmt.bufPrint(&store_buf, "/tmp/esr-parents-{s}-store-{d}", .{ label, linux.getpid() });
    defer {
        chmod(dest, 0o755) catch {};
        chmod(source, 0o755) catch {};
        chmod(retired, 0o755) catch {};
        chmod(staged, 0o755) catch {};
        fsx.deleteTree(a, fsx.cwd, root) catch {};
        sys.unlinkat(fsx.cwd, store, 0) catch {};
        sys.unlinkat(fsx.cwd, source_seal, 0) catch {};
        sys.unlinkat(fsx.cwd, dest_seal, 0) catch {};
        test_fsync_close_fail = "";
    }
    if (case == .rename or case == .rename_flush_fail) {
        try atomic.makedirs(staged);
        try atomic.makedirs(dest);
        try writeBytes(try std.fs.path.join(a, &.{ staged, ".eb-staged-rebuild-complete" }), "{\"run_id\":\"r1\"}\n");
        try chmod(staged, 0o555);
    } else {
        try atomic.makedirs(source);
        try atomic.makedirs(retired);
        try writeBytes(try std.fs.path.join(a, &.{ retired, ".eb-staged-rebuild-complete" }), "{\"run_id\":\"r1\"}\n");
        // The directory has already moved. The journal stays beside the staged
        // name and records the inode that now lives at `retired`.
        if (case != .retry_gone) try writeSealAt(try journalBeside(a, staged), retired, 365, "-");
        if (case == .retry_sealed) try chmod(retired, 0o555);
    }
    const previous = atomic.ops.*;
    defer atomic.ops.* = previous;
    installNfs4(store);
    try plantParentJournal(source, source_seal);
    try plantParentJournal(dest, dest_seal);
    ParentFlush.arm(try fsx.statAt(fsx.cwd, dest, false), try fsx.statAt(fsx.cwd, source, false));
    var ctx: admin.Ctx = .{ .a = a, .env = testEnv(), .pause = .{ .env = testEnv() } };
    var r = freshRun(a, &ctx, .{ .dict = &.{} });
    r.set("generation_root", Py.s(try std.fs.path.join(a, &.{ root, "generations/r1" })));
    if (case == .rename_flush_fail) test_fsync_close_fail = dest;
    const prepared = prepareSwapSource(&r, try swapItem(a, "demo/1", staged, retired, live), "r1");
    if (case == .rename_flush_fail) {
        test_fsync_close_fail = "";
        try std.testing.expectError(error.Refused, prepared);
        if (!isKind(dest_seal, "file")) {
            std.debug.print("parent journal dropped before the destination flush {s}: {s}\n", .{ dest_seal, r.why });
            return error.TestUnexpectedResult;
        }
        return;
    }
    prepared catch |err| {
        std.debug.print("parent journals {s}: {s}\n", .{ @errorName(err), r.why });
        return err;
    };
    var dest_buf: [80]u8 = undefined;
    var source_buf: [80]u8 = undefined;
    const dest_acl = try parentAcl(dest, &dest_buf);
    const source_acl = try parentAcl(source, &source_buf);
    if (!std.mem.eql(u8, dest_acl, "site-nfs4-acl") or !std.mem.eql(u8, source_acl, "site-nfs4-acl") or ParentFlush.bad or !isKind(source_seal, "missing") or !isKind(dest_seal, "missing")) {
        std.debug.print("dest {s} source {s} seals {s} {s} bad {}\n", .{ dest_acl, source_acl, kind(source_seal), kind(dest_seal), ParentFlush.bad });
        return error.TestUnexpectedResult;
    }
}

fn swapItem(a: Allocator, rel: []const u8, staged: []const u8, retired: []const u8, live: []const u8) !Py {
    return .{ .dict = try a.dupe(Py.Entry, &.{
        .{ .key = "rel", .value = Py.s(rel) },
        .{ .key = "staged", .value = Py.s(staged) },
        .{ .key = "retired", .value = Py.s(retired) },
        .{ .key = "live_software", .value = Py.s(live) },
    }) };
}

test "a rename restores journals held by the destination and source parents" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try parentJournals(arena_state.allocator(), "rename", .rename);
}

test "a retry restores parent journals when the child journal is already gone" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try parentJournals(arena_state.allocator(), "gone", .retry_gone);
}

test "a retry restores parent journals while the child journal remains" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try parentJournals(arena_state.allocator(), "open", .retry_open);
}

test "a sealed resume restores parent journals before the source parent is flushed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try parentJournals(arena_state.allocator(), "seal", .retry_sealed);
}

test "a failed flush of a restored parent keeps that parent's journal" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try parentJournals(arena_state.allocator(), "flush", .rename_flush_fail);
}

const OwnCase = enum { drop, rearm, flush, undo };

const OwnFlush = struct {
    var real: *const fn (sys.fd_t) usize = undefined;
    var dev: u64 = 0;
    var ino: u64 = 0;
    var journal: []const u8 = "";
    var bad_list: bool = false;
    var bad_drop: bool = false;
    var saw: bool = false;

    fn arm(st: fsx.Stat, journal_path: []const u8) void {
        dev = st.dev;
        ino = st.ino;
        journal = journal_path;
        bad_list = false;
        bad_drop = false;
        saw = false;
        real = atomic.ops.fsync;
        atomic.ops.fsync = on;
    }

    fn on(fd: sys.fd_t) usize {
        if (fsx.fstat(fd)) |st| {
            if (st.isDir() and st.dev == dev and st.ino == ino) {
                saw = true;
                var buf: [80]u8 = undefined;
                const n = atomic.ops.fgetxattr(fd, atomic.acl_attributes[1], &buf);
                const restored = linux.errno(n) == .SUCCESS and std.mem.eql(u8, buf[0..n], "site-nfs4-acl");
                if (!restored) bad_list = true;
                if (!isKind(journal, "file")) bad_drop = true;
            }
        } else |_| {}
        return real(fd);
    }
};

fn ownJournalCase(a: Allocator, label: []const u8, case: OwnCase) !void {
    var rb: [96]u8 = undefined;
    const root = try std.fmt.bufPrint(&rb, "/tmp/esr-own-{s}-{d}", .{ label, linux.getpid() });
    var sb: [96]u8 = undefined;
    const store = try std.fmt.bufPrint(&sb, "/tmp/esr-own-{s}-store-{d}", .{ label, linux.getpid() });
    const parent = try std.fs.path.join(a, &.{ root, if (case == .undo) "dest" else "parent" });
    const child = switch (case) {
        .undo => try std.fs.path.join(a, &.{ root, "gen/software/demo/1" }),
        else => try std.fs.path.join(a, &.{ parent, "child" }),
    };
    const dest = try std.fs.path.join(a, &.{ root, "dest/moved" });
    const seal = try journalBeside(a, parent);
    defer {
        test_mismatch = false;
        chmod(parent, 0o755) catch {};
        chmod(child, 0o755) catch {};
        chmod(dest, 0o755) catch {};
        fsx.deleteTree(a, fsx.cwd, root) catch {};
        sys.unlinkat(fsx.cwd, store, 0) catch {};
        sys.unlinkat(fsx.cwd, seal, 0) catch {};
    }
    try atomic.makedirs(child);
    if (case == .undo) try atomic.makedirs(std.fs.path.dirname(dest).?);
    if (case != .drop) try chmod(child, 0o555);
    if (case != .undo) try writeSealAt(try journalBeside(a, child), child, 365, "-");
    const previous = atomic.ops.*;
    defer atomic.ops.* = previous;
    installNfs4(store);
    try plantParentJournal(parent, seal);
    OwnFlush.arm(try fsx.statAt(fsx.cwd, parent, false), seal);
    switch (case) {
        .drop => {
            var why: []const u8 = "";
            dirseal.finishPath(a, child, &why) catch |err| {
                std.debug.print("finishPath {s}: {s}\n", .{ @errorName(err), why });
                return err;
            };
        },
        .rearm => {
            const pfd = try sys.openat(fsx.cwd, parent, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
            defer sys.close(pfd);
            const fd = try sys.openat(fsx.cwd, child, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
            defer sys.close(fd);
            var why: []const u8 = "";
            var ticket = dirseal.arm(a, fd, pfd, std.fs.path.basename(child), child, &why) catch |err| {
                std.debug.print("arm {s}: {s}\n", .{ @errorName(err), why });
                return err;
            };
            defer if (ticket) |*t| t.deinit();
            try std.testing.expect(ticket != null);
            try std.testing.expect((try fsx.fstat(fd)).perm() & 0o200 != 0);
        },
        .flush => {
            const fd = try sys.openat(fsx.cwd, child, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
            defer sys.close(fd);
            var why: []const u8 = "";
            dirseal.flushRestored(a, fd, child, &why) catch |err| {
                std.debug.print("flushRestored {s}: {s}\n", .{ @errorName(err), why });
                return err;
            };
        },
        .undo => {
            var ctx: admin.Ctx = .{ .a = a, .env = testEnv(), .pause = .{ .env = testEnv() } };
            var r = freshRun(a, &ctx, .{ .dict = &.{} });
            const gen = try std.fs.path.join(a, &.{ root, "gen" });
            const held = try pinStageParent(gen, child);
            defer sys.close(held.fd);
            test_mismatch = true;
            const opened = moveSealed(&r, held, child, dest);
            if (opened) |fd| {
                sys.close(fd);
                std.debug.print("undo did not refuse: {s}\n", .{r.why});
                return error.TestUnexpectedResult;
            } else |err| if (err != error.Refused) {
                std.debug.print("undo {s}: {s}\n", .{ @errorName(err), r.why });
                return err;
            }
            try std.testing.expect(isKind(dest, "missing"));
            try std.testing.expectEqual(@as(u32, 0o555), (try fsx.statAt(fsx.cwd, child, false)).perm());
        },
    }
    if (!OwnFlush.saw or OwnFlush.bad_list or OwnFlush.bad_drop or !isKind(seal, "file")) {
        std.debug.print("own journal {s} saw {} list {} drop {} seal {s}\n", .{ label, OwnFlush.saw, OwnFlush.bad_list, OwnFlush.bad_drop, kind(seal) });
        return error.TestUnexpectedResult;
    }
}

test "dropping a child journal flushes the parent after its own list is back" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try ownJournalCase(arena_state.allocator(), "drop", .drop);
}

test "re-arming a seal flushes the parent after its own list is back" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try ownJournalCase(arena_state.allocator(), "rearm", .rearm);
}

test "flushing a restored seal flushes the parent after its own list is back" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try ownJournalCase(arena_state.allocator(), "flush", .flush);
}

test "an undone sealed rename flushes a parent after its own list is back" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try ownJournalCase(arena_state.allocator(), "undo", .undo);
}

const EarlySeal = struct {
    var real: *const fn (sys.fd_t) usize = undefined;
    var dev: u64 = 0;
    var ino: u64 = 0;
    var child_journal: []const u8 = "";
    var saw: bool = false;
    var list_back: bool = false;
    var writable_at_flush: bool = false;
    var sealed_while_journal: bool = false;

    fn arm(st: fsx.Stat, journal: []const u8) void {
        dev = st.dev;
        ino = st.ino;
        child_journal = journal;
        saw = false;
        list_back = false;
        writable_at_flush = false;
        sealed_while_journal = false;
        real = atomic.ops.fsync;
        atomic.ops.fsync = on;
    }

    fn on(fd: sys.fd_t) usize {
        if (fsx.fstat(fd)) |st| {
            if (st.isDir() and st.dev == dev and st.ino == ino) {
                saw = true;
                const writable = st.perm() & 0o200 != 0;
                if (writable) writable_at_flush = true;
                var buf: [80]u8 = undefined;
                const n = atomic.ops.fgetxattr(fd, atomic.acl_attributes[1], &buf);
                if (linux.errno(n) == .SUCCESS and std.mem.eql(u8, buf[0..n], "site-nfs4-acl")) list_back = true;
                if (!writable and isKind(child_journal, "file")) sealed_while_journal = true;
            }
        } else |_| {}
        return real(fd);
    }
};

fn directoryMode(path: []const u8) !u32 {
    return (try fsx.statAt(fsx.cwd, path, false)).perm();
}

/// Parent live mode is 0755. Its journal records mode 0555 and the access
/// list chmod removed. `child` is mode 0555 and, when `rearm` is set, already
/// has a seal journal, so `arm` takes the re-arm path.
fn plant0555Parent(a: Allocator, parent: []const u8, child: []const u8, rearm: bool) ![]const u8 {
    const seal = try journalBeside(a, parent);
    try plantParentJournal(parent, seal);
    try writeSealAt(seal, parent, 365, seal_acl_nfs4);
    try chmod(child, 0o555);
    if (rearm) try writeSealAt(try journalBeside(a, child), child, 365, "-");
    return seal;
}

test "a re-armed sealed rename keeps the parent writable when its journal records mode 0555" {
    try std.testing.expect(linux.geteuid() != 0);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    endSealWatch();
    defer endSealWatch();
    var rb: [96]u8 = undefined;
    const root = try std.fmt.bufPrint(&rb, "/tmp/esr-m555-mv-{d}", .{linux.getpid()});
    var sb: [96]u8 = undefined;
    const store = try std.fmt.bufPrint(&sb, "/tmp/esr-m555-mv-store-{d}", .{linux.getpid()});
    const gen = try std.fs.path.join(a, &.{ root, "gen" });
    const parent = try std.fs.path.join(a, &.{ gen, "software", "demo" });
    const child = try std.fs.path.join(a, &.{ parent, "1" });
    const dest = try std.fs.path.join(a, &.{ root, "dest", "moved" });
    const child_journal = try journalBeside(a, child);
    defer {
        chmod(parent, 0o755) catch {};
        chmod(child, 0o755) catch {};
        chmod(dest, 0o755) catch {};
        fsx.deleteTree(a, fsx.cwd, root) catch {};
        sys.unlinkat(fsx.cwd, store, 0) catch {};
    }
    try atomic.makedirs(child);
    try atomic.makedirs(std.fs.path.dirname(dest).?);
    const previous = atomic.ops.*;
    defer atomic.ops.* = previous;
    installNfs4(store);
    const seal = try plant0555Parent(a, parent, child, true);
    defer sys.unlinkat(fsx.cwd, seal, 0) catch {};
    EarlySeal.arm(try fsx.statAt(fsx.cwd, parent, false), child_journal);
    var ctx: admin.Ctx = .{ .a = a, .env = testEnv(), .pause = .{ .env = testEnv() } };
    var r = freshRun(a, &ctx, .{ .dict = &.{} });
    const held = try pinStageParent(gen, child);
    defer sys.close(held.fd);
    const opened = moveSealed(&r, held, child, dest);
    const parent_mode = directoryMode(parent) catch 0;
    std.debug.print("moveSealed rearm mode0555 err={s} why={s} parent={o} dest={s} pseal={s} cseal={s} flush={} writable={} list={} early={}\n", .{
        if (opened) |_| "ok" else |_| "err",
        r.why,
        parent_mode,
        kind(dest),
        kind(seal),
        kind(child_journal),
        EarlySeal.saw,
        EarlySeal.writable_at_flush,
        EarlySeal.list_back,
        EarlySeal.sealed_while_journal,
    });
    const fd = opened catch |err| return err;
    sys.close(fd);
    try std.testing.expect(parent_mode & 0o200 != 0);
    try std.testing.expect(isKind(seal, "file"));
    try std.testing.expect(isKind(dest, "dir"));
    try std.testing.expectEqual(@as(u32, 0o555), try directoryMode(dest));
    try std.testing.expect(isKind(child_journal, "file"));
    try std.testing.expect(EarlySeal.saw);
    try std.testing.expect(EarlySeal.writable_at_flush);
    try std.testing.expect(EarlySeal.list_back);
    try std.testing.expect(!EarlySeal.sealed_while_journal);
    // The directory is already at the destination and the child journal is
    // still in the source parent. The resumed run has to unlink that journal
    // without losing the write bit the parent journal still accounts for.
    // The moved directory is back at mode 0555. The stamp is written, then
    // that mode returns, so the resumed run still sees a sealed directory.
    try chmod(dest, 0o755);
    try writeBytes(try std.fs.path.join(a, &.{ dest, ".eb-staged-rebuild-complete" }), "{\"run_id\":\"r1\"}\n");
    try chmod(dest, 0o555);
    r.set("generation_root", Py.s(gen));
    const live = try std.fs.path.join(a, &.{ root, "software", "demo", "1" });
    prepareSwapSource(&r, try swapItem(a, "demo/1", child, dest, live), "r1") catch |err| {
        std.debug.print("resume after rearm {s}: {s} parent={o} cseal={s} pseal={s}\n", .{ @errorName(err), r.why, directoryMode(parent) catch 0, kind(child_journal), kind(seal) });
        return err;
    };
    std.debug.print("resume after rearm ok parent={o} cseal={s} pseal={s} early={}\n", .{ directoryMode(parent) catch 0, kind(child_journal), kind(seal), EarlySeal.sealed_while_journal });
    try std.testing.expect(isKind(child_journal, "missing"));
    try std.testing.expect(!EarlySeal.sealed_while_journal);
}

test "a sealed parent returns to its mode after its access list is written back" {
    try std.testing.expect(linux.geteuid() != 0);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    endSealWatch();
    defer endSealWatch();
    var rb: [96]u8 = undefined;
    const root = try std.fmt.bufPrint(&rb, "/tmp/esr-m555-nw-{d}", .{linux.getpid()});
    var sb: [96]u8 = undefined;
    const store = try std.fmt.bufPrint(&sb, "/tmp/esr-m555-nw-store-{d}", .{linux.getpid()});
    const gen = try std.fs.path.join(a, &.{ root, "gen" });
    const parent = try std.fs.path.join(a, &.{ gen, "software", "demo" });
    const child = try std.fs.path.join(a, &.{ parent, "1" });
    const dest = try std.fs.path.join(a, &.{ root, "dest", "moved" });
    const child_journal = try journalBeside(a, child);
    defer {
        chmod(parent, 0o755) catch {};
        chmod(child, 0o755) catch {};
        chmod(dest, 0o755) catch {};
        fsx.deleteTree(a, fsx.cwd, root) catch {};
        sys.unlinkat(fsx.cwd, store, 0) catch {};
    }
    try atomic.makedirs(child);
    try atomic.makedirs(std.fs.path.dirname(dest).?);
    const previous = atomic.ops.*;
    defer atomic.ops.* = previous;
    installNfs4(store);
    const seal = try plant0555Parent(a, parent, child, true);
    defer sys.unlinkat(fsx.cwd, seal, 0) catch {};
    // The live parent has no owner write. The temporary write bit used to
    // store the list has to be gone again before the parent is flushed.
    try chmod(parent, 0o555);
    EarlySeal.arm(try fsx.statAt(fsx.cwd, parent, false), child_journal);
    var ctx: admin.Ctx = .{ .a = a, .env = testEnv(), .pause = .{ .env = testEnv() } };
    var r = freshRun(a, &ctx, .{ .dict = &.{} });
    const held = try pinStageParent(gen, child);
    defer sys.close(held.fd);
    const opened = moveSealed(&r, held, child, dest);
    std.debug.print("sealed parent mode restore err={s} why={s} parent={o} dest={s} flush={} writable={} list={}\n", .{
        if (opened) |_| "ok" else |_| "err",
        r.why,
        directoryMode(parent) catch 0,
        kind(dest),
        EarlySeal.saw,
        EarlySeal.writable_at_flush,
        EarlySeal.list_back,
    });
    try std.testing.expectError(error.Refused, opened);
    try std.testing.expect(EarlySeal.saw);
    try std.testing.expect(!EarlySeal.writable_at_flush);
    try std.testing.expect(EarlySeal.list_back);
    try std.testing.expect((try directoryMode(parent)) & 0o200 == 0);
    try std.testing.expect(isKind(dest, "missing"));
    try std.testing.expect(isKind(child, "dir"));
}

test "a resumed sealed rename unlinks the journal when the parent journal records mode 0555" {
    try std.testing.expect(linux.geteuid() != 0);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    endSealWatch();
    defer endSealWatch();
    var rb: [96]u8 = undefined;
    const root = try std.fmt.bufPrint(&rb, "/tmp/esr-m555-rs-{d}", .{linux.getpid()});
    var sb: [96]u8 = undefined;
    const store = try std.fmt.bufPrint(&sb, "/tmp/esr-m555-rs-store-{d}", .{linux.getpid()});
    const staged = try std.fs.path.join(a, &.{ root, "generations/r1/software/demo/1" });
    const live = try std.fs.path.join(a, &.{ root, "software/demo/1" });
    const retired = try std.fs.path.join(a, &.{ root, "software/.1.retired" });
    const source = std.fs.path.dirname(staged).?;
    const source_seal = try journalBeside(a, source);
    const child_journal = try journalBeside(a, staged);
    defer {
        chmod(source, 0o755) catch {};
        chmod(retired, 0o755) catch {};
        fsx.deleteTree(a, fsx.cwd, root) catch {};
        sys.unlinkat(fsx.cwd, store, 0) catch {};
        sys.unlinkat(fsx.cwd, source_seal, 0) catch {};
    }
    try atomic.makedirs(source);
    try atomic.makedirs(retired);
    try writeBytes(try std.fs.path.join(a, &.{ retired, ".eb-staged-rebuild-complete" }), "{\"run_id\":\"r1\"}\n");
    try writeSealAt(child_journal, retired, 365, "-");
    try chmod(retired, 0o555);
    const previous = atomic.ops.*;
    defer atomic.ops.* = previous;
    installNfs4(store);
    try plantParentJournal(source, source_seal);
    try writeSealAt(source_seal, source, 365, seal_acl_nfs4);
    EarlySeal.arm(try fsx.statAt(fsx.cwd, source, false), child_journal);
    var ctx: admin.Ctx = .{ .a = a, .env = testEnv(), .pause = .{ .env = testEnv() } };
    var r = freshRun(a, &ctx, .{ .dict = &.{} });
    r.set("generation_root", Py.s(try std.fs.path.join(a, &.{ root, "generations/r1" })));
    prepareSwapSource(&r, try swapItem(a, "demo/1", staged, retired, live), "r1") catch |err| {
        std.debug.print("resume mode0555 {s}: {s} parent={o} cseal={s} pseal={s} flush={} writable={} list={} early={}\n", .{
            @errorName(err),
            r.why,
            directoryMode(source) catch 0,
            kind(child_journal),
            kind(source_seal),
            EarlySeal.saw,
            EarlySeal.writable_at_flush,
            EarlySeal.list_back,
            EarlySeal.sealed_while_journal,
        });
        return err;
    };
    std.debug.print("resume mode0555 ok parent={o} cseal={s} pseal={s} flush={} writable={} list={} early={}\n", .{
        directoryMode(source) catch 0,
        kind(child_journal),
        kind(source_seal),
        EarlySeal.saw,
        EarlySeal.writable_at_flush,
        EarlySeal.list_back,
        EarlySeal.sealed_while_journal,
    });
    try std.testing.expect(isKind(child_journal, "missing"));
    try std.testing.expect(!EarlySeal.sealed_while_journal);
}

test "a new child seal keeps the parent writable when the parent journal records mode 0555" {
    try std.testing.expect(linux.geteuid() != 0);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    endSealWatch();
    defer endSealWatch();
    var rb: [96]u8 = undefined;
    const root = try std.fmt.bufPrint(&rb, "/tmp/esr-m555-new-{d}", .{linux.getpid()});
    var sb: [96]u8 = undefined;
    const store = try std.fmt.bufPrint(&sb, "/tmp/esr-m555-new-store-{d}", .{linux.getpid()});
    const gen = try std.fs.path.join(a, &.{ root, "gen" });
    const parent = try std.fs.path.join(a, &.{ gen, "software", "demo" });
    const child = try std.fs.path.join(a, &.{ parent, "1" });
    const dest = try std.fs.path.join(a, &.{ root, "dest", "moved" });
    const child_journal = try journalBeside(a, child);
    defer {
        chmod(parent, 0o755) catch {};
        chmod(child, 0o755) catch {};
        chmod(dest, 0o755) catch {};
        fsx.deleteTree(a, fsx.cwd, root) catch {};
        sys.unlinkat(fsx.cwd, store, 0) catch {};
    }
    try atomic.makedirs(child);
    try atomic.makedirs(std.fs.path.dirname(dest).?);
    const previous = atomic.ops.*;
    defer atomic.ops.* = previous;
    installNfs4(store);
    const seal = try plant0555Parent(a, parent, child, false);
    defer sys.unlinkat(fsx.cwd, seal, 0) catch {};
    EarlySeal.arm(try fsx.statAt(fsx.cwd, parent, false), child_journal);
    var ctx: admin.Ctx = .{ .a = a, .env = testEnv(), .pause = .{ .env = testEnv() } };
    var r = freshRun(a, &ctx, .{ .dict = &.{} });
    const held = try pinStageParent(gen, child);
    defer sys.close(held.fd);
    const opened = moveSealed(&r, held, child, dest);
    std.debug.print("moveSealed first-seal mode0555 err={s} why={s} parent={o} dest={s} pseal={s} cseal={s} flush={} writable={} list={} early={}\n", .{
        if (opened) |_| "ok" else |_| "err",
        r.why,
        directoryMode(parent) catch 0,
        kind(dest),
        kind(seal),
        kind(child_journal),
        EarlySeal.saw,
        EarlySeal.writable_at_flush,
        EarlySeal.list_back,
        EarlySeal.sealed_while_journal,
    });
    const fd = opened catch |err| return err;
    sys.close(fd);
    try std.testing.expect((try directoryMode(parent)) & 0o200 != 0);
    try std.testing.expect(isKind(seal, "file"));
    try std.testing.expect(!EarlySeal.sealed_while_journal);
}

test "an undone sealed rename writes the source parent list back before that parent is flushed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var rb: [96]u8 = undefined;
    const root = try std.fmt.bufPrint(&rb, "/tmp/esr-undo-src-{d}", .{linux.getpid()});
    var sb: [112]u8 = undefined;
    const store = try std.fmt.bufPrint(&sb, "/tmp/esr-undo-src-store-{d}", .{linux.getpid()});
    const child = try std.fs.path.join(a, &.{ root, "gen/software/demo/1" });
    const source = std.fs.path.dirname(child).?;
    const dest = try std.fs.path.join(a, &.{ root, "dest/moved" });
    const seal = try journalBeside(a, source);
    defer {
        test_mismatch = false;
        chmod(source, 0o755) catch {};
        chmod(child, 0o755) catch {};
        chmod(dest, 0o755) catch {};
        fsx.deleteTree(a, fsx.cwd, root) catch {};
        sys.unlinkat(fsx.cwd, store, 0) catch {};
        sys.unlinkat(fsx.cwd, seal, 0) catch {};
    }
    try atomic.makedirs(child);
    try atomic.makedirs(std.fs.path.dirname(dest).?);
    const previous = atomic.ops.*;
    defer atomic.ops.* = previous;
    installNfs4(store);
    try plantParentJournal(source, seal);
    OwnFlush.arm(try fsx.statAt(fsx.cwd, source, false), seal);
    var ctx: admin.Ctx = .{ .a = a, .env = testEnv(), .pause = .{ .env = testEnv() } };
    var r = freshRun(a, &ctx, .{ .dict = &.{} });
    const gen = try std.fs.path.join(a, &.{ root, "gen" });
    const held = try pinStageParent(gen, child);
    defer sys.close(held.fd);
    test_mismatch = true;
    const opened = moveSealed(&r, held, child, dest);
    if (opened) |fd| {
        sys.close(fd);
        std.debug.print("undo did not refuse: {s}\n", .{r.why});
        return error.TestUnexpectedResult;
    } else |err| if (err != error.Refused) {
        std.debug.print("undo {s}: {s}\n", .{ @errorName(err), r.why });
        return err;
    }
    try std.testing.expect(isKind(dest, "missing"));
    var acl_buf: [80]u8 = undefined;
    const acl = parentAcl(source, &acl_buf) catch "unreadable";
    if (!OwnFlush.saw or OwnFlush.bad_list or OwnFlush.bad_drop or !isKind(seal, "file") or !std.mem.eql(u8, acl, "site-nfs4-acl")) {
        std.debug.print("source parent saw {} list {} drop {} seal {s} acl {s}\n", .{ OwnFlush.saw, OwnFlush.bad_list, OwnFlush.bad_drop, kind(seal), acl });
        return error.TestUnexpectedResult;
    }
}

const UndoWatch = enum { both, source, dest };

// `both` watches the source parent and the destination parent.
// `source` watches the source parent. `dest` is the case already locked above.
fn undoneParentJournals(a: Allocator, label: []const u8, which: UndoWatch) !void {
    const tree = try sealedPaths(a, label);
    const source = std.fs.path.dirname(tree.staged).?;
    const dest = std.fs.path.dirname(tree.dest).?;
    const source_seal = try journalBeside(a, source);
    const dest_seal = try journalBeside(a, dest);
    var store_buf: [96]u8 = undefined;
    const store = try std.fmt.bufPrint(&store_buf, "/tmp/esr-{s}-store-{d}", .{ label, linux.getpid() });
    defer {
        test_mismatch = false;
        undo_flush_count = 0;
        chmod(source, 0o755) catch {};
        chmod(dest, 0o755) catch {};
        chmod(tree.staged, 0o755) catch {};
        releaseSealed(a, tree);
        sys.unlinkat(fsx.cwd, store, 0) catch {};
        sys.unlinkat(fsx.cwd, source_seal, 0) catch {};
        sys.unlinkat(fsx.cwd, dest_seal, 0) catch {};
    }
    try writeSealAt(try journalBeside(a, tree.staged), tree.staged, 365, "-");
    const previous = atomic.ops.*;
    defer atomic.ops.* = previous;
    installNfs4(store);
    if (which != .dest) try plantParentJournal(source, source_seal);
    if (which != .source) try plantParentJournal(dest, dest_seal);
    const dest_stat = try fsx.statAt(fsx.cwd, dest, false);
    const source_stat = try fsx.statAt(fsx.cwd, source, false);
    ParentFlush.arm(if (which == .source) source_stat else dest_stat, if (which == .dest) dest_stat else source_stat);
    var ctx: admin.Ctx = .{ .a = a, .env = testEnv(), .pause = .{ .env = testEnv() } };
    var r = freshRun(a, &ctx, .{ .dict = &.{} });
    const held = try pinStageParent(tree.gen, tree.staged);
    defer sys.close(held.fd);
    test_mismatch = true;
    undo_flush_count = 0;
    const failed = moveSealed(&r, held, tree.staged, tree.dest);
    try std.testing.expectError(error.Refused, failed);
    try std.testing.expectEqual(@as(usize, 3), undo_flush_count);
    if (ParentFlush.bad) {
        std.debug.print("undo flushed a parent before its journal was written back: {s}\n", .{r.why});
        return error.TestUnexpectedResult;
    }
    if (which != .dest) try std.testing.expect(isKind(source_seal, "file"));
    if (which != .source) try std.testing.expect(isKind(dest_seal, "file"));
    try std.testing.expect(isKind(tree.dest, "missing"));
}

test "an undone sealed rename flushes a parent only after that parent's journal is written back" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try undoneParentJournals(arena_state.allocator(), "undo-both-parents", .both);
}

// The child journal is unlinked before the parent write-back. A failed
// write-back has to be repaired from the parent journal on the next finish.
test "a second finish restores a parent list after a failed write-back" {
    try std.testing.expect(linux.geteuid() != 0);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var rb: [96]u8 = undefined;
    const root = try std.fmt.bufPrint(&rb, "/tmp/esr-wb-{d}", .{linux.getpid()});
    var sb: [96]u8 = undefined;
    const store = try std.fmt.bufPrint(&sb, "/tmp/esr-wb-store-{d}", .{linux.getpid()});
    const parent = try std.fs.path.join(a, &.{ root, "parent" });
    const child = try std.fs.path.join(a, &.{ parent, "child" });
    const child_seal = try journalBeside(a, child);
    const parent_seal = try journalBeside(a, parent);
    defer {
        chmod(parent, 0o755) catch {};
        chmod(child, 0o755) catch {};
        chmod(parent_seal, 0o644) catch {};
        fsx.deleteTree(a, fsx.cwd, root) catch {};
        sys.unlinkat(fsx.cwd, store, 0) catch {};
        sys.unlinkat(fsx.cwd, parent_seal, 0) catch {};
    }
    try atomic.makedirs(child);
    try writeSealAt(child_seal, child, 365, "-");
    const previous = atomic.ops.*;
    defer atomic.ops.* = previous;
    installNfs4(store);
    try plantParentJournal(parent, parent_seal);
    try chmod(parent_seal, 0o000);
    var why: []const u8 = "";
    if (dirseal.finishPath(a, child, &why)) |_| {
        std.debug.print("unreadable parent journal did not fail the drop\n", .{});
        return error.TestUnexpectedResult;
    } else |err| if (err != error.Refused) {
        std.debug.print("write-back {s}: {s}\n", .{ @errorName(err), why });
        return err;
    }
    try std.testing.expect(isKind(child_seal, "missing"));
    try std.testing.expect(isKind(parent_seal, "file"));
    var buf: [80]u8 = undefined;
    const mid = try parentAcl(parent, &buf);
    try std.testing.expect(!std.mem.eql(u8, mid, "site-nfs4-acl"));
    try chmod(parent_seal, 0o644);
    why = "";
    dirseal.finishPath(a, child, &why) catch |err| {
        std.debug.print("retry {s}: {s}\n", .{ @errorName(err), why });
        return err;
    };
    try std.testing.expectEqualStrings("site-nfs4-acl", try parentAcl(parent, &buf));
    try std.testing.expect(isKind(parent_seal, "file"));
}

/// Fail `fsetxattr` on one directory and count flushes of that directory
/// and, when asked, of a second one. A flush whose access list is not the
/// planted `site-nfs4-acl` is `bad`.
const WriteBackWatch = struct {
    var saved_set: *const fn (sys.fd_t, [:0]const u8, []const u8) usize = undefined;
    var saved_sync: *const fn (sys.fd_t) usize = undefined;
    var saved_get: *const fn (sys.fd_t, [:0]const u8, []u8) usize = undefined;
    var fail_ino: u64 = 0;
    var other_ino: u64 = 0;
    var fail_syncs: usize = 0;
    var other_syncs: usize = 0;
    var bad: bool = false;

    fn install(fail_st: fsx.Stat, other_st: fsx.Stat, track_other: bool) void {
        if (comptime !atomic.replaceable) return;
        fail_ino = fail_st.ino;
        other_ino = if (track_other) other_st.ino else 0;
        fail_syncs = 0;
        other_syncs = 0;
        bad = false;
        saved_set = atomic.ops.fsetxattr;
        saved_sync = atomic.ops.fsync;
        saved_get = atomic.ops.fgetxattr;
        atomic.ops.fsetxattr = onSet;
        atomic.ops.fsync = onSync;
    }

    fn onSet(fd: sys.fd_t, name: [:0]const u8, value: []const u8) usize {
        if (fsx.fstat(fd)) |st| {
            if (st.ino == fail_ino) return sealErrno(.IO);
        } else |_| {}
        return saved_set(fd, name, value);
    }

    fn onSync(fd: sys.fd_t) usize {
        if (fsx.fstat(fd)) |st| {
            const slot: ?*usize = if (st.ino == fail_ino)
                &fail_syncs
            else if (other_ino != 0 and st.ino == other_ino)
                &other_syncs
            else
                null;
            if (slot) |count| {
                count.* += 1;
                var buf: [80]u8 = undefined;
                const n = saved_get(fd, atomic.acl_attributes[1], &buf);
                const restored = linux.errno(n) == .SUCCESS and std.mem.eql(u8, buf[0..n], "site-nfs4-acl");
                if (!restored) bad = true;
            }
        } else |_| {}
        return saved_sync(fd);
    }
};

fn expectAcl(dir: []const u8, want: []const u8) !void {
    var buf: [80]u8 = undefined;
    const got = try parentAcl(dir, &buf);
    if (!std.mem.eql(u8, got, want)) {
        std.debug.print("acl {s} got {s} want {s}\n", .{ dir, got, want });
        return error.TestUnexpectedResult;
    }
}

const UndoSetup = struct {
    a: Allocator,
    tree: SealedPaths,
    source: []const u8,
    dest_dir: []const u8,
    child_journal: []const u8,
    source_seal: []const u8,
    dest_seal: []const u8,
    store: []const u8,
    previous: atomic.Ops,

    fn cleanup(self: UndoSetup) void {
        atomic.ops.* = self.previous;
        test_mismatch = false;
        undo_flush_fail_at = 0;
        undo_flush_count = 0;
        chmod(self.tree.staged, 0o755) catch {};
        chmod(self.source, 0o755) catch {};
        chmod(self.dest_dir, 0o755) catch {};
        fsx.deleteTree(self.a, fsx.cwd, self.tree.root) catch {};
        sys.unlinkat(fsx.cwd, self.store, 0) catch {};
    }
};

/// The staged directory stays owner-writable and already has a journal, so
/// `arm` returns that journal without writing the parent journals back or
/// dropping them. Both parent journals are still present when undo runs.
fn setupUndo(a: Allocator, label: []const u8) !UndoSetup {
    const tree = try sealedPaths(a, label);
    const source = std.fs.path.dirname(tree.staged).?;
    const dest_dir = std.fs.path.dirname(tree.dest).?;
    const child_journal = try journalBeside(a, tree.staged);
    const source_seal = try journalBeside(a, source);
    const dest_seal = try journalBeside(a, dest_dir);
    const store = try std.fmt.allocPrint(a, "/tmp/esr-wb-{s}-{d}", .{ label, linux.getpid() });
    try writeSealAt(child_journal, tree.staged, 365, "-");
    const previous = atomic.ops.*;
    installNfs4(store);
    errdefer atomic.ops.* = previous;
    try plantParentJournal(source, source_seal);
    try plantParentJournal(dest_dir, dest_seal);
    return .{
        .a = a,
        .tree = tree,
        .source = source,
        .dest_dir = dest_dir,
        .child_journal = child_journal,
        .source_seal = source_seal,
        .dest_seal = dest_seal,
        .store = store,
        .previous = previous,
    };
}

const ParentChild = struct {
    a: Allocator,
    root: []const u8,
    parent: []const u8,
    child: []const u8,
    parent_journal: []const u8,
    child_journal: []const u8,
    store: []const u8,
    previous: atomic.Ops,

    fn cleanup(self: ParentChild) void {
        atomic.ops.* = self.previous;
        chmod(self.parent, 0o755) catch {};
        chmod(self.child, 0o755) catch {};
        fsx.deleteTree(self.a, fsx.cwd, self.root) catch {};
        sys.unlinkat(fsx.cwd, self.store, 0) catch {};
    }
};

fn setupParentChild(a: Allocator, label: []const u8, seal_child: bool) !ParentChild {
    const root = try std.fmt.allocPrint(a, "/tmp/esr-pc-{s}-{d}", .{ label, linux.getpid() });
    const parent = try std.fs.path.join(a, &.{ root, "parent" });
    const child = try std.fs.path.join(a, &.{ parent, "child" });
    const parent_journal = try journalBeside(a, parent);
    const child_journal = try journalBeside(a, child);
    const store = try std.fmt.allocPrint(a, "/tmp/esr-pc-{s}-store-{d}", .{ label, linux.getpid() });
    try atomic.makedirs(child);
    if (seal_child) try chmod(child, 0o555);
    try writeSealAt(child_journal, child, 365, "-");
    const previous = atomic.ops.*;
    installNfs4(store);
    errdefer atomic.ops.* = previous;
    try plantParentJournal(parent, parent_journal);
    return .{
        .a = a,
        .root = root,
        .parent = parent,
        .child = child,
        .parent_journal = parent_journal,
        .child_journal = child_journal,
        .store = store,
        .previous = previous,
    };
}

fn watchParent(dir: []const u8) !void {
    WriteBackWatch.install(try fsx.statAt(fsx.cwd, dir, false), try fsx.statAt(fsx.cwd, dir, false), false);
}

test "a failed undo parent flush after the write-back keeps the journals" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    endSealWatch();
    defer endSealWatch();
    const hold = try setupUndo(a, "undo-flush-keeps");
    defer hold.cleanup();
    ParentFlush.arm(try fsx.statAt(fsx.cwd, hold.dest_dir, false), try fsx.statAt(fsx.cwd, hold.source, false));
    var ctx: admin.Ctx = .{ .a = a, .env = testEnv(), .pause = .{ .env = testEnv() } };
    var r = freshRun(a, &ctx, .{ .dict = &.{} });
    const held = try pinStageParent(hold.tree.gen, hold.tree.staged);
    defer sys.close(held.fd);
    test_mismatch = true;
    undo_flush_fail_at = 2;
    undo_flush_count = 0;
    const failed = moveSealed(&r, held, hold.tree.staged, hold.tree.dest);
    try std.testing.expectError(error.NeedsIntervention, failed);
    try std.testing.expectEqual(@as(usize, 3), undo_flush_count);
    try expectFlush(r.why, hold.tree.staged);
    if (ParentFlush.bad) {
        std.debug.print("undo flush saw the replaced parent list: {s}\n", .{r.why});
        return error.TestUnexpectedResult;
    }
    // The source flush is the one that failed. Both write-backs already
    // put the planted list back, and neither parent journal is dropped.
    try expectAcl(hold.source, "site-nfs4-acl");
    try expectAcl(hold.dest_dir, "site-nfs4-acl");
    try expectKind(hold.child_journal, "file");
    try expectKind(hold.source_seal, "file");
    try expectKind(hold.dest_seal, "file");
    try expectKind(hold.tree.dest, "missing");
}

test "a failed parent write-back keeps the parent journal after the child journal is gone" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // This kit unlinks the child journal, writes the parent journal back,
    // then flushes. The child directory is restored and flushed first, so a
    // failed parent write-back has already removed the child journal. The
    // parent journal stays, and the parent is not flushed.
    const hold = try setupParentChild(a, "writeback-fail", false);
    defer hold.cleanup();
    try watchParent(hold.parent);
    var why: []const u8 = "";
    try std.testing.expectError(error.Refused, dirseal.finishPath(a, hold.child, &why));
    if (WriteBackWatch.fail_syncs != 0 or WriteBackWatch.bad) {
        std.debug.print("parent flushed on a failed write-back syncs {d} bad {} why {s}\n", .{ WriteBackWatch.fail_syncs, WriteBackWatch.bad, why });
        return error.TestUnexpectedResult;
    }
    try expectKind(hold.child_journal, "missing");
    try expectKind(hold.parent_journal, "file");
    var buf: [80]u8 = undefined;
    const acl = try parentAcl(hold.parent, &buf);
    if (std.mem.eql(u8, acl, "site-nfs4-acl")) {
        std.debug.print("failed write-back still left the planted list\n", .{});
        return error.TestUnexpectedResult;
    }
}

test "a failed undo source write-back returns before the destination flush" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    endSealWatch();
    defer endSealWatch();
    const hold = try setupUndo(a, "undo-src-wb");
    defer hold.cleanup();
    WriteBackWatch.install(try fsx.statAt(fsx.cwd, hold.source, false), try fsx.statAt(fsx.cwd, hold.dest_dir, false), true);
    var ctx: admin.Ctx = .{ .a = a, .env = testEnv(), .pause = .{ .env = testEnv() } };
    var r = freshRun(a, &ctx, .{ .dict = &.{} });
    const held = try pinStageParent(hold.tree.gen, hold.tree.staged);
    defer sys.close(held.fd);
    test_mismatch = true;
    const failed = moveSealed(&r, held, hold.tree.staged, hold.tree.dest);
    try std.testing.expectError(error.Refused, failed);
    if (WriteBackWatch.fail_syncs != 0 or WriteBackWatch.other_syncs != 0 or WriteBackWatch.bad) {
        std.debug.print("source write-back src {d} dest {d} bad {} why {s}\n", .{ WriteBackWatch.fail_syncs, WriteBackWatch.other_syncs, WriteBackWatch.bad, r.why });
        return error.TestUnexpectedResult;
    }
    try expectKind(hold.child_journal, "file");
    try expectKind(hold.source_seal, "file");
    try expectKind(hold.dest_seal, "file");
    try expectKind(hold.tree.dest, "missing");
}

test "a failed undo destination write-back skips that flush and keeps the journals" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    endSealWatch();
    defer endSealWatch();
    const hold = try setupUndo(a, "undo-dst-wb");
    defer hold.cleanup();
    WriteBackWatch.install(try fsx.statAt(fsx.cwd, hold.dest_dir, false), try fsx.statAt(fsx.cwd, hold.source, false), true);
    var ctx: admin.Ctx = .{ .a = a, .env = testEnv(), .pause = .{ .env = testEnv() } };
    var r = freshRun(a, &ctx, .{ .dict = &.{} });
    const held = try pinStageParent(hold.tree.gen, hold.tree.staged);
    defer sys.close(held.fd);
    test_mismatch = true;
    const failed = moveSealed(&r, held, hold.tree.staged, hold.tree.dest);
    try std.testing.expectError(error.Refused, failed);
    if (WriteBackWatch.fail_syncs != 0 or WriteBackWatch.bad or WriteBackWatch.other_syncs == 0) {
        std.debug.print("dest write-back dest {d} source {d} bad {} why {s}\n", .{ WriteBackWatch.fail_syncs, WriteBackWatch.other_syncs, WriteBackWatch.bad, r.why });
        return error.TestUnexpectedResult;
    }
    try expectAcl(hold.source, "site-nfs4-acl");
    try expectKind(hold.child_journal, "file");
    try expectKind(hold.source_seal, "file");
    try expectKind(hold.dest_seal, "file");
    try expectKind(hold.tree.dest, "missing");
}

test "a failed re-arm write-back skips the parent flush and keeps both journals" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const hold = try setupParentChild(a, "rearm-wb", true);
    defer hold.cleanup();
    try watchParent(hold.parent);
    const parent_fd = try sys.openat(fsx.cwd, hold.parent, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
    defer sys.close(parent_fd);
    const child_fd = try sys.openat(fsx.cwd, hold.child, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
    defer sys.close(child_fd);
    var why: []const u8 = "";
    try std.testing.expectError(error.Refused, dirseal.arm(a, child_fd, parent_fd, "child", hold.child, &why));
    if (WriteBackWatch.fail_syncs != 0 or WriteBackWatch.bad) {
        std.debug.print("re-arm flushed syncs {d} bad {} why {s}\n", .{ WriteBackWatch.fail_syncs, WriteBackWatch.bad, why });
        return error.TestUnexpectedResult;
    }
    try std.testing.expect((try fsx.fstat(child_fd)).perm() & 0o200 == 0);
    try expectKind(hold.child_journal, "file");
    try expectKind(hold.parent_journal, "file");
}

test "a failed flushRestored write-back skips the parent flush and keeps both journals" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const hold = try setupParentChild(a, "flushrest-wb", true);
    defer hold.cleanup();
    try watchParent(hold.parent);
    const child_fd = try sys.openat(fsx.cwd, hold.child, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
    defer sys.close(child_fd);
    var why: []const u8 = "";
    try std.testing.expectError(error.Refused, dirseal.flushRestored(a, child_fd, hold.child, &why));
    if (WriteBackWatch.fail_syncs != 0 or WriteBackWatch.bad) {
        std.debug.print("flushRestored flushed syncs {d} bad {} why {s}\n", .{ WriteBackWatch.fail_syncs, WriteBackWatch.bad, why });
        return error.TestUnexpectedResult;
    }
    try std.testing.expect((try fsx.fstat(child_fd)).perm() & 0o200 == 0);
    try expectKind(hold.child_journal, "file");
    try expectKind(hold.parent_journal, "file");
}

test "a failed list write on a sealed parent puts that parent's mode back" {
    try std.testing.expect(linux.geteuid() != 0);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const hold = try setupParentChild(a, "mode-back", true);
    defer hold.cleanup();
    try chmod(hold.parent, 0o555);
    try watchParent(hold.parent);
    const parent_fd = try sys.openat(fsx.cwd, hold.parent, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
    defer sys.close(parent_fd);
    const child_fd = try sys.openat(fsx.cwd, hold.child, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
    defer sys.close(child_fd);
    var why: []const u8 = "";
    try std.testing.expectError(error.Refused, dirseal.arm(a, child_fd, parent_fd, "child", hold.child, &why));
    try std.testing.expectEqual(@as(usize, 0), WriteBackWatch.fail_syncs);
    try std.testing.expect((try fsx.fstat(parent_fd)).perm() & 0o200 == 0);
    try std.testing.expect((try fsx.fstat(child_fd)).perm() & 0o200 == 0);
    try expectKind(hold.parent_journal, "file");
    try expectKind(hold.child_journal, "file");
}

test "a non-writable parent is owner-writable while its access list is stored" {
    try std.testing.expect(linux.geteuid() != 0);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const hold = try setupParentChild(a, "list-while-writable", false);
    defer hold.cleanup();
    endSealWatch();
    defer endSealWatch();
    try writeSealAt(hold.parent_journal, hold.parent, 365, seal_acl_nfs4);
    try chmod(hold.parent, 0o555);
    acl_watch = (try fsx.statAt(fsx.cwd, hold.parent, false)).ino;
    acl_saw_writable = false;
    installSealWatch();
    const fd = try sys.openat(fsx.cwd, hold.parent, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
    defer sys.close(fd);
    var why: []const u8 = "";
    try std.testing.expect(try dirseal.restoreOwnJournal(a, fd, hold.parent, &why));
    if (!acl_saw_writable) {
        std.debug.print("list write never saw owner write on {s} why {s}\n", .{ hold.parent, why });
        return error.TestUnexpectedResult;
    }
    try std.testing.expect((try fsx.fstat(fd)).perm() & 0o200 == 0);
    try expectAcl(hold.parent, "site-nfs4-acl");
}

test "a missing child journal does not flush a parent whose list write-back failed" {
    try std.testing.expect(linux.geteuid() != 0);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const hold = try setupParentChild(a, "missing-child", false);
    defer hold.cleanup();
    try sys.unlinkat(fsx.cwd, hold.child_journal, 0);
    try watchParent(hold.parent);
    var why: []const u8 = "";
    try std.testing.expectError(error.Refused, dirseal.finishPath(a, hold.child, &why));
    try std.testing.expectEqual(@as(usize, 0), WriteBackWatch.fail_syncs);
    try expectKind(hold.parent_journal, "file");
}

test "restoreParentJournal refuses a parent path that escapes the prefix" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var ctx: admin.Ctx = .{ .a = a, .env = testEnv(), .pause = .{ .env = testEnv() } };
    var r = freshRun(a, &ctx, .{ .dict = &.{} });
    const fd = try sys.openat(fsx.cwd, "/tmp", .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
    defer sys.close(fd);
    try std.testing.expectError(error.Refused, restoreParentJournal(&r, fd, "/"));
    if (std.mem.indexOf(u8, r.why, "parent escapes the prefix") == null) {
        std.debug.print("escape why {s}\n", .{r.why});
        return error.TestUnexpectedResult;
    }
}

// Crash points of a list-only parent write-back. The resumed call is the
// same finish or rename a later process runs. `installSealWatch` records
// the first flush of the parent; `crashSync` records the access list and
// the mode at every flush of that parent.
var crash_ino: u64 = 0;
var crash_child: []const u8 = "";
var crash_want_writable: ?bool = null;
var crash_saw: bool = false;
var crash_mode: u32 = 0;
var crash_syncs: usize = 0;
var crash_list_bad: bool = false;
var crash_mode_bad: bool = false;
var crash_sealed: bool = false;

fn crashSync(fd: sys.fd_t) usize {
    if (fsx.fstat(fd)) |st| {
        if (st.isDir() and st.ino == crash_ino) {
            crash_saw = true;
            crash_syncs += 1;
            crash_mode = st.perm();
            var buf: [80]u8 = undefined;
            const n = atomic.ops.fgetxattr(fd, atomic.acl_attributes[1], &buf);
            const listed = linux.errno(n) == .SUCCESS and std.mem.eql(u8, buf[0..n], "site-nfs4-acl");
            if (!listed) crash_list_bad = true;
            if (crash_want_writable) |want| {
                if (((st.perm() & 0o200) != 0) != want) crash_mode_bad = true;
            }
            if ((st.perm() & 0o200) == 0 and crash_child.len != 0 and isKind(crash_child, "file")) crash_sealed = true;
        }
    } else |_| {}
    return aclSync(fd);
}

fn armCrash(parent: []const u8, child_journal: []const u8, want_writable: ?bool) !void {
    const st = try fsx.statAt(fsx.cwd, parent, false);
    crash_ino = st.ino;
    crash_child = child_journal;
    crash_want_writable = want_writable;
    crash_saw = false;
    crash_mode = 0;
    crash_syncs = 0;
    crash_list_bad = false;
    crash_mode_bad = false;
    crash_sealed = false;
    acl_sample_ino = st.ino;
    acl_sample_path = parent;
    acl_sample_writable = null;
    acl_sync_len = 0;
    installSealWatch();
    atomic.ops.fsync = crashSync;
}

fn expectCrash(label: []const u8) !void {
    if (!crash_saw or crash_list_bad or crash_mode_bad or crash_sealed) {
        const sample: i32 = if (acl_sample_writable) |w| (if (w) 1 else 0) else -1;
        std.debug.print("{s} saw {} syncs {d} mode {o} list_bad {} mode_bad {} sealed {} sample {d}\n", .{
            label, crash_saw, crash_syncs, crash_mode, crash_list_bad, crash_mode_bad, crash_sealed, sample,
        });
        return error.TestUnexpectedResult;
    }
}

const CrashPaths = struct {
    root: []const u8,
    parent: []const u8,
    child: []const u8,
    parent_journal: []const u8,
    child_journal: []const u8,
    store: []const u8,
};

fn crashPaths(a: Allocator, label: []const u8) !CrashPaths {
    const root = try std.fmt.allocPrint(a, "/tmp/esr-crash-{s}-{d}", .{ label, linux.getpid() });
    const parent = try std.fs.path.join(a, &.{ root, "parent" });
    const child = try std.fs.path.join(a, &.{ parent, "child" });
    return .{
        .root = root,
        .parent = parent,
        .child = child,
        .parent_journal = try journalBeside(a, parent),
        .child_journal = try journalBeside(a, child),
        .store = try std.fmt.allocPrint(a, "/tmp/esr-crash-{s}-store-{d}", .{ label, linux.getpid() }),
    };
}

fn releaseCrash(a: Allocator, tree: CrashPaths) void {
    chmod(tree.parent, 0o755) catch {};
    chmod(tree.child, 0o755) catch {};
    fsx.deleteTree(a, fsx.cwd, tree.root) catch {};
    sys.unlinkat(fsx.cwd, tree.store, 0) catch {};
    sys.unlinkat(fsx.cwd, tree.parent_journal, 0) catch {};
    sys.unlinkat(fsx.cwd, tree.child_journal, 0) catch {};
}

fn plantRecorded0555(parent: []const u8, journal: []const u8) !void {
    try plantParentJournal(parent, journal);
    try writeSealAt(journal, parent, 365, seal_acl_nfs4);
}

fn modelList(path: []const u8) !void {
    const fd = try sys.openat(fsx.cwd, path, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
    defer sys.close(fd);
    try std.testing.expect(linux.errno(atomic.ops.fsetxattr(fd, atomic.acl_attributes[1], "site-nfs4-acl")) == .SUCCESS);
}

fn modelMode(path: []const u8, mode: u32) !void {
    const fd = try sys.openat(fsx.cwd, path, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
    defer sys.close(fd);
    try std.testing.expect(linux.errno(atomic.ops.fchmod(fd, mode)) == .SUCCESS);
}

fn expectListed(dir: []const u8) !void {
    var buf: [80]u8 = undefined;
    const got = try parentAcl(dir, &buf);
    if (!std.mem.eql(u8, got, "site-nfs4-acl")) {
        std.debug.print("list {s} got {s}\n", .{ dir, got });
        return error.TestUnexpectedResult;
    }
}

// The child journal is already gone and the parent was left owner-writable
// between the two mode changes. A later finish writes the list back, flushes
// while that live mode remains, and leaves the parent journal.
test "a resumed finish restores a parent list after a crash between its mode changes" {
    try std.testing.expect(linux.geteuid() != 0);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const previous = atomic.ops.*;
    defer atomic.ops.* = previous;
    endSealWatch();
    defer endSealWatch();
    const tree = try crashPaths(a, "between");
    defer releaseCrash(a, tree);
    try atomic.makedirs(tree.child);
    installNfs4(tree.store);
    try plantRecorded0555(tree.parent, tree.parent_journal);
    try armCrash(tree.parent, tree.child_journal, true);
    var why: []const u8 = "";
    dirseal.finishPath(a, tree.child, &why) catch |err| {
        std.debug.print("between finish {s}: {s}\n", .{ @errorName(err), why });
        return err;
    };
    try expectCrash("between");
    try std.testing.expectEqual(@as(usize, 1), crash_syncs);
    try std.testing.expectEqual(@as(u32, 0o755), crash_mode);
    try std.testing.expectEqual(@as(u32, 0o755), try directoryMode(tree.parent));
    try expectListed(tree.parent);
    try expectKind(tree.parent_journal, "file");
    try expectKind(tree.child_journal, "missing");
}

// The list write-back has already returned the live mode 0555. A later
// finish flushes at that mode, and a second finish does the same again.
test "a resumed finish flushes a sealed parent after the list write-back" {
    try std.testing.expect(linux.geteuid() != 0);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const previous = atomic.ops.*;
    defer atomic.ops.* = previous;
    endSealWatch();
    defer endSealWatch();
    const tree = try crashPaths(a, "after-list");
    defer releaseCrash(a, tree);
    try atomic.makedirs(tree.child);
    installNfs4(tree.store);
    try plantRecorded0555(tree.parent, tree.parent_journal);
    try modelList(tree.parent);
    try modelMode(tree.parent, 0o555);
    try modelList(tree.parent);
    try armCrash(tree.parent, tree.child_journal, false);
    var why: []const u8 = "";
    dirseal.finishPath(a, tree.child, &why) catch |err| {
        std.debug.print("after-list finish {s}: {s}\n", .{ @errorName(err), why });
        return err;
    };
    try expectCrash("after-list");
    try std.testing.expectEqual(@as(usize, 1), crash_syncs);
    try std.testing.expectEqual(@as(u32, 0o555), crash_mode);
    why = "";
    dirseal.finishPath(a, tree.child, &why) catch |err| {
        std.debug.print("after-list second {s}: {s}\n", .{ @errorName(err), why });
        return err;
    };
    try expectCrash("after-list-again");
    try std.testing.expectEqual(@as(usize, 2), crash_syncs);
    try std.testing.expectEqual(@as(u32, 0o555), crash_mode);
    try std.testing.expectEqual(@as(u32, 0o555), try directoryMode(tree.parent));
    try expectListed(tree.parent);
    try expectKind(tree.parent_journal, "file");
    try expectKind(tree.child_journal, "missing");
}

// The child journal is still present, so the drop has not run. The resumed
// finish removes it and flushes the parent while the live mode stays
// writable, including when the journal records mode 0555.
test "a resumed finish drops a child journal while its parent stays writable" {
    try std.testing.expect(linux.geteuid() != 0);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const previous = atomic.ops.*;
    defer atomic.ops.* = previous;
    endSealWatch();
    defer endSealWatch();
    const tree = try crashPaths(a, "before-drop");
    defer releaseCrash(a, tree);
    try atomic.makedirs(tree.child);
    try writeSealAt(tree.child_journal, tree.child, 365, "-");
    installNfs4(tree.store);
    try plantRecorded0555(tree.parent, tree.parent_journal);
    try armCrash(tree.parent, tree.child_journal, true);
    var why: []const u8 = "";
    dirseal.finishPath(a, tree.child, &why) catch |err| {
        std.debug.print("before-drop finish {s}: {s}\n", .{ @errorName(err), why });
        return err;
    };
    try expectCrash("before-drop");
    try std.testing.expectEqual(@as(usize, 1), crash_syncs);
    try std.testing.expectEqual(@as(u32, 0o755), crash_mode);
    try std.testing.expectEqual(@as(u32, 0o755), try directoryMode(tree.parent));
    try expectListed(tree.parent);
    try expectKind(tree.child_journal, "missing");
    try expectKind(tree.parent_journal, "file");
}

// Undo writes the source parent list back while that parent stays at its
// live mode. A journal that records mode 0555 does not seal the parent
// before the flush.
test "an undone rename flushes a parent at its live mode when that journal records mode 0555" {
    try std.testing.expect(linux.geteuid() != 0);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const previous = atomic.ops.*;
    defer atomic.ops.* = previous;
    endSealWatch();
    defer endSealWatch();
    defer test_mismatch = false;
    var rb: [96]u8 = undefined;
    const root = try std.fmt.bufPrint(&rb, "/tmp/esr-crash-undo-{d}", .{linux.getpid()});
    const child = try std.fs.path.join(a, &.{ root, "gen/software/demo/1" });
    const source = std.fs.path.dirname(child).?;
    const dest = try std.fs.path.join(a, &.{ root, "dest/moved" });
    const seal = try journalBeside(a, source);
    var sb: [96]u8 = undefined;
    const store = try std.fmt.bufPrint(&sb, "/tmp/esr-crash-undo-store-{d}", .{linux.getpid()});
    defer {
        chmod(source, 0o755) catch {};
        chmod(child, 0o755) catch {};
        chmod(dest, 0o755) catch {};
        fsx.deleteTree(a, fsx.cwd, root) catch {};
        sys.unlinkat(fsx.cwd, store, 0) catch {};
        sys.unlinkat(fsx.cwd, seal, 0) catch {};
    }
    try atomic.makedirs(child);
    try atomic.makedirs(std.fs.path.dirname(dest).?);
    installNfs4(store);
    try plantRecorded0555(source, seal);
    try armCrash(source, seal, true);
    var ctx: admin.Ctx = .{ .a = a, .env = testEnv(), .pause = .{ .env = testEnv() } };
    var r = freshRun(a, &ctx, .{ .dict = &.{} });
    const gen = try std.fs.path.join(a, &.{ root, "gen" });
    const held = try pinStageParent(gen, child);
    defer sys.close(held.fd);
    test_mismatch = true;
    const opened = moveSealed(&r, held, child, dest);
    if (opened) |fd| {
        sys.close(fd);
        std.debug.print("undo crash did not refuse: {s}\n", .{r.why});
        return error.TestUnexpectedResult;
    } else |err| if (err != error.Refused) {
        std.debug.print("undo crash {s}: {s}\n", .{ @errorName(err), r.why });
        return err;
    }
    try expectCrash("undo-live");
    try std.testing.expectEqual(@as(usize, 1), crash_syncs);
    try std.testing.expectEqual(@as(u32, 0o755), crash_mode);
    try std.testing.expectEqual(@as(u32, 0o755), try directoryMode(source));
    try expectListed(source);
    try expectKind(seal, "file");
    try expectKind(dest, "missing");
}

// The rename already landed and the source parent was left writable between
// its mode changes, with the child journal still in place. The resumed run
// flushes that parent while it is writable, then the seal-ending restore
// puts mode 0555 back and both journals are gone.
test "a resumed sealed rename ends at the recorded parent mode after a crash between the mode changes" {
    try std.testing.expect(linux.geteuid() != 0);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const previous = atomic.ops.*;
    defer atomic.ops.* = previous;
    endSealWatch();
    defer endSealWatch();
    var pb: [96]u8 = undefined;
    const root = try std.fmt.bufPrint(&pb, "/tmp/esr-crash-resume-{d}", .{linux.getpid()});
    const staged = try std.fs.path.join(a, &.{ root, "generations/r1/software/demo/1" });
    const live = try std.fs.path.join(a, &.{ root, "software/demo/1" });
    const retired = try std.fs.path.join(a, &.{ root, "software/.1.retired" });
    const source = std.fs.path.dirname(staged).?;
    const dest = std.fs.path.dirname(retired).?;
    const source_seal = try journalBeside(a, source);
    const dest_seal = try journalBeside(a, dest);
    const child_journal = try journalBeside(a, staged);
    var store_buf: [96]u8 = undefined;
    const store = try std.fmt.bufPrint(&store_buf, "/tmp/esr-crash-resume-store-{d}", .{linux.getpid()});
    defer {
        chmod(source, 0o755) catch {};
        chmod(dest, 0o755) catch {};
        chmod(retired, 0o755) catch {};
        fsx.deleteTree(a, fsx.cwd, root) catch {};
        sys.unlinkat(fsx.cwd, store, 0) catch {};
        sys.unlinkat(fsx.cwd, source_seal, 0) catch {};
        sys.unlinkat(fsx.cwd, dest_seal, 0) catch {};
        sys.unlinkat(fsx.cwd, child_journal, 0) catch {};
    }
    try atomic.makedirs(source);
    try atomic.makedirs(retired);
    try writeBytes(try std.fs.path.join(a, &.{ retired, ".eb-staged-rebuild-complete" }), "{\"run_id\":\"r1\"}\n");
    try writeSealAt(child_journal, retired, 365, "-");
    installNfs4(store);
    try plantRecorded0555(source, source_seal);
    try plantParentJournal(dest, dest_seal);
    try armCrash(source, child_journal, null);
    var ctx: admin.Ctx = .{ .a = a, .env = testEnv(), .pause = .{ .env = testEnv() } };
    var r = freshRun(a, &ctx, .{ .dict = &.{} });
    r.set("generation_root", Py.s(try std.fs.path.join(a, &.{ root, "generations/r1" })));
    prepareSwapSource(&r, try swapItem(a, "demo/1", staged, retired, live), "r1") catch |err| {
        std.debug.print("resume between {s}: {s}\n", .{ @errorName(err), r.why });
        return err;
    };
    try expectCrash("resume-between");
    try std.testing.expect(acl_sample_writable orelse false);
    try std.testing.expectEqual(@as(u32, 0o555), try directoryMode(source));
    try expectListed(source);
    try expectListed(dest);
    try expectKind(child_journal, "missing");
    try expectKind(source_seal, "missing");
    try expectKind(dest_seal, "missing");
}
