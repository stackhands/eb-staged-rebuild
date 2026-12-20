//! Directory sealing delegated to `zig_common.dirseal`.
const std = @import("std");
const linux = std.os.linux;
const common = @import("zig_common");
const impl = common.dirseal;

const sys = common.sys;
const fsx = common.fsx;
const atomic = common.atomic;
const Allocator = std.mem.Allocator;

pub const Error = impl.Error;
pub const Ticket = impl.Ticket;
pub const Hold = impl.Hold;

pub const arm = impl.arm;
pub const writeListsBack = impl.writeListsBack;
pub const syncFd = impl.syncFd;
pub const restore = impl.restore;
pub const commit = impl.commit;
pub const holdDirectory = impl.holdDirectory;
pub const writeHeld = impl.writeHeld;
pub const restoreNamed = impl.restoreNamed;
pub const dropNamed = impl.dropNamed;
pub const flushRestored = impl.flushRestored;
pub const finishTree = impl.finishTree;
pub const restoreOwnJournal = impl.restoreOwnJournal;

const Part = struct { dir: []const u8, name: []const u8 };

fn parentOf(path: []const u8) ?Part {
    if (path.len == 0 or std.mem.eql(u8, path, "/")) return null;
    const trimmed = std.mem.trimEnd(u8, path, "/");
    if (trimmed.len == 0) return null;
    const slash = std.mem.lastIndexOfScalar(u8, trimmed, '/') orelse return .{ .dir = ".", .name = trimmed };
    if (slash == 0) return .{ .dir = "/", .name = trimmed[1..] };
    return .{ .dir = trimmed[0..slash], .name = trimmed[slash + 1 ..] };
}

fn osFail(a: Allocator, err: anyerror, path: []const u8, why: *[]const u8) Error {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    why.* = common.pytext.osError(a, err, path) catch return error.OutOfMemory;
    return error.Refused;
}

/// `zig_common.dirseal.finishPath` restores `path` and, only when that
/// journal was applied, drops it. The drop unlinks the child journal before
/// it writes the parent journal back, so a crash between those two leaves
/// no child journal. `dropNamed` on a missing child journal is the repair:
/// it writes the parent list back and flushes, or refuses without a flush.
pub fn finishPath(a: Allocator, path: []const u8, why: *[]const u8) Error!void {
    const up = parentOf(path) orelse return impl.finishPath(a, path, why);
    const journal = std.fmt.allocPrint(a, "{s}/.{s}.ebsr-seal", .{ up.dir, up.name }) catch return error.OutOfMemory;
    defer a.free(journal);
    const had = if (fsx.statAt(fsx.cwd, journal, false)) |_| true else |err| switch (err) {
        error.NotFound => false,
        else => true,
    };
    try impl.finishPath(a, path, why);
    if (had) return;
    const parent = impl.openDirLong(up.dir, false) catch |err| return osFail(a, err, up.dir, why);
    defer sys.close(parent);
    try impl.dropNamed(a, parent, up.name, up.dir, why);
}

fn escapes(base: []const u8) bool {
    return base.len == 0 or std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..") or std.mem.indexOfScalar(u8, base, '/') != null;
}

fn journalRefusal(st: fsx.Stat, euid: linux.uid_t) ?[]const u8 {
    if (!st.isReg()) return "it is not a regular file";
    if (st.uid != euid) return "another user owns it";
    if (st.nlink != 1) return "it has more than one hard link";
    if (st.perm() & 0o022 != 0) return "group or others can write it";
    return null;
}

fn chmodAt(a: Allocator, fd: sys.fd_t, mode: u32, path: []const u8, why: *[]const u8) Error!void {
    while (true) {
        if (sys.result(atomic.ops.fchmod(fd, mode)) catch |err| return osFail(a, err, path, why)) |_| return;
    }
}

