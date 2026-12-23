//! Capability probes. Results describe this machine and this directory,
//! nothing else.
const std = @import("std");
const oom = @import("oom.zig").oom;
const pathwalk = @import("pathwalk.zig");
const linux = std.os.linux;
const common = @import("zig_common");
const main_mod = @import("main.zig");
const run_mod = @import("run.zig");

const sys = common.sys;
const fsx = common.fsx;
const proc = common.proc;
const json = common.json;
const pytext = common.pytext;
const cli = common.cli;
const mount_table = common.mountinfo;
const Allocator = std.mem.Allocator;
const Py = json.Py;

const version_timeout_ms = 30_000;
const capability_timeout_ms = 60_000;
const rename_exchange: u32 = 1 << 1;

/// The hidden subcommand the user-namespace sandbox runs this program as.
pub const sandbox_command = "__userns-sandbox";
/// Conventional exit for a sandbox that could not be set up.
pub const sandbox_setup_exit: u8 = 125;

/// The process environment, read in place.
pub const Env = struct {
    envp: proc.Envp,

    /// The value of the variable `name`, or null when it is not set.
    pub fn get(e: Env, name: []const u8) ?[]const u8 {
        var i: usize = 0;
        while (e.envp[i]) |p| : (i += 1) {
            const entry = std.mem.span(p);
            if (entry.len > name.len and entry[name.len] == '=' and std.mem.startsWith(u8, entry, name)) return entry[name.len + 1 ..];
        }
        return null;
    }
};

const D = std.ArrayList(Py.Entry);

fn put(a: Allocator, d: *D, k: []const u8, v: Py) void {
    for (d.items) |*e| if (std.mem.eql(u8, e.key, k)) {
        e.value = v;
        return;
    };
    d.append(a, .{ .key = k, .value = v }) catch oom();
}

/// The absolute entries of a PATH value, in order, joined by ':'. An empty
/// entry and a relative entry both name a directory under the working
/// directory, which someone other than the operator may be able to write
/// to; no program is taken from there.
pub fn absoluteEntries(a: Allocator, path: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, path, ':');
    while (it.next()) |dir| {
        if (dir.len == 0 or dir[0] != '/') continue;
        if (out.items.len > 0) out.append(a, ':') catch oom();
        out.appendSlice(a, dir) catch oom();
    }
    return out.items;
}

/// The directories a bare program name is looked up in: the absolute
/// entries of PATH, or `/bin:/usr/bin` when PATH is unset.
pub fn searchPath(a: Allocator, env: Env) []const u8 {
    const path = env.get("PATH") orelse return "/bin:/usr/bin";
    return absoluteEntries(a, path);
}

/// execvp-style lookup of a bare name on the absolute entries of PATH. A
/// name that already contains '/' is a path, not a PATH search, and is
/// returned unchanged.
fn whichExec(a: Allocator, env: Env, name: []const u8) ?[]const u8 {
    if (std.mem.findScalar(u8, name, '/') != null) return name;
    return proc.which(a, name, searchPath(a, env)) catch null;
}

fn executableRegular(path: []const u8) bool {
    var zb: [sys.path_max:0]u8 = undefined;
    const z = sys.z(&zb, path) catch return false;
    if (linux.errno(linux.faccessat(linux.AT.FDCWD, z.ptr, linux.X_OK, 0)) != .SUCCESS) return false;
    const st = fsx.statAt(fsx.cwd, path, true) catch return false;
    return st.isReg();
}

/// The path a probe reports for a bare program name: the first absolute
/// PATH entry joined to the name that is an executable regular file, as
/// `shutil.which` spells it. An empty entry and a relative entry are
/// skipped, so a file named `eb`, `bwrap` or `unshare` in the working
/// directory is never the program a probe runs. An unset PATH uses
/// `/bin:/usr/bin`. A PATH with no absolute entry returns null.
fn whichProbe(a: Allocator, env: Env, name: []const u8) ?[]const u8 {
    if (name.len == 0 or std.mem.findScalar(u8, name, '/') != null) return null;
    const path = env.get("PATH") orelse return proc.which(a, name, "/bin:/usr/bin") catch null;
    var it = std.mem.splitScalar(u8, path, ':');
    while (it.next()) |dir| {
        if (dir.len == 0 or dir[0] != '/') continue;
        const cand = std.fs.path.join(a, &.{ dir, name }) catch return null;
        if (executableRegular(cand)) return cand;
        a.free(cand);
    }
    return null;
}

/// proc.run requires an absolute executable. A relative path is joined to
/// the current directory; a bare name is looked up on PATH.
fn runExe(a: Allocator, env: Env, name: []const u8) ?[]const u8 {
    if (name.len > 0 and name[0] == '/') return name;
    if (std.mem.findScalar(u8, name, '/') != null) {
        var rb: [sys.path_max]u8 = undefined;
        const cwd = fsx.realpath(fsx.cwd, ".", &rb) catch return null;
        return std.fs.path.join(a, &.{ cwd, name }) catch null;
    }
    return whichExec(a, env, name);
}

const Ran = union(enum) {
    done: struct { code: i64, stdout: []const u8, stderr: []const u8 },
    failed: []const u8,
};

/// subprocess.run(text=True, timeout=...): the result, or the exception text.
fn run(a: Allocator, env: Env, argv: []const []const u8, timeout_ms: u32) Ran {
    const exe = runExe(a, env, argv[0]) orelse
        return .{ .failed = a.print("[Errno 2] No such file or directory: '{s}'", .{argv[0]}) catch "not found" };
    const r = proc.run(a, exe, argv, env.envp, .{
        .stdout_limit = 16 << 20,
        .stderr_limit = 1 << 20,
        .timeout_ms = timeout_ms,
        .grace_ms = 0,
        .new_session = false,
    }) catch |err| return .{ .failed = switch (err) {
        error.TimedOut => a.print("Command '{s}' timed out after {d} seconds", .{ listRepr(a, argv), timeout_ms / 1000 }) catch "timed out",
        else => a.print("{t}", .{err}) catch "failed",
    } };
    const code: i64 = switch (r.term) {
        .exited => |c| c,
        .signaled => |s| -@as(i64, s),
    };
    return .{ .done = .{
        .code = code,
        .stdout = pytext.decodeReplace(a, r.stdout) catch r.stdout,
        .stderr = pytext.decodeReplace(a, r.stderr) catch r.stderr,
    } };
}

fn listRepr(a: Allocator, argv: []const []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    out.append(a, '[') catch oom();
    for (argv, 0..) |s, i| {
        if (i > 0) out.appendSlice(a, ", ") catch oom();
        out.append(a, '\'') catch oom();
        out.appendSlice(a, s) catch oom();
        out.append(a, '\'') catch oom();
    }
    out.append(a, ']') catch oom();
    return out.items;
}

fn orNone(s: []const u8) Py {
    return if (s.len > 0) Py.s(s) else .null;
}

