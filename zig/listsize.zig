//! The size of each install that `list --size` reports.
//! A size is the sum of the bytes of the regular files under one listed
//! directory. Symbolic links are not followed, one inode counts once in
//! that directory, and a child on another mount is left out.
const std = @import("std");
const common = @import("zig_common");
const oom = @import("oom.zig").oom;
const main_mod = @import("main.zig");
const generations = @import("generations.zig");

const sys = common.sys;
const fsx = common.fsx;
const json = common.json;
const cli = common.cli;
const Allocator = std.mem.Allocator;
const Py = json.Py;

/// The deepest directory below a listed directory that the walk enters.
pub const walk_max = 64;

/// The largest byte count a JSON document carries.
pub const bytes_limit: u64 = std.math.maxInt(i64);

/// What a directory entry is, as lstat reports it.
pub const Kind = enum { reg, dir, link, other };

/// One entry below a listed directory.
pub const Entry = struct {
    kind: Kind,
    dev: u64,
    ino: u64,
    size: u64,
    same_mount: bool,
    mount_root: bool,
};

/// True when `child` sits on the mount of the listed directory `root`.
/// Another device, another mount id, or a child that is a mount root is not.
pub fn onRootMount(root: fsx.Stat, child: fsx.Stat) bool {
    return child.sameMount(root) and !child.mount_root;
}

/// The kind of `st`.
pub fn kindOf(st: fsx.Stat) Kind {
    if (st.isReg()) return .reg;
    if (st.isDir()) return .dir;
    if (st.isLink()) return .link;
    return .other;
}

/// True when the entry is a regular file on the listed directory's mount
/// and is not a mount root.
pub fn counts(e: Entry) bool {
    return e.kind == .reg and e.same_mount and !e.mount_root;
}

/// True when the entry is a directory on the listed directory's mount
/// and is not a mount root.
pub fn enters(e: Entry) bool {
    return e.kind == .dir and e.same_mount and !e.mount_root;
}

/// `x + y`, or null when the sum passes `bytes_limit`.
pub fn addBytes(x: u64, y: u64) ?u64 {
    const n = std.math.add(u64, x, y) catch return null;
    if (n > bytes_limit) return null;
    return n;
}

/// The sum of `parts`.
/// A sum that passes `bytes_limit` refuses with status 2.
pub fn listedTotal(parts: []const u64) u64 {
    var n: u64 = 0;
    for (parts) |part| n = addBytes(n, part) orelse main_mod.refuse("list --size: the byte total does not fit", .{});
    return n;
}

const FileId = struct { dev: u64, ino: u64 };

/// The bytes counted so far in one listed directory, and the inodes seen.
pub const Ledger = struct {
    a: Allocator,
    seen: std.AutoHashMapUnmanaged(FileId, void) = .empty,
    bytes: u64 = 0,

    /// Adds `e` when it counts and its inode was not seen before.
    /// Returns false when the sum passes `bytes_limit`.
    pub fn take(l: *Ledger, e: Entry) bool {
        if (!counts(e)) return true;
        const slot = l.seen.getOrPut(l.a, .{ .dev = e.dev, .ino = e.ino }) catch oom();
        if (slot.found_existing) return true;
        l.bytes = addBytes(l.bytes, e.size) orelse return false;
        return true;
    }

    /// Records the directory `e` and returns true when it was not seen before.
    pub fn firstDir(l: *Ledger, e: Entry) bool {
        const slot = l.seen.getOrPut(l.a, .{ .dev = e.dev, .ino = e.ino }) catch oom();
        return !slot.found_existing;
    }
};

/// The ledger of `entries` taken in order, or null when the sum passes `bytes_limit`.
pub fn ledgerOf(a: Allocator, entries: []const Entry) ?Ledger {
    var l: Ledger = .{ .a = a };
    for (entries) |e| {
        if (!l.take(e)) return null;
    }
    return l;
}

fn warn(comptime f: []const u8, args: anytype) void {
    cli.err("eb-staged-rebuild: list --size: " ++ f ++ "\n", args);
}

