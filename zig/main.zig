//! eb-staged-rebuild: build EasyBuild software in a staged tree, then
//! exchange the complete tree with the stable live directory.
//!
//! The commands in one static binary: probe, run,
//! resume, verify, rollback, gc, retire, status, list and resolve.
//! COMPAT.md lists what differs from the earlier Python implementation.
const std = @import("std");
const oom = @import("oom.zig").oom;
const linux = std.os.linux;
const common = @import("zig_common");
const modulefile = @import("modulefile.zig");
const pyfmt = @import("pyfmt.zig");
const probe = @import("probe.zig");
const admin = @import("admin.zig");
const engine = @import("engine.zig");
const generations = @import("generations.zig");
const listsize = @import("listsize.zig");
const unfinished = @import("unfinished.zig");
const build_options = @import("build_options");
const pathwalk = @import("pathwalk.zig");
const forward_mod = @import("forward.zig");
const abicmd = @import("abicmd.zig");

const sys = common.sys;
const fsx = common.fsx;
const json = common.json;
const cli = common.cli;
const argparse = common.argparse;
const Allocator = std.mem.Allocator;
const Py = json.Py;

/// The version build.zig.zon gives; --version prints it.
pub const version = build_options.version;
const prog = "eb-staged-rebuild";

/// What --version prints. Python prints the first two words; the parenthetical
/// is the build, and tests/differential.sh checks the prefix.
const version_text = cli.versionLine(prog, version, build_options.commit);

const top_usage =
    \\usage: eb-staged-rebuild [-h] [--version]
    \\                         {probe,run,resume,verify,rollback,gc,retire,forward,abi,status,list,resolve} ...
    \\
;

const top_help = top_usage ++
    \\
    \\Build EasyBuild software in a staged tree, then exchange the complete tree
    \\with the stable live directory.
    \\
    \\positional arguments:
    \\  {probe,run,resume,verify,rollback,gc,retire,forward,abi,status,list,resolve}
    \\    probe               report bwrap, user namespaces, RENAME_EXCHANGE, and
    \\                        EasyBuild
    \\    run                 build and atomically swap a staged tree
    \\    resume              continue a run after a crash
    \\    verify              check a built run's stage before it is published
    \\    rollback            switch back to the previous generation or a named one,
    \\                        or put a retired module file back
    \\    gc                  remove hidden retired siblings after the grace period
    \\    retire              move a module file out of the module tree after its
    \\                        package is published elsewhere
    \\    forward             make a stable install path a link to another stack's
    \\                        tree, take it back, or retarget it
    \\    abi                 compare the interface of two provider trees or two
    \\                        shared libraries
    \\    status              show run journals
    \\    list                show each install path's live tree and the generations
    \\                        kept beside it
    \\    resolve             print the install path a module file names
    \\
    \\options:
    \\  -h, --help            show this help message and exit
    \\  --version             show program's version number and exit
    \\
;

const probe_usage =
    \\usage: eb-staged-rebuild probe [-h] [--path PATH] [--no-create] [--eb EB]
    \\                               [--require-eb] [--json]
    \\
;
const probe_help = probe_usage ++
    \\
    \\options:
    \\  -h, --help    show this help message and exit
    \\  --path PATH   directory on the filesystem to probe (default: .)
    \\  --no-create   refuse when --path does not exist instead of creating it for
    \\                the probe
    \\  --eb EB
    \\  --require-eb  refuse when the EasyBuild command is not available
    \\  --json
    \\
;
const status_usage = "usage: eb-staged-rebuild status [-h] --state-root STATE_ROOT [--json] [run_id]\n";
/// argparse wraps this once --state-root has a default; the required form above stays one line.
const status_usage_default =
    \\usage: eb-staged-rebuild status [-h] [--state-root STATE_ROOT] [--json]
    \\                                [run_id]
    \\
;
const status_options =
    \\
    \\positional arguments:
    \\  run_id
    \\
    \\options:
    \\  -h, --help            show this help message and exit
    \\  --state-root STATE_ROOT
    \\  --json                print one JSON document
    \\
;
const status_help = status_usage ++ status_options;
const status_help_default = status_usage_default ++ status_options;
/// argparse 3.14 starts the positionals on a new line once the usage wraps.
const status_usage_unfinished =
    \\usage: eb-staged-rebuild status [-h] --state-root STATE_ROOT [--unfinished]
    \\                                [--json]
    \\                                [run_id]
    \\
;
const status_help_unfinished = status_usage_unfinished ++
    \\
    \\positional arguments:
    \\  run_id
    \\
    \\options:
    \\  -h, --help            show this help message and exit
    \\  --state-root STATE_ROOT
    \\  --unfinished          list only the runs that still need an operator
    \\  --json                print one JSON document
    \\
;

/// True when `arg` is `--unfinished`, with or without `=VALUE`.
/// A prefix of it is not: `status --u` stays an unrecognized argument.
fn unfinishedOption(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--unfinished") or std.mem.startsWith(u8, arg, "--unfinished=");
}

/// True when a `status` invocation names `--unfinished`.
/// The token after `--state-root` or a prefix of it is its value, and
/// nothing after `--` is an option.
/// Any other `status` invocation keeps the usage and the options it has.
fn statusAsksUnfinished(args: []const []const u8) bool {
    if (args.len == 0 or !std.mem.eql(u8, args[0], "status")) return false;
    var value = false;
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--")) break;
        if (value) {
            value = false;
            continue;
        }
        if (stateRootOption(arg)) {
            value = true;
            continue;
        }
        if (unfinishedOption(arg)) return true;
    }
    return false;
}
const list_usage_plain = "usage: eb-staged-rebuild list [-h] --state-root STATE_ROOT\n";
const list_help_plain = list_usage_plain ++
    \\
    \\options:
    \\  -h, --help            show this help message and exit
    \\  --state-root STATE_ROOT
    \\
;
const list_usage =
    \\usage: eb-staged-rebuild list [-h] --state-root STATE_ROOT [--unpublished]
    \\                              [--json]
    \\
;
const list_help = list_usage ++
    \\
    \\options:
    \\  -h, --help            show this help message and exit
    \\  --state-root STATE_ROOT
    \\  --unpublished         list each generation that was never published
    \\  --json                print that listing as one JSON document
    \\
;

/// Help and `--unpublished` use the new usage, and so does a unique prefix of
/// `--help` or `--unpublished`: argparse accepts the prefix as that option.
/// Any other `list` invocation keeps the usage develop prints, so
/// `--json` without `--unpublished` or `--size` stays an unrecognized argument.
/// A following token of `--state-root` is its value, and so is the token
/// after a unique prefix of that option: argparse accepts the prefix as
/// `--state-root`. `-h`, `--help` and `--unpublished` in that position are
/// not parsed as options: argparse reports a missing value, and that error
/// keeps the usage develop prints.
fn listShowsNewOptions(args: []const []const u8) bool {
    var seen_list = false;
    var value = false;
    for (args) |arg| {
        if (!seen_list) {
            if (std.mem.eql(u8, arg, "list")) seen_list = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) break;
        if (value) {
            value = false;
            continue;
        }
        if (stateRootOption(arg)) {
            value = true;
            continue;
        }
        if (newListOption(arg)) return true;
    }
    return false;
}

/// True when argparse reads `arg` as `-h`, `--help` or `--unpublished`.
/// A unique prefix of `--help` or `--unpublished` counts: on the new `list`
/// options, `h` starts only `help` and `u` starts only `unpublished`.
fn newListOption(arg: []const u8) bool {
    if (std.mem.eql(u8, arg, "-h")) return true;
    if (!std.mem.startsWith(u8, arg, "--") or std.mem.indexOfScalar(u8, arg, '=') != null) return false;
    const name = arg[2..];
    if (name.len == 0) return false;
    return std.mem.startsWith(u8, "help", name) or std.mem.startsWith(u8, "unpublished", name);
}

/// True when argparse reads `arg` as `--state-root` and takes the next token
/// as its value. A unique prefix counts, including `--s`.
/// `--si` is not a prefix of `state-root`, and `--help` is not one.
/// `--state-root=VALUE` already holds the value, so the next token is not one.
fn stateRootOption(arg: []const u8) bool {
    if (!std.mem.startsWith(u8, arg, "--") or std.mem.indexOfScalar(u8, arg, '=') != null) return false;
    const name = arg[2..];
    if (name.len == 0 or std.mem.startsWith(u8, "help", name)) return false;
    return std.mem.startsWith(u8, "state-root", name);
}
const list_usage_size =
    \\usage: eb-staged-rebuild list [-h] --state-root STATE_ROOT [--unpublished]
    \\                              [--size] [--json]
    \\
;
const list_help_size = list_usage_size ++
    \\
    \\options:
    \\  -h, --help            show this help message and exit
    \\  --state-root STATE_ROOT
    \\  --unpublished         list each generation that was never published
    \\  --size                print the bytes each listed install occupies
    \\  --json                print that listing as one JSON document
    \\
;

/// True when `arg` names `--size`.
/// `--size`, `--siz` and `--si`, with or without `=VALUE`, name it.
/// `--s` does not: it stays a prefix of `--state-root`.
fn sizeOption(arg: []const u8) bool {
    if (!std.mem.startsWith(u8, arg, "--")) return false;
    const body = arg[2..];
    const name = body[0 .. std.mem.indexOfScalar(u8, body, '=') orelse body.len];
    return name.len >= 2 and std.mem.startsWith(u8, "size", name);
}

/// True when a `list` invocation names `--size`.
/// The token after `--state-root` or a prefix of it is its value, and
/// nothing after `--` is an option.
/// Any other `list` invocation keeps the usage and the options develop has.
fn listAsksSize(args: []const []const u8) bool {
    var seen_list = false;
    var value = false;
    for (args) |arg| {
        if (!seen_list) {
            if (std.mem.eql(u8, arg, "list")) seen_list = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) break;
        if (value) {
            value = false;
            continue;
        }
        if (stateRootOption(arg)) {
            value = true;
            continue;
        }
        if (sizeOption(arg)) return true;
    }
    return false;
}

/// `args` with each `--s` and `--s=VALUE` of `list` spelled as `--state-root`,
/// so `--s` keeps naming `--state-root` beside `--size`.
fn keepShortStateRoot(a: Allocator, args: []const []const u8) []const []const u8 {
    const out = a.dupe([]const u8, args) catch oom();
    var seen_list = false;
    var value = false;
    for (out) |*arg| {
        if (!seen_list) {
            if (std.mem.eql(u8, arg.*, "list")) seen_list = true;
            continue;
        }
        if (std.mem.eql(u8, arg.*, "--")) break;
        if (value) {
            value = false;
            continue;
        }
        if (std.mem.eql(u8, arg.*, "--s")) {
            arg.* = "--state-root";
        } else if (std.mem.startsWith(u8, arg.*, "--s=")) {
            arg.* = std.mem.concat(a, u8, &.{ "--state-root", arg.*[3..] }) catch oom();
        }
        if (stateRootOption(arg.*)) value = true;
    }
    return out;
}

const resolve_usage = "usage: eb-staged-rebuild resolve [-h] module\n";
const resolve_help = resolve_usage ++
    \\
    \\positional arguments:
    \\  module
    \\
    \\options:
    \\  -h, --help  show this help message and exit
    \\
;

/// "eb-staged-rebuild: MESSAGE" on stderr, status 2: a refusal or an OSError.
pub fn refuse(comptime f: []const u8, args: anytype) noreturn {
    cli.err(prog ++ ": " ++ f ++ "\n", args);
    std.process.exit(2);
}

fn quoted(gpa: Allocator, s: []const u8) Allocator.Error![]u8 {
    return argparse.reprToken(gpa, s);
}

/// --grace-hours: Python float(), then a number of hours, 0 or more.
fn validateGrace(gpa: Allocator, raw: []const u8) Allocator.Error!argparse.ValidationResult {
    const t = std.mem.trim(u8, raw, " \t\n\r\x0b\x0c");
    const hours = std.fmt.parseFloat(f64, t) catch {
        const q = try quoted(gpa, raw);
        defer gpa.free(q);
        return .{ .err = try std.fmt.allocPrint(gpa, "invalid float value: {s}", .{q}) };
    };
    if (!isHours(hours)) {
        const q = try quoted(gpa, raw);
        defer gpa.free(q);
        return .{ .err = try std.fmt.allocPrint(gpa, "not a number of hours, 0 or more: {s}", .{q}) };
    }
    return .ok;
}

/// --lock-timeout: a finite float. nan and infinity are rejected, negatives are not.
fn validateLock(gpa: Allocator, raw: []const u8) Allocator.Error!argparse.ValidationResult {
    _ = parseLockTimeout(raw) catch |err| switch (err) {
        error.InvalidFloat => {
            const q = try quoted(gpa, raw);
            defer gpa.free(q);
            return .{ .err = try std.fmt.allocPrint(gpa, "invalid float value: {s}", .{q}) };
        },
        error.NotFinite => return .{ .err = try gpa.dupe(u8, "--lock-timeout is not a finite number") },
    };
    return .ok;
}

/// --min-free-bytes: a Python-looking integer, 0 or more, within u128.
fn validateBytes(gpa: Allocator, raw: []const u8) Allocator.Error!argparse.ValidationResult {
    _ = parseBytes(raw) catch |err| switch (err) {
        error.NotAnInteger => {
            const q = try quoted(gpa, raw);
            defer gpa.free(q);
            return .{ .err = try std.fmt.allocPrint(gpa, "invalid integer value: {s}", .{q}) };
        },
        error.BelowZero => {
            const q = try quoted(gpa, raw);
            defer gpa.free(q);
            return .{ .err = try std.fmt.allocPrint(gpa, "not a number of bytes, 0 or more: {s}", .{q}) };
        },
    };
    return .ok;
}

const grace_opt: argparse.OptionSpec = .{ .name = "grace-hours", .kind = .value, .validate = validateGrace };
const lock_opt: argparse.OptionSpec = .{ .name = "lock-timeout", .kind = .value, .validate = validateLock };
const bytes_opt: argparse.OptionSpec = .{ .name = "min-free-bytes", .kind = .value, .validate = validateBytes };
const module_opt: argparse.OptionSpec = .{ .name = "module", .kind = .append };
const backend_opt: argparse.OptionSpec = .{ .name = "backend", .kind = .value, .choices = &backends };

fn stateOpt(has_default: bool) argparse.OptionSpec {
    return .{
        .name = "state-root",
        .kind = .value,
        .required = !has_default,
        .has_default = has_default,
    };
}

// ---- resolve -----------------------------------------------------------

/// lstat_kind: missing, symlink, dir, file or other. A path that fits in
/// one system call is classified by that call, and any error is missing.
/// A longer path is classified from its parent descriptor. On that longer
/// path, a component that cannot be classified is refused and is never
/// reported as missing.
pub fn lstatKind(path: []const u8) []const u8 {
    if (path.len < sys.path_max) {
        const st = fsx.statAtFlags(fsx.cwd, path, linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT | linux.AT.STATX_DONT_SYNC, fsx.type_statx_mask) catch return "missing";
        if (st.isLink()) return "symlink";
        if (st.isDir()) return "dir";
        if (st.isReg()) return "file";
        return "other";
    }
    switch (pathwalk.classify(path)) {
        .kind => |k| return switch (k) {
            .missing => "missing",
            .symlink => "symlink",
            .dir => "dir",
            .file => "file",
            .other => "other",
        },
        .failed => |f| refuse("{s} cannot be classified: {s}", .{ f.here, osError(std.heap.page_allocator, f.err, f.here) }),
    }
}

/// generation_complete: a real directory with a `PAYLOAD` file, a
/// `.eb-staged-rebuild-complete` file, or an easybuild/*.eb file.
fn generationComplete(a: Allocator, path: []const u8) bool {
    if (!std.mem.eql(u8, lstatKind(path), "dir")) return false;
    for ([_][]const u8{ "PAYLOAD", ".eb-staged-rebuild-complete" }) |n| {
        const p = std.fs.path.join(a, &.{ path, n }) catch return false;
        if (std.mem.eql(u8, lstatKind(p), "file")) return true;
    }
    const meta = std.fs.path.join(a, &.{ path, "easybuild" }) catch return false;
    if (!std.mem.eql(u8, lstatKind(meta), "dir")) return false;
    const fd = pathwalk.openDir(meta, false) catch return false;
    defer sys.close(fd);
    var dir_buf: [64 * 1024]u8 align(8) = undefined;
    var it = fsx.DirIter.initBorrowed(fd, &dir_buf);
    while (it.next() catch return false) |e| {
        if (!std.mem.endsWith(u8, e.name, ".eb")) continue;
        const p = std.fs.path.join(a, &.{ meta, e.name }) catch continue;
        if (std.mem.eql(u8, lstatKind(p), "file")) return true;
    }
    return false;
}

/// Python's str() of an errno with a filename: "[Errno N] text: 'path'",
/// the path as repr() gives it.
pub fn errnoPath(a: Allocator, err: linux.E, path: []const u8) []const u8 {
    return common.pytext.osErrorErrno(a, err, path) catch oom();
}

/// Python's str() of an OSError with a filename. Other errors are named.
pub fn osError(a: Allocator, err: anyerror, path: []const u8) []const u8 {
    return common.pytext.osError(a, err, path) catch oom();
}

