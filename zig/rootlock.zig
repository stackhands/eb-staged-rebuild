//! The state-root lock, with the checks the kernel call does not make.
//! A symlink component is refused before the directory is created through
//! it. `.lock` is refused unless it is a regular file with one hard link
//! that belongs to the effective user, so the pid write cannot truncate
//! some other inode and the file is not one another user made. Both lock
//! files are then owner-only: another user who can traverse the directory
//! must not be able to open them and take the flock.
const std = @import("std");
const linux = std.os.linux;
const common = @import("zig_common");

const sys = common.sys;
const fsx = common.fsx;
const state = common.state;
const Allocator = std.mem.Allocator;
const oom = @import("oom.zig").oom;

/// The lock's own errors, Unsafe for a symbolic link in the state root's
/// path, and Gate for a `.lock` that is not a regular file with one hard
/// link that belongs to the effective user.
pub const Error = state.RootLock.AcquireError || error{ Unsafe, Gate } || common.anchor.Error;

/// Join `state_root` and `name` the way Python's `os.path.join` does:
/// append `/` only when `state_root` is non-empty and does not already end
/// with `/`.
pub fn joinPath(a: Allocator, state_root: []const u8, name: []const u8) []const u8 {
    if (state_root.len == 0) return a.dupe(u8, name) catch oom();
    if (state_root[state_root.len - 1] == '/') {
        return a.print("{s}{s}", .{ state_root, name }) catch oom();
    }
    return a.print("{s}/{s}", .{ state_root, name }) catch oom();
}

fn isLink(path: []const u8) bool {
    const st = fsx.statAt(fsx.cwd, path, false) catch return false;
    return st.isLink();
}

fn offendingComponent(path: []const u8) ?[]const u8 {
    var current = path;
    while (current.len > 0) {
        if (isLink(current)) return current;
        if (std.mem.eql(u8, current, "/")) break;
        const parent = std.fs.path.dirname(current) orelse break;
        if (parent.len == current.len) break;
        current = parent;
    }
    return null;
}

/// A lock file this account may use: a regular file with one hard link
/// that belongs to `euid`. The owner of a file sets its mode, so a file
/// another user made under the name of a lock file is one that user can
/// open at any time, and so take the lock on; fchmod on it by this account
/// fails.
fn privateStat(st: fsx.Stat, euid: linux.uid_t) bool {
    return st.isReg() and st.nlink == 1 and st.uid == euid;
}

fn privateFileAt(dir: fsx.fd_t, name: []const u8) bool {
    const st = fsx.statAt(dir, name, false) catch |err| return err == error.NotFound;
    return privateStat(st, linux.geteuid());
}

fn tighten(fd: fsx.fd_t) bool {
    return linux.errno(linux.fchmod(fd, 0o600)) == .SUCCESS;
}

/// Lock `root` the way `FileLock.acquire` does.
/// `detail` receives an owned copy of the symlink component when the error is
/// `Unsafe`. When `normalized` is absolute, pins the state root with
/// `anchor.open` (`openat2(RESOLVE_BENEATH|RESOLVE_NO_SYMLINKS|RESOLVE_NO_MAGICLINKS)`)
/// so no intermediate directory component can be swapped for a symlink between
/// validation and lock acquisition.
pub fn acquire(a: Allocator, root: []const u8, timeout_ms: ?u32, detail: *[]const u8) Error!state.RootLock {
    const normalized = fsx.absPath(a, root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // A removed working directory leaves a relative root normalized as written.
        else => fsx.normPath(a, root) catch return error.OutOfMemory,
    };
    defer a.free(normalized);
    if (offendingComponent(normalized)) |component| {
        detail.* = a.dupe(u8, component) catch return error.OutOfMemory;
        return error.Unsafe;
    }
    if (normalized.len > 0 and normalized[0] == '/') {
        var note: []u8 = "";
        if (common.anchor.open(a, normalized, .{ .create = true }, &note)) |pinned_val| {
            var pinned = pinned_val;
            defer pinned.deinit();
            if (!privateFileAt(pinned.fd, ".lock")) return error.Gate;
            if (!privateFileAt(pinned.fd, ".lock.posix")) return error.NotPrivate;
            const lock = try state.RootLock.acquireFd(pinned.fd, normalized, timeout_ms);
            if (!tighten(lock.gate) or !tighten(lock.posix)) {
                releaseAfterError(lock);
                return error.Unexpected;
            }
            return lock;
        } else |err| {
            switch (err) {
                error.SymLink, error.Changed, error.Refused => {
                    detail.* = if (note.len > 0) note else (a.dupe(u8, normalized) catch return error.OutOfMemory);
                    return error.Unsafe;
                },
                else => {
                    if (note.len > 0) a.free(note);
                    return err;
                },
            }
        }
    }
    return error.Unsafe;
}

