//! What on this node still uses a tree that gc is about to remove, found in
//! /proc in the order inuse.py finds it: the mounts of this mount
//! namespace, then each process by pid, with the mounts of its namespace
//! when no earlier process shared them, its executable, working directory,
//! root directory, open files and mapped files. The scan reads links and
//! text in /proc and stats each tree once. Every cwd, executable, root and
//! open file is also fstat'd, and a mapped file contributes its device and
//! inode, so a bind mount or hard link is still in use when the path text
//! is not. ENAMETOOLONG opens the link with O_PATH. A directory is walked
//! through parent directories opened with O_PATH. A file is found by listing
//! directories inside the tree. A read that fails, other than a process or
//! path that is gone, keeps the tree. No found file
//! is opened for reading or writing. statx on a listed name passes
//! AT_SYMLINK_NOFOLLOW and AT_NO_AUTOMOUNT, so that stat follows no link
//! and triggers no automount.
const std = @import("std");
const builtin = @import("builtin");
const common = @import("zig_common");
const oom = @import("oom.zig").oom;
const pathwalk = @import("pathwalk.zig");

const linux = std.os.linux;
const sys = common.sys;
const fsx = common.fsx;
const Allocator = std.mem.Allocator;

/// One line of a mountinfo file: the device, the directory of that device
/// that is mounted, and the mount point, unescaped.
pub const Mount = struct { device: []const u8, root: []const u8, point: []const u8 };

/// The device of the mount that holds a tree, and the tree's path on that
/// device.
pub const Source = struct { device: []const u8, path: []const u8 };

const links = [_]struct { name: []const u8, what: []const u8, label: []const u8 }{
    .{ .name = "exe", .what = "runs a program in it", .label = "executable" },
    .{ .name = "cwd", .what = "has its working directory in it", .label = "working directory" },
    .{ .name = "root", .what = "has its root directory in it", .label = "root directory" },
};

fn octal(b: u8) bool {
    return b >= '0' and b <= '7';
}

/// `field` with each octal escape of mountinfo and maps decoded to its byte.
pub fn unescape(a: Allocator, field: []const u8) []const u8 {
    if (std.mem.findScalar(u8, field, '\\') == null) return field;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < field.len) {
        if (field[i] == '\\' and i + 3 < field.len and octal(field[i + 1]) and octal(field[i + 2]) and octal(field[i + 3])) {
            const value = (@as(u16, field[i + 1] - '0') << 6) | (@as(u16, field[i + 2] - '0') << 3) | (field[i + 3] - '0');
            if (value <= 0xff) {
                out.append(a, @intCast(value)) catch oom();
                i += 4;
                continue;
            }
        }
        out.append(a, field[i]) catch oom();
        i += 1;
    }
    return out.items;
}

/// The device, root and mount point of each line of a mountinfo file.
pub fn mounts(a: Allocator, table: []const u8) []const Mount {
    var found: std.ArrayList(Mount) = .empty;
    var lines = std.mem.splitScalar(u8, table, '\n');
    while (lines.next()) |line| {
        var fields: [5][]const u8 = undefined;
        var n: usize = 0;
        var it = std.mem.splitScalar(u8, line, ' ');
        while (n < fields.len) : (n += 1) fields[n] = it.next() orelse break;
        if (n < fields.len) continue;
        found.append(a, .{ .device = fields[2], .root = unescape(a, fields[3]), .point = unescape(a, fields[4]) }) catch oom();
    }
    return found.items;
}

const deleted_suffix = " (deleted)";

fn stripDeleted(path: []const u8) []const u8 {
    if (std.mem.endsWith(u8, path, deleted_suffix)) return path[0 .. path.len - deleted_suffix.len];
    return path;
}

fn within(path: []const u8, top: []const u8) bool {
    const p = stripDeleted(path);
    if (std.mem.eql(u8, p, top)) return true;
    const t = std.mem.trimEnd(u8, top, "/");
    return p.len > t.len and std.mem.startsWith(u8, p, t) and p[t.len] == '/';
}

/// The device of the mount that holds `tree`, and the tree's path on that
/// device.
pub fn source(a: Allocator, tree: []const u8, table: []const Mount) ?Source {
    var held: ?Mount = null;
    for (table) |m| {
        if (within(tree, m.point) and (held == null or m.point.len >= held.?.point.len)) held = m;
    }
    const h = held orelse return null;
    const rest = tree[std.mem.trimEnd(u8, h.point, "/").len..];
    const path = std.mem.concat(a, u8, &.{ std.mem.trimEnd(u8, h.root, "/"), rest }) catch oom();
    return .{ .device = h.device, .path = if (path.len == 0) "/" else path };
}

const Read = struct {
    text: ?[]const u8 = null,
    missing: bool = false,
    failed: bool = false,
};

fn readFile(a: Allocator, path: []const u8) Read {
    const fd = fsx.openReadOnlyNoAtime(fsx.cwd, path, true) catch |err| {
        oomIf(err);
        return .{ .missing = unseen(err), .failed = !unseen(err) };
    };
    defer sys.close(fd);
    defer fsx.adviseDontNeed(fd);
    const text = fsx.readAll(a, fd, 1 << 30) catch |err| {
        oomIf(err);
        return .{ .missing = unseen(err), .failed = !unseen(err) };
    };
    return .{ .text = text };
}

const Linked = struct { path: []const u8, filled: bool };

const LinkRead = struct {
    got: ?Linked = null,
    missing: bool = false,
    too_long: bool = false,
    failed: bool = false,
};

fn readlink(a: Allocator, path: []const u8, limit: usize) LinkRead {
    var zb: [sys.path_max:0]u8 = undefined;
    var storage: [sys.path_max]u8 = undefined;
    const buf = storage[0..@min(limit, storage.len)];
    const z = sys.z(&zb, path) catch return .{ .failed = true };
    const n = sys.call(linux.readlinkat, .{ linux.AT.FDCWD, z.ptr, buf.ptr, buf.len }) catch |err| {
        if (err == error.NameTooLong) return .{ .too_long = true };
        oomIf(err);
        return .{ .missing = unseen(err), .failed = !unseen(err) };
    };
    // A full buffer is a truncated path. The bytes are a prefix of the
    // target, so a tree check can still match them. The kernel returns
    // NameTooLong, and no bytes, when the path or the path plus
    // " (deleted)" does not fit in one page.
    return .{ .got = .{ .path = a.dupe(u8, buf[0..n]) catch oom(), .filled = n == buf.len } };
}

/// A device and an inode.
pub const Id = struct { dev: u64, ino: u64 };

/// Test-only errno for the overlong-path check. `SUCCESS` runs the check.
const seam = if (builtin.is_test) struct {
    var errno: linux.E = .SUCCESS;
} else struct {};

fn overlongErrno() ?linux.E {
    if (comptime !builtin.is_test) return null;
    return if (seam.errno == .SUCCESS) null else seam.errno;
}

fn missing(err: sys.Error) bool {
    return err == error.NotFound or err == error.NoProcess;
}

fn gone(err: anyerror) bool {
    return err == error.NotFound or err == error.NoProcess;
}

/// A process or path this scan cannot see. EACCES is another user's
/// /proc entry, EINVAL is a kernel thread with no mount namespace. Neither
/// is a use of the tree. ENAMETOOLONG is not this: the caller handles it.
fn unseen(err: anyerror) bool {
    return gone(err) or err == error.AccessDenied or err == error.InvalidArgument;
}

fn oomIf(err: anyerror) void {
    if (err == error.OutOfMemory) oom();
}

const Ident = struct { id: ?Id = null, failed: bool = false };

fn identify(path: []const u8) Ident {
    const st = fsx.statAt(fsx.cwd, path, true) catch |err| {
        oomIf(err);
        return .{ .failed = !gone(err) };
    };
    return .{ .id = .{ .dev = st.dev, .ino = st.ino } };
}

fn linkDevice(link: []const u8) sys.Error!u64 {
    const fd = try sys.openat(fsx.cwd, link, .{ .PATH = true }, 0);
    defer sys.close(fd);
    return (try fsx.fstat(fd)).dev;
}

fn identity(path: []const u8) ?Id {
    const st = fsx.statAt(fsx.cwd, path, true) catch return null;
    return .{ .dev = st.dev, .ino = st.ino };
}

/// True when the open directory `dir` is `id` or a directory inside it.
/// Closes `dir`. An error leaves the question open.
fn insideDir(id: Id, dir_fd: linux.fd_t) sys.Error!bool {
    var dir = dir_fd;
    var steps: usize = 0;
    while (steps < sys.path_max) : (steps += 1) {
        const st = fsx.fstat(dir) catch |err| {
            sys.close(dir);
            return err;
        };
        if (st.dev == id.dev and st.ino == id.ino) {
            sys.close(dir);
            return true;
        }
        const parent = sys.openat(dir, "..", .{ .PATH = true, .DIRECTORY = true }, 0) catch |err| {
            sys.close(dir);
            return err;
        };
        const up = fsx.fstat(parent) catch |err| {
            sys.close(parent);
            sys.close(dir);
            return err;
        };
        if (up.dev == st.dev and up.ino == st.ino) {
            sys.close(parent);
            sys.close(dir);
            return false;
        }
        sys.close(dir);
        dir = parent;
    }
    sys.close(dir);
    return error.NameTooLong;
}

