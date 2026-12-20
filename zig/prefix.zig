//! Prefix rewriting delegated to `zig_common.relocate` in `.cstring_in_place`
//! mode, preserving `eb-staged-rebuild`'s generation-to-stable rewrite
//! guarantees and ACL directory sealing.
const std = @import("std");
const pathwalk = @import("pathwalk.zig");
const dirseal = @import("dirseal.zig");
const linux = std.os.linux;
const common = @import("zig_common");
const main_mod = @import("main.zig");

const sys = common.sys;
const fsx = common.fsx;
const atomic = common.atomic;
const relocate = common.relocate;
const Allocator = std.mem.Allocator;

pub const Error = relocate.Error;
pub const Pair = relocate.Pair;

pub const prefixPair = relocate.prefixPair;
pub const replacePrefix = relocate.replacePrefix;
pub const openDirComponents = relocate.openDirComponents;
pub const closeChecked = relocate.closeChecked;
pub const fsyncCloseFd = relocate.fsyncCloseFd;

/// The test artifact fails this unlink when EB_STAGED_REBUILD_FAIL_AT names
/// `prefix.ready.unlink`. A release build drops the check, so the env var
/// is not in that binary.
fn injectedReadyUnlink() bool {
    if (comptime !atomic.replaceable) return false;
    const fd = sys.openat(fsx.cwd, "/proc/self/environ", .{ .ACCMODE = .RDONLY }, 0) catch return false;
    defer sys.close(fd);
    var buf: [1 << 16]u8 = undefined;
    var got: usize = 0;
    while (got < buf.len) {
        const n = sys.read(fd, buf[got..]) catch break;
        if (n == 0) break;
        got += n;
    }
    const key = "EB_STAGED_REBUILD_FAIL_AT=";
    var it = std.mem.splitScalar(u8, buf[0..got], 0);
    while (it.next()) |entry| {
        if (!std.mem.startsWith(u8, entry, key)) continue;
        var names = std.mem.splitScalar(u8, entry[key.len..], ',');
        while (names.next()) |name| {
            if (std.mem.eql(u8, name, "prefix.ready.unlink")) return true;
        }
    }
    return false;
}

const default_opts: relocate.Options = .{
    .mode = .cstring_in_place,
    .skip_names = &.{".eb-staged-rebuild-complete"},
    .fail_ready_unlink = if (atomic.replaceable) injectedReadyUnlink else null,
};

fn rewriteBinary(a: Allocator, data: []const u8, old: []const u8, new: []const u8, path: []const u8, why: *[]const u8) Error![]u8 {
    return relocate.rewriteBinary(a, data, old, new, path, why);
}

fn rewriteTree(a: Allocator, root: []const u8, old: []const u8, new: []const u8, why: *[]const u8) Error!void {
    return relocate.relocateTree(a, root, old, new, default_opts, why);
}

/// rewrite_install_prefix: files under `staged` name `live`'s prefix.
pub fn rewriteInstall(a: Allocator, staged: []const u8, live: []const u8, why: *[]const u8) Error!void {
    const pair = try prefixPair(a, staged, live, why);
    try relocate.relocateTree(a, staged, pair.old, pair.new, default_opts, why);
}

/// Same rewrite, starting from `dir`, which the caller opened with
/// `O_DIRECTORY` and `O_NOFOLLOW` on the final component of `staged`.
pub fn rewriteInstallPinned(a: Allocator, dir: sys.fd_t, staged: []const u8, live: []const u8, why: *[]const u8) Error!void {
    const pair = try prefixPair(a, staged, live, why);
    try relocate.relocateTreePinned(a, dir, staged, pair.old, pair.new, default_opts, why);
}

fn readlinkExact(a: Allocator, path: []const u8) ![]u8 {
    var zb: [sys.path_max:0]u8 = undefined;
    var buf: [sys.path_max]u8 = undefined;
    const z = try sys.z(&zb, path);
    const n = try sys.call(linux.readlinkat, .{ linux.AT.FDCWD, z.ptr, &buf, buf.len });
    return a.dupe(u8, buf[0..n]);
}

test "a generation prefix in a compiler or linker flag becomes the stable prefix" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var why: []const u8 = "";
    const old = "/tmp/ex/state/generations/run1";
    const text = "Libs: -L/tmp/ex/state/generations/run1/software/demo/1/lib -ldemo\nCflags: -I/tmp/ex/state/generations/run1/software/demo/1/include\n";
    const replaced = try replacePrefix(a, text, old, "/tmp/ex", &why);
    try std.testing.expectEqualStrings("Libs: -L/tmp/ex/software/demo/1/lib -ldemo\nCflags: -I/tmp/ex/software/demo/1/include\n", replaced.bytes);
    try std.testing.expectEqual(@as(usize, 2), replaced.count);
}

