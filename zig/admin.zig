//! retire, rollback of a retire journal, gc and verify: the commands that
//! change a module tree or a state root without building anything.
const std = @import("std");
const oom = @import("oom.zig").oom;
const linux = std.os.linux;
const common = @import("zig_common");
const main_mod = @import("main.zig");
const modulefile = @import("modulefile.zig");
const pyfmt = @import("pyfmt.zig");
const probe = @import("probe.zig");
const generations = @import("generations.zig");
const inuse = @import("inuse.zig");
const publish = @import("publish.zig");

const sys = common.sys;
const fsx = common.fsx;
const json = common.json;
const pytext = common.pytext;
const atomic = common.atomic;
const state = common.state;
const proc = common.proc;
const rootlock = @import("rootlock.zig");
const pathwalk = @import("pathwalk.zig");
const faultmount = if (@import("builtin").is_test) @import("faultmount.zig") else struct {};
const cli = common.cli;
const Allocator = std.mem.Allocator;
const Py = json.Py;

/// The grace period in hours when neither --grace-hours nor
/// EB_STAGED_REBUILD_GRACE_HOURS gives one: the Python tool's
/// DEFAULT_GRACE_HOURS, a job of up to 120 hours and a day more.
pub const default_grace_hours: f64 = 120 + 24;
const seconds_per_hour: f64 = 3600;

fn refuse(comptime f: []const u8, args: anytype) noreturn {
    main_mod.refuse(f, args);
}

/// "eb-staged-rebuild: MESSAGE" on stdout, as the Python tool logs progress.
fn log(comptime f: []const u8, args: anytype) void {
    cli.out("eb-staged-rebuild: " ++ f ++ "\n", args);
}

const UsageCheck = struct {
    in_use: bool,
    detail: []const u8,
};

fn checkUsageLog(c: *Ctx, prefix: []const u8, usage_log: ?[]const u8, eb_keep_logs: []const u8) UsageCheck {
    const log_path = usage_log orelse return .{ .in_use = false, .detail = "" };
    const argv = [_][]const u8{ eb_keep_logs, "used", "--prefix", prefix, "--require-none", log_path };
    const exe = if (eb_keep_logs.len > 0 and eb_keep_logs[0] == '/') eb_keep_logs else (proc.which(c.a, eb_keep_logs, probe.searchPath(c.a, c.env)) catch null) orelse
        refuse("cannot run {s} used: [Errno 2] No such file or directory: '{s}'", .{ eb_keep_logs, eb_keep_logs });
    const r = proc.run(c.a, exe, &argv, c.env.envp, .{
        .stdout_limit = 16 << 20,
        .stderr_limit = 1 << 20,
        .timeout_ms = null,
        .new_session = false,
    }) catch |err| refuse("cannot run {s} used: {t}", .{ eb_keep_logs, err });
    const code: i64 = switch (r.term) {
        .exited => |v| v,
        .signaled => |v| -@as(i64, v),
    };
    if (code == 0) return .{ .in_use = false, .detail = "" };
    const detail = if (r.stdout.len > 0) pytext.pyStrip(pytext.decodeReplace(c.a, r.stdout) catch r.stdout) else pytext.pyStrip(pytext.decodeReplace(c.a, r.stderr) catch r.stderr);
    if (code == 2) return .{ .in_use = true, .detail = detail };
    const tail = if (detail.len > 500) detail[detail.len - 500 ..] else detail;
    refuse("{s} used exited {d}: {s}", .{ eb_keep_logs, code, tail });
}

/// The time in seconds since the epoch, as Python's time.time().
pub fn nowSeconds() f64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    return @as(f64, @floatFromInt(ts.sec)) + @as(f64, @floatFromInt(ts.nsec)) / 1e9;
}

// ---- paths --------------------------------------------------------------

/// Whether a run id is one non-special path component.
pub fn plainRunId(run_id: []const u8) bool {
    return run_id.len > 0 and
        !std.mem.eql(u8, run_id, ".") and
        !std.mem.eql(u8, run_id, "..") and
        std.mem.findScalar(u8, run_id, '/') == null and
        std.mem.findScalar(u8, run_id, 0) == null;
}

/// Whether a journal records the plain run id of its directory.
pub fn matchingRunId(journal: Py, run_id: []const u8) bool {
    const recorded = pyfmt.get(journal, "run_id") orelse return false;
    return recorded == .str and
        plainRunId(recorded.str) and
        std.mem.eql(u8, recorded.str, run_id);
}

/// What a rebuild journal has to record before a command reads it.
const run_fields = [_][]const u8{ "software", "modules", "generation_root", "state", "backend" };
const plan_fields = [_][]const u8{ "rel", "live_module", "prepared", "staged", "live_software", "retired" };

pub const RunJournal = struct { path: []const u8, journal: Py };

/// load_run_journal: the path and journal of run `run_id` under the
/// caller's `state_root`, checked. The path is made from `state_root` and
/// the plain name `run_id` alone; see checkRunJournal for what the journal
/// has to record.
pub fn loadRunJournal(a: Allocator, state_root: []const u8, run_id: []const u8) RunJournal {
    if (!plainRunId(run_id)) refuse("run id is not a plain name: '{s}'", .{run_id});
    const path = journalPath(a, state_root, run_id);
    const st = fsx.statAt(fsx.cwd, path, false) catch refuse("no journal at {s}", .{path});
    if (!st.isReg()) refuse("no journal at {s}", .{path});
    const journal = loadOwnJournal(a, path);
    checkRunJournal(a, state_root, run_id, journal);
    return .{ .path = path, .journal = journal };
}

/// Refuse `path`, a journal or the run directory that holds one, unless it
/// belongs to the effective user and neither group nor others may write
/// it. A journal names the programs resume and rollback run and the trees
/// they move, so one that another user could have written is not read. The
/// group bits of a mode also bound what an ACL grants a named user or
/// group, so the mode covers both.
fn requireOwn(what: []const u8, path: []const u8, st: fsx.Stat) void {
    const euid = linux.geteuid();
    if (st.uid != euid)
        refuse("{s} {s} belongs to uid {d}, not to uid {d}, which runs this command; it is not read", .{ what, path, st.uid, euid });
    if (st.perm() & 0o022 != 0)
        refuse("{s} {s} has mode {o:0>4}, which lets group or others write it; it is not read. Check it, then remove that access with chmod go-w", .{ what, path, st.perm() });
}

/// The journal at `path`, read only when the journal and its run directory
/// pass requireOwn. The directory is opened first and the journal is
/// opened inside it without following a link, so the two that are checked
/// are the two that are read.
pub fn loadOwnJournal(a: Allocator, path: []const u8) Py {
    const run_dir = dirname(path);
    const dir = pathwalk.openDir(run_dir, true) catch |err| refuse("journal cannot be read: {s}: {s}", .{ path, main_mod.osError(a, err, run_dir) });
    defer sys.close(dir);
    const dir_st = fsx.fstat(dir) catch |err| refuse("journal cannot be read: {s}: {s}", .{ path, main_mod.osError(a, err, run_dir) });
    requireOwn("run directory", run_dir, dir_st);
    const opened = fsx.openRegularNoAtime(dir, std.fs.path.basename(path), false) catch |err| refuse("journal cannot be read: {s}: {s}", .{ path, main_mod.osError(a, err, path) });
    defer sys.close(opened.fd);
    requireOwn("journal", path, opened.stat);
    return main_mod.loadJournalFd(a, opened.fd, path);
}

/// Create `state_root`/runs/`run_id` for a new run. `runs` and the run
/// directory get mode 0700 whatever the umask is: only the user who runs
/// the tool reads or writes a journal. An existing `runs` keeps its mode,
/// and loadOwnJournal judges each run directory. The state root and the
/// directories above it are made as atomic.makedirs makes them, and each
/// failure is the one atomic.makedirs of the run directory reports.
pub fn makeRunDir(a: Allocator, state_root: []const u8, run_id: []const u8) sys.Error!void {
    const runs = std.fs.path.join(a, &.{ state_root, "runs" }) catch oom();
    const run_dir = std.fs.path.join(a, &.{ runs, run_id }) catch oom();
    atomic.makedirs(state_root) catch |err| switch (err) {
        error.Exists => {},
        else => return err,
    };
    mkdirOwn(runs) catch |err| switch (err) {
        error.Exists => {},
        else => return err,
    };
    mkdirOwn(run_dir) catch |err| switch (err) {
        error.Exists => {
            const st = fsx.statAt(fsx.cwd, run_dir, false) catch return error.Exists;
            if (st.isLink() or !st.isDir()) return error.Exists;
        },
        else => return err,
    };
}

fn mkdirOwn(path: []const u8) sys.Error!void {
    var zb: [sys.path_max:0]u8 = undefined;
    const z = try sys.z(&zb, path);
    _ = try sys.call(linux.mkdirat, .{ fsx.cwd, z.ptr, @as(linux.mode_t, 0o700) });
}

/// check_run_journal: a journal read from `state_root`/runs/`run_id` has
/// to name that run and that state root. A rebuild journal also has to
/// record, as non-empty text, each of run_fields and each of plan_fields in
/// every module plan entry, so no command reads a field that is missing or
/// acts on a journal that describes another state root.
pub fn checkRunJournal(a: Allocator, state_root: []const u8, run_id: []const u8, journal: Py) void {
    if (!matchingRunId(journal, run_id)) refuse("journal run id does not match its directory", .{});
    const recorded = recordedField(journal, "state_root");
    const root = abspath(a, state_root);
    if (!std.mem.eql(u8, abspath(a, recorded), root)) refuse("journal state root {s} is not {s}", .{ recorded, root });
    if (eqlStr(pyfmt.get(journal, "kind"), "retire")) return;
    for (run_fields) |field| _ = recordedField(journal, field);
    const mods = pyfmt.get(journal, "modules_plan") orelse refuse("journal does not record modules_plan", .{});
    if (mods != .list) refuse("journal does not record modules_plan", .{});
    for (mods.list) |mod| for (plan_fields) |field| {
        const value = str(pyfmt.get(mod, field)) orelse "";
        if (value.len == 0) refuse("journal module plan does not record {s}", .{field});
    };
}

/// require_stage_modules: with LMOD_CMD set, verify loads each module from
/// the journal's stage_modules, so a journal without it is refused.
pub fn requireStageModules(env: probe.Env, journal: Py) void {
    const lmod = env.get("LMOD_CMD") orelse "";
    const stage = str(pyfmt.get(journal, "stage_modules")) orelse "";
    if (lmod.len > 0 and stage.len == 0) refuse("journal does not record stage_modules", .{});
}

fn recordedField(journal: Py, field: []const u8) []const u8 {
    const value = str(pyfmt.get(journal, field)) orelse "";
    if (value.len == 0) refuse("journal does not record {s}", .{field});
    return value;
}

/// os.path.abspath(os.path.normpath(p)): `p` made absolute against the
/// working directory, with empty and `.` segments dropped and each `..`
/// removing the segment before it, without following symbolic links. As
/// POSIX leaves a path that begins with exactly two slashes to the system,
/// `//` is kept and names another path than `/`; three or more leading
/// slashes are one.
pub fn abspath(a: Allocator, p: []const u8) []const u8 {
    return fsx.absPath(a, p) catch |err| switch (err) {
        error.OutOfMemory => oom(),
        // A removed working directory is not a path this command may use.
        // A relative fallback would keep `..` and escape a prefix check.
        else => refuse("cannot resolve {s}", .{p}),
    };
}

/// Whether `child` is `parent` or a path under it, both made absolute as
/// abspath makes them; symbolic links are not followed.
pub fn isWithin(a: Allocator, child: []const u8, parent: []const u8) bool {
    const c = abspath(a, child);
    const p = abspath(a, parent);
    if (std.mem.eql(u8, c, p)) return true;
    const prefix = a.print("{s}/", .{std.mem.trimEnd(u8, p, "/")}) catch oom();
    return std.mem.startsWith(u8, c, prefix);
}

fn dirname(p: []const u8) []const u8 {
    return std.fs.path.dirname(p) orelse "";
}

// ---- journals -------------------------------------------------------------

fn dictSet(a: Allocator, d: Py, key: []const u8, value: Py) Py {
    var out: std.ArrayList(Py.Entry) = .empty;
    var found = false;
    for (d.dict) |e| {
        if (std.mem.eql(u8, e.key, key)) {
            out.append(a, .{ .key = e.key, .value = value }) catch oom();
            found = true;
        } else out.append(a, e) catch oom();
    }
    if (!found) out.append(a, .{ .key = key, .value = value }) catch oom();
    return .{ .dict = out.items };
}

/// The text of a JSON string, or null for any other value and for none.
pub fn str(v: ?Py) ?[]const u8 {
    const x = v orelse return null;
    return if (x == .str) x.str else null;
}

/// Whether `v` is the JSON string `s`.
pub fn eqlStr(v: ?Py, s: []const u8) bool {
    const x = str(v) orelse return false;
    return std.mem.eql(u8, x, s);
}

/// Pause before a step the tests name in EB_STAGED_REBUILD_PAUSE_AT, as
/// the Python fault injector does. Only a replaceable build (the
/// -Dtest-ops artifact) installs it: an installed tool that paused where
/// its environment said would hold the state root's lock for whoever set
/// the variable.
const PauseCtx = struct { env: probe.Env };

fn reachStep(ctx: ?*anyopaque, step: []const u8) void {
    const c: *const PauseCtx = @ptrCast(@alignCast(ctx.?));
    const token = c.env.get("EB_STAGED_REBUILD_PAUSE_AT") orelse return;
    // A trailing "*" names every step that starts with what precedes it.
    const prefix = token.len > 0 and token[token.len - 1] == '*';
    if (!(std.mem.eql(u8, token, step) or (prefix and std.mem.startsWith(u8, step, token[0 .. token.len - 1])))) return;
    if (c.env.get("EB_STAGED_REBUILD_PAUSE_READY")) |ready| if (ready.len > 0) {
        if (sys.openat(fsx.cwd, ready, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .NOFOLLOW = true }, 0o644)) |fd| sys.close(fd) else |_| {}
    };
    const raw_secs = std.fmt.parseFloat(f64, c.env.get("EB_STAGED_REBUILD_PAUSE_SECONDS") orelse "30") catch 30;
    const secs = if (std.math.isFinite(raw_secs) and raw_secs >= 0 and raw_secs <= 86_400) raw_secs else 30;
    var ts: linux.timespec = .{ .sec = @intFromFloat(@floor(secs)), .nsec = @intFromFloat((secs - @floor(secs)) * 1e9) };
    _ = linux.nanosleep(&ts, null);
}

/// Fail each step the tests name in EB_STAGED_REBUILD_FAIL_AT (a
/// comma-separated list), as the Python fault injector raises OSError(EIO)
/// there. Only a replaceable build (the -Dtest-ops artifact) asks;
/// Faults.fails never calls it otherwise.
fn failStep(ctx: ?*anyopaque, step: []const u8) bool {
    const c: *const PauseCtx = @ptrCast(@alignCast(ctx.?));
    const token = c.env.get("EB_STAGED_REBUILD_FAIL_AT") orelse return false;
    var it = std.mem.splitScalar(u8, token, ',');
    while (it.next()) |name| if (std.mem.eql(u8, name, step)) return true;
    return false;
}

/// What a command hands down: the allocator, the environment, and the
/// fault hooks the tests reach by name.
pub const Ctx = struct {
    a: Allocator,
    env: probe.Env,
    pause: PauseCtx,
    now_fn: *const fn () f64 = nowSeconds,

    /// The fault hooks, in the -Dtest-ops artifact only: pause at
    /// EB_STAGED_REBUILD_PAUSE_AT and fail at EB_STAGED_REBUILD_FAIL_AT.
    pub fn faults(c: *Ctx) atomic.Faults {
        return .{ .ctx = &c.pause, .reach_fn = if (atomic.replaceable) reachStep else null, .fail_fn = if (atomic.replaceable) failStep else null };
    }
};

/// save_journal: the schema and publication fields, the directory-swap
/// check, then json.dumps(indent=2, sort_keys=True) written atomically.
pub fn saveJournal(c: *Ctx, path: []const u8, data_in: Py, step: []const u8) Py {
    var data = data_in;
    if (eqlStr(pyfmt.get(data, "kind"), "retire")) {
        data = dictSet(c.a, data, "schema", .{ .int = 2 });
    } else if (pyfmt.truthy(pyfmt.get(data, "ledger_policy"))) {
        data = dictSet(c.a, data, "schema", .{ .int = 4 });
        data = dictSet(c.a, data, "publication", Py.s("directory-swap"));
    } else {
        data = dictSet(c.a, data, "schema", .{ .int = 2 });
        const p = pyfmt.get(data, "publication");
        if (p == null or p.? == .null) data = dictSet(c.a, data, "publication", Py.s("directory-swap"));
    }
    main_mod.requireDirectorySwap(c.a, data);
    const body = json.dumps(c.a, data, 2, true) catch refuse("out of memory", .{});
    const raw = c.a.print("{s}\n", .{body}) catch refuse("out of memory", .{});
    var why: atomic.Why = .{};
    atomic.atomicWrite(c.a, path, raw, .{ .faults = c.faults(), .step = step }, &why) catch |err|
        if (err == error.Refused) refuse("{s}", .{why.msg}) else refuse("{s}", .{main_mod.osError(c.a, err, path)});
    return data;
}

fn journalPath(a: Allocator, state_root: []const u8, run_id: []const u8) []const u8 {
    return std.fs.path.join(a, &.{ state_root, "runs", run_id, "journal.json" }) catch state_root;
}