fn openDirAt(dir: sys.fd_t, name: []const u8) sys.Error!sys.fd_t {
    return sys.openat(dir, name, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .NOATIME = true }, 0) catch |err| switch (err) {
        error.AccessDenied => sys.openat(dir, name, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true }, 0),
        else => err,
    };
}

fn entryOf(root: fsx.Stat, st: fsx.Stat) Entry {
    return .{
        .kind = kindOf(st),
        .dev = st.dev,
        .ino = st.ino,
        .size = st.size,
        .same_mount = st.sameMount(root),
        .mount_root = st.mount_root,
    };
}

const Frame = struct { fd: sys.fd_t, path: []const u8, depth: usize };

fn childPath(a: Allocator, dir: []const u8, name: []const u8) []const u8 {
    return std.fs.path.join(a, &.{ dir, name }) catch oom();
}

/// The bytes of the regular files under the directory `path`.
/// `path` itself is not followed when it is a symbolic link.
/// A directory that cannot be read is named on stderr and left out.
/// A directory more than `walk_max` levels below `path` is named on stderr and left out.
/// The walk opens directories with `O_NOATIME` where the owner allows it.
/// The walk keeps its paths and inodes in an arena on `gpa` and frees it
/// before it returns, so one listing holds one tree's ledger at a time.
pub fn treeBytes(gpa: Allocator, path: []const u8) u64 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root_st = fsx.statAt(fsx.cwd, path, false) catch {
        warn("cannot stat {s}", .{path});
        return 0;
    };
    if (!root_st.isDir()) return 0;
    const root_fd = openDirAt(fsx.cwd, path) catch {
        warn("cannot open {s}", .{path});
        return 0;
    };
    var ledger: Ledger = .{ .a = a };
    _ = ledger.firstDir(entryOf(root_st, root_st));
    var stack: std.ArrayList(Frame) = .empty;
    defer {
        for (stack.items) |f| sys.close(f.fd);
    }
    stack.append(a, .{ .fd = root_fd, .path = path, .depth = 0 }) catch oom();
    var dent_buf: [64 * 1024]u8 align(8) = undefined;
    while (stack.items.len > 0) {
        const frame = stack.pop().?;
        defer sys.close(frame.fd);
        var it = fsx.DirIter.initBorrowed(frame.fd, &dent_buf);
        while (true) {
            const d = it.next() catch {
                warn("cannot read {s}", .{frame.path});
                break;
            } orelse break;
            if (d.name.len == 0 or std.mem.eql(u8, d.name, ".") or std.mem.eql(u8, d.name, "..")) continue;
            const st = fsx.statAt(frame.fd, d.name, false) catch {
                warn("cannot stat {s}", .{childPath(a, frame.path, d.name)});
                continue;
            };
            const e = entryOf(root_st, st);
            if (enters(e)) {
                const child = childPath(a, frame.path, d.name);
                if (frame.depth + 1 > walk_max) {
                    warn("{s} is too deep to measure", .{child});
                    continue;
                }
                if (!ledger.firstDir(e)) continue;
                const fd = openDirAt(frame.fd, d.name) catch {
                    warn("cannot open {s}", .{child});
                    continue;
                };
                const opened = fsx.fstat(fd) catch {
                    sys.close(fd);
                    warn("cannot stat {s}", .{child});
                    continue;
                };
                if (opened.dev != st.dev or opened.ino != st.ino or !onRootMount(root_st, opened)) {
                    sys.close(fd);
                    continue;
                }
                stack.append(a, .{ .fd = fd, .path = child, .depth = frame.depth + 1 }) catch oom();
            } else if (!ledger.take(e)) {
                main_mod.refuse("list --size: the byte total does not fit", .{});
            }
        }
    }
    return ledger.bytes;
}

fn appendSized(a: Allocator, out: *std.ArrayList(u8), line: []const u8, bytes: u64) void {
    out.appendSlice(a, line) catch oom();
    out.print(a, "  {d} bytes\n", .{bytes}) catch oom();
}

fn appendTotal(a: Allocator, out: *std.ArrayList(u8), total: u64) void {
    out.print(a, "{d} bytes in total.\n", .{total}) catch oom();
}