test "a generation prefix becomes the stable prefix, and a tight binary is refused" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var why: []const u8 = "";
    const pair = try prefixPair(a, "/tmp/ex/state/generations/run1/software/demo/1", "/tmp/ex/software/demo/1", &why);
    try std.testing.expectEqualStrings("/tmp/ex/state/generations/run1", pair.old);
    try std.testing.expectEqualStrings("/tmp/ex", pair.new);
    const text = "prefix=/tmp/ex/state/generations/run1/software/demo/1\n";
    const replaced = try replacePrefix(a, text, pair.old, pair.new, &why);
    try std.testing.expectEqualStrings("prefix=/tmp/ex/software/demo/1\n", replaced.bytes);
    // The stable path is not scanned again, so a second pass changes nothing.
    const again = try replacePrefix(a, replaced.bytes, pair.old, pair.new, &why);
    try std.testing.expectEqual(@as(usize, 0), again.count);

    var binary: std.ArrayList(u8) = .empty;
    try binary.appendSlice(a, "\x00");
    try binary.appendSlice(a, "/tmp/ex/state/generations/run1/software/demo/1/lib");
    try binary.appendSlice(a, "\x00next\x00");
    const shrunk = try rewriteBinary(a, binary.items, pair.old, pair.new, "libdemo.so", &why);
    try std.testing.expectEqual(binary.items.len, shrunk.len);
    try std.testing.expect(std.mem.indexOf(u8, try squeezeSlashes(a, shrunk), "/tmp/ex/software/demo/1/lib") != null);
    try std.testing.expect(std.mem.indexOf(u8, shrunk, "generations") == null);
    try std.testing.expect(std.mem.indexOf(u8, shrunk, "next") != null);

    const tight = try replacePrefix(a, "/short/lib", "/short", "/much/longer/stable", &why);
    try std.testing.expectEqualStrings("/much/longer/stable/lib", tight.bytes);
    const tight_bin = "/short/lib\x00";
    try std.testing.expectError(error.Refused, rewriteBinary(a, tight_bin, "/short", "/much/longer/stable", "libdemo.so", &why));
    // Same length, different bytes: the C string is replaced, the NUL stays.
    const same = try rewriteBinary(a, "/aaa/lib\x00next\x00", "/aaa", "/bbb", "libdemo.so", &why);
    try std.testing.expectEqualStrings("/bbb/lib\x00next\x00", same);
}

fn readOnlyChmod(_: sys.fd_t, _: u32) usize {
    return @as(usize, @bitCast(@as(isize, -@as(isize, @backingInt(linux.E.ROFS)))));
}

test "a read-only directory names that directory" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var pb: [64]u8 = undefined;
    const root = try std.fmt.bufPrint(&pb, "/tmp/prefix-ro-{d}", .{linux.getpid()});
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, root)).ptr, 0o755);
    defer {
        var restore: [sys.path_max:0]u8 = undefined;
        if (sys.z(&restore, root)) |z| {
            _ = linux.fchmodat(fsx.cwd, z.ptr, 0o755);
        } else |_| {}
        fsx.deleteTree(a, fsx.cwd, root) catch {};
    }
    const old = "/state/generations/run1";
    const file = try std.fmt.allocPrint(a, "{s}/tool", .{root});
    const body = try std.fmt.allocPrint(a, "prefix {s} suffix", .{old});
    {
        const fd = try sys.openat(fsx.cwd, file, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
        try sys.writeAll(fd, body);
        sys.close(fd);
    }
    try std.testing.expect(linux.errno(linux.fchmodat(fsx.cwd, (try sys.z(&zb, root)).ptr, 0o555)) == .SUCCESS);
    defer atomic.ops.* = .{};
    atomic.ops.fchmod = readOnlyChmod;
    var why: []const u8 = "";
    try std.testing.expectError(error.Refused, rewriteTree(a, root, old, "/stable", &why));
    try std.testing.expect(std.mem.indexOf(u8, why, "[Errno 30] Read-only file system: '") != null);
    try std.testing.expect(std.mem.indexOf(u8, why, root) != null);
    atomic.ops.* = .{};
    const fd = try sys.openat(fsx.cwd, file, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, 0);
    defer sys.close(fd);
    const text = try fsx.readAll(a, fd, 256);
    try std.testing.expectEqualStrings(body, text);
}