pub fn probeBwrap(a: Allocator, env: Env) Py {
    var d: D = .empty;
    const path = whichProbe(a, env, "bwrap") orelse {
        put(a, &d, "installed", .{ .bool = false });
        put(a, &d, "usable", .{ .bool = false });
        put(a, &d, "path", .null);
        put(a, &d, "version", .null);
        put(a, &d, "reason", Py.s("bwrap is not installed"));
        return .{ .dict = d.items };
    };
    var version_text: []const u8 = "";
    switch (run(a, env, &.{ path, "--version" }, version_timeout_ms)) {
        .done => |r| if (r.code == 0) {
            version_text = pytext.pyStrip(if (r.stdout.len > 0) r.stdout else r.stderr);
        },
        .failed => {},
    }
    put(a, &d, "installed", .{ .bool = true });
    put(a, &d, "path", Py.s(path));
    put(a, &d, "version", orNone(version_text));
    switch (run(a, env, &.{ path, "--dev-bind", "/", "/", "true" }, capability_timeout_ms)) {
        .done => |r| {
            if (r.code == 0) {
                put(a, &d, "usable", .{ .bool = true });
                put(a, &d, "reason", .null);
                return .{ .dict = d.items };
            }
            const err = pytext.pyStrip(if (r.stderr.len > 0) r.stderr else r.stdout);
            var reason = a.print("bwrap exited {d}", .{r.code}) catch "";
            if (err.len > 0) reason = a.print("{s}: {s}", .{ reason, err }) catch reason;
            put(a, &d, "usable", .{ .bool = false });
            put(a, &d, "reason", Py.s(reason));
        },
        .failed => |why| {
            put(a, &d, "usable", .{ .bool = false });
            put(a, &d, "reason", Py.s(a.print("bwrap probe failed: {s}", .{why}) catch why));
        },
    }
    return .{ .dict = d.items };
}

fn readInt(a: Allocator, path: []const u8) union(enum) { ok: i64, err: []const u8 } {
    const f = pathwalk.openFile(path, true) catch |err| return .{ .err = osText(a, err, path) };
    defer sys.close(f.fd);
    const data = fsx.readAll(a, f.fd, 4096) catch |err| return .{ .err = osText(a, err, path) };
    const s = pytext.pyStrip(data);
    const n = std.fmt.parseInt(i64, s, 10) catch return .{ .err = a.print("invalid literal for int() with base 10: '{s}'", .{s}) catch "invalid literal" };
    return .{ .ok = n };
}

/// Python's str() of an OSError that carries a filename. `main.osError`
/// already formats that text, including an error that is not an OSError.
fn osText(a: Allocator, err: anyerror, path: []const u8) []const u8 {
    return main_mod.osError(a, err, path);
}

fn probeUserNamespaces(a: Allocator) Py {
    var d: D = .empty;
    const path = "/proc/sys/user/max_user_namespaces";
    put(a, &d, "max_user_namespaces", .null);
    put(a, &d, "unprivileged_userns_clone", .null);
    put(a, &d, "readable", .{ .bool = false });
    switch (readInt(a, path)) {
        .ok => |n| {
            put(a, &d, "max_user_namespaces", .{ .int = n });
            put(a, &d, "readable", .{ .bool = true });
        },
        .err => |e| put(a, &d, "error", Py.s(a.print("{s}: {s}", .{ path, e }) catch e)),
    }
    switch (readInt(a, "/proc/sys/kernel/unprivileged_userns_clone")) {
        .ok => |n| put(a, &d, "unprivileged_userns_clone", .{ .int = n }),
        .err => {},
    }
    return .{ .dict = d.items };
}

/// The path of this program, from /proc/self/exe.
pub fn selfExe(a: Allocator) []const u8 {
    var buf: [sys.path_max]u8 = undefined;
    const n = sys.call(linux.readlinkat, .{ linux.AT.FDCWD, "/proc/self/exe", &buf, buf.len }) catch return "/proc/self/exe";
    return a.dupe(u8, buf[0..n]) catch "/proc/self/exe";
}

pub fn probeUsernsSandbox(a: Allocator, env: Env) Py {
    var d: D = .empty;
    const path = whichProbe(a, env, "unshare");
    put(a, &d, "installed", .{ .bool = path != null });
    put(a, &d, "usable", .{ .bool = false });
    put(a, &d, "path", if (path) |p| Py.s(p) else .null);
    put(a, &d, "reason", .null);
    const unshare = path orelse {
        put(a, &d, "reason", Py.s("unshare is not installed"));
        return .{ .dict = d.items };
    };
    const argv = [_][]const u8{ unshare, "--user", "--map-root-user", "--mount", "--fork", "--kill-child", selfExe(a), sandbox_command, "--probe" };
    switch (run(a, env, &argv, capability_timeout_ms)) {
        .done => |r| {
            if (r.code == 0) {
                put(a, &d, "usable", .{ .bool = true });
                return .{ .dict = d.items };
            }
            const detail = pytext.pyStrip(if (r.stderr.len > 0) r.stderr else r.stdout);
            var reason = a.print("user-namespace probe exited {d}", .{r.code}) catch "";
            if (detail.len > 0) reason = a.print("{s}: {s}", .{ reason, detail }) catch reason;
            put(a, &d, "reason", Py.s(reason));
        },
        .failed => |why| put(a, &d, "reason", Py.s(a.print("user-namespace probe failed: {s}", .{why}) catch why)),
    }
    return .{ .dict = d.items };
}

fn isDir(path: []const u8) bool {
    const st = fsx.statAtFlags(fsx.cwd, path, linux.AT.STATX_DONT_SYNC, fsx.type_statx_mask) catch return false;
    return st.isDir();
}

/// filesystem(): the active mount entry covering `path`, matched first by
/// `statx.mnt_id` against `/proc/self/mountinfo` (exact, immune to overmounts
/// and path-prefix ambiguity) and falling back to the deepest covering target
/// with full kernel octal unescaping.
fn filesystem(a: Allocator, path: []const u8) Py {
    const base = if (isDir(path)) path else blk: {
        const dn = std.fs.path.dirname(path) orelse "";
        break :blk if (dn.len > 0) dn else ".";
    };
    var rb: [sys.path_max]u8 = undefined;
    const target = a.dupe(u8, fsx.realpath(fsx.cwd, base, &rb) catch base) catch base;
    const target_mnt_id: u64 = if (fsx.statAtFlags(fsx.cwd, target, linux.AT.STATX_DONT_SYNC, fsx.meta_statx_mask)) |st| st.mnt_id else |_| 0;
    var d: D = .empty;
    const f = pathwalk.openFile("/proc/self/mountinfo", true) catch |err| {
        put(a, &d, "error", Py.s(osText(a, err, "/proc/self/mountinfo")));
        put(a, &d, "path", Py.s(target));
        return .{ .dict = d.items };
    };
    defer sys.close(f.fd);
    const data = fsx.readAll(a, f.fd, 16 << 20) catch "";
    const list = mount_table.entries(a, data) catch &.{};
    const by_id: ?mount_table.Entry = mount_table.findById(list, target_mnt_id);
    const chosen = by_id orelse mount_table.holdingMount(list, target);
    if (chosen) |m| {
        var best: D = .empty;
        put(a, &best, "device", Py.s(m.source));
        put(a, &best, "mount", Py.s(m.target));
        put(a, &best, "fstype", Py.s(m.fstype));
        put(a, &best, "path", Py.s(target));
        return .{ .dict = best.items };
    }
    put(a, &d, "path", Py.s(target));
    put(a, &d, "fstype", .null);
    return .{ .dict = d.items };
}