/// The bytes of each row of each group, in the order of `found`.
/// `a` stores the returned sizes.
/// Each directory is measured on the page allocator, and that walk is freed
/// before the next directory is measured.
pub fn groupSizes(a: Allocator, found: []const generations.Group) []const []const u64 {
    const out = a.alloc([]const u64, found.len) catch oom();
    for (found, 0..) |g, i| {
        const row = a.alloc(u64, g.rows.len) catch oom();
        for (g.rows, 0..) |r, j| row[j] = treeBytes(std.heap.page_allocator, r.path);
        out[i] = row;
    }
    return out;
}

/// The sum of every size in `sizes`.
pub fn groupsTotal(sizes: []const []const u64) u64 {
    var n: u64 = 0;
    for (sizes) |s| n = listedTotal(&.{ n, listedTotal(s) });
    return n;
}

/// The lines `list --size` prints.
/// Each generation line of `generations.print` ends with two spaces, the
/// decimal bytes and ` bytes`.
/// The last line is `N bytes in total.`, the sum of those sizes.
/// An empty listing prints `no generations`.
pub fn printSized(a: Allocator, found: []const generations.Group, sizes: []const []const u64) []const u8 {
    if (found.len == 0) return generations.print(a, found);
    var out: std.ArrayList(u8) = .empty;
    for (found, sizes) |g, s| {
        out.print(a, "{s}  {s}\n", .{ g.install, g.live }) catch oom();
        for (g.rows, s) |r, n| appendSized(a, &out, generations.rowLine(a, r), n);
    }
    appendTotal(a, &out, groupsTotal(sizes));
    return out.items;
}

/// The bytes of each unpublished row, in the order of `rows`.
/// `a` stores the returned sizes.
/// Each directory is measured on the page allocator, and that walk is freed
/// before the next directory is measured.
pub fn unpublishedSizes(a: Allocator, rows: []const generations.Unpublished) []const u64 {
    const out = a.alloc(u64, rows.len) catch oom();
    for (rows, 0..) |r, i| out[i] = treeBytes(std.heap.page_allocator, r.path);
    return out;
}

/// The lines `list --unpublished --size` prints.
/// Each line of `generations.printUnpublished` ends with two spaces, the
/// decimal bytes and ` bytes`, and the last line is `N bytes in total.`.
/// An empty listing prints `no unpublished generations`.
pub fn printUnpublishedSized(a: Allocator, rows: []const generations.Unpublished, sizes: []const u64) []const u8 {
    if (rows.len == 0) return generations.printUnpublished(a, rows);
    var out: std.ArrayList(u8) = .empty;
    for (rows, sizes) |r, n| appendSized(a, &out, generations.unpublishedLine(a, r), n);
    appendTotal(a, &out, listedTotal(sizes));
    return out.items;
}

fn int(n: u64) Py {
    return .{ .int = @intCast(n) };
}

fn put(a: Allocator, obj: *std.ArrayList(Py.Entry), key: []const u8, value: Py) void {
    obj.append(a, .{ .key = key, .value = value }) catch oom();
}

/// The JSON document `list --unpublished --size --json` prints.
/// It is `generations.unpublishedDocument` with `bytes` on each generation
/// and `total`, the sum of those sizes.
pub fn unpublishedSizedDocument(a: Allocator, rows: []const generations.Unpublished, sizes: []const u64) Py {
    const plain = generations.unpublishedDocument(a, rows);
    var gens: std.ArrayList(Py) = .empty;
    for (plain.dict[0].value.list, sizes) |g, n| {
        var obj: std.ArrayList(Py.Entry) = .empty;
        obj.appendSlice(a, g.dict) catch oom();
        put(a, &obj, "bytes", int(n));
        gens.append(a, .{ .dict = obj.items }) catch oom();
    }
    var top: std.ArrayList(Py.Entry) = .empty;
    put(a, &top, "generations", .{ .list = gens.items });
    put(a, &top, "total", int(listedTotal(sizes)));
    return .{ .dict = top.items };
}