pub fn lock(c: *Ctx, state_root: []const u8, timeout_s: ?f64) state.RootLock {
    const ms: ?u32 = if (timeout_s) |t| @intFromFloat(@min(@max(t, 0) * 1000, 4.0e9)) else null;
    var detail: []const u8 = state_root;
    return rootlock.acquire(c.a, state_root, ms, &detail) catch |err| switch (err) {
        error.Busy => refuse("another eb-staged-rebuild holds the lock at {s}", .{rootlock.joinPath(c.a, state_root, ".lock")}),
        error.NotPrivate => refuse("record lock requires a private regular file: {s}", .{rootlock.joinPath(c.a, state_root, ".lock.posix")}),
        error.Gate => refuse("lock file must be a private regular file: {s}", .{rootlock.joinPath(c.a, state_root, ".lock")}),
        error.Unsafe => refuse("state root is unsafe: {s} is a symlink", .{detail}),
        else => refuse("{s}", .{main_mod.osError(c.a, err, state_root)}),
    };
}

/// Release the lock `lock` returned once the command that held it is done.
/// A refusal exits without coming here, so a failed release is the
/// command's error: exit status 2, as the Python tool reports the OSError
/// its `finally: lock.release()` lets out.
pub fn release(l: state.RootLock) void {
    if (rootlock.release(l)) |why| refuse("{s}", .{why});
}

fn sha256Hex(a: Allocator, data: []const u8) []const u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &out, .{});
    const hex = std.fmt.bytesToHex(out, .lower);
    return a.dupe(u8, &hex) catch "";
}

fn readFile(c: *Ctx, path: []const u8) []const u8 {
    const f = pathwalk.openFile(path, true) catch |err| refuse("{s}", .{main_mod.osError(c.a, err, path)});
    defer sys.close(f.fd);
    return fsx.readAll(c.a, f.fd, 64 << 20) catch |err| refuse("{s}", .{main_mod.osError(c.a, err, path)});
}

// ---- retire -------------------------------------------------------------

