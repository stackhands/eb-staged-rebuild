//! verify: check a built run's staged trees before they are published, as
//! eb_staged_rebuild/verify.py does.
//!
//! elf: each DT_NEEDED entry of each dynamic ELF object is found the way
//! the dynamic loader searches (DT_RPATH when there is no DT_RUNPATH, then
//! DT_RUNPATH, then the loader's system directories) and lies inside the
//! stage, the live software tree or EESSI. LD_LIBRARY_PATH and ld.so.cache
//! are not consulted.
//! references: no file outside EasyBuild's own easybuild/ records names the
//! build directory or an EasyBuild temporary directory, and no RPATH or
//! RUNPATH entry, symbolic link or prepared module file names a path under
//! a temporary directory.
//! modules: $LMOD_CMD loads each staged module file with the stage first on
//! MODULEPATH, and each EBROOT* directory the load sets exists.
//! access: the publishing user owns the staged tree and can write where
//! publication renames and writes. Without a --prepare program, the staged
//! tree has the live tree's owner, group, mode bits and ACLs, and nothing in
//! it is less readable than its top directory.
const std = @import("std");
const pathwalk = @import("pathwalk.zig");
const linux = std.os.linux;
const common = @import("zig_common");
const oom = @import("oom.zig").oom;
const admin = @import("admin.zig");
const pyfmt = @import("pyfmt.zig");
const probe = @import("probe.zig");

const sys = common.sys;
const fsx = common.fsx;
const atomic = common.atomic;
const json = common.json;
const proc = common.proc;
const pytext = common.pytext;
const Allocator = std.mem.Allocator;
const Py = json.Py;

/// The checks, in the order the report lists them: verify.py's CHECKS.
pub const checks = [_][]const u8{ "elf", "references", "modules", "access" };
/// The report's name in the run's directory: verify.py's REPORT.
pub const report_name = "verify.json";
const shown_limit = 50;
const stamp = ".eb-staged-rebuild-complete";
const scan_limit: u64 = 64 << 20;
const scan_chunk: usize = 64 * 1024;
const module_byte_limit: u64 = 1 << 30;
const module_chunk: usize = 64 * 1024;

fn referencePartial(size: u64, limit: u64) bool {
    return size > limit;
}

fn referenceCovered(size: u64, limit: u64) u64 {
    return @min(size, limit);
}
const lmod_timeout_s = 120;
const loader_timeout_s = 30;
const system_suffix = "(system search path)";
const elf_check = 0;
const references_check = 1;
const modules_check = 2;
const access_check = 3;

const max_link_depth = 40;
const system_prefixes = [_][]const u8{ "/lib", "/lib64", "/usr/lib", "/usr/lib64", "/usr/local/lib" };
/// A path ends at the first byte that is none of these.
fn pathByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '+' or c == '-' or c == '/';
}

fn tokenByte(c: u8) bool {
    return pathByte(c) or c == '$' or c == '{' or c == '}';
}

/// EasyBuild's temporary directories are tempfile.mkdtemp(prefix="eb-") names.
fn tmpNameByte(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '_';
}

/// The loader a shared object without PT_INTERP is loaded by, per e_machine.
fn defaultLoader(machine: u16) ?[]const u8 {
    return common.elf.defaultLoader(machine);
}

// ---- paths as posixpath gives them ---------------------------------------

fn pjoin(a: Allocator, base: []const u8, tail: []const u8) []const u8 {
    if (tail.len > 0 and tail[0] == '/') return tail;
    if (base.len == 0 or base[base.len - 1] == '/') return a.print("{s}{s}", .{ base, tail }) catch oom();
    return a.print("{s}/{s}", .{ base, tail }) catch oom();
}

fn pdirname(p: []const u8) []const u8 {
    const i = if (std.mem.findScalarLast(u8, p, '/')) |k| k + 1 else 0;
    const head = p[0..i];
    for (head) |c| if (c != '/') return std.mem.trimEnd(u8, head, "/");
    return head;
}

fn pbasename(p: []const u8) []const u8 {
    const i = if (std.mem.findScalarLast(u8, p, '/')) |k| k + 1 else 0;
    return p[i..];
}

fn isDir(p: []const u8) bool {
    const st = fsx.statAtFlags(fsx.cwd, p, linux.AT.STATX_DONT_SYNC, fsx.type_statx_mask) catch return false;
    return st.isDir();
}

fn under(path: []const u8, roots: []const []const u8) bool {
    for (roots) |root| {
        // "/" and "" would match every absolute path. Callers reject those roots.
        if (root.len < 2 or std.mem.eql(u8, root, "/")) continue;
        if (std.mem.eql(u8, path, root)) return true;
        if (path.len > root.len and std.mem.startsWith(u8, path, root) and path[root.len] == '/') return true;
    }
    return false;
}

/// Collapse ".", "..", and repeated slashes. Null if `path` is not absolute or escapes the root.
fn lexicalClean(a: Allocator, path: []const u8) ?[]const u8 {
    if (path.len == 0 or path[0] != '/') return null;
    const buf = a.alloc([]const u8, path.len + 1) catch oom();
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (n == 0) return null;
            n -= 1;
            continue;
        }
        buf[n] = part;
        n += 1;
    }
    if (n == 0) return "/";
    return a.print("/{s}", .{std.mem.join(a, "/", buf[0..n]) catch oom()}) catch oom();
}

fn expandOrigin(a: Allocator, raw_entry: []const u8, origin: []const u8) ?[]const u8 {
    const braced = std.mem.replaceOwned(u8, a, raw_entry, "${ORIGIN}", origin) catch oom();
    const expanded = std.mem.replaceOwned(u8, a, braced, "$ORIGIN", origin) catch oom();
    if (expanded.len == 0) return null;
    const abs = if (expanded[0] == '/') expanded else if (origin.len > 0 and origin[0] == '/') pjoin(a, origin, expanded) else return null;
    return lexicalClean(a, abs);
}

fn resolveToken(a: Allocator, token: []const u8, base: []const u8) ?[]const u8 {
    var t = token;
    if (std.mem.find(u8, t, "${ORIGIN}") != null)
        t = std.mem.replaceOwned(u8, a, t, "${ORIGIN}", base) catch oom();
    if (std.mem.find(u8, t, "$ORIGIN") != null)
        t = std.mem.replaceOwned(u8, a, t, "$ORIGIN", base) catch oom();
    if (t.len == 0) return null;
    if (t[0] != '/') {
        if (base.len == 0 or base[0] != '/') return null;
        t = pjoin(a, base, t);
    }
    return lexicalClean(a, t);
}

fn ebTempPath(path: []const u8, root: []const u8) bool {
    if (!under(path, &.{root})) return false;
    const tail = path[root.len..];
    const mark = "/eb-";
    if (tail.len < mark.len + 8 or !std.mem.startsWith(u8, tail, mark)) return false;
    const name = tail[mark.len..];
    for (name[0..8]) |c| if (!tmpNameByte(c)) return false;
    if (name.len > 8 and name[8] != '/' and pathByte(name[8])) return false;
    return true;
}

fn worthResolving(token: []const u8, root: []const u8) bool {
    if (std.mem.find(u8, token, root) != null) return true;
    if (std.mem.find(u8, token, "..") != null) return true;
    if (std.mem.find(u8, token, "/./") != null) return true;
    if (std.mem.find(u8, token, "//") != null) return true;
    if (std.mem.find(u8, token, "$ORIGIN") != null) return true;
    if (std.mem.find(u8, token, "${ORIGIN}") != null) return true;
    return token.len > 0 and token[0] == '.';
}

fn componentsOf(a: Allocator, path: []const u8) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| if (part.len > 0) out.append(a, part) catch oom();
    return out.items;
}

fn joinedPrefix(a: Allocator, comps: []const []const u8) []const u8 {
    if (comps.len == 0) return "/";
    return a.print("/{s}", .{std.mem.join(a, "/", comps) catch oom()}) catch oom();
}

fn readLinkFd(a: Allocator, dirfd: anytype, name: [*:0]const u8) ?[]const u8 {
    var buf: [sys.path_max]u8 = undefined;
    const n = sys.call(linux.readlinkat, .{ dirfd, name, &buf, buf.len }) catch return null;
    if (n == 0 or n >= buf.len) return null;
    return a.dupe(u8, buf[0..n]) catch oom();
}

const LinkHit = struct { dir: []const u8, target: []const u8, rest: []const u8 };
const Walked = union(enum) { none, missing, blocked, link: LinkHit };
const Resolved = union(enum) { ok: []const u8, missing, blocked };
const Located = union(enum) { path: []const u8, absent, bad };

fn firstSymlink(a: Allocator, path: []const u8) Walked {
    const comps = componentsOf(a, path);
    var dirfd = sys.openat(fsx.cwd, "/", .{ .DIRECTORY = true, .NOFOLLOW = true }, 0) catch return .blocked;
    var i: usize = 0;
    while (i < comps.len) : (i += 1) {
        const comp = comps[i];
        const st = fsx.statAtFlags(dirfd, comp, linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT | linux.AT.STATX_DONT_SYNC, fsx.type_statx_mask) catch |err| {
            sys.close(dirfd);
            if (std.mem.find(u8, strerror(err), "No such file") != null) return .missing;
            return .blocked;
        };
        if (st.isLink()) {
            const zname = a.dupeSentinel(u8, comp, 0) catch oom();
            const target = readLinkFd(a, dirfd, zname) orelse {
                sys.close(dirfd);
                return .blocked;
            };
            const dir = joinedPrefix(a, comps[0..i]);
            const rest = if (i + 1 >= comps.len) "" else std.mem.join(a, "/", comps[i + 1 ..]) catch oom();
            sys.close(dirfd);
            return .{ .link = .{ .dir = dir, .target = target, .rest = rest } };
        }
        if (i + 1 == comps.len) {
            sys.close(dirfd);
            return .none;
        }
        if (!st.isDir()) {
            sys.close(dirfd);
            return .blocked;
        }
        const next = sys.openat(dirfd, comp, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0) catch {
            sys.close(dirfd);
            return .blocked;
        };
        sys.close(dirfd);
        dirfd = next;
    }
    sys.close(dirfd);
    return .none;
}

/// Canonical path with symlinks walked O_NOFOLLOW, depth-capped. Does not exec.
fn resolveChain(a: Allocator, start: []const u8) Resolved {
    var current = lexicalClean(a, start) orelse return .blocked;
    var depth: usize = 0;
    while (depth < max_link_depth) {
        switch (firstSymlink(a, current)) {
            .none => return .{ .ok = current },
            .missing => return .missing,
            .blocked => return .blocked,
            .link => |lk| {
                depth += 1;
                const base = if (lk.target.len > 0 and lk.target[0] == '/') lk.target else pjoin(a, lk.dir, lk.target);
                const joined = if (lk.rest.len == 0) base else pjoin(a, base, lk.rest);
                current = lexicalClean(a, joined) orelse return .blocked;
            },
        }
    }
    return .blocked;
}