pub const PreviewLock = struct {
    gate: ?fsx.fd_t = null,
    posix: ?fsx.fd_t = null,
};

fn lockCreateErrno(dir: fsx.fd_t) ?linux.E {
    if (fsx.fstatfs(dir)) |fs| {
        if (fs.flags & 0x1 != 0) return .ROFS;
    } else |_| {}
    const mode = linux.W_OK | linux.X_OK;
    const at_eaccess: u32 = 0x200;
    var e = linux.errno(linux.faccessat(dir, ".", mode, at_eaccess));
    if (e == .NOSYS or e == .PERM) e = linux.errno(linux.faccessat(dir, ".", mode, 0));
    if (e == .SUCCESS) return null;
    if (e == .BUSY) return null;
    return e;
}

/// The errno creating the missing directory `root` would give, read from its nearest existing parent.
fn missingRootErrno(root: []const u8) ?linux.E {
    var path = root;
    while (std.fs.path.dirname(path)) |parent| : (path = parent) {
        const dir = sys.openat(fsx.cwd, parent, .{ .DIRECTORY = true, .PATH = true, .CLOEXEC = true }, 0) catch |err| switch (err) {
            error.NotFound => continue,
            else => return null,
        };
        defer sys.close(dir);
        return lockCreateErrno(dir);
    }
    return null;
}