fn strerror(e: linux.E) []const u8 {
    return common.sys.errnoText(e) orelse @tagName(e);
}

fn mkdir(a: Allocator, p: []const u8) !void {
    _ = a;
    var zb: [sys.path_max:0]u8 = undefined;
    _ = try sys.call(linux.mkdirat, .{ linux.AT.FDCWD, (try sys.z(&zb, p)).ptr, @as(linux.mode_t, 0o777) });
}

fn writeFile(p: []const u8, data: []const u8) !void {
    const fd = try sys.openat(fsx.cwd, p, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o666);
    defer sys.close(fd);
    try sys.writeAll(fd, data);
}

/// os.makedirs(path, exist_ok=True).
fn makedirs(a: Allocator, p: []const u8) !void {
    if (isDir(p)) return;
    if (std.fs.path.dirname(p)) |parent| if (parent.len > 0 and !isDir(parent)) try makedirs(a, parent);
    mkdir(a, p) catch |err| switch (err) {
        error.Exists => if (!isDir(p)) return err,
        else => return err,
    };
}

pub fn probeRenameExchange(a: Allocator, directory: []const u8) !Py {
    // A file where the probed path is reports the same EEXIST mkdir would.
    // A directory that cannot be opened (mode 000) reports that error on
    // this path. When the probed directory exists and is writable, the
    // scratch for renameat2 is created inside it so probing `/tmp` or a
    // user prefix under a root-owned parent does not touch the parent.
    // When it is read-only (such as a sealed mode 0555 version directory)
    // or absent, the scratch is created in its parent on the same
    // filesystem so a sealed directory is not written into and an absent
    // path does not create the live prefix.
    var exists = false;
    var dir_dev: u64 = 0;
    if (directory.len > 0) {
        if (fsx.statAtFlags(fsx.cwd, directory, linux.AT.SYMLINK_NOFOLLOW | linux.AT.STATX_DONT_SYNC, fsx.meta_statx_mask)) |st| {
            if (!st.isDir()) return error.Exists;
            if (pathwalk.openDir(directory, false)) |fd| {
                sys.close(fd);
            } else |err| return err;
            exists = true;
            dir_dev = st.dev;
        } else |err| switch (err) {
            error.NotFound => {},
            else => return err,
        }
    }
    const parent_dir = std.fs.path.dirname(directory) orelse directory;
    // Mount facts may come from a parent when this path is absent, but the
    // reported path stays the directory the caller named.
    const fs = filesystem(a, if (exists) directory else parent_dir);
    var d: D = .empty;
    for (fs.dict) |e| put(a, &d, e.key, e.value);
    put(a, &d, "ok", .{ .bool = false });
    put(a, &d, "errno", .null);
    put(a, &d, "error", .null);
    put(a, &d, "flag", .{ .int = rename_exchange });
    const parent = if (exists)
        fsx.mkdtemp(a, directory, ".rename-exchange-") catch |err| switch (err) {
            error.AccessDenied, error.ReadOnly => blk: {
                if (std.mem.eql(u8, parent_dir, directory)) return err;
                const pst = fsx.statAtFlags(fsx.cwd, parent_dir, linux.AT.STATX_DONT_SYNC, fsx.meta_statx_mask) catch return err;
                if (pst.dev != dir_dev) return err;
                break :blk try fsx.mkdtemp(a, parent_dir, ".rename-exchange-");
            },
            else => return err,
        }
    else
        try fsx.mkdtemp(a, parent_dir, ".rename-exchange-");
    errdefer fsx.deleteTree(a, fsx.cwd, parent) catch {};
    const left = try std.fs.path.join(a, &.{ parent, "left" });
    const right = try std.fs.path.join(a, &.{ parent, "right" });
    attempt: {
        mkdir(a, left) catch |err| {
            osFail(a, &d, err, left);
            break :attempt;
        };
        mkdir(a, right) catch |err| {
            osFail(a, &d, err, right);
            break :attempt;
        };
        const lm = std.fs.path.join(a, &.{ left, "mark" }) catch break :attempt;
        writeFile(lm, "L") catch |err| {
            osFail(a, &d, err, lm);
            break :attempt;
        };
        writeFile(std.fs.path.join(a, &.{ right, "mark" }) catch break :attempt, "R") catch |err| {
            osFail(a, &d, err, right);
            break :attempt;
        };
        var zl: [sys.path_max:0]u8 = undefined;
        var zr: [sys.path_max:0]u8 = undefined;
        const rc = linux.renameat2(linux.AT.FDCWD, (sys.z(&zl, left) catch break :attempt).ptr, linux.AT.FDCWD, (sys.z(&zr, right) catch break :attempt).ptr, .{ .EXCHANGE = true });
        const e = linux.errno(rc);
        if (e == .SUCCESS) {
            const f = pathwalk.openFile(lm, true) catch break :attempt;
            defer sys.close(f.fd);
            const got = fsx.readAll(a, f.fd, 16) catch "";
            const swapped = std.mem.eql(u8, got, "R");
            put(a, &d, "ok", .{ .bool = swapped });
            if (!swapped) put(a, &d, "error", Py.s("renameat2 returned 0 but the directories did not exchange"));
        } else {
            put(a, &d, "errno", .{ .int = @backingInt(e) });
            put(a, &d, "error", Py.s(strerror(e)));
        }
    }
    try fsx.deleteTree(a, fsx.cwd, parent);
    return .{ .dict = d.items };
}

fn osFail(a: Allocator, d: *D, err: anyerror, path: []const u8) void {
    const n: i64 = switch (err) {
        error.NotFound => 2,
        error.AccessDenied => 13,
        error.Exists => 17,
        error.NoSpace => 28,
        error.ReadOnly => 30,
        else => 5,
    };
    put(a, d, "errno", .{ .int = n });
    put(a, d, "error", Py.s(osText(a, err, path)));
}

const keys_from_source = [_]struct { v: [3]i64, present: bool }{
    .{ .v = .{ 5, 3, 0 }, .present = false },
    .{ .v = .{ 5, 3, 1 }, .present = false },
    .{ .v = .{ 5, 4, 0 }, .present = true },
    .{ .v = .{ 5, 4, 1 }, .present = true },
    .{ .v = .{ 5, 4, 2 }, .present = true },
};