/// The Unix time `t` in UTC, as 2026-11-17T08:53:00Z with `with_dashes` and
/// as 20261117T085300Z without, to the second.
pub fn gmtimeStamp(a: Allocator, t: f64, comptime with_dashes: bool) []const u8 {
    const secs: u64 = @intFromFloat(@max(@floor(t), 0));
    const es = std.time.epoch.EpochSeconds{ .secs = secs };
    const day = es.getEpochDay().calculateYearDay();
    const md = day.calculateMonthDay();
    const ds = es.getDaySeconds();
    if (with_dashes) return a.print("{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{ day.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute() }) catch "";
    return a.print("{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}Z", .{ day.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute() }) catch "";
}

fn lexists(p: []const u8) bool {
    _ = fsx.statAt(fsx.cwd, p, false) catch return false;
    return true;
}

const Plan = struct { module: []const u8, data: []const u8, software_dir: []const u8 };

fn plan(c: *Ctx, state_root: []const u8, module_in: []const u8) Plan {
    if (!std.unicode.utf8ValidateSlice(module_in)) refuse("module path is not UTF-8 text", .{});
    const module = abspath(c.a, module_in);
    if (isWithin(c.a, module, state_root)) refuse("{s} is inside the state root", .{module});
    for (main_mod.listJournals(c.a, state_root)) |j| {
        if (!eqlStr(pyfmt.get(j, "kind"), "retire")) continue;
        const st = pyfmt.get(j, "state");
        if (eqlStr(pyfmt.get(j, "module_path"), module) and (eqlStr(st, "retiring") or eqlStr(st, "retired"))) {
            var rid: std.ArrayList(u8) = .empty;
            pyfmt.str(&rid, c.a, pyfmt.get(j, "run_id")) catch oom();
            refuse("{s} is already retired ({s})", .{ module, rid.items });
        }
    }
    const kind = main_mod.lstatKind(module);
    if (!std.mem.eql(u8, kind, "file")) refuse("{s} is not a regular file ({s})", .{ module, kind });
    const data = readFile(c, module);
    if (!std.unicode.utf8ValidateSlice(data)) refuse("{s} is not UTF-8 text", .{module});
    const root = modulefile.parseRoot(data) orelse refuse("{s} has no root assignment, so its software directory is unknown", .{module});
    if (root.path.len == 0) refuse("{s} has no root assignment, so its software directory is unknown", .{module});
    return .{ .module = module, .data = data, .software_dir = abspath(c.a, root.path) };
}

fn isRealDir(p: []const u8) bool {
    return std.mem.eql(u8, main_mod.lstatKind(p), "dir");
}

/// The names in directory `dir`, or none when it cannot be listed.
fn entryNames(a: Allocator, dir: []const u8) []const []const u8 {
    const fd = pathwalk.openDir(dir, true) catch return &.{};
    defer sys.close(fd);
    var dir_buf: [64 * 1024]u8 align(8) = undefined;
    var it = fsx.DirIter.initBorrowed(fd, &dir_buf);
    defer it.deinit(a);
    var names: std.ArrayList([]const u8) = .empty;
    while (it.next() catch null) |e| names.append(a, a.dupe(u8, e.name) catch oom()) catch oom();
    return names.items;
}

fn readLink(c: *Ctx, path: []const u8) []const u8 {
    var buf: [sys.path_max]u8 = undefined;
    var zb: [sys.path_max:0]u8 = undefined;
    const z = sys.z(&zb, path) catch |err| refuse("{s}", .{main_mod.osError(c.a, err, path)});
    const n = sys.call(linux.readlinkat, .{ linux.AT.FDCWD, z.ptr, &buf, buf.len }) catch |err| refuse("{s}", .{main_mod.osError(c.a, err, path)});
    return c.a.dupe(u8, buf[0..n]) catch oom();
}

/// Symbolic links that resolve to `module`, sorted: in the module file's
/// directory and, for each `all` directory above it, in the same place under
/// each sibling of that directory. EasyBuild puts a module class link at
/// `<modules>/<class>/<name>/...` beside `<modules>/all/<name>/...`.
fn linksTo(a: Allocator, module: []const u8) []const []const u8 {
    var rb: [sys.path_max]u8 = undefined;
    const real = a.dupe(u8, fsx.realpath(fsx.cwd, module, &rb) catch return &.{}) catch oom();
    const dir = dirname(module);
    var directories: std.ArrayList([]const u8) = .empty;
    directories.append(a, dir) catch oom();
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, dir, '/');
    while (it.next()) |seg| parts.append(a, seg) catch oom();
    for (parts.items, 0..) |part, index| {
        if (!std.mem.eql(u8, part, "all")) continue;
        const joined = std.mem.join(a, "/", parts.items[0..index]) catch oom();
        const top = if (joined.len > 0) joined else "/";
        for (entryNames(a, top)) |name| {
            if (std.mem.eql(u8, name, "all")) continue;
            const sibling = std.fs.path.join(a, &.{ top, name }) catch oom();
            var pieces: std.ArrayList([]const u8) = .empty;
            pieces.append(a, sibling) catch oom();
            pieces.appendSlice(a, parts.items[index + 1 ..]) catch oom();
            const candidate = std.fs.path.join(a, pieces.items) catch oom();
            if (isRealDir(sibling) and isRealDir(candidate)) directories.append(a, candidate) catch oom();
        }
    }
    var links: std.ArrayList([]const u8) = .empty;
    for (directories.items) |d| {
        for (entryNames(a, d)) |name| {
            const path = std.fs.path.join(a, &.{ d, name }) catch oom();
            if (!std.mem.eql(u8, main_mod.lstatKind(path), "symlink")) continue;
            var lb: [sys.path_max]u8 = undefined;
            const target = fsx.realpath(fsx.cwd, path, &lb) catch continue;
            if (!std.mem.eql(u8, target, real)) continue;
            for (links.items) |seen| {
                if (std.mem.eql(u8, seen, path)) break;
            } else links.append(a, path) catch oom();
        }
    }
    std.mem.sort([]const u8, links.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    return links.items;
}

fn discardEmpty(a: Allocator, top: []const u8) void {
    // os.walk(top, topdown=False) then rmdir each: children first.
    const fd = pathwalk.openDir(top, false) catch {
        rmdir(top);
        return;
    };
    var names: std.ArrayList([]const u8) = .empty;
    {
        defer sys.close(fd);
        var dir_buf: [64 * 1024]u8 align(8) = undefined;
        var it = fsx.DirIter.initBorrowed(fd, &dir_buf);
        while (it.next() catch null) |e| if ((fsx.entryType(fd, e) catch 0) == fsx.DT.DIR) names.append(a, a.dupe(u8, e.name) catch continue) catch oom();
    }
    for (names.items) |n| discardEmpty(a, std.fs.path.join(a, &.{ top, n }) catch continue);
    rmdir(top);
}

fn rmdir(p: []const u8) void {
    sys.unlinkat(fsx.cwd, p, linux.AT.REMOVEDIR) catch {};
}

fn statDev(c: *Ctx, p: []const u8) u64 {
    const st = fsx.statAtCached(fsx.cwd, p, true) catch |err| refuse("{s}", .{main_mod.osError(c.a, err, p)});
    return st.dev;
}

/// Whether two existing paths are on the same filesystem.
pub fn sameFilesystem(c: *Ctx, first: []const u8, second: []const u8) bool {
    return statDev(c, first) == statDev(c, second);
}

/// Rename `source` onto `destination` once the file's bytes are durable.
/// The open does not follow a final symlink and does not block on a fifo.
/// `renameat2(RENAME_NOREPLACE)` refuses a destination that appeared after
/// the missing check.
fn move(c: *Ctx, source: []const u8, destination: []const u8, step: []const u8) void {
    const f = c.faults();
    const fsync_step = c.a.print("{s}.fsync", .{step}) catch step;
    if (f.fails(fsync_step)) refuse("[Errno 5] injected failure at {s}", .{fsync_step});
    {
        const fd = sys.openat(fsx.cwd, source, .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, 0) catch |err| refuse("{s}", .{main_mod.osError(c.a, err, source)});
        defer sys.close(fd);
        sys.fsync(fd) catch |err| refuse("{s}", .{main_mod.osError(c.a, err, source)});
    }
    rename(c, source, destination, c.a.print("{s}.rename", .{step}) catch step);
}

fn rename(c: *Ctx, source: []const u8, destination: []const u8, step: []const u8) void {
    if (c.faults().fails(step)) refuse("[Errno 5] injected failure at {s}", .{step});
    var zs: [sys.path_max:0]u8 = undefined;
    var zd: [sys.path_max:0]u8 = undefined;
    const from_z = sys.z(&zs, source) catch refuse("{s}", .{main_mod.osError(c.a, error.NameTooLong, source)});
    const to_z = sys.z(&zd, destination) catch refuse("{s}", .{main_mod.osError(c.a, error.NameTooLong, destination)});
    const noreplace = linux.errno(linux.renameat2(fsx.cwd, from_z.ptr, fsx.cwd, to_z.ptr, .{ .NOREPLACE = true }));
    switch (noreplace) {
        .SUCCESS => {},
        .EXIST => refuse("{s} exists again; refusing to overwrite it", .{destination}),
        .XDEV => refuse("{s} and {s} are on different filesystems", .{ source, destination }),
        .NOSYS, .OPNOTSUPP => {
            if (!std.mem.eql(u8, main_mod.lstatKind(destination), "missing")) refuse("{s} exists again; refusing to overwrite it", .{destination});
            sys.renameat(fsx.cwd, source, fsx.cwd, destination) catch |err| switch (err) {
                error.CrossDevice => refuse("{s} and {s} are on different filesystems", .{ source, destination }),
                else => refuse("{s}", .{main_mod.osError(c.a, err, source)}),
            };
        },
        else => refuse("{s}", .{main_mod.errnoPath(c.a, noreplace, source)}),
    }
    atomic.fsyncDir(dirname(destination)) catch |err| refuse("{s}", .{main_mod.osError(c.a, err, dirname(destination))});
    atomic.fsyncDir(dirname(source)) catch |err| refuse("{s}", .{main_mod.osError(c.a, err, dirname(source))});
}

fn retireRunDir(a: Allocator, state_root: []const u8, run_id: []const u8) []const u8 {
    return std.fs.path.join(a, &.{ state_root, "runs", run_id }) catch state_root;
}

pub fn retireDeliver(
    c: *Ctx,
    state_root: []const u8,
    run_id: []const u8,
    config: Py,
    recs: []const Py,
    step: ?[]const u8,
) []const Py {
    const rdir = retireRunDir(c.a, state_root, run_id);
    var why: []const u8 = "";
    if (recs.len > 0) {
        publish.enqueue(c.a, rdir, recs, c.faults(), step.?, &why) catch |err| switch (err) {
            error.OutOfMemory => oom(),
            else => refuse("{s}", .{why}),
        };
    }
    return publish.deliver(c.a, c.env.envp, rdir, config, c.faults(), &why) catch |err| switch (err) {
        error.OutOfMemory => oom(),
        else => refuse("{s}", .{why}),
    };
}

fn retireRecordsOrRefuse(
    c: *Ctx,
    config: Py,
    journal: Py,
    stage: []const u8,
    unretire_corrects: ?Py,
) []const Py {
    return publish.retireRecords(c.a, config, journal, stage, nowSeconds(), unretire_corrects) catch |err| switch (err) {
        error.OutOfMemory => oom(),
        else => refuse("out of memory", .{}),
    };
}

const RetireFound = struct { run_id: []const u8, journal: Py, path: []const u8 };

fn retireResume(c: *Ctx, state_root: []const u8, module: []const u8) ?RetireFound {
    // A run directory or journal this account does not own, or one that
    // others can write, is a refusal. The retire journal of this module also
    // has to name its own run and this state root, since finishRetire acts
    // on the paths and the ledger configuration it names. A journal of
    // another kind is not judged here.
    for (main_mod.ownedJournals(c.a, state_root)) |listed| {
        const j = listed.journal;
        if (!eqlStr(pyfmt.get(j, "kind"), "retire")) continue;
        const st = pyfmt.get(j, "state");
        if (!eqlStr(st, "retiring") and !eqlStr(st, "retired")) continue;
        const recorded = abspath(c.a, str(pyfmt.get(j, "module_path")) orelse "");
        if (!std.mem.eql(u8, recorded, module)) continue;
        const rid = str(pyfmt.get(j, "run_id")) orelse continue;
        if (!plainRunId(rid)) continue;
        checkRunJournal(c.a, state_root, listed.run, j);
        return .{ .run_id = rid, .journal = j, .path = journalPath(c.a, state_root, rid) };
    }
    return null;
}

/// A retire that already has a journal only finishes that journal. A
/// `retired` run flushes a pending outbox, then refuses: the module is
/// already retired. A `retiring` run without a ledger policy is an
/// interrupted retire and refuses until rolled back; a ledgered `retiring`
/// run retries its started outbox and continues the renames when live.
fn finishRetire(c: *Ctx, state_root: []const u8, found: RetireFound) u8 {
    const a = c.a;
    var journal = found.journal;
    const policy = retirePublisher(c, journal);
    const module = str(pyfmt.get(journal, "module_path")) orelse refuse("journal has no module_path", .{});
    const destination = str(pyfmt.get(journal, "retired_path")) orelse refuse("journal has no retired_path", .{});
    if (eqlStr(pyfmt.get(journal, "state"), "retired")) {
        if (policy) |pol| {
            const recs = retireRecordsOrRefuse(c, pol, journal, "finished", null);
            const left = retireDeliver(c, state_root, found.run_id, pol, recs, "outbox.finished");
            if (left.len > 0) {
                log("{s}", .{publish.pendingMessage(a, left, "run retire again")});
                return publish.pending_exit;
            }
        }
        refuse("{s} is already retired ({s})", .{ module, found.run_id });
    }
    if (policy) |pol| {
        const started_recs = retireRecordsOrRefuse(c, pol, journal, "started", null);
        const left = retireDeliver(c, state_root, found.run_id, pol, started_recs, "outbox.started");
        if (left.len > 0 and pyfmt.truthy(pyfmt.get(pol, "required"))) {
            const m = a.print("the module file was not retired: {s}", .{publish.pendingMessage(a, left, "run retire again")}) catch oom();
            log("{s}", .{m});
            return publish.pending_exit;
        }
    } else {
        refuse("{s} is already retired ({s})", .{ module, found.run_id });
    }
    if (std.mem.eql(u8, main_mod.lstatKind(module), "file")) {
        const links_v = pyfmt.get(journal, "links_plan");
        const links = a.dupe(Py, if (links_v != null and links_v.? == .list) links_v.?.list else &.{}) catch oom();
        for (links, 1..) |*link, number| {
            const live = str(pyfmt.get(link.*, "live_path")) orelse refuse("journal link has no live_path", .{});
            const kept = str(pyfmt.get(link.*, "retired_path")) orelse refuse("journal link has no retired_path", .{});
            if (std.mem.eql(u8, main_mod.lstatKind(live), "symlink")) {
                rename(c, live, kept, a.print("retire.link:{d}", .{number}) catch oom());
                link.* = dictSet(a, link.*, "status", Py.s("retired"));
            }
        }
        journal = dictSet(a, journal, "links_plan", .{ .list = links });
        move(c, module, destination, "retire");
    } else if (!std.mem.eql(u8, main_mod.lstatKind(destination), "file")) {
        refuse("neither {s} nor {s} holds the module file of {s}", .{ module, destination, found.run_id });
    }
    const t = nowSeconds();
    journal = dictSet(a, journal, "state", Py.s("retired"));
    journal = dictSet(a, journal, "retired_at", .{ .float = t });
    journal = dictSet(a, journal, "updated_at", .{ .float = t });
    journal = dictSet(a, journal, "message", Py.s("module file retired"));
    _ = saveJournal(c, found.path, journal, "journal.retired");
    if (policy) |pol| {
        const recs = retireRecordsOrRefuse(c, pol, journal, "finished", null);
        const left = retireDeliver(c, state_root, found.run_id, pol, recs, "outbox.finished");
        if (left.len > 0) {
            log("{s}", .{publish.pendingMessage(a, left, "run retire again")});
            return publish.pending_exit;
        }
    }
    log("retired {s} -> {s}", .{ module, destination });
    return 0;
}

/// retire: move a module file aside under a retire journal, and leave its
/// software directory in place; with `dry_run`, only say what would be
/// retired. Returns the exit status.
pub fn retire(
    c: *Ctx,
    state_root_in: []const u8,
    module_file: []const u8,
    reason: ?[]const u8,
    dry_run: bool,
    lock_timeout: ?f64,
    usage_log: ?[]const u8,
    eb_keep_logs: []const u8,
    ledger_config: ?[]const u8,
    moved_to: ?[]const u8,
) u8 {
    const a = c.a;
    if (moved_to != null and ledger_config == null) {
        refuse("--moved-to needs --ledger-config", .{});
    }
    if (moved_to) |mt| {
        if (!publish.isHex64(mt)) {
            refuse("--moved-to must be a 64-character lowercase hex ledger record id", .{});
        }
    }
    const policy: ?Py = if (ledger_config) |lc| blk: {
        var why: []const u8 = "";
        break :blk publish.loadConfig(a, lc, &why) catch |err| switch (err) {
            error.OutOfMemory => oom(),
            else => refuse("{s}", .{why}),
        };
    } else null;
    const state_root = abspath(a, state_root_in);
    if (dry_run) {
        const p = plan(c, state_root, module_file);
        const used = checkUsageLog(c, p.software_dir, usage_log, eb_keep_logs);
        if (used.in_use) {
            var why = a.print("refusing to retire {s}: usage log reports paths under {s}", .{ p.module, p.software_dir }) catch "";
            if (used.detail.len > 0) {
                var it = std.mem.splitScalar(u8, used.detail, '\n');
                const first = it.next() orelse "";
                why = a.print("{s}: {s}", .{ why, first }) catch why;
            }
            refuse("{s}", .{why});
        }
        for (linksTo(a, p.module)) |link| log("would retire the link {s}", .{link});
        log("would retire {s} (software directory {s} is left in place)", .{ p.module, p.software_dir });
        return 0;
    }
    const l = lock(c, state_root, lock_timeout);
    defer release(l);
    if (retireResume(c, state_root, abspath(a, module_file))) |found| return finishRetire(c, state_root, found);
    const p = plan(c, state_root, module_file);
    const used = checkUsageLog(c, p.software_dir, usage_log, eb_keep_logs);
    if (used.in_use) {
        var why = a.print("refusing to retire {s}: usage log reports paths under {s}", .{ p.module, p.software_dir }) catch "";
        if (used.detail.len > 0) {
            var it = std.mem.splitScalar(u8, used.detail, '\n');
            const first = it.next() orelse "";
            why = a.print("{s}: {s}", .{ why, first }) catch why;
        }
        refuse("{s}", .{why});
    }
    const when = nowSeconds();
    const stamp = gmtimeStamp(a, when, false);
    var name = stamp;
    var count: usize = 1;
    const retired_root = std.fs.path.join(a, &.{ state_root, "retired" }) catch state_root;
    while (lexists(std.fs.path.join(a, &.{ retired_root, name }) catch "") or
        lexists(std.fs.path.join(a, &.{ state_root, "runs", a.print("retire-{s}", .{name}) catch "" }) catch ""))
    {
        count += 1;
        name = a.print("{s}-{d}", .{ stamp, count }) catch name;
    }
    const run_id = a.print("retire-{s}", .{name}) catch name;
    const top = std.fs.path.join(a, &.{ retired_root, name }) catch oom();
    const destination = std.fs.path.join(a, &.{ top, std.mem.trimStart(u8, p.module, "/") }) catch oom();
    if (!isWithin(a, destination, top)) refuse("retire destination escapes {s}: {s}", .{ top, destination });
    const live_links = linksTo(a, p.module);
    const links = a.alloc(Py, live_links.len) catch oom();
    for (live_links, links) |live, *link| {
        var entry: Py = .{ .dict = &.{} };
        entry = dictSet(a, entry, "live_path", Py.s(live));
        entry = dictSet(a, entry, "target", Py.s(readLink(c, live)));
        const retired_link = std.fs.path.join(a, &.{ top, std.mem.trimStart(u8, live, "/") }) catch oom();
        if (!isWithin(a, retired_link, top)) refuse("retire destination escapes {s}: {s}", .{ top, retired_link });
        entry = dictSet(a, entry, "retired_path", Py.s(retired_link));
        link.* = dictSet(a, entry, "status", Py.s("pending"));
    }
    const module_dir = dirname(p.module);
    const cross = !sameFilesystem(c, module_dir, state_root);
    atomic.makedirs(dirname(destination)) catch |err| {
        discardEmpty(a, top);
        if (cross) refuse("{s} and the state root are on different filesystems; retire needs one atomic rename, so put --state-root on the same filesystem as the module tree", .{p.module});
        refuse("{s}", .{main_mod.osError(a, err, dirname(destination))});
    };
    if (cross or !sameFilesystem(c, module_dir, dirname(destination))) {
        discardEmpty(a, top);
        refuse("{s} and the state root are on different filesystems; retire needs one atomic rename, so put --state-root on the same filesystem as the module tree", .{p.module});
    }
    for (links) |link| {
        const live = str(pyfmt.get(link, "live_path")).?;
        const kept = dirname(str(pyfmt.get(link, "retired_path")).?);
        atomic.makedirs(kept) catch |err| refuse("{s}", .{main_mod.osError(a, err, kept)});
        if (!sameFilesystem(c, dirname(live), kept)) {
            discardEmpty(a, top);
            refuse("{s} and the state root are on different filesystems; retire needs one atomic rename, so put --state-root on the same filesystem as the module tree", .{live});
        }
    }
    const path = journalPath(a, state_root, run_id);
    var journal: Py = .{ .dict = &.{} };
    const fields = [_]Py.Entry{
        .{ .key = "schema", .value = .{ .int = 1 } },
        .{ .key = "kind", .value = Py.s("retire") },
        .{ .key = "run_id", .value = Py.s(run_id) },
        .{ .key = "state", .value = Py.s("retiring") },
        .{ .key = "state_root", .value = Py.s(state_root) },
        .{ .key = "module_path", .value = Py.s(p.module) },
        .{ .key = "module_hash", .value = Py.s(sha256Hex(a, p.data)) },
        .{ .key = "software_dir", .value = Py.s(p.software_dir) },
        .{ .key = "retired_path", .value = Py.s(destination) },
        .{ .key = "reason", .value = Py.s(reason orelse "") },
        .{ .key = "created_at", .value = .{ .float = when } },
        .{ .key = "updated_at", .value = .{ .float = when } },
        .{ .key = "retired_at", .value = .null },
        .{ .key = "rolled_back_at", .value = .null },
        .{ .key = "modules_plan", .value = .{ .list = &.{} } },
        .{ .key = "links_plan", .value = .{ .list = links } },
        .{ .key = "message", .value = Py.s("") },
    };
    for (fields) |f| journal = dictSet(a, journal, f.key, f.value);
    // The save below reports a directory that cannot be made. A symlink
    // already at the run directory is a refusal, not a directory to reuse.
    makeRunDir(a, state_root, run_id) catch |err| refuse("{s}", .{main_mod.osError(a, err, run_id)});
    if (policy) |pol| {
        journal = dictSet(a, journal, "ledger_config", pyfmt.get(pol, "path") orelse Py.s(ledger_config.?));
        journal = dictSet(a, journal, "ledger_policy", pol);
        if (moved_to) |mt| {
            journal = dictSet(a, journal, "moved_to", Py.s(mt));
        }
    }
    journal = saveJournal(c, path, journal, "journal.retiring");
    if (policy) |pol| {
        const started_recs = retireRecordsOrRefuse(c, pol, journal, "started", null);
        const left = retireDeliver(c, state_root, run_id, pol, started_recs, "outbox.started");
        if (left.len > 0 and pyfmt.truthy(pyfmt.get(pol, "required"))) {
            const m = a.print("the module file was not retired: {s}", .{publish.pendingMessage(a, left, "run retire again")}) catch oom();
            log("{s}", .{m});
            return publish.pending_exit;
        }
    }
    for (links, 1..) |*link, number| {
        const live = str(pyfmt.get(link.*, "live_path")).?;
        const kept = str(pyfmt.get(link.*, "retired_path")).?;
        rename(c, live, kept, a.print("retire.link:{d}", .{number}) catch oom());
        link.* = dictSet(a, link.*, "status", Py.s("retired"));
        log("retired the link {s} -> {s}", .{ live, kept });
    }
    journal = dictSet(a, journal, "links_plan", .{ .list = links });
    move(c, p.module, destination, "retire");
    const t = nowSeconds();
    journal = dictSet(a, journal, "state", Py.s("retired"));
    journal = dictSet(a, journal, "retired_at", .{ .float = t });
    journal = dictSet(a, journal, "updated_at", .{ .float = t });
    journal = dictSet(a, journal, "message", Py.s("module file retired"));
    _ = saveJournal(c, path, journal, "journal.retired");
    if (policy) |pol| {
        const finished_recs = retireRecordsOrRefuse(c, pol, journal, "finished", null);
        const left = retireDeliver(c, state_root, run_id, pol, finished_recs, "outbox.finished");
        if (left.len > 0) {
            log(
                "retired {s} -> {s}; software directory {s} left in place; {s}",
                .{ p.module, destination, p.software_dir, publish.pendingMessage(a, left, "run retire again") },
            );
            return publish.pending_exit;
        }
    }
    log("retired {s} -> {s}; software directory {s} left in place", .{ p.module, destination, p.software_dir });
    return 0;
}

// ---- verify ---------------------------------------------------------------

/// verify: check the stage of a built run under the state root's lock, and
/// write and print the result with run.zig's verifyCommand. Returns the exit
/// status: 0 when the stage passes, 1 when it fails.
pub fn verify(c: *Ctx, state_root: []const u8, run_id: []const u8, lock_timeout: ?f64) u8 {
    const a = c.a;
    if (!plainRunId(run_id)) refuse("run id is not a plain name: '{s}'", .{run_id});
    const l = lock(c, state_root, lock_timeout);
    defer release(l);
    const loaded = loadRunJournal(a, state_root, run_id);
    const path = loaded.path;
    const journal = loaded.journal;
    if (eqlStr(pyfmt.get(journal, "kind"), "retire")) refuse("run {s} is a retire record; it has no stage to verify", .{run_id});
    if (eqlStr(pyfmt.get(journal, "kind"), "forward")) refuse("run {s} is a forward record; it has no stage to verify", .{run_id});
    const state_name = str(pyfmt.get(journal, "state")) orelse "";
    if (!std.mem.eql(u8, state_name, "built")) refuse("run {s} is {s}; only a built run has a stage to verify", .{ run_id, state_name });
    requireStageModules(c.env, journal);
    const run_mod = @import("run.zig");
    var r: run_mod.R = .{ .a = a, .env = c.env, .ctx = c, .spec = .{ .software = "", .modules = "", .state_root = state_root, .eb_args = &.{} }, .journal = journal, .path = path };
    return run_mod.verifyCommand(&r) catch |err| switch (err) {
        error.OutOfMemory => refuse("out of memory", .{}),
        else => refuse("{s}", .{r.why}),
    };
}

// ---- rollback -------------------------------------------------------------

/// rollback: one run, the newest complete run with `latest`, or every run
/// published over `to`, under one hold of the state root's lock. A run
/// journal goes to run.zig's rollbackRun and `to` to its rollbackTo; a
/// retire record's module file is moved back. With `dry_run`, the same
/// choice and the same refusals are printed, and nothing is swapped or
/// written. Returns the exit status.
pub fn rollback(c: *Ctx, state_root: []const u8, run_id: ?[]const u8, to: ?[]const u8, latest: bool, lock_timeout: ?f64, dry_run: bool) u8 {
    if (@as(u8, @intFromBool(run_id != null)) + @intFromBool(to != null) + @intFromBool(latest) != 1)
        refuse("give one of a run id, --latest and --to GEN", .{});
    if (run_id orelse to) |rid| if (!plainRunId(rid)) refuse("run id is not a plain name: '{s}'", .{rid});
    if (dry_run) {
        const ms: ?u32 = if (lock_timeout) |wait| @intFromFloat(@min(@max(wait, 0) * 1000, 4.0e9)) else null;
        var detail: []const u8 = state_root;
        const held = rootlock.preview(c.a, state_root, ms, &detail) catch |err| switch (err) {
            error.Busy => refuse("another eb-staged-rebuild holds the lock at {s}", .{rootlock.joinPath(c.a, state_root, ".lock")}),
            error.NotPrivate => refuse("record lock requires a private regular file: {s}", .{rootlock.joinPath(c.a, state_root, ".lock.posix")}),
            error.Gate => refuse("lock file must be a private regular file: {s}", .{rootlock.joinPath(c.a, state_root, ".lock")}),
            error.Unsafe => refuse("state root is unsafe: {s} is a symlink", .{detail}),
            else => refuse("{s}", .{main_mod.osError(c.a, err, state_root)}),
        };
        defer rootlock.releasePreview(held);
        const run_mod = @import("run.zig");
        var r: run_mod.R = .{ .a = c.a, .env = c.env, .ctx = c, .spec = .{ .software = "", .modules = "", .state_root = state_root, .eb_args = &.{} } };
        if (to) |gen| return outcome(&r, run_mod.previewRollbackTo(&r, gen));
        const id = run_id orelse run_mod.newestComplete(&r) catch |err| switch (err) {
            error.OutOfMemory => refuse("out of memory", .{}),
            else => refuse("{s}", .{r.why}),
        };
        return previewOne(c, &r, state_root, id);
    }
    const l = lock(c, state_root, lock_timeout);
    defer release(l);
    const run_mod = @import("run.zig");
    var r: run_mod.R = .{ .a = c.a, .env = c.env, .ctx = c, .spec = .{ .software = "", .modules = "", .state_root = state_root, .eb_args = &.{} } };
    if (to) |gen| return outcome(&r, run_mod.rollbackTo(&r, gen));
    const id = run_id orelse run_mod.newestComplete(&r) catch |err| switch (err) {
        error.OutOfMemory => refuse("out of memory", .{}),
        else => refuse("{s}", .{r.why}),
    };
    return rollbackOne(c, &r, state_root, id);
}

fn outcome(r: anytype, result: anytype) u8 {
    const res = result catch |err| switch (err) {
        error.OutOfMemory => refuse("out of memory", .{}),
        else => refuse("{s}", .{r.why}),
    };
    return res.code;
}

pub fn retirePublisher(c: *Ctx, journal: Py) ?Py {
    const path = str(pyfmt.get(journal, "ledger_config")) orelse "";
    if (path.len == 0) return null;
    const policy = pyfmt.get(journal, "ledger_policy");
    if (policy == null or policy.? == .null) {
        refuse("ledger policy is missing from the journal; inspect the publication before rolling back", .{});
    }
    var why: []const u8 = "";
    const now_config = publish.loadConfig(c.a, path, &why) catch |err| switch (err) {
        error.OutOfMemory => oom(),
        else => refuse("{s}", .{why}),
    };
    if (!publish.sameValue(c.a, now_config, policy.?)) {
        refuse("ledger policy changed; restore the recorded configuration before rolling back", .{});
    }
    return policy.?;
}

fn rollbackOne(c: *Ctx, r: anytype, state_root: []const u8, run_id: []const u8) u8 {
    const a = c.a;
    const loaded = loadRunJournal(a, state_root, run_id);
    const path = loaded.path;
    var journal = loaded.journal;
    if (eqlStr(pyfmt.get(journal, "kind"), "forward")) {
        return @import("forward.zig").rollback(c, state_root, run_id, path, journal);
    }
    if (!eqlStr(pyfmt.get(journal, "kind"), "retire")) {
        r.journal = journal;
        r.path = path;
        return outcome(r, @import("run.zig").rollbackRun(r));
    }
    const policy = retirePublisher(c, journal);
    var finished_retire_id: ?Py = null;
    var started_retire = false;
    if (policy) |pol| {
        const left = retireDeliver(c, state_root, run_id, pol, &.{}, null);
        if (left.len > 0 and pyfmt.truthy(pyfmt.get(pol, "required"))) {
            const m = a.print("run {s} was not rolled back: {s}", .{ run_id, publish.pendingMessage(a, left, "run rollback again") }) catch oom();
            log("{s}", .{m});
            return publish.pending_exit;
        }
        var why: []const u8 = "";
        const data = publish.load(a, retireRunDir(a, state_root, run_id), &why) catch |err| switch (err) {
            error.OutOfMemory => oom(),
            else => refuse("{s}", .{why}),
        };
        for ((pyfmt.get(data, "events") orelse Py{ .list = &.{} }).list) |ev| {
            const rec = pyfmt.get(ev, "record") orelse continue;
            const stage = str(pyfmt.get(rec, "stage")) orelse "";
            const act = str(pyfmt.get(rec, "action")) orelse "";
            if (std.mem.eql(u8, stage, "started")) started_retire = true;
            if (eqlStr(pyfmt.get(ev, "status"), "acknowledged") and std.mem.eql(u8, act, "retire") and std.mem.eql(u8, stage, "finished")) {
                finished_retire_id = pyfmt.get(pyfmt.get(ev, "receipt") orelse Py{ .dict = &.{} }, "id");
            }
        }
    }
    if (eqlStr(pyfmt.get(journal, "state"), "rolled_back")) {
        if (policy) |pol| {
            var recs: []const Py = &.{};
            if (finished_retire_id != null) {
                recs = retireRecordsOrRefuse(c, pol, journal, "finished", finished_retire_id);
            } else if (started_retire) {
                recs = retireRecordsOrRefuse(c, pol, journal, "aborted", null);
            }
            const left = retireDeliver(c, state_root, run_id, pol, recs, "outbox.rollback_finished");
            if (left.len > 0) {
                log("run {s} is already rolled back; {s}", .{ run_id, publish.pendingMessage(a, left, "run rollback again") });
                return publish.pending_exit;
            }
        }
        log("run {s} is already rolled back", .{run_id});
        return 0;
    }
    if (policy) |pol| {
        if (finished_retire_id != null) {
            const started_recs = retireRecordsOrRefuse(c, pol, journal, "started", finished_retire_id);
            const left = retireDeliver(c, state_root, run_id, pol, started_recs, "outbox.rollback_started");
            if (left.len > 0 and pyfmt.truthy(pyfmt.get(pol, "required"))) {
                const m = a.print("run {s} was not rolled back: {s}", .{ run_id, publish.pendingMessage(a, left, "run rollback again") }) catch oom();
                log("{s}", .{m});
                return publish.pending_exit;
            }
        }
    }
    if (policy != null and eqlStr(pyfmt.get(journal, "state"), "retired") and finished_retire_id == null) {
        log("run {s} stays retired; run retire again to finish its ledger record", .{run_id});
        return 0;
    }
    const module = str(pyfmt.get(journal, "module_path")) orelse refuse("journal has no module_path", .{});
    const retired = str(pyfmt.get(journal, "retired_path")) orelse refuse("journal has no retired_path", .{});
    const want = str(pyfmt.get(journal, "module_hash")) orelse "";
    const live_kind = main_mod.lstatKind(module);
    const retired_kind = main_mod.lstatKind(retired);
    if (std.mem.eql(u8, retired_kind, "file")) {
        if (!std.mem.eql(u8, sha256Hex(a, readFile(c, retired)), want)) refuse("{s} does not match the module file recorded for {s}", .{ retired, run_id });
        if (!std.mem.eql(u8, live_kind, "missing")) refuse("{s} exists again; refusing to overwrite it with the retired copy", .{module});
        move(c, retired, module, "rollback.retire");
        log("restored {s}", .{module});
    } else if (std.mem.eql(u8, live_kind, "file") and std.mem.eql(u8, sha256Hex(a, readFile(c, module)), want)) {
        // Already back in place.
    } else {
        refuse("neither {s} nor {s} holds the retired module file", .{ module, retired });
    }
    const recorded = pyfmt.get(journal, "links_plan");
    const links = a.dupe(Py, if (recorded != null and recorded.? == .list) recorded.?.list else &.{}) catch oom();
    var number = links.len;
    while (number > 0) : (number -= 1) {
        const link = &links[number - 1];
        const live = str(pyfmt.get(link.*, "live_path")) orelse refuse("journal link has no live_path", .{});
        const kept = str(pyfmt.get(link.*, "retired_path")) orelse refuse("journal link has no retired_path", .{});
        const target = str(pyfmt.get(link.*, "target")) orelse refuse("journal link has no target", .{});
        if (std.mem.eql(u8, main_mod.lstatKind(kept), "symlink")) {
            if (!std.mem.eql(u8, readLink(c, kept), target)) refuse("{s} does not match the link recorded for {s}", .{ kept, run_id });
            if (!std.mem.eql(u8, main_mod.lstatKind(live), "missing")) refuse("{s} exists again; refusing to overwrite it with the retired link", .{live});
            rename(c, kept, live, a.print("rollback.retire.link:{d}", .{number}) catch oom());
            log("restored the link {s}", .{live});
        } else if (!(std.mem.eql(u8, main_mod.lstatKind(live), "symlink") and std.mem.eql(u8, readLink(c, live), target))) {
            refuse("neither {s} nor {s} holds the link recorded for {s}", .{ live, kept, run_id });
        }
        link.* = dictSet(a, link.*, "status", Py.s("restored"));
    }
    journal = dictSet(a, journal, "links_plan", .{ .list = links });
    const t = nowSeconds();
    journal = dictSet(a, journal, "state", Py.s("rolled_back"));
    journal = dictSet(a, journal, "rolled_back_at", .{ .float = t });
    journal = dictSet(a, journal, "updated_at", .{ .float = t });
    journal = dictSet(a, journal, "message", Py.s("rolled back"));
    _ = saveJournal(c, path, journal, "journal.rolled_back");
    if (policy) |pol| {
        var recs: []const Py = &.{};
        if (finished_retire_id != null) {
            recs = retireRecordsOrRefuse(c, pol, journal, "finished", finished_retire_id);
        } else if (started_retire) {
            recs = retireRecordsOrRefuse(c, pol, journal, "aborted", null);
        }
        const left = retireDeliver(c, state_root, run_id, pol, recs, "outbox.rollback_finished");
        if (left.len > 0) {
            log("run {s} rolled back; {s} restored; {s}", .{ run_id, module, publish.pendingMessage(a, left, "run rollback again") });
            return publish.pending_exit;
        }
    }
    log("run {s} rolled back; {s} restored", .{ run_id, module });
    return 0;
}

fn previewOne(c: *Ctx, r: anytype, state_root: []const u8, run_id: []const u8) u8 {
    const a = c.a;
    const loaded = loadRunJournal(a, state_root, run_id);
    const journal = loaded.journal;
    if (eqlStr(pyfmt.get(journal, "kind"), "forward")) {
        return @import("forward.zig").previewRollback(c, state_root, run_id, loaded.path, journal);
    }
    if (!eqlStr(pyfmt.get(journal, "kind"), "retire")) {
        r.journal = journal;
        r.path = loaded.path;
        return outcome(r, @import("run.zig").previewRollbackRun(r));
    }
    return previewRetire(c, state_root, run_id, loaded.path, journal);
}

// record and deliver write the outbox. A preview only reads it.
fn previewRetire(c: *Ctx, state_root: []const u8, run_id: []const u8, path: []const u8, journal: Py) u8 {
    const a = c.a;
    const policy = retirePublisher(c, journal);
    var finished: ?Py = null;
    if (policy) |pol| {
        var why: []const u8 = "";
        const data = publish.previewLedger(a, retireRunDir(a, state_root, run_id), pol, &why) catch |err| switch (err) {
            error.OutOfMemory => oom(),
            else => refuse("{s}", .{why}),
        };
        for ((pyfmt.get(data, "events") orelse Py{ .list = &.{} }).list) |ev| {
            const rec = pyfmt.get(ev, "record") orelse continue;
            const stage = str(pyfmt.get(rec, "stage")) orelse "";
            const act = str(pyfmt.get(rec, "action")) orelse "";
            if (eqlStr(pyfmt.get(ev, "status"), "acknowledged") and std.mem.eql(u8, act, "retire") and std.mem.eql(u8, stage, "finished"))
                finished = pyfmt.get(pyfmt.get(ev, "receipt") orelse Py{ .dict = &.{} }, "id");
        }
    }
    if (eqlStr(pyfmt.get(journal, "state"), "rolled_back")) {
        log("run {s} is already rolled back", .{run_id});
        return 0;
    }
    if (policy != null and eqlStr(pyfmt.get(journal, "state"), "retired") and finished == null) {
        log("run {s} stays retired; run retire again to finish its ledger record", .{run_id});
        return 0;
    }
    const module = str(pyfmt.get(journal, "module_path")) orelse refuse("journal has no module_path", .{});
    const retired = str(pyfmt.get(journal, "retired_path")) orelse refuse("journal has no retired_path", .{});
    const want = str(pyfmt.get(journal, "module_hash")) orelse "";
    const live_kind = main_mod.lstatKind(module);
    const retired_kind = main_mod.lstatKind(retired);
    var lines: std.ArrayList([]const u8) = .empty;
    if (std.mem.eql(u8, retired_kind, "file")) {
        if (!std.mem.eql(u8, sha256Hex(a, readFile(c, retired)), want)) refuse("{s} does not match the module file recorded for {s}", .{ retired, run_id });
        if (!std.mem.eql(u8, live_kind, "missing")) refuse("{s} exists again; refusing to overwrite it with the retired copy", .{module});
        if (@import("swap.zig").previewRenameAt(a, retired, module)) |e| refuse("{s}", .{main_mod.errnoPath(a, e, retired)});
        lines.append(a, a.print("would restore module {s} from {s}", .{ module, retired }) catch oom()) catch oom();
    } else if (std.mem.eql(u8, live_kind, "file") and std.mem.eql(u8, sha256Hex(a, readFile(c, module)), want)) {
        lines.append(a, a.print("would restore module {s}", .{module}) catch oom()) catch oom();
    } else {
        refuse("neither {s} nor {s} holds the retired module file", .{ module, retired });
    }
    const recorded = pyfmt.get(journal, "links_plan");
    const links = if (recorded != null and recorded.? == .list) recorded.?.list else &.{};
    var number = links.len;
    while (number > 0) : (number -= 1) {
        const link = links[number - 1];
        const live = str(pyfmt.get(link, "live_path")) orelse refuse("journal link has no live_path", .{});
        const kept = str(pyfmt.get(link, "retired_path")) orelse refuse("journal link has no retired_path", .{});
        const target = str(pyfmt.get(link, "target")) orelse refuse("journal link has no target", .{});
        if (std.mem.eql(u8, main_mod.lstatKind(kept), "symlink")) {
            if (!std.mem.eql(u8, readLink(c, kept), target)) refuse("{s} does not match the link recorded for {s}", .{ kept, run_id });
            if (!std.mem.eql(u8, main_mod.lstatKind(live), "missing")) refuse("{s} exists again; refusing to overwrite it with the retired link", .{live});
            if (@import("swap.zig").previewRenameAt(a, kept, live)) |e| refuse("{s}", .{main_mod.errnoPath(a, e, kept)});
            lines.append(a, a.print("would restore link {s}", .{live}) catch oom()) catch oom();
        } else if (!(std.mem.eql(u8, main_mod.lstatKind(live), "symlink") and std.mem.eql(u8, readLink(c, live), target))) {
            refuse("neither {s} nor {s} holds the link recorded for {s}", .{ live, kept, run_id });
        } else {
            lines.append(a, a.print("would restore link {s}", .{live}) catch oom()) catch oom();
        }
    }
    if (@import("swap.zig").previewCreateAt(a, path)) |e| refuse("{s}", .{main_mod.errnoPath(a, e, path)});
    log("would undo run {s}", .{run_id});
    for (lines.items) |line| log("{s}", .{line});
    return 0;
}

// ---- gc -----------------------------------------------------------------

fn moduleRoot(c: *Ctx, path: []const u8) ?[]const u8 {
    const st = fsx.statAt(fsx.cwd, path, false) catch |err| switch (err) {
        error.NotFound => return null,
        else => refuse("cannot inspect live module {s}: {s}", .{ path, main_mod.osError(c.a, err, path) }),
    };
    if (!st.isReg()) refuse("cannot determine live references from a non-regular module: {s}", .{path});
    const f = pathwalk.openFile(path, true) catch |err| refuse("cannot read live references from {s}: {s}", .{ path, main_mod.osError(c.a, err, path) });
    defer sys.close(f.fd);
    const data = fsx.readAll(c.a, f.fd, 64 << 20) catch |err| refuse("cannot read live references from {s}: {s}", .{ path, main_mod.osError(c.a, err, path) });
    if (!std.unicode.utf8ValidateSlice(data)) refuse("cannot read live references from {s}: not UTF-8 text", .{path});
    const root = modulefile.parseRoot(data) orelse refuse("cannot determine the live software root from {s}", .{path});
    if (root.path.len == 0) refuse("cannot determine the live software root from {s}", .{path});
    return abspath(c.a, root.path);
}

fn resolved(c: *Ctx, path: []const u8) []const u8 {
    var rb: [sys.path_max]u8 = undefined;
    const r = fsx.realpath(fsx.cwd, path, &rb) catch |err| refuse("cannot resolve live software references from {s}: {s}", .{ path, main_mod.osError(c.a, err, path) });
    return c.a.dupe(u8, r) catch path;
}

fn liveRoots(c: *Ctx, journals: []const Py) []const []const u8 {
    var roots: std.ArrayList([]const u8) = .empty;
    for (journals) |j| {
        if (eqlStr(pyfmt.get(j, "kind"), "retire")) {
            if (!eqlStr(pyfmt.get(j, "state"), "retired")) {
                if (str(pyfmt.get(j, "software_dir"))) |dir| {
                    if (dir.len > 0) {
                        const abs = abspath(c.a, dir);
                        roots.append(c.a, abs) catch oom();
                        var rb: [sys.path_max]u8 = undefined;
                        if (fsx.realpath(fsx.cwd, abs, &rb)) |real| {
                            roots.append(c.a, c.a.dupe(u8, real) catch oom()) catch oom();
                        } else |_| {}
                    }
                }
                if (moduleRoot(c, str(pyfmt.get(j, "module_path")) orelse "")) |r| {
                    roots.append(c.a, r) catch oom();
                    roots.append(c.a, resolved(c, r)) catch oom();
                }
            }
            continue;
        }
        const plan_v = pyfmt.get(j, "modules_plan");
        if (!pyfmt.truthy(plan_v)) continue;
        for (plan_v.?.list) |m| {
            const live = str(pyfmt.get(m, "live_module")) orelse continue;
            if (live.len == 0) continue;
            if (moduleRoot(c, live)) |r| {
                roots.append(c.a, r) catch oom();
                roots.append(c.a, resolved(c, r)) catch oom();
            }
        }
    }
    return roots.items;
}

fn referenced(c: *Ctx, directory: []const u8, roots: []const []const u8) bool {
    const spellings = [_][]const u8{ abspath(c.a, directory), resolved(c, directory) };
    for (roots) |r| for (spellings) |s| if (isWithin(c.a, r, s)) return true;
    return false;
}

/// A JSON number as a float, a boolean as 1 or 0, and null for any other
/// value and for none.
pub fn num(v: ?Py) ?f64 {
    const x = v orelse return null;
    return switch (x) {
        .int => |n| @floatFromInt(n),
        .float => |f| f,
        .bool => |b| if (b) 1 else 0,
        else => null,
    };
}

const Action = struct { path: []const u8, action: []const u8, reason: []const u8 };

fn gcDocument(a: Allocator, actions: []const Action) Py {
    var rows: std.ArrayList(Py) = .empty;
    for (actions) |act| {
        var row: std.ArrayList(Py.Entry) = .empty;
        row.append(a, .{ .key = "action", .value = Py.s(act.action) }) catch oom();
        row.append(a, .{ .key = "path", .value = Py.s(act.path) }) catch oom();
        row.append(a, .{ .key = "reason", .value = Py.s(act.reason) }) catch oom();
        rows.append(a, .{ .dict = row.items }) catch oom();
    }
    var top: std.ArrayList(Py.Entry) = .empty;
    top.append(a, .{ .key = "actions", .value = .{ .list = rows.items } }) catch oom();
    return .{ .dict = top.items };
}

fn finishedRun(j: Py, include_failed: bool) ?[]const u8 {
    const st = pyfmt.get(j, "state");
    if (eqlStr(st, "complete")) return "complete run";
    if (eqlStr(st, "rolled_back")) return "rolled-back run";
    if (include_failed and eqlStr(st, "failed")) return "failed run";
    return null;
}

/// What to do with the generation of a run whose hidden trees are all
/// settled: remove it, or keep it while a live module resolves inside it
/// or the usage log reports paths under it; null when the run is not
/// finished or has no generation directory.
fn generationAction(
    c: *Ctx,
    state_root: []const u8,
    j: Py,
    roots: []const []const u8,
    include_failed: bool,
    usage_log: ?[]const u8,
    eb_keep_logs: []const u8,
) ?Action {
    const what = finishedRun(j, include_failed) orelse return null;
    const rid = str(pyfmt.get(j, "run_id")) orelse "";
    if (!plainRunId(rid))
        refuse("refusing a journal whose run id is not a plain name", .{});
    const path = std.fs.path.join(c.a, &.{ state_root, "generations", rid }) catch oom();
    if (!std.mem.eql(u8, main_mod.lstatKind(path), "dir")) return null;
    if (referenced(c, path, roots)) return .{ .path = path, .action = "keep", .reason = "a live module resolves inside it" };
    const used = checkUsageLog(c, path, usage_log, eb_keep_logs);
    if (used.in_use) {
        var reason: []const u8 = "usage log reports paths under it";
        if (used.detail.len > 0) {
            var it = std.mem.splitScalar(u8, used.detail, '\n');
            const first = it.next() orelse "";
            reason = c.a.print("{s}: {s}", .{ reason, first }) catch reason;
        }
        return .{ .path = path, .action = "keep", .reason = reason };
    }
    return .{ .path = path, .action = "remove", .reason = c.a.print("generation of a {s}", .{what}) catch oom() };
}

/// `--keep N`: N as given, compared saturated at 2^64 - 1 and printed as
/// Python prints int(N).
pub const Keep = struct { value: u64, text: []const u8 };

/// A generation `list` shows that a rollback can still switch back to.
fn returnable(listed: []const u8) bool {
    for ([_][]const u8{ "replaced", "original", "unknown" }) |s| if (std.mem.eql(u8, listed, s)) return true;
    return false;
}

/// Each hidden tree a rollback can switch back to, by its place among its
/// install path's, newest first.
fn ranks(a: Allocator, journals: []const Py) std.StringHashMapUnmanaged(u64) {
    var found: std.StringHashMapUnmanaged(u64) = .empty;
    for (generations.collect(a, journals)) |g| {
        var rank: u64 = 0;
        for (g.rows) |row| {
            if (!returnable(row.state)) continue;
            found.put(a, row.path, rank) catch oom();
            rank += 1;
        }
    }
    return found;
}

/// safeRetiredPath without a refusal: null for a path safeRetiredPath refuses.
fn quietRetiredPath(c: *Ctx, m: Py) ?[]const u8 {
    const live_raw = str(pyfmt.get(m, "live_software")) orelse "";
    const retired_raw = str(pyfmt.get(m, "retired")) orelse "";
    const live = fsx.absPath(c.a, live_raw) catch |err| switch (err) {
        error.OutOfMemory => oom(),
        else => return null,
    };
    const retired = fsx.absPath(c.a, retired_raw) catch |err| switch (err) {
        error.OutOfMemory => oom(),
        else => return null,
    };
    if (live.len == 0 or retired.len == 0) return null;
    if (std.mem.eql(u8, live, retired) or !std.mem.eql(u8, dirname(live), dirname(retired))) return null;
    const prefix = c.a.print(".{s}.", .{std.fs.path.basename(live)}) catch oom();
    if (!std.mem.startsWith(u8, std.fs.path.basename(retired), prefix)) return null;
    return retired;
}

fn safeRetiredPath(c: *Ctx, m: Py) []const u8 {
    const live_raw = str(pyfmt.get(m, "live_software")) orelse "";
    const retired_raw = str(pyfmt.get(m, "retired")) orelse "";
    const live = abspath(c.a, live_raw);
    const retired = abspath(c.a, retired_raw);
    if (live.len == 0 or retired.len == 0) refuse("journal has no live/retired software path", .{});
    if (std.mem.eql(u8, live, retired) or !std.mem.eql(u8, dirname(live), dirname(retired))) refuse("refusing retired path that is not a live sibling: {s}", .{retired});
    const prefix = c.a.print(".{s}.", .{std.fs.path.basename(live)}) catch oom();
    if (!std.mem.startsWith(u8, std.fs.path.basename(retired), prefix)) refuse("refusing unexpected retired path name: {s}", .{retired});
    return retired;
}

/// remove_generation_tree: delete an owned tree on one filesystem without
/// following links, opening a directory 0700 when it refuses entry.
pub fn removeTree(c: *Ctx, path_in: []const u8, boundary_in: []const u8) void {
    const path = abspath(c.a, path_in);
    const boundary = abspath(c.a, boundary_in);
    if (std.mem.eql(u8, path, boundary) or !isWithin(c.a, path, boundary)) refuse("cleanup path is outside its generation boundary: {s}", .{path});
    const parent_path = dirname(path);
    const parent = pathwalk.openDir(parent_path, false) catch |err| refuse("{s} cannot be classified: {s}", .{ parent_path, main_mod.osError(c.a, err, parent_path) });
    defer sys.close(parent);
    const dev = (fsx.fstat(parent) catch |err| refuse("{s}", .{main_mod.osError(c.a, err, path)})).dev;
    const name = std.fs.path.basename(path);
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) refuse("cleanup path is outside its generation boundary: {s}", .{path});
    const fd = openOwned(c, parent, name, dev);
    emptyDir(c, fd, (fsx.fstat(fd) catch refuse("cleanup directory changed: {s}", .{name})).dev) catch refuse(
        "cleanup refuses a directory nested too deep: {s}",
        .{name},
    );
    sys.close(fd);
    sys.unlinkat(parent, name, linux.AT.REMOVEDIR) catch |err| refuse("{s}", .{main_mod.osError(c.a, err, path)});
    const flushed = dirname(path);
    sys.fsync(parent) catch |err| refuse("{s}", .{main_mod.osError(c.a, err, flushed)});
}