fn previewOpen(dir: fsx.fd_t, name: []const u8) Error!?fsx.fd_t {
    const st = fsx.statAt(dir, name, false) catch |err| switch (err) {
        error.NotFound => {
            if (lockCreateErrno(dir)) |e| return sys.failErrno(e);
            return null;
        },
        else => |e| return e,
    };
    if (!st.isReg() or st.nlink != 1 or st.uid != linux.geteuid()) return error.Gate;
    const fd = sys.openat(dir, name, .{ .ACCMODE = .RDWR, .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, 0) catch |err| return err;
    errdefer sys.close(fd);
    const held = fsx.fstat(fd) catch |err| return err;
    if (!held.isReg() or held.nlink != 1 or held.uid != linux.geteuid()) return error.Gate;
    return fd;
}

fn previewWait(deadline: ?i64) Error!void {
    if (deadline) |d| {
        const left = d - nowMs();
        if (left <= 0) return error.Busy;
        var ts: linux.timespec = .{ .sec = 0, .nsec = @intCast(@min(left, 20) * std.time.ns_per_ms) };
        _ = linux.nanosleep(&ts, null);
    } else {
        var ts: linux.timespec = .{ .sec = 0, .nsec = 20 * std.time.ns_per_ms };
        _ = linux.nanosleep(&ts, null);
    }
}

/// Hold the state root's lock without creating or rewriting a lock file.
/// A missing state root is left missing when its parent can create it.
/// A missing lock file is left missing when the state root can accept that file.
/// When the state root cannot create the lock file, or the parent cannot create the state root, the preview returns the errno that creation would return.
pub fn preview(a: Allocator, root: []const u8, timeout_ms: ?u32, detail: *[]const u8) Error!PreviewLock {
    const normalized = fsx.absPath(a, root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => fsx.normPath(a, root) catch return error.OutOfMemory,
    };
    defer a.free(normalized);
    if (offendingComponent(normalized)) |component| {
        detail.* = a.dupe(u8, component) catch return error.OutOfMemory;
        return error.Unsafe;
    }
    if (normalized.len == 0 or normalized[0] != '/') return error.Unsafe;
    var note: []u8 = "";
    var pinned = common.anchor.open(a, normalized, .{ .create = false }, &note) catch |err| switch (err) {
        error.NotFound => {
            if (note.len > 0) a.free(note);
            if (missingRootErrno(normalized)) |e| return sys.failErrno(e);
            return .{};
        },
        error.SymLink, error.Changed, error.Refused => {
            detail.* = if (note.len > 0) note else (a.dupe(u8, normalized) catch return error.OutOfMemory);
            return error.Unsafe;
        },
        else => {
            if (note.len > 0) a.free(note);
            return err;
        },
    };
    defer pinned.deinit();
    const dir_st = fsx.fstat(pinned.fd) catch |err| return err;
    if (!dir_st.isDir() or dir_st.uid != linux.geteuid()) return error.NotPrivateDir;
    if (!privateFileAt(pinned.fd, ".lock")) return error.Gate;
    if (!privateFileAt(pinned.fd, ".lock.posix")) return error.NotPrivate;
    const deadline: ?i64 = if (timeout_ms) |ms| nowMs() + ms else null;
    const gate = try previewOpen(pinned.fd, ".lock");
    errdefer if (gate) |fd| sys.close(fd);
    if (gate) |fd| {
        while (true) {
            const rc = linux.flock(fd, std.posix.LOCK.EX | std.posix.LOCK.NB);
            switch (linux.errno(rc)) {
                .SUCCESS => break,
                .INTR => continue,
                .AGAIN, .ACCES => try previewWait(deadline),
                else => return error.Unexpected,
            }
        }
    }
    const posix = previewOpen(pinned.fd, ".lock.posix") catch |err| switch (err) {
        error.Gate => return error.NotPrivate,
        else => |e| return e,
    };
    errdefer if (posix) |fd| sys.close(fd);
    if (posix) |fd| {
        var fl: linux.Flock = std.mem.zeroes(linux.Flock);
        fl.type = linux.F.WRLCK;
        fl.whence = 0;
        while (true) {
            const rc = linux.fcntl(fd, linux.F.OFD_SETLK, @intFromPtr(&fl));
            switch (linux.errno(rc)) {
                .SUCCESS => break,
                .INTR => continue,
                .AGAIN, .ACCES => try previewWait(deadline),
                else => return error.Unexpected,
            }
        }
    }
    if (gate) |fd| {
        const held = fsx.fstat(fd) catch |err| return err;
        const at = fsx.statAt(pinned.fd, ".lock", false) catch |err| return err;
        if (at.dev != held.dev or at.ino != held.ino or held.nlink != 1) return error.Gate;
    }
    return .{ .gate = gate, .posix = posix };
}

fn nowMs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

pub fn releasePreview(l: PreviewLock) void {
    if (l.posix) |fd| sys.close(fd);
    if (l.gate) |fd| {
        _ = linux.flock(fd, std.posix.LOCK.UN);
        sys.close(fd);
    }
}

/// Release `lock` at the end of the command that held it. A failed release
/// returns the text the Python tool prints for the OSError that
/// `FileLock.release` lets out of the command, `[Errno 5] Input/output
/// error`, with no path; null when the release succeeds.
pub fn release(lock: state.RootLock) ?[]const u8 {
    lock.release() catch |err| return sys.describe(err);
    return null;
}

/// Release `lock` while another error is on its way out. That error is the
/// one reported, so a failed release is dropped, and `sys.last_errno` is
/// kept for the text of the first error.
pub fn releaseAfterError(lock: state.RootLock) void {
    const kept = sys.last_errno;
    lock.release() catch {};
    sys.last_errno = kept;
}

test "a hard-linked gate is not truncated and a symlink root is refused" {
    const a = std.testing.allocator;
    var pb: [64]u8 = undefined;
    const root = try std.fmt.bufPrint(&pb, "/tmp/rootlock-{d}", .{linux.getpid()});
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, root)).ptr, 0o700);
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const payload = try std.fmt.allocPrint(a, "{s}/payload", .{root});
    defer a.free(payload);
    {
        const fd = try sys.openat(fsx.cwd, payload, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600);
        try sys.writeAll(fd, "secret");
        sys.close(fd);
    }
    const gate = try std.fmt.allocPrint(a, "{s}/.lock", .{root});
    defer a.free(gate);
    {
        var zf: [sys.path_max:0]u8 = undefined;
        var zt: [sys.path_max:0]u8 = undefined;
        try std.testing.expect(linux.errno(linux.linkat(linux.AT.FDCWD, (try sys.z(&zf, payload)).ptr, linux.AT.FDCWD, (try sys.z(&zt, gate)).ptr, 0)) == .SUCCESS);
    }
    var detail: []const u8 = "";
    try std.testing.expectError(error.Gate, acquire(a, root, 0, &detail));
    const fd = try sys.openat(fsx.cwd, payload, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, 0);
    defer sys.close(fd);
    var buf: [16]u8 = undefined;
    const n = linux.read(fd, &buf, buf.len);
    try std.testing.expect(linux.errno(n) == .SUCCESS);
    try std.testing.expectEqualStrings("secret", buf[0..n]);

    const real = try std.fmt.allocPrint(a, "{s}/real", .{root});
    defer a.free(real);
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, real)).ptr, 0o700);
    const link = try std.fmt.allocPrint(a, "{s}/link", .{root});
    defer a.free(link);
    var zreal: [sys.path_max:0]u8 = undefined;
    var zlink: [sys.path_max:0]u8 = undefined;
    try std.testing.expect(linux.errno(linux.symlinkat((try sys.z(&zreal, real)).ptr, linux.AT.FDCWD, (try sys.z(&zlink, link)).ptr)) == .SUCCESS);
    try std.testing.expectError(error.Unsafe, acquire(a, link, 0, &detail));
    defer a.free(detail);
    try std.testing.expectEqualStrings(link, detail);
    const link_slash = try std.fmt.allocPrint(a, "{s}/", .{link});
    defer a.free(link_slash);
    var detail_slash: []const u8 = "";
    try std.testing.expectError(error.Unsafe, acquire(a, link_slash, 0, &detail_slash));
    defer a.free(detail_slash);
    try std.testing.expectEqualStrings(link, detail_slash);
    const joined = joinPath(a, link_slash, ".lock");
    defer a.free(joined);
    const expected_joined = try std.fmt.allocPrint(a, "{s}/.lock", .{link});
    defer a.free(expected_joined);
    try std.testing.expectEqualStrings(expected_joined, joined);
    const created = try std.fmt.allocPrint(a, "{s}/.lock", .{real});
    defer a.free(created);
    try std.testing.expect(fsx.statAt(fsx.cwd, created, false) == error.NotFound);

    const fresh = try std.fmt.allocPrint(a, "{s}/fresh", .{root});
    defer a.free(fresh);
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, fresh)).ptr, 0o755);
    const held = try acquire(a, fresh, 0, &detail);
    const gate_path = try std.fmt.allocPrint(a, "{s}/.lock", .{fresh});
    defer a.free(gate_path);
    const st = try fsx.statAt(fsx.cwd, gate_path, false);
    try std.testing.expectEqual(@as(u32, 0o600), st.perm());
    try std.testing.expect(release(held) == null);

    const fifo = try std.fmt.allocPrint(a, "{s}/fifo", .{root});
    defer a.free(fifo);
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, fifo)).ptr, 0o755);
    const pipe = try std.fmt.allocPrint(a, "{s}/.lock", .{fifo});
    defer a.free(pipe);
    try std.testing.expect(linux.errno(linux.mknodat(linux.AT.FDCWD, (try sys.z(&zb, pipe)).ptr, linux.S.IFIFO | 0o644, 0)) == .SUCCESS);
    try std.testing.expectError(error.Gate, acquire(a, fifo, 0, &detail));
}