test "an interrupted hard-link publish is finished on the next rewrite" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var pb: [64]u8 = undefined;
    const root = try std.fmt.bufPrint(&pb, "/tmp/prefix-resume-{d}", .{linux.getpid()});
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, root)).ptr, 0o755);
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const bindir = try std.fmt.allocPrint(a, "{s}/bin", .{root});
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, bindir)).ptr, 0o755);
    const old = "/state/generations/run1";
    const body = try std.fmt.allocPrint(a, "#!{s}/bin/python\n", .{old});
    const updated = "#!/stable/bin/python\n";
    const file = try std.fmt.allocPrint(a, "{s}/python", .{bindir});
    const alias = try std.fmt.allocPrint(a, "{s}/python3", .{bindir});
    const fd = try sys.openat(fsx.cwd, file, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    try sys.writeAll(fd, body);
    sys.close(fd);
    {
        var zf: [sys.path_max:0]u8 = undefined;
        var zt: [sys.path_max:0]u8 = undefined;
        try std.testing.expect(linux.errno(linux.linkat(linux.AT.FDCWD, (try sys.z(&zf, file)).ptr, linux.AT.FDCWD, (try sys.z(&zt, alias)).ptr, 0)) == .SUCCESS);
    }
    const ino = (try fsx.statAt(fsx.cwd, file, false)).ino;
    const ready = try std.fmt.allocPrint(a, "{s}/.{d}.ebsr-ready", .{ bindir, ino });
    {
        const rfd = try sys.openat(fsx.cwd, ready, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
        try sys.writeAll(rfd, updated);
        sys.close(rfd);
    }
    sys.unlinkat(fsx.cwd, file, 0) catch {};
    {
        var zf: [sys.path_max:0]u8 = undefined;
        var zt: [sys.path_max:0]u8 = undefined;
        try std.testing.expect(linux.errno(linux.linkat(linux.AT.FDCWD, (try sys.z(&zf, ready)).ptr, linux.AT.FDCWD, (try sys.z(&zt, file)).ptr, 0)) == .SUCCESS);
    }
    const leftover = try std.fmt.allocPrint(a, "{s}/.python3.999.ebsr-link", .{bindir});
    {
        var zf: [sys.path_max:0]u8 = undefined;
        var zt: [sys.path_max:0]u8 = undefined;
        try std.testing.expect(linux.errno(linux.linkat(linux.AT.FDCWD, (try sys.z(&zf, ready)).ptr, linux.AT.FDCWD, (try sys.z(&zt, leftover)).ptr, 0)) == .SUCCESS);
    }
    var why: []const u8 = "";
    try rewriteTree(a, root, old, "/stable", &why);
    const got = try fsx.statAt(fsx.cwd, file, false);
    const alias_st = try fsx.statAt(fsx.cwd, alias, false);
    try std.testing.expectEqual(got.ino, alias_st.ino);
    try std.testing.expect(got.nlink == 2);
    const rfd = try sys.openat(fsx.cwd, file, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, 0);
    defer sys.close(rfd);
    const text = try fsx.readAll(a, rfd, 1024);
    try std.testing.expectEqualStrings(updated, text);
    try std.testing.expect(std.mem.eql(u8, main_mod.lstatKind(leftover), "missing"));
    try std.testing.expect(std.mem.eql(u8, main_mod.lstatKind(ready), "missing"));
    try rewriteTree(a, root, old, "/stable", &why);
    const again = try fsx.statAt(fsx.cwd, file, false);
    try std.testing.expectEqual(got.ino, again.ino);
}

test "a rewritten tree keeps mode, holes, hard links and replaces a symlink by rename" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var pb: [64]u8 = undefined;
    const root = try std.fmt.bufPrint(&pb, "/tmp/prefix-zig-{d}", .{linux.getpid()});
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, root)).ptr, 0o755);
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const file = try std.fmt.allocPrint(a, "{s}/demo", .{root});
    const old = "/state/generations/run1";
    const body = try std.fmt.allocPrint(a, "#!{s}/bin/python\n", .{old});
    {
        const fd = try sys.openat(fsx.cwd, file, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
        try sys.writeAll(fd, body);
        try std.testing.expect(linux.errno(atomic.ops.fchmod(fd, 0o444)) == .SUCCESS);
        sys.close(fd);
    }
    const alias = try std.fmt.allocPrint(a, "{s}/python3", .{root});
    {
        var zf: [sys.path_max:0]u8 = undefined;
        var zt: [sys.path_max:0]u8 = undefined;
        const left = try sys.z(&zf, file);
        const right = try sys.z(&zt, alias);
        try std.testing.expect(linux.errno(linux.linkat(linux.AT.FDCWD, left.ptr, linux.AT.FDCWD, right.ptr, 0)) == .SUCCESS);
    }
    const link = try std.fmt.allocPrint(a, "{s}/alias", .{root});
    {
        const target = try std.fmt.allocPrint(a, "{s}/bin/python", .{old});
        var zt: [sys.path_max:0]u8 = undefined;
        var zp: [sys.path_max:0]u8 = undefined;
        try std.testing.expect(linux.errno(linux.symlinkat((try sys.z(&zt, target)).ptr, linux.AT.FDCWD, (try sys.z(&zp, link)).ptr)) == .SUCCESS);
    }
    const sparse = try std.fmt.allocPrint(a, "{s}/sparse", .{root});
    {
        const sfd = try sys.openat(fsx.cwd, sparse, .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true }, 0o644);
        const blob = try std.fmt.allocPrint(a, "{s}/lib\x00next\x00", .{old});
        try sys.writeAll(sfd, blob);
        try std.testing.expect(linux.errno(linux.lseek(sfd, 1024 * 1024, linux.SEEK.SET)) == .SUCCESS);
        try sys.writeAll(sfd, "END");
        sys.close(sfd);
    }
    var why: []const u8 = "";
    try rewriteTree(a, root, old, "/stable", &why);
    const fd = try sys.openat(fsx.cwd, file, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, 0);
    defer sys.close(fd);
    const got = try fsx.readAll(a, fd, 1024);
    try std.testing.expectEqualStrings("#!/stable/bin/python\n", got);
    const st = try fsx.fstat(fd);
    try std.testing.expectEqual(@as(u32, 0o444), st.perm());
    const alias_st = try fsx.statAt(fsx.cwd, alias, false);
    try std.testing.expectEqual(st.ino, alias_st.ino);
    try std.testing.expect(st.nlink == 2);
    const linked = try readlinkExact(a, link);
    try std.testing.expectEqualStrings("/stable/bin/python", linked);
    const sfd = try sys.openat(fsx.cwd, sparse, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, 0);
    defer sys.close(sfd);
    var stx: linux.Statx = undefined;
    try std.testing.expect(linux.errno(linux.statx(sfd, "", linux.AT.EMPTY_PATH, .{ .BLOCKS = true, .SIZE = true }, &stx)) == .SUCCESS);
    try std.testing.expect(stx.blocks < 128);
    var head: [64]u8 = undefined;
    const n = linux.read(sfd, &head, head.len);
    try std.testing.expect(linux.errno(n) == .SUCCESS);
    try std.testing.expect(std.mem.startsWith(u8, try squeezeSlashes(a, head[0..n]), "/stable/lib\x00"));
}

/// `bytes` with each run of `/` cut to one. A shortened path in a binary
/// keeps its length with redundant slashes, which name the same path.
fn squeezeSlashes(a: Allocator, bytes: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (bytes, 0..) |c, i| {
        if (c == '/' and i > 0 and bytes[i - 1] == '/') continue;
        try out.append(a, c);
    }
    return out.items;
}