/// The JSON document `list --size --json` prints.
/// It has `kind` `list-size`, `installs` and `total`.
/// Each install has `install`, `live` and `generations`, and each
/// generation has `bytes`, `path`, `published_at`, `run_id`, `state` and `verify`.
pub fn sizedDocument(a: Allocator, found: []const generations.Group, sizes: []const []const u64) Py {
    var installs: std.ArrayList(Py) = .empty;
    for (found, sizes) |g, s| {
        var gens: std.ArrayList(Py) = .empty;
        for (g.rows, s) |r, n| {
            var obj: std.ArrayList(Py.Entry) = .empty;
            put(a, &obj, "bytes", int(n));
            put(a, &obj, "path", Py.s(r.path));
            put(a, &obj, "published_at", if (r.published_at != null) Py.s(generations.isoText(a, r.published_at)) else .null);
            put(a, &obj, "run_id", Py.opt(r.run));
            put(a, &obj, "state", Py.s(r.state));
            put(a, &obj, "verify", Py.s(generations.verifyText(a, r.verify)));
            gens.append(a, .{ .dict = obj.items }) catch oom();
        }
        var inst: std.ArrayList(Py.Entry) = .empty;
        put(a, &inst, "generations", .{ .list = gens.items });
        put(a, &inst, "install", Py.s(g.install));
        put(a, &inst, "live", Py.s(g.live));
        installs.append(a, .{ .dict = inst.items }) catch oom();
    }
    var top: std.ArrayList(Py.Entry) = .empty;
    put(a, &top, "installs", .{ .list = installs.items });
    put(a, &top, "kind", Py.s("list-size"));
    put(a, &top, "total", int(groupsTotal(sizes)));
    return .{ .dict = top.items };
}

fn mkdirOne(path: []const u8) !void {
    var zb: [sys.path_max:0]u8 = undefined;
    const rc = std.os.linux.mkdirat(fsx.cwd, (try sys.z(&zb, path)).ptr, 0o755);
    if (std.os.linux.errno(rc) == .SUCCESS or std.os.linux.errno(rc) == .EXIST) return;
    return error.MakeDir;
}

fn writeFile(path: []const u8, body: []const u8) !void {
    const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    defer sys.close(fd);
    try sys.writeAll(fd, body);
}

fn linkFile(old: []const u8, new: []const u8) !void {
    var ob: [sys.path_max:0]u8 = undefined;
    var nb: [sys.path_max:0]u8 = undefined;
    const rc = std.os.linux.linkat(fsx.cwd, (try sys.z(&ob, old)).ptr, fsx.cwd, (try sys.z(&nb, new)).ptr, 0);
    if (std.os.linux.errno(rc) != .SUCCESS) return error.Link;
}

fn symlinkFile(target: []const u8, new: []const u8) !void {
    var tb: [sys.path_max:0]u8 = undefined;
    var nb: [sys.path_max:0]u8 = undefined;
    const rc = std.os.linux.symlinkat((try sys.z(&tb, target)).ptr, fsx.cwd, (try sys.z(&nb, new)).ptr);
    if (std.os.linux.errno(rc) != .SUCCESS) return error.Symlink;
}