fn cmdResolve(a: Allocator, sub: *const argparse.Parsed) u8 {
    const path = sub.positional(0).?;
    const kind = lstatKind(path);
    var described: std.ArrayList(Py.Entry) = .empty;
    described.append(a, .{ .key = "path", .value = Py.s(path) }) catch oom();
    described.append(a, .{ .key = "kind", .value = Py.s(kind) }) catch oom();
    var complete = false;
    if (!std.mem.eql(u8, kind, "file")) {
        described.append(a, .{ .key = "complete", .value = .{ .bool = false } }) catch oom();
        described.append(a, .{ .key = "root", .value = .null }) catch oom();
    } else {
        // Opened as Python's open() does: following a link, which lstat
        // above has already ruled out.
        const f = pathwalk.openFile(path, true) catch |err| refuse("{s}", .{osError(a, err, path)});
        defer sys.close(f.fd);
        const data = fsx.readAll(a, f.fd, 64 << 20) catch |err| refuse("{s}", .{osError(a, err, path)});
        if (!std.unicode.utf8ValidateSlice(data)) refuse("{s} is not UTF-8 text", .{path});
        const root = modulefile.parseRoot(data);
        complete = root != null and root.?.path.len > 0 and generationComplete(a, root.?.path);
        described.append(a, .{ .key = "syntax", .value = if (root) |r| Py.s(@tagName(r.syntax)) else .null }) catch oom();
        described.append(a, .{ .key = "root", .value = if (root) |r| Py.s(r.path) else .null }) catch oom();
        described.append(a, .{ .key = "root_kind", .value = if (root) |r| (if (r.path.len > 0) Py.s(lstatKind(r.path)) else .null) else .null }) catch oom();
        described.append(a, .{ .key = "complete", .value = .{ .bool = complete } }) catch oom();
        if (root == null) described.append(a, .{ .key = "error", .value = Py.s("module file has no root assignment") }) catch oom();
    }
    const out = json.dumps(a, .{ .dict = described.items }, 2, true) catch return 1;
    cli.put(1, out);
    cli.put(1, "\n");
    return if (std.mem.eql(u8, kind, "file") and complete) 0 else 1;
}

// ---- status ------------------------------------------------------------

const schema = 2;
const ledger_schema = 4;

fn needsIntervention(comptime f: []const u8, args: anytype) noreturn {
    refuse(f, args);
}

/// load_journal with its schema checks.
pub fn loadJournal(a: Allocator, path: []const u8) Py {
    const f = pathwalk.openFile(path, false) catch |err| needsIntervention("journal cannot be read: {s}: {s}", .{ path, osError(a, err, path) });
    defer sys.close(f.fd);
    return loadJournalFd(a, f.fd, path);
}

/// loadJournal of the open journal `fd`; `path` is the name the messages
/// give it. The caller closes `fd`.
pub fn loadJournalFd(a: Allocator, fd: sys.fd_t, path: []const u8) Py {
    const data = fsx.readAll(a, fd, 256 << 20) catch |err| needsIntervention("journal cannot be read: {s}: {s}", .{ path, osError(a, err, path) });
    if (!std.unicode.utf8ValidateSlice(data)) needsIntervention("journal cannot be read: {s}: not UTF-8 text", .{path});
    const parsed = json.parse(a, data) catch needsIntervention("journal cannot be read: {s}: not valid JSON", .{path});
    const j = json.toPy(a, parsed) catch needsIntervention("journal cannot be read: {s}: not valid JSON", .{path});
    if (j != .dict) needsIntervention("journal is not a JSON object: {s}", .{path});
    const sch = pyfmt.get(j, "schema");
    const sch_int: ?i64 = if (sch) |s| switch (s) {
        .int => |n| n,
        .bool => |b| @intFromBool(b),
        .float => |x| if (x == @floor(x) and @abs(x) < 1e15) @intFromFloat(x) else null,
        else => null,
    } else null;
    if (sch_int == 1 or sch_int == 3) {
        needsIntervention("journal schema {d} is a generation-pointer record{s}; this program publishes by directory swap and will not apply it", .{ sch_int.?, if (sch_int == 3) " and carries that line's ledger policy" else "" });
    }
    var shown: std.ArrayList(u8) = .empty;
    pyfmt.repr(&shown, a, sch orelse .null) catch oom();
    if (sch_int == ledger_schema) {
        const publ = pyfmt.get(j, "publication");
        const is_swap = publ != null and publ.? == .str and std.mem.eql(u8, publ.?.str, "directory-swap");
        const lp = pyfmt.get(j, "ledger_policy");
        if (!is_swap or lp == null or lp.? != .dict) needsIntervention("schema 4 journal is not a frozen directory-swap ledger record", .{});
    } else if (sch_int != schema) {
        needsIntervention("journal schema {s} is not {d} or {d}", .{ shown.items, schema, ledger_schema });
    }
    requireDirectorySwap(a, j);
    return j;
}

/// _require_directory_swap: a journal records a directory swap: its
/// publication, when set, is directory-swap, and every module it plans has
/// a live and a retired tree. A retire journal passes.
pub fn requireDirectorySwap(a: Allocator, j: Py) void {
    if (pyfmt.get(j, "publication")) |p| {
        const ok = p == .null or (p == .str and std.mem.eql(u8, p.str, "directory-swap"));
        if (!ok) {
            var shown: std.ArrayList(u8) = .empty;
            pyfmt.repr(&shown, a, p) catch oom();
            needsIntervention("journal publication {s} is not a directory swap", .{shown.items});
        }
    }
    if (pyfmt.get(j, "kind")) |k| if (k == .str and std.mem.eql(u8, k.str, "retire")) return;
    const plan = pyfmt.get(j, "modules_plan");
    if (!pyfmt.truthy(plan)) return;
    const items = switch (plan.?) {
        .list => |l| l,
        else => needsIntervention("journal modules_plan is not a list", .{}),
    };
    for (items) |m| {
        if (m != .dict) needsIntervention("journal modules_plan entry is not an object", .{});
        // A missing key is a generation-pointer plan. An empty or non-string
        // value is "does not record FIELD", which checkRunJournal names.
        if (pyfmt.get(m, "live_software") == null or pyfmt.get(m, "retired") == null)
            needsIntervention("journal does not record a directory swap; a generation-pointer plan is not applied", .{});
    }
}

fn typeError(msg: []const u8) noreturn {
    cli.err("Traceback: TypeError: {s}\n", .{msg});
    std.process.exit(1);
}

fn lessName(_: void, x: []const u8, y: []const u8) bool {
    return json.pyTextLess(x, y);
}

/// list_journals: the journals under the state root's runs directory, in
/// name order; an entry without a regular journal.json is left out.
pub fn listJournals(a: Allocator, state_root: []const u8) []const Py {
    return journalsOf(a, journalsUnder(a, state_root, .plain));
}

/// A journal with the name of the run directory that holds it.
pub const Listed = struct { run: []const u8, journal: Py };

/// The journals listJournals returns, each with its run directory's name,
/// after the owner and mode checks of runJournals on every run directory and
/// journal. The fields of a journal are not judged: a command that acts on
/// one journal of the list passes that one to admin.checkRunJournal with its
/// `run`, so a journal of another kind or an older layout does not stop it.
pub fn ownedJournals(a: Allocator, state_root: []const u8) []const Listed {
    return journalsUnder(a, state_root, .owned);
}

/// run_journals: the journals listJournals returns, each checked as
/// admin.loadRunJournal checks one. A command that chooses among the runs
/// refuses them all if one names another run or state root or lacks a
/// field, before it chooses.
pub fn runJournals(a: Allocator, state_root: []const u8) []const Py {
    return journalsOf(a, journalsUnder(a, state_root, .checked));
}

fn journalsOf(a: Allocator, listed: []const Listed) []const Py {
    const out = a.alloc(Py, listed.len) catch oom();
    for (listed, out) |l, *o| o.* = l.journal;
    return out;
}

const JournalCheck = enum { plain, owned, checked };

fn journalsUnder(a: Allocator, state_root: []const u8, check: JournalCheck) []const Listed {
    var found: std.ArrayList(Listed) = .empty;
    const runs = std.fs.path.join(a, &.{ state_root, "runs" }) catch oom();
    const fd = pathwalk.openDir(runs, false) catch |err| switch (err) {
        // A missing runs directory, or a file where that directory would be,
        // is an empty list. An unreadable directory is still a refusal.
        error.NotFound, error.NotDir => return &.{},
        else => refuse("{s}", .{osError(a, err, runs)}),
    };
    defer sys.close(fd);
    var names: std.ArrayList([]const u8) = .empty;
    var dir_buf: [64 * 1024]u8 align(8) = undefined;
    var it = fsx.DirIter.initBorrowed(fd, &dir_buf);
    while (it.next() catch |err| refuse("{s}", .{osError(a, err, runs)})) |e| {
        if (e.name.len == 0 or std.mem.eql(u8, e.name, ".") or std.mem.eql(u8, e.name, "..")) continue;
        const st = fsx.statAtFlags(fd, e.name, linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT | linux.AT.STATX_DONT_SYNC, fsx.type_statx_mask) catch |err| refuse("{s}", .{osError(a, err, runs)});
        if (st.isLink() or !st.isDir()) continue;
        names.append(a, a.dupe(u8, e.name) catch oom()) catch oom();
    }
    std.mem.sort([]const u8, names.items, {}, lessName);
    for (names.items) |n| {
        const run_fd = sys.openat(fd, n, .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0) catch |err| refuse("{s}", .{osError(a, err, n)});
        defer sys.close(run_fd);
        const opened = fsx.openRegularNoAtime(run_fd, "journal.json", false) catch |err| switch (err) {
            error.NotFound => continue,
            else => refuse("{s}", .{osError(a, err, n)}),
        };
        defer sys.close(opened.fd);
        if (!opened.stat.isReg()) continue;
        const p = std.fs.path.join(a, &.{ runs, n, "journal.json" }) catch oom();
        if (check != .plain) {
            const dir_st = fsx.fstat(run_fd) catch |err| refuse("{s}", .{osError(a, err, n)});
            const euid = linux.geteuid();
            if (dir_st.uid != euid)
                refuse("run directory {s} belongs to uid {d}, not to uid {d}, which runs this command; it is not read", .{ std.fs.path.dirname(p).?, dir_st.uid, euid });
            if (dir_st.perm() & 0o022 != 0)
                refuse("run directory {s} has mode {o:0>4}, which lets group or others write it; it is not read. Check it, then remove that access with chmod go-w", .{ std.fs.path.dirname(p).?, dir_st.perm() });
            if (opened.stat.uid != euid)
                refuse("journal {s} belongs to uid {d}, not to uid {d}, which runs this command; it is not read", .{ p, opened.stat.uid, euid });
            if (opened.stat.perm() & 0o022 != 0)
                refuse("journal {s} has mode {o:0>4}, which lets group or others write it; it is not read. Check it, then remove that access with chmod go-w", .{ p, opened.stat.perm() });
        }
        const j = loadJournalFd(a, opened.fd, p);
        if (check == .checked) admin.checkRunJournal(a, state_root, n, j);
        found.append(a, .{ .run = n, .journal = j }) catch oom();
    }
    return found.items;
}

fn line(a: Allocator, buf: *std.ArrayList(u8)) void {
    buf.append(a, '\n') catch oom();
    cli.put(1, buf.items);
    buf.clearRetainingCapacity();
}

fn fieldOrNull(v: Py, k: []const u8) Py {
    return pyfmt.get(v, k) orelse .null;
}

fn statusModule(a: Allocator, m: Py) Py {
    if (m != .dict) typeError("a modules_plan entry is not an object");
    var row: std.ArrayList(Py.Entry) = .empty;
    inline for ([_][]const u8{ "live_software", "rel", "retired", "status" }) |k| {
        row.append(a, .{ .key = k, .value = fieldOrNull(m, k) }) catch oom();
    }
    return .{ .dict = row.items };
}

/// The fields status prints, as the JSON document: one object per journal.
/// A missing kind is "rebuild". An empty list is a document, not "no runs".
fn statusDocument(a: Allocator, journals: []const Py) Py {
    var runs: std.ArrayList(Py) = .empty;
    for (journals) |j| {
        const kind = pyfmt.get(j, "kind");
        if (kind != null and kind.? == .str and std.mem.eql(u8, kind.?.str, "retire")) {
            var row: std.ArrayList(Py.Entry) = .empty;
            row.append(a, .{ .key = "kind", .value = Py.s("retire") }) catch oom();
            row.append(a, .{ .key = "module_path", .value = fieldOrNull(j, "module_path") }) catch oom();
            row.append(a, .{ .key = "run_id", .value = fieldOrNull(j, "run_id") }) catch oom();
            row.append(a, .{ .key = "software_dir", .value = fieldOrNull(j, "software_dir") }) catch oom();
            row.append(a, .{ .key = "state", .value = fieldOrNull(j, "state") }) catch oom();
            runs.append(a, .{ .dict = row.items }) catch oom();
            continue;
        }
        if (kind != null and kind.? == .str and std.mem.eql(u8, kind.?.str, "forward")) {
            runs.append(a, forward_mod.statusRow(a, j)) catch oom();
            continue;
        }
        const plan = pyfmt.get(j, "modules_plan");
        const mods: []const Py = if (pyfmt.truthy(plan)) switch (plan.?) {
            .list => |l| l,
            else => typeError("modules_plan is not a list"),
        } else &.{};
        var rows: std.ArrayList(Py) = .empty;
        var published: i64 = 0;
        for (mods) |m| {
            if (pyfmt.get(m, "status")) |s| {
                if (s == .str and std.mem.eql(u8, s.str, "published")) published += 1;
            }
            rows.append(a, statusModule(a, m)) catch oom();
        }
        var row: std.ArrayList(Py.Entry) = .empty;
        row.append(a, .{ .key = "backend", .value = fieldOrNull(j, "backend") }) catch oom();
        row.append(a, .{ .key = "kind", .value = if (pyfmt.truthy(kind)) kind.? else Py.s("rebuild") }) catch oom();
        row.append(a, .{ .key = "message", .value = fieldOrNull(j, "message") }) catch oom();
        row.append(a, .{ .key = "modules", .value = .{ .list = rows.items } }) catch oom();
        row.append(a, .{ .key = "modules_published", .value = .{ .int = published } }) catch oom();
        row.append(a, .{ .key = "modules_total", .value = .{ .int = @intCast(mods.len) } }) catch oom();
        row.append(a, .{ .key = "run_id", .value = fieldOrNull(j, "run_id") }) catch oom();
        row.append(a, .{ .key = "state", .value = fieldOrNull(j, "state") }) catch oom();
        runs.append(a, .{ .dict = row.items }) catch oom();
    }
    var top: std.ArrayList(Py.Entry) = .empty;
    top.append(a, .{ .key = "runs", .value = .{ .list = runs.items } }) catch oom();
    return .{ .dict = top.items };
}

fn cmdStatus(a: Allocator, sub: *const argparse.Parsed, env: probe.Env) u8 {
    const sr = StateRoot.of(env, status_usage, status_help);
    const state_root = nonEmpty(sub.value("state-root")) orelse sr.default orelse refuse("--state-root is required", .{});
    if (sub.seen("unfinished")) return cmdStatusUnfinished(a, sub, env, state_root);
    var journals = listJournals(a, state_root);
    if (sub.positional(0)) |want| {
        var keep: std.ArrayList(Py) = .empty;
        for (journals) |j| if (pyfmt.get(j, "run_id")) |r| if (r == .str and std.mem.eql(u8, r.str, want)) keep.append(a, j) catch oom();
        journals = keep.items;
        if (journals.len == 0) refuse("no journal for {s}", .{want});
    }
    if (sub.seen("json")) {
        const out = json.dumps(a, statusDocument(a, journals), 2, true) catch return 1;
        cli.put(1, out);
        cli.put(1, "\n");
        return 0;
    }
    if (journals.len == 0) {
        cli.put(1, "no runs\n");
        return 0;
    }
    var b: std.ArrayList(u8) = .empty;
    for (journals) |j| statusJournal(a, &b, j);
    return 0;
}

/// The lines status prints for one journal.
fn statusJournal(a: Allocator, buf: *std.ArrayList(u8), j: Py) void {
    const kind = pyfmt.get(j, "kind");
    if (kind != null and kind.? == .str and std.mem.eql(u8, kind.?.str, "retire")) {
        pyfmt.str(buf, a, pyfmt.get(j, "run_id")) catch oom();
        buf.appendSlice(a, "  ") catch oom();
        pyfmt.str(buf, a, pyfmt.get(j, "state")) catch oom();
        buf.appendSlice(a, "  retire  ") catch oom();
        pyfmt.str(buf, a, pyfmt.get(j, "module_path")) catch oom();
        line(a, buf);
        buf.appendSlice(a, "  software directory ") catch oom();
        pyfmt.str(buf, a, pyfmt.get(j, "software_dir")) catch oom();
        line(a, buf);
        return;
    }
    if (kind != null and kind.? == .str and std.mem.eql(u8, kind.?.str, "forward")) {
        cli.put(1, forward_mod.statusText(a, j));
        return;
    }
    const plan = pyfmt.get(j, "modules_plan");
    const mods: []const Py = if (pyfmt.truthy(plan)) switch (plan.?) {
        .list => |l| l,
        else => typeError("modules_plan is not a list"),
    } else &.{};
    var published: usize = 0;
    for (mods) |m| {
        if (m != .dict) typeError("a modules_plan entry is not an object");
        if (pyfmt.get(m, "status")) |s| if (s == .str and std.mem.eql(u8, s.str, "published")) {
            published += 1;
        };
    }
    pyfmt.str(buf, a, pyfmt.get(j, "run_id")) catch oom();
    buf.appendSlice(a, "  ") catch oom();
    pyfmt.str(buf, a, pyfmt.get(j, "state")) catch oom();
    buf.appendSlice(a, "  backend=") catch oom();
    pyfmt.str(buf, a, pyfmt.get(j, "backend")) catch oom();
    buf.print(a, "  modules={d}/{d}", .{ published, mods.len }) catch oom();
    line(a, buf);
    if (pyfmt.truthy(pyfmt.get(j, "message"))) {
        buf.appendSlice(a, "  ") catch oom();
        pyfmt.str(buf, a, pyfmt.get(j, "message")) catch oom();
        line(a, buf);
    }
    for (mods) |m| {
        buf.appendSlice(a, "  ") catch oom();
        pyfmt.leftPad(buf, a, pyfmt.get(m, "status"), 10) catch typeError("unsupported format string passed to the status value's __format__");
        buf.append(a, ' ') catch oom();
        pyfmt.str(buf, a, pyfmt.get(m, "rel")) catch oom();
        buf.appendSlice(a, "  live=") catch oom();
        pyfmt.str(buf, a, pyfmt.get(m, "live_software")) catch oom();
        buf.appendSlice(a, " retired=") catch oom();
        pyfmt.str(buf, a, pyfmt.get(m, "retired")) catch oom();
        line(a, buf);
    }
}