/// A directory under `root` that lists inode `ino` on device `dev`. The
/// caller closes it. `openat` of ".." fails with ENOTDIR when the
/// descriptor is a file, so the directory that holds the file is found by
/// listing `root`. The listing is a readable descriptor: getdents rejects
/// O_PATH. Symbolic links are not followed. With `AT_NO_AUTOMOUNT`, statx
/// on an automount point returns the autofs node and triggers no mount.
/// A directory on another device is not entered. File identity is the
/// statx inode, not d_ino. A malformed record is an error.
fn holding(root: []const u8, dev: u64, ino: u64) sys.Error!?linux.fd_t {
    const start = try sys.openat(fsx.cwd, root, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
    return holdingAt(start, dev, ino, 0);
}

/// One getdents64 record. `name` points into the buffer passed to `direntAt`.
const Dirent = struct {
    name: []const u8,
    ino: u64,
    type: u8,
    next: usize,
};

/// The record at `off` in the first `n` bytes of `buf`. The name is the
/// bytes from the name field up to the first NUL, and it stays inside the
/// record. A header that does not fit, a filled length past the allocation,
/// a zero length, a length past the filled bytes, a length with no byte
/// past the header, or a name with no NUL inside the record is
/// `error.Unexpected`.
fn direntAt(buf: []const u8, off: usize, n: usize) sys.Error!Dirent {
    const name_at = @offsetOf(linux.dirent64, "name");
    if (n > buf.len or off > n or n - off < name_at) return error.Unexpected;
    const ent: *align(1) const linux.dirent64 = @ptrCast(buf[off..].ptr);
    const reclen: usize = ent.reclen;
    if (reclen == 0 or reclen > n - off or reclen < name_at + 1) return error.Unexpected;
    const bytes = buf[off + name_at .. off + reclen];
    const nul = std.mem.findScalar(u8, bytes, 0) orelse return error.Unexpected;
    try consumeDirentFault();
    return .{
        .name = bytes[0..nul],
        .ino = ent.ino,
        .type = ent.type,
        .next = off + reclen,
    };
}

/// After this many successful parses on this thread, the next `direntAt`
/// returns `error.Unexpected`. Zero leaves parsing alone. The kernel does
/// not deliver a malformed getdents record, so a test arms this to place
/// that error deep in the walk.
threadlocal var dirent_fail_after: usize = 0;
threadlocal var dirent_seen: usize = 0;

fn consumeDirentFault() sys.Error!void {
    if (comptime !builtin.is_test) return;
    if (dirent_fail_after == 0) return;
    dirent_seen += 1;
    if (dirent_seen > dirent_fail_after) return error.Unexpected;
}

fn resetDirentFault() void {
    if (comptime !builtin.is_test) return;
    dirent_fail_after = 0;
    dirent_seen = 0;
}

/// Device, inode, and whether `statx` saw a directory or a symbolic link.
const HeldStat = struct {
    dev: u64,
    ino: u64,
    nlink: u32 = 0,
    nlink_known: bool = false,
    mnt_id: u64 = 0,
    mount_root: bool = false,
    directory: bool,
    link: bool,
};

/// statx of `name` relative to `dir`. A symbolic link is not followed.
/// With `AT_NO_AUTOMOUNT`, statx on an automount point returns the autofs
/// node and triggers no mount. Requests `STATX_MNT_ID` so same-device bind
/// mounts are detected alongside cross-device mounts.
fn statNoAutomount(dir: linux.fd_t, name: []const u8) sys.Error!HeldStat {
    var zbuf: [sys.path_max:0]u8 = undefined;
    var x: linux.Statx = undefined;
    const flags: u32 = linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT | linux.AT.STATX_DONT_SYNC;
    _ = try sys.call(linux.statx, .{ dir, (try sys.z(&zbuf, name)).ptr, flags, linux.STATX{ .TYPE = true, .INO = true, .MNT_ID = true }, &x });
    return heldStat(x);
}

fn fstatHeld(fd: linux.fd_t) sys.Error!HeldStat {
    var x: linux.Statx = undefined;
    _ = try sys.call(linux.statx, .{ fd, "", linux.AT.EMPTY_PATH | linux.AT.STATX_DONT_SYNC, linux.STATX{ .TYPE = true, .INO = true, .NLINK = true, .MNT_ID = true }, &x });
    return heldStat(x);
}

/// The `HeldStat` of a statx result. A mask that leaves out the type or
/// the inode is `error.Unexpected`.
fn heldStat(x: linux.Statx) sys.Error!HeldStat {
    if (!x.mask.TYPE or !x.mask.INO) return error.Unexpected;
    const mode: u32 = x.mode;
    return .{
        .dev = (@as(u64, x.dev_major) << 32) | x.dev_minor,
        .ino = x.ino,
        .nlink = if (x.mask.NLINK) x.nlink else 0,
        .nlink_known = x.mask.NLINK,
        .mnt_id = if (x.mask.MNT_ID) x.mnt_id else 0,
        .mount_root = x.attributes_mask.MOUNT_ROOT and x.attributes.MOUNT_ROOT,
        .directory = mode & fsx.S.IFMT == fsx.S.IFDIR,
        .link = mode & fsx.S.IFMT == fsx.S.IFLNK,
    };
}

fn sameMountHeld(st: HeldStat, dev: u64, root_mnt_id: u64) bool {
    // Same device is enough. A bind of this device mounted inside the tree
    // still holds the inode. The depth cap returns NameTooLong, which keeps
    // the tree, so a cycle cannot walk forever.
    _ = root_mnt_id;
    return st.dev == dev;
}

/// One open directory in the iterative listing. The buffer is this level's
/// own 8 KiB getdents storage. The parent keeps its buffer while the child
/// is listed.
const WalkLevel = struct {
    dir: linux.fd_t,
    buf: []u8,
    filled: usize,
    off: usize,
};

/// A test build takes walk memory from the test allocator.
/// A leak of that memory fails the test run.
/// A build that is not a test uses the page allocator.
const walk_allocator = if (builtin.is_test) std.testing.allocator else std.heap.page_allocator;

fn pushLevel(levels: *std.ArrayList(WalkLevel), dir: linux.fd_t) void {
    const buf = walk_allocator.alloc(u8, 8192) catch {
        sys.close(dir);
        oom();
    };
    levels.append(walk_allocator, .{ .dir = dir, .buf = buf, .filled = 0, .off = 0 }) catch {
        walk_allocator.free(buf);
        sys.close(dir);
        oom();
    };
}

fn releaseLevels(levels: *std.ArrayList(WalkLevel)) void {
    var i = levels.items.len;
    while (i > 0) {
        i -= 1;
        sys.close(levels.items[i].dir);
        walk_allocator.free(levels.items[i].buf);
    }
    levels.clearRetainingCapacity();
}

fn holdingAt(dir: linux.fd_t, dev: u64, ino: u64, depth: usize) sys.Error!?linux.fd_t {
    if (depth >= sys.path_max) {
        sys.close(dir);
        return error.NameTooLong;
    }
    const root_mnt_id: u64 = if (fstatHeld(dir)) |rs| rs.mnt_id else |_| 0;
    var levels: std.ArrayList(WalkLevel) = .empty;
    defer levels.deinit(walk_allocator);
    pushLevel(&levels, dir);
    while (levels.items.len != 0) {
        const index = levels.items.len - 1;
        if (levels.items[index].off == levels.items[index].filled) {
            const n = sys.call(linux.getdents64, .{ levels.items[index].dir, levels.items[index].buf.ptr, @as(c_uint, @intCast(levels.items[index].buf.len)) }) catch |err| {
                releaseLevels(&levels);
                return err;
            };
            if (n == 0) {
                sys.close(levels.items[index].dir);
                walk_allocator.free(levels.items[index].buf);
                _ = levels.pop();
                continue;
            }
            levels.items[index].filled = n;
            levels.items[index].off = 0;
        }
        const dir_fd = levels.items[index].dir;
        const rec = direntAt(levels.items[index].buf, levels.items[index].off, levels.items[index].filled) catch |err| {
            releaseLevels(&levels);
            return err;
        };
        levels.items[index].off = rec.next;
        const name = rec.name;
        if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        const st = statNoAutomount(dir_fd, name) catch |err| {
            if (missing(err)) continue;
            releaseLevels(&levels);
            return err;
        };
        if (st.dev == dev and st.ino == ino and !st.directory) {
            const top = levels.pop() orelse unreachable;
            walk_allocator.free(top.buf);
            releaseLevels(&levels);
            return top.dir;
        }
        if (!st.directory or st.link or !sameMountHeld(st, dev, root_mnt_id)) continue;
        const child = sys.openat(dir_fd, name, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0) catch |err| {
            if (missing(err)) continue;
            releaseLevels(&levels);
            return err;
        };
        const child_st = fstatHeld(child) catch |err| {
            sys.close(child);
            if (missing(err)) continue;
            releaseLevels(&levels);
            return err;
        };
        if (!sameMountHeld(child_st, dev, root_mnt_id)) {
            sys.close(child);
            continue;
        }
        if (depth + levels.items.len >= sys.path_max) {
            sys.close(child);
            releaseLevels(&levels);
            return error.NameTooLong;
        }
        pushLevel(&levels, child);
    }
    return null;
}

/// True when `link` is a directory at `id` or inside it, or a file held in
/// such a directory. Used when readlink(2) will not return the path. `root`
/// is the tree `id` names.
fn inside(id: Id, root: []const u8, link: []const u8) sys.Error!bool {
    const fd = try sys.openat(fsx.cwd, link, .{ .PATH = true }, 0);
    const st = fstatHeld(fd) catch |err| {
        sys.close(fd);
        return err;
    };
    if (st.directory) return insideDir(id, fd);
    if (sys.openat(fd, "..", .{ .PATH = true, .DIRECTORY = true }, 0)) |parent| {
        sys.close(fd);
        return insideDir(id, parent);
    } else |err| if (err != error.NotDir) {
        sys.close(fd);
        return err;
    }
    const dev = st.dev;
    const ino = st.ino;
    const unlinked = st.nlink_known and st.nlink == 0;
    sys.close(fd);
    if (dev != id.dev) return false;
    const parent = (try holding(root, dev, ino)) orelse {
        if (unlinked) return error.Unexpected;
        return false;
    };
    return insideDir(id, parent);
}

/// The numeric names in `directory`, ascending.
const Listing = struct {
    values: []const u64 = &.{},
    missing: bool = false,
    failed: bool = false,
};

fn numbers(a: Allocator, directory: []const u8) Listing {
    const fd = pathwalk.openDir(directory, true) catch |err| {
        oomIf(err);
        return .{ .missing = unseen(err), .failed = !unseen(err) };
    };
    defer sys.close(fd);
    var found: std.ArrayList(u64) = .empty;
    var dir_buf: [64 * 1024]u8 align(8) = undefined;
    var it = fsx.DirIter.initBorrowed(fd, &dir_buf);
    defer it.deinit(a);
    while (true) {
        const nxt = it.next() catch |err| {
            oomIf(err);
            std.mem.sort(u64, found.items, {}, std.sort.asc(u64));
            return .{ .values = found.items, .missing = unseen(err), .failed = !unseen(err) };
        };
        const ent = nxt orelse break;
        const digits = for (ent.name) |ch| {
            if (!std.ascii.isDigit(ch)) break false;
        } else ent.name.len > 0;
        if (!digits) continue;
        found.append(a, std.fmt.parseInt(u64, ent.name, 10) catch continue) catch oom();
    }
    std.mem.sort(u64, found.items, {}, std.sort.asc(u64));
    return .{ .values = found.items };
}

/// The pathname of a /proc/PID/maps line: what follows its first five
/// fields, or null when nothing does.
pub fn mapped(line: []const u8) ?[]const u8 {
    var i: usize = 0;
    for (0..5) |_| {
        while (i < line.len and std.ascii.isWhitespace(line[i])) i += 1;
        if (i == line.len) return null;
        while (i < line.len and !std.ascii.isWhitespace(line[i])) i += 1;
    }
    while (i < line.len and std.ascii.isWhitespace(line[i])) i += 1;
    return if (i == line.len) null else line[i..];
}

fn parseMapDev(token: []const u8) ?u64 {
    const colon = std.mem.findScalar(u8, token, ':') orelse return null;
    if (colon == 0 or colon + 1 >= token.len) return null;
    const major = std.fmt.parseInt(u32, token[0..colon], 16) catch return null;
    const minor = std.fmt.parseInt(u32, token[colon + 1 ..], 16) catch return null;
    // Same packing as heldStat, not mountinfo's decimal "8:1" text.
    return (@as(u64, major) << 32) | minor;
}

/// The device and inode of a /proc/PID/maps line, or null when the line lacks them.
pub fn mapDevIno(line: []const u8) ?Id {
    var i: usize = 0;
    var dev: ?u64 = null;
    var ino: ?u64 = null;
    var n: usize = 0;
    while (n < 5) : (n += 1) {
        while (i < line.len and std.ascii.isWhitespace(line[i])) i += 1;
        if (i == line.len) return null;
        const start = i;
        while (i < line.len and !std.ascii.isWhitespace(line[i])) i += 1;
        const field = line[start..i];
        if (n == 3) dev = parseMapDev(field);
        if (n == 4) ino = std.fmt.parseInt(u64, field, 10) catch null;
    }
    return .{ .dev = dev orelse return null, .ino = ino orelse return null };
}

fn markAll(found: []?[]const u8, a: Allocator, text: []const u8) void {
    for (found) |*slot| {
        if (slot.* == null) slot.* = a.dupe(u8, text) catch oom();
    }
}

/// Inodes reachable by walking `root` without crossing a mount. A bind alias
/// or hard link of a file that lives in the tree has one of these inodes.
/// Bind mounts inside the tree are not entered here; `holding` does that
/// when the path bytes never arrived.
fn indexTree(map: *std.AutoHashMapUnmanaged(u64, void), a: Allocator, root: []const u8, dev: u64) sys.Error!void {
    const start = try sys.openat(fsx.cwd, root, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
    const root_st = fstatHeld(start) catch |err| {
        sys.close(start);
        return err;
    };
    if (root_st.dev != dev) {
        sys.close(start);
        return error.Unexpected;
    }
    map.put(a, root_st.ino, {}) catch oom();
    const root_mnt_id = root_st.mnt_id;
    var levels: std.ArrayList(WalkLevel) = .empty;
    defer levels.deinit(walk_allocator);
    pushLevel(&levels, start);
    while (levels.items.len != 0) {
        const index = levels.items.len - 1;
        if (levels.items[index].off == levels.items[index].filled) {
            const n = sys.call(linux.getdents64, .{ levels.items[index].dir, levels.items[index].buf.ptr, @as(c_uint, @intCast(levels.items[index].buf.len)) }) catch |err| {
                releaseLevels(&levels);
                return err;
            };
            if (n == 0) {
                sys.close(levels.items[index].dir);
                walk_allocator.free(levels.items[index].buf);
                _ = levels.pop();
                continue;
            }
            levels.items[index].filled = n;
            levels.items[index].off = 0;
        }
        const dir_fd = levels.items[index].dir;
        const rec = direntAt(levels.items[index].buf, levels.items[index].off, levels.items[index].filled) catch |err| {
            releaseLevels(&levels);
            return err;
        };
        levels.items[index].off = rec.next;
        const name = rec.name;
        if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        const st = statNoAutomount(dir_fd, name) catch |err| {
            if (missing(err)) continue;
            releaseLevels(&levels);
            return err;
        };
        if (st.dev == dev and !st.mount_root) map.put(a, st.ino, {}) catch oom();
        if (st.mount_root or st.dev != dev or !st.directory or st.link) continue;
        if (root_mnt_id != 0 and st.mnt_id != 0 and st.mnt_id != root_mnt_id) continue;
        if (levels.items.len >= sys.path_max) {
            releaseLevels(&levels);
            return error.NameTooLong;
        }
        const child = sys.openat(dir_fd, name, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0) catch |err| {
            if (missing(err)) continue;
            releaseLevels(&levels);
            return err;
        };
        const child_st = fstatHeld(child) catch |err| {
            sys.close(child);
            if (missing(err)) continue;
            releaseLevels(&levels);
            return err;
        };
        if (child_st.dev != dev or child_st.mount_root or (root_mnt_id != 0 and child_st.mnt_id != 0 and child_st.mnt_id != root_mnt_id)) {
            sys.close(child);
            continue;
        }
        pushLevel(&levels, child);
    }
}

const InodeIndex = struct {
    a: Allocator,
    roots: []const []const u8,
    ids: []const ?Id,
    inos: []std.AutoHashMapUnmanaged(u64, void),
    indexed: []bool,
    failed: []bool,

    fn init(a: Allocator, roots: []const []const u8, ids: []const ?Id) InodeIndex {
        const inos = a.alloc(std.AutoHashMapUnmanaged(u64, void), roots.len) catch oom();
        for (inos) |*m| m.* = .empty;
        const indexed = a.alloc(bool, roots.len) catch oom();
        @memset(indexed, false);
        const failed = a.alloc(bool, roots.len) catch oom();
        @memset(failed, false);
        return .{ .a = a, .roots = roots, .ids = ids, .inos = inos, .indexed = indexed, .failed = failed };
    }

    fn deinit(ix: *InodeIndex) void {
        for (ix.inos) |*m| m.deinit(ix.a);
    }

    fn holds(ix: *InodeIndex, i: usize, dev: u64, ino: u64) sys.Error!bool {
        const id = ix.ids[i] orelse return false;
        if (dev != id.dev or ino == 0) return false;
        if (ino == id.ino) return true;
        if (ix.failed[i]) return error.Unexpected;
        if (!ix.indexed[i]) {
            ix.indexed[i] = true;
            indexTree(&ix.inos[i], ix.a, ix.roots[i], id.dev) catch |err| {
                // The partial map still names every inode the walk saw.
                // NameTooLong is the depth cap, not a failure of this
                // inode: an unseen inode is not held. Marking it would
                // report every other file on the device. A path that does
                // not fit in one page is decided by `onTooLong`.
                if (err != error.NameTooLong) {
                    ix.failed[i] = true;
                    return error.Unexpected;
                }
            };
        }
        if (ix.failed[i]) return error.Unexpected;
        return ix.inos[i].contains(ino);
    }
};

const Scan = struct {
    a: Allocator,
    found: []?[]const u8,
    real: []const []const u8,
    held: []const ?Source,
    ids: []const ?Id,
    mounts: []const Mount = &.{},
    ix: ?*InodeIndex = null,

    fn note(s: *Scan, i: usize, comptime f: []const u8, args: anytype) void {
        if (s.found[i] == null) s.found[i] = s.a.print(f, args) catch oom();
    }

    fn bound(s: *const Scan, i: usize, m: Mount) bool {
        const h = s.held[i] orelse return false;
        return std.mem.eql(u8, m.device, h.device) and within(m.root, h.path);
    }

    fn done(s: *const Scan) bool {
        for (s.found) |f| if (f == null) return false;
        return true;
    }

    fn uses(s: *Scan, pid: u64, path: ?[]const u8, what: []const u8) void {
        const p = path orelse return;
        for (s.real, 0..) |r, i| if (within(p, r)) s.note(i, "pid {d} {s}", .{ pid, what });
    }

    fn noteAlias(s: *Scan, ally: Allocator, pid: u64, path: []const u8, what: []const u8) void {
        const src = source(ally, stripDeleted(path), s.mounts) orelse return;
        for (s.held, 0..) |maybe, i| {
            if (s.found[i] != null) continue;
            const h = maybe orelse continue;
            if (std.mem.eql(u8, src.device, h.device) and within(src.path, h.path))
                s.note(i, "pid {d} {s}", .{ pid, what });
        }
    }

    fn noteDevIno(s: *Scan, pid: u64, dev: u64, ino: u64, what: []const u8) void {
        const ix = s.ix orelse return;
        for (s.ids, 0..) |_, i| {
            if (s.found[i] != null) continue;
            if (ix.holds(i, dev, ino)) |yes| {
                if (yes) s.note(i, "pid {d} {s}", .{ pid, what });
            } else |_| s.note(i, "pid {d} {s}", .{ pid, what });
        }
    }

    fn noteOpen(s: *Scan, pid: u64, link: []const u8, what: []const u8) void {
        if (s.done()) return;
        const fd = sys.openat(fsx.cwd, link, .{ .PATH = true }, 0) catch |err| {
            oomIf(err);
            if (!gone(err)) s.noteAll(pid, what);
            return;
        };
        const st = fstatHeld(fd) catch |err| {
            sys.close(fd);
            oomIf(err);
            if (!gone(err)) s.noteAll(pid, what);
            return;
        };
        sys.close(fd);
        s.noteDevIno(pid, st.dev, st.ino, what);
    }

    fn noteMap(s: *Scan, ally: Allocator, pid: u64, line: []const u8) void {
        if (mapped(line)) |raw| {
            const path = unescape(ally, raw);
            s.uses(pid, path, "maps a file in it");
            s.noteAlias(ally, pid, path, "maps a file in it");
        }
        const id = mapDevIno(line) orelse return;
        s.noteDevIno(pid, id.dev, id.ino, "maps a file in it");
    }

    fn noteAll(s: *Scan, pid: u64, what: []const u8) void {
        for (0..s.found.len) |i| s.note(i, "pid {d} {s}", .{ pid, what });
    }

    /// Filled buffer: keep a tree when the prefix starts with its path or its path starts with the prefix.
    fn onFilled(s: *Scan, pid: u64, prefix: []const u8, what: []const u8) void {
        if (overlongErrno()) |e| {
            if (e != .NOENT and e != .SRCH) s.noteAll(pid, what);
            return;
        }
        for (s.real, 0..) |r, i| {
            if (std.mem.startsWith(u8, prefix, r) or std.mem.startsWith(u8, r, prefix))
                s.note(i, "pid {d} {s}", .{ pid, what });
        }
    }

    /// ENAMETOOLONG. A different device may be a mount inside the tree, so that tree is kept. Any error but a missing process or path keeps it too.
    fn onTooLong(s: *Scan, pid: u64, link: []const u8, what: []const u8) void {
        if (overlongErrno()) |e| {
            if (e != .NOENT and e != .SRCH) s.noteAll(pid, what);
            return;
        }
        const dev = linkDevice(link) catch |err| {
            if (!missing(err)) s.noteAll(pid, what);
            return;
        };
        for (s.ids, 0..) |id, i| {
            if (s.found[i] != null) continue;
            const held = id orelse {
                s.note(i, "pid {d} {s}", .{ pid, what });
                continue;
            };
            if (dev != held.dev) {
                s.note(i, "pid {d} {s}", .{ pid, what });
                continue;
            }
            if (inside(held, s.real[i], link)) |yes| {
                if (yes) s.note(i, "pid {d} {s}", .{ pid, what });
            } else |err| if (!missing(err)) s.note(i, "pid {d} {s}", .{ pid, what });
        }
    }

    fn linkUses(s: *Scan, t: Allocator, pid: u64, link: []const u8, what: []const u8, limit: usize) void {
        const got = readlink(t, link, limit);
        if (got.too_long) {
            s.onTooLong(pid, link, what);
            return;
        }
        if (got.failed) {
            s.noteAll(pid, what);
            return;
        }
        if (got.got) |link_path| {
            if (link_path.filled) s.onFilled(pid, link_path.path, what) else {
                s.uses(pid, link_path.path, what);
                s.noteAlias(t, pid, link_path.path, what);
            }
            // A test seam stands in for the overlong check. The inode walk
            // must not mark the tree after that check decided it was gone.
            if (overlongErrno() == null) s.noteOpen(pid, link, what);
        }
    }
};

/// For each tree, the first use of it this node shows, or null. `a` holds
/// the answers; each process is read into an arena on `scratch`, reset
/// before the next.
pub fn users(a: Allocator, scratch: Allocator, trees: []const []const u8) []?[]const u8 {
    return usersLimit(a, scratch, trees, sys.path_max);
}

fn usersLimit(a: Allocator, scratch: Allocator, trees: []const []const u8, limit: usize) []?[]const u8 {
    const found = a.alloc(?[]const u8, trees.len) catch oom();
    @memset(found, null);
    if (trees.len == 0) return found;
    const real = a.alloc([]const u8, trees.len) catch oom();
    for (trees, real, 0..) |t, *r, i| {
        var rb: [sys.path_max]u8 = undefined;
        if (fsx.realpath(fsx.cwd, t, &rb)) |p| {
            r.* = a.dupe(u8, p) catch oom();
        } else |err| {
            oomIf(err);
            r.* = t;
            if (!gone(err)) found[i] = a.dupe(u8, "could not resolve tree") catch oom();
        }
    }
    const own_read = readFile(a, "/proc/self/mountinfo");
    if (own_read.text == null) {
        markAll(found, a, "could not read mountinfo");
        return found;
    }
    const own = own_read.text.?;
    const table = mounts(a, own);
    const held = a.alloc(?Source, trees.len) catch oom();
    for (real, held) |r, *h| h.* = source(a, r, table);
    const ids = a.alloc(?Id, trees.len) catch oom();
    for (real, ids, 0..) |r, *id, i| {
        const got = identify(r);
        id.* = got.id;
        if (got.failed and found[i] == null) found[i] = a.dupe(u8, "could not stat tree") catch oom();
    }
    var ix = InodeIndex.init(a, real, ids);
    defer ix.deinit();
    var scan: Scan = .{ .a = a, .found = found, .real = real, .held = held, .ids = ids, .mounts = table, .ix = &ix };
    for (table) |m| for (real, 0..) |r, i| {
        if (within(m.point, r)) {
            scan.note(i, "{s} is a mount point", .{m.point});
        } else if (scan.bound(i, m)) {
            scan.note(i, "mounted at {s}", .{m.point});
        }
    };
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    seen.put(a, own, {}) catch oom();
    var arena = std.heap.ArenaAllocator.init(scratch);
    defer arena.deinit();
    const listed = numbers(a, "/proc");
    for (listed.values) |pid| {
        if (scan.done()) break;
        _ = arena.reset(.retain_capacity);
        const t = arena.allocator();
        const base = t.print("/proc/{d}/", .{pid}) catch oom();
        const other_read = readFile(t, std.mem.concat(t, u8, &.{ base, "mountinfo" }) catch oom());
        if (other_read.failed) {
            scan.noteAll(pid, "could not read mountinfo");
        } else if (other_read.text) |other| {
            if (!seen.contains(other)) {
                seen.put(a, a.dupe(u8, other) catch oom(), {}) catch oom();
                for (mounts(t, other)) |m| for (0..trees.len) |i| {
                    if (scan.bound(i, m)) scan.note(i, "mounted at {s} in the mount namespace of pid {d}", .{ m.point, pid });
                };
            }
        }
        for (links) |l| scan.linkUses(t, pid, std.mem.concat(t, u8, &.{ base, l.name }) catch oom(), l.what, limit);
        const fds = std.mem.concat(t, u8, &.{ base, "fd" }) catch oom();
        const fd_list = numbers(t, fds);
        for (fd_list.values) |fd| {
            scan.linkUses(t, pid, t.print("{s}/{d}", .{ fds, fd }) catch oom(), "has a file open in it", limit);
        }
        if (fd_list.failed) scan.noteAll(pid, "has a file open in it");
        const maps_read = readFile(t, std.mem.concat(t, u8, &.{ base, "maps" }) catch oom());
        if (maps_read.failed) {
            scan.noteAll(pid, "maps a file in it");
        } else if (maps_read.text) |text| {
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |line| scan.noteMap(t, pid, line);
        }
    }
    if (listed.failed or listed.missing) markAll(found, a, "could not list /proc");
    return found;
}

// ---- who holds a tree -----------------------------------------------------
//
// `holders` answers a different question from `users`: not whether anything
// uses a tree, but which processes do, for several trees at once. It reads
// the same places in /proc and keeps what each process holds, as data;
// `classify` sets that data against the trees, so a test needs no /proc.

/// One path a process holds: its executable, working directory, root
/// directory, an open file or a mapped file.
pub const Held = struct {
    path: []const u8,
    what: []const u8,
    /// The path is the leading part of a longer one, cut at the length the
    /// kernel returned.
    truncated: bool = false,
};

/// What /proc says of one process.
pub const Proc = struct {
    pid: u64,
    /// The real user id.
    uid: u32,
    comm: []const u8,
    /// Seconds since the epoch.
    start: f64,
    held: []const Held,
    /// False when the files of the process could not be read, for a process
    /// of another user, or a path too long to read.
    readable: bool = true,
};

/// A process that holds a path under a tree, with the first such path.
pub const Holder = struct {
    pid: u64,
    uid: u32,
    comm: []const u8,
    start: f64,
    path: []const u8,
    what: []const u8,
};

pub const Classified = struct {
    /// For each tree given, in order, the processes that hold a path under it.
    trees: []const []const Holder,
    /// How many processes could not be read.
    unreadable: usize,
};

fn startsWith(path: []const u8, prefix: []const u8) bool {
    return std.mem.startsWith(u8, path, prefix);
}

/// Whether `held` lies under `tree`. A truncated path counts when it starts
/// with the tree or the tree starts with it.
fn under(held: Held, tree: []const u8) bool {
    if (held.truncated) return startsWith(held.path, tree) or startsWith(tree, held.path);
    return within(held.path, tree);
}

/// The processes of `procs` that hold a path under each of `trees`, one entry
/// for each process and tree, in the order of `procs`. A tree that is another
/// one's prefix is not special: a path under both appears under both.
pub fn classify(a: Allocator, trees: []const []const u8, procs: []const Proc) Classified {
    const out = a.alloc([]const Holder, trees.len) catch oom();
    var unreadable: usize = 0;
    for (procs) |p| if (!p.readable) {
        unreadable += 1;
    };
    for (trees, out) |tree, *slot| {
        var found: std.ArrayList(Holder) = .empty;
        for (procs) |p| {
            for (p.held) |h| if (under(h, tree)) {
                found.append(a, .{ .pid = p.pid, .uid = p.uid, .comm = p.comm, .start = p.start, .path = h.path, .what = h.what }) catch oom();
                break;
            };
        }
        slot.* = found.items;
    }
    return .{ .trees = out, .unreadable = unreadable };
}

/// The pid-independent fields of /proc/PID/stat that holders reads.
pub const StatFields = struct { flags: u64, start_ticks: u64 };

/// `flags` (field 9) and `starttime` (field 22) of a /proc/PID/stat line. The
/// command name, field 2, sits in parentheses and may hold spaces and
/// parentheses, so the fields count from the last closing one.
pub fn parseStat(text: []const u8) ?StatFields {
    const close = std.mem.lastIndexOfScalar(u8, text, ')') orelse return null;
    var it = std.mem.tokenizeScalar(u8, text[close + 1 ..], ' ');
    var index: usize = 0;
    var flags: ?u64 = null;
    while (it.next()) |tok| : (index += 1) {
        const clean = std.mem.trim(u8, tok, "\n");
        if (index == 6) flags = std.fmt.parseInt(u64, clean, 10) catch return null;
        if (index == 19) {
            const ticks = std.fmt.parseInt(u64, clean, 10) catch return null;
            return .{ .flags = flags orelse return null, .start_ticks = ticks };
        }
    }
    return null;
}

/// The Name and the real user id of a /proc/PID/status text.
pub const Status = struct { name: []const u8, uid: u32 };

/// The `Name` and the real user id of a /proc/PID/status text.
pub fn parseStatus(text: []const u8) ?Status {
    var name: ?[]const u8 = null;
    var uid: ?u32 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (startsWith(line, "Name:")) name = std.mem.trim(u8, line["Name:".len..], " \t");
        if (startsWith(line, "Uid:")) {
            var it = std.mem.tokenizeAny(u8, line["Uid:".len..], " \t");
            uid = std.fmt.parseInt(u32, it.next() orelse return null, 10) catch return null;
        }
    }
    return .{ .name = name orelse return null, .uid = uid orelse return null };
}

/// The boot time in seconds since the epoch from the text of /proc/stat.
pub fn bootTime(text: []const u8) ?f64 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!startsWith(line, "btime ")) continue;
        const n = std.fmt.parseInt(u64, std.mem.trim(u8, line["btime ".len..], " \t"), 10) catch return null;
        return @floatFromInt(n);
    }
    return null;
}