test "treeBytes counts regular files once and skips links" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try @import("scratch_test.zig").alloc(a, "esr-list-size");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    try mkdirOne(root);
    const tree = try std.fs.path.join(a, &.{ root, "tree" });
    const outside = try std.fs.path.join(a, &.{ root, "outside" });
    try mkdirOne(tree);
    try mkdirOne(outside);
    const bin = try std.fs.path.join(a, &.{ tree, "bin" });
    try mkdirOne(bin);
    const tool = try std.fs.path.join(a, &.{ bin, "tool" });
    try writeFile(tool, "0123456789");
    try writeFile(try std.fs.path.join(a, &.{ tree, "README" }), "abc");
    const sub = try std.fs.path.join(a, &.{ tree, "sub" });
    try mkdirOne(sub);
    // The second name is in another directory, so the walk and the ledger share one inode.
    try linkFile(tool, try std.fs.path.join(a, &.{ sub, "tool-again" }));
    try writeFile(try std.fs.path.join(a, &.{ sub, "note" }), "wxyz");
    const big = try std.fs.path.join(a, &.{ outside, "big" });
    const hundred: [100]u8 = @splat('x');
    try writeFile(big, &hundred);
    try symlinkFile(big, try std.fs.path.join(a, &.{ tree, "to-big" }));
    try symlinkFile(outside, try std.fs.path.join(a, &.{ tree, "to-outside" }));
    try symlinkFile("tool", try std.fs.path.join(a, &.{ bin, "tool-name" }));
    try std.testing.expectEqual(@as(u64, 17), treeBytes(a, tree));
    try std.testing.expectEqual(@as(u64, 17), treeBytes(std.testing.allocator, tree));
    try std.testing.expectEqual(@as(u64, 100), treeBytes(a, outside));
    const groups = [_]generations.Group{.{
        .install = "tree",
        .live = tree,
        .rows = &.{
            .{ .path = tree, .run = "r", .state = "live", .published_at = null, .verify = null },
            .{ .path = outside, .run = "o", .state = "replaced", .published_at = null, .verify = null },
        },
    }};
    const sized_rows = groupSizes(a, &groups);
    try std.testing.expectEqual(@as(usize, 1), sized_rows.len);
    try std.testing.expectEqual(@as(u64, 17), sized_rows[0][0]);
    try std.testing.expectEqual(@as(u64, 100), sized_rows[0][1]);
    const unpublished_rows = [_]generations.Unpublished{
        .{ .run = "t", .state = "built", .path = tree },
        .{ .run = "o", .state = "built", .path = outside },
    };
    const unpublished = unpublishedSizes(a, &unpublished_rows);
    try std.testing.expectEqual(@as(u64, 17), unpublished[0]);
    try std.testing.expectEqual(@as(u64, 100), unpublished[1]);
    const via = try std.fs.path.join(a, &.{ root, "via" });
    try symlinkFile(tree, via);
    try std.testing.expectEqual(@as(u64, 0), treeBytes(a, via));
}

const ms_bind: u32 = 1 << 12;
const ms_rec: u32 = 1 << 14;
const ms_private: u32 = 1 << 18;