fn resolveLibrary(a: Allocator, candidate: []const u8) Located {
    if (candidate.len == 0 or candidate[0] != '/') return .bad;
    return switch (resolveChain(a, candidate)) {
        .ok => |p| .{ .path = p },
        .missing => .absent,
        .blocked => .bad,
    };
}

fn trustedSystemLoader(path: []const u8) bool {
    if (!under(path, system_prefixes[0..])) return false;
    const base = pbasename(path);
    const known = std.mem.startsWith(u8, base, "ld-linux") or std.mem.startsWith(u8, base, "ld-musl");
    if (!known) return false;
    return std.mem.endsWith(u8, base, ".so") or std.mem.find(u8, base, ".so.") != null;
}

fn sha256Hex(data: []const u8) [64]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(data);
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    hash.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

fn cleanRoots(a: Allocator, roots: []const []const u8) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (roots) |r| {
        if (r.len == 0) continue;
        const abs = if (r[0] == '/') r else admin.abspath(a, r);
        const c = lexicalClean(a, abs) orelse continue;
        if (c.len < 2) continue;
        var seen = false;
        for (out.items) |e| if (std.mem.eql(u8, e, c)) {
            seen = true;
            break;
        };
        if (!seen) out.append(a, c) catch oom();
    }
    return out.items;
}

fn unionRoots(a: Allocator, base: []const []const u8, extra: []const []const u8) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (base) |r| out.append(a, r) catch oom();
    for (extra) |r| {
        var seen = false;
        for (out.items) |e| if (std.mem.eql(u8, e, r)) {
            seen = true;
            break;
        };
        if (!seen) out.append(a, r) catch oom();
    }
    return out.items;
}

fn listOfAbsolute(a: Allocator, v: ?Py) bool {
    const x = v orelse return false;
    if (x != .list) return false;
    for (x.list) |item| {
        if (item != .str or item.str.len == 0) return false;
        const abs = if (item.str[0] == '/') item.str else admin.abspath(a, item.str);
        const c = lexicalClean(a, abs) orelse return false;
        if (c.len < 2) return false;
    }
    return true;
}

fn takeRoot(a: Allocator, raw: []const u8, bad: *std.ArrayList([]const u8), key: []const u8) []const u8 {
    if (raw.len == 0) {
        bad.append(a, key) catch oom();
        return "";
    }
    const c = lexicalClean(a, admin.abspath(a, raw)) orelse {
        bad.append(a, key) catch oom();
        return "";
    };
    if (c.len < 2) {
        bad.append(a, key) catch oom();
        return "";
    }
    return c;
}

fn relativeSegment(path: []const u8) bool {
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return true;
    return false;
}

/// LMOD_CMD may live anywhere a site or a test puts it. It has to be an
/// absolute path with no newline and no `.` or `..` segment. The file it
/// resolves to has to be a regular executable that others cannot write.
fn lmodExecutable(a: Allocator, env: probe.Env, name: []const u8) error{ Unsafe, Missing, Unresolved }![]const u8 {
    if (name.len == 0 or name[0] != '/' or std.mem.indexOfScalar(u8, name, '\n') != null or std.mem.indexOfScalar(u8, name, '\r') != null or relativeSegment(name)) return error.Unsafe;
    const abs = resolve(a, env, name) orelse return error.Missing;
    const clean = lexicalClean(a, abs) orelse return error.Unsafe;
    const path = switch (resolveChain(a, clean)) {
        .ok => |p| p,
        .missing => return error.Missing,
        .blocked => return error.Unresolved,
    };
    const st = fsx.statAtFlags(fsx.cwd, path, linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT | linux.AT.STATX_DONT_SYNC, fsx.meta_statx_mask) catch return error.Missing;
    if (st.isLink() or !st.isReg() or st.perm() & 0o111 == 0 or st.perm() & 0o002 != 0) return error.Unsafe;
    return path;
}

/// os.strerror of the errno behind `err`.
fn strerror(err: anyerror) []const u8 {
    const e = sys.asError(err) orelse return @errorName(err);
    const text = sys.describe(e);
    const at = std.mem.find(u8, text, "] ") orelse return text;
    return text[at + 2 ..];
}

// ---- the verify context a run records ------------------------------------

fn option(args: []const []const u8, name: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    for (args, 0..) |arg, i| {
        if (arg.len >= name.len + 3 and std.mem.startsWith(u8, arg, "--") and std.mem.startsWith(u8, arg[2..], name) and arg[2 + name.len] == '=') {
            found = arg[name.len + 3 ..];
        } else if (arg.len == name.len + 2 and std.mem.startsWith(u8, arg, "--") and std.mem.eql(u8, arg[2..], name) and i + 1 < args.len) {
            found = args[i + 1];
        }
    }
    return found;
}

fn remember(a: Allocator, dirs: *std.ArrayList([]const u8), value: ?[]const u8) void {
    const v = value orelse return;
    if (v.len == 0) return;
    const p = admin.abspath(a, v);
    for (dirs.items) |d| if (std.mem.eql(u8, d, p)) return;
    dirs.append(a, p) catch oom();
}

fn strList(a: Allocator, items: []const []const u8) Py {
    const out = a.alloc(Py, items.len) catch oom();
    for (items, 0..) |x, i| out[i] = Py.s(x);
    return .{ .list = out };
}

fn entry(k: []const u8, v: Py) Py.Entry {
    return .{ .key = k, .value = v };
}

/// The build and temporary directories and EESSI roots a run's stage is
/// judged against.
pub fn context(a: Allocator, eb_args: []const []const u8, env: probe.Env) Py {
    var build: std.ArrayList([]const u8) = .empty;
    var tmp: std.ArrayList([]const u8) = .empty;
    remember(a, &build, option(eb_args, "buildpath"));
    remember(a, &build, env.get("EASYBUILD_BUILDPATH"));
    if (env.get("EASYBUILD_PREFIX")) |p| if (p.len > 0) remember(a, &build, pjoin(a, p, "build"));
    if (env.get("HOME")) |h| if (h.len > 0) remember(a, &build, pjoin(a, pjoin(a, pjoin(a, h, ".local"), "easybuild"), "build"));
    remember(a, &tmp, option(eb_args, "tmpdir"));
    remember(a, &tmp, env.get("EASYBUILD_TMPDIR"));
    remember(a, &tmp, env.get("TMPDIR"));
    remember(a, &tmp, "/tmp");
    const eessi = env.get("EESSI_CVMFS_REPO");
    const eprefix = env.get("EESSI_EPREFIX");
    return .{ .dict = a.dupe(Py.Entry, &.{
        entry("build_dirs", strList(a, build.items)),
        entry("tmp_dirs", strList(a, tmp.items)),
        entry("eessi", if (eessi != null and eessi.?.len > 0) Py.s(admin.abspath(a, eessi.?)) else .null),
        entry("eessi_prefix", if (eprefix != null and eprefix.?.len > 0) Py.s(admin.abspath(a, eprefix.?)) else .null),
    }) catch oom() };
}

// ---- ELF ------------------------------------------------------------------

/// The dynamic-linking entries of one ELF object, as verify.py's Elf holds
/// them: its machine, its interpreter, its DT_NEEDED names, and its
/// DT_RPATH and DT_RUNPATH.
pub const Elf = struct {
    machine: u16,
    interp: []const u8,
    needed: []const []const u8,
    rpath: ?[]const u8,
    runpath: ?[]const u8,
};

/// Up to `n` bytes at `off`; fewer at the end of the file.
fn readAt(a: Allocator, fd: sys.fd_t, off: u64, n: u64, size: u64) sys.Error![]const u8 {
    if (off > std.math.maxInt(i64)) return error.InvalidArgument;
    const want: usize = @intCast(if (off >= size) 0 else @min(n, size - off));
    const buf = a.alloc(u8, want) catch oom();
    var got: usize = 0;
    while (got < want) {
        const k = (try sys.result(linux.pread(fd, buf[got..].ptr, want - got, @intCast(off + got)))) orelse continue;
        if (k == 0) break;
        got += k;
    }
    return buf[0..got];
}

/// The dynamic-linking entries of an ELF executable or shared object, or
/// null. Delegated to `zig_common.elf`.
pub fn readElf(a: Allocator, fd: sys.fd_t, size: u64) error{UnreadableElf}!?Elf {
    _ = size;
    const info = common.elf.parseFd(a, fd) catch return error.UnreadableElf;
    if (info.kind != 2 and info.kind != 3) return null;
    if (info.dynstr_file_offset == null) return null;
    const elf: Elf = .{
        .machine = info.machine,
        .interp = info.interp orelse "",
        .needed = info.needed,
        .rpath = info.rpath,
        .runpath = info.runpath,
    };
    return elf;
}

// ---- references -------------------------------------------------------------

/// The first path in `data` under `root` (an EasyBuild temporary directory
/// in it, with `eb_tmp`) that is not under `exempt`.
/// A forbidden root wins over an exempt prefix that contains it.
fn underSiteInsideRoot(path: []const u8, root: []const u8, site: []const []const u8) bool {
    for (site) |prefix| {
        if (prefix.len < 2 or !under(prefix, &.{root})) continue;
        if (under(path, &.{prefix})) return true;
    }
    return false;
}

fn considerToken(
    a: Allocator,
    token: []const u8,
    before: ?u8,
    root: []const u8,
    exempt: []const []const u8,
    eb_tmp: bool,
    base: []const u8,
    site: []const []const u8,
) ?[]const u8 {
    const trimmed = std.mem.trimEnd(u8, root, "/");
    if (trimmed.len < 2) return null;
    if (std.mem.findScalar(u8, token, '/') == null and std.mem.find(u8, token, "$ORIGIN") == null and std.mem.find(u8, token, "${ORIGIN}") == null) return null;
    if (before != null and before.? == ':' and std.mem.startsWith(u8, token, "//")) return null;
    if (!worthResolving(token, trimmed)) return null;
    const norm = resolveToken(a, token, base) orelse return null;
    if (eb_tmp) {
        if (!ebTempPath(norm, trimmed)) return null;
    } else if (!under(norm, &.{trimmed})) return null;
    if (under(norm, exempt) and !under(norm, &.{trimmed})) return null;
    // A site prefix that itself lives under this root (a test tree under
    // /tmp, or a scratch prefix) is not a temporary reference. A forbidden
    // root still wins when the exempt prefix is an ancestor of that root.
    if (underSiteInsideRoot(norm, trimmed, site)) return null;
    return norm;
}

fn find(a: Allocator, data: []const u8, root: []const u8, exempt: []const []const u8, eb_tmp: bool, base: []const u8, site: []const []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < data.len) {
        if (!tokenByte(data[i]) or (i > 0 and tokenByte(data[i - 1]))) {
            i += 1;
            continue;
        }
        const b = i;
        var e = i + 1;
        while (e < data.len and tokenByte(data[e])) e += 1;
        const before: ?u8 = if (b == 0) null else data[b - 1];
        if (considerToken(a, data[b..e], before, root, exempt, eb_tmp, base, site)) |hit| return hit;
        i = e;
    }
    return null;
}