/// parse_framework_version: "framework: X.Y.Z", else "This is EasyBuild X.Y.Z".
fn parseFrameworkVersion(t: []const u8) ?[3]i64 {
    for ([_][]const u8{ "framework:", "This is EasyBuild" }) |lead| {
        var from: usize = 0;
        while (std.mem.findPos(u8, t, from, lead)) |at| : (from = at + 1) {
            var i = at + lead.len;
            const ws = i;
            while (i < t.len and pytext.pyWhitespace(t[i])) i += 1;
            if (std.mem.eql(u8, lead, "This is EasyBuild") and i == ws) continue;
            var v: [3]i64 = undefined;
            var ok = true;
            for (0..3) |k| {
                const s = i;
                while (i < t.len and std.ascii.isDigit(t[i])) i += 1;
                if (i == s) {
                    ok = false;
                    break;
                }
                v[k] = std.fmt.parseInt(i64, t[s..i], 10) catch {
                    ok = false;
                    break;
                };
                if (k < 2) {
                    if (i >= t.len or t[i] != '.') {
                        ok = false;
                        break;
                    }
                    i += 1;
                }
            }
            if (ok) return v;
        }
    }
    return null;
}

/// The program `importBwrapKeys` gives to `python -c`. `-c` puts the working
/// directory first on sys.path as '', so a `json.py` or an `easybuild`
/// package in the directory the operator stands in would be imported, as
/// the account that runs the probe, in place of the real one. The code
/// takes '' and '.' off sys.path before any import that reads sys.path,
/// then every entry that names the working directory. `sys` is built in,
/// and `os` is loaded during interpreter startup, before sys.path holds
/// ''. PYTHONPATH stays in effect, since EasyBuild is often found through
/// it; `-I` would drop it, and `-P` needs Python 3.11.
const bwrap_keys_code =
    "import sys\n" ++
    "sys.path[:] = [p for p in sys.path if p not in ('', '.')]\n" ++
    "import os\n" ++
    "here = os.path.realpath(os.getcwd())\n" ++
    "sys.path[:] = [p for p in sys.path if os.path.realpath(p) != here]\n" ++
    "import json\n" ++
    "import easybuild.tools.bwrap as b\n" ++
    "print(json.dumps(sorted(b._bwrap_info)))\n";

fn importBwrapKeys(a: Allocator, env: Env, eb_path: []const u8) ?[]const Py {
    var rb: [sys.path_max]u8 = undefined;
    const real = fsx.realpath(fsx.cwd, eb_path, &rb) catch return null;
    const dir = std.fs.path.dirname(real) orelse return null;
    var python = std.fs.path.join(a, &.{ dir, "python3" }) catch return null;
    if (!isFileFollow(python)) python = std.fs.path.join(a, &.{ dir, "python" }) catch return null;
    if (!isFileFollow(python)) return null;
    const r = switch (run(a, env, &.{ python, "-c", bwrap_keys_code }, capability_timeout_ms)) {
        .done => |x| x,
        .failed => return null,
    };
    if (r.code != 0) return null;
    const v = json.parse(a, pytext.pyStrip(r.stdout)) catch return null;
    if (v != .array) return null;
    const out = a.alloc(Py, v.array.len) catch return null;
    for (v.array, 0..) |item, i| {
        if (item != .string) return null;
        out[i] = Py.s(json.decodeCache(a, item.string) catch return null);
    }
    return out;
}

fn isFileFollow(p: []const u8) bool {
    const st = fsx.statAtFlags(fsx.cwd, p, linux.AT.STATX_DONT_SYNC, fsx.type_statx_mask) catch return false;
    return st.isReg();
}

fn probeEasybuild(a: Allocator, env: Env, eb: []const u8) Py {
    var d: D = .empty;
    const path: ?[]const u8 = if (std.mem.findScalar(u8, eb, '/') == null) whichProbe(a, env, eb) else (if (isFileFollow(eb)) eb else null);
    put(a, &d, "eb", Py.s(eb));
    put(a, &d, "path", if (path) |p| Py.s(p) else .null);
    put(a, &d, "found", .{ .bool = path != null });
    put(a, &d, "version_text", .null);
    put(a, &d, "framework_version", .null);
    put(a, &d, "bwrap_info_keys", .null);
    put(a, &d, "keys_source", .null);
    put(a, &d, "stage_path_keys", .null);
    put(a, &d, "legacy_layout_versions", .{ .list = a.dupe(Py, &.{ Py.s("5.3.0"), Py.s("5.3.1") }) catch &.{} });
    put(a, &d, "reason", .null);
    const p = path orelse {
        put(a, &d, "reason", Py.s(a.print("{s} was not found on PATH. Install EasyBuild and put eb on PATH, as https://docs.easybuild.io/installation/ describes, or pass --eb with its path", .{eb}) catch eb));
        return .{ .dict = d.items };
    };
    const exe = if (p[0] == '/') p else blk: {
        var rb: [sys.path_max]u8 = undefined;
        const cwd = fsx.realpath(fsx.cwd, ".", &rb) catch ".";
        break :blk std.fs.path.join(a, &.{ cwd, p }) catch p;
    };
    const r = switch (run(a, env, &.{ exe, "--version" }, capability_timeout_ms)) {
        .done => |x| x,
        .failed => |why| {
            put(a, &d, "reason", Py.s(why));
            return .{ .dict = d.items };
        },
    };
    var parts: std.ArrayList([]const u8) = .empty;
    if (r.stdout.len > 0) parts.append(a, r.stdout) catch oom();
    if (r.stderr.len > 0) parts.append(a, r.stderr) catch oom();
    const t = std.mem.join(a, "\n", parts.items) catch "";
    put(a, &d, "version_text", orNone(pytext.pyStrip(t)));
    if (r.code != 0) {
        put(a, &d, "reason", Py.s(a.print("eb --version exited {d}", .{r.code}) catch ""));
        return .{ .dict = d.items };
    }
    const version = parseFrameworkVersion(t);
    if (version) |v| put(a, &d, "framework_version", .{ .list = a.dupe(Py, &.{ .{ .int = v[0] }, .{ .int = v[1] }, .{ .int = v[2] } }) catch &.{} });
    if (importBwrapKeys(a, env, exe)) |keys| {
        put(a, &d, "bwrap_info_keys", .{ .list = keys });
        put(a, &d, "keys_source", Py.s("imported"));
        var present = false;
        for (keys) |k| if (std.mem.eql(u8, k.str, "bwrap_installpath_software")) {
            present = true;
        };
        put(a, &d, "stage_path_keys", .{ .bool = present });
        return .{ .dict = d.items };
    }
    if (version) |v| for (keys_from_source) |row| if (std.mem.eql(i64, &row.v, &v)) {
        put(a, &d, "keys_source", Py.s("source-table"));
        put(a, &d, "stage_path_keys", .{ .bool = row.present });
        put(a, &d, "bwrap_info_keys", .null);
        return .{ .dict = d.items };
    };
    put(a, &d, "keys_source", Py.s("unknown"));
    put(a, &d, "stage_path_keys", .null);
    put(a, &d, "reason", Py.s("this EasyBuild version was not read and its bwrap keys could not be imported"));
    return .{ .dict = d.items };
}