test "collect crosses a deep tree under a tight descriptor limit" {
    const gpa = std.testing.allocator;
    const seed: u64 = 0x5EEDC0;
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();
    const base = try @import("scratch_test.zig").alloc(gpa, "ebsr-prefixdeep");
    defer gpa.free(base);
    try common.atomic.makedirs(base);

    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(gpa);
    var zb: [sys.path_max:0]u8 = undefined;
    var fd = try pathwalk.openDir(base, false);
    defer sys.close(fd);
    var depth: usize = 0;
    while (depth < 1300) : (depth += 1) {
        const c: u8 = 'a' + @as(u8, @intCast(rand.uintLessThan(u8, 26)));
        try names.append(gpa, c);
        const nm = names.items[names.items.len - 1 ..];
        _ = try sys.call(linux.mkdirat, .{ fd, (try sys.z(&zb, nm)).ptr, @as(linux.mode_t, 0o755) });
        const sub = try fsx.openDir(fd, nm, false);
        sys.close(fd);
        fd = sub;
    }
    const keep = try sys.openat(fd, "keep.bin", .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
    try sys.writeAll(keep, "deep\n");
    sys.close(keep);

    var old: linux.rlimit = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.prlimit(0, .NOFILE, null, &old)));
    const lim: linux.rlimit = .{ .cur = 1024, .max = old.max };
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.prlimit(0, .NOFILE, &lim, null)));
    defer _ = linux.prlimit(0, .NOFILE, &old, null);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var why: []const u8 = "";
    const rep = relocate.scanTree(a, base, "deep", default_opts, &why) catch |err| {
        std.debug.print("collect walk seed: {d}: gave {s} ({s}) errno E{s}\n", .{ seed, @errorName(err), why, @tagName(sys.last_errno) });
        return err;
    };
    if (rep.text_files != 1) return error.TestUnexpectedResult;

    var full: std.ArrayList(u8) = .empty;
    defer full.deinit(gpa);
    try full.appendSlice(gpa, base);
    for (names.items) |ch| {
        try full.append(gpa, '/');
        try full.append(gpa, ch);
    }
    try full.appendSlice(gpa, "/keep.bin");
    var fz: [sys.path_max:0]u8 = undefined;
    _ = try sys.unlinkat(fsx.cwd, try sys.z(&fz, full.items), 0);
    full.shrinkRetainingCapacity(full.items.len - "/keep.bin".len);
    while (full.items.len > base.len) {
        _ = try sys.unlinkat(fsx.cwd, try sys.z(&fz, full.items), linux.AT.REMOVEDIR);
        full.shrinkRetainingCapacity(full.items.len - 2);
    }
    _ = try sys.unlinkat(fsx.cwd, try sys.z(&fz, base), linux.AT.REMOVEDIR);
}

// The tests below emulate a filesystem that replaces an access list when
// the mode changes. The hooks are installed only in a replaceable build.

const seal_forms = 3;
const SealSlot = struct {
    ino: u64 = 0,
    live: bool = false,
    bytes: [seal_forms][160]u8 = undefined,
    len: [seal_forms]usize = .{ 0, 0, 0 },
    has: [seal_forms]bool = .{ false, false, false },
};

var seal_slots: [16]SealSlot = undefined;
var seal_native: usize = 1;
var seal_views: bool = false;
var seal_trace: [320]u8 = undefined;
var seal_trace_len: usize = 0;
var seal_watch: [2]u64 = .{ 0, 0 };
var seal_fail_set: usize = 0;
var seal_sets: usize = 0;
var seal_fail_sync: bool = false;
var seal_real: atomic.Ops = .{};

fn sealErrno(e: linux.E) usize {
    return @as(usize, @bitCast(@as(isize, -@as(isize, @backingInt(e)))));
}

fn sealIno(fd: sys.fd_t) ?u64 {
    const st = fsx.fstat(fd) catch return null;
    return st.ino;
}

fn sealSlot(fd: sys.fd_t) ?*SealSlot {
    const ino = sealIno(fd) orelse return null;
    for (&seal_slots) |*s| if (s.live and s.ino == ino) return s;
    for (&seal_slots) |*s| if (!s.live) {
        s.* = .{ .ino = ino, .live = true };
        return s;
    };
    return null;
}

fn sealFind(fd: sys.fd_t) ?*SealSlot {
    const ino = sealIno(fd) orelse return null;
    for (&seal_slots) |*s| if (s.live and s.ino == ino) return s;
    return null;
}

fn sealStore(s: *SealSlot, i: usize, value: []const u8) bool {
    if (value.len > s.bytes[i].len) return false;
    @memcpy(s.bytes[i][0..value.len], value);
    s.len[i] = value.len;
    s.has[i] = true;
    return true;
}

fn sealViews(s: *SealSlot) void {
    if (!seal_views or seal_native != 0) return;
    var buf: [160]u8 = undefined;
    const native = s.bytes[0][0..s.len[0]];
    const g = std.fmt.bufPrint(&buf, "generic:{s}", .{native}) catch return;
    if (!sealStore(s, 1, g)) return;
    const p = std.fmt.bufPrint(&buf, "posix-projection:{s}", .{native}) catch return;
    if (!sealStore(s, 2, p)) return;
}

fn sealNote(ino: u64, mark: u8) void {
    for (seal_watch, 0..) |w, i| {
        if (w == 0 or w != ino) continue;
        if (seal_trace_len + 2 >= seal_trace.len) return;
        seal_trace[seal_trace_len] = if (i == 0) 'o' else 'i';
        seal_trace[seal_trace_len + 1] = mark;
        seal_trace_len += 2;
    }
}

fn sealIndex(name: [:0]const u8) ?usize {
    for (atomic.acl_attributes, 0..) |n, i| if (std.mem.eql(u8, n, name)) return i;
    return null;
}

fn sealList(fd: sys.fd_t, buf: []u8) usize {
    const s = sealFind(fd) orelse return 0;
    var n: usize = 0;
    for (atomic.acl_attributes, 0..) |name, i| if (s.has[i]) {
        if (n + name.len + 1 > buf.len) return sealErrno(.RANGE);
        @memcpy(buf[n .. n + name.len], name);
        buf[n + name.len] = 0;
        n += name.len + 1;
    };
    return n;
}

fn sealGet(fd: sys.fd_t, name: [:0]const u8, buf: []u8) usize {
    const i = sealIndex(name) orelse return sealErrno(.OPNOTSUPP);
    const s = sealFind(fd) orelse return sealErrno(.NODATA);
    if (!s.has[i]) return sealErrno(.NODATA);
    if (s.len[i] > buf.len) return sealErrno(.RANGE);
    @memcpy(buf[0..s.len[i]], s.bytes[i][0..s.len[i]]);
    return s.len[i];
}