const Seek = struct {
    root: []const u8,
    eb_tmp: bool,
    site: []const []const u8,
    hit: ?[]const u8 = null,
};

fn seeksFilled(seeks: []const Seek) bool {
    if (seeks.len == 0) return false;
    for (seeks) |seek| if (seek.hit == null) return false;
    return true;
}

const TokenScan = struct {
    carry: std.ArrayList(u8) = .empty,
    in_token: bool = false,
    last: ?u8 = null,
    before: ?u8 = null,

    fn deinit(self: *TokenScan, a: Allocator) void {
        self.carry.deinit(a);
    }

    fn feed(self: *TokenScan, a: Allocator, bytes: []const u8, seeks: []Seek, exempt: []const []const u8, base: []const u8) void {
        for (bytes) |c| {
            if (tokenByte(c)) {
                if (!self.in_token) {
                    self.in_token = true;
                    self.before = self.last;
                    self.carry.clearRetainingCapacity();
                }
                self.carry.append(a, c) catch oom();
            } else if (self.in_token) {
                self.offer(a, seeks, exempt, base);
                self.in_token = false;
            }
            self.last = c;
            if (seeksFilled(seeks)) return;
        }
    }

    fn finish(self: *TokenScan, a: Allocator, seeks: []Seek, exempt: []const []const u8, base: []const u8) void {
        if (self.in_token) self.offer(a, seeks, exempt, base);
    }

    fn offer(self: *TokenScan, a: Allocator, seeks: []Seek, exempt: []const []const u8, base: []const u8) void {
        for (seeks) |*seek| {
            if (seek.hit != null) continue;
            if (considerToken(a, self.carry.items, self.before, seek.root, exempt, seek.eb_tmp, base, seek.site)) |hit|
                seek.hit = hit;
        }
    }
};

fn scanBytes(a: Allocator, data: []const u8, limit: u64, chunk: usize, seeks: []Seek, exempt: []const []const u8, base: []const u8) bool {
    std.debug.assert(chunk > 0);
    const size: u64 = data.len;
    const partial = referencePartial(size, limit);
    const end: usize = @intCast(referenceCovered(size, limit));
    var scan = TokenScan{};
    defer scan.deinit(a);
    var off: usize = 0;
    while (off < end and !seeksFilled(seeks)) {
        const n = @min(chunk, end - off);
        scan.feed(a, data[off..][0..n], seeks, exempt, base);
        off += n;
    }
    if (!seeksFilled(seeks)) scan.finish(a, seeks, exempt, base);
    return partial;
}

fn readInto(fd: sys.fd_t, off: u64, buf: []u8) sys.Error!usize {
    if (off > std.math.maxInt(i64)) return error.InvalidArgument;
    var got: usize = 0;
    while (got < buf.len) {
        const k = (try sys.result(linux.pread(fd, buf[got..].ptr, buf.len - got, @intCast(off + got)))) orelse continue;
        if (k == 0) break;
        got += k;
    }
    return got;
}

fn readModuleChunks(
    a: Allocator,
    fd: sys.fd_t,
    limit: u64,
    buf: []u8,
    seeks: []Seek,
    exempt: []const []const u8,
    base: []const u8,
) (sys.Error || error{StreamTooLong})![64]u8 {
    std.debug.assert(buf.len > 0);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var scan = TokenScan{};
    defer scan.deinit(a);
    var off: u64 = 0;
    while (true) {
        const got = try readInto(fd, off, buf);
        if (got == 0) break;
        const n: u64 = got;
        if (off > limit or n > limit - off) return error.StreamTooLong;
        hasher.update(buf[0..got]);
        if (!seeksFilled(seeks)) scan.feed(a, buf[0..got], seeks, exempt, base);
        off += n;
        if (got < buf.len) break;
    }
    if (!seeksFilled(seeks)) scan.finish(a, seeks, exempt, base);
    var raw: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    hasher.final(&raw);
    return std.fmt.bytesToHex(raw, .lower);
}

// ---- the stage ----------------------------------------------------------------

/// One problem a check found: the check's index in `checks`, and the message.
pub const Problem = struct { check: usize, message: []const u8 };

/// What checking a stage found: its problems, grouped by check, how many ELF
/// objects it read, and whether Lmod was there to load the module files.
pub const Outcome = struct {
    problems: []const Problem,
    objects: usize,
    lmod: bool,
};

const Pair = struct { old: []const u8, new: []const u8 };

fn strs(a: Allocator, v: ?Py) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (v) |x| if (x == .list) for (x.list) |item| if (item == .str) out.append(a, item.str) catch oom();
    return out.items;
}

fn str(v: ?Py) []const u8 {
    const x = v orelse return "";
    return if (x == .str) x.str else "";
}

fn optStr(v: ?Py) ?[]const u8 {
    const x = v orelse return null;
    return if (x == .str and x.str.len > 0) x.str else null;
}