/// probe_all: every probe, under the keys of the Python tool's JSON:
/// bwrap, user_namespaces, userns_sandbox, rename_exchange, easybuild,
/// filesystem and flock.
pub fn probeAll(a: Allocator, env: Env, directory: []const u8, eb: []const u8) !Py {
    var d: D = .empty;
    put(a, &d, "bwrap", probeBwrap(a, env));
    put(a, &d, "user_namespaces", probeUserNamespaces(a));
    put(a, &d, "userns_sandbox", probeUsernsSandbox(a, env));
    put(a, &d, "rename_exchange", try probeRenameExchange(a, directory));
    put(a, &d, "easybuild", probeEasybuild(a, env, eb));
    put(a, &d, "filesystem", filesystem(a, directory));
    var fl: D = .empty;
    put(a, &fl, "method", Py.s("flock"));
    put(a, &fl, "scope", Py.s("one kernel, the host that runs this process"));
    put(a, &fl, "cross_node", Py.s("unmeasured"));
    put(a, &d, "flock", .{ .dict = fl.items });
    return .{ .dict = d.items };
}

fn get(v: Py, k: []const u8) ?Py {
    if (v != .dict) return null;
    for (v.dict) |e| if (std.mem.eql(u8, e.key, k)) return e.value;
    return null;
}

fn truthy(v: ?Py) bool {
    const x = v orelse return false;
    return switch (x) {
        .null => false,
        .bool => |b| b,
        .int => |n| n != 0,
        .float => |f| f != 0,
        .str => |s| s.len > 0,
        .list => |l| l.len > 0,
        .dict => |l| l.len > 0,
    };
}

fn strOf(a: Allocator, v: ?Py) []const u8 {
    const x = v orelse return "None";
    return switch (x) {
        .null => "None",
        .bool => |b| if (b) "True" else "False",
        .int => |n| a.print("{d}", .{n}) catch "",
        .str => |s| s,
        else => json.dumps(a, x, 0, false) catch "",
    };
}

/// _print_probe: the human-readable report.
pub fn printText(a: Allocator, r: Py) void {
    const bwrap = get(r, "bwrap").?;
    const ns = get(r, "user_namespaces").?;
    const userns = get(r, "userns_sandbox").?;
    const ex = get(r, "rename_exchange").?;
    const eb = get(r, "easybuild").?;
    const fs = get(r, "filesystem") orelse Py{ .dict = &.{} };
    var o: std.ArrayList(u8) = .empty;
    o.print(a, "bwrap: {s}\n", .{if (truthy(get(bwrap, "usable"))) "usable" else "not usable"}) catch oom();
    if (truthy(get(bwrap, "version"))) o.print(a, "  version: {s}\n", .{strOf(a, get(bwrap, "version"))}) catch oom();
    if (truthy(get(bwrap, "reason"))) o.print(a, "  reason: {s}\n", .{strOf(a, get(bwrap, "reason"))}) catch oom();
    o.print(a, "user.max_user_namespaces: {s}\n", .{strOf(a, get(ns, "max_user_namespaces"))}) catch oom();
    if (get(ns, "unprivileged_userns_clone")) |v| if (v != .null) o.print(a, "kernel.unprivileged_userns_clone: {s}\n", .{strOf(a, v)}) catch oom();
    o.print(a, "user-namespace sandbox: {s}\n", .{if (truthy(get(userns, "usable"))) "usable" else "not usable"}) catch oom();
    if (truthy(get(userns, "reason"))) o.print(a, "  reason: {s}\n", .{strOf(a, get(userns, "reason"))}) catch oom();
    const fstype = if (truthy(get(ex, "fstype"))) get(ex, "fstype") else get(fs, "fstype");
    o.print(a, "RENAME_EXCHANGE: {s}", .{if (truthy(get(ex, "ok"))) "yes" else "no"}) catch oom();
    if (truthy(fstype)) o.print(a, " on {s}", .{strOf(a, fstype)}) catch oom();
    o.append(a, '\n') catch oom();
    if (truthy(get(ex, "error"))) o.print(a, "  {s}\n", .{strOf(a, get(ex, "error"))}) catch oom();
    if (truthy(get(eb, "found"))) {
        var rendered: []const u8 = "unknown";
        if (get(eb, "framework_version")) |v| if (truthy(v)) {
            var parts: std.ArrayList([]const u8) = .empty;
            for (v.list) |x| parts.append(a, strOf(a, x)) catch oom();
            rendered = std.mem.join(a, ".", parts.items) catch "unknown";
        };
        o.print(a, "EasyBuild framework: {s}\n", .{rendered}) catch oom();
        o.print(a, "  bwrap stage-path keys: {s} ({s})\n", .{ strOf(a, get(eb, "stage_path_keys")), strOf(a, get(eb, "keys_source")) }) catch oom();
    } else {
        o.print(a, "EasyBuild: {s}\n", .{strOf(a, get(eb, "reason"))}) catch oom();
    }
    const mount = if (truthy(get(fs, "mount"))) strOf(a, get(fs, "mount")) else "";
    const fl = a.print("filesystem: {s} {s}", .{ strOf(a, get(fs, "fstype")), mount }) catch "";
    o.appendSlice(a, std.mem.trimEnd(u8, fl, " \t\n\r\x0b\x0c")) catch oom();
    o.append(a, '\n') catch oom();
    o.appendSlice(a, "lock: local flock lock plus POSIX record lock; cross-node coherence unmeasured\n") catch oom();
    cli.put(1, o.items);
}

// ---- the sandbox, run inside unshare --user --mount ------------------------

const MS_RDONLY = 1;
const MS_REMOUNT = 1 << 5;
const MS_BIND = 1 << 12;
const MS_REC = 1 << 14;
const MS_PRIVATE = 1 << 18;
const MS_NOSUID = 1 << 1;
const MS_NODEV = 1 << 2;
const MS_NOEXEC = 1 << 3;
const MS_NOATIME = 1 << 10;
const MS_NODIRATIME = 1 << 11;
const MS_RELATIME = 1 << 21;

// statfs f_flags bits from zig_common.fsprofile.ST (linux/statfs.h).
const ST = common.fsprofile.ST;

/// The mount(2) flags for the statfs FLAGS of a mount that a user namespace
/// locks: a bind remount inside one that leaves any of them out fails with
/// EPERM, so the read-only remount carries them over, as bwrap does.
fn lockedMountFlags(flags: usize) u32 {
    var out: u32 = 0;
    if (flags & ST.nosuid != 0) out |= MS_NOSUID;
    if (flags & ST.nodev != 0) out |= MS_NODEV;
    if (flags & ST.noexec != 0) out |= MS_NOEXEC;
    if (flags & ST.noatime != 0) out |= MS_NOATIME;
    if (flags & ST.nodiratime != 0) out |= MS_NODIRATIME;
    if (flags & ST.relatime != 0) out |= MS_RELATIME;
    return out;
}