fn openOwned(c: *Ctx, parent: sys.fd_t, name: []const u8, dev: u64) sys.fd_t {
    const info = fsx.statAt(parent, name, false) catch |err| refuse("{s}", .{main_mod.osError(c.a, err, name)});
    if (info.dev != dev) refuse("cleanup refuses a different filesystem: {s}", .{name});
    if (!info.isDir() or info.uid != linux.geteuid()) refuse("cleanup requires an owned real directory: {s}", .{name});
    const fd = fsx.openDir(parent, name, false) catch |err| switch (err) {
        error.AccessDenied => blk: {
            var zb: [sys.path_max:0]u8 = undefined;
            const zname = sys.z(&zb, name) catch refuse("bad name", .{});
            const rc = linux.fchmodat2(parent, zname.ptr, @intCast(info.perm() | 0o700), linux.AT.SYMLINK_NOFOLLOW);
            if (linux.errno(rc) != .SUCCESS) refuse("cannot change the mode of {s} without following a symlink", .{name});
            const again = fsx.statAt(parent, name, false) catch refuse("cleanup directory changed: {s}", .{name});
            if (again.dev != info.dev or again.ino != info.ino) refuse("cleanup directory changed: {s}", .{name});
            break :blk fsx.openDir(parent, name, false) catch |e2| refuse("{s}", .{main_mod.osError(c.a, e2, name)});
        },
        else => refuse("{s}", .{main_mod.osError(c.a, err, name)}),
    };
    const cur = fsx.fstat(fd) catch refuse("cleanup directory changed: {s}", .{name});
    if (cur.dev != info.dev or cur.ino != info.ino or cur.uid != info.uid) {
        sys.close(fd);
        refuse("cleanup directory changed: {s}", .{name});
    }
    sys.fchmod(fd, @intCast(cur.perm() | 0o700)) catch {};
    return fd;
}