/// status --unfinished: the journals that still need an operator, each
/// followed by the command that moves it on or the stop that holds it.
fn cmdStatusUnfinished(a: Allocator, sub: *const argparse.Parsed, env: probe.Env, state_root: []const u8) u8 {
    var runs: std.ArrayList([]const u8) = .empty;
    var journals: std.ArrayList(Py) = .empty;
    const want = sub.positional(0);
    const every = journalsUnder(a, state_root, .plain);
    for (every) |listed| {
        if (want) |id| if (!admin.eqlStr(pyfmt.get(listed.journal, "run_id"), id)) continue;
        runs.append(a, listed.run) catch oom();
        journals.append(a, listed.journal) catch oom();
    }
    if (want) |id| if (journals.items.len == 0) refuse("no journal for {s}", .{id});
    var ctx = adminCtx(a, env);
    const rows = unfinished.selectAmong(&ctx, state_root, runs.items, journals.items, journalsOf(a, every));
    if (sub.seen("json")) {
        const kept = a.alloc(Py, rows.len) catch oom();
        for (rows, kept) |row, *slot| slot.* = row.journal;
        const doc = unfinished.document(a, statusDocument(a, kept), rows);
        const out = json.dumps(a, doc, 2, true) catch return 1;
        cli.put(1, out);
        cli.put(1, "\n");
        return 0;
    }
    if (rows.len == 0) {
        cli.put(1, "no unfinished runs\n");
        return 0;
    }
    var b: std.ArrayList(u8) = .empty;
    for (rows) |row| {
        statusJournal(a, &b, row.journal);
        cli.put(1, unfinished.nextLine(a, row));
    }
    return 0;
}

const forward_usage =
    \\usage: eb-staged-rebuild forward [-h] [--software SOFTWARE]
    \\                                 [--modules MODULES]
    \\                                 [--state-root STATE_ROOT]
    \\                                 [--module NAME/VERSION] [--to TREE]
    \\                                 [--module-file MODULE_FILE]
    \\                                 [--reason REASON] [--base-root DIR]
    \\                                 [--allow-foreign-target]
    \\                                 [--allow-target-mismatch]
    \\                                 [--convert-directory]
    \\                                 [--end-condition TEXT]
    \\                                 [--allow-missing-soname NAME]
    \\                                 [--allow-abi-change] [--expect-lib-change]
    \\                                 [--dry-run] [--check] [--max-age-days N]
    \\                                 [--print-rpath-filter] [--users] [--list]
    \\                                 [--json] [--run-id RUN_ID]
    \\                                 [--lock-timeout LOCK_TIMEOUT]
    \\                                 [--ledger-config LEDGER_CONFIG]
    \\
;
const forward_help = forward_usage ++
    \\
    \\options:
    \\  -h, --help            show this help message and exit
    \\  --software SOFTWARE   live EASYBUILD_INSTALLPATH_SOFTWARE; if not given, the
    \\                        variable of that name is used
    \\  --modules MODULES     live EASYBUILD_INSTALLPATH_MODULES; if not given,
    \\                        the variable of that name is used
    \\  --state-root STATE_ROOT
    \\                        journal and stage root (default:
    \\                        EB_STAGED_REBUILD_STATE_ROOT, else <parent of
    \\                        software>/.eb-staged-rebuild)
    \\  --module NAME/VERSION
    \\                        the module whose install path becomes a link
    \\  --to TREE             the NAME/VERSION directory of the other stack that
    \\                        the link leads to
    \\  --module-file MODULE_FILE
    \\                        that stack's module file; it is copied with TREE
    \\                        replaced by the live install path
    \\  --reason REASON       why the path is forwarded; kept in the journal and
    \\                        the ledger record
    \\  --base-root DIR       a trusted root for TREE, normally the root of the
    \\                        base repository; repeatable. A hidden generation in
    \\                        the same software tree is always trusted
    \\  --allow-foreign-target
    \\                        accept a TREE under no trusted root
    \\  --allow-target-mismatch
    \\                        accept a TREE whose CPU target differs from the live
    \\                        path's
    \\  --convert-directory   convert a live path that is a real directory; the
    \\                        path is missing between two renames, so stop its
    \\                        users first
    \\  --end-condition TEXT  when the forward should end; printed when the path
    \\                        is given back
    \\  --allow-missing-soname NAME
    \\                        accept TREE without the shared-library SONAME NAME
    \\                        that the current provider has; repeatable
    \\  --allow-abi-change    accept a TREE whose libraries lack exported symbols,
    \\                        change the size of data symbols or lack version
    \\                        definitions of the current provider's; each
    \\                        difference becomes a warning and the journal records
    \\                        it
    \\  --expect-lib-change   refuse a give back to the base when its libraries are
    \\                        the bytes recorded when the take over replaced them
    \\  --dry-run             check and print what would change, change nothing
    \\  --check               verify the recorded forwarders of the state root;
    \\                        exit 1 on any finding
    \\  --max-age-days N      with --check, report a take over older than N days
    \\  --print-rpath-filter  print the EASYBUILD_RPATH_FILTER value for the
    \\                        forwarders of the state root
    \\  --users               print, for each forwarder of the state root, the
    \\                        processes on this node that have a file, working
    \\                        directory or executable under a tree it led to
    \\                        before (stale) and under the tree it leads to now;
    \\                        exit 1 when a stale process exists
    \\  --list                print one row for each forwarder of the state root:
    \\                        its target, since when, why and whether --check
    \\                        finds anything
    \\  --json                print the result as JSON
    \\  --run-id RUN_ID
    \\  --lock-timeout LOCK_TIMEOUT
    \\  --ledger-config LEDGER_CONFIG
    \\                        JSON eb-stack ledger configuration; a started record
    \\                        precedes the change
    \\
;

fn cmdForward(a: Allocator, sub: *const argparse.Parsed, env: probe.Env) u8 {
    const timeout: f64 = if (sub.value("lock-timeout")) |v| parseLockTimeout(v) catch unreachable else 0;
    const software = nonEmpty(sub.value("software")) orelse nonEmpty(env.get("EASYBUILD_INSTALLPATH_SOFTWARE"));
    const modules = nonEmpty(sub.value("modules")) orelse nonEmpty(env.get("EASYBUILD_INSTALLPATH_MODULES"));
    // --users and --list read the state root and the links; they name no module file.
    const listing = sub.seen("users") or sub.seen("list");
    if (listing) {
        var reports: usize = 0;
        for ([_][]const u8{ "check", "print-rpath-filter", "users", "list" }) |name| {
            if (sub.seen(name)) reports += 1;
        }
        if (reports > 1) refuse("--check, --print-rpath-filter, --users and --list each report on their own; give one of them", .{});
    }
    const state_given = nonEmpty(sub.value("state-root")) orelse nonEmpty(env.get("EB_STAGED_REBUILD_STATE_ROOT"));
    if (listing) {
        if (software == null and state_given == null)
            refuse("--state-root or --software (or EB_STAGED_REBUILD_STATE_ROOT or EASYBUILD_INSTALLPATH_SOFTWARE) is required", .{});
    } else if (software == null or modules == null) {
        refuse("--software and --modules (or EASYBUILD_INSTALLPATH_SOFTWARE and EASYBUILD_INSTALLPATH_MODULES) are required", .{});
    }
    const state_root = state_given orelse
        (std.fs.path.join(a, &.{ std.fs.path.dirname(admin.abspath(a, software.?)) orelse "/", ".eb-staged-rebuild" }) catch oom());
    const reporting = sub.seen("check") or sub.seen("print-rpath-filter") or listing;
    if (!reporting) {
        for ([_][]const u8{ "module", "to", "module-file", "reason" }) |name|
            if (sub.value(name) == null) refuse("--{s} is required", .{name});
        if (sub.value("reason").?.len == 0) refuse("--reason must say why the path is forwarded; it is empty", .{});
    }
    const max_age: ?f64 = if (sub.value("max-age-days")) |v| (std.fmt.parseFloat(f64, v) catch refuse("--max-age-days must be a number: '{s}'", .{v})) else null;
    if (max_age != null and !sub.seen("check")) refuse("--max-age-days belongs to --check", .{});
    return forward_mod.forward(a, env, .{
        .base_roots = sub.values("base-root"),
        .allow_foreign = sub.seen("allow-foreign-target"),
        .allow_mismatch = sub.seen("allow-target-mismatch"),
        .convert_directory = sub.seen("convert-directory"),
        .end_condition = sub.value("end-condition") orelse "",
        .check = sub.seen("check"),
        .max_age_days = max_age,
        .print_rpath_filter = sub.seen("print-rpath-filter"),
        .users = sub.seen("users"),
        .list = sub.seen("list"),
        .software = software orelse "",
        .modules = modules orelse "",
        .state_root = state_root,
        .module = sub.value("module") orelse "",
        .to = sub.value("to") orelse "",
        .module_file = sub.value("module-file") orelse "",
        .reason = sub.value("reason") orelse "",
        .run_id = sub.value("run-id"),
        .dry_run = sub.seen("dry-run"),
        .json = sub.seen("json"),
        .lock_timeout = timeout,
        .ledger_config = sub.value("ledger-config"),
        .allow_missing = sub.values("allow-missing-soname"),
        .allow_abi_change = sub.seen("allow-abi-change"),
        .expect_lib_change = sub.seen("expect-lib-change"),
    });
}

const abi_usage = "usage: eb-staged-rebuild abi [-h] [--consumer FILE] [--json] OLD NEW\n";
const abi_help = abi_usage ++
    \\
    \\positional arguments:
    \\  OLD              provider tree, or shared library file, that is in use
    \\  NEW              provider tree, or shared library file, that would replace
    \\                   it
    \\
    \\options:
    \\  -h, --help       show this help message and exit
    \\  --consumer FILE  an executable or library that uses OLD; repeatable. Missing
    \\                   symbols count only when a consumer imports them, and a
    \\                   resized data symbol counts only when a consumer holds a
    \\                   copy relocation for it
    \\  --json           print the result as JSON
    \\
;

fn cmdAbi(a: Allocator, sub: *const argparse.Parsed) u8 {
    return abicmd.run(a, .{
        .old = sub.positional(0).?,
        .new = sub.positional(1).?,
        .consumers = sub.values("consumer"),
        .json = sub.seen("json"),
    });
}

const retire_usage =
    \\usage: eb-staged-rebuild retire [-h] --state-root STATE_ROOT
    \\                                --module-file MODULE_FILE [--reason REASON]
    \\                                [--dry-run] [--usage-log USAGE_LOG]
    \\                                [--eb-keep-logs EB_KEEP_LOGS]
    \\                                [--ledger-config LEDGER_CONFIG]
    \\                                [--moved-to MOVED_TO]
    \\                                [--lock-timeout LOCK_TIMEOUT]
    \\
;
const retire_help = retire_usage ++
    \\
    \\options:
    \\  -h, --help            show this help message and exit
    \\  --state-root STATE_ROOT
    \\  --module-file MODULE_FILE
    \\                        module file to retire
    \\  --reason REASON
    \\  --dry-run
    \\  --usage-log USAGE_LOG
    \\                        usage log checked with eb-keep-logs used --require-
    \\                        none
    \\  --eb-keep-logs EB_KEEP_LOGS
    \\                        eb-keep-logs executable
    \\  --ledger-config LEDGER_CONFIG
    \\                        JSON eb-stack ledger configuration; started records
    \\                        precede the module file move
    \\  --moved-to MOVED_TO   64-hex ledger record id of the destination install
    \\                        that replaces this module
    \\  --lock-timeout LOCK_TIMEOUT
    \\                        seconds to wait for the lock (default: refuse at once)
    \\
;
const rollback_usage =
    \\usage: eb-staged-rebuild rollback [-h] --state-root STATE_ROOT
    \\                                  [--lock-timeout LOCK_TIMEOUT] [--dry-run]
    \\                                  (run_id | --latest | --to GEN)
    \\
;
const rollback_help = rollback_usage ++
    \\
    \\positional arguments:
    \\  run_id                the run to roll back, unless --latest or --to is given
    \\
    \\options:
    \\  -h, --help            show this help message and exit
    \\  --state-root STATE_ROOT
    \\  --lock-timeout LOCK_TIMEOUT
    \\  --dry-run             print what would be undone and restored, and change nothing
    \\  --to GEN              roll back every run published over run GEN
    \\  --latest              roll back the newest complete run
    \\
;
const gc_usage =
    \\usage: eb-staged-rebuild gc [-h] --state-root STATE_ROOT
    \\                            [--grace-hours GRACE_HOURS] [--dry-run]
    \\                            [--lock-timeout LOCK_TIMEOUT]
    \\                            [--usage-log USAGE_LOG]
    \\                            [--eb-keep-logs EB_KEEP_LOGS]
    \\                            [--metrics-file PATH] [--include-failed] [--json]
    \\                            [--keep N] [--check-in-use]
    \\
;
const gc_help = gc_usage ++
    \\
    \\options:
    \\  -h, --help            show this help message and exit
    \\  --state-root STATE_ROOT
    \\  --grace-hours GRACE_HOURS
    \\  --dry-run
    \\  --lock-timeout LOCK_TIMEOUT
    \\  --usage-log USAGE_LOG
    \\                        usage log checked with eb-keep-logs used --require-
    \\                        none
    \\  --eb-keep-logs EB_KEEP_LOGS
    \\                        eb-keep-logs executable
    \\  --metrics-file PATH   atomically write Prometheus metrics after garbage
    \\                        collection
    \\  --include-failed      also remove the hidden trees and generation of a
    \\                        failed run that published nothing, after the grace
    \\                        period
    \\  --json                write collection actions as JSON
    \\  --keep N              keep each install path's N newest generations that
    \\                        rollback can switch back to
    \\  --check-in-use        keep a tree or generation that a process or a mount on
    \\                        this node uses
    \\
;

/// The shared lock-timeout check: a finite float, or the reason it is not.
fn parseLockTimeout(v: []const u8) error{ InvalidFloat, NotFinite }!f64 {
    const t = std.mem.trim(u8, v, " \t\n\r\x0b\x0c");
    const value = std.fmt.parseFloat(f64, t) catch return error.InvalidFloat;
    if (!std.math.isFinite(value)) return error.NotFinite;
    return value;
}

fn parseBytes(v: []const u8) error{ NotAnInteger, BelowZero }!u128 {
    const t = std.mem.trim(u8, v, " \t\n\r\x0b\x0c");
    if (t.len > 0 and t[0] == '-') {
        // "-0" is zero, as Python's int() reads it. Any other negative
        // integer is below zero, however many digits it has.
        const digits = t[1..];
        if (digits.len == 0 or digits[0] == '_' or digits[digits.len - 1] == '_') return error.NotAnInteger;
        var nonzero = false;
        for (digits) |ch| {
            if (ch == '_') continue;
            if (!std.ascii.isDigit(ch)) return error.NotAnInteger;
            if (ch != '0') nonzero = true;
        }
        return if (nonzero) error.BelowZero else 0;
    }
    return std.fmt.parseInt(u128, t, 10) catch error.NotAnInteger;
}

fn repr(a: Allocator, s: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    common.pytext.reprStr(&out, a, s) catch oom();
    return out.items;
}

fn isHours(hours: f64) bool {
    return std.math.isFinite(hours) and hours >= 0;
}

fn parsedFloat(v: []const u8) f64 {
    return std.fmt.parseFloat(f64, std.mem.trim(u8, v, " \t\n\r\x0b\x0c")) catch unreachable;
}

/// EB_STAGED_REBUILD_GRACE_HOURS, or the default when it is not set.
fn envGrace(a: Allocator, env: probe.Env) f64 {
    const e = env.get("EB_STAGED_REBUILD_GRACE_HOURS") orelse return admin.default_grace_hours;
    const hours = std.fmt.parseFloat(f64, std.mem.trim(u8, e, " \t\n\r\x0b\x0c")) catch refuse("EB_STAGED_REBUILD_GRACE_HOURS is not a number: {s}", .{repr(a, e)});
    if (!isHours(hours)) refuse("EB_STAGED_REBUILD_GRACE_HOURS is not a number of hours, 0 or more: {s}", .{repr(a, e)});
    return hours;
}

/// EB_STAGED_REBUILD_MIN_FREE_BYTES supplies run's default free-space policy.
fn envMinFreeBytes(a: Allocator, env: probe.Env) ?u64 {
    const e = env.get("EB_STAGED_REBUILD_MIN_FREE_BYTES") orelse return null;
    const t = std.mem.trim(u8, e, " \t\n\r\x0b\x0c");
    const minimum = std.fmt.parseInt(i128, t, 10) catch
        refuse("EB_STAGED_REBUILD_MIN_FREE_BYTES is not an integer: {s}", .{repr(a, e)});
    if (minimum < 0 or minimum > std.math.maxInt(u64))
        refuse(
            "EB_STAGED_REBUILD_MIN_FREE_BYTES is not a number of bytes, 0 through {d}: {s}",
            .{ std.math.maxInt(u64), repr(a, e) },
        );
    return @intCast(minimum);
}