fn sealSet(fd: sys.fd_t, name: [:0]const u8, value: []const u8) usize {
    const i = sealIndex(name) orelse return sealErrno(.OPNOTSUPP);
    const ino = sealIno(fd) orelse return sealErrno(.IO);
    // Count only the list writes made once the directory is read-only
    // again: those are the restore's, whichever order the library puts
    // the mode and the list back in.
    if (seal_fail_set != 0 and seal_watch[0] == ino and i == seal_native) {
        const st = fsx.fstat(fd) catch return sealErrno(.IO);
        if (st.perm() & 0o200 == 0) {
            seal_sets += 1;
            if (seal_sets == seal_fail_set) return sealErrno(.IO);
        }
    }
    const s = sealSlot(fd) orelse return sealErrno(.NOMEM);
    if (!sealStore(s, i, value)) return sealErrno(.RANGE);
    if (i == seal_native) sealViews(s);
    sealNote(ino, 'A');
    return 0;
}

fn sealRemove(fd: sys.fd_t, name: [:0]const u8) usize {
    const i = sealIndex(name) orelse return sealErrno(.OPNOTSUPP);
    const s = sealFind(fd) orelse return sealErrno(.NODATA);
    if (!s.has[i]) return sealErrno(.NODATA);
    s.has[i] = false;
    s.len[i] = 0;
    return 0;
}

fn sealChmod(fd: sys.fd_t, mode: u32) usize {
    const rc = linux.fchmod(fd, @intCast(mode));
    if (linux.errno(rc) != .SUCCESS) return rc;
    const ino = sealIno(fd) orelse return rc;
    if (sealFind(fd)) |s| if (s.has[seal_native]) {
        var buf: [160]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "chmod-regenerated:{o}", .{mode & 0o777}) catch return sealErrno(.NOMEM);
        if (!sealStore(s, seal_native, text)) return sealErrno(.RANGE);
        sealViews(s);
    };
    if (mode & 0o200 != 0) sealNote(ino, 'W') else sealNote(ino, 'M');
    return rc;
}

fn sealSync(fd: sys.fd_t) usize {
    const ino = sealIno(fd) orelse 0;
    if (seal_fail_sync and seal_watch[0] != 0 and ino == seal_watch[0]) return sealErrno(.IO);
    const rc = seal_real.fsync(fd);
    if (sealFind(fd)) |s| if (s.has[seal_native]) {
        const cur = s.bytes[seal_native][0..s.len[seal_native]];
        if (std.mem.startsWith(u8, cur, "chmod-regenerated:")) {
            sealNote(ino, 'B');
            return rc;
        }
    };
    const st = fsx.fstat(fd) catch return rc;
    if (st.perm() & 0o200 == 0) sealNote(ino, 'F') else sealNote(ino, 'X');
    return rc;
}

fn sealInstall() void {
    if (comptime !atomic.replaceable) return;
    seal_real = atomic.ops.*;
    atomic.ops.flistxattr = sealList;
    atomic.ops.fgetxattr = sealGet;
    atomic.ops.fsetxattr = sealSet;
    atomic.ops.fremovexattr = sealRemove;
    atomic.ops.fchmod = sealChmod;
    atomic.ops.fsync = sealSync;
}

fn sealReset(native: usize, views: bool) void {
    for (&seal_slots) |*s| s.* = .{};
    seal_native = native;
    seal_views = views;
    seal_trace_len = 0;
    seal_watch = .{ 0, 0 };
    seal_fail_set = 0;
    seal_sets = 0;
    seal_fail_sync = false;
    sealInstall();
}

fn sealTrace() []const u8 {
    return seal_trace[0..seal_trace_len];
}

fn sealPut(path: []const u8, body: []const u8, mode: u32) !void {
    const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true }, 0o644);
    try sys.writeAll(fd, body);
    try std.testing.expect(linux.errno(atomic.ops.fchmod(fd, mode)) == .SUCCESS);
    sys.close(fd);
}

fn sealAcl(path: []const u8, value: []const u8) !void {
    const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, 0);
    defer sys.close(fd);
    try std.testing.expect(linux.errno(atomic.ops.fsetxattr(fd, atomic.acl_attributes[seal_native], value)) == .SUCCESS);
}

fn sealReadAcl(a: Allocator, path: []const u8) ![]u8 {
    const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, 0);
    defer sys.close(fd);
    var buf: [160]u8 = undefined;
    const n = atomic.ops.fgetxattr(fd, atomic.acl_attributes[seal_native], &buf);
    try std.testing.expect(linux.errno(n) == .SUCCESS);
    return a.dupe(u8, buf[0..n]);
}

fn sealMode(path: []const u8) !u32 {
    return (try fsx.statAt(fsx.cwd, path, false)).perm();
}

fn sealJournal(a: Allocator, path: []const u8) ![]u8 {
    const parent = std.fs.path.dirname(path) orelse "/";
    const base = std.fs.path.basename(path);
    return std.fmt.allocPrint(a, "{s}/.{s}.ebsr-seal", .{ parent, base });
}

fn sealMkdir(path: []const u8) !void {
    var zb: [sys.path_max:0]u8 = undefined;
    try std.testing.expect(linux.errno(linux.mkdirat(fsx.cwd, (try sys.z(&zb, path)).ptr, 0o755)) == .SUCCESS);
}

fn sealChmodPath(path: []const u8, mode: u32) !void {
    var zb: [sys.path_max:0]u8 = undefined;
    try std.testing.expect(linux.errno(linux.fchmodat(fsx.cwd, (try sys.z(&zb, path)).ptr, mode)) == .SUCCESS);
}