/// The bound of the cleanup walk: Python's rmtree stops at its own
/// recursion limit around a thousand levels, and the refusal is clean
/// and far inside both the descriptor and the stack limits the walk
/// would otherwise have to survive.
const empty_depth: u32 = 512;

fn emptyDir(c: *Ctx, fd: sys.fd_t, dev: u64) error{TooDeep}!void {
    var dir_buf: [64 * 1024]u8 align(8) = undefined;
    return emptyDirDepth(c, fd, dev, 0, &dir_buf);
}

fn emptyDirDepth(c: *Ctx, fd: sys.fd_t, dev: u64, depth: u32, dir_buf: []align(8) u8) error{TooDeep}!void {
    if (depth == empty_depth) return error.TooDeep;
    var names: std.ArrayList([]const u8) = .empty;
    var it = fsx.DirIter.initBorrowed(fd, dir_buf);
    while (it.next() catch |err| refuse("{t}", .{err})) |e| {
        if (std.mem.eql(u8, e.name, ".") or std.mem.eql(u8, e.name, "..")) continue;
        names.append(c.a, c.a.dupe(u8, e.name) catch oom()) catch oom();
    }
    for (names.items) |n| {
        if (std.mem.eql(u8, n, ".") or std.mem.eql(u8, n, "..")) continue;
        const info = fsx.statAtFlags(fd, n, linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT | linux.AT.STATX_DONT_SYNC, fsx.type_statx_mask) catch |err| refuse("{s}", .{main_mod.osError(c.a, err, n)});
        if (info.isLink()) {
            sys.unlinkat(fd, n, 0) catch |err| refuse("{s}", .{main_mod.osError(c.a, err, n)});
            continue;
        }
        if (info.isDir()) {
            const child = openOwned(c, fd, n, dev);
            errdefer sys.close(child);
            try emptyDirDepth(c, child, dev, depth + 1, dir_buf);
            const opened = fsx.fstat(child) catch refuse("cleanup directory changed: {s}", .{n});
            const named = fsx.statAt(fd, n, false) catch refuse("cleanup directory changed: {s}", .{n});
            sys.close(child);
            if (opened.dev != named.dev or opened.ino != named.ino) refuse("cleanup directory changed: {s}", .{n});
            sys.unlinkat(fd, n, linux.AT.REMOVEDIR) catch |err| refuse("{s}", .{main_mod.osError(c.a, err, n)});
        } else sys.unlinkat(fd, n, 0) catch |err| refuse("{s}", .{main_mod.osError(c.a, err, n)});
    }
}

/// _run_grace: the grace period in hours that the run recorded, or
/// `default`. A recorded value is used only when it is a number of hours,
/// at least 0.
fn runGrace(j: Py, default: f64) f64 {
    const hours: f64 = switch (pyfmt.get(j, "grace_hours") orelse return default) {
        .int => |n| @floatFromInt(n),
        .float => |f| f,
        else => return default,
    };
    return if (std.math.isFinite(hours) and hours >= 0) hours else default;
}

fn metricsTreeRunId(c: *Ctx, path: []const u8) ?[]const u8 {
    const stamp = std.fs.path.join(c.a, &.{ path, ".eb-staged-rebuild-complete" }) catch return null;
    if (!std.mem.eql(u8, main_mod.lstatKind(stamp), "file")) return null;
    const f = pathwalk.openFile(stamp, true) catch return null;
    defer sys.close(f.fd);
    const raw = fsx.readAll(c.a, f.fd, 1 << 20) catch return null;
    const value = json.toPy(c.a, json.parse(c.a, raw) catch return null) catch return null;
    return str(pyfmt.get(value, "run_id"));
}

fn currentCreatedAt(c: *Ctx, journals: []const Py, now: f64) ?f64 {
    var newest: ?f64 = null;
    for (journals) |j| {
        if (!eqlStr(pyfmt.get(j, "state"), "complete")) continue;
        const run_id = str(pyfmt.get(j, "run_id")) orelse continue;
        const created: f64 = switch (pyfmt.get(j, "created_at") orelse continue) {
            .int => |n| @floatFromInt(n),
            .float => |f| f,
            else => continue,
        };
        if (!std.math.isFinite(created) or created < 0 or created > now) continue;
        const modules = pyfmt.get(j, "modules_plan") orelse continue;
        if (modules != .list) continue;
        for (modules.list) |m| {
            if (!eqlStr(pyfmt.get(m, "status"), "published")) continue;
            const live = str(pyfmt.get(m, "live_software")) orelse continue;
            const live_module = str(pyfmt.get(m, "live_module")) orelse continue;
            const module_root = moduleRoot(c, live_module) orelse continue;
            if (!std.mem.eql(u8, module_root, abspath(c.a, live))) continue;
            const stamped = metricsTreeRunId(c, live) orelse continue;
            if (std.mem.eql(u8, stamped, run_id)) {
                newest = if (newest) |known| @max(known, created) else created;
                break;
            }
        }
    }
    return newest;
}

fn metricsBody(c: *Ctx, state_root: []const u8, journals: []const Py, now: f64) []const u8 {
    const generations_dir = std.fs.path.join(c.a, &.{ state_root, "generations" }) catch oom();
    var names: std.ArrayList([]const u8) = .empty;
    const fd = pathwalk.openDir(generations_dir, true) catch |err| switch (err) {
        error.NotFound => null,
        else => refuse("{s}", .{main_mod.osError(c.a, err, generations_dir)}),
    };
    if (fd) |directory| {
        defer sys.close(directory);
        var dir_buf: [64 * 1024]u8 align(8) = undefined;
        var it = fsx.DirIter.initBorrowed(directory, &dir_buf);
        while (it.next() catch |err| refuse("{s}", .{main_mod.osError(c.a, err, generations_dir)})) |e| {
            const path = std.fs.path.join(c.a, &.{ generations_dir, e.name }) catch oom();
            if (std.mem.eql(u8, main_mod.lstatKind(path), "dir"))
                names.append(c.a, c.a.dupe(u8, e.name) catch oom()) catch oom();
        }
    }
    const current_created_at = currentCreatedAt(c, journals, now);
    var out: std.ArrayList(u8) = .empty;
    out.print(c.a,
        \\# HELP eb_staged_rebuild_generations_present Real generation directories present after garbage collection.
        \\# TYPE eb_staged_rebuild_generations_present gauge
        \\eb_staged_rebuild_generations_present {d}
        \\# HELP eb_staged_rebuild_current_generation_age_seconds Age of the newest generation that remains published live.
        \\# TYPE eb_staged_rebuild_current_generation_age_seconds gauge
        \\
    , .{names.items.len}) catch oom();
    if (current_created_at) |created| out.print(c.a, "eb_staged_rebuild_current_generation_age_seconds {d}\n", .{now - created}) catch oom();
    out.print(c.a,
        \\# HELP eb_staged_rebuild_last_gc_timestamp_seconds Unix timestamp of the last completed garbage-collection pass.
        \\# TYPE eb_staged_rebuild_last_gc_timestamp_seconds gauge
        \\eb_staged_rebuild_last_gc_timestamp_seconds {d}
        \\
    , .{now}) catch oom();
    return out.items;
}

fn writeMetrics(c: *Ctx, path: []const u8, state_root: []const u8, journals: []const Py) void {
    if (path.len == 0) refuse("--metrics-file must name a file; it is empty", .{});
    const parent = dirname(path);
    atomic.makedirs(if (parent.len > 0) parent else ".") catch |err| refuse("{s}", .{main_mod.osError(c.a, err, path)});
    var why: atomic.Why = .{};
    atomic.atomicWrite(c.a, path, metricsBody(c, state_root, journals, c.now_fn()), .{ .faults = c.faults(), .step = "metrics" }, &why) catch |err|
        if (err == error.Refused) refuse("{s}", .{why.msg}) else refuse("{s}", .{main_mod.osError(c.a, err, path)});
}

/// The run id in `.eb-staged-rebuild-complete` of an open retired directory.
/// The descriptor is `O_DIRECTORY|O_NOFOLLOW`. The stamp is read in that
/// directory and a symbolic link is not followed.
fn stampInDirectory(c: *Ctx, dir: sys.fd_t) ?[]const u8 {
    const info = fsx.statAtFlags(dir, ".eb-staged-rebuild-complete", linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT | linux.AT.STATX_DONT_SYNC, fsx.type_statx_mask) catch return null;
    if (!info.isReg()) return null;
    const f = fsx.openRegularNoAtime(dir, ".eb-staged-rebuild-complete", false) catch return null;
    defer sys.close(f.fd);
    const raw = fsx.readAll(c.a, f.fd, 1 << 20) catch return null;
    const value = json.toPy(c.a, json.parse(c.a, raw) catch return null) catch return null;
    return str(pyfmt.get(value, "run_id"));
}

/// A rollback saves `restoring` before it swaps, and `restored` before it
/// records `rolled_back`. State stays `complete`. Garbage collection keeps
/// the hidden trees and does not run a grace clock. A journal written before
/// that save can already hold this run's tree at a retired path; the
/// completion stamp names the run. The path counts only when it is a
/// directory. The hidden siblings are what rollback has to finish with.
fn rollbackUnfinished(c: *Ctx, j: Py) bool {
    return rollbackOpen(c, j, false);
}

/// rollbackUnfinished for a read-only listing such as status --unfinished.
/// A retired path that gc refuses is passed over instead of refused.
pub fn rollbackPending(c: *Ctx, j: Py) bool {
    return rollbackOpen(c, j, true);
}

fn rollbackOpen(c: *Ctx, j: Py, quiet: bool) bool {
    const entries = pyfmt.get(j, "modules_plan") orelse return false;
    if (entries != .list) return false;
    for (entries.list) |m| if (eqlStr(pyfmt.get(m, "status"), "restoring") or eqlStr(pyfmt.get(m, "status"), "restored")) return true;
    const run_id = str(pyfmt.get(j, "run_id")) orelse return false;
    for (entries.list) |m| {
        if (pyfmt.truthy(pyfmt.get(m, "retired_removed_at"))) continue;
        const retired = if (quiet) (quietRetiredPath(c, m) orelse continue) else safeRetiredPath(c, m);
        if (!std.mem.eql(u8, main_mod.lstatKind(retired), "dir")) continue;
        const fd = pathwalk.openDir(retired, false) catch continue;
        defer sys.close(fd);
        const stamped = stampInDirectory(c, fd) orelse continue;
        if (std.mem.eql(u8, stamped, run_id)) return true;
    }
    return false;
}

fn runIdCharset(id: []const u8) bool {
    if (!plainRunId(id)) return false;
    for (id) |ch| {
        const ok = std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '_' or ch == '-';
        if (!ok) return false;
    }
    return true;
}

fn sameInode(left: []const u8, right: []const u8) bool {
    const a = fsx.statAt(fsx.cwd, left, true) catch return false;
    const b = fsx.statAt(fsx.cwd, right, true) catch return false;
    return a.dev == b.dev and a.ino == b.ino;
}

/// The state root `journal` records, when it records one as non-empty text
/// that is not `state_root`; both are compared absolute and normalized, as
/// checkRunJournal compares them. Null for a journal that records none,
/// which gc accepts.
fn otherStateRoot(a: Allocator, state_root: []const u8, journal: Py) ?[]const u8 {
    const recorded = str(pyfmt.get(journal, "state_root")) orelse return null;
    if (recorded.len == 0) return null;
    if (std.mem.eql(u8, abspath(a, recorded), abspath(a, state_root))) return null;
    return recorded;
}

