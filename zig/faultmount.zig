//! A passthrough mount whose directory flush returns EIO.
//! The binary and the hook are the ones the prefix flush test uses.
const std = @import("std");
const linux = std.os.linux;
const common = @import("zig_common");

const sys = common.sys;
const fsx = common.fsx;
const atomic = common.atomic;
const Allocator = std.mem.Allocator;

pub const Mount = struct {
    a: Allocator,
    work: []const u8,
    mnt: []const u8,
    pid: linux.pid_t,

    pub fn stop(self: *Mount) void {
        detach(self.a, self.mnt);
        umountDetach(self.mnt);
        var spins: usize = 0;
        while (spins < 2_000_000) : (spins += 1) {
            if (pollExit(self.pid)) |gone| {
                if (gone != null) break;
            } else |_| {}
        } else {
            _ = linux.kill(self.pid, linux.SIG.KILL);
            var status: i32 = 0;
            while (linux.errno(linux.waitpid(self.pid, &status, 0)) == .INTR) {}
        }
        removeWork(self.a, self.work);
    }
};

/// Mount a passthrough of a fresh backing directory. `fuse_dir` is the
/// mount-absolute path whose flush returns EIO, the same value
/// FAULTFS_FSYNC_DIR takes.
pub fn mount(a: Allocator, label: []const u8, fuse_dir: []const u8) !Mount {
    return mountSkipping(a, label, fuse_dir, 0);
}

/// As `mount`, except the first `skip` flushes of `fuse_dir` succeed and
/// the next one returns EIO.
fn plainLabel(label: []const u8) bool {
    if (label.len == 0 or label.len > 32) return false;
    for (label) |ch| {
        const ok = (ch >= 'A' and ch <= 'Z') or (ch >= 'a' and ch <= 'z') or (ch >= '0' and ch <= '9') or ch == '.' or ch == '_' or ch == '-';
        if (!ok) return false;
    }
    return true;
}

fn umountDetach(mnt: []const u8) void {
    var zb: [sys.path_max:0]u8 = undefined;
    const z = sys.z(&zb, mnt) catch return;
    _ = linux.umount2(z.ptr, linux.MNT.DETACH);
}

/// Delete `work` only when it is a real directory under `/tmp` that this
/// process created. A symlink, a path that walks `..`, or a path outside
/// `/tmp` is left alone.
fn removeWork(a: Allocator, work: []const u8) void {
    const st = fsx.statAt(fsx.cwd, work, false) catch return;
    if (!st.isDir()) return;
    var rb: [sys.path_max]u8 = undefined;
    const real = fsx.realpath(fsx.cwd, work, &rb) catch return;
    if (!std.mem.startsWith(u8, real, "/tmp/ebsr-fsync-")) return;
    if (std.mem.indexOf(u8, real, "/../") != null) return;
    fsx.deleteTree(a, fsx.cwd, real) catch {};
}