test "envMinFreeBytes trims ASCII whitespace like Python int()" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const entries = [_:null]?[*:0]const u8{"EB_STAGED_REBUILD_MIN_FREE_BYTES= \t4096\n"};
    try std.testing.expectEqual(@as(?u64, 4096), envMinFreeBytes(arena.allocator(), .{ .envp = &entries }));
}

/// --keep: ASCII digits only, saturating at the largest u64.
fn parseCount(v: []const u8) ?admin.Keep {
    if (v.len == 0) return null;
    var value: u64 = 0;
    for (v) |ch| {
        if (!std.ascii.isDigit(ch)) return null;
        value = std.math.mul(u64, value, 10) catch std.math.maxInt(u64);
        value = std.math.add(u64, value, ch - '0') catch std.math.maxInt(u64);
    }
    const trimmed = std.mem.trimStart(u8, v, "0");
    return .{ .value = value, .text = if (trimmed.len == 0) "0" else trimmed };
}

fn validateCount(gpa: Allocator, raw: []const u8) Allocator.Error!argparse.ValidationResult {
    if (parseCount(raw) != null) return .ok;
    const q = try quoted(gpa, raw);
    defer gpa.free(q);
    return .{ .err = try std.fmt.allocPrint(gpa, "invalid count value: {s}", .{q}) };
}

/// argparse's required-arguments error for a check that depends on more
/// than one argument: the usage, then the message, status 2.
fn requiredError(usage: []const u8, who: []const u8, names: []const []const u8, a: Allocator) noreturn {
    cli.put(2, usage);
    cli.err("{s}: error: the following arguments are required: {s}\n", .{ who, std.mem.join(a, ", ", names) catch "" });
    std.process.exit(2);
}

fn adminCtx(a: Allocator, env: probe.Env) admin.Ctx {
    return .{ .a = a, .env = env, .pause = .{ .env = env } };
}

fn stateRootOf(sub: *const argparse.Parsed, sr: StateRoot) []const u8 {
    return nonEmpty(sub.value("state-root")) orelse sr.default orelse refuse("--state-root is required", .{});
}

fn cmdRetire(a: Allocator, sub: *const argparse.Parsed, env: probe.Env) u8 {
    const sr = StateRoot.of(env, retire_usage, retire_help);
    const timeout: f64 = if (sub.value("lock-timeout")) |v| parseLockTimeout(v) catch unreachable else 0;
    var ctx = adminCtx(a, env);
    return admin.retire(
        &ctx,
        stateRootOf(sub, sr),
        sub.value("module-file").?,
        sub.value("reason"),
        sub.seen("dry-run"),
        timeout,
        sub.value("usage-log"),
        sub.value("eb-keep-logs") orelse "eb-keep-logs",
        sub.value("ledger-config"),
        sub.value("moved-to"),
    );
}

fn cmdRollback(a: Allocator, sub: *const argparse.Parsed, env: probe.Env) u8 {
    const sr = StateRoot.of(env, rollback_usage, rollback_help);
    // --latest and --to name the runs instead of the run id.
    const run_id = sub.positional(0);
    const to = sub.value("to");
    const latest = sub.seen("latest");
    if (to != null and to.?.len == 0) refuse("--to is empty", .{});
    // @intFromBool is u1; two selectors set at once overflow that type.
    const selectors: usize = @as(usize, @intFromBool(run_id != null)) + @as(usize, @intFromBool(to != null)) + @as(usize, @intFromBool(latest));
    var need: std.ArrayList([]const u8) = .empty;
    if (nonEmpty(sub.value("state-root")) == null and sr.default == null) need.append(a, "--state-root") catch oom();
    if (selectors == 0) need.append(a, "run_id") catch oom();
    if (selectors > 1) refuse("give one of a run id, --latest and --to GEN", .{});
    if (need.items.len > 0) requiredError(sr.usage, prog ++ " rollback", need.items, a);
    const timeout: ?f64 = if (sub.value("lock-timeout")) |v| parseLockTimeout(v) catch unreachable else null;
    var ctx = adminCtx(a, env);
    return admin.rollback(&ctx, stateRootOf(sub, sr), run_id, to, latest, timeout, sub.seen("dry-run"));
}

fn cmdGc(a: Allocator, sub: *const argparse.Parsed, env: probe.Env) u8 {
    const sr = StateRoot.of(env, gc_usage, gc_help);
    const grace_cli: ?f64 = if (sub.value("grace-hours")) |v| parsedFloat(v) else null;
    const timeout: ?f64 = if (sub.value("lock-timeout")) |v| parseLockTimeout(v) catch unreachable else null;
    const keep: ?admin.Keep = if (sub.value("keep")) |v| parseCount(v).? else null;
    const grace = grace_cli orelse envGrace(a, env);
    var ctx = adminCtx(a, env);
    return admin.gc(
        &ctx,
        stateRootOf(sub, sr),
        grace,
        sub.seen("dry-run"),
        sub.seen("include-failed"),
        timeout,
        sub.value("grace-hours") == null,
        sub.value("usage-log"),
        sub.value("eb-keep-logs") orelse "eb-keep-logs",
        sub.value("metrics-file"),
        sub.seen("json"),
        keep,
        sub.seen("check-in-use"),
    );
}

const run_usage = @embedFile("run_usage.txt");
const run_help = @embedFile("run_help.txt");
const backends = [_][]const u8{ "auto", "bwrap", "userns", "installpath" };
/// run's easyconfig words are argparse REMAINDER: the first non-option, or
/// "--", and everything after it.
fn cmdRun(a: Allocator, sub: *const argparse.Parsed, env: probe.Env) u8 {
    const grace_cli: ?f64 = if (sub.value("grace-hours")) |v| parsedFloat(v) else null;
    const lock_timeout: ?f64 = if (sub.value("lock-timeout")) |v| parseLockTimeout(v) catch unreachable else null;
    const min_free_cli: ?u128 = if (sub.value("min-free-bytes")) |v| parseBytes(v) catch unreachable else null;

    const software = nonEmpty(sub.value("software")) orelse nonEmpty(env.get("EASYBUILD_INSTALLPATH_SOFTWARE"));
    const modules = nonEmpty(sub.value("modules")) orelse nonEmpty(env.get("EASYBUILD_INSTALLPATH_MODULES"));
    if (software == null or modules == null)
        refuse("--software and --modules (or EASYBUILD_INSTALLPATH_SOFTWARE and EASYBUILD_INSTALLPATH_MODULES) are required", .{});
    const state_root = nonEmpty(sub.value("state-root")) orelse nonEmpty(env.get("EB_STAGED_REBUILD_STATE_ROOT")) orelse
        (std.fs.path.join(a, &.{ std.fs.path.dirname(admin.abspath(a, software.?)) orelse "/", ".eb-staged-rebuild" }) catch oom());
    var eb_args = sub.remainder;
    if (eb_args.len > 0 and std.mem.eql(u8, eb_args[0], "--")) eb_args = eb_args[1..];
    const has_positional = for (eb_args) |x| {
        if (x.len == 0 or x[0] != '-') break true;
    } else false;
    if (!has_positional) refuse("pass the easyconfig after --, for example: eb-staged-rebuild run --software S --modules M -- file.eb", .{});
    const grace = grace_cli orelse envGrace(a, env);
    const min_free_bytes: ?u128 = if (min_free_cli) |v| v else if (envMinFreeBytes(a, env)) |v| v else null;
    if (sub.value("prepare")) |p| if (p.len == 0) refuse("--prepare must name a program; it is empty", .{});
    if (sub.values("prepare-arg").len != 0 and sub.value("prepare") == null) refuse("--prepare-arg needs --prepare: it is an argument of that program", .{});
    if (sub.value("build-dir")) |bd| if (bd.len == 0) refuse("--build-dir must name a directory; it is empty", .{});
    if (sub.seen("force") and !sub.seen("verify")) refuse("--force needs --verify; without it, nothing checks the stage before the swap", .{});
    return engine.run(a, env, .{
        .software = software.?,
        .modules = modules.?,
        .state_root = state_root,
        .eb_args = eb_args,
        .backend = sub.value("backend") orelse "auto",
        .grace_hours = grace,
        .dry_run = sub.seen("dry-run"),
        .module_rels = sub.values("module"),
        .eb_executable = sub.value("eb") orelse (env.get("EB_STAGED_REBUILD_EB") orelse "eb"),
        .run_id = sub.value("run-id"),
        .skip_live_check = sub.seen("skip-live-check"),
        .lock_timeout = lock_timeout,
        .prepare_executable = sub.value("prepare"),
        .prepare_args = sub.values("prepare-arg"),
        .ledger_config = sub.value("ledger-config"),
        .build_dir = sub.value("build-dir"),
        .min_free_bytes = min_free_bytes,
        .require_exchange = sub.seen("require-exchange"),
        .verify = sub.seen("verify"),
        .force = sub.seen("force"),
        .end_condition = sub.value("end-condition") orelse "",
        .allow_abi_change = sub.seen("allow-abi-change"),
    });
}

fn nonEmpty(v: ?[]const u8) ?[]const u8 {
    const x = v orelse return null;
    return if (x.len > 0) x else null;
}

/// --state-root of resume, rollback, gc, retire and status: its default,
/// EB_STAGED_REBUILD_STATE_ROOT when set and not empty, and the command's
/// usage and help, which show the option in brackets once it has one.
const StateRoot = struct {
    default: ?[]const u8,
    usage: []const u8,
    help: []const u8,

    fn of(env: probe.Env, comptime usage: []const u8, comptime help: []const u8) StateRoot {
        const default = nonEmpty(env.get("EB_STAGED_REBUILD_STATE_ROOT")) orelse
            return .{ .default = null, .usage = usage, .help = help };
        // status --json makes the default usage longer than argparse's width,
        // so the wrapped form is written out rather than derived by bracketing.
        if (comptime std.mem.eql(u8, usage, status_usage)) {
            return .{ .default = default, .usage = status_usage_default, .help = status_help_default };
        }
        return .{ .default = default, .usage = bracketed(usage), .help = bracketed(help) };
    }

    /// The text with its required --state-root in brackets, the lines
    /// wrapped as before, as argparse prints them for these commands.
    fn bracketed(comptime text: []const u8) []const u8 {
        return comptime blk: {
            const required = "] --state-root STATE_ROOT";
            const at = std.mem.find(u8, text, required) orelse @compileError("no required --state-root in: " ++ text);
            break :blk text[0 .. at + 2] ++ "[--state-root STATE_ROOT]" ++ text[at + required.len ..];
        };
    }
};

const resume_usage =
    \\usage: eb-staged-rebuild resume [-h] --state-root STATE_ROOT
    \\                                [--lock-timeout LOCK_TIMEOUT] [--verify]
    \\                                [--force]
    \\                                run_id
    \\
;
const resume_help = resume_usage ++
    \\
    \\positional arguments:
    \\  run_id
    \\
    \\options:
    \\  -h, --help            show this help message and exit
    \\  --state-root STATE_ROOT
    \\  --lock-timeout LOCK_TIMEOUT
    \\  --verify              check the stage before the swap, as run --verify does
    \\  --force               with --verify, publish a stage that fails; the journal
    \\                        records it
    \\
;

fn cmdResume(a: Allocator, sub: *const argparse.Parsed, env: probe.Env) u8 {
    const sr = StateRoot.of(env, resume_usage, resume_help);
    const timeout: ?f64 = if (sub.value("lock-timeout")) |v| parseLockTimeout(v) catch unreachable else null;
    var ctx = adminCtx(a, env);
    const run_mod = @import("run.zig");
    const res = run_mod.resumeRun(a, env, &ctx, stateRootOf(sub, sr), sub.positional(0).?, timeout, sub.seen("verify"), sub.seen("force")) catch |err| switch (err) {
        error.OutOfMemory => refuse("out of memory", .{}),
        else => refuse("{s}", .{last_why}),
    };
    return res.code;
}

const verify_usage =
    \\usage: eb-staged-rebuild verify [-h] --state-root STATE_ROOT
    \\                                [--lock-timeout LOCK_TIMEOUT]
    \\                                STAGE
    \\
;
const verify_help = verify_usage ++
    \\
    \\positional arguments:
    \\  STAGE                 the run id that names the stage
    \\
    \\options:
    \\  -h, --help            show this help message and exit
    \\  --state-root STATE_ROOT
    \\  --lock-timeout LOCK_TIMEOUT
    \\
;

fn cmdVerify(a: Allocator, sub: *const argparse.Parsed, env: probe.Env) u8 {
    const sr = StateRoot.of(env, verify_usage, verify_help);
    const timeout: ?f64 = if (sub.value("lock-timeout")) |x| parseLockTimeout(x) catch unreachable else null;
    var ctx = adminCtx(a, env);
    return admin.verify(&ctx, stateRootOf(sub, sr), sub.positional(0).?, timeout);
}

/// `list --unpublished` reads journals from the absolute state root passed to
/// `unpublished`, which joins `generations` onto that root.
/// `admin.abspath` drops `..` without following a symbolic link, so a `..`
/// that crosses a symbolic link, and a missing component before `..`, read
/// the journals of that directory.
/// `list` without `--unpublished` reads the state root as given.
fn cmdList(a: Allocator, sub: *const argparse.Parsed, env: probe.Env) u8 {
    const sr = StateRoot.of(env, list_usage_plain, list_help_plain);
    const state_root = stateRootOf(sub, sr);
    if (sub.seen("size")) return cmdListSize(a, sub, state_root);
    if (sub.seen("unpublished")) {
        const root = admin.abspath(a, state_root);
        const rows = generations.unpublished(a, root, listJournals(a, root));
        if (sub.seen("json")) {
            const out = json.dumps(a, generations.unpublishedDocument(a, rows), 2, true) catch return 1;
            cli.put(1, out);
            cli.put(1, "\n");
            return 0;
        }
        cli.put(1, generations.printUnpublished(a, rows));
        return 0;
    }
    const journals = listJournals(a, state_root);
    cli.put(1, generations.print(a, generations.collect(a, journals)));
    return 0;
}

/// `list --size` and `list --unpublished --size`: the listing of `list`
/// with the bytes of each listed install, and with `--json` one JSON
/// document that carries those bytes.
fn cmdListSize(a: Allocator, sub: *const argparse.Parsed, state_root: []const u8) u8 {
    if (sub.seen("unpublished")) {
        const root = admin.abspath(a, state_root);
        const rows = generations.unpublished(a, root, listJournals(a, root));
        const sizes = listsize.unpublishedSizes(a, rows);
        if (sub.seen("json")) {
            const out = json.dumps(a, listsize.unpublishedSizedDocument(a, rows, sizes), 2, true) catch return 1;
            cli.put(1, out);
            cli.put(1, "\n");
            return 0;
        }
        cli.put(1, listsize.printUnpublishedSized(a, rows, sizes));
        return 0;
    }
    const found = generations.collect(a, listJournals(a, state_root));
    const sizes = listsize.groupSizes(a, found);
    if (sub.seen("json")) {
        const out = json.dumps(a, listsize.sizedDocument(a, found, sizes), 2, true) catch return 1;
        cli.put(1, out);
        cli.put(1, "\n");
        return 0;
    }
    cli.put(1, listsize.printSized(a, found, sizes));
    return 0;
}

// ---- probe -------------------------------------------------------------

fn cmdProbe(a: Allocator, sub: *const argparse.Parsed, env: probe.Env) u8 {
    const eb = sub.value("eb") orelse (env.get("EB_STAGED_REBUILD_EB") orelse "eb");
    const directory = blk: {
        if (sub.value("path")) |path| if (path.len > 0) break :blk path;
        var rb: [sys.path_max]u8 = undefined;
        break :blk a.dupe(u8, fsx.realpath(fsx.cwd, ".", &rb) catch ".") catch ".";
    };
    if (sub.seen("no-create")) {
        _ = fsx.statAt(fsx.cwd, directory, true) catch {
            cli.err("probe path does not exist: {s}\n", .{directory});
            return 1;
        };
    }
    const report = probe.probeAll(a, env, directory, eb) catch |err| refuse("{s}", .{osError(a, err, directory)});
    if (sub.seen("json")) {
        const out = json.dumps(a, report, 2, true) catch return 1;
        cli.put(1, out);
        cli.put(1, "\n");
    } else {
        probe.printText(a, report);
    }
    if (sub.seen("require-eb")) {
        const easybuild = pyfmt.get(report, "easybuild");
        const found = if (easybuild) |eb_report| pyfmt.truthy(pyfmt.get(eb_report, "found")) else false;
        if (!found) {
            cli.err("probe requires EasyBuild, but it was not found: {s}\n", .{eb});
            return 1;
        }
    }
    return 0;
}

fn exitParse(a: Allocator, outcome: *argparse.ParseOutcome) noreturn {
    switch (outcome.*) {
        .action_done => |done| {
            cli.put(1, done.stdout_text);
            std.process.exit(0);
        },
        .usage_error => |*uerr| {
            const txt = uerr.formatStderr(a) catch oom();
            cli.put(2, txt);
            std.process.exit(2);
        },
        .ok => unreachable,
    }
}