/// Directory names of the journals `listJournals` returns, in that order.
fn journalDirNames(a: Allocator, state_root: []const u8) []const []const u8 {
    const runs = std.fs.path.join(a, &.{ state_root, "runs" }) catch oom();
    const fd = pathwalk.openDir(runs, false) catch |err| switch (err) {
        error.NotFound => return &.{},
        else => refuse("{s}", .{main_mod.osError(a, err, runs)}),
    };
    defer sys.close(fd);
    var found: std.ArrayList([]const u8) = .empty;
    var dir_buf: [64 * 1024]u8 align(8) = undefined;
    var it = fsx.DirIter.initBorrowed(fd, &dir_buf);
    while (it.next() catch |err| refuse("{s}", .{main_mod.osError(a, err, runs)})) |e| {
        if (e.name.len == 0 or std.mem.eql(u8, e.name, ".") or std.mem.eql(u8, e.name, "..")) continue;
        const st = fsx.statAt(fd, e.name, false) catch continue;
        if (st.isLink() or !st.isDir()) continue;
        const child = sys.openat(fd, e.name, .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0) catch continue;
        defer sys.close(child);
        const opened = fsx.openRegularNoAtime(child, "journal.json", false) catch continue;
        sys.close(opened.fd);
        if (!opened.stat.isReg()) continue;
        found.append(a, a.dupe(u8, e.name) catch oom()) catch oom();
    }
    std.mem.sort([]const u8, found.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return json.pyTextLess(x, y);
        }
    }.lt);
    return found.items;
}

/// gc: remove each hidden tree whose grace period is over and, with
/// `include_failed`, the staged tree of a failed run that published
/// nothing; with `dry_run`, only list them. `grace_hours` applies to every
/// tree, or with `run_grace` only to the trees whose run recorded no grace
/// period and to retired module files. With `keep`, the newest generations
/// of each install path that a rollback can return to are kept, and with
/// `check_in_use`, a tree a process or mount on this node uses. A run's
/// generation directory goes once every hidden tree of the run is settled,
/// unless `check_in_use` finds this node using it. A run that has not
/// recorded `rolled_back` keeps its hidden trees and its generation when
/// it has saved `restoring` or `restored`, or when a retired directory's
/// completion stamp names the run. A symbolic link is not that directory.
/// The generation stays while the rollback is unfinished, including when
/// every module already records `retired_removed_at`. Returns the exit status.
pub fn gc(
    c: *Ctx,
    state_root_in: []const u8,
    grace_hours: f64,
    dry_run: bool,
    include_failed: bool,
    lock_timeout: ?f64,
    run_grace: bool,
    usage_log: ?[]const u8,
    eb_keep_logs: []const u8,
    metrics_file: ?[]const u8,
    json_output: bool,
    keep: ?Keep,
    check_in_use: bool,
) u8 {
    const a = c.a;
    if (!std.math.isFinite(grace_hours) or grace_hours < 0) refuse("grace period must be a finite number of hours that is at least 0", .{});
    if (dry_run and metrics_file != null) refuse("--metrics-file cannot be used with --dry-run", .{});
    const now = c.now_fn();
    const l = lock(c, state_root_in, lock_timeout);
    const state_root = abspath(a, state_root_in);
    // gc deletes the trees a journal names and rewrites the journal, so a
    // run directory or journal that this account does not own, or that
    // group or others may write, refuses the pass before anything is
    // planned, as it refuses rollback --latest.
    const listed = main_mod.ownedJournals(a, state_root);
    var journals: []const Py = blk: {
        const own = a.alloc(Py, listed.len) catch oom();
        for (listed, own) |entry, *slot| slot.* = entry.journal;
        break :blk own;
    };
    // A journal that records another state root describes the trees of
    // that one: nothing it names is removed from here.
    for (journals) |j| if (otherStateRoot(a, state_root, j)) |recorded|
        refuse("journal state root {s} is not {s}", .{ recorded, abspath(a, state_root) });
    const roots = liveRoots(c, journals);
    const ranked: std.StringHashMapUnmanaged(u64) = if (keep != null) ranks(a, journals) else .empty;
    // Each run's lines, the trees it would remove and its generation, decided
    // before one scan of /proc for the ones that are still in use.
    const Removal = struct { mod: usize, action: usize };
    const Planned = struct { journal: usize, mods: []Py, actions: std.ArrayList(Action), removals: std.ArrayList(Removal), generation: ?Action };
    var planned: std.ArrayList(Planned) = .empty;
    const grace = grace_hours * seconds_per_hour;
    for (journals, 0..) |j, ji| {
        if (eqlStr(pyfmt.get(j, "kind"), "retire")) continue;
        const tree_grace = (if (run_grace) runGrace(j, grace_hours) else grace_hours) * seconds_per_hour;
        const plan_v = pyfmt.get(j, "modules_plan");
        const mods = if (plan_v) |pv| switch (pv) {
            .list => |ls| ls,
            else => refuse("modules_plan must be a list", .{}),
        } else &.{};
        var p: Planned = .{ .journal = ji, .mods = a.dupe(Py, mods) catch oom(), .actions = .empty, .removals = .empty, .generation = null };
        // A failed build records no plan; the run's own clock decides.
        const unfinished = eqlStr(pyfmt.get(j, "state"), "complete") and rollbackUnfinished(c, j);
        var settled = p.mods.len > 0 or blk: {
            if (!include_failed or !eqlStr(pyfmt.get(j, "state"), "failed")) break :blk false;
            const w = num(if (pyfmt.truthy(pyfmt.get(j, "updated_at"))) pyfmt.get(j, "updated_at") else pyfmt.get(j, "created_at")) orelse break :blk false;
            break :blk now - w >= tree_grace;
        };
        for (p.mods, 0..) |m, mi| {
            if (pyfmt.truthy(pyfmt.get(m, "retired_removed_at"))) continue;
            var retired = safeRetiredPath(c, m);
            // A run that took over a forwarder published a hidden generation
            // that the live link names. The tree to collect is the generation
            // the link named before, never the base tree, and the published
            // generation only once the link no longer names it.
            if (eqlStr(pyfmt.get(m, "retired_kind"), "generation")) {
                const live_path = abspath(a, str(pyfmt.get(m, "live_software")) orelse "");
                const now_target: []const u8 = if (std.mem.eql(u8, main_mod.lstatKind(live_path), "symlink")) readLink(c, live_path) else "";
                const now_joined = if (std.fs.path.isAbsolute(now_target)) now_target else std.fs.path.join(a, &.{ dirname(live_path), now_target }) catch oom();
                const now_abs = abspath(a, now_joined);
                const st_run = str(pyfmt.get(j, "state"));
                const rolled = st_run != null and std.mem.eql(u8, st_run.?, "rolled_back");
                var cand: []const u8 = retired;
                if (!rolled) {
                    const old_raw = str(pyfmt.get(m, "old_link_target")) orelse "";
                    const joined = if (std.fs.path.isAbsolute(old_raw)) old_raw else std.fs.path.join(a, &.{ dirname(live_path), old_raw }) catch oom();
                    cand = abspath(a, joined);
                    const prefix = a.print(".{s}.", .{std.fs.path.basename(live_path)}) catch oom();
                    const parent_ok = sameInode(dirname(cand), dirname(live_path));
                    if (!parent_ok or !std.mem.startsWith(u8, std.fs.path.basename(cand), prefix)) {
                        p.actions.append(a, .{ .path = cand, .action = "keep", .reason = "old_link_target rejected" }) catch oom();
                        settled = false;
                        continue;
                    }
                }
                if (sameInode(now_abs, cand)) {
                    p.actions.append(a, .{ .path = cand, .action = "keep", .reason = "the live link names it" }) catch oom();
                    settled = false;
                    continue;
                }
                retired = cand;
            }
            // A landed rollback leaves state complete and the new tree at
            // the retired path. The live module still names the other tree,
            // so the reference check would not keep this one.
            if (pyfmt.truthy(pyfmt.get(j, "landed_stopped"))) {
                settled = false;
                if (std.mem.eql(u8, main_mod.lstatKind(retired), "dir"))
                    p.actions.append(a, .{ .path = retired, .action = "keep", .reason = "the run stops for intervention and keeps the landed names" }) catch oom();
                continue;
            }
            const st = str(pyfmt.get(j, "state"));
            var when: ?f64 = null;
            var why: []const u8 = "";
            if (st != null and std.mem.eql(u8, st.?, "complete")) {
                // rollbackSteps saves restoring before the swap, and restored
                // before rolled_back. An unfinished rollback has no grace
                // clock. A retired directory whose completion stamp names this
                // run is that unfinished rollback, including a journal that
                // predates the saving of restoring.
                if (unfinished) {
                    when = null;
                    why = "interrupted rollback is kept";
                } else {
                    when = num(pyfmt.get(m, "published_at"));
                    why = "previous live tree";
                }
            } else if (st != null and std.mem.eql(u8, st.?, "rolled_back")) {
                when = num(pyfmt.get(j, "rolled_back_at"));
                why = "rolled-back candidate";
            } else if (include_failed and st != null and std.mem.eql(u8, st.?, "failed") and eqlStr(pyfmt.get(m, "status"), "pending")) {
                when = num(if (pyfmt.truthy(pyfmt.get(j, "updated_at"))) pyfmt.get(j, "updated_at") else pyfmt.get(j, "created_at"));
                why = "failed candidate";
            } else {
                var b: std.ArrayList(u8) = .empty;
                pyfmt.str(&b, a, pyfmt.get(j, "state")) catch oom();
                why = a.print("state {s} is kept", .{b.items}) catch "";
            }
            // A symbolic link is not a retired tree.
            if (!std.mem.eql(u8, main_mod.lstatKind(retired), "dir")) {
                if (when == null or now - when.? < tree_grace) settled = false;
                continue;
            }
            const w = when orelse {
                p.actions.append(a, .{ .path = retired, .action = "keep", .reason = why }) catch oom();
                settled = false;
                continue;
            };
            if (referenced(c, retired, roots)) {
                p.actions.append(a, .{ .path = retired, .action = "keep", .reason = "a live module resolves inside it" }) catch oom();
                settled = false;
                continue;
            }
            const rank = ranked.get(retired);
            if (rank != null and rank.? < keep.?.value) {
                p.actions.append(a, .{ .path = retired, .action = "keep", .reason = a.print("kept by --keep {s}", .{keep.?.text}) catch oom() }) catch oom();
                settled = false;
                continue;
            }
            if (now - w < tree_grace) {
                p.actions.append(a, .{ .path = retired, .action = "keep", .reason = a.print("within grace ({s})", .{why}) catch why }) catch oom();
                settled = false;
                continue;
            }
            const log_used = checkUsageLog(c, retired, usage_log, eb_keep_logs);
            if (log_used.in_use) {
                var log_reason: []const u8 = "usage log reports paths under it";
                if (log_used.detail.len > 0) {
                    var it = std.mem.splitScalar(u8, log_used.detail, '\n');
                    const first = it.next() orelse "";
                    log_reason = a.print("{s}: {s}", .{ log_reason, first }) catch log_reason;
                }
                p.actions.append(a, .{ .path = retired, .action = "keep", .reason = log_reason }) catch oom();
                settled = false;
                continue;
            }
            const reason = if (rank == null) why else a.print("{s}, beyond --keep {s}", .{ why, keep.?.text }) catch oom();
            p.actions.append(a, .{ .path = retired, .action = "remove", .reason = reason }) catch oom();
            p.removals.append(a, .{ .mod = mi, .action = p.actions.items.len - 1 }) catch oom();
        }
        // Decide the generation only after the run is known to be unfinished.
        // A module that already records retired_removed_at is skipped above,
        // so that loop never unsettles the run on its own.
        if (unfinished) settled = false;
        if (settled) p.generation = generationAction(c, state_root, j, roots, include_failed, usage_log, eb_keep_logs);
        planned.append(a, p) catch oom();
    }
    var paths: std.ArrayList([]const u8) = .empty;
    for (planned.items) |p| {
        for (p.removals.items) |r| paths.append(a, p.actions.items[r.action].path) catch oom();
        if (p.generation) |g| if (std.mem.eql(u8, g.action, "remove")) paths.append(a, g.path) catch oom();
    }
    const used = if (check_in_use) inuse.users(a, std.heap.page_allocator, paths.items) else none: {
        const none = a.alloc(?[]const u8, paths.items.len) catch oom();
        @memset(none, null);
        break :none none;
    };
    var next: usize = 0;
    var actions: std.ArrayList(Action) = .empty;
    const dir_names = journalDirNames(a, state_root);
    if (dir_names.len != journals.len) refuse("journal list changed while it was read", .{});
    for (journals, dir_names) |j, dir_name| {
        if (eqlStr(pyfmt.get(j, "kind"), "retire")) continue;
        const rid = str(pyfmt.get(j, "run_id")) orelse "";
        if (!runIdCharset(dir_name) or !std.mem.eql(u8, rid, dir_name)) refuse("journal run id does not match its directory", .{});
    }
    for (planned.items) |*p| {
        var j = journals[p.journal];
        var changed = false;
        var settled = true;
        for (p.removals.items) |r| {
            const act = &p.actions.items[r.action];
            const user = used[next];
            next += 1;
            if (user) |why| {
                act.action = "keep";
                act.reason = a.print("in use on this node: {s}", .{why}) catch oom();
                settled = false;
                continue;
            }
            if (dry_run) continue;
            removeTree(c, act.path, dirname(act.path));
            p.mods[r.mod] = dictSet(a, p.mods[r.mod], "retired_removed_at", .{ .float = now });
            changed = true;
        }
        var generation_removed = false;
        if (p.generation) |planned_generation| {
            var g = planned_generation;
            const scanned = std.mem.eql(u8, g.action, "remove");
            const user = if (scanned) used[next] else null;
            if (scanned) next += 1;
            if (settled) {
                if (user) |why| {
                    g.action = "keep";
                    g.reason = a.print("in use on this node: {s}", .{why}) catch oom();
                } else if (scanned and !dry_run) {
                    removeTree(c, g.path, dirname(g.path));
                    generation_removed = true;
                }
                p.actions.append(a, g) catch oom();
            }
        }
        actions.appendSlice(a, p.actions.items) catch oom();
        if (generation_removed) j = dictSet(a, j, "generation_removed_at", .{ .float = now });
        if (changed or generation_removed) {
            if (changed) j = dictSet(a, j, "modules_plan", .{ .list = p.mods });
            const message = if (changed and generation_removed) "retired tree and generation removed" else if (changed) "retired tree removed" else "generation removed";
            j = dictSet(a, j, "message", Py.s(message));
            const dir_name = dir_names[p.journal];
            j = saveJournal(c, journalPath(a, state_root, dir_name), j, "journal.gc");
            journals = blk: {
                const copy = a.dupe(Py, journals) catch break :blk journals;
                copy[p.journal] = j;
                break :blk copy;
            };
        }
    }
    // Stable software directories named by retired module files: reported,
    // never deleted.
    var latest: std.StringArrayHashMapUnmanaged(f64) = .empty;
    for (journals) |j| {
        if (!eqlStr(pyfmt.get(j, "kind"), "retire") or !eqlStr(pyfmt.get(j, "state"), "retired")) continue;
        const dir = abspath(a, str(pyfmt.get(j, "software_dir")) orelse continue);
        const w = num(pyfmt.get(j, "retired_at")) orelse continue;
        const r = latest.getOrPut(a, dir) catch continue;
        r.value_ptr.* = if (r.found_existing) @max(r.value_ptr.*, w) else w;
    }
    const dirs = a.dupe([]const u8, latest.keys()) catch &.{};
    std.mem.sort([]const u8, @constCast(dirs), {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return json.pyTextLess(x, y);
        }
    }.lt);
    for (dirs) |dir| {
        const st = fsx.statAt(fsx.cwd, dir, true) catch continue;
        if (!st.isDir()) continue;
        const ready = latest.get(dir).? + grace;
        if (referenced(c, dir, roots)) {
            actions.append(a, .{ .path = dir, .action = "keep", .reason = "a live module resolves inside it" }) catch oom();
        } else if (now < ready) {
            actions.append(a, .{ .path = dir, .action = "keep", .reason = a.print("within grace (retired module); ready to remove by hand after {s}", .{gmtimeStamp(a, ready, true)}) catch "" }) catch oom();
        } else {
            actions.append(a, .{ .path = dir, .action = "manual", .reason = a.print("ready to remove by hand after {s}; gc does not delete the stable software directory", .{gmtimeStamp(a, ready, true)}) catch "" }) catch oom();
        }
    }
    if (metrics_file) |path| writeMetrics(c, path, state_root, journals);
    // The Python tool prints the actions once `collect` has released the lock.
    release(l);
    if (json_output) {
        const out = json.dumps(a, gcDocument(a, actions.items), 2, true) catch return 1;
        cli.put(1, out);
        cli.put(1, "\n");
    } else {
        for (actions.items) |act| cli.out("{s}: {s} ({s})\n", .{ act.action, act.path, act.reason });
    }
    return 0;
}

test "otherStateRoot names a recorded state root that is not the one given" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const T = struct {
        fn journal(al: Allocator, value: Py) Py {
            return .{ .dict = al.dupe(Py.Entry, &.{.{ .key = "state_root", .value = value }}) catch oom() };
        }
    };
    const root = "/apps/demo/state";
    try std.testing.expect(otherStateRoot(a, root, T.journal(a, Py.s(root))) == null);
    try std.testing.expect(otherStateRoot(a, root ++ "/", T.journal(a, Py.s("/apps/demo/./state"))) == null);
    try std.testing.expect(otherStateRoot(a, root, T.journal(a, Py.s(""))) == null);
    try std.testing.expect(otherStateRoot(a, root, T.journal(a, .null)) == null);
    try std.testing.expect(otherStateRoot(a, root, .{ .dict = &.{} }) == null);
    try std.testing.expectEqualStrings("/apps/demo/other", otherStateRoot(a, root, T.journal(a, Py.s("/apps/demo/other"))).?);
    try std.testing.expectEqualStrings(root ++ "/runs", otherStateRoot(a, root, T.journal(a, Py.s(root ++ "/runs"))).?);
}