test "the read-only remount keeps the flags a user namespace locks" {
    try std.testing.expectEqual(@as(u32, 0), lockedMountFlags(0));
    // /dev/shm on a common host: rw,nosuid,nodev,relatime.
    try std.testing.expectEqual(@as(u32, MS_NOSUID | MS_NODEV | MS_RELATIME), lockedMountFlags(ST.nosuid | ST.nodev | ST.relatime));
    try std.testing.expectEqual(
        @as(u32, MS_NOSUID | MS_NODEV | MS_NOEXEC | MS_NOATIME | MS_NODIRATIME | MS_RELATIME),
        lockedMountFlags(ST.nosuid | ST.nodev | ST.noexec | ST.noatime | ST.nodiratime | ST.relatime),
    );
    // ST_RDONLY (0x1) and the bits mount(2) has no lock for are not carried.
    try std.testing.expectEqual(@as(u32, 0), lockedMountFlags(0x1 | 0x40 | 0x80));
}

fn mountRaw(source: ?[*:0]const u8, target: [*:0]const u8, flags: u32) linux.E {
    return linux.errno(linux.mount(source, target, null, flags, 0));
}

/// The sandbox setup the Python tool's userns_sandbox module does: the
/// --read-only mounts, then the command as the caller; --probe checks a
/// read-only mount and the return to the caller's ids.
pub fn sandboxMain(a: Allocator, env: Env, args: []const []const u8) u8 {
    const prefix = "eb-staged-rebuild user namespace: ";
    var read_only: std.ArrayList([]const u8) = .empty;
    var probe_only = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--probe")) {
            probe_only = true;
        } else if (std.mem.eql(u8, args[i], "--read-only") and i + 1 < args.len) {
            i += 1;
            read_only.append(a, args[i]) catch oom();
        } else if (std.mem.startsWith(u8, args[i], "--read-only=")) {
            read_only.append(a, args[i]["--read-only=".len..]) catch oom();
        } else break;
    }
    var command = args[i..];
    if (command.len > 0 and std.mem.eql(u8, command[0], "--")) command = command[1..];
    const e = mountRaw(null, "/", MS_REC | MS_PRIVATE);
    if (e != .SUCCESS) {
        cli.err(prefix ++ "mount /: {s}\n", .{strerror(e)});
        return sandbox_setup_exit;
    }
    if (probe_only) {
        // tempfile.gettempdir(): TMPDIR, TEMP, TMP, then /tmp.
        const tmp = blk: {
            for ([_][]const u8{ "TMPDIR", "TEMP", "TMP" }) |k| if (env.get(k)) |v| if (v.len > 0 and isDir(v)) break :blk v;
            break :blk "/tmp";
        };
        const root = fsx.mkdtemp(a, tmp, "tmp") catch |err| {
            cli.err(prefix ++ "{t}\n", .{err});
            return sandbox_setup_exit;
        };
        defer {
            var zroot: [sys.path_max:0]u8 = undefined;
            if (sys.z(&zroot, root)) |zr| {
                _ = linux.umount2(zr.ptr, 0);
            } else |_| {}
            fsx.deleteTree(a, fsx.cwd, root) catch {};
        }
        if (protect(a, root)) |msg| {
            cli.err(prefix ++ "{s}\n", .{msg});
            return sandbox_setup_exit;
        }
        const probe_file = std.fs.path.join(a, &.{ root, "must-fail" }) catch return sandbox_setup_exit;
        if (sys.openat(fsx.cwd, probe_file, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o666)) |fd| {
            sys.close(fd);
            cli.err(prefix ++ "read-only bind mount remained writable\n", .{});
            return sandbox_setup_exit;
        } else |err| switch (err) {
            error.ReadOnly => {},
            else => {
                cli.err(prefix ++ "{t}\n", .{err});
                return sandbox_setup_exit;
            },
        }
        if (dropToCaller(a)) |msg| {
            cli.err(prefix ++ "{s}\n", .{msg});
            return sandbox_setup_exit;
        }
        return 0;
    }
    for (read_only.items) |p| if (protect(a, p)) |msg| {
        cli.err(prefix ++ "{s}\n", .{msg});
        return sandbox_setup_exit;
    };
    if (command.len == 0) {
        cli.err(prefix ++ "no sandbox command was supplied\n", .{});
        return sandbox_setup_exit;
    }
    if (dropToCaller(a)) |msg| {
        cli.err(prefix ++ "{s}\n", .{msg});
        return sandbox_setup_exit;
    }
    // os.execvpe(command[0], command, os.environ): a PATH search for a name.
    const exe = if (std.mem.findScalar(u8, command[0], '/') != null) command[0] else (whichExec(a, env, command[0]) orelse {
        cli.err(prefix ++ "[Errno 2] No such file or directory\n", .{});
        return sandbox_setup_exit;
    });
    const zargv = a.allocSentinel(?[*:0]const u8, command.len, null) catch return sandbox_setup_exit;
    for (command, 0..) |x, k| zargv[k] = (a.dupeSentinel(u8, x, 0) catch return sandbox_setup_exit).ptr;
    const zexe = a.dupeSentinel(u8, exe, 0) catch return sandbox_setup_exit;
    const rc = linux.execve(zexe.ptr, zargv.ptr, env.envp);
    cli.err(prefix ++ "exec {s}: {s}\n", .{ command[0], strerror(linux.errno(rc)) });
    return sandbox_setup_exit;
}

/// Linux `struct mount_attr` for `mount_setattr(2)`. Invoked via `syscall5`
/// directly (Zig 0.17.1's `std.os.linux.mount_setattr` wrapper takes 3 args).
const MountAttr = extern struct {
    attr_set: u64 = 0,
    attr_clr: u64 = 0,
    propagation: u64 = 0,
    userns_fd: u64 = 0,
};

fn remountSubtreeReadonly(a: Allocator, target: []const u8) ?[]const u8 {
    const f = pathwalk.openFile("/proc/self/mountinfo", true) catch |err|
        return a.print("open /proc/self/mountinfo: {s}", .{osText(a, err, "/proc/self/mountinfo")}) catch "mountinfo failed";
    defer sys.close(f.fd);
    const data = fsx.readAll(a, f.fd, 16 << 20) catch return "mountinfo read failed";
    const list = mount_table.entries(a, data) catch return "mountinfo parse failed";
    var saw_target = false;
    for (list) |m| {
        if (!mount_table.mountCovers(target, m.target)) continue;
        if (std.mem.eql(u8, m.target, target)) saw_target = true;
        var zb: [sys.path_max:0]u8 = undefined;
        const z = sys.z(&zb, m.target) catch return "path too long";
        const sf = fsx.statfs(m.target) catch |err|
            return a.print("statfs {s}: {s}", .{ m.target, osText(a, err, m.target) }) catch "statfs failed";
        const locked = lockedMountFlags(@bitCast(sf.flags));
        const e = mountRaw(z.ptr, z.ptr, MS_BIND | MS_REMOUNT | MS_RDONLY | locked);
        if (e != .SUCCESS) return a.print("mount {s}: {s}", .{ m.target, strerror(e) }) catch "mount failed";
    }
    if (!saw_target) return a.print("mount {s}: missing from /proc/self/mountinfo", .{target}) catch "mount missing";
    return null;
}