const Stage = struct {
    a: Allocator,
    env: probe.Env,
    journal: Py,
    build_dirs: []const []const u8,
    tmp_dirs: []const []const u8,
    eessi: ?[]const u8,
    eessi_prefix: ?[]const u8,
    software: []const u8,
    generation: []const u8,
    pairs: []Pair,
    exempt: []const []const u8,
    allowed: []const []const u8,
    temporary: []const []const u8,
    prepare: bool,
    loaders: std.StringHashMapUnmanaged([]const []const u8) = .empty,
    problems: std.ArrayList(Problem) = .empty,
    objects: usize = 0,

    fn add(s: *Stage, which: usize, comptime f: []const u8, args: anytype) void {
        s.problems.append(s.a, .{ .check = which, .message = s.a.print(f, args) catch oom() }) catch oom();
    }

    /// Where a path the stage records is now: a run's install paths name its
    /// staged trees.
    fn locate(s: *Stage, path: []const u8) []const u8 {
        for (s.pairs) |p| {
            if (std.mem.eql(u8, path, p.old) or (path.len > p.old.len and std.mem.startsWith(u8, path, p.old) and path[p.old.len] == '/'))
                return s.a.print("{s}{s}", .{ p.new, path[p.old.len..] }) catch oom();
        }
        return path;
    }

    fn temporaryRoot(s: *Stage, path: []const u8) ?[]const u8 {
        const clean = lexicalClean(s.a, path) orelse return null;
        // The software, modules, state and generation prefixes are the site.
        // A path inside them is not a /tmp reference when the site lives under
        // /tmp. A build or temporary directory outside those prefixes still is.
        if (under(clean, s.exempt)) return null;
        for (s.temporary) |root| if (under(clean, &.{root})) return root;
        return null;
    }

    fn checkAll(s: *Stage, mods: []const Py, trees: []const []const u8, lmod: ?[]const u8) void {
        for (mods, trees) |m, root| {
            const live = admin.abspath(s.a, str(pyfmt.get(m, "live_software")));
            const install = if (live.len > s.software.len + 1) live[s.software.len + 1 ..] else "";
            s.tree(install, root);
            s.moduleFile(m);
            if (lmod) |l| s.load(m, l);
            s.access(install, m, root);
        }
    }

    fn tree(s: *Stage, install: []const u8, root: []const u8) void {
        const top = fsx.statAtFlags(fsx.cwd, root, linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT | linux.AT.STATX_DONT_SYNC, fsx.type_statx_mask) catch |err| {
            s.add(access_check, "{s} cannot be read: {s}", .{ install, strerror(err) });
            return;
        };
        const acls = directoryAcls(s.a, root) catch &.{};
        const wants: u32 = if (acls.len > 0 or s.prepare) 0 else top.perm() & 0o044;
        var dir_buf: [64 * 1024]u8 align(8) = undefined;
        var walk: Walk = .{ .s = s, .install = install, .wants = wants, .dir_buf = &dir_buf };
        walk.dir(root, "");
        if (walk.unreadable > 0)
            s.add(access_check, "{s}: {d} entries are less readable than the tree's top directory, the first {s}", .{ install, walk.unreadable, walk.first.? });
    }

    fn file(s: *Stage, path: []const u8, rel: []const u8, shown: []const u8, st: fsx.Stat) void {
        _ = st;
        const f = pathwalk.openFile(path, true) catch |err| {
            s.add(access_check, "{s} cannot be read: {s}", .{ shown, strerror(err) });
            return;
        };
        defer sys.close(f.fd);
        const size = f.stat.size;
        const head = readAt(s.a, f.fd, 0, 4, size) catch |err| {
            s.add(access_check, "{s} cannot be read: {s}", .{ shown, strerror(err) });
            return;
        };
        if (std.mem.eql(u8, head, "\x7fELF")) {
            if (readElf(s.a, f.fd, size)) |maybe| {
                if (maybe) |e| s.elf(path, shown, e) else s.add(elf_check, "{s}: ELF object could not be parsed", .{shown});
            } else |_| s.add(elf_check, "{s}: ELF object could not be parsed", .{shown});
        }
        if (std.mem.eql(u8, rel, "easybuild") or std.mem.startsWith(u8, rel, "easybuild/")) return;
        if (referencePartial(size, scan_limit))
            s.add(references_check, "{s}: size {d} exceeds {d} bytes; the bytes after the first {d} were not scanned", .{ shown, size, scan_limit, scan_limit });
        var file_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer file_arena.deinit();
        const fa = file_arena.allocator();
        const base = pdirname(path);
        const no_site: []const []const u8 = &.{};
        const seeks = fa.alloc(Seek, s.build_dirs.len + s.tmp_dirs.len) catch oom();
        for (s.build_dirs, 0..) |root, i| seeks[i] = .{ .root = root, .eb_tmp = false, .site = no_site };
        for (s.tmp_dirs, 0..) |root, i| seeks[s.build_dirs.len + i] = .{ .root = root, .eb_tmp = true, .site = s.exempt };
        var scan = TokenScan{};
        defer scan.deinit(fa);
        const covered = referenceCovered(size, scan_limit);
        var off: u64 = 0;
        var buf: [scan_chunk]u8 = undefined;
        while (off < covered) {
            const want: usize = @intCast(@min(covered - off, buf.len));
            const got = readInto(f.fd, off, buf[0..want]) catch |err| {
                s.add(access_check, "{s} cannot be read: {s}", .{ shown, strerror(err) });
                return;
            };
            if (got == 0) break;
            if (seeks.len != 0 and !seeksFilled(seeks)) scan.feed(fa, buf[0..got], seeks, s.exempt, base);
            off += got;
            if (got < want) break;
        }
        if (!seeksFilled(seeks)) scan.finish(fa, seeks, s.exempt, base);
        for (seeks[0..s.build_dirs.len]) |seek| if (seek.hit) |token|
            s.add(references_check, "{s}: names {s}, in the build directory {s}", .{ shown, token, seek.root });
        for (seeks[s.build_dirs.len..]) |seek| if (seek.hit) |token|
            s.add(references_check, "{s}: names {s}, an EasyBuild temporary directory", .{ shown, token });
    }

    fn link(s: *Stage, path: []const u8, shown: []const u8) void {
        var zb: [sys.path_max:0]u8 = undefined;
        const z = sys.z(&zb, path) catch {
            s.add(references_check, "{s}: symbolic link cannot be read", .{shown});
            return;
        };
        const raw = readLinkFd(s.a, linux.AT.FDCWD, z.ptr) orelse {
            s.add(references_check, "{s}: symbolic link cannot be read", .{shown});
            return;
        };
        const joined = if (raw[0] == '/') raw else pjoin(s.a, pdirname(path), raw);
        const clean = lexicalClean(s.a, joined) orelse {
            s.add(references_check, "{s}: symbolic link to {s} escapes the filesystem root", .{ shown, raw });
            return;
        };
        const canon = switch (resolveChain(s.a, clean)) {
            .ok => |p| p,
            .missing => clean,
            .blocked => blk: {
                s.add(references_check, "{s}: symbolic link to {s} cannot be resolved", .{ shown, raw });
                break :blk clean;
            },
        };
        if (s.temporaryRoot(canon)) |root|
            s.add(references_check, "{s}: symbolic link to {s}, under {s}", .{ shown, canon, root });
    }

    fn elf(s: *Stage, path: []const u8, shown: []const u8, e: Elf) void {
        const a = s.a;
        s.objects += 1;
        const origin = pdirname(path);
        const labelled = [_]struct { label: []const u8, value: ?[]const u8 }{ .{ .label = "RPATH", .value = e.rpath }, .{ .label = "RUNPATH", .value = e.runpath } };
        for (labelled) |item| {
            var it = std.mem.splitScalar(u8, item.value orelse "", ':');
            while (it.next()) |entry_path| {
                if (entry_path.len == 0) continue;
                const real = expandOrigin(a, entry_path, origin) orelse {
                    s.add(references_check, "{s}: {s} entry {s} escapes the filesystem root", .{ shown, item.label, entry_path });
                    continue;
                };
                if (s.temporaryRoot(real)) |root| {
                    // Build directories are reported from the file bytes as
                    // "names ..., in the build directory", not as a run-path line.
                    if (under(real, s.build_dirs)) continue;
                    s.add(references_check, "{s}: {s} entry {s} is under {s}", .{ shown, item.label, real, root });
                }
            }
        }
        var loader: ?[]const u8 = null;
        if (e.interp.len > 0) {
            const located = s.locate(e.interp);
            const cleaned = lexicalClean(a, located) orelse located;
            switch (resolveChain(a, cleaned)) {
                .ok => |p| {
                    // Without EESSI the loader's own search path is the
                    // contract. With EESSI, the loader stays in the stage,
                    // the site prefix, EESSI, or a trusted system loader.
                    if (s.eessi != null and !under(p, s.allowed) and !trustedSystemLoader(p))
                        s.add(elf_check, "{s}: loader {s} is outside the stage, the site prefix and EESSI", .{ shown, e.interp });
                    loader = p;
                },
                .missing => {
                    s.add(elf_check, "{s}: loader {s} not found", .{ shown, e.interp });
                    return;
                },
                .blocked => {
                    s.add(elf_check, "{s}: loader {s} cannot be resolved", .{ shown, e.interp });
                    return;
                },
            }
        }
        if (loader == null) {
            if (defaultLoader(e.machine)) |name| {
                loader = lexicalClean(a, pjoin(a, s.eessi_prefix orelse "/", name));
            }
        }
        const system = s.systemDirs(loader);
        var dirs: std.ArrayList([]const u8) = .empty;
        for ([_]?[]const u8{ if (e.runpath == null) e.rpath else null, e.runpath }) |value| {
            var it = std.mem.splitScalar(u8, value orelse "", ':');
            while (it.next()) |dir_entry| {
                if (dir_entry.len == 0) continue;
                const real = expandOrigin(a, dir_entry, origin) orelse continue;
                const relocated = lexicalClean(a, s.locate(real)) orelse real;
                dirs.append(a, relocated) catch oom();
            }
        }
        dirs.appendSlice(a, system) catch oom();
        var allowed: std.ArrayList([]const u8) = .empty;
        allowed.appendSlice(a, s.allowed) catch oom();
        if (s.eessi == null) for (system) |d| allowed.append(a, d) catch oom();
        const searched = (e.rpath != null and e.rpath.?.len > 0) or (e.runpath != null and e.runpath.?.len > 0);
        for (e.needed) |name| {
            var found: ?[]const u8 = null;
            var blocked = false;
            if (std.mem.findScalar(u8, name, '/') != null) {
                const candidate = lexicalClean(a, s.locate(name)) orelse "";
                switch (resolveLibrary(a, candidate)) {
                    .path => |p| found = p,
                    .bad => blocked = true,
                    .absent => {},
                }
            } else for (dirs.items) |d| {
                switch (resolveLibrary(a, pjoin(a, d, name))) {
                    .path => |p| {
                        found = p;
                        break;
                    },
                    .bad => {
                        blocked = true;
                        break;
                    },
                    .absent => {},
                }
            }
            if (found) |resolved| {
                if (!under(resolved, allowed.items))
                    s.add(elf_check, "{s}: {s} resolves to {s}, outside the stage, the site prefix and EESSI", .{ shown, name, resolved });
            } else if (blocked) {
                s.add(elf_check, "{s}: {s} could not be resolved", .{ shown, name });
            } else {
                s.add(elf_check, "{s}: {s} not found{s}", .{ shown, name, if (searched) "" else " (no RPATH or RUNPATH)" });
            }
        }
    }

    fn systemDirs(s: *Stage, loader: ?[]const u8) []const []const u8 {
        const l = loader orelse return &.{};
        if (s.loaders.get(l)) |d| return d;
        const inside = under(l, &.{s.generation});
        const dirs = if (inside) beside(s.a, l) else loaderDirs(s.a, l);
        s.loaders.put(s.a, l, dirs) catch oom();
        return dirs;
    }

    fn moduleFile(s: *Stage, m: Py) void {
        s.moduleFileWithin(m, module_byte_limit);
    }

    fn moduleFileWithin(s: *Stage, m: Py, limit: u64) void {
        const rel = str(pyfmt.get(m, "rel"));
        const prepared = str(pyfmt.get(m, "prepared"));
        const f = pathwalk.openFile(prepared, true) catch |err| {
            s.add(references_check, "module file {s}: cannot be read: {s}", .{ rel, strerror(err) });
            return;
        };
        defer sys.close(f.fd);
        const base = pdirname(prepared);
        const seeks = s.a.alloc(Seek, s.temporary.len) catch oom();
        for (s.temporary, 0..) |root, i| seeks[i] = .{ .root = root, .eb_tmp = false, .site = s.exempt };
        var buf: [module_chunk]u8 = undefined;
        const got = readModuleChunks(s.a, f.fd, limit, &buf, seeks, s.exempt, base) catch |err| {
            s.add(references_check, "module file {s}: cannot be read: {s}", .{ rel, strerror(err) });
            return;
        };
        const want = str(pyfmt.get(m, "new_hash"));
        if (want.len != got.len or !std.ascii.eqlIgnoreCase(want, got[0..]))
            s.add(references_check, "module file {s}: sha256 is {s}, journal new_hash is {s}", .{ rel, got[0..], want });
        for (seeks) |seek| if (seek.hit) |token| {
            s.add(references_check, "module file {s}: names {s}, under {s}", .{ rel, token, seek.root });
            return;
        };
    }

    fn load(s: *Stage, m: Py, lmod: []const u8) void {
        const a = s.a;
        const rel = str(pyfmt.get(m, "rel"));
        var parts: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, rel, '/');
        while (it.next()) |p| parts.append(a, p) catch oom();
        const tail = parts.items[if (parts.items.len >= 2) parts.items.len - 2 else 0..];
        var name = std.mem.join(a, "/", tail) catch oom();
        if (std.mem.endsWith(u8, name, ".lua")) name = name[0 .. name.len - 4];
        const lead = parts.items[0 .. parts.items.len - tail.len];
        const stage = admin.abspath(a, str(pyfmt.get(s.journal, "stage_modules")));
        const staged = pjoin(a, stage, rel);
        var path: std.ArrayList([]const u8) = .empty;
        for ([_][]const u8{ stage, admin.abspath(a, str(pyfmt.get(s.journal, "modules"))) }) |top| {
            var dir = top;
            for (lead) |p| dir = pjoin(a, dir, p);
            path.append(a, dir) catch oom();
        }
        var inherited = std.mem.splitScalar(u8, s.env.get("MODULEPATH") orelse "", ':');
        while (inherited.next()) |p| {
            if (p.len == 0 or p[0] != '/') continue;
            const c = lexicalClean(a, p) orelse continue;
            if (c.len < 2 or s.temporaryRoot(c) != null) continue;
            path.append(a, c) catch oom();
        }
        const exe = lmodExecutable(a, s.env, lmod) catch |err| switch (err) {
            error.Missing => {
                s.add(modules_check, "module file {s}: cannot run {s}: No such file or directory", .{ rel, lmod });
                return;
            },
            error.Unresolved => {
                s.add(modules_check, "module file {s}: cannot run {s}: cannot be resolved", .{ rel, lmod });
                return;
            },
            error.Unsafe => {
                s.add(modules_check, "module file {s}: LMOD_CMD {s} is not an absolute path to a non-world-writable executable", .{ rel, lmod });
                return;
            },
        };
        var b = common.env.Builder.fromEnv(a, common.env.Env.fromEnvp(s.env.envp)) catch oom();
        const names = a.dupe([]const u8, b.names.items) catch oom();
        for (names) |n| {
            if (std.mem.eql(u8, n, "LOADEDMODULES") or std.mem.eql(u8, n, "_LMFILES_") or std.mem.startsWith(u8, n, "_ModuleTable") or std.mem.startsWith(u8, n, "__LMOD_REF_COUNT")) b.unset(n);
        }
        b.set("MODULEPATH", std.mem.join(a, ":", path.items) catch oom()) catch oom();
        b.set("LMOD_IGNORE_CACHE", "1") catch oom();
        const envp = b.envp() catch |err| {
            s.add(modules_check, "module file {s}: cannot run {s}: {s}", .{ rel, lmod, strerror(err) });
            return;
        };
        const done = proc.run(a, exe, &.{ lmod, "bash", "load", name }, envp, .{
            .stdout_limit = 64 << 20,
            .stderr_limit = 16 << 20,
            .timeout_ms = lmod_timeout_s * 1000,
            .grace_ms = 0,
            .new_session = false,
            .exec_error = true,
        }) catch |err| {
            if (err == error.TimedOut) {
                s.add(modules_check, "module file {s}: Lmod did not load {s} within {d} seconds", .{ rel, name, lmod_timeout_s });
            } else {
                s.add(modules_check, "module file {s}: cannot run {s}: {s}", .{ rel, lmod, strerror(err) });
            }
            return;
        };
        const code: i64 = switch (done.term) {
            .exited => |c| c,
            .signaled => |sig| -@as(i64, sig),
        };
        const out = pytext.decodeReplace(a, done.stdout) catch oom();
        var values: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
        var lines = std.mem.splitScalar(u8, out, '\n');
        while (lines.next()) |raw| if (assignment(std.mem.trim(u8, raw, " \t\r"))) |kv| values.put(a, kv[0], unquote(kv[1])) catch oom();
        if (code != 0 or values.get("_LMFILES_") == null) {
            var said: std.ArrayList([]const u8) = .empty;
            const err_text = pytext.decodeReplace(a, done.stderr) catch oom();
            var parts_it = std.mem.splitScalar(u8, err_text, '\n');
            while (parts_it.next()) |raw| {
                const part = std.mem.trim(u8, raw, " \t\r");
                if (part.len > 0) {
                    said.append(a, part) catch oom();
                } else if (said.items.len > 0) break;
            }
            const reason = if (said.items.len > 0) std.mem.join(a, " ", said.items) catch oom() else a.print("exit status {d}", .{code}) catch oom();
            s.add(modules_check, "module file {s}: Lmod did not load {s}: {s}", .{ rel, name, reason });
            return;
        }
        const lmfiles = values.get("_LMFILES_").?;
        var listed = std.mem.splitScalar(u8, lmfiles, ':');
        const loaded = while (listed.next()) |p| {
            if (std.mem.eql(u8, p, staged)) break true;
        } else false;
        if (!loaded) s.add(modules_check, "module file {s}: Lmod loaded {s}, not {s}", .{ rel, lmfiles, staged });
        const keys = a.dupe([]const u8, values.keys()) catch oom();
        std.mem.sort([]const u8, keys, {}, lessText);
        for (keys) |key| {
            if (!std.mem.startsWith(u8, key, "EBROOT")) continue;
            const value = values.get(key).?;
            if (!isDir(s.locate(value))) s.add(modules_check, "module file {s}: {s} names {s}, which is not a directory", .{ rel, key, value });
        }
    }

    fn access(s: *Stage, install: []const u8, m: Py, root: []const u8) void {
        const a = s.a;
        const euid = linux.geteuid();
        const live = admin.abspath(a, str(pyfmt.get(m, "live_software")));
        var tops: [2]Top = undefined;
        for ([_][]const u8{ root, live }, 0..) |p, i| {
            tops[i] = topAccess(a, p) catch |err| {
                s.add(access_check, "{s}: cannot read access metadata of {s}: {s}", .{ install, p, strerror(err) });
                return;
            };
        }
        const mine = tops[0].info;
        const theirs = tops[1].info;
        if (euid != 0 and mine.uid != euid)
            s.add(access_check, "{s}: the staged tree belongs to uid {d}, not uid {d}, which publishes it", .{ install, mine.uid, euid });
        if (!s.prepare) {
            if (mine.uid != theirs.uid or mine.gid != theirs.gid)
                s.add(access_check, "{s}: the staged tree is owned by {d}:{d}, the live tree by {d}:{d}", .{ install, mine.uid, mine.gid, theirs.uid, theirs.gid });
            // The comparison of the top directory covers 0o7077: the bits
            // for group and others, and set-user-ID, set-group-ID and sticky.
            // A restricted tree often carries set-group-ID, so that what is
            // made in it keeps its group.
            if (mine.perm() & 0o077 != theirs.perm() & 0o077) {
                s.add(access_check, "{s}: the staged tree has mode {o:0>4} and the live tree {o:0>4}; publishing would change what group and others may do", .{ install, mine.perm(), theirs.perm() });
            } else if (mine.perm() & 0o7000 != theirs.perm() & 0o7000) {
                s.add(access_check, "{s}: the staged tree has mode {o:0>4} and the live tree {o:0>4}; publishing would change the set-user-ID, set-group-ID or sticky bit", .{ install, mine.perm(), theirs.perm() });
            }
            if (!sameXattrs(tops[0].acls, tops[1].acls))
                s.add(access_check, "{s}: the staged tree's ACLs are not the live tree's", .{install});
        }
        for ([_][]const u8{ live, admin.abspath(a, str(pyfmt.get(m, "live_module"))) }) |target| {
            const directory = nearestDir(target);
            var zb: [sys.path_max:0]u8 = undefined;
            const z = sys.z(&zb, directory) catch continue;
            if (linux.errno(linux.faccessat(linux.AT.FDCWD, z.ptr, linux.W_OK | linux.X_OK, 0)) != .SUCCESS) {
                s.add(access_check, "{s}: uid {d} cannot write {s}", .{ install, euid, directory });
                continue;
            }
            const parent = fsx.statAt(fsx.cwd, directory, true) catch continue;
            const owner = (fsx.statAt(fsx.cwd, target, false) catch continue).uid;
            if (euid != 0 and parent.mode & 0o1000 != 0 and euid != parent.uid and euid != owner)
                s.add(access_check, "{s}: {s} is sticky and {s} belongs to uid {d}", .{ install, directory, target, owner });
        }
    }
};