/// The clock tick of the times in /proc/PID/stat: the kernel's USER_HZ, which
/// is 100 on every architecture this program supports.
const user_hz = 100.0;

/// The kernel marks its own threads with this flag in /proc/PID/stat.
const pf_kthread = 0x00200000;

const Fetched = union(enum) { ok: []const u8, denied, gone, failed };

fn fetch(a: Allocator, path: []const u8) Fetched {
    const fd = sys.openat(fsx.cwd, path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) catch |err| return switch (err) {
        error.AccessDenied => .denied,
        error.NotFound, error.NoProcess => .gone,
        else => .failed,
    };
    defer sys.close(fd);
    const bytes = fsx.readAll(a, fd, 1 << 30) catch |err| switch (err) {
        error.AccessDenied => return .denied,
        error.NoProcess, error.NotFound => return .gone,
        error.OutOfMemory => oom(),
        else => return .failed,
    };
    return .{ .ok = bytes };
}

fn underAny(trees: []const []const u8, held: Held) bool {
    for (trees) |t| if (under(held, t)) return true;
    return false;
}

const Collect = struct {
    a: Allocator,
    trees: []const []const u8,
    mounts: []const Mount = &.{},
    ix: ?*InodeIndex = null,
    held: std.ArrayList(Held) = .empty,
    readable: bool = true,

    fn holdsTree(c: *const Collect, tree: []const u8) bool {
        for (c.held.items) |h| if (under(h, tree)) return true;
        return false;
    }

    fn store(c: *Collect, path: []const u8, what: []const u8, truncated: bool) void {
        for (c.held.items) |x| if (std.mem.eql(u8, x.path, path) and x.truncated == truncated) return;
        c.held.append(c.a, .{ .path = c.a.dupe(u8, path) catch oom(), .what = what, .truncated = truncated }) catch oom();
    }

    fn add(c: *Collect, path: []const u8, what: []const u8, truncated: bool) void {
        const h: Held = .{ .path = path, .what = what, .truncated = truncated };
        if (!underAny(c.trees, h)) return;
        c.store(path, what, truncated);
    }

    fn addAlias(c: *Collect, ally: Allocator, raw: []const u8, what: []const u8) void {
        const src = source(ally, stripDeleted(raw), c.mounts) orelse return;
        for (c.trees) |tree| {
            if (c.holdsTree(tree)) continue;
            const held = source(ally, tree, c.mounts) orelse continue;
            if (!std.mem.eql(u8, src.device, held.device) or !within(src.path, held.path)) continue;
            if (under(.{ .path = src.path, .what = what, .truncated = false }, tree)) c.store(src.path, what, false) else c.store(tree, what, false);
        }
    }

    fn addDevIno(c: *Collect, dev: u64, ino: u64, what: []const u8) void {
        const ix = c.ix orelse return;
        for (c.trees, 0..) |tree, i| {
            if (c.holdsTree(tree)) continue;
            if (ix.holds(i, dev, ino)) |yes| {
                if (yes) c.store(tree, what, false);
            } else |_| c.readable = false;
        }
    }

    fn addOpen(c: *Collect, proc_link: []const u8, what: []const u8) void {
        const fd = sys.openat(fsx.cwd, proc_link, .{ .PATH = true }, 0) catch |err| {
            oomIf(err);
            if (!gone(err)) c.readable = false;
            return;
        };
        const st = fstatHeld(fd) catch |err| {
            sys.close(fd);
            oomIf(err);
            if (!gone(err)) c.readable = false;
            return;
        };
        sys.close(fd);
        c.addDevIno(st.dev, st.ino, what);
    }

    fn link(c: *Collect, t: Allocator, path: []const u8, what: []const u8, limit: usize) void {
        const got = readlink(t, path, limit);
        if (got.too_long) {
            c.readable = false;
            c.addOpen(path, what);
            return;
        }
        if (got.failed) {
            c.readable = false;
            return;
        }
        if (got.got) |l| {
            c.add(l.path, what, l.filled);
            if (!l.filled) c.addAlias(t, l.path, what);
            c.addOpen(path, what);
        }
    }
};