test "runGrace uses the hours a run recorded, when they are a number at least 0" {
    const Case = struct { value: ?Py, want: f64 };
    const cases = [_]Case{
        .{ .value = .{ .float = 0 }, .want = 0 },
        .{ .value = .{ .int = 2 }, .want = 2 },
        .{ .value = .{ .float = 2.5 }, .want = 2.5 },
        .{ .value = .{ .float = -5 }, .want = 144 },
        .{ .value = .{ .int = -1 }, .want = 144 },
        .{ .value = .{ .float = std.math.nan(f64) }, .want = 144 },
        .{ .value = .{ .bool = true }, .want = 144 },
        .{ .value = Py.s("0"), .want = 144 },
        .{ .value = .null, .want = 144 },
        .{ .value = null, .want = 144 },
    };
    for (cases) |case| {
        const j: Py = if (case.value) |v| .{ .dict = &.{.{ .key = "grace_hours", .value = v }} } else .{ .dict = &.{} };
        try std.testing.expectEqual(case.want, runGrace(j, 144));
    }
}

test "finishedRun: a complete or rolled-back run, and a failed one only with include_failed" {
    const complete = [_]Py.Entry{.{ .key = "state", .value = Py.s("complete") }};
    const rolled_back = [_]Py.Entry{.{ .key = "state", .value = Py.s("rolled_back") }};
    const failed = [_]Py.Entry{.{ .key = "state", .value = Py.s("failed") }};
    const building = [_]Py.Entry{.{ .key = "state", .value = Py.s("building") }};
    try std.testing.expectEqualStrings("complete run", finishedRun(.{ .dict = &complete }, false).?);
    try std.testing.expectEqualStrings("rolled-back run", finishedRun(.{ .dict = &rolled_back }, false).?);
    try std.testing.expectEqual(@as(?[]const u8, null), finishedRun(.{ .dict = &failed }, false));
    try std.testing.expectEqualStrings("failed run", finishedRun(.{ .dict = &failed }, true).?);
    try std.testing.expectEqual(@as(?[]const u8, null), finishedRun(.{ .dict = &building }, true));
    try std.testing.expectEqual(@as(?[]const u8, null), finishedRun(.{ .dict = &.{} }, true));
}

test "metrics exclude a retired publication whose live module is missing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try a.print("/tmp/esr-metrics-{d}", .{linux.getpid()});
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    try atomic.makedirs(try a.print("{s}/generations/current", .{root}));
    try atomic.makedirs(try a.print("{s}/generations/failed", .{root}));
    try atomic.makedirs(try a.print("{s}/generations/building", .{root}));
    const live = try a.print("{s}/software/demo/1", .{root});
    try atomic.makedirs(live);
    const stamp = try a.print("{s}/.eb-staged-rebuild-complete", .{live});
    const stamp_fd = try sys.openat(fsx.cwd, stamp, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    try sys.writeAll(stamp_fd, "{\"run_id\":\"current\"}\n");
    sys.close(stamp_fd);
    const live_module = try a.print("{s}/modules/all/demo/1.lua", .{root});
    try atomic.makedirs(dirname(live_module));
    const module_fd = try sys.openat(fsx.cwd, live_module, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    try sys.writeAll(module_fd, try a.print("local root = \"{s}\"\n", .{live}));
    sys.close(module_fd);
    const current_plan = [_]Py{.{ .dict = &.{
        .{ .key = "status", .value = Py.s("published") },
        .{ .key = "live_software", .value = Py.s(live) },
        .{ .key = "live_module", .value = Py.s(live_module) },
    } }};
    const journals = [_]Py{
        .{ .dict = &.{
            .{ .key = "run_id", .value = Py.s("current") },
            .{ .key = "state", .value = Py.s("complete") },
            .{ .key = "created_at", .value = .{ .float = 700 } },
            .{ .key = "modules_plan", .value = .{ .list = &current_plan } },
        } },
        .{ .dict = &.{
            .{ .key = "run_id", .value = Py.s("failed") },
            .{ .key = "state", .value = Py.s("failed") },
            .{ .key = "created_at", .value = .{ .float = 900 } },
            .{ .key = "modules_plan", .value = .{ .list = &.{} } },
        } },
        .{ .dict = &.{
            .{ .key = "run_id", .value = Py.s("building") },
            .{ .key = "state", .value = Py.s("building") },
            .{ .key = "created_at", .value = .{ .float = 950 } },
            .{ .key = "modules_plan", .value = .{ .list = &.{} } },
        } },
    };
    const parent: common.proc.Envp = &[_:null]?[*:0]const u8{};
    const env: probe.Env = .{ .envp = parent };
    var c: Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    const body = metricsBody(&c, root, &journals, 1000);
    try std.testing.expect(std.mem.indexOf(u8, body, "eb_staged_rebuild_generations_present 3\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "eb_staged_rebuild_current_generation_age_seconds 300\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "bytes") == null);
    try sys.unlinkat(fsx.cwd, live_module, 0);
    const retired = metricsBody(&c, root, &journals, 1000);
    try std.testing.expect(std.mem.indexOf(u8, retired, "\neb_staged_rebuild_current_generation_age_seconds ") == null);
}

test "gc records its completion time after its starting time" {
    const Clock = struct {
        var calls: usize = 0;
        fn now() f64 {
            calls += 1;
            return if (calls == 1) 1000 else 2000;
        }
    };
    Clock.calls = 0;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try a.print("/tmp/esr-metrics-time-{d}", .{linux.getpid()});
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const metrics = try a.print("{s}/metrics.prom", .{root});
    const parent: common.proc.Envp = &[_:null]?[*:0]const u8{};
    const env: probe.Env = .{ .envp = parent };
    var c: Ctx = .{ .a = a, .env = env, .pause = .{ .env = env }, .now_fn = Clock.now };
    try std.testing.expectEqual(@as(u8, 0), gc(&c, root, 0, false, false, null, false, null, "eb-keep-logs", metrics, false, null, false));
    try std.testing.expectEqual(@as(usize, 2), Clock.calls);
    try std.testing.expect(std.mem.indexOf(u8, readFile(&c, metrics), "eb_staged_rebuild_last_gc_timestamp_seconds 2000\n") != null);
}

// rollbackSteps records `restoring` or `restored` while state is still
// complete. Garbage collection keeps the trees and does not run a grace clock.
test "gc keeps the hidden trees of an interrupted rollback past the publish grace" {
    const Clock = struct {
        fn now() f64 {
            return 1_000_000;
        }
    };
    const io = struct {
        fn file(path: []const u8, data: []const u8) !void {
            const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
            defer sys.close(fd);
            try sys.writeAll(fd, data);
        }
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try a.print("/tmp/esr-gc-rollback-{d}", .{linux.getpid()});
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const Tree = struct { run: []const u8, name: []const u8 };
    const trees = [_]Tree{
        .{ .run = "open", .name = "a" },
        .{ .run = "open", .name = "b" },
        .{ .run = "mid", .name = "m" },
        .{ .run = "done", .name = "d" },
    };
    for (trees) |t| try atomic.makedirs(try a.print("{s}/software/{s}/.1.{s}", .{ root, t.name, t.run }));
    for ([_][]const u8{ "open", "mid", "done" }) |run| {
        try atomic.makedirs(try a.print("{s}/generations/{s}", .{ root, run }));
        try atomic.makedirs(try a.print("{s}/runs/{s}", .{ root, run }));
    }
    const open_a = try a.print("{{\"rel\":\"a/1\",\"live_software\":\"{s}/software/a/1\",\"retired\":\"{s}/software/a/.1.open\",\"published_at\":1,\"status\":\"restoring\"}}", .{ root, root });
    const open_b = try a.print("{{\"rel\":\"b/1\",\"live_software\":\"{s}/software/b/1\",\"retired\":\"{s}/software/b/.1.open\",\"published_at\":1,\"status\":\"published\"}}", .{ root, root });
    const mid_m = try a.print("{{\"rel\":\"m/1\",\"live_software\":\"{s}/software/m/1\",\"retired\":\"{s}/software/m/.1.mid\",\"published_at\":1,\"status\":\"restored\"}}", .{ root, root });
    const done_d = try a.print("{{\"rel\":\"d/1\",\"live_software\":\"{s}/software/d/1\",\"retired\":\"{s}/software/d/.1.done\",\"published_at\":1,\"status\":\"published\"}}", .{ root, root });
    const open_body = try a.print("{{\"schema\":2,\"publication\":\"directory-swap\",\"run_id\":\"open\",\"state\":\"complete\",\"grace_hours\":144,\"modules_plan\":[{s},{s}]}}\n", .{ open_b, open_a });
    const mid_body = try a.print("{{\"schema\":2,\"publication\":\"directory-swap\",\"run_id\":\"mid\",\"state\":\"complete\",\"grace_hours\":144,\"modules_plan\":[{s}]}}\n", .{mid_m});
    const done_body = try a.print("{{\"schema\":2,\"publication\":\"directory-swap\",\"run_id\":\"done\",\"state\":\"complete\",\"grace_hours\":144,\"modules_plan\":[{s}]}}\n", .{done_d});
    try io.file(try a.print("{s}/runs/open/journal.json", .{root}), open_body);
    try io.file(try a.print("{s}/runs/mid/journal.json", .{root}), mid_body);
    try io.file(try a.print("{s}/runs/done/journal.json", .{root}), done_body);
    const parent: common.proc.Envp = &[_:null]?[*:0]const u8{};
    const env: probe.Env = .{ .envp = parent };
    var c: Ctx = .{ .a = a, .env = env, .pause = .{ .env = env }, .now_fn = Clock.now };
    // gc writes its plan on fd 1, which is the test runner's channel.
    const sink = try sys.openat(fsx.cwd, "/dev/null", .{ .ACCMODE = .WRONLY }, 0);
    const saved = linux.dup(1);
    try std.testing.expect(linux.errno(saved) == .SUCCESS);
    try std.testing.expect(linux.errno(linux.dup2(@intCast(sink), 1)) == .SUCCESS);
    defer {
        _ = linux.dup2(@intCast(saved), 1);
        _ = linux.close(@intCast(saved));
        sys.close(sink);
    }
    try std.testing.expectEqual(@as(u8, 0), gc(&c, root, 1, false, false, null, false, null, "eb-keep-logs", null, false, null, false));
    const drop = [_][]const u8{
        try a.print("{s}/software/d/.1.done", .{root}),
        try a.print("{s}/generations/done", .{root}),
    };
    const keep = [_][]const u8{
        try a.print("{s}/software/a/.1.open", .{root}),
        try a.print("{s}/software/b/.1.open", .{root}),
        try a.print("{s}/software/m/.1.mid", .{root}),
        try a.print("{s}/generations/open", .{root}),
        try a.print("{s}/generations/mid", .{root}),
    };
    for (drop) |path| try std.testing.expectEqualStrings("missing", main_mod.lstatKind(path));
    for (keep) |path| try std.testing.expectEqualStrings("dir", main_mod.lstatKind(path));
}

// State stays complete, rolled_back is unrecorded, and the module is
// restoring or restored with retired_removed_at already set. Grace 0 and
// --keep 0 must leave the generation and the hidden tree in place.
test "gc keeps the generation of an unfinished rollback when retired_removed_at is set" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try a.print("/tmp/esr-gc-removed-{d}", .{linux.getpid()});
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const live = try a.print("{s}/software/demo/1", .{root});
    const retired = try a.print("{s}/software/demo/.1.held", .{root});
    const generation = try a.print("{s}/generations/held", .{root});
    try atomic.makedirs(live);
    try atomic.makedirs(retired);
    try atomic.makedirs(generation);
    try atomic.makedirs(try a.print("{s}/runs/held", .{root}));
    try writeText(try a.print("{s}/PAYLOAD", .{retired}), "hidden\n");
    try writeText(try a.print("{s}/PAYLOAD", .{live}), "live\n");
    const body = try a.print(
        \\{{"schema":2,"run_id":"held","state":"complete","software":"{s}/software","modules_plan":[{{"rel":"demo/1","live_software":"{s}","retired":"{s}","published_at":1,"status":"restoring","retired_removed_at":2}}]}}
        \\
    , .{ root, live, retired });
    try writeText(try a.print("{s}/runs/held/journal.json", .{root}), body);
    const parent: common.proc.Envp = &[_:null]?[*:0]const u8{};
    const env: probe.Env = .{ .envp = parent };
    var c: Ctx = .{ .a = a, .env = env, .pause = .{ .env = env }, .now_fn = aliasNow };
    const sink = try sys.openat(fsx.cwd, "/dev/null", .{ .ACCMODE = .WRONLY }, 0);
    const saved = linux.dup(1);
    try std.testing.expect(linux.errno(saved) == .SUCCESS);
    try std.testing.expect(linux.errno(linux.dup2(@intCast(sink), 1)) == .SUCCESS);
    defer {
        _ = linux.dup2(@intCast(saved), 1);
        _ = linux.close(@intCast(saved));
        sys.close(sink);
    }
    const keep_none: Keep = .{ .value = 0, .text = "0" };
    try std.testing.expectEqual(@as(u8, 0), gc(&c, root, 0, false, false, null, false, null, "eb-keep-logs", null, false, keep_none, false));
    try std.testing.expectEqualStrings("dir", main_mod.lstatKind(generation));
    try std.testing.expectEqualStrings("dir", main_mod.lstatKind(retired));
    try std.testing.expectEqualStrings("hidden\n", try readText(a, try a.print("{s}/PAYLOAD", .{retired})));
}

fn aliasNow() f64 {
    return 1_000_000;
}

fn writeText(path: []const u8, data: []const u8) !void {
    const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    defer sys.close(fd);
    try sys.writeAll(fd, data);
}

fn readText(a: Allocator, path: []const u8) ![]const u8 {
    const f = try fsx.openRegular(fsx.cwd, path, false);
    defer sys.close(f.fd);
    return fsx.readAll(a, f.fd, 64);
}

/// A complete run whose retired path is a symbolic link to the live tree.
/// The sibling is a real hidden directory with no stamp. Grace 0 must
/// remove the sibling and the generation.
fn plantAlias(a: Allocator, root: []const u8, run: []const u8) !struct { live: []const u8, retired: []const u8, sibling: []const u8, generation: []const u8 } {
    const live = try a.print("{s}/software/a/1", .{root});
    const retired = try a.print("{s}/software/a/.1.{s}", .{ root, run });
    const sibling_live = try a.print("{s}/software/b/1", .{root});
    const sibling = try a.print("{s}/software/b/.1.{s}", .{ root, run });
    const generation = try a.print("{s}/generations/{s}", .{ root, run });
    try atomic.makedirs(live);
    try atomic.makedirs(sibling);
    try atomic.makedirs(generation);
    try atomic.makedirs(try a.print("{s}/runs/{s}", .{ root, run }));
    try writeText(try a.print("{s}/PAYLOAD", .{live}), "live\n");
    try writeText(try a.print("{s}/.eb-staged-rebuild-complete", .{live}), try a.print("{{\"run_id\":\"{s}\"}}\n", .{run}));
    try writeText(try a.print("{s}/PAYLOAD", .{sibling}), "old\n");
    var zt: [sys.path_max:0]u8 = undefined;
    var zl: [sys.path_max:0]u8 = undefined;
    const rc = linux.symlinkat((try sys.z(&zt, "1")).ptr, linux.AT.FDCWD, (try sys.z(&zl, retired)).ptr);
    if (linux.errno(rc) != .SUCCESS) return error.Symlink;
    const own = try a.print("{{\"rel\":\"a/1\",\"live_software\":\"{s}\",\"retired\":\"{s}\",\"published_at\":1,\"status\":\"published\"}}", .{ live, retired });
    const other = try a.print("{{\"rel\":\"b/1\",\"live_software\":\"{s}\",\"retired\":\"{s}\",\"published_at\":1,\"status\":\"published\"}}", .{ sibling_live, sibling });
    const body = try a.print("{{\"schema\":2,\"run_id\":\"{s}\",\"state\":\"complete\",\"modules_plan\":[{s},{s}]}}\n", .{ run, other, own });
    try writeText(try a.print("{s}/runs/{s}/journal.json", .{ root, run }), body);
    return .{ .live = live, .retired = retired, .sibling = sibling, .generation = generation };
}

fn quietGc(c: *Ctx, root: []const u8) !u8 {
    const sink = try sys.openat(fsx.cwd, "/dev/null", .{ .ACCMODE = .WRONLY }, 0);
    const saved = linux.dup(1);
    if (linux.errno(saved) != .SUCCESS) return error.Dup;
    if (linux.errno(linux.dup2(@intCast(sink), 1)) != .SUCCESS) return error.Dup;
    defer {
        _ = linux.dup2(@intCast(saved), 1);
        _ = linux.close(@intCast(saved));
        sys.close(sink);
    }
    return gc(c, root, 0, false, false, null, false, null, "eb-keep-logs", null, false, null, false);
}

fn expectAliasExpired(a: Allocator, live: []const u8, sibling: []const u8, generation: []const u8) !void {
    try std.testing.expectEqualStrings("missing", main_mod.lstatKind(sibling));
    try std.testing.expectEqualStrings("missing", main_mod.lstatKind(generation));
    try std.testing.expectEqualStrings("dir", main_mod.lstatKind(live));
    try std.testing.expectEqualStrings("live\n", try readText(a, try std.fs.path.join(a, &.{ live, "PAYLOAD" })));
}

test "gc does not keep hidden trees when the retired path is a symlink to the live tree" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try a.print("/tmp/esr-gc-link-{d}", .{linux.getpid()});
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const site = try plantAlias(a, root, "link");
    const parent: common.proc.Envp = &[_:null]?[*:0]const u8{};
    const env: probe.Env = .{ .envp = parent };
    var c: Ctx = .{ .a = a, .env = env, .pause = .{ .env = env }, .now_fn = aliasNow };
    try std.testing.expectEqualStrings("symlink", main_mod.lstatKind(site.retired));
    try std.testing.expectEqual(@as(u8, 0), try quietGc(&c, root));
    try expectAliasExpired(a, site.live, site.sibling, site.generation);
    try std.testing.expectEqualStrings("symlink", main_mod.lstatKind(site.retired));
}