fn lessText(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.order(u8, x, y) == .lt;
}

/// The closest existing directory above `path`: where publication creates
/// what is missing.
fn nearestDir(path: []const u8) []const u8 {
    var directory = pdirname(path);
    while (!std.mem.eql(u8, directory, "/") and !isDir(directory)) directory = pdirname(directory);
    return directory;
}

/// NAME=VALUE; as Lmod's bash output assigns a variable.
fn assignment(line: []const u8) ?[2][]const u8 {
    if (line.len == 0 or !(std.ascii.isAlphabetic(line[0]) or line[0] == '_')) return null;
    var i: usize = 1;
    while (i < line.len and (std.ascii.isAlphanumeric(line[i]) or line[i] == '_')) i += 1;
    if (i >= line.len or line[i] != '=' or line[line.len - 1] != ';' or line.len < i + 2) return null;
    return .{ line[0..i], line[i + 1 .. line.len - 1] };
}

fn unquote(value: []const u8) []const u8 {
    if (value.len >= 2 and value[0] == value[value.len - 1] and (value[0] == '\'' or value[0] == '"')) return value[1 .. value.len - 1];
    return value;
}

/// The executable subprocess would run for `name`: a path as given, a bare
/// name looked up on PATH.
fn resolve(a: Allocator, env: probe.Env, name: []const u8) ?[]const u8 {
    if (std.mem.findScalar(u8, name, '/') != null) return admin.abspath(a, name);
    return proc.which(a, name, probe.absoluteEntries(a, env.get("PATH") orelse "")) catch oom();
}

fn beside(a: Allocator, loader: []const u8) []const []const u8 {
    const base = pdirname(loader);
    return a.dupe([]const u8, &.{ base, pjoin(a, pjoin(a, pdirname(base), "usr"), pbasename(base)) }) catch oom();
}

/// The loader's own system search path, as ld.so --help prints it. The
/// loader runs with only LC_ALL set, so a bare name is looked up on
/// Python's default path.
fn loaderDirs(a: Allocator, loader: []const u8) []const []const u8 {
    var dirs: std.ArrayList([]const u8) = .empty;
    collect: {
        const exe = (if (std.mem.findScalar(u8, loader, '/') != null) admin.abspath(a, loader) else proc.which(a, loader, "/bin:/usr/bin") catch oom()) orelse break :collect;
        var b = common.env.Builder.init(a);
        b.set("LC_ALL", "C") catch oom();
        const envp = b.envp() catch break :collect;
        const done = proc.run(a, exe, &.{ loader, "--help" }, envp, .{
            .stdout_limit = 16 << 20,
            .stdout_overflow = .truncate,
            .stderr_limit = 0,
            .timeout_ms = loader_timeout_s * 1000,
            .grace_ms = 0,
            .new_session = false,
            .exec_error = true,
        }) catch break :collect;
        var lines = std.mem.splitScalar(u8, done.stdout, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (!std.mem.endsWith(u8, line, system_suffix)) continue;
            const dir = std.mem.trim(u8, line[0 .. line.len - system_suffix.len], " \t");
            if (dir.len < 2 or dir[0] != '/' or relativeSegment(dir)) continue;
            const clean = lexicalClean(a, dir) orelse continue;
            switch (resolveChain(a, clean)) {
                .ok => |canon| dirs.append(a, canon) catch oom(),
                else => {},
            }
        }
    }
    return if (dirs.items.len > 0) dirs.items else beside(a, loader);
}

const Xattr = struct { name: []const u8, value: []const u8 };

/// `atomic.ops` rather than the system calls, so that the test artifact's
/// ACL model answers here as it does for publication.
fn xattrCall(f: anytype, args: anytype) sys.Error!usize {
    while (true) if (try sys.result(@call(.auto, f, args))) |n| return n;
}