/// Every process of this node's /proc, with the paths of it that lie under
/// one of `trees`. `a` holds the answer; each process is read into an arena
/// on `scratch`, reset before the next. A kernel thread and a process that
/// exits during the scan are left out.
pub fn readProcs(a: Allocator, scratch: Allocator, trees: []const []const u8) []const Proc {
    return readProcsLimit(a, scratch, trees, sys.path_max);
}

fn readProcsLimit(a: Allocator, scratch: Allocator, trees: []const []const u8, limit: usize) []const Proc {
    var out: std.ArrayList(Proc) = .empty;
    var arena = std.heap.ArenaAllocator.init(scratch);
    defer arena.deinit();
    const boot: f64 = switch (fetch(a, "/proc/stat")) {
        .ok => |text| bootTime(text) orelse 0,
        else => 0,
    };
    const own_read = readFile(a, "/proc/self/mountinfo");
    const table: []const Mount = if (own_read.text) |text| mounts(a, text) else &.{};
    const ids = a.alloc(?Id, trees.len) catch oom();
    var stat_failed = false;
    for (trees, ids) |tree, *slot| {
        const got = identify(tree);
        slot.* = got.id;
        if (got.failed) stat_failed = true;
    }
    var ix = InodeIndex.init(a, trees, ids);
    defer ix.deinit();
    const listed = numbers(a, "/proc");
    for (listed.values) |pid| {
        _ = arena.reset(.retain_capacity);
        const t = arena.allocator();
        const base = t.print("/proc/{d}/", .{pid}) catch oom();
        const stat_text = switch (fetch(t, std.mem.concat(t, u8, &.{ base, "stat" }) catch oom())) {
            .ok => |x| x,
            else => continue,
        };
        const stat = parseStat(stat_text) orelse continue;
        if (stat.flags & pf_kthread != 0) continue;
        const status_text = switch (fetch(t, std.mem.concat(t, u8, &.{ base, "status" }) catch oom())) {
            .ok => |x| x,
            else => continue,
        };
        const status = parseStatus(status_text) orelse continue;
        var c: Collect = .{ .a = a, .trees = trees, .mounts = table, .ix = &ix };
        const maps = fetch(t, std.mem.concat(t, u8, &.{ base, "maps" }) catch oom());
        switch (maps) {
            .gone => continue,
            .denied, .failed => c.readable = false,
            .ok => |text| {
                var lines = std.mem.splitScalar(u8, text, '\n');
                while (lines.next()) |line| {
                    if (mapped(line)) |raw| {
                        const path = unescape(t, raw);
                        c.add(path, "mapped file", false);
                        c.addAlias(t, path, "mapped file");
                    }
                    if (mapDevIno(line)) |id| c.addDevIno(id.dev, id.ino, "mapped file");
                }
            },
        }
        if (c.readable) {
            for (links) |l| c.link(t, std.mem.concat(t, u8, &.{ base, l.name }) catch oom(), l.label, limit);
            const fds = std.mem.concat(t, u8, &.{ base, "fd" }) catch oom();
            const fd_list = numbers(t, fds);
            for (fd_list.values) |fd| c.link(t, t.print("{s}/{d}", .{ fds, fd }) catch oom(), "open file", limit);
            if (fd_list.failed) c.readable = false;
        }
        out.append(a, .{
            .pid = pid,
            .uid = status.uid,
            .comm = a.dupe(u8, status.name) catch oom(),
            .start = boot + @as(f64, @floatFromInt(stat.start_ticks)) / user_hz,
            .held = c.held.items,
            .readable = c.readable,
        }) catch oom();
    }
    if (listed.failed or listed.missing or stat_failed) {
        out.append(a, .{
            .pid = 0,
            .uid = 0,
            .comm = "",
            .start = 0,
            .held = &.{},
            .readable = false,
        }) catch oom();
    }
    return out.items;
}

/// For each of `trees`, the processes on this node that hold a path under it,
/// and how many processes could not be read. A tree is looked up by its real
/// path, as `users` does; one that no longer exists is looked up as given.
pub fn holders(a: Allocator, scratch: Allocator, trees: []const []const u8) Classified {
    const real = a.alloc([]const u8, trees.len) catch oom();
    var unresolved: usize = 0;
    for (trees, real) |t, *r| {
        var rb: [sys.path_max]u8 = undefined;
        if (fsx.realpath(fsx.cwd, t, &rb)) |p| {
            r.* = a.dupe(u8, p) catch oom();
        } else |err| {
            oomIf(err);
            r.* = t;
            if (!gone(err)) unresolved += 1;
        }
    }
    var out = classify(a, real, readProcs(a, scratch, real));
    out.unreadable += unresolved;
    return out;
}

/// The real path of `tree`, or `tree` as given when it no longer resolves.
pub fn realTree(a: Allocator, tree: []const u8) []const u8 {
    var rb: [sys.path_max]u8 = undefined;
    return if (fsx.realpath(fsx.cwd, tree, &rb)) |p| a.dupe(u8, p) catch oom() else |_| tree;
}

const dirent_name_at = @offsetOf(linux.dirent64, "name");

fn putDirent(buf: []u8, at: usize, ino: u64, kind: u8, name: []const u8) usize {
    const reclen = dirent_name_at + name.len + 1;
    const ent: *align(1) linux.dirent64 = @ptrCast(buf[at..].ptr);
    ent.ino = ino;
    ent.off = 0;
    ent.reclen = @intCast(reclen);
    ent.type = kind;
    const start = at + dirent_name_at;
    @memcpy(buf[start..][0..name.len], name);
    buf[start + name.len] = 0;
    return at + reclen;
}

test "two directory records yield the name inside each one" {
    var buf: [128]u8 align(8) = undefined;
    @memset(&buf, 0xff);
    const second = putDirent(&buf, 0, 11, linux.DT.DIR, "ab");
    const end = putDirent(&buf, second, 22, linux.DT.REG, "cdef");
    const first = try direntAt(&buf, 0, end);
    try std.testing.expectEqualStrings("ab", first.name);
    try std.testing.expectEqual(@as(u64, 11), first.ino);
    try std.testing.expectEqual(@as(u8, linux.DT.DIR), first.type);
    try std.testing.expectEqual(second, first.next);
    const next = try direntAt(&buf, first.next, end);
    try std.testing.expectEqualStrings("cdef", next.name);
    try std.testing.expectEqual(@as(u64, 22), next.ino);
    try std.testing.expectEqual(@as(u8, linux.DT.REG), next.type);
    try std.testing.expectEqual(end, next.next);
}

test "a directory name stops at the first NUL inside its record" {
    var buf: [128]u8 align(8) = undefined;
    @memset(&buf, 0xff);
    const end = putDirent(&buf, 0, 5, linux.DT.REG, "ab");
    const ent: *align(1) linux.dirent64 = @ptrCast(&buf);
    const reclen = end + 2;
    ent.reclen = @intCast(reclen);
    buf[end] = 'Z';
    buf[end + 1] = 'Z';
    buf[reclen] = 'Q';
    buf[reclen + 1] = 0;
    const rec = try direntAt(&buf, 0, reclen);
    try std.testing.expectEqualStrings("ab", rec.name);
    try std.testing.expect(@intFromPtr(rec.name.ptr) + rec.name.len <= @intFromPtr(&buf) + reclen);
}

test "a directory name with no NUL before the end of its record is an error" {
    var buf: [64]u8 align(8) = undefined;
    @memset(&buf, 'x');
    const reclen: usize = dirent_name_at + 4;
    const ent: *align(1) linux.dirent64 = @ptrCast(&buf);
    ent.ino = 9;
    ent.off = 0;
    ent.reclen = @intCast(reclen);
    ent.type = linux.DT.REG;
    @memcpy(buf[dirent_name_at..][0..4], "abcd");
    buf[reclen] = 'e';
    buf[reclen + 1] = 'f';
    buf[reclen + 2] = 0;
    const name_ptr: [*:0]const u8 = @ptrCast(buf[dirent_name_at..].ptr);
    const spanned = std.mem.span(name_ptr);
    try std.testing.expect(spanned.len > 4);
    try std.testing.expect(dirent_name_at + spanned.len > reclen);
    try std.testing.expectError(error.Unexpected, direntAt(&buf, 0, reclen));
}

test "a zero length on the second directory record is an error" {
    var buf: [128]u8 align(8) = undefined;
    @memset(&buf, 0);
    const next = putDirent(&buf, 0, 1, linux.DT.REG, "a");
    const ent: *align(1) linux.dirent64 = @ptrCast(buf[next..].ptr);
    ent.ino = 2;
    ent.off = 0;
    ent.reclen = 0;
    ent.type = linux.DT.DIR;
    const n = next + dirent_name_at;
    const first = try direntAt(&buf, 0, n);
    try std.testing.expectEqualStrings("a", first.name);
    try std.testing.expectEqual(next, first.next);
    try std.testing.expectError(error.Unexpected, direntAt(&buf, next, n));
}

test "a directory record whose length runs past the buffer is an error" {
    var buf: [64]u8 align(8) = undefined;
    @memset(&buf, 0);
    const reclen = putDirent(&buf, 0, 4, linux.DT.DIR, "ab");
    try std.testing.expectError(error.Unexpected, direntAt(&buf, 0, reclen - 1));
    try std.testing.expectError(error.Unexpected, direntAt(&buf, 0, 4));
}

test "a directory record with no room for a NUL is an error" {
    var buf: [64]u8 align(8) = undefined;
    @memset(&buf, 0);
    const ent: *align(1) linux.dirent64 = @ptrCast(&buf);
    ent.ino = 1;
    ent.off = 0;
    ent.reclen = @intCast(dirent_name_at);
    ent.type = linux.DT.REG;
    try std.testing.expectError(error.Unexpected, direntAt(&buf, 0, buf.len));
}

fn putU64(buf: []u8, at: usize, v: u64) void {
    var x = v;
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        buf[at + i] = @truncate(x);
        x >>= 8;
    }
}

fn putU16(buf: []u8, at: usize, v: u16) void {
    buf[at] = @truncate(v);
    buf[at + 1] = @truncate(v >> 8);
}

fn putHeader(buf: []u8, at: usize, ino: u64, reclen: u16, typ: u8) void {
    putU64(buf, at, ino);
    putU64(buf, at + 8, 0);
    putU16(buf, at + 16, reclen);
    buf[at + 18] = typ;
}

test "a getdents64 record that ends on the last buffer byte keeps its name" {
    var buf: [96]u8 = undefined;
    @memset(&buf, 0xff);
    const n: usize = 32;
    putHeader(&buf, 0, 9, @intCast(n), linux.DT.REG);
    buf[19] = 'f';
    buf[20] = 'i';
    buf[21] = 't';
    buf[22] = 0;
    const got = try direntAt(&buf, 0, n);
    try std.testing.expectEqualStrings("fit", got.name);
    try std.testing.expectEqual(n, got.next);
    try std.testing.expectEqual(@as(u64, 9), got.ino);
    try std.testing.expectEqual(@as(u8, linux.DT.REG), got.type);
}

test "a getdents64 record shorter than its name field is an error" {
    var buf: [96]u8 = undefined;
    @memset(&buf, 0x22);
    buf[buf.len - 1] = 0;
    const n: usize = 40;
    putHeader(&buf, 0, 11, 8, linux.DT.REG);
    buf[19] = 'O';
    buf[20] = 'U';
    buf[21] = 'T';
    buf[22] = 0;
    try std.testing.expectError(error.Unexpected, direntAt(&buf, 0, n));
}

test "a directory header that does not fit in the remaining bytes is an error" {
    var buf: [64]u8 = undefined;
    @memset(&buf, 0);
    putHeader(&buf, 0, 3, 24, linux.DT.REG);
    buf[19] = 'h';
    buf[20] = 'i';
    buf[21] = 0;
    try std.testing.expectError(error.Unexpected, direntAt(&buf, 0, 4));
    try std.testing.expectError(error.Unexpected, direntAt(&buf, 0, 18));
}

test "a later directory record whose length runs past the filled bytes is an error" {
    var buf: [128]u8 align(8) = undefined;
    @memset(&buf, 0xff);
    const off = putDirent(&buf, 0, 1, linux.DT.DIR, "ab");
    const remain: usize = 24;
    const n = off + remain;
    const reclen: u16 = 40;
    const ent: *align(1) linux.dirent64 = @ptrCast(buf[off..].ptr);
    ent.ino = 2;
    ent.off = 0;
    ent.reclen = reclen;
    ent.type = linux.DT.REG;
    buf[off + dirent_name_at] = 'z';
    buf[off + dirent_name_at + 1] = 0;
    try std.testing.expect(off > 0);
    try std.testing.expect(remain >= dirent_name_at);
    try std.testing.expect(reclen > remain);
    try std.testing.expect(reclen <= n);
    const first = try direntAt(&buf, 0, n);
    try std.testing.expectEqualStrings("ab", first.name);
    try std.testing.expectError(error.Unexpected, direntAt(&buf, off, n));
}