fn sealWipe(a: Allocator, root: []const u8) void {
    sealChmodPath(root, 0o755) catch {};
    fsx.deleteTree(a, fsx.cwd, root) catch {};
    const journal = sealJournal(a, root) catch return;
    defer a.free(journal);
    sys.unlinkat(fsx.cwd, journal, 0) catch {};
}

test "a sealed directory is flushed after its access list is restored" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var pb: [64]u8 = undefined;
    const root = try std.fmt.bufPrint(&pb, "/tmp/prefix-seal-{d}", .{linux.getpid()});
    defer sealWipe(a, root);
    try sealMkdir(root);
    defer {
        if (comptime atomic.replaceable) atomic.ops.* = seal_real;
    }
    sealReset(1, false);
    const old = "/state/generations/run1";
    const file = try std.fmt.allocPrint(a, "{s}/tool", .{root});
    try sealPut(file, try std.fmt.allocPrint(a, "prefix {s} end", .{old}), 0o644);
    try sealAcl(root, "site-nfs4-acl");
    try sealChmodPath(root, 0o555);
    // The mode change above used linux.fchmodat, so the list is still the
    // one just written. Watch the directory from here.
    seal_trace_len = 0;
    seal_watch[0] = (try fsx.statAt(fsx.cwd, root, false)).ino;
    var why: []const u8 = "";
    rewriteTree(a, root, old, "/stable", &why) catch |err| {
        std.debug.print("seal rewrite {s}: {s} trace {s}\n", .{ @errorName(err), why, sealTrace() });
        return err;
    };
    const trace = sealTrace();
    if (std.mem.indexOf(u8, trace, "oMoAoF") == null or std.mem.indexOf(u8, trace, "oB") != null) {
        std.debug.print("trace {s}\n", .{trace});
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqual(@as(u32, 0o555), try sealMode(root));
    const got = try sealReadAcl(a, root);
    try std.testing.expectEqualStrings("site-nfs4-acl", got);
    const fd = try sys.openat(fsx.cwd, file, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, 0);
    defer sys.close(fd);
    const text = try fsx.readAll(a, fd, 256);
    try std.testing.expectEqualStrings("prefix /stable end", text);
    const journal = try sealJournal(a, root);
    try std.testing.expect(std.mem.eql(u8, main_mod.lstatKind(journal), "missing"));
}

test "a failed flush of a sealed directory refuses the rewrite" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var pb: [64]u8 = undefined;
    const root = try std.fmt.bufPrint(&pb, "/tmp/prefix-sealfail-{d}", .{linux.getpid()});
    defer sealWipe(a, root);
    try sealMkdir(root);
    defer {
        if (comptime atomic.replaceable) atomic.ops.* = seal_real;
    }
    sealReset(1, false);
    const old = "/state/generations/run1";
    const file = try std.fmt.allocPrint(a, "{s}/tool", .{root});
    try sealPut(file, try std.fmt.allocPrint(a, "prefix {s} end", .{old}), 0o644);
    try sealAcl(root, "site-nfs4-acl");
    try sealChmodPath(root, 0o555);
    seal_trace_len = 0;
    seal_watch[0] = (try fsx.statAt(fsx.cwd, root, false)).ino;
    seal_fail_sync = true;
    var why: []const u8 = "";
    try std.testing.expectError(error.Refused, rewriteTree(a, root, old, "/stable", &why));
    try std.testing.expect(std.mem.indexOf(u8, why, "Input/output error") != null);
    try std.testing.expect(std.mem.indexOf(u8, why, root) != null);
    try std.testing.expect(std.mem.indexOf(u8, sealTrace(), "oB") == null);
    const journal = try sealJournal(a, root);
    try std.testing.expect(std.mem.eql(u8, main_mod.lstatKind(journal), "file"));
    seal_fail_sync = false;
    seal_trace_len = 0;
    try rewriteTree(a, root, old, "/stable", &why);
    try std.testing.expectEqualStrings("site-nfs4-acl", try sealReadAcl(a, root));
    try std.testing.expectEqual(@as(u32, 0o555), try sealMode(root));
    try std.testing.expect(std.mem.eql(u8, main_mod.lstatKind(journal), "missing"));
}

test "a killed list restore retries from the original journal" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var pb: [72]u8 = undefined;
    const root = try std.fmt.bufPrint(&pb, "/tmp/prefix-sealretry-{d}", .{linux.getpid()});
    defer sealWipe(a, root);
    try sealMkdir(root);
    defer {
        if (comptime atomic.replaceable) atomic.ops.* = seal_real;
    }
    sealReset(1, false);
    const old = "/state/generations/run1";
    const file = try std.fmt.allocPrint(a, "{s}/tool", .{root});
    try sealPut(file, try std.fmt.allocPrint(a, "prefix {s} end", .{old}), 0o644);
    try sealAcl(root, "site-nfs4-acl");
    try sealChmodPath(root, 0o555);
    seal_watch[0] = (try fsx.statAt(fsx.cwd, root, false)).ino;
    seal_sets = 0;
    seal_fail_set = 1;
    var why: []const u8 = "";
    try std.testing.expectError(error.Refused, rewriteTree(a, root, old, "/stable", &why));
    try std.testing.expect(std.mem.indexOf(u8, why, "Input/output error") != null);
    const during = try sealReadAcl(a, root);
    try std.testing.expect(std.mem.startsWith(u8, during, "chmod-regenerated:"));
    const journal = try sealJournal(a, root);
    const jfd = try sys.openat(fsx.cwd, journal, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, 0);
    const jtext = try fsx.readAll(a, jfd, 4096);
    sys.close(jfd);
    try std.testing.expect(std.mem.indexOf(u8, jtext, "736974652d6e6673342d61636c") != null);
    seal_fail_set = 0;
    try rewriteTree(a, root, old, "/stable", &why);
    try std.testing.expectEqualStrings("site-nfs4-acl", try sealReadAcl(a, root));
    try std.testing.expectEqual(@as(u32, 0o555), try sealMode(root));
    try std.testing.expect(std.mem.eql(u8, main_mod.lstatKind(journal), "missing"));
}