/// A directory's system.* attributes, its access and default ACLs among
/// them, by name.
fn directoryAcls(a: Allocator, path: []const u8) sys.Error![]const Xattr {
    const fd = try sys.openat(fsx.cwd, path, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
    defer sys.close(fd);
    var list_cap: usize = 64 << 10;
    var list_buf: []u8 = &.{};
    const n = while (true) {
        list_buf = a.alloc(u8, list_cap) catch oom();
        if (xattrCall(atomic.ops.flistxattr, .{ fd, list_buf })) |got| {
            break got;
        } else |err| switch (err) {
            error.Unsupported => return &.{},
            error.Range => {
                if (list_cap >= 16 << 20) return err;
                list_cap *= 2;
            },
            else => |e| return e,
        }
    };
    var out: std.ArrayList(Xattr) = .empty;
    var it = std.mem.splitScalar(u8, list_buf[0..n], 0);
    while (it.next()) |name| {
        if (!std.mem.startsWith(u8, name, "system.")) continue;
        const zname = a.dupeSentinel(u8, name, 0) catch oom();
        var val_cap: usize = 64 << 10;
        var value_buf: []u8 = &.{};
        const got = while (true) {
            value_buf = a.alloc(u8, val_cap) catch oom();
            if (xattrCall(atomic.ops.fgetxattr, .{ fd, zname, value_buf })) |vlen| {
                break vlen;
            } else |err| switch (err) {
                error.Range => {
                    if (val_cap >= 16 << 20) return err;
                    val_cap *= 2;
                },
                else => |e| return e,
            }
        };
        out.append(a, .{ .name = zname, .value = value_buf[0..got] }) catch oom();
    }
    std.mem.sort(Xattr, out.items, {}, struct {
        fn less(_: void, x: Xattr, y: Xattr) bool {
            return std.mem.order(u8, x.name, y.name) == .lt;
        }
    }.less);
    return out.items;
}

fn sameXattrs(x: []const Xattr, y: []const Xattr) bool {
    if (x.len != y.len) return false;
    for (x, y) |p, q| if (!std.mem.eql(u8, p.name, q.name) or !std.mem.eql(u8, p.value, q.value)) return false;
    return true;
}

/// What the access comparison reads of a tree's top directory: its owner,
/// group and mode, and its ACLs.
pub const Top = struct { info: fsx.Stat, acls: []const Xattr };

pub fn topAccess(a: Allocator, path: []const u8) sys.Error!Top {
    return .{ .info = try fsx.statAtFlags(fsx.cwd, path, linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT | linux.AT.STATX_DONT_SYNC, fsx.meta_statx_mask), .acls = try directoryAcls(a, path) };
}

const access_acl = "system.posix_acl_access";
const default_acl = "system.posix_acl_default";

fn xattrValue(acls: []const Xattr, name: []const u8) ?[]const u8 {
    for (acls) |x| if (std.mem.eql(u8, x.name, name)) return x.value;
    return null;
}

fn aclChanged(live: []const Xattr, staged: []const Xattr, name: []const u8) bool {
    const l = xattrValue(live, name);
    const s = xattrValue(staged, name);
    if (l == null and s == null) return false;
    if (l == null or s == null) return true;
    return !std.mem.eql(u8, l.?, s.?);
}

/// Why publishing the tree with the top directory `staged` in place of the
/// one with `live` would open the installation further, or null. Narrower
/// than the comparison of `Stage.access`, which reports every difference:
/// this is what a run refuses when no --prepare program states the access
/// that the site intends, whether or not it verifies its stage.
pub fn opens(a: Allocator, staged: Top, live: Top) ?[]const u8 {
    const mine = staged.info;
    const theirs = live.info;
    const what: []const u8 = blk: {
        if (mine.perm() & 0o077 & ~theirs.perm() != 0) break :blk "give group or others permissions that the live tree does not";
        if (theirs.perm() & 0o2000 != 0 and mine.perm() & 0o2000 == 0) break :blk "drop the set-group-ID bit of the live tree";
        if ((mine.perm() & 0o7000) != (theirs.perm() & 0o7000)) break :blk "change the set-user-ID, set-group-ID or sticky bit of the live tree";
        if (mine.gid != theirs.gid) break :blk "change the group of the installation";
        if (aclChanged(live.acls, staged.acls, access_acl) or aclChanged(live.acls, staged.acls, default_acl))
            break :blk "change an access or default ACL of the live tree";
        return null;
    };
    return a.print("the staged tree has mode {o:0>4} and group {d}, the live tree mode {o:0>4} and group {d}; publishing would {s}", .{ mine.perm(), mine.gid, theirs.perm(), theirs.gid, what }) catch oom();
}

/// _entries and the per-entry checks of Stage.tree: depth first, names in
/// byte order.
const Walk = struct {
    s: *Stage,
    install: []const u8,
    wants: u32,
    unreadable: usize = 0,
    first: ?[]const u8 = null,
    dir_buf: []align(8) u8,

    fn shownFor(w: *Walk, rel: []const u8) []const u8 {
        return if (rel.len > 0) w.s.a.print("{s}/{s}", .{ w.install, rel }) catch oom() else w.install;
    }

    fn dir(w: *Walk, directory: []const u8, prefix: []const u8) void {
        const a = w.s.a;
        const names = listdir(a, directory, w.dir_buf) catch |err| {
            w.s.add(access_check, "{s} cannot be read: {s}", .{ w.shownFor(std.mem.trimEnd(u8, prefix, "/")), strerror(err) });
            return;
        };
        for (names) |name| {
            const path = pjoin(a, directory, name);
            const rel = a.print("{s}{s}", .{ prefix, name }) catch oom();
            const shown = w.shownFor(rel);
            const st = fsx.statAtCached(fsx.cwd, path, false) catch |err| {
                w.s.add(access_check, "{s} cannot be read: {s}", .{ shown, strerror(err) });
                continue;
            };
            if (st.isLink()) {
                w.s.link(path, shown);
                continue;
            }
            if (w.wants != 0 and (st.isDir() or st.isReg())) {
                const need = w.wants | (if (st.isDir()) w.wants >> 2 else 0);
                if (st.perm() & need != need) {
                    w.unreadable += 1;
                    if (w.first == null) w.first = shown;
                }
            }
            if (st.isReg() and !std.mem.eql(u8, rel, stamp)) w.s.file(path, rel, shown, st);
            if (st.isDir()) w.dir(path, a.print("{s}/", .{rel}) catch oom());
        }
    }
};

fn listdir(a: Allocator, directory: []const u8, dir_buf: []align(8) u8) sys.Error![]const []const u8 {
    const fd = try pathwalk.openDir(directory, true);
    defer sys.close(fd);
    var it = fsx.DirIter.initBorrowed(fd, dir_buf);
    var names: std.ArrayList([]const u8) = .empty;
    while (try it.next()) |e| names.append(a, a.dupe(u8, e.name) catch oom()) catch oom();
    std.mem.sort([]const u8, names.items, {}, lessText);
    return names.items;
}

/// Check a built run's staged trees; the problems come grouped by check, in
/// the order they were found.
pub fn check(a: Allocator, env: probe.Env, journal: Py, trees: []const []const u8, prepare: bool) Outcome {
    const lmod: ?[]const u8 = if (env.get("LMOD_CMD")) |l| (if (l.len > 0) l else null) else null;
    const computed = context(a, strs(a, pyfmt.get(journal, "eb_args")), env);
    var context_bad = false;
    var build_dirs = cleanRoots(a, strs(a, pyfmt.get(computed, "build_dirs")));
    var tmp_dirs = cleanRoots(a, strs(a, pyfmt.get(computed, "tmp_dirs")));
    if (pyfmt.get(journal, "verify_context")) |recorded| if (pyfmt.truthy(recorded)) {
        if (recorded != .dict) {
            context_bad = true;
        } else {
            const bd = pyfmt.get(recorded, "build_dirs");
            const td = pyfmt.get(recorded, "tmp_dirs");
            if (!listOfAbsolute(a, bd) or !listOfAbsolute(a, td)) context_bad = true;
            if (bd) |v| {
                if (v == .list) build_dirs = unionRoots(a, build_dirs, cleanRoots(a, strs(a, bd)));
            }
            if (td) |v| {
                if (v == .list) tmp_dirs = unionRoots(a, tmp_dirs, cleanRoots(a, strs(a, td)));
            }
            if (pyfmt.get(recorded, "eessi")) |e| if (e == .str and e.str.len > 0) {
                const c = lexicalClean(a, admin.abspath(a, e.str)) orelse "";
                if (c.len < 2) context_bad = true;
            };
        }
    };
    const mods = blk: {
        const v = pyfmt.get(journal, "modules_plan") orelse break :blk &[_]Py{};
        break :blk if (v == .list) v.list else &[_]Py{};
    };
    const n = @min(mods.len, trees.len);
    var pairs: std.ArrayList(Pair) = .empty;
    for (mods[0..n], trees[0..n]) |m, t| {
        pairs.append(a, .{ .old = admin.abspath(a, str(pyfmt.get(m, "staged"))), .new = t }) catch oom();
        pairs.append(a, .{ .old = admin.abspath(a, str(pyfmt.get(m, "live_software"))), .new = t }) catch oom();
    }
    std.mem.sort(Pair, pairs.items, {}, struct {
        fn longer(_: void, x: Pair, y: Pair) bool {
            return x.old.len > y.old.len;
        }
    }.longer);
    var bad_roots: std.ArrayList([]const u8) = .empty;
    var generation: []const u8 = "";
    var software: []const u8 = "";
    var exempt: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "generation_root", "state_root", "software", "modules" }) |key| {
        const root = takeRoot(a, str(pyfmt.get(journal, key)), &bad_roots, key);
        if (std.mem.eql(u8, key, "generation_root")) generation = root;
        if (std.mem.eql(u8, key, "software")) software = root;
        if (root.len > 1) exempt.append(a, root) catch oom();
    }
    const eessi_raw = optStr(pyfmt.get(computed, "eessi"));
    const eessi: ?[]const u8 = if (eessi_raw) |e| blk: {
        const c = lexicalClean(a, e) orelse break :blk null;
        break :blk if (c.len > 1) c else null;
    } else null;
    if (eessi_raw != null and eessi == null) context_bad = true;
    var allowed: std.ArrayList([]const u8) = .empty;
    if (generation.len > 1) allowed.append(a, generation) catch oom();
    if (software.len > 1) allowed.append(a, software) catch oom();
    if (eessi) |e| allowed.append(a, e) catch oom();
    var temporary: std.ArrayList([]const u8) = .empty;
    temporary.appendSlice(a, build_dirs) catch oom();
    temporary.appendSlice(a, tmp_dirs) catch oom();
    const eprefix_raw = optStr(pyfmt.get(computed, "eessi_prefix"));
    const eprefix: ?[]const u8 = if (eprefix_raw) |e| blk: {
        const c = lexicalClean(a, e) orelse break :blk null;
        break :blk if (c.len > 1) c else null;
    } else null;
    var s: Stage = .{
        .a = a,
        .env = env,
        .journal = journal,
        .build_dirs = build_dirs,
        .tmp_dirs = tmp_dirs,
        .eessi = eessi,
        .eessi_prefix = eprefix,
        .software = software,
        .generation = generation,
        .pairs = pairs.items,
        .exempt = exempt.items,
        .allowed = allowed.items,
        .temporary = temporary.items,
        .prepare = prepare,
    };
    for (bad_roots.items) |key| s.add(access_check, "{s} is not an absolute directory prefix", .{key});
    if (context_bad) s.add(access_check, "verify_context build_dirs and tmp_dirs must be arrays of absolute paths and cannot replace the computed roots", .{});
    if (mods.len != trees.len)
        s.add(access_check, "modules_plan has {d} entries for {d} staged trees", .{ mods.len, trees.len });
    s.checkAll(mods[0..n], trees[0..n], lmod);
    if (n < trees.len) for (trees[n..]) |root| s.tree(root, root);
    var grouped: std.ArrayList(Problem) = .empty;
    for (checks, 0..) |_, c| for (s.problems.items) |p| if (p.check == c) grouped.append(a, p) catch oom();
    return .{ .problems = grouped.items, .objects = s.objects, .lmod = lmod != null };
}

/// The verify.json text and the record the journal keeps.
pub fn report(a: Allocator, run_id: []const u8, outcome: Outcome, at: f64, path: []const u8) struct { text: []const u8, record: Py } {
    var counts: [checks.len]Py.Entry = undefined;
    for (checks, 0..) |name, c| {
        var n: i64 = 0;
        for (outcome.problems) |p| if (p.check == c) {
            n += 1;
        };
        counts[c] = entry(name, if (c == modules_check and !outcome.lmod) .null else .{ .int = n });
    }
    const checks_py: Py = .{ .dict = a.dupe(Py.Entry, &counts) catch oom() };
    const skipped: Py = if (outcome.lmod) .{ .dict = &.{} } else .{ .dict = a.dupe(Py.Entry, &.{entry("modules", Py.s("LMOD_CMD is not set"))}) catch oom() };
    const result = if (outcome.problems.len > 0) "fail" else "pass";
    var listed: std.ArrayList(Py) = .empty;
    for (outcome.problems) |p| listed.append(a, .{ .dict = a.dupe(Py.Entry, &.{ entry("check", Py.s(checks[p.check])), entry("message", Py.s(p.message)) }) catch oom() }) catch oom();
    const body: Py = .{ .dict = a.dupe(Py.Entry, &.{
        entry("run_id", Py.s(run_id)),
        entry("result", Py.s(result)),
        entry("at", .{ .float = at }),
        entry("checks", checks_py),
        entry("skipped", skipped),
        entry("elf_objects", .{ .int = @intCast(outcome.objects) }),
        entry("problems", .{ .list = listed.items }),
    }) catch oom() };
    const text = a.print("{s}\n", .{json.dumps(a, body, 2, true) catch oom()}) catch oom();
    const record: Py = .{ .dict = a.dupe(Py.Entry, &.{
        entry("result", Py.s(result)),
        entry("at", .{ .float = at }),
        entry("checks", checks_py),
        entry("skipped", skipped),
        entry("elf_objects", .{ .int = @intCast(outcome.objects) }),
        entry("report", Py.s(path)),
        entry("forced", .{ .bool = false }),
    }) catch oom() };
    return .{ .text = text, .record = record };
}