test "a lock file that belongs to another user is not private" {
    const a = std.testing.allocator;
    var pb: [64]u8 = undefined;
    const root = try std.fmt.bufPrint(&pb, "/tmp/rootlock-owner-{d}", .{linux.getpid()});
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, root)).ptr, 0o700);
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    const gate = try std.fmt.allocPrint(a, "{s}/.lock", .{root});
    defer a.free(gate);
    sys.close(try sys.openat(fsx.cwd, gate, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600));
    const st = try fsx.statAt(fsx.cwd, gate, false);
    const euid = linux.geteuid();
    try std.testing.expectEqual(euid, st.uid);
    try std.testing.expect(privateStat(st, euid));
    try std.testing.expect(!privateStat(st, euid +% 1));
    var foreign = st;
    foreign.uid = euid +% 1;
    try std.testing.expect(!privateStat(foreign, euid));
    var linked = st;
    linked.nlink = 2;
    try std.testing.expect(!privateStat(linked, euid));
    const dir = try fsx.statAt(fsx.cwd, root, false);
    try std.testing.expect(!privateStat(dir, euid));
}

fn eioFcntl(_: fsx.fd_t, _: i32, _: usize) usize {
    return @bitCast(-@as(isize, @backingInt(linux.E.IO)));
}

fn einvalFlock(_: fsx.fd_t, _: i32) usize {
    return @bitCast(-@as(isize, @backingInt(linux.E.INVAL)));
}