test "a directory record with no NUL inside it is an error when a NUL follows the record" {
    var buf: [64]u8 align(8) = undefined;
    @memset(&buf, 'x');
    const reclen: usize = dirent_name_at + 4;
    const ent: *align(1) linux.dirent64 = @ptrCast(&buf);
    ent.ino = 9;
    ent.off = 0;
    ent.reclen = @intCast(reclen);
    ent.type = linux.DT.REG;
    @memcpy(buf[dirent_name_at..][0..4], "abcd");
    buf[reclen] = 0;
    try std.testing.expectError(error.Unexpected, direntAt(&buf, 0, reclen + 1));
}

test "a filled length past the allocation is an error" {
    var buf: [64]u8 align(8) = undefined;
    @memset(&buf, 0);
    _ = putDirent(&buf, 0, 1, linux.DT.REG, "ok");
    try std.testing.expectError(error.Unexpected, direntAt(&buf, 0, buf.len + 8));
}

test "a record offset past the filled bytes is an error" {
    var buf: [64]u8 align(8) = undefined;
    @memset(&buf, 0);
    try std.testing.expectError(error.Unexpected, direntAt(&buf, 40, 10));
}

test "a directory tail shorter than the header at a page end is an error" {
    const page_len = std.heap.pageSize();
    const map = try std.posix.mmap(null, 2 * page_len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    defer std.posix.munmap(map);
    _ = try sys.call(linux.mprotect, .{ map[page_len..].ptr, page_len, linux.PROT{} });
    const page = map[0..page_len];
    @memset(page, 0xaa);
    // Read through a volatile pointer: with a known tail length, ReleaseSafe
    // folds the length checks and drops the load that should hit the guard page.
    var tail_len: usize = 10;
    const tail = page.len - @as(*volatile usize, &tail_len).*;
    const start = tail - (dirent_name_at + 5);
    try std.testing.expectEqual(tail, putDirent(page, start, 3, linux.DT.REG, "abcd"));
    const rec = try direntAt(page, start, page.len);
    try std.testing.expectEqualStrings("abcd", rec.name);
    try std.testing.expectEqual(tail, rec.next);
    try std.testing.expectError(error.Unexpected, direntAt(page, tail, page.len));
}

fn statxOf(mask: linux.STATX, mode: u16) linux.Statx {
    var x = std.mem.zeroes(linux.Statx);
    x.mask = mask;
    x.mode = mode;
    x.ino = 7;
    x.dev_major = 8;
    x.dev_minor = 3;
    return x;
}

test "a statx mask without the type or the inode is an error" {
    const mode: u16 = @intCast(fsx.S.IFDIR | 0o755);
    try std.testing.expectError(error.Unexpected, heldStat(statxOf(.{ .INO = true, .MODE = true, .SIZE = true }, mode)));
    try std.testing.expectError(error.Unexpected, heldStat(statxOf(.{ .TYPE = true, .MODE = true, .SIZE = true }, mode)));
    const st = try heldStat(statxOf(.{ .TYPE = true, .INO = true, .MODE = true, .SIZE = true, .MNT_ID = true }, mode));
    try std.testing.expectEqual(@as(u64, 8) << 32 | 3, st.dev);
    try std.testing.expectEqual(@as(u64, 7), st.ino);
    try std.testing.expect(st.directory);
    try std.testing.expect(!st.link);
}

test "mountinfo fields are unescaped and a tree's path on its device follows the mount that holds it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const table = mounts(a,
        \\22 1 8:1 / / rw - ext4 /dev/sda1 rw
        \\40 22 0:52 /data /apps rw - nfs4 server:/export rw
        \\41 22 0:52 /data/software/my\040tree /mnt/a\134b rw - nfs4 server:/export rw
        \\short line
        \\
    );
    try std.testing.expectEqual(@as(usize, 3), table.len);
    try std.testing.expectEqualStrings("/data/software/my tree", table[2].root);
    try std.testing.expectEqualStrings("/mnt/a\\b", table[2].point);
    const held = source(a, "/apps/software/my tree", table).?;
    try std.testing.expectEqualStrings("0:52", held.device);
    try std.testing.expectEqualStrings("/data/software/my tree", held.path);
    try std.testing.expectEqualStrings("/data", source(a, "/apps", table).?.path);
    const outside = source(a, "/appsx", table).?;
    try std.testing.expectEqualStrings("8:1", outside.device);
    try std.testing.expectEqualStrings("/appsx", outside.path);
    try std.testing.expectEqualStrings("/etc", source(a, "/etc", table).?.path);
    try std.testing.expect(source(a, "/etc", &.{}) == null);
    try std.testing.expect(within("/apps/x", "/apps") and within("/apps", "/apps") and !within("/appsx", "/apps") and within("/a", "/"));
}

test "a maps line names the file after its first five fields" {
    try std.testing.expectEqualStrings("/lib/libz.so.1 (deleted)", mapped("7f00-7f01 r--p 00000000 08:01 1234    /lib/libz.so.1 (deleted)").?);
    try std.testing.expectEqualStrings("[heap]", mapped("5600-5601 rw-p 00000000 00:00 0  [heap]").?);
    try std.testing.expect(mapped("7f00-7f01 r--p 00000000 00:00 0   ") == null);
    try std.testing.expect(mapped("") == null);
}

fn childFail(code: u8) noreturn {
    linux.exit_group(code);
}

fn childWrite(fd: linux.fd_t, bytes: []const u8) void {
    sys.writeAll(fd, bytes) catch childFail(1);
}

fn descendLong(root: [*:0]const u8) void {
    if (linux.errno(linux.chdir(root)) != .SUCCESS) childFail(2);
    var name: [181:0]u8 = undefined;
    @memset(name[0..180], 'd');
    name[180] = 0;
    var k: usize = 0;
    while (k < 25) : (k += 1) {
        if (linux.errno(linux.mkdirat(linux.AT.FDCWD, &name, 0o755)) != .SUCCESS) childFail(2);
        if (linux.errno(linux.chdir(&name)) != .SUCCESS) childFail(2);
    }
    if (!procPathTooLong("/proc/self/cwd")) childFail(2);
}

fn procPathTooLong(path: [*:0]const u8) bool {
    var storage: [sys.path_max]u8 = undefined;
    const n = linux.readlinkat(linux.AT.FDCWD, path, &storage, storage.len);
    const e = linux.errno(n);
    if (e == .NAMETOOLONG) return true;
    return e == .SUCCESS and n >= storage.len;
}

fn linkTooLong(fd: linux.fd_t) bool {
    var buf: [sys.path_max:0]u8 = undefined;
    var tmp: [64]u8 = undefined;
    const text = std.fmt.bufPrint(&tmp, "/proc/self/fd/{d}", .{fd}) catch return false;
    const path = sys.z(&buf, text) catch return false;
    return procPathTooLong(path.ptr);
}

fn sleepForever() noreturn {
    while (true) {
        var req: linux.timespec = .{ .sec = 60, .nsec = 0 };
        _ = linux.nanosleep(&req, null);
    }
}

/// Asks the kernel to send `SIGKILL` to this process when `parent` dies.
/// Exits with status 1 when that call fails or when `parent` is already gone.
fn dieWithParent(parent: linux.pid_t) void {
    const rc = linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @intCast(@backingInt(linux.SIG.KILL)), 0, 0, 0);
    if (linux.errno(rc) != .SUCCESS) childFail(1);
    if (linux.getppid() != parent) childFail(1);
}

/// The working directory is inside the tree and too long for readlink(2).
/// A shell's `cd` refuses that path, so this child descends in Zig.
/// It writes "ready" and waits.
fn holdLongCwd(tree: [*:0]const u8, parent: linux.pid_t, wr: linux.fd_t, rd: linux.fd_t) noreturn {
    dieWithParent(parent);
    _ = linux.dup2(wr, 1);
    _ = linux.close(wr);
    _ = linux.close(rd);
    descendLong(tree);
    childWrite(1, "ready\n");
    sleepForever();
}

/// Opens a regular file under the first tree and execs a copy of the binary
/// `src` under the second, both longer than one page, then leaves the working
/// directory at `/`. It writes "ready" before the exec, and the binary writes
/// "exec\n" once it runs.
fn holdLongFile(file_tree: [*:0]const u8, exe_tree: [*:0]const u8, src: linux.fd_t, parent: linux.pid_t, wr: linux.fd_t, rd: linux.fd_t) noreturn {
    dieWithParent(parent);
    _ = linux.dup2(wr, 1);
    _ = linux.close(wr);
    _ = linux.close(rd);
    descendLong(file_tree);
    const held = linux.openat(linux.AT.FDCWD, "held", .{ .ACCMODE = .RDWR, .CREAT = true }, 0o644);
    if (linux.errno(held) != .SUCCESS) childFail(3);
    const fd: linux.fd_t = @intCast(held);
    childWrite(fd, "x");
    descendLong(exe_tree);
    const dst = linux.openat(linux.AT.FDCWD, "heldbin", .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o755);
    if (linux.errno(dst) != .SUCCESS) childFail(3);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = linux.read(src, &buf, buf.len);
        if (linux.errno(n) == .INTR) continue;
        if (linux.errno(n) != .SUCCESS) childFail(3);
        if (n == 0) break;
        childWrite(@intCast(dst), buf[0..n]);
    }
    _ = linux.close(src);
    if (linux.errno(linux.fchmod(@intCast(dst), 0o755)) != .SUCCESS) childFail(3);
    _ = linux.close(@intCast(dst));
    const binfd = linux.openat(linux.AT.FDCWD, "heldbin", .{ .PATH = true, .CLOEXEC = true }, 0);
    if (linux.errno(binfd) != .SUCCESS) childFail(3);
    if (linux.errno(linux.chdir("/")) != .SUCCESS) childFail(4);
    if (!linkTooLong(fd)) childFail(3);
    var cwd_buf: [8]u8 = undefined;
    const cwd_n = linux.readlinkat(linux.AT.FDCWD, "/proc/self/cwd", &cwd_buf, cwd_buf.len);
    if (linux.errno(cwd_n) != .SUCCESS or cwd_n != 1 or cwd_buf[0] != '/') childFail(4);
    childWrite(1, "ready\n");
    const argv = [_:null]?[*:0]const u8{ "heldbin", "hold" };
    const envp = [_:null]?[*:0]const u8{"PATH=/usr/bin:/bin"};
    // EMPTY_PATH runs the O_PATH file. The real path is longer than PATH_MAX.
    _ = linux.execveat(@intCast(binfd), "", &argv, &envp, .{ .SYMLINK_NOFOLLOW = false, .EMPTY_PATH = true });
    childFail(127);
}

fn procLinkTooLong(pid: linux.pid_t, what: []const u8) bool {
    var path_buf: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/proc/{d}/{s}", .{ pid, what }) catch return false;
    var zb: [sys.path_max:0]u8 = undefined;
    var storage: [8]u8 = undefined;
    const z = sys.z(&zb, path) catch return false;
    _ = sys.call(linux.readlinkat, .{ linux.AT.FDCWD, z.ptr, &storage, storage.len }) catch |err| switch (err) {
        error.NameTooLong => return true,
        else => return false,
    };
    return false;
}

/// Waits for and takes the lock that lets one in-use test at a time run
/// across all test processes. `users` reads every process on this node and
/// keeps every tree for an overlong path on another device or deeper than
/// `path_max` components, so a holder of one test would mark the trees of
/// another. The lock is on `/tmp`, where these tests make their trees.
fn lockScans() !linux.fd_t {
    const fd = try sys.openat(fsx.cwd, "/tmp", .{ .DIRECTORY = true }, 0);
    errdefer sys.close(fd);
    try common.state.lockExclusive(fd, null);
    return fd;
}

/// Releases the lock of `lockScans`, also when a child still has the descriptor.
fn unlockScans(fd: linux.fd_t) void {
    _ = linux.flock(fd, std.posix.LOCK.UN);
    sys.close(fd);
}

test "a working directory longer than one memory page still marks its tree in use" {
    const scans = try lockScans();
    defer unlockScans(scans);
    const gpa = std.testing.allocator;
    const tree = try fsx.mkdtemp(gpa, "/tmp", "inuse-long-");
    const other = try fsx.mkdtemp(gpa, "/tmp", "inuse-free-");
    var child: linux.pid_t = 0;
    defer {
        if (child > 0) {
            _ = linux.kill(child, .KILL);
            var st: i32 = 0;
            _ = sys.call(linux.waitpid, .{ child, &st, @as(u32, 0) }) catch {};
        }
        fsx.deleteTree(gpa, fsx.cwd, tree) catch {};
        fsx.deleteTree(gpa, fsx.cwd, other) catch {};
        gpa.free(tree);
        gpa.free(other);
    }
    var ends: [2]linux.fd_t = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&ends, .{ .CLOEXEC = true })));
    defer sys.close(ends[0]);
    defer sys.close(ends[1]);
    var tree_z: [sys.path_max:0]u8 = undefined;
    const parent = linux.getpid();
    const raw = linux.fork();
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(raw));
    if (raw == 0) holdLongCwd((try sys.z(&tree_z, tree)).ptr, parent, ends[1], ends[0]);
    child = @intCast(raw);
    sys.close(ends[1]);
    ends[1] = -1;
    var got: [6]u8 = undefined;
    var n: usize = 0;
    while (n < got.len) {
        const k = try sys.read(ends[0], got[n..]);
        if (k == 0) return error.TestUnexpectedResult;
        n += k;
    }
    try std.testing.expectEqualStrings("ready\n", &got);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const found = users(arena.allocator(), arena.allocator(), &.{ tree, other });
    const why = found[0] orelse return error.TestExpectedEqual;
    try std.testing.expect(std.mem.indexOf(u8, why, "working directory") != null);
    try std.testing.expect(found[1] == null);
}