fn runCli(a: Allocator, args: []const []const u8, env: probe.Env) u8 {
    const status_unfinished = statusAsksUnfinished(args);
    const status_sr = if (status_unfinished)
        StateRoot.of(env, status_usage_unfinished, status_help_unfinished)
    else
        StateRoot.of(env, status_usage, status_help);
    const resume_sr = StateRoot.of(env, resume_usage, resume_help);
    const rollback_sr = StateRoot.of(env, rollback_usage, rollback_help);
    const gc_sr = StateRoot.of(env, gc_usage, gc_help);
    const retire_sr = StateRoot.of(env, retire_usage, retire_help);
    const verify_sr = StateRoot.of(env, verify_usage, verify_help);
    const list_new = listShowsNewOptions(args);
    const list_size = listAsksSize(args);
    const list_sr = if (list_size)
        StateRoot.of(env, list_usage_size, list_help_size)
    else if (list_new)
        StateRoot.of(env, list_usage, list_help)
    else
        StateRoot.of(env, list_usage_plain, list_help_plain);
    const cli_args = if (list_size) keepShortStateRoot(a, args) else args;

    const probe_opts = [_]argparse.OptionSpec{
        .{ .name = "path", .kind = .value },
        .{ .name = "no-create", .kind = .flag },
        .{ .name = "eb", .kind = .value },
        .{ .name = "require-eb", .kind = .flag },
        .{ .name = "json", .kind = .flag },
    };
    const probe_spec = argparse.CommandSpec{
        .prog = prog ++ " probe",
        .usage = probe_usage,
        .help = probe_help,
        .options = &probe_opts,
    };

    const run_pos = [_]argparse.PositionalSpec{.{ .name = "eb_args", .arity = .remainder }};
    const run_opts = [_]argparse.OptionSpec{
        .{ .name = "software", .kind = .value },
        .{ .name = "modules", .kind = .value },
        .{ .name = "state-root", .kind = .value },
        .{ .name = "eb", .kind = .value },
        backend_opt,
        grace_opt,
        .{ .name = "dry-run", .kind = .flag },
        module_opt,
        .{ .name = "run-id", .kind = .value },
        lock_opt,
        .{ .name = "skip-live-check", .kind = .flag },
        .{ .name = "prepare", .kind = .value },
        .{ .name = "prepare-arg", .kind = .append },
        .{ .name = "ledger-config", .kind = .value },
        .{ .name = "build-dir", .kind = .value },
        bytes_opt,
        .{ .name = "require-exchange", .kind = .flag },
        .{ .name = "verify", .kind = .flag },
        .{ .name = "force", .kind = .flag },
        .{ .name = "end-condition", .kind = .value },
        .{ .name = "allow-abi-change", .kind = .flag },
    };
    const run_spec = argparse.CommandSpec{
        .prog = prog ++ " run",
        .usage = run_usage,
        .help = run_help,
        .options = &run_opts,
        .positionals = &run_pos,
    };

    const resume_opts = [_]argparse.OptionSpec{
        stateOpt(resume_sr.default != null),
        lock_opt,
        .{ .name = "verify", .kind = .flag },
        .{ .name = "force", .kind = .flag },
    };
    const resume_pos = [_]argparse.PositionalSpec{.{ .name = "run_id" }};
    const resume_spec = argparse.CommandSpec{
        .prog = prog ++ " resume",
        .usage = resume_sr.usage,
        .help = resume_sr.help,
        .options = &resume_opts,
        .positionals = &resume_pos,
    };

    // --latest and --to stand in for run_id, so cmdRollback checks the
    // required arguments itself, in argparse's order: --state-root, run_id.
    const rollback_opts = [_]argparse.OptionSpec{
        .{ .name = "state-root", .kind = .value, .has_default = true },
        lock_opt,
        .{ .name = "dry-run", .kind = .flag },
        .{ .name = "to", .kind = .value },
        .{ .name = "latest", .kind = .flag },
    };
    const rollback_pos = [_]argparse.PositionalSpec{.{ .name = "run_id", .arity = .optional_one }};
    const rollback_spec = argparse.CommandSpec{
        .prog = prog ++ " rollback",
        .usage = rollback_sr.usage,
        .help = rollback_sr.help,
        .options = &rollback_opts,
        .positionals = &rollback_pos,
    };

    const gc_opts = [_]argparse.OptionSpec{
        stateOpt(gc_sr.default != null),
        grace_opt,
        .{ .name = "dry-run", .kind = .flag },
        lock_opt,
        .{ .name = "usage-log", .kind = .value },
        .{ .name = "eb-keep-logs", .kind = .value },
        .{ .name = "metrics-file", .kind = .value },
        .{ .name = "include-failed", .kind = .flag },
        .{ .name = "json", .kind = .flag },
        .{ .name = "keep", .kind = .value, .validate = validateCount },
        .{ .name = "check-in-use", .kind = .flag },
    };
    const gc_spec = argparse.CommandSpec{
        .prog = prog ++ " gc",
        .usage = gc_sr.usage,
        .help = gc_sr.help,
        .options = &gc_opts,
    };

    const retire_opts = [_]argparse.OptionSpec{
        stateOpt(retire_sr.default != null),
        .{ .name = "module-file", .kind = .value, .required = true },
        .{ .name = "reason", .kind = .value },
        .{ .name = "dry-run", .kind = .flag },
        .{ .name = "usage-log", .kind = .value },
        .{ .name = "eb-keep-logs", .kind = .value },
        .{ .name = "ledger-config", .kind = .value },
        .{ .name = "moved-to", .kind = .value },
        lock_opt,
    };
    const retire_spec = argparse.CommandSpec{
        .prog = prog ++ " retire",
        .usage = retire_sr.usage,
        .help = retire_sr.help,
        .options = &retire_opts,
    };

    const forward_opts = [_]argparse.OptionSpec{
        .{ .name = "software", .kind = .value },
        .{ .name = "modules", .kind = .value },
        .{ .name = "state-root", .kind = .value },
        .{ .name = "module", .kind = .value },
        .{ .name = "to", .kind = .value },
        .{ .name = "module-file", .kind = .value },
        .{ .name = "reason", .kind = .value },
        .{ .name = "base-root", .kind = .append },
        .{ .name = "allow-foreign-target", .kind = .flag },
        .{ .name = "allow-target-mismatch", .kind = .flag },
        .{ .name = "convert-directory", .kind = .flag },
        .{ .name = "end-condition", .kind = .value },
        .{ .name = "check", .kind = .flag },
        .{ .name = "max-age-days", .kind = .value },
        .{ .name = "print-rpath-filter", .kind = .flag },
        .{ .name = "users", .kind = .flag },
        .{ .name = "list", .kind = .flag },
        .{ .name = "allow-missing-soname", .kind = .append },
        .{ .name = "allow-abi-change", .kind = .flag },
        .{ .name = "expect-lib-change", .kind = .flag },
        .{ .name = "dry-run", .kind = .flag },
        .{ .name = "json", .kind = .flag },
        .{ .name = "run-id", .kind = .value },
        lock_opt,
        .{ .name = "ledger-config", .kind = .value },
    };
    const forward_spec = argparse.CommandSpec{
        .prog = prog ++ " forward",
        .usage = forward_usage,
        .help = forward_help,
        .options = &forward_opts,
    };

    const abi_opts = [_]argparse.OptionSpec{
        .{ .name = "consumer", .kind = .append },
        .{ .name = "json", .kind = .flag },
    };
    const abi_pos = [_]argparse.PositionalSpec{ .{ .name = "OLD" }, .{ .name = "NEW" } };
    const abi_spec = argparse.CommandSpec{
        .prog = prog ++ " abi",
        .usage = abi_usage,
        .help = abi_help,
        .options = &abi_opts,
        .positionals = &abi_pos,
    };

    const status_opts = [_]argparse.OptionSpec{
        stateOpt(status_sr.default != null),
        .{ .name = "json", .kind = .flag },
    };
    const status_opts_unfinished = [_]argparse.OptionSpec{
        stateOpt(status_sr.default != null),
        .{ .name = "unfinished", .kind = .flag },
        .{ .name = "json", .kind = .flag },
    };
    const status_pos = [_]argparse.PositionalSpec{.{ .name = "run_id", .arity = .optional_one }};
    const status_spec = argparse.CommandSpec{
        .prog = prog ++ " status",
        .usage = status_sr.usage,
        .help = status_sr.help,
        .options = if (status_unfinished) &status_opts_unfinished else &status_opts,
        .positionals = &status_pos,
    };

    const verify_opts = [_]argparse.OptionSpec{ stateOpt(verify_sr.default != null), lock_opt };
    const verify_pos = [_]argparse.PositionalSpec{.{ .name = "STAGE" }};
    const verify_spec = argparse.CommandSpec{
        .prog = prog ++ " verify",
        .usage = verify_sr.usage,
        .help = verify_sr.help,
        .options = &verify_opts,
        .positionals = &verify_pos,
    };

    const list_opts_plain = [_]argparse.OptionSpec{stateOpt(list_sr.default != null)};
    const list_opts_new = [_]argparse.OptionSpec{
        stateOpt(list_sr.default != null),
        .{ .name = "unpublished", .kind = .flag },
        .{ .name = "json", .kind = .flag },
    };
    const list_opts_size = [_]argparse.OptionSpec{
        stateOpt(list_sr.default != null),
        .{ .name = "unpublished", .kind = .flag },
        .{ .name = "size", .kind = .flag },
        .{ .name = "json", .kind = .flag },
    };
    const list_spec = argparse.CommandSpec{
        .prog = prog ++ " list",
        .usage = list_sr.usage,
        .help = list_sr.help,
        .options = if (list_size) &list_opts_size else if (list_new) &list_opts_new else &list_opts_plain,
    };

    const resolve_pos = [_]argparse.PositionalSpec{.{ .name = "module" }};
    const resolve_spec = argparse.CommandSpec{
        .prog = prog ++ " resolve",
        .usage = resolve_usage,
        .help = resolve_help,
        .positionals = &resolve_pos,
    };

    const subs = [_]argparse.SubcommandSpec{
        .{ .name = "probe", .command = &probe_spec },
        .{ .name = "run", .command = &run_spec },
        .{ .name = "resume", .command = &resume_spec },
        .{ .name = "verify", .command = &verify_spec },
        .{ .name = "rollback", .command = &rollback_spec },
        .{ .name = "gc", .command = &gc_spec },
        .{ .name = "retire", .command = &retire_spec },
        .{ .name = "forward", .command = &forward_spec },
        .{ .name = "abi", .command = &abi_spec },
        .{ .name = "status", .command = &status_spec },
        .{ .name = "list", .command = &list_spec },
        .{ .name = "resolve", .command = &resolve_spec },
    };
    const top = argparse.CommandSpec{
        .prog = prog,
        .usage = top_usage,
        .help = top_help,
        .version = version_text,
        .subcommands = &subs,
        .subcommand_dest = "command",
    };

    var outcome = argparse.parse(a, &top, cli_args) catch oom();
    switch (outcome) {
        .action_done, .usage_error => exitParse(a, &outcome),
        .ok => |*parsed| {
            defer parsed.deinit(a);
            const name = parsed.subcommand_name.?;
            const sub = parsed.subcommand().?;
            if (std.mem.eql(u8, name, "resolve")) return cmdResolve(a, sub);
            if (std.mem.eql(u8, name, "status")) return cmdStatus(a, sub, env);
            if (std.mem.eql(u8, name, "probe")) return cmdProbe(a, sub, env);
            if (std.mem.eql(u8, name, "retire")) return cmdRetire(a, sub, env);
            if (std.mem.eql(u8, name, "rollback")) return cmdRollback(a, sub, env);
            if (std.mem.eql(u8, name, "forward")) return cmdForward(a, sub, env);
            if (std.mem.eql(u8, name, "abi")) return cmdAbi(a, sub);
            if (std.mem.eql(u8, name, "gc")) return cmdGc(a, sub, env);
            if (std.mem.eql(u8, name, "run")) return cmdRun(a, sub, env);
            if (std.mem.eql(u8, name, "resume")) return cmdResume(a, sub, env);
            if (std.mem.eql(u8, name, "verify")) return cmdVerify(a, sub, env);
            if (std.mem.eql(u8, name, "list")) return cmdList(a, sub, env);
            unreachable;
        },
    }
}

/// The entry point: run the command the arguments name, and return its
/// exit status.
pub fn main(init: std.process.Init.Minimal) u8 {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const a = arena_state.allocator();
    const all = init.args.toSlice(a) catch return 2;
    const args: []const []const u8 = if (all.len > 1) @ptrCast(all[1..]) else &.{};
    const env: probe.Env = .{ .envp = init.environ.block.slice.ptr };
    // Only a replaceable build reads the test clock. The release binary
    // does not import that file, so a leaked value cannot move a run id
    // or a journal timestamp.
    if (comptime common.atomic.replaceable) @import("testnow.zig").bind(a, env);
    // Only the -Dtest-ops test artifact can emulate a file system's ACLs.
    if (comptime common.atomic.replaceable) @import("aclmodel.zig").installFromEnv(env);

    // Internal: the live-tree snapshot as JSON, for the golden tests.
    if (args.len == 2 and std.mem.eql(u8, args[0], "__snapshot")) {
        const snap = @import("livecheck.zig").snapshot(a, args[1]) catch |err| refuse("{s}", .{osError(a, err, args[1])});
        cli.put(1, json.dumps(a, snap, 2, true) catch return 1);
        cli.put(1, "\n");
        return 0;
    }
    // The user-namespace sandbox re-executes this program.
    if (args.len > 0 and std.mem.eql(u8, args[0], probe.sandbox_command)) return probe.sandboxMain(a, env, args[1..]);

    return runCli(a, args, env);
}

pub var last_why: []const u8 = "";

test {
    _ = @import("run.zig");
    _ = @import("publish.zig");
    _ = @import("swap.zig");
    _ = @import("soname.zig");
    _ = @import("abi.zig");
    _ = forward_mod;
    _ = abicmd;
    _ = @import("livecheck.zig");
    _ = @import("discover.zig");
    _ = @import("builders.zig");
    _ = @import("verify.zig");
    _ = @import("inuse.zig");
    _ = generations;
    _ = listsize;
    _ = unfinished;
    _ = admin;
    _ = engine;
    _ = modulefile;
    _ = pyfmt;
    _ = probe;
}

test "optionLike takes a negative number for a value, as argparse 3.14 does" {
    for ([_][]const u8{ "--grace-hours", "--", "-h", "-x", "-.", "-.x", "--5", "-inf" }) |w|
        try std.testing.expect(argparse.optionLike(w, .py314));
    for ([_][]const u8{ "", "-", "5", "-5", "-0", "-.5", "-1e3", "-5x" }) |w|
        try std.testing.expect(!argparse.optionLike(w, .py314));
}

test "with a default, --state-root is in brackets and the usage wraps as argparse 3.14 prints it" {
    const expect = std.testing.expectEqualStrings;
    try expect(status_usage_default, status_help_default[0..status_usage_default.len]);
    try expect("usage: eb-staged-rebuild list [-h] [--state-root STATE_ROOT]\n", StateRoot.bracketed(list_usage_plain));
    try expect(
        \\usage: eb-staged-rebuild list [-h] [--state-root STATE_ROOT] [--unpublished]
        \\                              [--json]
        \\
    , StateRoot.bracketed(list_usage));
    try expect(
        \\usage: eb-staged-rebuild resume [-h] [--state-root STATE_ROOT]
        \\                                [--lock-timeout LOCK_TIMEOUT] [--verify]
        \\                                [--force]
        \\                                run_id
        \\
    , StateRoot.bracketed(resume_usage));
    try expect(
        \\usage: eb-staged-rebuild verify [-h] [--state-root STATE_ROOT]
        \\                                [--lock-timeout LOCK_TIMEOUT]
        \\                                STAGE
        \\
    , StateRoot.bracketed(verify_usage));
    try expect(
        \\usage: eb-staged-rebuild rollback [-h] [--state-root STATE_ROOT]
        \\                                  [--lock-timeout LOCK_TIMEOUT] [--dry-run]
        \\                                  (run_id | --latest | --to GEN)
        \\
    , StateRoot.bracketed(rollback_usage));
    try expect(
        \\usage: eb-staged-rebuild gc [-h] [--state-root STATE_ROOT]
        \\                            [--grace-hours GRACE_HOURS] [--dry-run]
        \\                            [--lock-timeout LOCK_TIMEOUT]
        \\                            [--usage-log USAGE_LOG]
        \\                            [--eb-keep-logs EB_KEEP_LOGS]
        \\                            [--metrics-file PATH] [--include-failed] [--json]
        \\                            [--keep N] [--check-in-use]
        \\
    , StateRoot.bracketed(gc_usage));
    try expect(
        \\usage: eb-staged-rebuild status [-h] [--state-root STATE_ROOT] [--unfinished]
        \\                                [--json]
        \\                                [run_id]
        \\
    , StateRoot.bracketed(status_usage_unfinished));
    try expect(
        \\usage: eb-staged-rebuild retire [-h] [--state-root STATE_ROOT]
        \\                                --module-file MODULE_FILE [--reason REASON]
        \\                                [--dry-run] [--usage-log USAGE_LOG]
        \\                                [--eb-keep-logs EB_KEEP_LOGS]
        \\                                [--ledger-config LEDGER_CONFIG]
        \\                                [--moved-to MOVED_TO]
        \\                                [--lock-timeout LOCK_TIMEOUT]
        \\
    , StateRoot.bracketed(retire_usage));
    try expect(comptime StateRoot.bracketed(gc_usage) ++ gc_help[gc_usage.len..], StateRoot.bracketed(gc_help));
}