fn writeProc(path: []const u8, text: []const u8) bool {
    var zb: [sys.path_max:0]u8 = undefined;
    const z = sys.z(&zb, path) catch return false;
    const rc = std.os.linux.openat(fsx.cwd, z.ptr, .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
    if (std.os.linux.errno(rc) != .SUCCESS) return false;
    const fd: std.os.linux.fd_t = @intCast(rc);
    defer _ = std.os.linux.close(fd);
    var rest = text;
    while (rest.len > 0) {
        const n = std.os.linux.write(fd, rest.ptr, rest.len);
        const e = std.os.linux.errno(n);
        if (e == .INTR) continue;
        if (e != .SUCCESS) return false;
        rest = rest[n..];
    }
    return true;
}

/// mount(2) of a bind mount needs a user namespace, and that namespace must
/// not cover the test process, so the child enters it.
fn enterSizeMount() bool {
    const uid = std.os.linux.getuid();
    const gid = std.os.linux.getgid();
    if (std.os.linux.errno(std.os.linux.unshare(std.os.linux.CLONE.NEWUSER)) != .SUCCESS) return false;
    if (!writeProc("/proc/self/setgroups", "deny")) return false;
    var uid_buf: [64]u8 = undefined;
    const uid_map = std.fmt.bufPrint(&uid_buf, "0 {d} 1\n", .{uid}) catch return false;
    if (!writeProc("/proc/self/uid_map", uid_map)) return false;
    var gid_buf: [64]u8 = undefined;
    const gid_map = std.fmt.bufPrint(&gid_buf, "0 {d} 1\n", .{gid}) catch return false;
    if (!writeProc("/proc/self/gid_map", gid_map)) return false;
    if (std.os.linux.errno(std.os.linux.unshare(std.os.linux.CLONE.NEWNS)) != .SUCCESS) return false;
    if (std.os.linux.errno(std.os.linux.mount("none", "/", null, ms_rec | ms_private, 0)) != .SUCCESS) return false;
    return true;
}

fn sizeExit(code: u8) noreturn {
    std.os.linux.exit_group(code);
}

/// The test runner owns stdin and stdout. The child closes those descriptors
/// before it calls into the library, so a write cannot reach that channel.
fn silenceChild() void {
    const fd = std.os.linux.open("/dev/null", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    if (std.os.linux.errno(fd) != .SUCCESS) sizeExit(77);
    const null_fd: std.os.linux.fd_t = @intCast(fd);
    if (std.os.linux.errno(std.os.linux.dup2(null_fd, 0)) != .SUCCESS) sizeExit(77);
    if (std.os.linux.errno(std.os.linux.dup2(null_fd, 1)) != .SUCCESS) sizeExit(77);
    if (std.os.linux.errno(std.os.linux.dup2(null_fd, 2)) != .SUCCESS) sizeExit(77);
    _ = std.os.linux.close(null_fd);
}

fn sizeMountChild(tree: []const u8, outside: []const u8, bound: []const u8, other: []const u8) noreturn {
    silenceChild();
    if (!enterSizeMount()) sizeExit(77);
    var bound_z: [sys.path_max:0]u8 = undefined;
    var outside_z: [sys.path_max:0]u8 = undefined;
    var other_z: [sys.path_max:0]u8 = undefined;
    const bz = sys.z(&bound_z, bound) catch sizeExit(77);
    const oz = sys.z(&outside_z, outside) catch sizeExit(77);
    const tz = sys.z(&other_z, other) catch sizeExit(77);
    if (std.os.linux.errno(std.os.linux.mount(oz.ptr, bz.ptr, null, ms_bind, 0)) != .SUCCESS) sizeExit(77);
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const a = arena_state.allocator();
    if (treeBytes(a, tree) != 4) sizeExit(2);
    if (std.os.linux.errno(std.os.linux.mount("tmpfs", tz.ptr, "tmpfs", 0, 0)) != .SUCCESS) sizeExit(77);
    const noise = std.fs.path.join(a, &.{ other, "noise" }) catch sizeExit(3);
    writeFile(noise, "123456789") catch sizeExit(3);
    if (treeBytes(a, tree) != 4) sizeExit(4);
    sizeExit(0);
}

fn waitChild(pid: std.os.linux.pid_t) !u8 {
    var st: i32 = 0;
    while (true) {
        const wr = std.os.linux.waitpid(pid, &st, 0);
        if (std.os.linux.errno(wr) == .INTR) continue;
        if (std.os.linux.errno(wr) != .SUCCESS) return error.Wait;
        const bits: u32 = @bitCast(st);
        if (!std.os.linux.W.IFEXITED(bits)) return error.Wait;
        return std.os.linux.W.EXITSTATUS(bits);
    }
}

test "treeBytes leaves out a same-device bind mount and a tmpfs" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try @import("scratch_test.zig").alloc(a, "esr-list-size-mnt");
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    try mkdirOne(root);
    const tree = try std.fs.path.join(a, &.{ root, "tree" });
    const outside = try std.fs.path.join(a, &.{ root, "outside" });
    const bound = try std.fs.path.join(a, &.{ tree, "bound" });
    const other = try std.fs.path.join(a, &.{ tree, "other" });
    const sub = try std.fs.path.join(a, &.{ tree, "sub" });
    try mkdirOne(tree);
    try mkdirOne(outside);
    try mkdirOne(bound);
    try mkdirOne(other);
    try mkdirOne(sub);
    const keep = try std.fs.path.join(a, &.{ tree, "keep" });
    try writeFile(keep, "abcd");
    try linkFile(keep, try std.fs.path.join(a, &.{ sub, "keep-again" }));
    try symlinkFile("keep", try std.fs.path.join(a, &.{ tree, "keep-link" }));
    try writeFile(try std.fs.path.join(a, &.{ outside, "extra" }), "01234567890123456789012345678901234567890123456789");
    try std.testing.expectEqual(@as(u64, 4), treeBytes(a, tree));
    const raw = std.os.linux.fork();
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(raw));
    if (raw == 0) sizeMountChild(tree, outside, bound, other);
    const code = try waitChild(@intCast(raw));
    if (code == 77) return error.SkipZigTest;
    try std.testing.expectEqual(@as(u8, 0), code);
}