test "makeRunDir makes runs and the run directory with mode 0700 under umask 002" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try a.print("/tmp/esr-run-dir-{d}", .{linux.getpid()});
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const previous = linux.syscall1(.umask, 0o002);
    defer _ = linux.syscall1(.umask, previous);
    const state_root = try a.print("{s}/state", .{root});
    try makeRunDir(a, state_root, "r1");
    const runs = try a.print("{s}/runs", .{state_root});
    const run_dir = try a.print("{s}/r1", .{runs});
    try std.testing.expectEqual(@as(u32, 0o700), (try fsx.statAt(fsx.cwd, runs, false)).perm());
    try std.testing.expectEqual(@as(u32, 0o700), (try fsx.statAt(fsx.cwd, run_dir, false)).perm());
    // A second call accepts the directories that are there.
    try makeRunDir(a, state_root, "r1");
    // A file at the name of the run directory is EEXIST, as for makedirs.
    sys.close(try sys.openat(fsx.cwd, try a.print("{s}/r2", .{runs}), .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644));
    try std.testing.expectError(error.Exists, makeRunDir(a, state_root, "r2"));
}

test "abspath delegates to fsx.absPath for relative and normalized paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("/opt/bin", abspath(a, "/opt/./x/../bin/"));
    var rb: [sys.path_max]u8 = undefined;
    const here = try fsx.realpath(fsx.cwd, ".", &rb);
    const expected = try std.fs.path.join(a, &.{ here, "sub/file" });
    try std.testing.expectEqualStrings(expected, abspath(a, "sub/./file"));
}

test "linksTo finds the links that resolve to a module file beside it and in each class directory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try a.print("/tmp/esr-links-{d}", .{linux.getpid()});
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const module = try a.print("{s}/modules/all/demo/1.lua", .{root});
    for ([_][]const u8{ "all/demo", "tools/demo", "lib/demo", "other" }) |d| try atomic.makedirs(try a.print("{s}/modules/{s}", .{ root, d }));
    sys.close(try sys.openat(fsx.cwd, module, .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644));
    const links = [_][2][]const u8{
        .{ module, "modules/tools/demo/1.lua" },
        .{ "../../all/demo/1.lua", "modules/lib/demo/1.lua" },
        .{ "1.lua", "modules/all/demo/default" },
        .{ "../all/demo/2.lua", "modules/tools/demo/2.lua" },
        .{ module, "modules/other/demo-1.lua" },
    };
    for (links) |l| {
        var zt: [sys.path_max:0]u8 = undefined;
        var zl: [sys.path_max:0]u8 = undefined;
        _ = try sys.call(linux.symlinkat, .{ (try sys.z(&zt, l[0])).ptr, linux.AT.FDCWD, (try sys.z(&zl, try a.print("{s}/{s}", .{ root, l[1] }))).ptr });
    }
    const found = linksTo(a, module);
    try std.testing.expectEqual(@as(usize, 3), found.len);
    for (found, [_][]const u8{ "modules/all/demo/default", "modules/lib/demo/1.lua", "modules/tools/demo/1.lua" }) |got, want| {
        try std.testing.expectEqualStrings(try a.print("{s}/{s}", .{ root, want }), got);
    }
}

test "emptyDir refuses a tree nested past its depth bound" {
    const gpa = std.testing.allocator;
    const seed: u64 = 0x5EEDC2;
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();
    const base = try @import("scratch_test.zig").alloc(gpa, "ebsr-emptydeep");
    defer gpa.free(base);
    try common.atomic.makedirs(base);

    // a chain past the bound, built with two descriptors at a time
    const beyond: u32 = empty_depth + 16;
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(gpa);
    var zb: [sys.path_max:0]u8 = undefined;
    var fd = try pathwalk.openDir(base, false);
    defer sys.close(fd);
    var depth: u32 = 0;
    while (depth < beyond) : (depth += 1) {
        const c: u8 = 'a' + @as(u8, @intCast(rand.uintLessThan(u8, 26)));
        try names.append(gpa, c);
        const nm = names.items[names.items.len - 1 ..];
        _ = try sys.call(linux.mkdirat, .{ fd, (try sys.z(&zb, nm)).ptr, @as(linux.mode_t, 0o755) });
        const sub = try fsx.openDir(fd, nm, false);
        sys.close(fd);
        fd = sub;
    }

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var c: Ctx = .{ .a = arena_state.allocator(), .env = undefined, .pause = undefined };
    const st = try fsx.statAt(fsx.cwd, base, false);
    const root = try pathwalk.openDir(base, false);
    defer sys.close(root);
    std.testing.expectError(error.TooDeep, emptyDir(&c, root, st.dev)) catch |err| {
        std.debug.print("emptyDir walk seed: {d}: gave {s}\n", .{ seed, @errorName(err) });
        return err;
    };

    // teardown by path, bottom-up with a shrinking prefix
    var full: std.ArrayList(u8) = .empty;
    defer full.deinit(gpa);
    try full.appendSlice(gpa, base);
    var k: u32 = 0;
    while (k < beyond) : (k += 1) {
        try full.append(gpa, '/');
        try full.append(gpa, names.items[k]);
    }
    var fz: [sys.path_max:0]u8 = undefined;
    while (full.items.len > base.len) {
        _ = try sys.unlinkat(fsx.cwd, try sys.z(&fz, full.items), linux.AT.REMOVEDIR);
        full.shrinkRetainingCapacity(full.items.len - 2);
    }
    _ = try sys.unlinkat(fsx.cwd, try sys.z(&fz, base), linux.AT.REMOVEDIR);
}

fn threadCount() !usize {
    const fd = try sys.openat(fsx.cwd, "/proc/self/status", .{ .ACCMODE = .RDONLY }, 0);
    defer sys.close(fd);
    var buf: [4096]u8 = undefined;
    const n = linux.read(fd, &buf, buf.len);
    if (linux.errno(n) != .SUCCESS or n == 0) return error.Status;
    const text = buf[0..n];
    const at = std.mem.indexOf(u8, text, "Threads:") orelse return error.Status;
    var rest = text[at + "Threads:".len ..];
    while (rest.len > 0 and (rest[0] == ' ' or rest[0] == '\t')) rest = rest[1..];
    const end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
    return std.fmt.parseInt(usize, rest[0..end], 10);
}

test "a failed directory flush after a generation directory is removed is reported" {
    try std.testing.expect(linux.geteuid() != 0);
    try std.testing.expectEqual(@as(usize, 1), try threadCount());
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var fused = try faultmount.mountSkipping(a, "generation", "/generations", 1);
    defer fused.stop();
    const boundary = try std.fs.path.join(a, &.{ fused.mnt, "generations" });
    const path = try std.fs.path.join(a, &.{ boundary, "r1" });
    try atomic.makedirs(path);
    const note = try std.fs.path.join(a, &.{ path, "note" });
    const fd = try sys.openat(fsx.cwd, note, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    sys.close(fd);

    var pipe: [2]linux.fd_t = undefined;
    if (linux.errno(linux.pipe2(&pipe, .{ .CLOEXEC = true })) != .SUCCESS) return error.Pipe;
    defer sys.close(pipe[0]);
    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) return error.Fork;
    if (pid_rc == 0) {
        _ = linux.dup2(pipe[1], 1);
        _ = linux.dup2(pipe[1], 2);
        _ = linux.close(pipe[0]);
        _ = linux.close(pipe[1]);
        _ = linux.close_range(3, std.math.maxInt(linux.fd_t), .{ .UNSHARE = false, .CLOEXEC = false });
        const parent: common.proc.Envp = &[_:null]?[*:0]const u8{};
        const env: probe.Env = .{ .envp = parent };
        var c: Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
        removeTree(&c, path, boundary);
        linux.exit_group(0);
    }
    _ = linux.close(pipe[1]);
    var status: i32 = 0;
    var spins: usize = 0;
    const child: linux.pid_t = @intCast(pid_rc);
    while (spins < 5_000_000) : (spins += 1) {
        const wr = linux.waitpid(child, &status, linux.W.NOHANG);
        if (wr == child) break;
        if (wr != 0) return error.Wait;
    } else {
        _ = linux.kill(child, linux.SIG.KILL);
        _ = linux.waitpid(child, &status, 0);
        return error.ChildHung;
    }
    var msg_buf: [4096]u8 = undefined;
    const n = linux.read(pipe[0], &msg_buf, msg_buf.len);
    const msg = if (linux.errno(n) == .SUCCESS) msg_buf[0..n] else "";
    const bits: u32 = @bitCast(status);
    try std.testing.expect(bits & 0x7f == 0);
    try std.testing.expectEqual(@as(u8, 2), @as(u8, @intCast((bits >> 8) & 0xff)));
    try std.testing.expect(std.mem.indexOf(u8, msg, "Input/output error") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, boundary) != null);
    try std.testing.expect(!std.mem.eql(u8, main_mod.lstatKind(path), "dir"));
}

test "gc keeps a retired tree while landed_stopped is set" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try a.print("/tmp/esr-gc-landed-{d}", .{linux.getpid()});
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const state_root = try a.print("{s}/state", .{root});
    const software = try a.print("{s}/software", .{root});
    const modules = try a.print("{s}/modules", .{root});
    const live = try a.print("{s}/demo/1", .{software});
    const retired = try a.print("{s}/demo/.1.r1", .{software});
    const module = try a.print("{s}/all/demo/1.lua", .{modules});
    try atomic.makedirs(live);
    try atomic.makedirs(retired);
    try atomic.makedirs(dirname(module));
    try atomic.makedirs(try a.print("{s}/runs/r1", .{state_root}));
    const payload = try a.print("{s}/PAYLOAD", .{retired});
    const payload_fd = try sys.openat(fsx.cwd, payload, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    try sys.writeAll(payload_fd, "new\n");
    sys.close(payload_fd);
    const module_fd = try sys.openat(fsx.cwd, module, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    try sys.writeAll(module_fd, try a.print("local root = \"{s}\"\n", .{live}));
    sys.close(module_fd);
    const journal = try a.print("{s}/runs/r1/journal.json", .{state_root});
    const body = try a.print(
        \\{{
        \\  "schema": 2,
        \\  "publication": "directory-swap",
        \\  "run_id": "r1",
        \\  "state": "complete",
        \\  "landed_stopped": true,
        \\  "state_root": "{s}",
        \\  "software": "{s}",
        \\  "modules": "{s}",
        \\  "generation_root": "{s}/generations/r1",
        \\  "backend": "installpath",
        \\  "modules_plan": [{{
        \\    "rel": "demo/1",
        \\    "live_module": "{s}",
        \\    "prepared": "{s}/runs/r1/prepared.lua",
        \\    "staged": "{s}/generations/r1/software/demo/1",
        \\    "live_software": "{s}",
        \\    "retired": "{s}",
        \\    "status": "published",
        \\    "published_at": 0
        \\  }}]
        \\}}
        \\
    , .{ state_root, software, modules, state_root, module, state_root, state_root, live, retired });
    const journal_fd = try sys.openat(fsx.cwd, journal, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    try sys.writeAll(journal_fd, body);
    sys.close(journal_fd);
    const parent: common.proc.Envp = &[_:null]?[*:0]const u8{};
    const env: probe.Env = .{ .envp = parent };
    var c: Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
    // gc writes the plan to stdout, which is the test runner's channel.
    const sink = try sys.openat(fsx.cwd, "/dev/null", .{ .ACCMODE = .WRONLY }, 0);
    const saved = linux.dup(1);
    try std.testing.expect(linux.errno(saved) == .SUCCESS);
    try std.testing.expect(linux.errno(linux.dup2(@intCast(sink), 1)) == .SUCCESS);
    defer {
        _ = linux.dup2(@intCast(saved), 1);
        _ = linux.close(@intCast(saved));
        sys.close(sink);
    }
    try std.testing.expectEqual(@as(u8, 0), gc(&c, state_root, 0, false, false, null, false, null, "eb-keep-logs", null, false, null, false));
    try std.testing.expect(std.mem.eql(u8, main_mod.lstatKind(retired), "dir"));
    const kept = pathwalk.openFile(payload, true) catch return error.NotFound;
    defer sys.close(kept.fd);
    const text = try fsx.readAll(a, kept.fd, 32);
    try std.testing.expectEqualStrings("new\n", text);
}

const Refusal = struct { status: i32, text: []const u8 };

/// The wait status and the stderr of `rollback` of run r1 in a child.
fn childRefusal(a: Allocator, state_root: []const u8, dry_run: bool) !Refusal {
    var pipe: [2]linux.fd_t = undefined;
    if (linux.errno(linux.pipe2(&pipe, .{ .CLOEXEC = true })) != .SUCCESS) return error.Pipe;
    defer sys.close(pipe[0]);
    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) return error.Fork;
    if (pid_rc == 0) {
        const null_fd = sys.openat(fsx.cwd, "/dev/null", .{ .ACCMODE = .WRONLY }, 0) catch linux.exit_group(3);
        _ = linux.dup2(null_fd, 1);
        _ = linux.dup2(pipe[1], 2);
        const parent: common.proc.Envp = &[_:null]?[*:0]const u8{};
        const env: probe.Env = .{ .envp = parent };
        var c: Ctx = .{ .a = a, .env = env, .pause = .{ .env = env } };
        linux.exit_group(rollback(&c, state_root, "r1", null, false, 0, dry_run));
    }
    sys.close(pipe[1]);
    const text = try fsx.readAll(a, pipe[0], 4096);
    var status: i32 = 0;
    while (linux.errno(linux.waitpid(@intCast(pid_rc), &status, 0)) == .INTR) {}
    return .{ .status = status, .text = text };
}

test "a retire and a forward preview refuse a run directory of mode 0555 as rollback does" {
    if (linux.geteuid() == 0) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "retire", "forward" }) |action| {
        const root = try a.print("/tmp/esr-closed-run-{d}-{s}", .{ linux.getpid(), action });
        const state_root = try a.print("{s}/state", .{root});
        const run_dir = try a.print("{s}/runs/r1", .{state_root});
        const path = try a.print("{s}/journal.json", .{run_dir});
        const module = try a.print("{s}/1.lua", .{root});
        const retired = try a.print("{s}/retired.lua", .{root});
        try atomic.makedirs(run_dir);
        var zb: [sys.path_max:0]u8 = undefined;
        defer {
            _ = linux.fchmodat(fsx.cwd, (sys.z(&zb, run_dir) catch unreachable).ptr, 0o700);
            fsx.deleteTree(a, fsx.cwd, root) catch {};
        }
        var fields: [plan_fields.len]Py.Entry = undefined;
        for (&fields, plan_fields) |*entry, field| entry.* = .{ .key = field, .value = Py.s(module) };
        const journal: Py = .{ .dict = try a.dupe(Py.Entry, &.{
            .{ .key = "schema", .value = .{ .int = 2 } },
            .{ .key = "kind", .value = Py.s(action) },
            .{ .key = "run_id", .value = Py.s("r1") },
            .{ .key = "state_root", .value = Py.s(state_root) },
            .{ .key = "software", .value = Py.s(root) },
            .{ .key = "modules", .value = Py.s(root) },
            .{ .key = "generation_root", .value = Py.s(root) },
            .{ .key = "backend", .value = Py.s("installpath") },
            .{ .key = "state", .value = Py.s(if (std.mem.eql(u8, action, "retire")) "retired" else "created") },
            .{ .key = "modules_plan", .value = .{ .list = &.{.{ .dict = &fields }} } },
            .{ .key = "module_path", .value = Py.s(module) },
            .{ .key = "retired_path", .value = Py.s(retired) },
            .{ .key = "module_hash", .value = Py.s(sha256Hex(a, "module\n")) },
        }) };
        var why: atomic.Why = .{};
        try atomic.atomicWrite(a, retired, "module\n", .{}, &why);
        try atomic.atomicWrite(a, path, try json.dumps(a, journal, 2, true), .{}, &why);
        _ = linux.fchmodat(fsx.cwd, (try sys.z(&zb, run_dir)).ptr, 0o555);

        const preview = try childRefusal(a, state_root, true);
        try std.testing.expectEqualStrings("file", main_mod.lstatKind(retired));
        const real = try childRefusal(a, state_root, false);
        const want = try a.print("eb-staged-rebuild: [Errno 13] Permission denied: '{s}'\n", .{path});
        try std.testing.expectEqualStrings(want, preview.text);
        try std.testing.expectEqualStrings(want, real.text);
        try std.testing.expectEqual(@as(i32, 2 << 8), preview.status);
        try std.testing.expectEqual(preview.status, real.status);
    }
}