pub fn mountSkipping(a: Allocator, label: []const u8, fuse_dir: []const u8, skip: usize) !Mount {
    if (!plainLabel(label)) return error.BadLabel;
    const work = fsx.mkdtemp(a, "/tmp", "ebsr-fsync-") catch return error.WorkDir;
    errdefer removeWork(a, work);
    const back = try std.fs.path.join(a, &.{ work, "back" });
    const mnt_path = try std.fs.path.join(a, &.{ work, "mnt" });
    try atomic.makedirs(back);
    try atomic.makedirs(mnt_path);
    var rb: [sys.path_max]u8 = undefined;
    const mnt = try a.dupe(u8, try fsx.realpath(fsx.cwd, mnt_path, &rb));
    var bb: [sys.path_max]u8 = undefined;
    const backing = try a.dupe(u8, try fsx.realpath(fsx.cwd, back, &bb));
    const bin = try std.fs.path.join(a, &.{ work, "faultfs" });
    const src = try faultfsSource(a);
    const cc_err = try std.fs.path.join(a, &.{ work, "cc.err" });
    const cc_rc = try exec(a, &.{
        "/usr/bin/cc", "-O2",       "-Wall", "-Wextra",
        "-o",          bin,         src,     "-I/usr/include/fuse3",
        "-lfuse3",     "-lpthread",
    }, try baseEnv(a), cc_err);
    if (cc_rc != 0) {
        const detail = readSmall(a, cc_err);
        std.debug.print("faultfs compile failed:\n{s}\n", .{detail});
        return error.Compile;
    }
    const fuse_err = try std.fs.path.join(a, &.{ work, "fuse.err" });
    const child = try spawnFuse(a, bin, backing, mnt, fuse_dir, skip, fuse_err);
    var reaped = false;
    errdefer if (!reaped) {
        _ = linux.kill(child, linux.SIG.KILL);
        var status: i32 = 0;
        while (linux.errno(linux.waitpid(child, &status, 0)) == .INTR) {}
        detach(a, mnt);
        umountDetach(mnt);
    };
    const info = try a.alloc(u8, 1 << 20);
    var spins: usize = 0;
    while (spins < 2_000_000) : (spins += 1) {
        if (pollExit(child)) |gone| {
            if (gone != null) {
                reaped = true;
                std.debug.print("faultfs exited:\n{s}\n", .{readSmall(a, fuse_err)});
                detach(a, mnt);
                umountDetach(mnt);
                return error.FuseExited;
            }
        } else |_| {}
        if (mounted(mnt, info)) return .{ .a = a, .work = work, .mnt = mnt, .pid = child };
    }
    _ = linux.kill(child, linux.SIG.KILL);
    var status: i32 = 0;
    while (linux.errno(linux.waitpid(child, &status, 0)) == .INTR) {}
    reaped = true;
    // A mount the wait missed outlives the killed daemon; detach it so it
    // does not stay in mountinfo for later runs.
    detach(a, mnt);
    umountDetach(mnt);
    std.debug.print("faultfs did not mount:\n{s}\n", .{readSmall(a, fuse_err)});
    return error.FuseTimeout;
}

/// Lazily unmount MNT, whatever state its daemon is in; errors are ignored.
fn detach(a: Allocator, mnt: []const u8) void {
    const umount = [_][]const u8{ "/usr/bin/fusermount3", "-u", "-z", mnt };
    _ = exec(a, &umount, baseEnv(a) catch return, "/dev/null") catch {};
}

fn faultfsSource(a: Allocator) ![]u8 {
    if (sys.openat(fsx.cwd, "tests/faultfs.c", .{ .ACCMODE = .RDONLY }, 0)) |fd| {
        sys.close(fd);
        return a.dupe(u8, "tests/faultfs.c");
    } else |_| {}
    var cwd_buf: [sys.path_max]u8 = undefined;
    const here = fsx.realpath(fsx.cwd, ".", &cwd_buf) catch ".";
    std.debug.print("tests/faultfs.c is not in {s}\n", .{here});
    return error.NoFaultfs;
}

fn baseEnv(a: Allocator) ![*:null]const ?[*:0]const u8 {
    const items = [_]?[*:0]const u8{
        try std.fmt.allocPrintSentinel(a, "PATH=/usr/bin:/bin", .{}, 0),
        try std.fmt.allocPrintSentinel(a, "HOME=/tmp", .{}, 0),
        null,
    };
    const copy = try a.dupe(?[*:0]const u8, &items);
    return @ptrCast(copy.ptr);
}

fn fuseEnv(a: Allocator, fuse_dir: []const u8, skip: usize) ![*:null]const ?[*:0]const u8 {
    const items = [_]?[*:0]const u8{
        try std.fmt.allocPrintSentinel(a, "PATH=/usr/bin:/bin", .{}, 0),
        try std.fmt.allocPrintSentinel(a, "HOME=/tmp", .{}, 0),
        try std.fmt.allocPrintSentinel(a, "FAULTFS_FSYNC_DIR={s}", .{fuse_dir}, 0),
        try std.fmt.allocPrintSentinel(a, "FAULTFS_FSYNC_DIR_SKIP={d}", .{skip}, 0),
        null,
    };
    const copy = try a.dupe(?[*:0]const u8, &items);
    return @ptrCast(copy.ptr);
}