test "a sealed parent is flushed only after its access list is restored" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var pb: [64]u8 = undefined;
    const root = try std.fmt.bufPrint(&pb, "/tmp/prefix-nest-{d}", .{linux.getpid()});
    defer sealWipe(a, root);
    try sealMkdir(root);
    const inner = try std.fmt.allocPrint(a, "{s}/inner", .{root});
    try sealMkdir(inner);
    defer sealWipe(a, inner);
    defer {
        if (comptime atomic.replaceable) atomic.ops.* = seal_real;
    }
    sealReset(1, false);
    const old = "/state/generations/run1";
    const file = try std.fmt.allocPrint(a, "{s}/tool", .{inner});
    try sealPut(file, try std.fmt.allocPrint(a, "prefix {s} end", .{old}), 0o644);
    try sealAcl(root, "site-nfs4-acl");
    try sealAcl(inner, "site-nfs4-acl");
    try sealChmodPath(inner, 0o555);
    try sealChmodPath(root, 0o555);
    seal_trace_len = 0;
    seal_watch[0] = (try fsx.statAt(fsx.cwd, root, false)).ino;
    seal_watch[1] = (try fsx.statAt(fsx.cwd, inner, false)).ino;
    var why: []const u8 = "";
    rewriteTree(a, root, old, "/stable", &why) catch |err| {
        std.debug.print("nest {s}: {s} trace {s}\n", .{ @errorName(err), why, sealTrace() });
        return err;
    };
    const trace = sealTrace();
    const parent_flush = std.mem.indexOf(u8, trace, "oF") orelse {
        std.debug.print("trace {s}\n", .{trace});
        return error.TestUnexpectedResult;
    };
    const child_write = std.mem.indexOf(u8, trace, "iW") orelse {
        std.debug.print("trace {s}\n", .{trace});
        return error.TestUnexpectedResult;
    };
    try std.testing.expect(parent_flush < child_write);
    try std.testing.expect(std.mem.indexOf(u8, trace, "oB") == null);
    try std.testing.expect(std.mem.indexOf(u8, trace, "iB") == null);
    try std.testing.expect(std.mem.indexOf(u8, trace, "oMoAoF") != null);
    try std.testing.expect(std.mem.indexOf(u8, trace, "iMiAiF") != null);
    try std.testing.expectEqualStrings("site-nfs4-acl", try sealReadAcl(a, root));
    try std.testing.expectEqualStrings("site-nfs4-acl", try sealReadAcl(a, inner));
    try std.testing.expectEqual(@as(u32, 0o555), try sealMode(root));
    try std.testing.expectEqual(@as(u32, 0o555), try sealMode(inner));
}

test "a sealed directory journal with a missing value token is refused" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var pb: [72]u8 = undefined;
    const root = try std.fmt.bufPrint(&pb, "/tmp/prefix-badseal-{d}", .{linux.getpid()});
    defer sealWipe(a, root);
    try sealMkdir(root);
    defer {
        if (comptime atomic.replaceable) atomic.ops.* = seal_real;
    }
    sealReset(1, false);
    const journal = try sealJournal(a, root);
    const st = try fsx.statAt(fsx.cwd, root, false);
    const fd = try sys.openat(fsx.cwd, journal, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    var body: [160]u8 = undefined;
    const text = try std.fmt.bufPrint(&body, "ebsr-seal 2\nmode 365\ndev {d}\nino {d}\n0 -\n1\n2 -\n", .{ st.dev, st.ino });
    try sys.writeAll(fd, text);
    sys.close(fd);
    var why: []const u8 = "";
    try std.testing.expectError(error.Refused, rewriteTree(a, root, "/state/generations/run1", "/stable", &why));
    try std.testing.expectEqualStrings("a sealed directory journal is unreadable", why);
}

test "a sealed directory journal with an empty value is an empty list" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var pb: [72]u8 = undefined;
    const root = try std.fmt.bufPrint(&pb, "/tmp/prefix-emptyseal-{d}", .{linux.getpid()});
    defer sealWipe(a, root);
    try sealMkdir(root);
    defer {
        if (comptime atomic.replaceable) atomic.ops.* = seal_real;
    }
    sealReset(1, false);
    try sealAcl(root, "site-nfs4-acl");
    const journal = try sealJournal(a, root);
    const st = try fsx.statAt(fsx.cwd, root, false);
    const fd = try sys.openat(fsx.cwd, journal, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    var body: [160]u8 = undefined;
    const text = try std.fmt.bufPrint(&body, "ebsr-seal 2\nmode 365\ndev {d}\nino {d}\n0 -\n1 \n2 -\n", .{ st.dev, st.ino });
    try sys.writeAll(fd, text);
    sys.close(fd);
    var why: []const u8 = "";
    try rewriteTree(a, root, "/state/generations/run1", "/stable", &why);
    try std.testing.expectEqual(@as(u32, 0o555), try sealMode(root));
    try std.testing.expectEqual(@as(usize, 0), (try sealReadAcl(a, root)).len);
    try std.testing.expect(std.mem.eql(u8, main_mod.lstatKind(journal), "missing"));
}

test "a seal named ....ebsr-seal is refused" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var pb: [72]u8 = undefined;
    const root = try std.fmt.bufPrint(&pb, "/tmp/prefix-dotseal-{d}", .{linux.getpid()});
    defer sealWipe(a, root);
    try sealMkdir(root);
    const bad = try std.fmt.allocPrint(a, "{s}/....ebsr-seal", .{root});
    const fd = try sys.openat(fsx.cwd, bad, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    try sys.writeAll(fd, "x");
    sys.close(fd);
    var why: []const u8 = "";
    try std.testing.expectError(error.Refused, rewriteTree(a, root, "/state/generations/run1", "/stable", &why));
    try std.testing.expectEqualStrings("a seal name escapes its directory", why);
}