fn log(comptime f: []const u8, args: anytype) void {
    common.cli.out("eb-staged-rebuild: " ++ f ++ "\n", args);
}

/// The lines verify prints once its report is written.
pub fn logReport(a: Allocator, run_id: []const u8, outcome: Outcome, path: []const u8) void {
    for (outcome.problems[0..@min(outcome.problems.len, shown_limit)]) |p| log("verify: {s}: {s}", .{ checks[p.check], p.message });
    if (outcome.problems.len > shown_limit) log("verify: {d} more problem(s) in {s}", .{ outcome.problems.len - shown_limit, path });
    var counts: std.ArrayList(u8) = .empty;
    for (checks, 0..) |name, c| {
        if (c > 0) counts.appendSlice(a, ", ") catch oom();
        if (c == modules_check and !outcome.lmod) {
            counts.print(a, "{s} skipped (LMOD_CMD is not set)", .{name}) catch oom();
            continue;
        }
        var n: usize = 0;
        for (outcome.problems) |p| if (p.check == c) {
            n += 1;
        };
        counts.print(a, "{s} {d}", .{ name, n }) catch oom();
    }
    log("verify {s}: {s} ({s}); {d} ELF object(s); report {s}", .{ run_id, if (outcome.problems.len > 0) "fail" else "pass", counts.items, outcome.objects, path });
}

test "paths join and split as posixpath does" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("/a/b", pjoin(a, "/a", "b"));
    try std.testing.expectEqualStrings("/a/b", pjoin(a, "/a/", "b"));
    try std.testing.expectEqualStrings("/b", pjoin(a, "/a", "/b"));
    try std.testing.expectEqualStrings("b", pjoin(a, "", "b"));
    try std.testing.expectEqualStrings("/a", pdirname("/a/b"));
    try std.testing.expectEqualStrings("/", pdirname("/a"));
    try std.testing.expectEqualStrings("", pdirname("a"));
    try std.testing.expectEqualStrings("//", pdirname("//a"));
    try std.testing.expectEqualStrings("lib64", pbasename("/x/lib64"));
}

test "a reference is a whole path under the root, outside the exempt trees" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const exempt = [_][]const u8{"/b/state"};
    const site = [_][]const u8{"/tmp/site/software"};
    const none: []const []const u8 = &.{};
    try std.testing.expectEqualStrings("/b/build/x/y.c", find(a, "x=/b/build/x/y.c:z", "/b/build", &exempt, false, "", none).?);
    try std.testing.expect(find(a, "/a/b/build/x", "/b/build", &exempt, false, "", none) == null);
    try std.testing.expect(find(a, "/b/buildx/y", "/b/build", &exempt, false, "", none) == null);
    try std.testing.expectEqualStrings("/b/build", find(a, "\"/b/build\"", "/b/build", &exempt, false, "", none).?);
    try std.testing.expectEqualStrings("/b/state/x", find(a, "/b/state/x", "/b", &exempt, false, "", none).?);
    try std.testing.expectEqualStrings("/tmp/eb-ab_12xyz/log", find(a, " /tmp/eb-ab_12xyz/log ", "/tmp", &exempt, true, "", none).?);
    try std.testing.expect(find(a, "/tmp/eb-short", "/tmp", &exempt, true, "", none) == null);
    try std.testing.expect(find(a, "/tmp/tmux-1000", "/tmp", &exempt, true, "", none) == null);
    try std.testing.expect(find(a, "/tmp/site/software/demo/1", "/tmp", &exempt, false, "", &site) == null);
    try std.testing.expectEqualStrings("/tmp/eb-ab_12xyz/log", find(a, "/tmp/eb-ab_12xyz/log", "/tmp", &exempt, true, "", &site).?);
}

fn sameHit(got: ?[]const u8, want: ?[]const u8) !void {
    if (want) |w| {
        try std.testing.expectEqualStrings(w, got orelse return error.TestExpectedEqual);
    } else try std.testing.expect(got == null);
}

test "a chunked reference scan matches a whole-buffer scan" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const exempt = [_][]const u8{"/b/state"};
    const site = [_][]const u8{"/tmp/site/software"};
    const none: []const []const u8 = &.{};
    const samples = [_][]const u8{
        "x=/b/build/x/y.c:z",
        "/a/b/build/x",
        "/b/buildx/y",
        "\"/b/build\"",
        "/b/state/x",
        " /tmp/eb-ab_12xyz/log ",
        "/tmp/eb-short",
        "/tmp/tmux-1000",
        "/tmp/site/software/demo/1",
        ":////skip /b/build",
        "xx/b/build/tail",
    };
    for (samples) |sample| {
        const bound: u64 = sample.len;
        const want = find(a, sample, "/b/build", &exempt, false, "", none);
        var seek = [_]Seek{.{ .root = "/b/build", .eb_tmp = false, .site = none }};
        try std.testing.expect(!scanBytes(a, sample, bound, 1, &seek, &exempt, ""));
        try sameHit(seek[0].hit, want);
        var wide = [_]Seek{.{ .root = "/b/build", .eb_tmp = false, .site = none }};
        _ = scanBytes(a, sample, bound, 3, &wide, &exempt, "");
        try sameHit(wide[0].hit, want);
        const want_tmp = find(a, sample, "/tmp", &exempt, true, "", &site);
        var tmp = [_]Seek{.{ .root = "/tmp", .eb_tmp = true, .site = &site }};
        _ = scanBytes(a, sample, bound, 3, &tmp, &exempt, "");
        try sameHit(tmp[0].hit, want_tmp);
    }
}

test "a file at the reference limit is fully scanned" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const exempt: []const []const u8 = &.{};
    const none: []const []const u8 = &.{};
    const limit: u64 = 8;
    const exact = "/b/build";
    try std.testing.expectEqual(@as(usize, 8), exact.len);
    var at = [_]Seek{.{ .root = "/b/build", .eb_tmp = false, .site = none }};
    try std.testing.expect(!scanBytes(a, exact, limit, 3, &at, exempt, ""));
    try std.testing.expectEqualStrings("/b/build", at[0].hit.?);

    const late = "xxxxxxxx/b/build";
    var past = [_]Seek{.{ .root = "/b/build", .eb_tmp = false, .site = none }};
    try std.testing.expect(scanBytes(a, late, limit, 3, &past, exempt, ""));
    try std.testing.expect(past[0].hit == null);

    const shy = "/b/buil";
    var short = [_]Seek{.{ .root = "/b/build", .eb_tmp = false, .site = none }};
    try std.testing.expect(!scanBytes(a, shy, limit, 3, &short, exempt, ""));
    try std.testing.expect(short[0].hit == null);

    try std.testing.expect(!referencePartial(scan_limit, scan_limit));
    try std.testing.expect(referencePartial(scan_limit + 1, scan_limit));
    try std.testing.expectEqual(scan_limit, referenceCovered(scan_limit, scan_limit));
    try std.testing.expectEqual(scan_limit, referenceCovered(scan_limit + 1, scan_limit));
    try std.testing.expectEqual(scan_limit - 1, referenceCovered(scan_limit - 1, scan_limit));
    try std.testing.expectEqual(@as(usize, 64 * 1024), scan_chunk);
}

const empty_envp: proc.Envp = &[_:null]?[*:0]const u8{};

fn bareStage(a: Allocator, build_dirs: []const []const u8, temporary: []const []const u8) Stage {
    return .{
        .a = a,
        .env = .{ .envp = empty_envp },
        .journal = .{ .dict = &.{} },
        .build_dirs = build_dirs,
        .tmp_dirs = &.{},
        .eessi = null,
        .eessi_prefix = null,
        .software = "/",
        .generation = "/",
        .pairs = &.{},
        .exempt = &.{},
        .allowed = &.{},
        .temporary = temporary,
        .prepare = false,
    };
}

fn placeBytes(path: []const u8, size: u64, spots: []const struct { at: u64, bytes: []const u8 }) !void {
    const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    defer sys.close(fd);
    const rc = linux.ftruncate(fd, @intCast(size));
    if (linux.errno(rc) != .SUCCESS) return error.TruncateFailed;
    for (spots) |spot| {
        var off: usize = 0;
        while (off < spot.bytes.len) {
            const n = linux.pwrite(fd, spot.bytes[off..].ptr, spot.bytes.len - off, @intCast(spot.at + off));
            const k = (try sys.result(n)) orelse continue;
            if (k == 0) return error.ShortWrite;
            off += k;
        }
    }
}

fn problemText(a: Allocator, s: *Stage) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    for (s.problems.items) |p| {
        try list.appendSlice(a, p.message);
        try list.append(a, '\n');
    }
    return try list.toOwnedSlice(a);
}

fn scanFile(a: Allocator, path: []const u8, build_dirs: []const []const u8) ![]u8 {
    var stage = bareStage(a, build_dirs, &.{});
    const opened = try pathwalk.openFile(path, true);
    const st = opened.stat;
    sys.close(opened.fd);
    stage.file(path, "pkg/file", "pkg/file", st);
    return try problemText(a, &stage);
}