test "onRootMount skips another device and a same-device bind mount" {
    const sample = struct {
        fn s(dev: u64, mnt: u64, mount_root: bool) fsx.Stat {
            return .{
                .mode = 0,
                .uid = 0,
                .gid = 0,
                .nlink = 1,
                .size = 0,
                .atime = .{ .sec = 0, .nsec = 0 },
                .mtime = .{ .sec = 0, .nsec = 0 },
                .dev = dev,
                .mnt_id = mnt,
                .mnt_id_valid = true,
                .mount_root = mount_root,
                .mount_root_known = true,
            };
        }
    }.s;
    const root = sample(1, 7, true);
    try std.testing.expect(onRootMount(root, sample(1, 7, false)));
    try std.testing.expect(!onRootMount(root, sample(2, 8, false)));
    try std.testing.expect(!onRootMount(root, sample(1, 9, true)));
    try std.testing.expect(!onRootMount(root, sample(1, 9, false)));
}

test "counts and enters leave out a mount root" {
    const reg = Entry{ .kind = .reg, .dev = 1, .ino = 1, .size = 4, .same_mount = true, .mount_root = false };
    const root_file = Entry{ .kind = .reg, .dev = 1, .ino = 2, .size = 9, .same_mount = true, .mount_root = true };
    const other = Entry{ .kind = .reg, .dev = 2, .ino = 3, .size = 7, .same_mount = false, .mount_root = false };
    const dir = Entry{ .kind = .dir, .dev = 1, .ino = 4, .size = 0, .same_mount = true, .mount_root = false };
    const root_dir = Entry{ .kind = .dir, .dev = 1, .ino = 5, .size = 0, .same_mount = true, .mount_root = true };
    const other_dir = Entry{ .kind = .dir, .dev = 2, .ino = 6, .size = 0, .same_mount = false, .mount_root = false };
    try std.testing.expect(counts(reg));
    try std.testing.expect(!counts(root_file));
    try std.testing.expect(!counts(other));
    try std.testing.expect(!counts(dir));
    try std.testing.expect(enters(dir));
    try std.testing.expect(!enters(root_dir));
    try std.testing.expect(!enters(other_dir));
    try std.testing.expect(!enters(reg));
}

test "Ledger counts a regular file once and leaves out links and other mounts" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const entries = [_]Entry{
        .{ .kind = .reg, .dev = 1, .ino = 10, .size = 5, .same_mount = true, .mount_root = false },
        .{ .kind = .reg, .dev = 1, .ino = 10, .size = 5, .same_mount = true, .mount_root = false },
        .{ .kind = .link, .dev = 1, .ino = 11, .size = 40, .same_mount = true, .mount_root = false },
        .{ .kind = .reg, .dev = 2, .ino = 12, .size = 7, .same_mount = false, .mount_root = false },
        .{ .kind = .reg, .dev = 1, .ino = 13, .size = 9, .same_mount = true, .mount_root = true },
        .{ .kind = .dir, .dev = 1, .ino = 14, .size = 4096, .same_mount = true, .mount_root = false },
        .{ .kind = .other, .dev = 1, .ino = 15, .size = 3, .same_mount = true, .mount_root = false },
        .{ .kind = .reg, .dev = 1, .ino = 16, .size = 2, .same_mount = true, .mount_root = false },
    };
    const l = ledgerOf(a, &entries).?;
    try std.testing.expectEqual(@as(u64, 7), l.bytes);
    try std.testing.expectEqual(@as(?u64, null), addBytes(bytes_limit, 1));
    try std.testing.expectEqual(@as(?u64, null), addBytes(std.math.maxInt(u64), 1));
    try std.testing.expectEqual(@as(u64, 20), listedTotal(&.{ 12, 0, 8 }));
    const over = [_]Entry{
        .{ .kind = .reg, .dev = 1, .ino = 1, .size = bytes_limit, .same_mount = true, .mount_root = false },
        .{ .kind = .reg, .dev = 1, .ino = 2, .size = 1, .same_mount = true, .mount_root = false },
    };
    try std.testing.expect(ledgerOf(a, &over) == null);
    // 127<<56 fits under bytes_limit. Adding 200<<56 overflows a u64, so the sum is refused.
    const wrapped = [_]Entry{
        .{ .kind = .reg, .dev = 1, .ino = 3, .size = (@as(u64, 127) << 56), .same_mount = true, .mount_root = false },
        .{ .kind = .reg, .dev = 1, .ino = 4, .size = (@as(u64, 200) << 56), .same_mount = true, .mount_root = false },
    };
    try std.testing.expect(ledgerOf(a, &wrapped) == null);
}