fn redirectStdio(err_path: [*:0]const u8) void {
    const null_fd = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
    if (linux.errno(null_fd) == .SUCCESS) {
        const fd: linux.fd_t = @intCast(null_fd);
        _ = linux.dup2(fd, 0);
        _ = linux.dup2(fd, 1);
        if (fd > 1) _ = linux.close(fd);
    }
    const err_fd = linux.open(err_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    if (linux.errno(err_fd) == .SUCCESS) {
        const fd: linux.fd_t = @intCast(err_fd);
        _ = linux.dup2(fd, 2);
        if (fd != 2) _ = linux.close(fd);
    }
}

fn exec(a: Allocator, argv_in: []const []const u8, envp: [*:null]const ?[*:0]const u8, err_path: []const u8) !u8 {
    var argv_buf: [16]?[*:0]const u8 = undefined;
    if (argv_in.len + 1 > argv_buf.len) return error.TooManyArgs;
    for (argv_in, 0..) |arg, i| argv_buf[i] = try std.fmt.allocPrintSentinel(a, "{s}", .{arg}, 0);
    argv_buf[argv_in.len] = null;
    const err_z = try std.fmt.allocPrintSentinel(a, "{s}", .{err_path}, 0);
    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) return error.Fork;
    if (pid_rc == 0) {
        redirectStdio(err_z);
        _ = linux.execve(argv_buf[0].?, @ptrCast(&argv_buf), envp);
        linux.exit_group(127);
    }
    var status: i32 = 0;
    while (true) {
        const wr = linux.waitpid(@intCast(pid_rc), &status, 0);
        if (linux.errno(wr) == .INTR) continue;
        if (linux.errno(wr) != .SUCCESS) return error.Wait;
        break;
    }
    return exitStatus(status);
}

fn spawnFuse(a: Allocator, bin: []const u8, backing: []const u8, mnt: []const u8, fuse_dir: []const u8, skip: usize, err_path: []const u8) !linux.pid_t {
    const argv_buf = [_:null]?[*:0]const u8{
        try std.fmt.allocPrintSentinel(a, "{s}", .{bin}, 0),
        try std.fmt.allocPrintSentinel(a, "{s}", .{backing}, 0),
        try std.fmt.allocPrintSentinel(a, "{s}", .{mnt}, 0),
    };
    const err_z = try std.fmt.allocPrintSentinel(a, "{s}", .{err_path}, 0);
    const envp = try fuseEnv(a, fuse_dir, skip);
    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) return error.Fork;
    if (pid_rc == 0) {
        redirectStdio(err_z);
        _ = linux.execve(argv_buf[0].?, &argv_buf, envp);
        linux.exit_group(127);
    }
    return @intCast(pid_rc);
}

fn pollExit(pid: linux.pid_t) !?u8 {
    var status: i32 = 0;
    const wr = linux.waitpid(pid, &status, linux.W.NOHANG);
    if (wr == 0) return null;
    if (linux.errno(wr) != .SUCCESS) return error.Wait;
    return try exitStatus(status);
}

fn exitStatus(status: i32) !u8 {
    const bits: u32 = @bitCast(status);
    // A signal is a completed wait. The caller still detaches the mount
    // before it deletes the work tree.
    if (bits & 0x7f != 0) return @intCast(128 + (bits & 0x7f));
    return @intCast((bits >> 8) & 0xff);
}

fn mounted(path: []const u8, buf: []u8) bool {
    const fd = sys.openat(fsx.cwd, "/proc/self/mountinfo", .{ .ACCMODE = .RDONLY }, 0) catch return false;
    defer sys.close(fd);
    // procfs hands out mountinfo about one page per read, so read to EOF.
    var n: usize = 0;
    while (n < buf.len) {
        const got = linux.read(fd, buf.ptr + n, buf.len - n);
        if (linux.errno(got) == .INTR) continue;
        if (linux.errno(got) != .SUCCESS) return false;
        if (got == 0) break;
        n += got;
    }
    if (n == 0) return false;
    var needle: [4096]u8 = undefined;
    const text = std.fmt.bufPrint(&needle, " {s} ", .{path}) catch return false;
    return std.mem.indexOf(u8, buf[0..n], text) != null;
}

fn readSmall(a: Allocator, path: []const u8) []u8 {
    const fd = sys.openat(fsx.cwd, path, .{ .ACCMODE = .RDONLY }, 0) catch return "";
    defer sys.close(fd);
    return fsx.readAll(a, fd, 1 << 16) catch "";
}