test "run help includes --build-dir" {
    try std.testing.expect(std.mem.indexOf(u8, run_usage, "[--build-dir DIR]") != null);
    try std.testing.expect(std.mem.indexOf(u8, run_help, "--build-dir DIR") != null);
}

test "a lock timeout is a finite float" {
    try std.testing.expectEqual(@as(f64, 0), try parseLockTimeout("0"));
    try std.testing.expectEqual(@as(f64, 1.5), try parseLockTimeout(" 1.5 "));
    try std.testing.expectEqual(@as(f64, -1), try parseLockTimeout("-1"));
    try std.testing.expectEqual(@as(f64, 2), try parseLockTimeout("2"));
    try std.testing.expectError(error.NotFinite, parseLockTimeout("nan"));
    try std.testing.expectError(error.NotFinite, parseLockTimeout("inf"));
    try std.testing.expectError(error.NotFinite, parseLockTimeout("-inf"));
    try std.testing.expectError(error.InvalidFloat, parseLockTimeout("nope"));

    const a = std.testing.allocator;
    const opts = [_]argparse.OptionSpec{lock_opt};
    const spec = argparse.CommandSpec{
        .prog = "eb-staged-rebuild",
        .usage = "usage\n",
        .help = "",
        .options = &opts,
    };
    // `-inf` is option-like, so argparse only hands it to the validator as `--lock-timeout=-inf`.
    const cases = [_]struct { argv: []const []const u8, raw: []const u8, detail: ?[]const u8 }{
        .{ .argv = &.{ "--lock-timeout", "0" }, .raw = "0", .detail = null },
        .{ .argv = &.{ "--lock-timeout", " 1.5 " }, .raw = " 1.5 ", .detail = null },
        .{ .argv = &.{ "--lock-timeout", "-1" }, .raw = "-1", .detail = null },
        .{ .argv = &.{ "--lock-timeout", "2" }, .raw = "2", .detail = null },
        .{ .argv = &.{ "--lock-timeout", "nan" }, .raw = "nan", .detail = "--lock-timeout is not a finite number" },
        .{ .argv = &.{ "--lock-timeout", "inf" }, .raw = "inf", .detail = "--lock-timeout is not a finite number" },
        .{ .argv = &.{"--lock-timeout=-inf"}, .raw = "-inf", .detail = "--lock-timeout is not a finite number" },
        .{ .argv = &.{ "--lock-timeout", "nope" }, .raw = "nope", .detail = "invalid float value: 'nope'" },
    };
    for (cases) |case| {
        var outcome = try argparse.parse(a, &spec, case.argv);
        defer outcome.deinit(a);
        if (case.detail) |detail| {
            switch (outcome) {
                .usage_error => |*err| {
                    const prefix = "argument --lock-timeout: ";
                    try std.testing.expect(std.mem.startsWith(u8, err.message, prefix));
                    try std.testing.expectEqualStrings(detail, err.message[prefix.len..]);
                },
                else => return error.TestUnexpectedResult,
            }
        } else {
            switch (outcome) {
                .ok => |*parsed| try std.testing.expectEqualStrings(case.raw, parsed.value("lock-timeout").?),
                else => return error.TestUnexpectedResult,
            }
        }
    }
}

test "parseBytes trims whitespace and accepts every u128 value" {
    try std.testing.expectEqual(@as(u128, 4096), try parseBytes(" \t4096\n"));
    try std.testing.expectEqual(@as(u128, 18446744073709551616), try parseBytes("18446744073709551616"));
    try std.testing.expectEqual(std.math.maxInt(u128), try parseBytes("340282366920938463463374607431768211455"));
    try std.testing.expectError(error.NotAnInteger, parseBytes("340282366920938463463374607431768211456"));
    try std.testing.expectEqual(@as(u128, 0), try parseBytes("-0"));
    try std.testing.expectError(error.BelowZero, parseBytes("-1"));
    try std.testing.expectError(error.BelowZero, parseBytes("-340282366920938463463374607431768211456000"));
    try std.testing.expectError(error.NotAnInteger, parseBytes("-"));
    try std.testing.expectError(error.NotAnInteger, parseBytes("-1x"));
    try std.testing.expectError(error.BelowZero, parseBytes(" -1 "));
    try std.testing.expectError(error.NotAnInteger, parseBytes("   "));
}

test "list keeps the develop usage unless help or --unpublished is present" {
    try std.testing.expect(!listShowsNewOptions(&.{ "list", "--state-root", "/st" }));
    try std.testing.expect(!listShowsNewOptions(&.{ "list", "--json" }));
    try std.testing.expect(!listShowsNewOptions(&.{ "list", "--", "--unpublished" }));
    try std.testing.expect(!listShowsNewOptions(&.{ "status", "--unpublished" }));
    try std.testing.expect(!listShowsNewOptions(&.{ "list", "--state-root", "-h" }));
    try std.testing.expect(!listShowsNewOptions(&.{ "list", "--state-root", "--help" }));
    try std.testing.expect(!listShowsNewOptions(&.{ "list", "--state-root", "--unpublished" }));
    try std.testing.expect(!listShowsNewOptions(&.{ "list", "--state", "-h" }));
    try std.testing.expect(!listShowsNewOptions(&.{ "list", "--st", "--help" }));
    try std.testing.expect(!listShowsNewOptions(&.{ "list", "--s", "--unpublished" }));
    try std.testing.expect(!listShowsNewOptions(&.{ "list", "--state-roo", "-h" }));
    try std.testing.expect(!listShowsNewOptions(&.{ "list", "--state-root", "--unp" }));
    try std.testing.expect(!listShowsNewOptions(&.{ "list", "--st", "--he" }));
    try std.testing.expect(!listShowsNewOptions(&.{ "list", "--state-root", "/st", "--j" }));
    try std.testing.expect(!listShowsNewOptions(&.{ "list", "--unp=x" }));
    try std.testing.expect(listShowsNewOptions(&.{ "list", "--he" }));
    try std.testing.expect(listShowsNewOptions(&.{ "list", "--h" }));
    try std.testing.expect(listShowsNewOptions(&.{ "list", "--state-root", "/st", "--unp" }));
    try std.testing.expect(listShowsNewOptions(&.{ "list", "--state", "/st", "--u", "--j" }));
    try std.testing.expect(listShowsNewOptions(&.{ "list", "--state", "/st", "-h" }));
    try std.testing.expect(listShowsNewOptions(&.{ "list", "--state=/tmp", "-h" }));
    try std.testing.expect(listShowsNewOptions(&.{ "list", "--state-root=/tmp", "-h" }));
    try std.testing.expect(listShowsNewOptions(&.{ "list", "--state", "/st", "--unpublished" }));
    try std.testing.expect(listShowsNewOptions(&.{ "list", "--unpublished" }));
    try std.testing.expect(listShowsNewOptions(&.{ "list", "--state-root", "/st", "--json", "--unpublished" }));
    try std.testing.expect(listShowsNewOptions(&.{ "list", "--state-root", "/st", "-h" }));
    try std.testing.expect(listShowsNewOptions(&.{ "list", "--state-root", "/st", "--help" }));
    try std.testing.expect(listShowsNewOptions(&.{ "list", "-h" }));
    try std.testing.expect(listShowsNewOptions(&.{ "list", "--help" }));
    try std.testing.expect(std.mem.indexOf(u8, list_help, "--unpublished") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_help_plain, "--unpublished") == null);
}

// A read can update atime without moving ctime, so the digest leaves atime out.
// An idempotent chmod to 0600 moves ctime and leaves mode and mtime unchanged,
// so the digest keeps ctime.
fn stateRootDigest(a: Allocator, root: []const u8) ![std.crypto.hash.sha2.Sha256.digest_length]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    try hashStateDir(&hasher, a, root, "");
    var out: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    hasher.final(&out);
    return out;
}

fn hashStateMeta(hasher: *std.crypto.hash.sha2.Sha256, rel: []const u8, st: fsx.Stat) void {
    hasher.update(rel);
    var buf: [256]u8 = undefined;
    const meta = std.fmt.bufPrint(&buf, " {x} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d}\n", .{
        st.mode, st.nlink, st.uid, st.gid, st.size, st.ino, st.dev, st.mtime.sec, st.mtime.nsec, st.ctime.sec, st.ctime.nsec,
    }) catch unreachable;
    hasher.update(meta);
}

fn hashStateDir(hasher: *std.crypto.hash.sha2.Sha256, a: Allocator, dir_path: []const u8, rel: []const u8) !void {
    const fd = try pathwalk.openDir(dir_path, false);
    defer sys.close(fd);
    const flags = linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT | linux.AT.STATX_DONT_SYNC;
    hashStateMeta(hasher, rel, try fsx.statAtFlags(fd, ".", flags, fsx.default_statx_mask));
    var names: std.ArrayList([]const u8) = .empty;
    var dir_buf: [64 * 1024]u8 align(8) = undefined;
    var it = fsx.DirIter.initBorrowed(fd, &dir_buf);
    while (try it.next()) |e| {
        if (e.name.len == 0 or std.mem.eql(u8, e.name, ".") or std.mem.eql(u8, e.name, "..")) continue;
        names.append(a, a.dupe(u8, e.name) catch oom()) catch oom();
    }
    std.mem.sort([]const u8, names.items, {}, lessName);
    for (names.items) |name| {
        const child_rel = if (rel.len == 0) name else std.fmt.allocPrint(a, "{s}/{s}", .{ rel, name }) catch oom();
        const child = std.fs.path.join(a, &.{ dir_path, name }) catch oom();
        const st = try fsx.statAtFlags(fd, name, flags, fsx.default_statx_mask);
        if (st.isLink()) {
            hashStateMeta(hasher, child_rel, st);
            var buf: [sys.path_max]u8 = undefined;
            var zb: [sys.path_max:0]u8 = undefined;
            const n = try sys.call(linux.readlinkat, .{ fd, (try sys.z(&zb, name)).ptr, &buf, buf.len });
            if (n == 0 or n >= buf.len) return error.NameTooLong;
            hasher.update(buf[0..n]);
            continue;
        }
        if (st.isDir()) {
            try hashStateDir(hasher, a, child, child_rel);
            continue;
        }
        hashStateMeta(hasher, child_rel, st);
        if (!st.isReg()) continue;
        const opened = try fsx.openRegularNoAtime(fd, name, false);
        defer sys.close(opened.fd);
        hasher.update(try fsx.readAll(a, opened.fd, 8 << 20));
    }
}

const capture_tag = "esr-capture-out";

/// A new, empty file for one capture, unlinked as soon as it is open.
/// Each call gets its own file, and closing the descriptor frees it.
fn openCaptureFile(a: Allocator) !sys.fd_t {
    const path = try @import("scratch_test.zig").alloc(a, capture_tag);
    defer a.free(path);
    // TRUNC empties a file that an earlier process with this pid left.
    const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true }, 0o600);
    errdefer sys.close(fd);
    try sys.unlinkat(fsx.cwd, path, 0);
    return fd;
}

fn readCapture(a: Allocator, fd: sys.fd_t) ![]u8 {
    if (linux.lseek(fd, 0, linux.SEEK.SET) != 0) return error.Unreadable;
    return fsx.readAll(a, fd, 1 << 16);
}

fn captureList(a: Allocator, args: []const []const u8, env: probe.Env) !struct { code: u8, out: []u8 } {
    const fd = try openCaptureFile(a);
    defer sys.close(fd);
    const saved = try sys.call(linux.dup, .{@as(linux.fd_t, 1)});
    const saved_fd: linux.fd_t = @intCast(saved);
    defer sys.close(saved_fd);
    _ = try sys.call(linux.dup2, .{ fd, @as(linux.fd_t, 1) });
    const code = runCli(a, args, env);
    _ = sys.call(linux.dup2, .{ saved_fd, @as(linux.fd_t, 1) }) catch unreachable;
    return .{ .code = code, .out = try readCapture(a, fd) };
}

test "each capture file keeps only its own output and leaves no name behind" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const path = try @import("scratch_test.zig").alloc(a, capture_tag);

    const first = try openCaptureFile(a);
    defer sys.close(first);
    try sys.writeAll(first, "first capture, long output\n");
    const second = try openCaptureFile(a);
    defer sys.close(second);
    try sys.writeAll(second, "second\n");
    try sys.writeAll(first, "tail\n");

    try std.testing.expectEqualStrings("first capture, long output\ntail\n", try readCapture(a, first));
    try std.testing.expectEqualStrings("second\n", try readCapture(a, second));
    try std.testing.expect(fsx.statAt(fsx.cwd, path, false) == error.NotFound);

    const root = try @import("scratch_test.zig").alloc(a, "esr-capture-own");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    try writeListJournal(a, root, "r10", "{\"schema\":2,\"run_id\":\"r10\",\"state\":\"built\",\"software\":\"/sw\"}\n");
    const parent = try std.fs.path.join(a, &.{ root, "generations" });
    try mkdirList(parent);
    const generation = try std.fs.path.join(a, &.{ parent, "r10" });
    try mkdirList(generation);

    var empty_env: [1:null]?[*:0]const u8 = .{null};
    const env: probe.Env = .{ .envp = &empty_env };
    const listed = try captureList(a, &.{ "list", "--state-root", root, "--unpublished" }, env);
    try std.testing.expectEqual(@as(u8, 0), listed.code);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "built        r10  {s}\n", .{admin.abspath(a, generation)}), listed.out);
    const none = try captureList(a, &.{ "list", "--state-root", try std.fs.path.join(a, &.{ root, "nosuch" }) }, env);
    try std.testing.expectEqual(@as(u8, 0), none.code);
    try std.testing.expectEqualStrings("no generations\n", none.out);
    try std.testing.expect(fsx.statAt(fsx.cwd, path, false) == error.NotFound);
}

fn runListQuiet(a: Allocator, args: []const []const u8, env: probe.Env) !u8 {
    const sink = try sys.openat(fsx.cwd, "/dev/null", .{ .ACCMODE = .WRONLY }, 0);
    defer sys.close(sink);
    const saved = try sys.call(linux.dup, .{@as(linux.fd_t, 1)});
    const saved_fd: linux.fd_t = @intCast(saved);
    defer sys.close(saved_fd);
    _ = try sys.call(linux.dup2, .{ sink, @as(linux.fd_t, 1) });
    defer {
        _ = sys.call(linux.dup2, .{ saved_fd, @as(linux.fd_t, 1) }) catch 0;
    }
    return runCli(a, args, env);
}

fn mkdirList(path: []const u8) !void {
    var zb: [sys.path_max:0]u8 = undefined;
    const rc = linux.mkdirat(fsx.cwd, (try sys.z(&zb, path)).ptr, 0o755);
    if (linux.errno(rc) == .SUCCESS or linux.errno(rc) == .EXIST) return;
    return error.MakeDir;
}

fn writeListJournal(a: Allocator, root: []const u8, dir: []const u8, body: []const u8) !void {
    try admin.makeRunDir(a, root, dir);
    const path = try std.fs.path.join(a, &.{ root, "runs", dir, "journal.json" });
    const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    defer sys.close(fd);
    try sys.writeAll(fd, body);
}

test "list --unpublished leaves the state root unchanged" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try @import("scratch_test.zig").alloc(a, "esr-list-unchanged");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};

    const listed = try std.fmt.allocPrint(a, "{{\"schema\":2,\"run_id\":\"r10\",\"state\":\"built\",\"software\":\"/sw\"}}\n", .{});
    try writeListJournal(a, root, "r10", listed);
    const parent = try std.fs.path.join(a, &.{ root, "generations" });
    try mkdirList(parent);
    try mkdirList(try std.fs.path.join(a, &.{ parent, "r10" }));

    const done = try std.fmt.allocPrint(a, "{{\"schema\":2,\"run_id\":\"done\",\"state\":\"complete\",\"software\":\"/sw\"}}\n", .{});
    try writeListJournal(a, root, "done", done);
    try mkdirList(try std.fs.path.join(a, &.{ parent, "done" }));

    const missing = try std.fmt.allocPrint(a, "{{\"schema\":2,\"run_id\":\"gone\",\"state\":\"failed\",\"software\":\"/sw\"}}\n", .{});
    try writeListJournal(a, root, "gone", missing);

    const linked = try std.fmt.allocPrint(a, "{{\"schema\":2,\"run_id\":\"link\",\"state\":\"failed\",\"software\":\"/sw\"}}\n", .{});
    try writeListJournal(a, root, "link", linked);
    const link = try std.fs.path.join(a, &.{ parent, "link" });
    var target_z: [sys.path_max:0]u8 = undefined;
    var link_z: [sys.path_max:0]u8 = undefined;
    const rc = linux.symlinkat((try sys.z(&target_z, parent)).ptr, fsx.cwd, (try sys.z(&link_z, link)).ptr);
    try std.testing.expect(linux.errno(rc) == .SUCCESS);

    var empty_env: [1:null]?[*:0]const u8 = .{null};
    const env: probe.Env = .{ .envp = &empty_env };
    const before = try stateRootDigest(a, root);
    try std.testing.expectEqual(@as(u8, 0), try runListQuiet(a, &.{ "list", "--state-root", root, "--unpublished" }, env));
    const after_text = try stateRootDigest(a, root);
    try std.testing.expectEqualSlices(u8, &before, &after_text);
    try std.testing.expectEqual(@as(u8, 0), try runListQuiet(a, &.{ "list", "--state-root", root, "--unpublished", "--json" }, env));
    const after_json = try stateRootDigest(a, root);
    try std.testing.expectEqualSlices(u8, &before, &after_json);
    try std.testing.expectEqual(@as(u8, 0), try runListQuiet(a, &.{ "list", "--state-root", root, "--unp", "--j" }, env));
    const after_prefix = try stateRootDigest(a, root);
    try std.testing.expectEqualSlices(u8, &before, &after_prefix);
    try std.testing.expectEqual(@as(u8, 0), try runListQuiet(a, &.{ "list", "--state-root", root }, env));
    const after_plain = try stateRootDigest(a, root);
    try std.testing.expectEqualSlices(u8, &before, &after_plain);

    const rows = generations.unpublished(a, root, listJournals(a, root));
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expectEqualStrings("r10", rows[0].run);
}