test "an open file and an executable longer than one memory page still mark their trees in use" {
    const scans = try lockScans();
    defer unlockScans(scans);
    const gpa = std.testing.allocator;
    const file_tree = try fsx.mkdtemp(gpa, "/tmp", "inuse-held-");
    const exe_tree = try fsx.mkdtemp(gpa, "/tmp", "inuse-exe-");
    const other = try fsx.mkdtemp(gpa, "/tmp", "inuse-none-");
    var child: linux.pid_t = 0;
    defer {
        if (child > 0) {
            _ = linux.kill(child, .KILL);
            var st: i32 = 0;
            _ = sys.call(linux.waitpid, .{ child, &st, @as(u32, 0) }) catch {};
        }
        fsx.deleteTree(gpa, fsx.cwd, file_tree) catch {};
        fsx.deleteTree(gpa, fsx.cwd, exe_tree) catch {};
        fsx.deleteTree(gpa, fsx.cwd, other) catch {};
        gpa.free(file_tree);
        gpa.free(exe_tree);
        gpa.free(other);
    }
    var ends: [2]linux.fd_t = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&ends, .{ .CLOEXEC = true })));
    defer sys.close(ends[0]);
    defer sys.close(ends[1]);
    var file_z: [sys.path_max:0]u8 = undefined;
    var exe_z: [sys.path_max:0]u8 = undefined;
    // The host's sleep may exit when its own path is too long.
    const program = try sys.openat(fsx.cwd, @import("build_options").builders_child, .{ .ACCMODE = .RDONLY }, 0);
    defer sys.close(program);
    const parent = linux.getpid();
    const raw = linux.fork();
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(raw));
    if (raw == 0) holdLongFile((try sys.z(&file_z, file_tree)).ptr, (try sys.z(&exe_z, exe_tree)).ptr, program, parent, ends[1], ends[0]);
    child = @intCast(raw);
    sys.close(ends[1]);
    ends[1] = -1;
    var got: [6]u8 = undefined;
    var n: usize = 0;
    while (n < got.len) {
        const k = try sys.read(ends[0], got[n..]);
        if (k == 0) return error.TestUnexpectedResult;
        n += k;
    }
    try std.testing.expectEqualStrings("ready\n", &got);
    // The working directory is already `/`. The binary reports once it runs,
    // so the scan is not looking at the process before exec.
    var started: [5]u8 = undefined;
    n = 0;
    while (n < started.len) {
        const k = try sys.read(ends[0], started[n..]);
        if (k == 0) return error.TestUnexpectedResult;
        n += k;
    }
    try std.testing.expectEqualStrings("exec\n", &started);
    try std.testing.expect(procLinkTooLong(child, "exe"));
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const found = users(arena.allocator(), arena.allocator(), &.{ file_tree, exe_tree, other });
    var status: i32 = 0;
    if (try sys.call(linux.waitpid, .{ child, &status, linux.W.NOHANG }) != 0) {
        child = 0;
        return error.TestUnexpectedResult;
    }
    const file_why = found[0] orelse return error.TestExpectedEqual;
    try std.testing.expect(std.mem.indexOf(u8, file_why, "has a file open in it") != null);
    const exe_why = found[1] orelse return error.TestExpectedEqual;
    try std.testing.expect(std.mem.indexOf(u8, exe_why, "runs a program in it") != null);
    try std.testing.expect(found[2] == null);
}

test "a truncated path to an open file marks that tree and leaves another unused" {
    const scans = try lockScans();
    defer unlockScans(scans);
    const gpa = std.testing.allocator;
    const tree = try fsx.mkdtemp(gpa, "/tmp", "inuse-file-");
    const other = try fsx.mkdtemp(gpa, "/tmp", "inuse-idle-");
    var leaf: [180]u8 = undefined;
    @memset(&leaf, 'f');
    const file = std.fmt.allocPrint(gpa, "{s}/{s}", .{ tree, &leaf }) catch oom();
    var opened: ?linux.fd_t = null;
    defer {
        if (opened) |fd| sys.close(fd);
        fsx.deleteTree(gpa, fsx.cwd, tree) catch {};
        fsx.deleteTree(gpa, fsx.cwd, other) catch {};
        gpa.free(file);
        gpa.free(tree);
        gpa.free(other);
    }
    opened = try sys.openat(fsx.cwd, file, .{ .ACCMODE = .RDONLY, .CREAT = true, .EXCL = true }, 0o644);
    // Shorter than the file, longer than the tree: readlink fills this
    // buffer and the bytes still begin with the tree.
    const limit: usize = 64;
    try std.testing.expect(tree.len < limit and file.len > limit);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const found = usersLimit(arena.allocator(), arena.allocator(), &.{ tree, other }, limit);
    const why = found[0] orelse return error.TestExpectedEqual;
    try std.testing.expect(std.mem.indexOf(u8, why, "has a file open in it") != null);
    try std.testing.expect(found[1] == null);
}

fn xdevDenied(e: linux.E) bool {
    return e == .PERM or e == .ACCES;
}

fn xdevGiveUp(e: linux.E, code: u8) noreturn {
    if (xdevDenied(e) or (code == 2 and e == .NOSPC)) childFail(77);
    childFail(code);
}

fn xdevWriteId(path: [*:0]const u8, text: []const u8) void {
    const rc = linux.openat(linux.AT.FDCWD, path, .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
    const e = linux.errno(rc);
    if (e != .SUCCESS) childFail(if (xdevDenied(e)) 77 else 8);
    const fd: linux.fd_t = @intCast(rc);
    var rest = text;
    while (rest.len > 0) {
        const n = linux.write(fd, rest.ptr, rest.len);
        const we = linux.errno(n);
        if (we == .INTR) continue;
        if (we != .SUCCESS) childFail(if (xdevDenied(we)) 77 else 8);
        rest = rest[n..];
    }
    _ = linux.close(fd);
}

/// Private tmpfs on `mnt`, then an open file longer than one page. The working directory is `/`.
/// A refused user or mount namespace exits 77 before "ready": EPERM or EACCES
/// from unshare, setgroups, uid_map, gid_map, or mount, and ENOSPC from
/// unshare of a user namespace when that limit is zero. Any other setup
/// error keeps its own status.
fn holdXdev(mnt: [*:0]const u8, uid: [*:0]const u8, gid: [*:0]const u8, parent: linux.pid_t, wr: linux.fd_t, rd: linux.fd_t) noreturn {
    dieWithParent(parent);
    _ = linux.dup2(wr, 1);
    _ = linux.close(wr);
    _ = linux.close(rd);
    const us = linux.errno(linux.unshare(linux.CLONE.NEWUSER));
    if (us != .SUCCESS) xdevGiveUp(us, 2);
    xdevWriteId("/proc/self/setgroups", "deny");
    var map_buf: [64]u8 = undefined;
    const uid_map = std.fmt.bufPrint(&map_buf, "0 {s} 1\n", .{std.mem.span(uid)}) catch childFail(8);
    xdevWriteId("/proc/self/uid_map", uid_map);
    var gid_buf: [64]u8 = undefined;
    const gid_map = std.fmt.bufPrint(&gid_buf, "0 {s} 1\n", .{std.mem.span(gid)}) catch childFail(8);
    xdevWriteId("/proc/self/gid_map", gid_map);
    const ms = linux.errno(linux.unshare(linux.CLONE.NEWNS));
    if (ms != .SUCCESS) xdevGiveUp(ms, 3);
    const priv = linux.errno(linux.mount("none", "/", null, linux.MS.REC | linux.MS.PRIVATE, 0));
    if (priv != .SUCCESS) xdevGiveUp(priv, 4);
    const tmpfs = linux.errno(linux.mount("tmpfs", mnt, "tmpfs", 0, 0));
    if (tmpfs != .SUCCESS) xdevGiveUp(tmpfs, 5);
    if (linux.errno(linux.chdir(mnt)) != .SUCCESS) childFail(5);
    var name: [181:0]u8 = undefined;
    @memset(name[0..180], 'd');
    name[180] = 0;
    var k: usize = 0;
    while (k < 25) : (k += 1) {
        if (linux.errno(linux.mkdirat(linux.AT.FDCWD, &name, 0o755)) != .SUCCESS) childFail(5);
        if (linux.errno(linux.chdir(&name)) != .SUCCESS) childFail(5);
    }
    const held = linux.openat(linux.AT.FDCWD, "held", .{ .ACCMODE = .RDWR, .CREAT = true }, 0o644);
    if (linux.errno(held) != .SUCCESS) childFail(6);
    if (linux.errno(linux.chdir("/")) != .SUCCESS) childFail(6);
    if (!linkTooLong(@intCast(held))) childFail(6);
    childWrite(1, "ready\n");
    sleepForever();
}

/// Helper status when namespace setup was refused. Every other status fails.
const xdev_refused: u8 = 77;

fn exitedCode(pid: linux.pid_t) !?u8 {
    var st: i32 = 0;
    while (true) {
        const wr = linux.waitpid(pid, &st, 0);
        if (linux.errno(wr) == .INTR) continue;
        if (linux.errno(wr) != .SUCCESS) return error.TestUnexpectedResult;
        const bits: u32 = @bitCast(st);
        if (!linux.W.IFEXITED(bits)) return null;
        return linux.W.EXITSTATUS(bits);
    }
}

fn makeDir(path: []const u8) !void {
    var zb: [sys.path_max:0]u8 = undefined;
    const z = try sys.z(&zb, path);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mkdir(z.ptr, 0o755)));
}

test "an overlong open file on a different device keeps the tree" {
    const scans = try lockScans();
    defer unlockScans(scans);
    const gpa = std.testing.allocator;
    const tree = try fsx.mkdtemp(gpa, "/tmp", "inuse-xdev-");
    var child: linux.pid_t = 0;
    defer {
        if (child > 0) {
            _ = linux.kill(child, .KILL);
            var st: i32 = 0;
            _ = sys.call(linux.waitpid, .{ child, &st, @as(u32, 0) }) catch {};
        }
        fsx.deleteTree(gpa, fsx.cwd, tree) catch {};
        gpa.free(tree);
    }
    var mnt_buf: [sys.path_max]u8 = undefined;
    const mnt = std.fmt.bufPrint(&mnt_buf, "{s}/mnt", .{tree}) catch unreachable;
    try makeDir(mnt);
    var ends: [2]linux.fd_t = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&ends, .{ .CLOEXEC = true })));
    defer sys.close(ends[0]);
    defer sys.close(ends[1]);
    var mnt_z: [sys.path_max:0]u8 = undefined;
    var uid_buf: [32]u8 = undefined;
    var gid_buf: [32]u8 = undefined;
    const uid = std.mem.printSentinel(&uid_buf, "{d}", .{linux.getuid()}, 0) catch unreachable;
    const gid = std.mem.printSentinel(&gid_buf, "{d}", .{linux.getgid()}, 0) catch unreachable;
    const parent = linux.getpid();
    const raw = linux.fork();
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(raw));
    if (raw == 0) holdXdev((try sys.z(&mnt_z, mnt)).ptr, uid.ptr, gid.ptr, parent, ends[1], ends[0]);
    child = @intCast(raw);
    sys.close(ends[1]);
    ends[1] = -1;
    var got: [6]u8 = undefined;
    var n: usize = 0;
    while (n < got.len) {
        const k = try sys.read(ends[0], got[n..]);
        if (k == 0) {
            const code = exitedCode(child) catch return error.TestUnexpectedResult;
            child = 0;
            if (code == xdev_refused) return error.SkipZigTest;
            return error.TestUnexpectedResult;
        }
        n += k;
    }
    try std.testing.expectEqualStrings("ready\n", &got);
    const tree_dev = (identity(tree) orelse return error.TestUnexpectedResult).dev;
    var saw = false;
    var fdn: u32 = 0;
    while (fdn < 32) : (fdn += 1) {
        var what: [32]u8 = undefined;
        const w = std.fmt.bufPrint(&what, "fd/{d}", .{fdn}) catch continue;
        if (!procLinkTooLong(child, w)) continue;
        var path: [64]u8 = undefined;
        const p = std.fmt.bufPrint(&path, "/proc/{d}/fd/{d}", .{ child, fdn }) catch continue;
        const dev = linkDevice(p) catch continue;
        try std.testing.expect(dev != tree_dev);
        saw = true;
        break;
    }
    try std.testing.expect(saw);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const found = users(arena.allocator(), arena.allocator(), &.{tree});
    const why = found[0] orelse return error.TestExpectedEqual;
    try std.testing.expect(std.mem.indexOf(u8, why, "has a file open in it") != null);
}

test "a filled buffer cut inside a shorter neighbour's name keeps both trees" {
    const scans = try lockScans();
    defer unlockScans(scans);
    const gpa = std.testing.allocator;
    const base = try fsx.mkdtemp(gpa, "/tmp", "inuse-cut-");
    const short = try std.fmt.allocPrint(gpa, "{s}/abcd", .{base});
    const long = try std.fmt.allocPrint(gpa, "{s}/abcdefgh", .{base});
    const file = try std.fmt.allocPrint(gpa, "{s}/held", .{long});
    var opened: ?linux.fd_t = null;
    defer {
        if (opened) |fd| sys.close(fd);
        fsx.deleteTree(gpa, fsx.cwd, base) catch {};
        gpa.free(file);
        gpa.free(long);
        gpa.free(short);
        gpa.free(base);
    }
    try makeDir(short);
    try makeDir(long);
    opened = try sys.openat(fsx.cwd, file, .{ .ACCMODE = .RDONLY, .CREAT = true, .EXCL = true }, 0o644);
    // The limit ends on the third letter of "abcd", inside the shorter name.
    const limit = short.len - 1;
    try std.testing.expect(file.len > limit and long.len > limit);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const found = usersLimit(arena.allocator(), arena.allocator(), &.{ short, long }, limit);
    const short_why = found[0] orelse return error.TestExpectedEqual;
    const long_why = found[1] orelse return error.TestExpectedEqual;
    try std.testing.expect(std.mem.indexOf(u8, short_why, "has a file open in it") != null);
    try std.testing.expect(std.mem.indexOf(u8, long_why, "has a file open in it") != null);
}

fn expectUse(why: ?[]const u8) !void {
    const text = why orelse return error.TestExpectedEqual;
    try std.testing.expect(std.mem.indexOf(u8, text, " in it") != null);
}