test "sized listings extend the plain listings" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const rows = [_]generations.Row{
        .{ .path = "/sw/demo/1", .run = "r2", .state = "live", .published_at = null, .verify = null },
        .{ .path = "/sw/demo/.1.r2", .run = "r1", .state = "replaced", .published_at = null, .verify = null },
    };
    const found = [_]generations.Group{.{ .install = "demo/1", .live = "/sw/demo/1", .rows = &rows }};
    const sizes = [_][]const u64{&.{ 30, 12 }};
    const plain = generations.print(a, &found);
    try std.testing.expectEqualStrings(
        "demo/1  /sw/demo/1\n" ++
            "  live         -                     r2  verify -\n" ++
            "  replaced     -                     r1  verify -  /sw/demo/.1.r2\n",
        plain,
    );
    try std.testing.expectEqualStrings(
        "demo/1  /sw/demo/1\n" ++
            "  live         -                     r2  verify -  30 bytes\n" ++
            "  replaced     -                     r1  verify -  /sw/demo/.1.r2  12 bytes\n" ++
            "42 bytes in total.\n",
        printSized(a, &found, &sizes),
    );
    try std.testing.expectEqualStrings("no generations\n", printSized(a, &.{}, &.{}));

    const un = [_]generations.Unpublished{.{ .run = "u1", .state = "built", .path = "/st/generations/u1" }};
    try std.testing.expectEqualStrings("built        u1  /st/generations/u1  7 bytes\n7 bytes in total.\n", printUnpublishedSized(a, &un, &.{7}));
    try std.testing.expectEqualStrings("no unpublished generations\n", printUnpublishedSized(a, &.{}, &.{}));

    const doc = try json.dumps(a, unpublishedSizedDocument(a, &un, &.{7}), 2, true);
    try std.testing.expectEqualStrings(
        \\{
        \\  "generations": [
        \\    {
        \\      "bytes": 7,
        \\      "path": "/st/generations/u1",
        \\      "run_id": "u1",
        \\      "state": "built"
        \\    }
        \\  ],
        \\  "total": 7
        \\}
    , doc);
    const plain_doc = try json.dumps(a, generations.unpublishedDocument(a, &un), 2, true);
    try std.testing.expect(std.mem.indexOf(u8, plain_doc, "bytes") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain_doc, "total") == null);

    const sized = try json.dumps(a, sizedDocument(a, &found, &sizes), 2, true);
    try std.testing.expectEqualStrings(
        \\{
        \\  "installs": [
        \\    {
        \\      "generations": [
        \\        {
        \\          "bytes": 30,
        \\          "path": "/sw/demo/1",
        \\          "published_at": null,
        \\          "run_id": "r2",
        \\          "state": "live",
        \\          "verify": "-"
        \\        },
        \\        {
        \\          "bytes": 12,
        \\          "path": "/sw/demo/.1.r2",
        \\          "published_at": null,
        \\          "run_id": "r1",
        \\          "state": "replaced",
        \\          "verify": "-"
        \\        }
        \\      ],
        \\      "install": "demo/1",
        \\      "live": "/sw/demo/1"
        \\    }
        \\  ],
        \\  "kind": "list-size",
        \\  "total": 42
        \\}
    , sized);
    const empty_sized = try json.dumps(a, sizedDocument(a, &.{}, &.{}), 2, true);
    try std.testing.expectEqualStrings(
        \\{
        \\  "installs": [],
        \\  "kind": "list-size",
        \\  "total": 0
        \\}
    , empty_sized);
    const empty_unpublished = try json.dumps(a, unpublishedSizedDocument(a, &.{}, &.{}), 2, true);
    try std.testing.expectEqualStrings(
        \\{
        \\  "generations": [],
        \\  "total": 0
        \\}
    , empty_unpublished);
}