test "a symbolic link in place of the directory is refused" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var pb: [72]u8 = undefined;
    const real = try std.fmt.bufPrint(&pb, "/tmp/prefix-reallink-{d}", .{linux.getpid()});
    defer fsx.deleteTree(a, fsx.cwd, real) catch {};
    try sealMkdir(real);
    const marker = try std.fmt.allocPrint(a, "{s}/tool", .{real});
    {
        const fd = try sys.openat(fsx.cwd, marker, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
        try sys.writeAll(fd, "prefix /state/generations/run1 end");
        sys.close(fd);
    }
    var lb: [72]u8 = undefined;
    const link = try std.fmt.bufPrint(&lb, "/tmp/prefix-linkdir-{d}", .{linux.getpid()});
    var zb: [sys.path_max:0]u8 = undefined;
    var zt: [sys.path_max:0]u8 = undefined;
    try std.testing.expect(linux.errno(linux.symlinkat((try sys.z(&zt, real)).ptr, fsx.cwd, (try sys.z(&zb, link)).ptr)) == .SUCCESS);
    defer sys.unlinkat(fsx.cwd, link, 0) catch {};
    var why: []const u8 = "";
    try std.testing.expectError(error.Refused, rewriteTree(a, link, "/state/generations/run1", "/stable", &why));
    try std.testing.expect(std.mem.indexOf(u8, why, link) != null);
    const fd = try sys.openat(fsx.cwd, marker, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, 0);
    defer sys.close(fd);
    const text = try fsx.readAll(a, fd, 64);
    try std.testing.expectEqualStrings("prefix /state/generations/run1 end", text);
}

test "a sealed restamp keeps the original access lists" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var pb: [72]u8 = undefined;
    const root = try std.fmt.bufPrint(&pb, "/tmp/prefix-restamp-{d}", .{linux.getpid()});
    defer sealWipe(a, root);
    try sealMkdir(root);
    defer {
        if (comptime atomic.replaceable) atomic.ops.* = seal_real;
    }
    sealReset(0, true);
    const file = try std.fmt.allocPrint(a, "{s}/.eb-staged-rebuild-complete", .{root});
    try sealPut(file, "old\n", 0o644);
    try sealAcl(file, "keep-native");
    try sealAcl(root, "keep-dir");
    try sealChmodPath(root, 0o555);
    var why: []const u8 = "";
    var held = (dirseal.holdDirectory(a, root, &why) catch |err| {
        std.debug.print("hold {s}: {s}\n", .{ @errorName(err), why });
        return err;
    }) orelse return error.TestUnexpectedResult;
    dirseal.writeHeld(a, held.fd, file, "new\n", "stamp:demo", .{}, &why) catch |err| {
        held.abandon();
        std.debug.print("write {s}: {s}\n", .{ @errorName(err), why });
        return err;
    };
    held.finish(root, &why) catch |err| {
        std.debug.print("finish {s}: {s}\n", .{ @errorName(err), why });
        return err;
    };
    try std.testing.expectEqual(@as(u32, 0o555), try sealMode(root));
    try std.testing.expectEqualStrings("keep-dir", try sealReadAcl(a, root));
    try std.testing.expectEqualStrings("keep-native", try sealReadAcl(a, file));
    const fd = try sys.openat(fsx.cwd, file, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, 0);
    defer sys.close(fd);
    const text = try fsx.readAll(a, fd, 16);
    try std.testing.expectEqualStrings("new\n", text);
}

fn sealLink(target: []const u8, path: []const u8) !void {
    var zt: [sys.path_max:0]u8 = undefined;
    var zp: [sys.path_max:0]u8 = undefined;
    _ = try sys.call(linux.symlinkat, .{ (try sys.z(&zt, target)).ptr, linux.AT.FDCWD, (try sys.z(&zp, path)).ptr });
}

test "holding a sealed directory does not follow a symlink" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var pb: [64]u8 = undefined;
    const root = try std.fmt.bufPrint(&pb, "/tmp/prefix-hold-link-{d}", .{linux.getpid()});
    const victim = try std.fmt.allocPrint(a, "{s}/victim", .{root});
    const link = try std.fmt.allocPrint(a, "{s}/link", .{root});
    defer {
        sealChmodPath(victim, 0o755) catch {};
        sealWipe(a, root);
    }
    try sealMkdir(root);
    try sealMkdir(victim);
    try sealChmodPath(victim, 0o555);
    try sealLink("victim", link);
    var why: []const u8 = "";
    if (dirseal.holdDirectory(a, link, &why)) |held| {
        if (held) |got| {
            var h = got;
            h.abandon();
        }
        std.debug.print("hold followed {s}\n", .{why});
        return error.TestUnexpectedResult;
    } else |err| {
        try std.testing.expectEqual(error.Refused, err);
    }
    try std.testing.expectEqual(@as(u32, 0o555), try sealMode(victim));
}

test "opening a sealed directory for rewrite does not follow a symlink" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var pb: [64]u8 = undefined;
    const root = try std.fmt.bufPrint(&pb, "/tmp/prefix-open-link-{d}", .{linux.getpid()});
    const victim = try std.fmt.allocPrint(a, "{s}/victim", .{root});
    const link = try std.fmt.allocPrint(a, "{s}/link", .{root});
    defer {
        sealChmodPath(victim, 0o755) catch {};
        sealWipe(a, root);
    }
    try sealMkdir(root);
    try sealMkdir(victim);
    try sealChmodPath(victim, 0o555);
    try sealLink("victim", link);
    var why: []const u8 = "";
    try std.testing.expectError(error.Refused, rewriteTree(a, link, "/state/generations/run1", "/stable", &why));
    try std.testing.expectEqual(@as(u32, 0o555), try sealMode(victim));
}