test "an error from the overlong check keeps the tree unless the process or path is gone" {
    const scans = try lockScans();
    defer unlockScans(scans);
    const gpa = std.testing.allocator;
    const home = try fsx.mkdtemp(gpa, "/tmp", "inuse-err-");
    const idle = try fsx.mkdtemp(gpa, "/tmp", "inuse-idle-");
    const file = try std.fmt.allocPrint(gpa, "{s}/held", .{home});
    var opened: ?linux.fd_t = null;
    defer {
        seam.errno = .SUCCESS;
        if (opened) |fd| sys.close(fd);
        fsx.deleteTree(gpa, fsx.cwd, home) catch {};
        fsx.deleteTree(gpa, fsx.cwd, idle) catch {};
        gpa.free(file);
        gpa.free(home);
        gpa.free(idle);
    }
    opened = try sys.openat(fsx.cwd, file, .{ .ACCMODE = .RDONLY, .CREAT = true, .EXCL = true }, 0o644);
    const limit = file.len - 1;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const run = struct {
        fn one(a_: Allocator, trees: []const []const u8, limit_: usize, err: linux.E) []?[]const u8 {
            seam.errno = err;
            return usersLimit(a_, a_, trees, limit_);
        }
    };
    try expectUse((run.one(a, &.{idle}, limit, .ACCES))[0]);
    _ = arena.reset(.retain_capacity);
    try expectUse((run.one(a, &.{idle}, limit, .IO))[0]);
    _ = arena.reset(.retain_capacity);
    try std.testing.expect(run.one(a, &.{home}, limit, .NOENT)[0] == null);
    _ = arena.reset(.retain_capacity);
    try std.testing.expect(run.one(a, &.{home}, limit, .SRCH)[0] == null);
}

/// `levels` directories named "d" under `root`. The caller closes the result
/// and still owns `root`.
fn nestUnder(root: linux.fd_t, levels: usize) sys.Error!linux.fd_t {
    var dir = root;
    var owned = false;
    errdefer if (owned) sys.close(dir);
    for (0..levels) |_| {
        _ = try sys.call(linux.mkdirat, .{ dir, @as([*:0]const u8, "d"), @as(linux.mode_t, 0o755) });
        const sub = try sys.openat(dir, "d", .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
        if (owned) sys.close(dir);
        dir = sub;
        owned = true;
    }
    return dir;
}

fn descend(root_path: []const u8, levels: usize) sys.Error!linux.fd_t {
    var dir = try sys.openat(fsx.cwd, root_path, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
    errdefer sys.close(dir);
    for (0..levels) |_| {
        const sub = try sys.openat(dir, "d", .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
        sys.close(dir);
        dir = sub;
    }
    return dir;
}

fn removeNest(root_path: []const u8, levels: usize) void {
    const id = identity(root_path) orelse return;
    var dir = sys.openat(fsx.cwd, root_path, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0) catch return;
    var i: usize = 0;
    while (i < levels) : (i += 1) {
        const sub = sys.openat(dir, "d", .{ .DIRECTORY = true, .NOFOLLOW = true }, 0) catch break;
        sys.close(dir);
        dir = sub;
    }
    _ = sys.unlinkat(dir, "held", 0) catch {};
    while (true) {
        const st = fsx.fstat(dir) catch {
            sys.close(dir);
            return;
        };
        if (st.dev == id.dev and st.ino == id.ino) {
            sys.close(dir);
            return;
        }
        const parent = sys.openat(dir, "..", .{ .DIRECTORY = true }, 0) catch {
            sys.close(dir);
            return;
        };
        _ = sys.unlinkat(parent, "d", linux.AT.REMOVEDIR) catch {};
        sys.close(dir);
        dir = parent;
    }
}

fn holdDeepCwd(dir: linux.fd_t, parent: linux.pid_t, wr: linux.fd_t, rd: linux.fd_t) noreturn {
    dieWithParent(parent);
    if (linux.errno(linux.fchdir(dir)) != .SUCCESS) linux.exit_group(2);
    _ = linux.close(dir);
    if (linux.errno(linux.dup2(wr, 1)) != .SUCCESS) linux.exit_group(3);
    _ = linux.close(wr);
    _ = linux.close(rd);
    const msg = "ready\n";
    if (linux.write(1, msg.ptr, msg.len) != msg.len) linux.exit_group(4);
    var left: linux.timespec = .{ .sec = 60, .nsec = 0 };
    while (left.sec != 0 or left.nsec != 0) {
        var rem: linux.timespec = .{ .sec = 0, .nsec = 0 };
        const rc = linux.nanosleep(&left, &rem);
        if (linux.errno(rc) != .INTR) break;
        left = rem;
    }
    linux.exit_group(0);
}

/// A path deeper than `path_max` components is scanned on its own thread.
/// The directory walk keeps its frames on the heap.
fn usersOnWideStack(a: Allocator, trees: []const []const u8) ![]?[]const u8 {
    const Box = struct {
        a: Allocator,
        trees: []const []const u8,
        found: []?[]const u8 = &.{},
        fn go(b: *@This()) void {
            b.found = users(b.a, b.a, b.trees);
        }
    };
    var box: Box = .{ .a = a, .trees = trees };
    const thread = try std.Thread.spawn(.{ .stack_size = 64 * 1024 * 1024 }, Box.go, .{&box});
    thread.join();
    return box.found;
}

fn expectSameDevice(pid: linux.pid_t, what: []const u8, tree: []const u8) !void {
    const tree_dev = (identity(tree) orelse return error.TestUnexpectedResult).dev;
    var path_buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/proc/{d}/{s}", .{ pid, what });
    try std.testing.expectEqual(tree_dev, try linkDevice(path));
    try std.testing.expect(procLinkTooLong(pid, what));
}

test "a same-device path deeper than path_max components keeps the tree" {
    const scans = try lockScans();
    defer unlockScans(scans);
    const gpa = std.testing.allocator;
    var lim: linux.rlimit = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.getrlimit(.NOFILE, &lim)));
    const need: linux.rlim_t = sys.path_max + 1024;
    if (lim.cur < need) {
        try std.testing.expect(lim.max >= need);
        lim.cur = need;
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.setrlimit(.NOFILE, &lim)));
    }
    // One more component than either walk follows.
    const levels: usize = sys.path_max + 1;
    const tree = try fsx.mkdtemp(gpa, "/tmp", "inuse-deep-");
    var file: ?linux.fd_t = null;
    var deep_fd: ?linux.fd_t = null;
    var child: linux.pid_t = 0;
    defer {
        if (file) |fd| sys.close(fd);
        if (deep_fd) |fd| sys.close(fd);
        if (child > 0) {
            _ = linux.kill(child, .KILL);
            var st: i32 = 0;
            _ = sys.call(linux.waitpid, .{ child, &st, @as(u32, 0) }) catch {};
        }
        removeNest(tree, levels);
        fsx.deleteTree(gpa, fsx.cwd, tree) catch {};
        gpa.free(tree);
    }
    const root = try sys.openat(fsx.cwd, tree, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
    const deep = nestUnder(root, levels) catch |err| {
        sys.close(root);
        return err;
    };
    sys.close(root);
    deep_fd = deep;
    file = try sys.openat(deep, "held", .{ .ACCMODE = .RDONLY, .CREAT = true, .EXCL = true }, 0o644);
    sys.close(deep);
    deep_fd = null;

    var what: [32]u8 = undefined;
    const fd_what = try std.fmt.bufPrint(&what, "fd/{d}", .{file.?});
    try expectSameDevice(linux.getpid(), fd_what, tree);
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const file_found = try usersOnWideStack(arena.allocator(), &.{tree});
    const file_why = file_found[0] orelse return error.TestExpectedEqual;
    try std.testing.expect(std.mem.indexOf(u8, file_why, "has a file open in it") != null);
    sys.close(file.?);
    file = null;

    deep_fd = try descend(tree, levels);
    var ends: [2]linux.fd_t = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&ends, .{ .CLOEXEC = true })));
    defer sys.close(ends[0]);
    defer sys.close(ends[1]);
    const parent = linux.getpid();
    const raw = linux.fork();
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(raw));
    if (raw == 0) holdDeepCwd(deep_fd.?, parent, ends[1], ends[0]);
    child = @intCast(raw);
    sys.close(deep_fd.?);
    deep_fd = null;
    sys.close(ends[1]);
    ends[1] = -1;
    var got: [6]u8 = undefined;
    var n: usize = 0;
    while (n < got.len) {
        const k = try sys.read(ends[0], got[n..]);
        if (k == 0) return error.TestUnexpectedResult;
        n += k;
    }
    try std.testing.expectEqualStrings("ready\n", &got);
    try expectSameDevice(child, "cwd", tree);
    _ = arena.reset(.retain_capacity);
    const cwd_found = users(arena.allocator(), arena.allocator(), &.{tree});
    const cwd_why = cwd_found[0] orelse return error.TestExpectedEqual;
    try std.testing.expect(std.mem.indexOf(u8, cwd_why, "working directory") != null);
}

fn openFdCount() !usize {
    const fd = try sys.openat(fsx.cwd, "/proc/self/fd", .{ .DIRECTORY = true }, 0);
    defer sys.close(fd);
    var buf: [8192]u8 = undefined;
    var count: usize = 0;
    while (true) {
        const n = try sys.call(linux.getdents64, .{ fd, &buf, @as(c_uint, buf.len) });
        if (n == 0) break;
        var off: usize = 0;
        while (off < n) {
            const rec = try direntAt(&buf, off, n);
            off = rec.next;
            if (rec.name.len == 0 or std.mem.eql(u8, rec.name, ".") or std.mem.eql(u8, rec.name, "..")) continue;
            count += 1;
        }
    }
    return count;
}

fn raiseNofile(need: linux.rlim_t) !linux.rlimit {
    var lim: linux.rlimit = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.getrlimit(.NOFILE, &lim)));
    const saved = lim;
    if (lim.cur < need) {
        try std.testing.expect(lim.max >= need);
        lim.cur = need;
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.setrlimit(.NOFILE, &lim)));
    }
    return saved;
}

fn restoreNofile(saved: linux.rlimit) !void {
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.setrlimit(.NOFILE, &saved)));
}