/// _protect: bind the directory onto itself, then mark it and every nested
/// submount read-only. Prefers the FD-based mount API (`open_tree(OPEN_TREE_CLONE)`
/// + `mount_setattr(AT_EMPTY_PATH|AT_RECURSIVE, MOUNT_ATTR_RDONLY)` + `move_mount`,
/// zero writable window); falls back to `MS_BIND|MS_REC` + `mount_setattr` +
/// `/proc/self/mountinfo` recursive remounting on older kernels or locked userns.
/// Null on success, else the reason.
fn protect(a: Allocator, path_in: []const u8) ?[]const u8 {
    if (path_in.len == 0) return "read-only sandbox path is empty";
    const path: []const u8 = if (path_in[0] == '/') path_in else blk: {
        var rb: [sys.path_max]u8 = undefined;
        const cwd = fsx.realpath(fsx.cwd, ".", &rb) catch
            return "read-only sandbox path is relative and the working directory cannot be resolved";
        break :blk std.fs.path.join(a, &.{ cwd, path_in }) catch
            return "read-only sandbox path is too long";
    };
    const st = fsx.statAtFlags(fsx.cwd, path, linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT | linux.AT.STATX_DONT_SYNC, fsx.type_statx_mask) catch return a.print("read-only sandbox path is not a real directory: {s}", .{path}) catch "bad path";
    if (!st.isDir()) return a.print("read-only sandbox path is not a real directory: {s}", .{path}) catch "bad path";
    var zb: [sys.path_max:0]u8 = undefined;
    const z = sys.z(&zb, path) catch return "path too long";
    if (common.mount.bindReadonlyDetached(z, z)) |_| {
        return null;
    } else |err| switch (err) {
        error.Unsupported, error.AccessDenied, error.InvalidArgument => {},
        else => return a.print("mount {s}: {s}", .{ path, osText(a, err, path) }) catch "mount failed",
    }
    const e = mountRaw(z.ptr, z.ptr, MS_BIND | MS_REC);
    if (e != .SUCCESS) return a.print("mount {s}: {s}", .{ path, strerror(e) }) catch "mount failed";
    var attr: MountAttr = .{ .attr_set = 1 }; // MOUNT_ATTR_RDONLY
    const rc = linux.syscall5(
        .mount_setattr,
        @as(u32, @bitCast(@as(i32, linux.AT.FDCWD))),
        @intFromPtr(z.ptr),
        linux.AT.RECURSIVE,
        @intFromPtr(&attr),
        @sizeOf(MountAttr),
    );
    return switch (linux.errno(rc)) {
        .SUCCESS => null,
        // Linux 5.12-5.14 can reject mount_setattr inside an unprivileged user
        // namespace with EINVAL/EPERM on mounts carrying locked parent flags.
        .NOSYS, .INVAL, .OPNOTSUPP, .PERM => blk: {
            var canon_buf: [sys.path_max]u8 = undefined;
            const canon = fsx.realpath(fsx.cwd, path, &canon_buf) catch path;
            break :blk remountSubtreeReadonly(a, canon);
        },
        else => |se| a.print("mount_setattr {s}: {s}", .{ path, strerror(se) }) catch "mount_setattr failed",
    };
}

/// _parent_id: the id of the parent namespace that `inner` maps to in the
/// text of a uid_map or gid_map; null when no line maps it.
fn parentId(map: []const u8, inner: u32) ?u32 {
    var lines = std.mem.tokenizeScalar(u8, map, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        var v: [3]u32 = undefined;
        for (&v) |*x| x.* = std.fmt.parseInt(u32, fields.next() orelse return null, 10) catch return null;
        if (inner >= v[0] and inner - v[0] < v[2]) return v[1] + (inner - v[0]);
    }
    return null;
}

/// _drop_to_caller: become the caller's uid and gid again, in a nested user
/// namespace that maps them onto this namespace's 0. unshare
/// --map-root-user made the caller uid 0, which the mounts need and which
/// EasyBuild refuses to run as; after exec the command runs as the caller,
/// without capabilities, and cannot change this namespace's read-only
/// mounts. Null on success, else the reason.
fn dropToCaller(a: Allocator) ?[]const u8 {
    const uid = linux.getuid();
    const gid = linux.getgid();
    const caller_uid = parentId(readProc(a, "/proc/self/uid_map"), uid) orelse return a.print("/proc/self/uid_map does not map {d}", .{uid}) catch oom();
    const caller_gid = parentId(readProc(a, "/proc/self/gid_map"), gid) orelse return a.print("/proc/self/gid_map does not map {d}", .{gid}) catch oom();
    const e = linux.errno(linux.unshare(linux.CLONE.NEWUSER));
    if (e != .SUCCESS) return a.print("unshare a user namespace: {s}", .{strerror(e)}) catch oom();
    if (writeProc(a, "/proc/self/setgroups", "deny")) |msg| return msg;
    if (writeProc(a, "/proc/self/uid_map", a.print("{d} {d} 1\n", .{ caller_uid, uid }) catch oom())) |msg| return msg;
    if (writeProc(a, "/proc/self/gid_map", a.print("{d} {d} 1\n", .{ caller_gid, gid }) catch oom())) |msg| return msg;
    return null;
}

fn readProc(a: Allocator, path: []const u8) []const u8 {
    const fd = fsx.openReadOnlyNoAtime(fsx.cwd, path, true) catch return "";
    defer sys.close(fd);
    defer fsx.adviseDontNeed(fd);
    return fsx.readAll(a, fd, 1 << 16) catch "";
}

fn writeProc(a: Allocator, path: []const u8, text: []const u8) ?[]const u8 {
    const fd = sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY }, 0) catch |err| return a.print("{s}: {s}", .{ path, sys.describe(err) }) catch oom();
    defer sys.close(fd);
    sys.writeAll(fd, text) catch |err| return a.print("{s}: {s}", .{ path, sys.describe(err) }) catch oom();
    return null;
}

test "osText matches Python's OSError text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectEqualStrings("[Errno 17] File exists: '/tmp/left'", osText(a, error.Exists, "/tmp/left"));
    try std.testing.expectEqualStrings("[Errno 2] No such file or directory: \"/tmp/a'b\"", osText(a, error.NotFound, "/tmp/a'b"));
}