fn parseMovedSeal(a: Allocator, text: []const u8, why: *[]const u8) Error!struct { mode: u32, dev: u64, ino: u64, acls: atomic.Acls } {
    var acls: atomic.Acls = .{};
    errdefer acls.deinit(a);
    var lines = std.mem.splitScalar(u8, text, '\n');
    if (!std.mem.eql(u8, lines.next() orelse "", "ebsr-seal 2")) {
        why.* = "a sealed directory journal is unreadable";
        return error.Refused;
    }
    const mode_line = lines.next() orelse "";
    const mode_text = if (std.mem.startsWith(u8, mode_line, "mode ")) mode_line["mode ".len..] else "";
    const mode = std.fmt.parseInt(u32, std.mem.trim(u8, mode_text, " \r"), 10) catch {
        why.* = "a sealed directory journal is unreadable";
        return error.Refused;
    };
    const dev_line = lines.next() orelse "";
    const dev_text = if (std.mem.startsWith(u8, dev_line, "dev ")) dev_line["dev ".len..] else "";
    const dev = std.fmt.parseInt(u64, std.mem.trim(u8, dev_text, " \r"), 10) catch {
        why.* = "a sealed directory journal is unreadable";
        return error.Refused;
    };
    const ino_line = lines.next() orelse "";
    const ino_text = if (std.mem.startsWith(u8, ino_line, "ino ")) ino_line["ino ".len..] else "";
    const ino = std.fmt.parseInt(u64, std.mem.trim(u8, ino_text, " \r"), 10) catch {
        why.* = "a sealed directory journal is unreadable";
        return error.Refused;
    };
    var seen = [_]bool{ false, false, false };
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var parts = std.mem.splitScalar(u8, line, ' ');
        const index_text = parts.next() orelse "";
        const hex = parts.next() orelse {
            why.* = "a sealed directory journal is unreadable";
            return error.Refused;
        };
        const index = std.fmt.parseInt(usize, index_text, 10) catch {
            why.* = "a sealed directory journal is unreadable";
            return error.Refused;
        };
        if (index >= atomic.acl_attributes.len or seen[index]) {
            why.* = "a sealed directory journal is unreadable";
            return error.Refused;
        }
        seen[index] = true;
        if (std.mem.eql(u8, hex, "-")) continue;
        if (hex.len % 2 != 0) {
            why.* = "a sealed directory journal is unreadable";
            return error.Refused;
        }
        const value = a.alloc(u8, hex.len / 2) catch return error.OutOfMemory;
        if (hex.len > 0) {
            _ = std.fmt.hexToBytes(value, hex) catch {
                a.free(value);
                why.* = "a sealed directory journal is unreadable";
                return error.Refused;
            };
        }
        acls.present[index] = value;
    }
    for (seen) |got| if (!got) {
        why.* = "a sealed directory journal is unreadable";
        return error.Refused;
    };
    return .{ .mode = mode & 0o7777, .dev = dev, .ino = ino, .acls = acls };
}

/// Apply the journal `source_parent` holds for `name` onto `fd` when the
/// directory inode has already been renamed away from `source_parent/name`.
/// Binds the journal strictly to `fd`'s `(dev, ino)` and refuses if
/// `source_parent/name` still exists as a different entry.
pub fn restoreMovedNamed(a: Allocator, fd: sys.fd_t, source_parent: sys.fd_t, name: []const u8, path: []const u8, why: *[]const u8) Error!bool {
    if (escapes(name)) {
        why.* = "a seal name escapes its directory";
        return error.Refused;
    }
    if (fsx.statAt(source_parent, name, false)) |_| {
        return impl.restoreNamed(a, fd, source_parent, name, path, why);
    } else |err| switch (err) {
        error.NotFound => {},
        else => return osFail(a, err, path, why),
    }
    const journal = std.fmt.allocPrint(a, ".{s}.ebsr-seal", .{name}) catch return error.OutOfMemory;
    const jfd = sys.openat(source_parent, journal, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true }, 0) catch |err| switch (err) {
        error.NotFound => {
            a.free(journal);
            return false;
        },
        else => |e| {
            a.free(journal);
            return osFail(a, e, path, why);
        },
    };
    defer sys.close(jfd);
    const jst = fsx.fstat(jfd) catch |err| {
        a.free(journal);
        return osFail(a, err, path, why);
    };
    if (journalRefusal(jst, linux.geteuid())) |reason| {
        defer a.free(journal);
        why.* = std.fmt.allocPrint(a, "the journal {s} beside {s} is not a seal this user wrote ({s}); it is left in place and not applied: check it and remove it", .{ journal, path, reason }) catch return error.OutOfMemory;
        return error.Refused;
    }
    const text = fsx.readAll(a, jfd, 1 << 20) catch |err| {
        a.free(journal);
        return osFail(a, err, path, why);
    };
    defer a.free(text);
    const parsed = parseMovedSeal(a, text, why) catch |err| {
        a.free(journal);
        return err;
    };
    const st = fsx.fstat(fd) catch |err| {
        parsed.acls.deinit(a);
        a.free(journal);
        return osFail(a, err, path, why);
    };
    if (st.isLink() or !st.isDir() or st.dev != parsed.dev or st.ino != parsed.ino) {
        parsed.acls.deinit(a);
        a.free(journal);
        why.* = "a seal journal does not name this directory";
        return error.Refused;
    }
    var ticket: Ticket = .{ .mode = parsed.mode, .acls = parsed.acls, .name = journal, .a = a };
    defer ticket.deinit();
    if (st.perm() & 0o200 == 0) try chmodAt(a, fd, st.perm() | 0o300, path, why);
    try impl.restore(a, fd, &ticket, path, why);
    try impl.syncFd(fd, path, why);
    return true;
}