test "list --unpublished reads journals from the absolute state root" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try mkdirList(".zig-cache");
    const base = try std.fmt.allocPrint(a, ".zig-cache/esr-absroot-{d}", .{linux.getpid()});
    const outside = try std.fmt.allocPrint(a, "/tmp/esr-absroot-out-{d}", .{linux.getpid()});
    fsx.deleteTree(a, fsx.cwd, base) catch {};
    fsx.deleteTree(a, fsx.cwd, outside) catch {};
    defer fsx.deleteTree(a, fsx.cwd, base) catch {};
    defer fsx.deleteTree(a, fsx.cwd, outside) catch {};

    const lex = try std.fs.path.join(a, &.{ base, "lex" });
    const followed = try std.fs.path.join(a, &.{ outside, "lex" });
    // Distinct install paths make the plain listing name the directory it opened.
    // The journal at the lexical root names lex_live. A symlink walk names followed_live.
    const lex_live = try std.fmt.allocPrint(a, "/tmp/esr-absroot-lex-{d}", .{linux.getpid()});
    const followed_live = try std.fmt.allocPrint(a, "/tmp/esr-absroot-followed-{d}", .{linux.getpid()});
    const lex_body = try std.fmt.allocPrint(a, "{{\"schema\":2,\"run_id\":\"r10\",\"state\":\"built\",\"software\":\"/sw\",\"modules_plan\":[{{\"live_software\":\"{s}\",\"retired\":\"{s}-old\"}}]}}\n", .{ lex_live, lex_live });
    const followed_body = try std.fmt.allocPrint(a, "{{\"schema\":2,\"run_id\":\"r10\",\"state\":\"publishing\",\"software\":\"/sw\",\"modules_plan\":[{{\"live_software\":\"{s}\",\"retired\":\"{s}-old\"}}]}}\n", .{ followed_live, followed_live });
    try writeListJournal(a, lex, "r10", lex_body);
    try mkdirList(try std.fs.path.join(a, &.{ lex, "generations" }));
    try mkdirList(try std.fs.path.join(a, &.{ lex, "generations", "r10" }));
    try writeListJournal(a, followed, "r10", followed_body);
    try mkdirList(try std.fs.path.join(a, &.{ outside, "real" }));

    const jump = try std.fs.path.join(a, &.{ base, "jump" });
    var target_z: [sys.path_max:0]u8 = undefined;
    var link_z: [sys.path_max:0]u8 = undefined;
    const rc = linux.symlinkat((try sys.z(&target_z, try std.fs.path.join(a, &.{ outside, "real" }))).ptr, fsx.cwd, (try sys.z(&link_z, jump)).ptr);
    try std.testing.expect(linux.errno(rc) == .SUCCESS);

    var empty_env: [1:null]?[*:0]const u8 = .{null};
    const env: probe.Env = .{ .envp = &empty_env };
    const crossed = try std.fmt.allocPrint(a, "{s}/jump/../lex", .{base});
    const missing = try std.fmt.allocPrint(a, "{s}/nosuch/../lex", .{base});
    try std.testing.expect(std.mem.indexOf(u8, crossed, "/../") != null);
    try std.testing.expect(std.mem.indexOf(u8, missing, "/../") != null);
    const want_path = try std.fs.path.join(a, &.{ admin.abspath(a, lex), "generations", "r10" });
    const want = try std.fmt.allocPrint(a, "built        r10  {s}\n", .{want_path});
    for ([_][]const u8{ crossed, missing }) |root| {
        const got = try captureList(a, &.{ "list", "--state-root", root, "--unpublished" }, env);
        try std.testing.expectEqual(@as(u8, 0), got.code);
        try std.testing.expectEqualStrings(want, got.out);
        try std.testing.expect(std.fs.path.isAbsolute(want_path));
        try std.testing.expect(std.mem.indexOf(u8, got.out, "publishing") == null);
    }
    // Plain list keeps the path as given. The symlink walk reaches followed_live.
    // A missing component before ".." opens nothing, so the lexical journal stays unread.
    const plain_lex = try captureList(a, &.{ "list", "--state-root", lex }, env);
    try std.testing.expectEqual(@as(u8, 0), plain_lex.code);
    try std.testing.expect(std.mem.indexOf(u8, plain_lex.out, lex_live) != null);
    try std.testing.expect(std.mem.indexOf(u8, plain_lex.out, followed_live) == null);
    const plain_crossed = try captureList(a, &.{ "list", "--state-root", crossed }, env);
    try std.testing.expectEqual(@as(u8, 0), plain_crossed.code);
    try std.testing.expect(std.mem.indexOf(u8, plain_crossed.out, followed_live) != null);
    try std.testing.expect(std.mem.indexOf(u8, plain_crossed.out, lex_live) == null);
    const plain_missing = try captureList(a, &.{ "list", "--state-root", missing }, env);
    try std.testing.expectEqual(@as(u8, 0), plain_missing.code);
    try std.testing.expectEqualStrings("no generations\n", plain_missing.out);
    try std.testing.expect(std.mem.indexOf(u8, plain_missing.out, lex_live) == null);
}

test "probe help includes --no-create" {
    try std.testing.expect(std.mem.indexOf(u8, probe_usage, "[--no-create]") != null);
    try std.testing.expect(std.mem.indexOf(u8, probe_help, "--no-create") != null);
    try std.testing.expect(std.mem.indexOf(u8, probe_usage, "[--require-eb]") != null);
    try std.testing.expect(std.mem.indexOf(u8, probe_help, "--require-eb") != null);
}

test "osError names a non-regular file without an errno" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("not a regular file: '/x'", osError(arena.allocator(), error.NotRegularFile, "/x"));
}

test "ownedJournals names each run directory, and listJournals reads a journal others may write" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try @import("scratch_test.zig").alloc(a, "esr-owned-journals");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    for ([_][]const u8{ "r1", "r2" }) |run| {
        // makeRunDir gives runs and the run directory mode 0700 whatever
        // the umask of the test process is.
        try admin.makeRunDir(a, root, run);
        const path = try std.fs.path.join(a, &.{ root, "runs", run, "journal.json" });
        const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600);
        defer sys.close(fd);
        try sys.writeAll(fd, try a.print("{{\"schema\": 2, \"run_id\": \"{s}\", \"state\": \"complete\", \"modules_plan\": []}}\n", .{run}));
    }
    const owned = ownedJournals(a, root);
    try std.testing.expectEqual(@as(usize, 2), owned.len);
    try std.testing.expectEqualStrings("r1", owned[0].run);
    try std.testing.expectEqualStrings("r2", owned[1].run);
    try std.testing.expectEqualStrings("r2", pyfmt.get(owned[1].journal, "run_id").?.str);

    // A listing that only prints is not stopped by a journal that group or
    // others may write; ownedJournals and runJournals refuse it.
    const loose = try std.fs.path.join(a, &.{ root, "runs", "r2", "journal.json" });
    var zb: [sys.path_max:0]u8 = undefined;
    try std.testing.expect(linux.errno(linux.chmod((try sys.z(&zb, loose)).ptr, 0o666)) == .SUCCESS);
    const plain = listJournals(a, root);
    try std.testing.expectEqual(@as(usize, 2), plain.len);
    try std.testing.expectEqualStrings("r2", pyfmt.get(plain[1], "run_id").?.str);
}

test "listAsksSize reads --size and leaves --s to --state-root" {
    try std.testing.expect(listAsksSize(&.{ "list", "--size" }));
    try std.testing.expect(listAsksSize(&.{ "list", "--state-root", "/st", "--siz" }));
    try std.testing.expect(listAsksSize(&.{ "list", "--si", "--state-root", "/st" }));
    try std.testing.expect(listAsksSize(&.{ "list", "--size=1" }));
    try std.testing.expect(!listAsksSize(&.{ "list", "--s", "/st" }));
    try std.testing.expect(!listAsksSize(&.{ "list", "--s=/st" }));
    try std.testing.expect(!listAsksSize(&.{ "list", "--state-root", "--size" }));
    try std.testing.expect(!listAsksSize(&.{ "list", "--s", "--size" }));
    try std.testing.expect(!listAsksSize(&.{ "list", "--", "--size" }));
    try std.testing.expect(!listAsksSize(&.{ "status", "--size" }));
    try std.testing.expect(!listAsksSize(&.{ "list", "--sizes" }));
    try std.testing.expect(std.mem.indexOf(u8, list_help, "--size") == null);
    try std.testing.expect(std.mem.indexOf(u8, list_help_plain, "--size") == null);
    try std.testing.expect(std.mem.indexOf(u8, list_help_size, "--size") != null);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const kept = keepShortStateRoot(a, &.{ "list", "--size", "--s", "--s", "--s=/x" });
    try std.testing.expectEqualStrings("--state-root", kept[2]);
    try std.testing.expectEqualStrings("--s", kept[3]);
    try std.testing.expectEqualStrings("--state-root=/x", kept[4]);
}

test "list --size reports the bytes of each listed install" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try @import("scratch_test.zig").alloc(a, "esr-list-size-cli");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    try mkdirList(root);
    const software = try std.fs.path.join(a, &.{ root, "software" });
    const live = try std.fs.path.join(a, &.{ software, "demo", "1" });
    const hidden = try std.fs.path.join(a, &.{ software, "demo", ".1.r1" });
    try mkdirList(software);
    try mkdirList(try std.fs.path.join(a, &.{ software, "demo" }));
    try mkdirList(live);
    try mkdirList(hidden);
    const state = try std.fs.path.join(a, &.{ root, "state" });
    const body = try std.fmt.allocPrint(a, "{{\"schema\":2,\"run_id\":\"r1\",\"state\":\"complete\",\"software\":\"{s}\",\"modules_plan\":[{{\"live_software\":\"{s}\",\"retired\":\"{s}\",\"published_at\":0}}]}}\n", .{ software, live, hidden });
    try writeListJournal(a, state, "r1", body);
    const payload = try std.fs.path.join(a, &.{ live, "PAYLOAD" });
    const fd = try sys.openat(fsx.cwd, payload, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    try sys.writeAll(fd, "12345");
    sys.close(fd);
    const old = try std.fs.path.join(a, &.{ hidden, "PAYLOAD" });
    const fd2 = try sys.openat(fsx.cwd, old, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    try sys.writeAll(fd2, "12");
    sys.close(fd2);

    var empty_env: [1:null]?[*:0]const u8 = .{null};
    const env: probe.Env = .{ .envp = &empty_env };
    const plain = try captureList(a, &.{ "list", "--state-root", state }, env);
    try std.testing.expectEqual(@as(u8, 0), plain.code);
    const plain_copy = try a.dupe(u8, plain.out);
    const want_plain = try std.fmt.allocPrint(a, "demo/1  {s}\n" ++
        "  live         -                     -  verify -\n" ++
        "  original     -                     -  verify -  {s}\n", .{ live, hidden });
    try std.testing.expectEqualStrings(want_plain, plain_copy);

    const sized = try captureList(a, &.{ "list", "--s", state, "--size" }, env);
    try std.testing.expectEqual(@as(u8, 0), sized.code);
    const want_sized = try std.fmt.allocPrint(a, "demo/1  {s}\n" ++
        "  live         -                     -  verify -  5 bytes\n" ++
        "  original     -                     -  verify -  {s}  2 bytes\n" ++
        "7 bytes in total.\n", .{ live, hidden });
    try std.testing.expectEqualStrings(want_sized, sized.out);

    const doc = try captureList(a, &.{ "list", "--state-root", state, "--size", "--json" }, env);
    try std.testing.expectEqual(@as(u8, 0), doc.code);
    try std.testing.expect(std.mem.indexOf(u8, doc.out, "\"kind\": \"list-size\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, doc.out, "\"total\": 7") != null);

    const un = try std.fs.path.join(a, &.{ state, "generations" });
    try mkdirList(un);
    try mkdirList(try std.fs.path.join(a, &.{ un, "u1" }));
    try writeListJournal(a, state, "u1", "{\"schema\":2,\"run_id\":\"u1\",\"state\":\"built\",\"software\":\"/sw\"}\n");
    const staged = try std.fs.path.join(a, &.{ un, "u1", "PAYLOAD" });
    const fd3 = try sys.openat(fsx.cwd, staged, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    try sys.writeAll(fd3, "abc");
    sys.close(fd3);
    const udoc = try captureList(a, &.{ "list", "--state-root", state, "--unpublished", "--size", "--json" }, env);
    try std.testing.expectEqual(@as(u8, 0), udoc.code);
    try std.testing.expect(std.mem.indexOf(u8, udoc.out, "\"bytes\": 3") != null);
    try std.testing.expect(std.mem.indexOf(u8, udoc.out, "\"total\": 3") != null);
    const uplain = try captureList(a, &.{ "list", "--state-root", state, "--unpublished", "--json" }, env);
    try std.testing.expect(std.mem.indexOf(u8, uplain.out, "bytes") == null);
}

test "statusAsksUnfinished reads only --unfinished on status" {
    try std.testing.expect(statusAsksUnfinished(&.{ "status", "--unfinished" }));
    try std.testing.expect(statusAsksUnfinished(&.{ "status", "--state-root", "/st", "--json", "--unfinished" }));
    try std.testing.expect(statusAsksUnfinished(&.{ "status", "--unfinished=1" }));
    try std.testing.expect(!statusAsksUnfinished(&.{ "status", "--u" }));
    try std.testing.expect(!statusAsksUnfinished(&.{ "status", "--unfinishe" }));
    try std.testing.expect(!statusAsksUnfinished(&.{ "status", "--unfinishedx" }));
    try std.testing.expect(!statusAsksUnfinished(&.{ "status", "--state-root", "--unfinished" }));
    try std.testing.expect(!statusAsksUnfinished(&.{ "status", "--s", "--unfinished" }));
    try std.testing.expect(!statusAsksUnfinished(&.{ "status", "--", "--unfinished" }));
    try std.testing.expect(!statusAsksUnfinished(&.{ "list", "status", "--unfinished" }));
    try std.testing.expect(!statusAsksUnfinished(&.{}));
    try std.testing.expect(std.mem.indexOf(u8, status_help, "--unfinished") == null);
    try std.testing.expect(std.mem.indexOf(u8, status_help_default, "--unfinished") == null);
    try std.testing.expect(std.mem.indexOf(u8, status_help_unfinished, "--unfinished") != null);
}

test "status --unfinished lists the runs that need an operator and their next command" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try @import("scratch_test.zig").alloc(a, "esr-status-unfinished-cli");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    try mkdirList(root);
    const software = try std.fs.path.join(a, &.{ root, "software" });
    const live = try std.fs.path.join(a, &.{ software, "1" });
    const hidden = try std.fs.path.join(a, &.{ software, ".1.r3" });
    try mkdirList(software);
    try mkdirList(live);
    try mkdirList(hidden);
    const stamp = try std.fs.path.join(a, &.{ hidden, ".eb-staged-rebuild-complete" });
    const fd = try sys.openat(fsx.cwd, stamp, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    try sys.writeAll(fd, "{\"run_id\":\"r3\"}\n");
    sys.close(fd);
    const state = try std.fs.path.join(a, &.{ root, "state" });
    try writeListJournal(a, state, "r1", "{\"schema\":2,\"run_id\":\"r1\",\"state\":\"failed\",\"backend\":\"bwrap\"}\n");
    try writeListJournal(a, state, "r2", "{\"schema\":2,\"run_id\":\"r2\",\"state\":\"complete\",\"backend\":\"bwrap\"}\n");
    const stamped = try std.fmt.allocPrint(a, "{{\"schema\":2,\"run_id\":\"r3\",\"state\":\"complete\",\"backend\":\"bwrap\",\"modules_plan\":[{{\"rel\":\"demo/1\",\"status\":\"published\",\"live_software\":\"{s}\",\"retired\":\"{s}\"}}]}}\n", .{ live, hidden });
    try writeListJournal(a, state, "r3", stamped);
    try writeListJournal(a, state, "r4", "{\"schema\":2,\"run_id\":\"r4\",\"state\":\"rolling_back\",\"rollback_to\":\"r2\",\"backend\":\"bwrap\"}\n");

    var empty_env: [1:null]?[*:0]const u8 = .{null};
    const env: probe.Env = .{ .envp = &empty_env };
    const plain = try captureList(a, &.{ "status", "--state-root", state }, env);
    try std.testing.expectEqual(@as(u8, 0), plain.code);
    try std.testing.expect(std.mem.indexOf(u8, plain.out, "r2  complete") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.out, "next:") == null);

    var root_word: std.ArrayList(u8) = .empty;
    unfinished.appendWord(a, &root_word, state);
    const got = try captureList(a, &.{ "status", "--state-root", state, "--unfinished" }, env);
    try std.testing.expectEqual(@as(u8, 0), got.code);
    const w = root_word.items;
    const want = try std.fmt.allocPrint(a, "r1  failed  backend=bwrap  modules=0/0\n" ++
        "  next: eb-staged-rebuild resume --state-root {s} r1\n" ++
        "r3  complete  backend=bwrap  modules=1/1\n" ++
        "  published  demo/1  live={s} retired={s}\n" ++
        "  next: eb-staged-rebuild rollback --state-root {s} r3\n" ++
        "r4  rolling_back  backend=bwrap  modules=0/0\n" ++
        "  next: eb-staged-rebuild rollback --state-root {s} --to r2\n", .{ w, live, hidden, w, w });
    try std.testing.expectEqualStrings(want, got.out);

    const doc = try captureList(a, &.{ "status", "--state-root", state, "--unfinished", "--json" }, env);
    try std.testing.expectEqual(@as(u8, 0), doc.code);
    const parsed = try json.toPy(a, try json.parse(a, doc.out));
    const runs = pyfmt.get(parsed, "runs").?.list;
    try std.testing.expectEqual(@as(usize, 3), runs.len);
    try std.testing.expectEqualStrings("r1", pyfmt.get(runs[0], "run_id").?.str);
    try std.testing.expectEqualStrings("r4", pyfmt.get(runs[2], "run_id").?.str);
    const first = try std.fmt.allocPrint(a, "eb-staged-rebuild resume --state-root {s} r1", .{root_word.items});
    try std.testing.expectEqualStrings(first, pyfmt.get(runs[0], "next").?.str);

    const done = try captureList(a, &.{ "status", "--state-root", state, "--unfinished", "r2" }, env);
    try std.testing.expectEqual(@as(u8, 0), done.code);
    try std.testing.expectEqualStrings("no unfinished runs\n", done.out);

    const one = try captureList(a, &.{ "status", "--state-root", state, "--unfinished", "r1" }, env);
    try std.testing.expectEqual(@as(u8, 0), one.code);
    const want_one = try std.fmt.allocPrint(a, "r1  failed  backend=bwrap  modules=0/0\n  next: {s}\n", .{first});
    try std.testing.expectEqualStrings(want_one, one.out);

    const lock = try std.fs.path.join(a, &.{ state, ".lock" });
    try std.testing.expectEqualStrings("missing", lstatKind(lock));

    const stops = try std.fs.path.join(a, &.{ root, "stops" });
    try writeListJournal(a, stops, "s1", "{\"schema\":2,\"run_id\":\"s1\",\"state\":\"rolling_back\",\"rollback_to\":\"r2\",\"backend\":\"bwrap\",\"landed_stopped\":true}\n");
    try writeListJournal(a, stops, "s2", "{\"schema\":2,\"run_id\":\"s2\",\"state\":\"rolling_back\",\"rollback_to\":\"r2\",\"backend\":\"bwrap\"}\n");
    const held = try captureList(a, &.{ "status", "--state-root", stops, "--unfinished", "s2" }, env);
    try std.testing.expectEqual(@as(u8, 0), held.code);
    try std.testing.expectEqualStrings("s2  rolling_back  backend=bwrap  modules=0/0\n  next: intervention: the run stops for intervention and keeps the landed names\n", held.out);

    const over = try std.fs.path.join(a, &.{ root, "over" });
    try writeListJournal(a, over, "g", "{\"schema\":2,\"run_id\":\"g\",\"state\":\"complete\",\"completed_at\":1,\"backend\":\"bwrap\",\"modules_plan\":[{\"live_software\":\"/sw/a\",\"rel\":\"a\",\"retired\":\"/old/g\",\"status\":\"published\"}]}\n");
    try writeListJournal(a, over, "c", "{\"schema\":2,\"run_id\":\"c\",\"state\":\"complete\",\"completed_at\":2,\"backend\":\"bwrap\",\"landed_stopped\":true,\"modules_plan\":[{\"live_software\":\"/sw/a\",\"rel\":\"a\",\"retired\":\"/old/c\",\"status\":\"published\"}]}\n");
    try writeListJournal(a, over, "r", "{\"schema\":2,\"run_id\":\"r\",\"state\":\"rolling_back\",\"rollback_to\":\"g\",\"backend\":\"bwrap\"}\n");
    const over_got = try captureList(a, &.{ "status", "--state-root", over, "--unfinished", "r" }, env);
    try std.testing.expectEqual(@as(u8, 0), over_got.code);
    try std.testing.expectEqualStrings("r  rolling_back  backend=bwrap  modules=0/0\n  next: intervention: the run stops for intervention and keeps the landed names\n", over_got.out);
    const over_json = try captureList(a, &.{ "status", "--state-root", over, "--unfinished", "--json" }, env);
    try std.testing.expectEqual(@as(u8, 0), over_json.code);
    const over_doc = try json.toPy(a, try json.parse(a, over_json.out));
    for (pyfmt.get(over_doc, "runs").?.list) |run| {
        const next = pyfmt.get(run, "next").?.str;
        try std.testing.expect(std.mem.startsWith(u8, next, "intervention: ") or std.mem.startsWith(u8, next, "eb-staged-rebuild "));
        if (admin.eqlStr(pyfmt.get(run, "run_id"), "r") or admin.eqlStr(pyfmt.get(run, "run_id"), "c"))
            try std.testing.expectEqualStrings("intervention: the run stops for intervention and keeps the landed names", next);
    }
}

fn waitStatusChild(pid: linux.pid_t) !u8 {
    var st: i32 = 0;
    while (true) {
        const wr = linux.waitpid(pid, &st, 0);
        if (linux.errno(wr) == .INTR) continue;
        if (linux.errno(wr) != .SUCCESS) return error.Wait;
        const bits: u32 = @bitCast(st);
        if (!linux.W.IFEXITED(bits)) return error.Wait;
        return linux.W.EXITSTATUS(bits);
    }
}

/// stdout, stderr and the exit status of one invocation.
/// runCli exits the process on a usage error and on a refusal, so the
/// invocation runs in a child.
/// The output files sit in dir, which belongs to one test process.
fn captureStatus(a: Allocator, dir: []const u8, args: []const []const u8, env: probe.Env) !struct { code: u8, out: []u8, err: []u8 } {
    const out_path = try std.fs.path.join(a, &.{ dir, "stdout" });
    const err_path = try std.fs.path.join(a, &.{ dir, "stderr" });
    const out_fd = try sys.openat(fsx.cwd, out_path, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true }, 0o644);
    defer sys.close(out_fd);
    const err_fd = try sys.openat(fsx.cwd, err_path, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true }, 0o644);
    defer sys.close(err_fd);
    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) return error.Fork;
    if (pid_rc == 0) {
        if (linux.errno(linux.dup2(out_fd, 1)) != .SUCCESS) linux.exit_group(97);
        if (linux.errno(linux.dup2(err_fd, 2)) != .SUCCESS) linux.exit_group(97);
        linux.exit_group(runCli(a, args, env));
    }
    const code = try waitStatusChild(@intCast(pid_rc));
    if (linux.lseek(out_fd, 0, linux.SEEK.SET) != 0) return error.Unreadable;
    if (linux.lseek(err_fd, 0, linux.SEEK.SET) != 0) return error.Unreadable;
    return .{
        .code = code,
        .out = try fsx.readAll(a, out_fd, 1 << 16),
        .err = try fsx.readAll(a, err_fd, 1 << 16),
    };
}