test "absoluteEntries keeps the absolute PATH entries in order" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectEqualStrings("/usr/bin:/bin", absoluteEntries(a, "/usr/bin:/bin"));
    try std.testing.expectEqualStrings("/usr/bin:/bin", absoluteEntries(a, ":bin:/usr/bin:.::../x:/bin:"));
    try std.testing.expectEqualStrings("", absoluteEntries(a, ""));
    try std.testing.expectEqualStrings("", absoluteEntries(a, ".:bin:"));
    try std.testing.expectEqualStrings("/apps/demo/bin", searchPath(a, .{ .envp = &[_:null]?[*:0]const u8{"PATH=bin:/apps/demo/bin:"} }));
    try std.testing.expectEqualStrings("", searchPath(a, .{ .envp = &[_:null]?[*:0]const u8{"PATH=bin"} }));
    try std.testing.expectEqualStrings("/bin:/usr/bin", searchPath(a, .{ .envp = &[_:null]?[*:0]const u8{"HOME=/home/alice"} }));
}

test "whichProbe and whichExec take no program from a relative PATH entry" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const base = try @import("scratch_test.zig").alloc(a, "esr-probe-which");
    const bindir = try std.fs.path.join(a, &.{ base, "bin" });
    try makedirs(a, bindir);
    defer fsx.deleteTree(a, fsx.cwd, base) catch {};
    const tool = try std.fs.path.join(a, &.{ bindir, "esr-probe-tool" });
    try writeFile(tool, "#!/bin/sh\nexit 0\n");
    var zb: [sys.path_max:0]u8 = undefined;
    try std.testing.expect(linux.errno(linux.chmod((try sys.z(&zb, tool)).ptr, 0o755)) == .SUCCESS);

    // The same directory spelled relative to the working directory: one
    // `..` for each component of the working directory, then the path.
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    var relative: std.ArrayList(u8) = .empty;
    var parts = std.mem.tokenizeScalar(u8, cwd, '/');
    while (parts.next()) |_| try relative.appendSlice(a, "../");
    try relative.appendSlice(a, std.mem.trimStart(u8, bindir, "/"));
    try std.testing.expect(executableRegular(try std.fs.path.join(a, &.{ relative.items, "esr-probe-tool" })));

    const absolute = try std.fmt.allocPrintSentinel(a, "PATH={s}", .{bindir}, 0);
    const found_envp = [_:null]?[*:0]const u8{absolute.ptr};
    const found: Env = .{ .envp = &found_envp };
    try std.testing.expectEqualStrings(tool, whichProbe(a, found, "esr-probe-tool").?);
    try std.testing.expectEqualStrings(tool, whichExec(a, found, "esr-probe-tool").?);

    const rel_line = try std.fmt.allocPrintSentinel(a, "PATH={s}:", .{relative.items}, 0);
    const skipped_envp = [_:null]?[*:0]const u8{rel_line.ptr};
    const skipped: Env = .{ .envp = &skipped_envp };
    try std.testing.expect(whichProbe(a, skipped, "esr-probe-tool") == null);
    try std.testing.expect(whichExec(a, skipped, "esr-probe-tool") == null);
}

test "the bwrap key import clears the working directory from sys.path first" {
    const code = bwrap_keys_code;
    try std.testing.expect(std.mem.startsWith(u8, code, "import sys\nsys.path[:] = [p for p in sys.path if p not in ('', '.')]\n"));
    const filtered = std.mem.indexOf(u8, code, "!= here]\n").?;
    try std.testing.expect(std.mem.indexOf(u8, code, "import json").? > filtered);
    try std.testing.expect(std.mem.indexOf(u8, code, "import easybuild").? > filtered);
}

test "parentId reads a uid_map" {
    try std.testing.expectEqual(@as(?u32, 1001), parentId("         0       1001          1\n", 0));
    try std.testing.expectEqual(@as(?u32, 100007), parentId("0 1001 1\n1 100000 65536\n", 8));
    try std.testing.expectEqual(@as(?u32, null), parentId("0 1001 1\n", 1));
    try std.testing.expectEqual(@as(?u32, null), parentId("", 0));
}

test "parseFrameworkVersion" {
    try std.testing.expectEqual([3]i64{ 5, 4, 1 }, parseFrameworkVersion("This is EasyBuild 5.4.1 (framework: 5.4.1, easyblocks: 5.4.1)").?);
    try std.testing.expectEqual([3]i64{ 5, 3, 0 }, parseFrameworkVersion("This is EasyBuild 5.3.0").?);
    try std.testing.expect(parseFrameworkVersion("eb 5") == null);
}

test "probeRenameExchange cleans up its fsx.mkdtemp scratch directory" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const base = try @import("scratch_test.zig").alloc(a, "esr-probe-mkdtemp");
    try makedirs(a, base);
    defer fsx.deleteTree(a, fsx.cwd, base) catch {};

    const res = try probeRenameExchange(a, base);
    var saw_ok = false;
    for (res.dict) |e| if (std.mem.eql(u8, e.key, "ok")) {
        saw_ok = (e.value == .bool);
    };
    try std.testing.expect(saw_ok);
    const dir = try pathwalk.openDir(base, false);
    defer sys.close(dir);
    var dir_buf: [64 * 1024]u8 align(8) = undefined;
    var it = fsx.DirIter.initBorrowed(dir, &dir_buf);
    defer it.deinit(a);
    try std.testing.expectEqual(@as(?fsx.Entry, null), try it.next());
}

test "probeRenameExchange works when parent is read-only or target is sealed 0555" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const base = try @import("scratch_test.zig").alloc(a, "esr-probe-ro");
    const ro_parent = try std.fs.path.join(a, &.{ base, "ro-parent" });
    const rw_child = try std.fs.path.join(a, &.{ ro_parent, "child" });
    const rw_parent = try std.fs.path.join(a, &.{ base, "rw-parent" });
    const sealed_child = try std.fs.path.join(a, &.{ rw_parent, "sealed" });
    try makedirs(a, rw_child);
    try makedirs(a, sealed_child);
    defer {
        var zb: [sys.path_max:0]u8 = undefined;
        if (sys.z(&zb, ro_parent)) |zp| _ = linux.chmod(zp.ptr, 0o755) else |_| {}
        if (sys.z(&zb, sealed_child)) |zs| _ = linux.chmod(zs.ptr, 0o755) else |_| {}
        fsx.deleteTree(a, fsx.cwd, base) catch {};
    }
    var zbuf: [sys.path_max:0]u8 = undefined;
    _ = linux.chmod((try sys.z(&zbuf, ro_parent)).ptr, 0o555);
    _ = linux.chmod((try sys.z(&zbuf, sealed_child)).ptr, 0o555);

    const res_rw = try probeRenameExchange(a, rw_child);
    try std.testing.expect(get(res_rw, "ok") != null);

    const res_sealed = try probeRenameExchange(a, sealed_child);
    try std.testing.expect(get(res_sealed, "ok") != null);
}