fn createFile(dir: linux.fd_t, name: []const u8) !void {
    const fd = try sys.openat(dir, name, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    sys.close(fd);
}

fn makeChain(path: []const u8, levels: usize) !void {
    const root = try sys.openat(fsx.cwd, path, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
    errdefer sys.close(root);
    const deep = try nestUnder(root, levels);
    sys.close(deep);
    sys.close(root);
}

/// The lowest free descriptor number, taken with an open and a close.
fn lowestFreeFd(path: []const u8) !linux.fd_t {
    const fd = try sys.openat(fsx.cwd, path, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
    sys.close(fd);
    return fd;
}

/// A find returns the directory that lists the file and closes the rest of
/// what it opened.
fn expectListedDir(root_path: []const u8, file_dir: linux.fd_t, name: []const u8) !void {
    const st = try statNoAutomount(file_dir, name);
    const count_before = try openFdCount();
    const free_before = try lowestFreeFd(root_path);
    const found = (try holding(root_path, st.dev, st.ino)) orelse return error.TestExpectedEqual;
    {
        defer sys.close(found);
        const got = try fsx.fstat(found);
        const want = try fsx.fstat(file_dir);
        try std.testing.expectEqual(want.dev, got.dev);
        try std.testing.expectEqual(want.ino, got.ino);
    }
    try std.testing.expectEqual(free_before, try lowestFreeFd(root_path));
    try std.testing.expectEqual(count_before, try openFdCount());
}

test "a held file in the root directory returns that directory" {
    const gpa = std.testing.allocator;
    const tree = try fsx.mkdtemp(gpa, "/tmp", "inuse-hold1-");
    defer {
        fsx.deleteTree(gpa, fsx.cwd, tree) catch {};
        gpa.free(tree);
    }
    const root = try sys.openat(fsx.cwd, tree, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
    defer sys.close(root);
    const dev = (try fsx.fstat(root)).dev;
    const absent = try holding(tree, dev, std.math.maxInt(u64));
    try std.testing.expect(absent == null);
    try createFile(root, "held");
    try expectListedDir(tree, root, "held");
}

test "a held file fifty directories down returns the directory that lists it" {
    const gpa = std.testing.allocator;
    const levels: usize = 50;
    const tree = try fsx.mkdtemp(gpa, "/tmp", "inuse-hold50-");
    defer {
        removeNest(tree, levels);
        fsx.deleteTree(gpa, fsx.cwd, tree) catch {};
        gpa.free(tree);
    }
    try makeChain(tree, levels);
    const deep = try descend(tree, levels);
    defer sys.close(deep);
    try createFile(deep, "held");
    try expectListedDir(tree, deep, "held");
}

test "a find fifty directories down closes its ancestors with a descriptor open above the count" {
    const gpa = std.testing.allocator;
    const levels: usize = 50;
    const tree = try fsx.mkdtemp(gpa, "/tmp", "inuse-holdpad-");
    defer {
        removeNest(tree, levels);
        fsx.deleteTree(gpa, fsx.cwd, tree) catch {};
        gpa.free(tree);
    }
    // F_DUPFD_CLOEXEC takes the lowest free number at or above 64 and never replaces
    // an open descriptor.
    const pad = try sys.openat(fsx.cwd, tree, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
    const high = sys.call(linux.fcntl, .{ pad, @as(i32, linux.F.DUPFD_CLOEXEC), @as(usize, 64) });
    sys.close(pad);
    const hi: linux.fd_t = @intCast(try high);
    defer sys.close(hi);
    try std.testing.expect(hi >= 64);
    try makeChain(tree, levels);
    const deep = try descend(tree, levels);
    defer sys.close(deep);
    try createFile(deep, "held");
    try expectListedDir(tree, deep, "held");
}

test "a walk that reaches path_max returns NameTooLong and closes every descriptor" {
    const scans = try lockScans();
    defer unlockScans(scans);
    const gpa = std.testing.allocator;
    const levels: usize = sys.path_max;
    const saved = try raiseNofile(sys.path_max + 1024);
    defer restoreNofile(saved) catch {};
    const tree = try fsx.mkdtemp(gpa, "/tmp", "inuse-namemax-");
    defer {
        removeNest(tree, levels);
        fsx.deleteTree(gpa, fsx.cwd, tree) catch {};
        gpa.free(tree);
    }
    try makeChain(tree, levels);
    const dev = (identity(tree) orelse return error.TestUnexpectedResult).dev;
    const before = try openFdCount();
    try std.testing.expectError(error.NameTooLong, holding(tree, dev, std.math.maxInt(u64)));
    const after = try openFdCount();
    try std.testing.expectEqual(before, after);
}

test "an open that hits the descriptor limit returns that error and closes every descriptor" {
    const gpa = std.testing.allocator;
    const tree = try fsx.mkdtemp(gpa, "/tmp", "inuse-emfile-");
    defer {
        fsx.deleteTree(gpa, fsx.cwd, tree) catch {};
        gpa.free(tree);
    }
    const root = try sys.openat(fsx.cwd, tree, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
    defer sys.close(root);
    _ = try sys.call(linux.mkdirat, .{ root, @as([*:0]const u8, "d"), @as(linux.mode_t, 0o755) });
    const dev = (try fsx.fstat(root)).dev;
    const before = try openFdCount();
    var saved: linux.rlimit = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.getrlimit(.NOFILE, &saved)));
    // RLIMIT_NOFILE bounds descriptor numbers, not the count of open
    // descriptors. One descriptor numbered above the count, inherited or
    // left after a close, leaves two free numbers under a limit taken from
    // the count. The walk's root takes the probe's number, so the child
    // open after it hits the limit.
    const probe = try sys.openat(fsx.cwd, tree, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
    sys.close(probe);
    var tight = saved;
    tight.cur = @intCast(probe + 1);
    try std.testing.expect(tight.cur <= tight.max);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.setrlimit(.NOFILE, &tight)));
    defer restoreNofile(saved) catch {};
    // The limit leaves exactly one free descriptor number.
    // The root open takes it, and the child open fails.
    const slot = try sys.openat(fsx.cwd, tree, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
    try std.testing.expectEqual(probe, slot);
    sys.close(slot);
    if (holding(tree, dev, std.math.maxInt(u64))) |found| {
        if (found) |fd| sys.close(fd);
        return error.TestUnexpectedResult;
    } else |err| {
        const errno_now = sys.last_errno;
        try std.testing.expectEqual(error.Unexpected, err);
        try std.testing.expectEqual(linux.E.MFILE, errno_now);
    }
    try restoreNofile(saved);
    const after = try openFdCount();
    try std.testing.expectEqual(before, after);
}

test "a malformed record fifty directories down returns Unexpected and closes every descriptor" {
    const gpa = std.testing.allocator;
    const saved = try raiseNofile(256);
    defer restoreNofile(saved) catch {};
    const short_path = try fsx.mkdtemp(gpa, "/tmp", "inuse-badshort-");
    defer {
        removeNest(short_path, 10);
        fsx.deleteTree(gpa, fsx.cwd, short_path) catch {};
        gpa.free(short_path);
    }
    const long_path = try fsx.mkdtemp(gpa, "/tmp", "inuse-badlong-");
    defer {
        removeNest(long_path, 50);
        fsx.deleteTree(gpa, fsx.cwd, long_path) catch {};
        gpa.free(long_path);
    }
    try makeChain(short_path, 10);
    try makeChain(long_path, 50);
    const short_dev = (identity(short_path) orelse return error.TestUnexpectedResult).dev;
    const long_dev = (identity(long_path) orelse return error.TestUnexpectedResult).dev;

    // A chain of L directories named "d" parses 3L + 2 records. The fault
    // fires on parse 151, the first record of the directory at depth 50.
    // Ten levels parse 32 records and still return null.
    defer resetDirentFault();
    const short_before = try openFdCount();
    dirent_seen = 0;
    dirent_fail_after = 150;
    const short_found = try holding(short_path, short_dev, std.math.maxInt(u64));
    resetDirentFault();
    try std.testing.expect(short_found == null);
    const short_after = try openFdCount();
    try std.testing.expectEqual(short_before, short_after);

    const long_before = try openFdCount();
    dirent_seen = 0;
    dirent_fail_after = 150;
    if (holding(long_path, long_dev, std.math.maxInt(u64))) |found| {
        resetDirentFault();
        if (found) |fd| sys.close(fd);
        return error.TestUnexpectedResult;
    } else |err| {
        resetDirentFault();
        try std.testing.expectEqual(error.Unexpected, err);
    }
    const long_after = try openFdCount();
    try std.testing.expectEqual(long_before, long_after);
}

/// Copy of the first name getdents returns after `pivot`, not `.` or `..`.
/// Opens `tree` fresh so filesystems like btrfs (which snapshot `last_index`
/// at `opendir` time) list entries created after the caller opened `tree`.
fn nameAfter(tree: []const u8, pivot: []const u8, out: []u8) !?[]const u8 {
    const dir = try sys.openat(fsx.cwd, tree, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
    defer sys.close(dir);
    var storage: [96][16]u8 = undefined;
    var lens: [96]usize = undefined;
    var count: usize = 0;
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = try sys.call(linux.getdents64, .{ dir, &buf, @as(c_uint, buf.len) });
        if (n == 0) break;
        var off: usize = 0;
        while (off < n) {
            const rec = try direntAt(&buf, off, n);
            off = rec.next;
            if (rec.name.len == 0 or std.mem.eql(u8, rec.name, ".") or std.mem.eql(u8, rec.name, "..")) continue;
            if (count >= storage.len or rec.name.len > storage[0].len) return error.TestUnexpectedResult;
            @memcpy(storage[count][0..rec.name.len], rec.name);
            lens[count] = rec.name.len;
            count += 1;
        }
    }
    const pivot_at: usize = for (0..count) |i| {
        if (std.mem.eql(u8, storage[i][0..lens[i]], pivot)) break i;
    } else return error.TestUnexpectedResult;
    if (pivot_at + 1 >= count) return null;
    const later = storage[pivot_at + 1][0..lens[pivot_at + 1]];
    if (later.len > out.len) return error.TestUnexpectedResult;
    @memcpy(out[0..later.len], later);
    return out[0..later.len];
}

test "a file listed after a large subdirectory is still found" {
    const gpa = std.testing.allocator;
    const tree = try fsx.mkdtemp(gpa, "/tmp", "inuse-after-");
    defer {
        fsx.deleteTree(gpa, fsx.cwd, tree) catch {};
        gpa.free(tree);
    }
    const root = try sys.openat(fsx.cwd, tree, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
    defer sys.close(root);
    // Create sibling files both before and after `sub` so filesystems that
    // iterate in creation order, reverse-creation order (tmpfs), or hash
    // order (ext4 dir_index) all list at least one sibling after `sub`.
    try createFile(root, "a00");
    _ = try sys.call(linux.mkdirat, .{ root, @as([*:0]const u8, "sub"), @as(linux.mode_t, 0o755) });
    const wide = try sys.openat(root, "sub", .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
    defer sys.close(wide);
    var i: usize = 0;
    while (i < 400) : (i += 1) {
        var raw: [16]u8 = undefined;
        const name = try std.fmt.bufPrint(&raw, "f{d:0>4}", .{i});
        try createFile(wide, name);
    }
    const wide_list = try sys.openat(root, "sub", .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
    defer sys.close(wide_list);
    var filled: [8192]u8 = undefined;
    const filled_n = try sys.call(linux.getdents64, .{ wide_list, &filled, @as(c_uint, filled.len) });
    // The kernel stops short of the buffer when the next record would not fit.
    // Anything past the parent's own listing is enough to destroy a reused buffer.
    try std.testing.expect(filled_n > 4096);
    var extra: usize = 0;
    while (extra < 24) : (extra += 1) {
        var raw: [16]u8 = undefined;
        const name = try std.fmt.bufPrint(&raw, "p{d:0>2}", .{extra});
        try createFile(root, name);
    }
    // ext4 dir_index returns entries in hash order. Add names until one
    // follows the subdirectory in the same getdents buffer.
    var chosen_buf: [16]u8 = undefined;
    const chosen = while (extra < 80) {
        if (try nameAfter(tree, "sub", &chosen_buf)) |name| break name;
        var raw: [16]u8 = undefined;
        const name = try std.fmt.bufPrint(&raw, "q{d:0>2}", .{extra});
        try createFile(root, name);
        extra += 1;
    } else return error.TestUnexpectedResult;
    try expectListedDir(tree, root, chosen);
}

test "a directory chain a few thousand levels deep on a 64 KiB stack returns null" {
    const gpa = std.testing.allocator;
    const levels: usize = 3000;
    const saved = try raiseNofile(levels + 1024);
    defer restoreNofile(saved) catch {};
    const tree = try fsx.mkdtemp(gpa, "/tmp", "inuse-deep64-");
    defer {
        removeNest(tree, levels);
        fsx.deleteTree(gpa, fsx.cwd, tree) catch {};
        gpa.free(tree);
    }
    try makeChain(tree, levels);
    const dev = (identity(tree) orelse return error.TestUnexpectedResult).dev;
    const Box = struct {
        path: []const u8,
        dev: u64,
        result: sys.Error!?linux.fd_t = error.Unexpected,
        fn go(b: *@This()) void {
            b.result = holding(b.path, b.dev, std.math.maxInt(u64));
        }
    };
    var box: Box = .{ .path = tree, .dev = dev };
    const thread = try std.Thread.spawn(.{ .stack_size = 64 * 1024 }, Box.go, .{&box});
    thread.join();
    const found = try box.result;
    try std.testing.expect(found == null);
}

test "classify lists each process once under each tree it holds a path in" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const procs = [_]Proc{
        .{ .pid = 10, .uid = 1000, .comm = "solver", .start = 100, .held = &.{
            .{ .path = "/old/lib/libx.so.1", .what = "mapped file" },
            .{ .path = "/old/lib/liby.so.1", .what = "mapped file" },
            .{ .path = "/new/lib/libz.so.1", .what = "mapped file" },
        } },
        .{ .pid = 11, .uid = 1001, .comm = "shell", .start = 200, .held = &.{.{ .path = "/new/work", .what = "working directory" }} },
        .{ .pid = 12, .uid = 1002, .comm = "other", .start = 300, .held = &.{.{ .path = "/older/lib/libx.so.1", .what = "mapped file" }} },
        .{ .pid = 13, .uid = 0, .comm = "daemon", .start = 400, .held = &.{}, .readable = false },
    };
    const got = classify(a, &.{ "/old", "/new" }, &procs);
    try std.testing.expectEqual(@as(usize, 1), got.unreadable);
    try std.testing.expectEqual(@as(usize, 1), got.trees[0].len);
    try std.testing.expectEqual(@as(u64, 10), got.trees[0][0].pid);
    try std.testing.expectEqual(@as(u32, 1000), got.trees[0][0].uid);
    try std.testing.expectEqualStrings("solver", got.trees[0][0].comm);
    try std.testing.expectEqualStrings("/old/lib/libx.so.1", got.trees[0][0].path);
    try std.testing.expectEqual(@as(usize, 2), got.trees[1].len);
    try std.testing.expectEqual(@as(u64, 10), got.trees[1][0].pid);
    try std.testing.expectEqual(@as(u64, 11), got.trees[1][1].pid);
    try std.testing.expectEqualStrings("working directory", got.trees[1][1].what);
}

test "classify matches a deleted file, a truncated path and the tree itself" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const procs = [_]Proc{
        .{ .pid = 1, .uid = 1, .comm = "a", .start = 0, .held = &.{.{ .path = "/t/bin/x (deleted)", .what = "executable" }} },
        .{ .pid = 2, .uid = 1, .comm = "b", .start = 0, .held = &.{.{ .path = "/t/very/long/pre", .what = "open file", .truncated = true }} },
        .{ .pid = 3, .uid = 1, .comm = "c", .start = 0, .held = &.{.{ .path = "/t", .what = "working directory" }} },
        .{ .pid = 4, .uid = 1, .comm = "d", .start = 0, .held = &.{.{ .path = "/tt/x", .what = "mapped file" }} },
        .{ .pid = 5, .uid = 1, .comm = "e", .start = 0, .held = &.{.{ .path = "/other/long", .what = "open file", .truncated = true }} },
    };
    const got = classify(a, &.{"/t"}, &procs);
    try std.testing.expectEqual(@as(usize, 3), got.trees[0].len);
    try std.testing.expectEqual(@as(u64, 1), got.trees[0][0].pid);
    try std.testing.expectEqual(@as(u64, 2), got.trees[0][1].pid);
    try std.testing.expectEqual(@as(u64, 3), got.trees[0][2].pid);
    try std.testing.expectEqual(@as(usize, 0), got.unreadable);
}

test "classify with no process or no tree is empty" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const none = classify(a, &.{"/t"}, &.{});
    try std.testing.expectEqual(@as(usize, 1), none.trees.len);
    try std.testing.expectEqual(@as(usize, 0), none.trees[0].len);
    const no_tree = classify(a, &.{}, &.{.{ .pid = 1, .uid = 1, .comm = "a", .start = 0, .held = &.{} }});
    try std.testing.expectEqual(@as(usize, 0), no_tree.trees.len);
}

test "parseStat reads the flags and the start time after a command name with spaces and parentheses" {
    const line = "4242 (my (odd) cmd) S 1 4242 4242 0 -1 4194304 100 0 0 0 1 2 0 0 20 0 1 0 987654 1000 100 18446744073709551615\n";
    const got = parseStat(line).?;
    try std.testing.expectEqual(@as(u64, 4194304), got.flags);
    try std.testing.expectEqual(@as(u64, 987654), got.start_ticks);
    try std.testing.expect(parseStat("4242 (short) S 1 2 3") == null);
    try std.testing.expect(parseStat("no parenthesis") == null);
    try std.testing.expect(parseStat("1 (x) S 1 4242 4242 0 -1 x 100 0 0 0 1 2 0 0 20 0 1 0 5 1") == null);
}

test "parseStatus reads the name and the real user id" {
    const text = "Name:\tpython3\nUmask:\t0022\nState:\tS (sleeping)\nUid:\t1000\t1001\t1002\t1003\nGid:\t1\t1\t1\t1\n";
    const got = parseStatus(text).?;
    try std.testing.expectEqualStrings("python3", got.name);
    try std.testing.expectEqual(@as(u32, 1000), got.uid);
    try std.testing.expect(parseStatus("Name:\tx\n") == null);
    try std.testing.expect(parseStatus("Uid:\t5\n") == null);
    try std.testing.expect(parseStatus("Name:\tx\nUid:\tnope\n") == null);
}

test "bootTime reads btime" {
    try std.testing.expectEqual(@as(f64, 1700000000), bootTime("cpu  1 2 3\nbtime 1700000000\nprocesses 5\n").?);
    try std.testing.expect(bootTime("cpu 1\n") == null);
}

test "readProcs finds this process by its working directory and leaves out other trees" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const procs = readProcs(a, std.testing.allocator, &.{cwd});
    var me: ?Proc = null;
    for (procs) |p| if (p.pid == @as(u64, @intCast(linux.getpid()))) {
        me = p;
    };
    try std.testing.expect(me != null);
    try std.testing.expect(me.?.readable);
    try std.testing.expect(me.?.start > 1.0e9);
    var found = false;
    for (me.?.held) |h| found = found or (std.mem.eql(u8, h.what, "working directory") and std.mem.eql(u8, h.path, cwd));
    try std.testing.expect(found);
    const unrelated = readProcs(a, std.testing.allocator, &.{"/nonexistent-tree-for-the-test"});
    for (unrelated) |p| try std.testing.expectEqual(@as(usize, 0), p.held.len);
}