test "a measured file of 64 MiB is fully scanned and one byte past is partial" {
    const kib: usize = 64 * 1024;
    const mib: u64 = 64 * 1024 * 1024;
    try std.testing.expectEqual(mib, scan_limit);
    try std.testing.expectEqual(kib, scan_chunk);
    try std.testing.expectEqual(@as(u64, 1024), mib / @as(u64, kib));

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try fsx.mkdtemp(a, "/tmp", "ebsr-scan-");
    defer fsx.deleteTree(a, fsx.cwd, dir) catch {};
    const cross = "/b/cross/edge";
    const inside = "/b/inside/ok";
    const late = "/b/past/no";
    const roots = [_][]const u8{ cross, inside, late };

    const exact_path = try std.fs.path.join(a, &.{ dir, "exact" });
    try placeBytes(exact_path, mib, &.{
        .{ .at = @as(u64, kib) - 4, .bytes = cross },
        .{ .at = mib - inside.len, .bytes = inside },
    });
    const exact = try scanFile(a, exact_path, &roots);
    try std.testing.expect(std.mem.indexOf(u8, exact, "exceeds") == null);
    try std.testing.expect(std.mem.indexOf(u8, exact, cross) != null);
    try std.testing.expect(std.mem.indexOf(u8, exact, inside) != null);
    try std.testing.expect(std.mem.indexOf(u8, exact, late) == null);

    const past_len = mib + 1 + late.len;
    const past_path = try std.fs.path.join(a, &.{ dir, "past" });
    try placeBytes(past_path, past_len, &.{
        .{ .at = @as(u64, kib) - 4, .bytes = cross },
        .{ .at = mib - inside.len, .bytes = inside },
        .{ .at = mib, .bytes = " " },
        .{ .at = mib + 1, .bytes = late },
    });
    const past = try scanFile(a, past_path, &roots);
    try std.testing.expect(std.mem.indexOf(u8, past, cross) != null);
    try std.testing.expect(std.mem.indexOf(u8, past, inside) != null);
    try std.testing.expect(std.mem.indexOf(u8, past, late) == null);
    const note = try std.fmt.allocPrint(a, "pkg/file: size {d} exceeds {d} bytes; the bytes after the first {d} were not scanned", .{ past_len, mib, mib });
    try std.testing.expect(std.mem.indexOf(u8, past, note) != null);

    const short_path = try std.fs.path.join(a, &.{ dir, "short" });
    const short_body = "/b/inside/ok";
    try placeBytes(short_path, short_body.len, &.{.{ .at = 0, .bytes = short_body }});
    const short = try scanFile(a, short_path, &roots);
    try std.testing.expect(std.mem.indexOf(u8, short, "exceeds") == null);
    try std.testing.expect(std.mem.indexOf(u8, short, inside) != null);
}

fn writeModule(path: []const u8, data: []const u8) !void {
    const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    defer sys.close(fd);
    try sys.writeAll(fd, data);
}

fn expectModuleRead(a: Allocator, body: []const u8, chunk: usize, limit: u64, roots: []const []const u8, exempt: []const []const u8, base: []const u8) !void {
    const dir = try fsx.mkdtemp(a, "/tmp", "ebsr-mod-");
    defer fsx.deleteTree(a, fsx.cwd, dir) catch {};
    const path = try std.fmt.allocPrint(a, "{s}/m.lua", .{dir});
    try writeModule(path, body);
    const opened = try pathwalk.openFile(path, true);
    defer sys.close(opened.fd);
    const seeks = try a.alloc(Seek, roots.len);
    for (roots, 0..) |root, i| seeks[i] = .{ .root = root, .eb_tmp = false, .site = exempt };
    const buf = try a.alloc(u8, chunk);
    const hash = try readModuleChunks(a, opened.fd, limit, buf, seeks, exempt, base);
    try std.testing.expectEqualStrings(&sha256Hex(body), &hash);
    for (roots, 0..) |root, i| {
        const want = find(a, body, root, exempt, false, base, exempt);
        if (want) |w| {
            try std.testing.expectEqualStrings(w, seeks[i].hit orelse return error.TestExpectedEqual);
        } else try std.testing.expect(seeks[i].hit == null);
    }
}

test "a prepared module hashed in chunks matches the whole file" {
    try std.testing.expectEqual(@as(usize, 64 * 1024), module_chunk);
    try std.testing.expectEqual(@as(u64, 1 << 30), module_byte_limit);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const exempt = [_][]const u8{"/opt/state"};
    const roots = [_][]const u8{ "/opt/build", "/tmp" };
    const base = "/opt/mods/pkg";
    const samples = [_][]const u8{
        "",
        "x",
        "prepend /opt/build/src.c and /tmp/work/log",
        "$ORIGIN/../../tmp/work",
        " /opt/state/keep /opt/build/no",
    };
    for (samples) |sample| {
        try expectModuleRead(a, sample, 1, module_byte_limit, &roots, &exempt, base);
        try expectModuleRead(a, sample, 3, module_byte_limit, &roots, &exempt, base);
        try expectModuleRead(a, sample, module_chunk, module_byte_limit, &roots, &exempt, base);
    }
    var split = try a.alloc(u8, module_chunk + 16);
    @memset(split, 'a');
    const marker = "/tmp/work/log";
    const at = module_chunk - 3;
    @memcpy(split[at..][0..marker.len], marker);
    try expectModuleRead(a, split, module_chunk, module_byte_limit, &roots, &exempt, base);
    try expectModuleRead(a, split, 5, module_byte_limit, &roots, &exempt, "");

    const exact = "/opt/build";
    try expectModuleRead(a, exact, 3, exact.len, &roots, &.{}, "");
    const over = "/opt/build/x";
    const dir = try fsx.mkdtemp(a, "/tmp", "ebsr-mod-");
    defer fsx.deleteTree(a, fsx.cwd, dir) catch {};
    const path = try std.fmt.allocPrint(a, "{s}/over.lua", .{dir});
    try writeModule(path, over);
    const opened = try pathwalk.openFile(path, true);
    defer sys.close(opened.fd);
    var seek = [_]Seek{.{ .root = "/opt/build", .eb_tmp = false, .site = &.{} }};
    var small: [4]u8 = undefined;
    try std.testing.expectError(error.StreamTooLong, readModuleChunks(a, opened.fd, exact.len, &small, &seek, &.{}, ""));
    try std.testing.expectEqualStrings("StreamTooLong", strerror(error.StreamTooLong));
}

test "a prepared module through Stage.moduleFile keeps the independent digest and the reference" {
    const kib: usize = 64 * 1024;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try fsx.mkdtemp(a, "/tmp", "ebsr-modmsg-");
    defer fsx.deleteTree(a, fsx.cwd, dir) catch {};
    const lengths = [_]usize{ 0, 1, kib - 1, kib, kib + 1, kib * 2 };
    for (lengths) |n| {
        const body = try a.alloc(u8, n);
        for (body, 0..) |*b, i| b.* = @truncate(i *% 17 +% 3);
        const path = try std.fmt.allocPrint(a, "{s}/n{d}.lua", .{ dir, n });
        try writeModule(path, body);
        const digest = sha256Hex(body);
        const entries = try a.dupe(Py.Entry, &.{
            .{ .key = "rel", .value = Py.s("demo/1.lua") },
            .{ .key = "prepared", .value = Py.s(path) },
            .{ .key = "new_hash", .value = Py.s(&digest) },
        });
        var stage = bareStage(a, &.{}, &.{});
        stage.moduleFile(.{ .dict = entries });
        try std.testing.expectEqual(@as(usize, 0), stage.problems.items.len);
    }

    var body = try a.alloc(u8, kib + 32);
    @memset(body, ' ');
    const token = "/tmp/eb-ab_12xyz/mod";
    const at = kib - 4;
    @memcpy(body[at..][0..token.len], token);
    const prepared = try std.fs.path.join(a, &.{ dir, "cross.lua" });
    try writeModule(prepared, body);
    const digest = sha256Hex(body);
    const want_hit = find(a, body, "/tmp", &.{}, false, "", &.{});
    try std.testing.expectEqualStrings(token, want_hit.?);
    const entries = try a.dupe(Py.Entry, &.{
        .{ .key = "rel", .value = Py.s("demo/1.lua") },
        .{ .key = "prepared", .value = Py.s(prepared) },
        .{ .key = "new_hash", .value = Py.s(&digest) },
    });
    const tmp_roots = [_][]const u8{"/tmp"};
    var stage = bareStage(a, &.{}, &tmp_roots);
    stage.moduleFile(.{ .dict = entries });
    try std.testing.expectEqual(@as(usize, 1), stage.problems.items.len);
    const named = try std.fmt.allocPrint(a, "module file demo/1.lua: names {s}, under /tmp", .{token});
    try std.testing.expectEqualStrings(named, stage.problems.items[0].message);

    const bad_entries = try a.dupe(Py.Entry, &.{
        .{ .key = "rel", .value = Py.s("demo/1.lua") },
        .{ .key = "prepared", .value = Py.s(prepared) },
        .{ .key = "new_hash", .value = Py.s("00") },
    });
    var bad = bareStage(a, &.{}, &tmp_roots);
    bad.moduleFile(.{ .dict = bad_entries });
    try std.testing.expectEqual(@as(usize, 2), bad.problems.items.len);
    const mismatch = try std.fmt.allocPrint(a, "module file demo/1.lua: sha256 is {s}, journal new_hash is 00", .{digest});
    try std.testing.expectEqualStrings(mismatch, bad.problems.items[0].message);
    try std.testing.expectEqualStrings(named, bad.problems.items[1].message);

    const missing = try a.dupe(Py.Entry, &.{
        .{ .key = "rel", .value = Py.s("demo/1.lua") },
        .{ .key = "prepared", .value = Py.s(try std.fs.path.join(a, &.{ dir, "missing.lua" })) },
        .{ .key = "new_hash", .value = Py.s(&digest) },
    });
    var gone = bareStage(a, &.{}, &tmp_roots);
    gone.moduleFile(.{ .dict = missing });
    try std.testing.expectEqual(@as(usize, 1), gone.problems.items.len);
    try std.testing.expect(std.mem.startsWith(u8, gone.problems.items[0].message, "module file demo/1.lua: cannot be read: "));
}

test "a prepared module past a small limit is refused through Stage.moduleFileWithin" {
    const body = "01234567";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try fsx.mkdtemp(a, "/tmp", "ebsr-capmsg-");
    defer fsx.deleteTree(a, fsx.cwd, dir) catch {};
    const path = try std.fs.path.join(a, &.{ dir, "small.lua" });
    try writeModule(path, body);
    const digest = sha256Hex(body);
    const entries = try a.dupe(Py.Entry, &.{
        .{ .key = "rel", .value = Py.s("demo/1.lua") },
        .{ .key = "prepared", .value = Py.s(path) },
        .{ .key = "new_hash", .value = Py.s(&digest) },
    });
    var at = bareStage(a, &.{}, &.{});
    at.moduleFileWithin(.{ .dict = entries }, body.len);
    try std.testing.expectEqual(@as(usize, 0), at.problems.items.len);
    var past = bareStage(a, &.{}, &.{});
    past.moduleFileWithin(.{ .dict = entries }, body.len - 1);
    try std.testing.expectEqual(@as(usize, 1), past.problems.items.len);
    const refusal = try std.fmt.allocPrint(a, "module file demo/1.lua: cannot be read: {s}", .{strerror(error.StreamTooLong)});
    try std.testing.expectEqualStrings(refusal, past.problems.items[0].message);
}

test "an Lmod assignment is NAME=VALUE; on its own line" {
    try std.testing.expectEqualStrings("EBROOTX", assignment("EBROOTX=/a/b;").?[0]);
    try std.testing.expectEqualStrings("/a/b", assignment("EBROOTX=/a/b;").?[1]);
    try std.testing.expectEqualStrings("", assignment("X=;").?[1]);
    try std.testing.expect(assignment("export EBROOTX;") == null);
    try std.testing.expect(assignment("1X=a;") == null);
    try std.testing.expect(assignment("X=a") == null);
    try std.testing.expectEqualStrings("a b", unquote("'a b'"));
}