test "a failed release is reported at the end of a command and dropped after another error" {
    const a = std.testing.allocator;
    var pb: [64]u8 = undefined;
    const root = try std.fmt.bufPrint(&pb, "/tmp/rootlock-release-{d}", .{linux.getpid()});
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, root)).ptr, 0o700);
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    defer state.lock_ops.* = .{};
    var detail: []const u8 = "";
    const Case = struct { fcntl: bool, flock: bool, text: []const u8 };
    for ([_]Case{
        .{ .fcntl = true, .flock = false, .text = "[Errno 5] Input/output error" },
        .{ .fcntl = false, .flock = true, .text = "[Errno 22] Invalid argument" },
        .{ .fcntl = true, .flock = true, .text = "[Errno 5] Input/output error" },
    }) |c| {
        const held = try acquire(a, root, 0, &detail);
        if (c.fcntl) state.lock_ops.fcntl = eioFcntl;
        if (c.flock) state.lock_ops.flock = einvalFlock;
        try std.testing.expectEqualStrings(c.text, release(held) orelse "released");
        state.lock_ops.* = .{};

        const busy = try acquire(a, root, 0, &detail);
        if (c.fcntl) state.lock_ops.fcntl = eioFcntl;
        if (c.flock) state.lock_ops.flock = einvalFlock;
        sys.last_errno = .NOSPC;
        releaseAfterError(busy);
        state.lock_ops.* = .{};
        try std.testing.expectEqual(linux.E.NOSPC, sys.last_errno);
        try std.testing.expectEqualStrings("[Errno 28] No space left on device", sys.describe(error.NoSpace));
    }
    const free = try acquire(a, root, 0, &detail);
    try std.testing.expect(release(free) == null);
}

test "a preview refuses a missing lock file the state root cannot create" {
    if (linux.geteuid() == 0) return error.SkipZigTest;
    const a = std.testing.allocator;
    var pb: [64]u8 = undefined;
    const root = try std.fmt.bufPrint(&pb, "/tmp/rootlock-preview-{d}", .{linux.getpid()});
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, root)).ptr, 0o700);
    defer {
        _ = linux.fchmodat(fsx.cwd, (sys.z(&zb, root) catch unreachable).ptr, 0o700);
        fsx.deleteTree(a, fsx.cwd, root) catch {};
    }
    var detail: []const u8 = "";
    {
        const held = try preview(a, root, 0, &detail);
        releasePreview(held);
        const gate = try std.fmt.allocPrint(a, "{s}/.lock", .{root});
        defer a.free(gate);
        try std.testing.expect(fsx.statAt(fsx.cwd, gate, false) == error.NotFound);
    }
    _ = linux.fchmodat(fsx.cwd, (try sys.z(&zb, root)).ptr, 0o555);
    sys.last_errno = .SUCCESS;
    try std.testing.expectError(error.AccessDenied, preview(a, root, 0, &detail));
    try std.testing.expectEqual(linux.E.ACCES, sys.last_errno);
    try std.testing.expectError(error.AccessDenied, acquire(a, root, 0, &detail));
    const gate = try std.fmt.allocPrint(a, "{s}/.lock", .{root});
    defer a.free(gate);
    try std.testing.expect(fsx.statAt(fsx.cwd, gate, false) == error.NotFound);
}

test "a preview refuses a missing state root its parent cannot create" {
    if (linux.geteuid() == 0) return error.SkipZigTest;
    const a = std.testing.allocator;
    var pb: [64]u8 = undefined;
    const parent = try std.fmt.bufPrint(&pb, "/tmp/rootlock-absent-{d}", .{linux.getpid()});
    const root = try std.fmt.allocPrint(a, "{s}/site/state", .{parent});
    defer a.free(root);
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, parent)).ptr, 0o700);
    defer {
        _ = linux.fchmodat(fsx.cwd, (sys.z(&zb, parent) catch unreachable).ptr, 0o700);
        fsx.deleteTree(a, fsx.cwd, parent) catch {};
    }
    var detail: []const u8 = "";
    releasePreview(try preview(a, root, 0, &detail));
    try std.testing.expect(fsx.statAt(fsx.cwd, root, false) == error.NotFound);
    _ = linux.fchmodat(fsx.cwd, (try sys.z(&zb, parent)).ptr, 0o555);
    try std.testing.expectError(error.AccessDenied, preview(a, root, 0, &detail));
    try std.testing.expectError(error.AccessDenied, acquire(a, root, 0, &detail));
}