fn statusUsageError(a: Allocator, usage: []const u8, message: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{s}eb-staged-rebuild status: error: {s}\n", .{ usage, message });
}

test "status --unfinished parses its options, lists retire and forward records, and refuses a malformed journal" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try @import("scratch_test.zig").alloc(a, "esr-status-unfinished-parse");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    try mkdirList(root);
    const state = try std.fs.path.join(a, &.{ root, "state" });
    try writeListJournal(a, state, "r1", "{\"schema\":2,\"run_id\":\"r1\",\"state\":\"failed\",\"backend\":\"bwrap\"}\n");
    try writeListJournal(a, state, "r2", "{\"schema\":2,\"run_id\":\"r2\",\"state\":\"complete\",\"backend\":\"bwrap\"}\n");
    try writeListJournal(a, state, "r5", "{\"schema\":2,\"run_id\":\"r5\",\"state\":7,\"backend\":\"bwrap\"}\n");

    var empty_env: [1:null]?[*:0]const u8 = .{null};
    const env: probe.Env = .{ .envp = &empty_env };
    const t = std.testing;

    const before = try stateRootDigest(a, state);
    const plain = try captureStatus(a, root, &.{ "status", "--state-root", state }, env);
    try t.expectEqual(@as(u8, 0), plain.code);
    try t.expectEqualStrings("", plain.err);
    try t.expect(std.mem.indexOf(u8, plain.out, "r5  7") != null);

    var root_word: std.ArrayList(u8) = .empty;
    unfinished.appendWord(a, &root_word, state);
    const want = try std.fmt.allocPrint(a, "r1  failed  backend=bwrap  modules=0/0\n  next: eb-staged-rebuild resume --state-root {s} r1\n", .{root_word.items});
    const state_equals = try std.fmt.allocPrint(a, "--state-root={s}", .{state});
    const same = [_][]const []const u8{
        &.{ "status", "--state-root", state, "--unfinished" },
        &.{ "status", "--state-root", state, "--unfinished", "--unfinished" },
        &.{ "status", "--unfinished", "--state-root", state },
        &.{ "status", state_equals, "--unfinished" },
        &.{ "status", "--state-root", state, "--unfinished", "--unfinished", "r1" },
    };
    for (same) |args| {
        const got = try captureStatus(a, root, args, env);
        try t.expectEqual(@as(u8, 0), got.code);
        try t.expectEqualStrings("", got.err);
        try t.expectEqualStrings(want, got.out);
    }

    const json_a = try captureStatus(a, root, &.{ "status", "--state-root", state, "--unfinished", "--json" }, env);
    const json_b = try captureStatus(a, root, &.{ "status", "--state-root", state, "--json", "--unfinished" }, env);
    try t.expectEqual(@as(u8, 0), json_a.code);
    try t.expectEqualStrings("", json_a.err);
    try t.expectEqualStrings(json_a.out, json_b.out);
    const parsed = try json.toPy(a, try json.parse(a, json_a.out));
    const runs = pyfmt.get(parsed, "runs").?.list;
    try t.expectEqual(@as(usize, 1), runs.len);
    try t.expectEqualStrings("r1", pyfmt.get(runs[0], "run_id").?.str);
    try t.expect(pyfmt.get(runs[0], "next") != null);

    const finished_json = try captureStatus(a, root, &.{ "status", "--state-root", state, "--unfinished", "--json", "r2" }, env);
    try t.expectEqual(@as(u8, 0), finished_json.code);
    try t.expectEqualStrings("{\n  \"runs\": []\n}\n", finished_json.out);

    const missing = try captureStatus(a, root, &.{ "status", "--state-root", state, "missing" }, env);
    const missing_u = try captureStatus(a, root, &.{ "status", "--state-root", state, "--unfinished", "missing" }, env);
    try t.expectEqual(@as(u8, 2), missing.code);
    try t.expect(std.mem.indexOf(u8, missing.err, "no journal for missing") != null);
    try t.expectEqual(missing.code, missing_u.code);
    try t.expectEqualStrings("", missing_u.out);
    try t.expectEqualStrings(missing.err, missing_u.err);

    const after_dd = try captureStatus(a, root, &.{ "status", "--state-root", state, "--", "--unfinished" }, env);
    try t.expectEqual(@as(u8, 2), after_dd.code);
    try t.expect(std.mem.indexOf(u8, after_dd.err, "no journal for --unfinished") != null);

    for ([_][]const u8{ "--u", "--unfinishe" }) |short| {
        const got = try captureStatus(a, root, &.{ "status", "--state-root", state, short }, env);
        try t.expectEqual(@as(u8, 2), got.code);
        try t.expectEqualStrings("", got.out);
        try t.expectEqualStrings(try std.fmt.allocPrint(a, "{s}{s}: error: unrecognized arguments: {s}\n", .{ top_usage, prog, short }), got.err);
    }
    const required = "the following arguments are required: --state-root";
    const short_bare = try captureStatus(a, root, &.{ "status", "--u" }, env);
    try t.expectEqual(@as(u8, 2), short_bare.code);
    try t.expectEqualStrings(try statusUsageError(a, status_usage, required), short_bare.err);
    const need_root_u = try captureStatus(a, root, &.{ "status", "--unfinished" }, env);
    try t.expectEqual(@as(u8, 2), need_root_u.code);
    try t.expectEqualStrings(try statusUsageError(a, status_usage_unfinished, required), need_root_u.err);

    const explicit = try captureStatus(a, root, &.{ "status", "--unfinished=1" }, env);
    try t.expectEqual(@as(u8, 2), explicit.code);
    try t.expectEqualStrings("", explicit.out);
    try t.expectEqualStrings(try statusUsageError(a, status_usage_unfinished, "argument --unfinished: ignored explicit argument '1'"), explicit.err);
    const explicit_empty = try captureStatus(a, root, &.{ "status", "--unfinished=" }, env);
    try t.expectEqual(@as(u8, 2), explicit_empty.code);
    try t.expectEqualStrings(try statusUsageError(a, status_usage_unfinished, "argument --unfinished: ignored explicit argument ''"), explicit_empty.err);

    const help = try captureStatus(a, root, &.{ "status", "--help" }, env);
    try t.expectEqual(@as(u8, 0), help.code);
    try t.expectEqualStrings(status_help, help.out);
    const help_u = try captureStatus(a, root, &.{ "status", "--unfinished", "--help" }, env);
    try t.expectEqual(@as(u8, 0), help_u.code);
    try t.expectEqualStrings(status_help_unfinished, help_u.out);

    const root_env = try std.fmt.allocPrintSentinel(a, "EB_STAGED_REBUILD_STATE_ROOT={s}", .{state}, 0);
    var envp: [2:null]?[*:0]const u8 = .{ root_env.ptr, null };
    const with_root: probe.Env = .{ .envp = &envp };
    const from_env_u = try captureStatus(a, root, &.{ "status", "--unfinished" }, with_root);
    try t.expectEqual(@as(u8, 0), from_env_u.code);
    try t.expectEqualStrings(want, from_env_u.out);
    const help_env_u = try captureStatus(a, root, &.{ "status", "--help", "--unfinished" }, with_root);
    try t.expectEqualStrings(StateRoot.of(with_root, status_usage_unfinished, status_help_unfinished).help, help_env_u.out);

    const after = try stateRootDigest(a, state);
    try t.expectEqualSlices(u8, &before, &after);

    const kinds = try std.fs.path.join(a, &.{ root, "kinds" });
    try writeListJournal(a, kinds, "j1", "{\"schema\":2,\"run_id\":\"j1\",\"kind\":\"retire\",\"state\":\"retiring\",\"module_path\":\"/m/demo.lua\",\"software_dir\":\"/sw/demo\",\"ledger_config\":\"/ledger.json\",\"ledger_policy\":{}}\n");
    try writeListJournal(a, kinds, "j2", "{\"schema\":2,\"run_id\":\"j2\",\"kind\":\"retire\",\"state\":\"retired\",\"module_path\":\"/m/demo.lua\",\"software_dir\":\"/sw/demo\"}\n");
    try writeListJournal(a, kinds, "j3", "{\"schema\":2,\"run_id\":\"j3\",\"kind\":\"forward\",\"state\":\"publishing\",\"software\":\"/sw\",\"modules\":\"/mods\",\"module\":\"demo/1\",\"new_target\":\"/base/demo/1\",\"module_file\":\"/mods/demo/1.lua\",\"reason\":\"moved on\",\"modules_plan\":[{\"rel\":\"demo/1\",\"status\":\"published\",\"live_software\":\"/sw/demo/1\",\"retired\":\"/sw/demo/.1.j3\"}]}\n");
    var kinds_word: std.ArrayList(u8) = .empty;
    unfinished.appendWord(a, &kinds_word, kinds);
    const k = kinds_word.items;
    const want_kinds = try std.fmt.allocPrint(a, "j1  retiring  retire  /m/demo.lua\n" ++
        "  software directory /sw/demo\n" ++
        "  next: eb-staged-rebuild retire --state-root {s} --module-file /m/demo.lua\n" ++
        "j3  publishing  forward  demo/1\n" ++
        "  live /sw/demo/1 -> /base/demo/1; before: missing\n" ++
        "  reason: moved on\n" ++
        "  next: eb-staged-rebuild forward --state-root {s} --software /sw --modules /mods --module demo/1 --to /base/demo/1 --module-file /mods/demo/1.lua --reason 'moved on'\n", .{ k, k });
    const listed = try captureStatus(a, root, &.{ "status", "--state-root", kinds, "--unfinished" }, env);
    try t.expectEqual(@as(u8, 0), listed.code);
    try t.expectEqualStrings("", listed.err);
    try t.expectEqualStrings(want_kinds, listed.out);

    const malformed = [_][2][]const u8{
        .{ "{", "not valid JSON" },
        .{ "[1]\n", "not a JSON object" },
        .{ "{\"schema\":9,\"run_id\":\"r1\"}\n", "journal schema 9 is not 2 or 4" },
        .{ "{\"schema\":2,\"run_id\":\"r1\",\"state\":\"failed\",\"modules_plan\":\"nope\"}\n", "journal modules_plan is not a list" },
    };
    for (malformed, 0..) |case, i| {
        const bad = try std.fmt.allocPrint(a, "{s}/bad{d}", .{ root, i });
        try writeListJournal(a, bad, "r1", case[0]);
        const bad_plain = try captureStatus(a, root, &.{ "status", "--state-root", bad }, env);
        const bad_u = try captureStatus(a, root, &.{ "status", "--state-root", bad, "--unfinished" }, env);
        try t.expectEqual(@as(u8, 2), bad_plain.code);
        try t.expect(std.mem.indexOf(u8, bad_plain.err, case[1]) != null);
        try t.expectEqual(bad_plain.code, bad_u.code);
        try t.expectEqualStrings("", bad_u.out);
        try t.expectEqualStrings(bad_plain.err, bad_u.err);
    }
}
