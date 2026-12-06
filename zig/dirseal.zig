//! A directory that is not owner-writable is made so for one rewrite or
//! rename. On a filesystem where chmod replaces an access list, the mode
//! put back afterwards does not put the list back. The mode and the lists
//! are written to a journal beside the directory before the write bit is
//! added, and the directory is flushed only after both are restored.
const std = @import("std");
const linux = std.os.linux;
const common = @import("zig_common");
const pathwalk = @import("pathwalk.zig");

const sys = common.sys;
const fsx = common.fsx;
const atomic = common.atomic;
const pytext = common.pytext;
const Allocator = std.mem.Allocator;

/// Refused, with the reason in the caller's `why`, or out of memory.
pub const Error = error{ Refused, OutOfMemory };

const default_acl = "system.posix_acl_default";

/// The mode and access lists recorded before a directory was made
/// owner-writable. `name` is the journal's basename in the parent.
pub const Ticket = struct {
    mode: u32,
    acls: atomic.Acls,
    name: []const u8,
    a: Allocator,
    live: bool = true,

    /// Free the lists and the journal name. The journal file stays.
    pub fn deinit(self: *Ticket) void {
        if (!self.live) return;
        self.live = false;
        self.acls.deinit(self.a);
        if (self.name.len > 0) self.a.free(self.name);
        self.name = "";
    }
};

/// `fd` is the directory, opened by the caller, and `parent` is the
/// directory that holds it. Both stay open. Null when `fd` is already
/// owner-writable and no journal names it.
pub fn arm(a: Allocator, fd: sys.fd_t, parent: sys.fd_t, name: []const u8, path: []const u8, why: *[]const u8) Error!?Ticket {
    if (escapes(name)) {
        why.* = "a seal name escapes its directory";
        return error.Refused;
    }
    const info = fsx.fstat(fd) catch |err| return osFail(a, err, path, why);
    if (!info.isDir()) {
        why.* = "a sealed directory is not a directory";
        return error.Refused;
    }
    if (try load(a, parent, name, path, why)) |got| {
        if (info.perm() & 0o200 == 0) {
            // The parent may still hold its own journal. Write that journal
            // back before this flush, and leave the journal for its own drop.
            const parent_path = std.fs.path.dirname(path) orelse "/";
            _ = restoreOwnJournal(a, parent, parent_path, why) catch |err| {
                var drop = got;
                drop.deinit();
                return err;
            };
            fsyncAt(parent, parent_path, why) catch |err| {
                var drop = got;
                drop.deinit();
                return err;
            };
            chmodAt(fd, info.perm() | 0o300, path, why) catch |err| {
                var drop = got;
                drop.deinit();
                return err;
            };
        }
        return got;
    }
    if (info.perm() & 0o200 != 0) return null;
    const acls = readDirectory(a, fd, path, why) catch |err| return err;
    const body = formatSeal(a, info.perm(), acls) catch |err| {
        acls.deinit(a);
        return err;
    };
    defer a.free(body);
    const journal = sealFileName(a, name) catch |err| {
        acls.deinit(a);
        return err;
    };
    var held = prepareParent(a, parent, path, why) catch |err| {
        acls.deinit(a);
        a.free(journal);
        return err;
    };
    writeJournal(a, parent, journal, body, held == null, path, why) catch |err| {
        acls.deinit(a);
        a.free(journal);
        if (held) |*h| h.release(why) catch {};
        return err;
    };
    if (held) |*h| h.release(why) catch |err| {
        acls.deinit(a);
        a.free(journal);
        unlinkAt(parent, journal);
        return err;
    };
    chmodAt(fd, info.perm() | 0o300, path, why) catch |err| {
        acls.deinit(a);
        unlinkAt(parent, journal);
        a.free(journal);
        return err;
    };
    return .{ .mode = info.perm(), .acls = acls, .name = journal, .a = a };
}

/// Write `acls` onto `fd` without changing its mode.
pub fn writeListsBack(a: Allocator, fd: sys.fd_t, acls: atomic.Acls, path: []const u8, why: *[]const u8) Error!void {
    return writeLists(a, fd, acls, path, why);
}

/// Flush `fd` through the access-list operations a test can replace.
pub fn syncFd(fd: sys.fd_t, path: []const u8, why: *[]const u8) Error!void {
    return fsyncAt(fd, path, why);
}

/// Write the recorded lists, put the mode back, and write the lists again.
/// A mode change replaces the lists, so the second write is the one that stays.
pub fn restore(a: Allocator, fd: sys.fd_t, ticket: *Ticket, path: []const u8, why: *[]const u8) Error!void {
    try writeLists(a, fd, ticket.acls, path, why);
    try chmodAt(fd, ticket.mode, path, why);
    try writeLists(a, fd, ticket.acls, path, why);
    const st = fsx.fstat(fd) catch |err| return osFail(a, err, path, why);
    if (st.perm() != ticket.mode) {
        why.* = "the mode of a sealed directory did not round-trip";
        return error.Refused;
    }
}

/// Restore `ticket`, flush `fd`, and remove the journal from `parent`.
/// A failed flush leaves the journal. `ticket` is freed on every path.
pub fn commit(a: Allocator, fd: sys.fd_t, parent: sys.fd_t, ticket: *Ticket, path: []const u8, why: *[]const u8) Error!void {
    defer ticket.deinit();
    try restore(a, fd, ticket, path, why);
    try fsyncAt(fd, path, why);
    const parent_path = std.fs.path.dirname(path) orelse "/";
    try dropJournal(a, parent, parent_path, ticket.name, why);
}

/// Open `path` without following its final component. Null when the
/// directory is already owner-writable and has no journal. The hold owns
/// both descriptors.
pub const Hold = struct {
    fd: sys.fd_t,
    parent: sys.fd_t,
    ticket: Ticket,
    a: Allocator,

    /// Restore the mode and access lists, flush the directory, drop the
    /// journal, and close both descriptors.
    pub fn finish(self: *Hold, path: []const u8, why: *[]const u8) Error!void {
        defer self.abandon();
        try commit(self.a, self.fd, self.parent, &self.ticket, path, why);
    }

    /// Close both descriptors and free the ticket. The journal file stays.
    pub fn abandon(self: *Hold) void {
        self.ticket.deinit();
        if (self.fd >= 0) sys.close(self.fd);
        self.fd = -1;
        if (self.parent >= 0) sys.close(self.parent);
        self.parent = -1;
    }
};

/// When `path` is not owner-writable, or a journal names it, hold it.
pub fn holdDirectory(a: Allocator, path: []const u8, why: *[]const u8) Error!?Hold {
    const up = parentOf(path) orelse {
        why.* = "a sealed directory has no parent";
        return error.Refused;
    };
    if (escapes(up.name)) {
        why.* = "a seal name escapes its directory";
        return error.Refused;
    }
    const fd = openNoFollow(path) catch |err| return osFail(a, err, path, why);
    const parent = openNoFollow(up.dir) catch |err| {
        sys.close(fd);
        return osFail(a, err, up.dir, why);
    };
    const ticket = arm(a, fd, parent, up.name, path, why) catch |err| {
        sys.close(fd);
        sys.close(parent);
        return err;
    };
    if (ticket) |got| return .{ .fd = fd, .parent = parent, .ticket = got, .a = a };
    sys.close(fd);
    sys.close(parent);
    return null;
}

/// Replace the file `path` inside `dir`, preserving an existing file's
/// access lists, and do not flush `dir`. The caller flushes `dir` after
/// its own lists are restored.
pub fn writeHeld(a: Allocator, dir: sys.fd_t, path: []const u8, data: []const u8, step: []const u8, faults: atomic.Faults, why: *[]const u8) Error!void {
    const base = std.fs.path.basename(path);
    if (escapes(base)) {
        why.* = "a seal name escapes its directory";
        return error.Refused;
    }
    var meta: ?atomic.Metadata = null;
    defer if (meta) |m| m.deinit(a);
    if (sys.openat(dir, base, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, 0)) |src| {
        defer sys.close(src);
        const info = fsx.fstat(src) catch |err| return osFail(a, err, path, why);
        if (info.isLink()) {
            why.* = try a.print("refusing to replace a symlink: {s}", .{path});
            return error.Refused;
        }
        if (info.isReg()) {
            var inner: atomic.Why = .{};
            const acls = atomic.readAcls(a, src, &inner) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                why.* = if (inner.msg.len > 0) inner.msg else "cannot read access metadata";
                if (inner.msg.len == 0) inner.deinit(a);
                return error.Refused;
            };
            inner.deinit(a);
            meta = .{ .info = info, .acls = acls };
        }
    } else |err| switch (err) {
        error.NotFound => {},
        else => return osFail(a, err, path, why),
    }
    const mode: u32 = if (meta) |m| m.info.perm() else atomic.fileMode(path);
    const tmp = std.fmt.allocPrint(a, ".{s}.{d}.{d}.held", .{ base, linux.getpid(), nextStamp() }) catch return error.OutOfMemory;
    defer a.free(tmp);
    const write_step = std.fmt.allocPrint(a, "{s}.write", .{step}) catch return error.OutOfMemory;
    defer a.free(write_step);
    if (faults.fails(write_step)) return injected(a, write_step, why);
    const fd = sys.openat(dir, tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true }, 0o600) catch |err| return osFail(a, err, path, why);
    var open = true;
    var renamed = false;
    defer if (open) sys.close(fd);
    errdefer if (!renamed) unlinkAt(dir, tmp);
    if (linux.errno(linux.fchmod(fd, @intCast(mode))) != .SUCCESS) return osErrno(a, sys.last_errno, path, why);
    sys.writeAll(fd, data) catch |err| return osFail(a, err, path, why);
    if (meta) |m| try restoreFile(a, fd, m, path, why);
    const sync_step = std.fmt.allocPrint(a, "{s}.fsync", .{step}) catch return error.OutOfMemory;
    defer a.free(sync_step);
    if (faults.fails(sync_step)) return injected(a, sync_step, why);
    try fsyncAt(fd, path, why);
    open = false;
    closeOnce(fd) catch |err| return osFail(a, err, path, why);
    const rename_step = std.fmt.allocPrint(a, "{s}.rename", .{step}) catch return error.OutOfMemory;
    defer a.free(rename_step);
    if (faults.fails(rename_step)) return injected(a, rename_step, why);
    sys.renameat(dir, tmp, dir, base) catch |err| return osFail(a, err, path, why);
    renamed = true;
}

/// Apply the journal `parent` holds for `name` onto `fd`, and flush `fd`.
/// The journal stays. False when there is no journal.
pub fn restoreNamed(a: Allocator, fd: sys.fd_t, parent: sys.fd_t, name: []const u8, path: []const u8, why: *[]const u8) Error!bool {
    var ticket = (try load(a, parent, name, path, why)) orelse return false;
    defer ticket.deinit();
    const st = fsx.fstat(fd) catch |err| return osFail(a, err, path, why);
    // The caller flushes `parent` after the destination parent, and only
    // once a journal naming `parent` has been restored. Flushing here would
    // publish that parent before the destination, and would publish a
    // replaced list when the parent has a journal of its own.
    if (st.perm() & 0o200 == 0) try chmodAt(fd, st.perm() | 0o300, path, why);
    try restore(a, fd, &ticket, path, why);
    try fsyncAt(fd, path, why);
    return true;
}

/// Unlink the journal of `name` from `parent` and flush `parent` once its
/// own lists, when it has a journal, are restored.
pub fn dropNamed(a: Allocator, parent: sys.fd_t, name: []const u8, parent_path: []const u8, why: *[]const u8) Error!void {
    const journal = try sealFileName(a, name);
    defer a.free(journal);
    try dropJournal(a, parent, parent_path, journal, why);
}

/// Flush `fd`. When a journal names `path`, restore that journal first.
pub fn flushRestored(a: Allocator, fd: sys.fd_t, path: []const u8, why: *[]const u8) Error!void {
    const up = parentOf(path) orelse return fsyncAt(fd, path, why);
    const parent = openNoFollow(up.dir) catch |err| return osFail(a, err, up.dir, why);
    defer sys.close(parent);
    if (try load(a, parent, up.name, path, why)) |got| {
        var ticket = got;
        const st = fsx.fstat(fd) catch |err| {
            ticket.deinit();
            return osFail(a, err, path, why);
        };
        if (st.perm() & 0o200 == 0) {
            // Same re-arm flush as `arm`: the parent's own journal goes back first.
            _ = restoreOwnJournal(a, parent, up.dir, why) catch |err| {
                ticket.deinit();
                return err;
            };
            fsyncAt(parent, up.dir, why) catch |err| {
                ticket.deinit();
                return err;
            };
            chmodAt(fd, st.perm() | 0o300, path, why) catch |err| {
                ticket.deinit();
                return err;
            };
        }
        return commit(a, fd, parent, &ticket, path, why);
    }
    try fsyncAt(fd, path, why);
}

/// Restore every journal under `root`, deepest first, then the journal of
/// `root` itself. A seal named `.` or `..` is refused. A final symlink is
/// not followed.
pub fn finishTree(a: Allocator, root: []const u8, why: *[]const u8) Error!void {
    const fd = openNoFollow(root) catch |err| return osFail(a, err, root, why);
    defer sys.close(fd);
    var found: std.ArrayList([]const u8) = .empty;
    defer {
        for (found.items) |p| a.free(p);
        found.deinit(a);
    }
    try collect(a, fd, root, &found, why);
    std.mem.sort([]const u8, found.items, {}, deeper);
    for (found.items) |p| try finishPath(a, p, why);
    try finishPath(a, root, why);
}

/// Restore the journal of `path` when one is present, and flush `path`.
pub fn finishPath(a: Allocator, path: []const u8, why: *[]const u8) Error!void {
    const up = parentOf(path) orelse return;
    if (escapes(up.name)) {
        why.* = "a seal name escapes its directory";
        return error.Refused;
    }
    const fd = openNoFollow(path) catch |err| return osFail(a, err, path, why);
    defer sys.close(fd);
    const parent = openNoFollow(up.dir) catch |err| return osFail(a, err, up.dir, why);
    defer sys.close(parent);
    _ = try restoreNamed(a, fd, parent, up.name, path, why);
    try dropNamed(a, parent, up.name, up.dir, why);
}

fn deeper(_: void, left: []const u8, right: []const u8) bool {
    if (left.len != right.len) return left.len > right.len;
    return std.mem.order(u8, left, right) == .lt;
}

fn collect(a: Allocator, fd: sys.fd_t, dir_path: []const u8, found: *std.ArrayList([]const u8), why: *[]const u8) Error!void {
    var it = fsx.DirIter.init(a, fd) catch return error.OutOfMemory;
    defer it.deinit(a);
    var subs: std.ArrayList([]const u8) = .empty;
    defer {
        for (subs.items) |p| a.free(p);
        subs.deinit(a);
    }
    while (true) {
        const entry = it.next() catch |err| return osFail(a, err, dir_path, why);
        const item = entry orelse break;
        if (item.name.len == 0 or std.mem.eql(u8, item.name, ".") or std.mem.eql(u8, item.name, "..")) continue;
        if (sealedBase(item.name)) |base| {
            if (escapes(base)) {
                why.* = "a seal name escapes its directory";
                return error.Refused;
            }
            const child = std.fs.path.join(a, &.{ dir_path, base }) catch return error.OutOfMemory;
            found.append(a, child) catch return error.OutOfMemory;
            continue;
        }
        const st = fsx.statAt(fd, item.name, false) catch |err| {
            if (err == error.NotFound) continue;
            const child = std.fs.path.join(a, &.{ dir_path, item.name }) catch return error.OutOfMemory;
            defer a.free(child);
            return osFail(a, err, child, why);
        };
        if (!st.isDir() or st.isLink()) continue;
        const child = std.fs.path.join(a, &.{ dir_path, item.name }) catch return error.OutOfMemory;
        subs.append(a, child) catch return error.OutOfMemory;
    }
    for (subs.items) |child| {
        const sub = openAt(fd, child) catch |err| return osFail(a, err, child, why);
        defer sys.close(sub);
        try collect(a, sub, child, found, why);
    }
}

fn openAt(dir: sys.fd_t, path: []const u8) sys.Error!sys.fd_t {
    const base = std.fs.path.basename(path);
    return sys.openat(dir, base, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
}

const ParentHold = struct {
    a: Allocator,
    parent_fd: sys.fd_t,
    gfd: sys.fd_t,
    ticket: Ticket,
    path: []const u8,

    fn release(self: *ParentHold, why: *[]const u8) Error!void {
        defer {
            self.ticket.deinit();
            if (self.gfd >= 0) sys.close(self.gfd);
            self.gfd = -1;
        }
        try commit(self.a, self.parent_fd, self.gfd, &self.ticket, self.path, why);
    }
};

fn prepareParent(a: Allocator, parent_fd: sys.fd_t, child_path: []const u8, why: *[]const u8) Error!?ParentHold {
    const parent = parentOf(child_path) orelse return null;
    const st = fsx.fstat(parent_fd) catch |err| return osFail(a, err, parent.dir, why);
    const up = parentOf(parent.dir) orelse {
        if (st.perm() & 0o200 == 0) {
            why.* = "a sealed directory has no parent";
            return error.Refused;
        }
        return null;
    };
    // The parent is already owner-writable. Leave its mode and its journal
    // alone: committing them here would put a recorded 0555 back before the
    // caller renames out of this parent or unlinks a journal.
    if (st.perm() & 0o200 != 0) return null;
    const gfd = openNoFollow(up.dir) catch |err| return osFail(a, err, up.dir, why);
    const ticket = arm(a, parent_fd, gfd, up.name, parent.dir, why) catch |err| {
        sys.close(gfd);
        return err;
    };
    if (ticket == null) {
        sys.close(gfd);
        return null;
    }
    return .{
        .a = a,
        .parent_fd = parent_fd,
        .gfd = gfd,
        .ticket = ticket.?,
        .path = parent.dir,
    };
}

fn load(a: Allocator, parent: sys.fd_t, name: []const u8, path: []const u8, why: *[]const u8) Error!?Ticket {
    const journal = try sealFileName(a, name);
    const fd = sys.openat(parent, journal, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, 0) catch |err| switch (err) {
        error.NotFound => {
            a.free(journal);
            return null;
        },
        else => |e| {
            a.free(journal);
            return osFail(a, e, path, why);
        },
    };
    defer sys.close(fd);
    const text = fsx.readAll(a, fd, 1 << 20) catch |err| {
        a.free(journal);
        return osFail(a, err, path, why);
    };
    defer a.free(text);
    const parsed = parseSeal(a, text, why) catch |err| {
        a.free(journal);
        return err;
    };
    return .{ .mode = parsed.mode, .acls = parsed.acls, .name = journal, .a = a };
}

fn formatSeal(a: Allocator, mode: u32, acls: atomic.Acls) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.print(a, "ebsr-seal 1\nmode {d}\n", .{mode});
    const hexdigits = "0123456789abcdef";
    for (acls.present, 0..) |present, i| {
        if (present) |value| {
            try out.print(a, "{d} ", .{i});
            for (value) |byte| {
                try out.append(a, hexdigits[byte >> 4]);
                try out.append(a, hexdigits[byte & 0xf]);
            }
            try out.append(a, '\n');
        } else try out.print(a, "{d} -\n", .{i});
    }
    return out.toOwnedSlice(a) catch return error.OutOfMemory;
}

fn parseSeal(a: Allocator, text: []const u8, why: *[]const u8) Error!struct { mode: u32, acls: atomic.Acls } {
    var acls: atomic.Acls = .{};
    errdefer acls.deinit(a);
    var lines = std.mem.splitScalar(u8, text, '\n');
    if (!std.mem.eql(u8, lines.next() orelse "", "ebsr-seal 1")) {
        why.* = "a sealed directory journal is unreadable";
        return error.Refused;
    }
    const mode_line = lines.next() orelse "";
    const mode_text = if (std.mem.startsWith(u8, mode_line, "mode ")) mode_line["mode ".len..] else "";
    const mode = std.fmt.parseInt(u32, std.mem.trim(u8, mode_text, " \r"), 10) catch {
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
    return .{ .mode = mode, .acls = acls };
}

fn writeJournal(a: Allocator, dir: sys.fd_t, name: []const u8, body: []const u8, sync_dir: bool, path: []const u8, why: *[]const u8) Error!void {
    const tmp = std.fmt.allocPrint(a, ".{s}.{d}.{d}.tmp", .{ name, linux.getpid(), nextStamp() }) catch return error.OutOfMemory;
    defer a.free(tmp);
    const fd = sys.openat(dir, tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true }, 0o600) catch |err| return osFail(a, err, path, why);
    var open = true;
    defer if (open) sys.close(fd);
    errdefer unlinkAt(dir, tmp);
    if (linux.errno(linux.fchmod(fd, 0o600)) != .SUCCESS) return osErrno(a, sys.last_errno, path, why);
    sys.writeAll(fd, body) catch |err| return osFail(a, err, path, why);
    try fsyncAt(fd, path, why);
    open = false;
    closeOnce(fd) catch |err| return osFail(a, err, path, why);
    sys.renameat(dir, tmp, dir, name) catch |err| return osFail(a, err, path, why);
    if (sync_dir) {
        const parent_path = std.fs.path.dirname(path) orelse "/";
        _ = try restoreOwnJournal(a, dir, parent_path, why);
        try fsyncAt(dir, parent_path, why);
    }
}

/// Write the access list recorded for `parent_path` back onto `parent`.
/// The live mode is left as it is, so a directory that is owner-writable
/// for an in-progress rename stays writable. The journal file stays until
/// the drop that already removes it. A parent with no journal is unchanged,
/// and the result is false.
pub fn restoreOwnJournal(a: Allocator, parent: sys.fd_t, parent_path: []const u8, why: *[]const u8) Error!bool {
    const up = parentOf(parent_path) orelse return false;
    if (escapes(up.name)) {
        why.* = "a seal name escapes its directory";
        return error.Refused;
    }
    const gfd = openNoFollow(up.dir) catch |err| switch (err) {
        error.NotFound => return false,
        else => |e| return osFail(a, e, up.dir, why),
    };
    defer sys.close(gfd);
    var ticket = (try load(a, gfd, up.name, parent_path, why)) orelse return false;
    defer ticket.deinit();
    const st = fsx.fstat(parent) catch |err| return osFail(a, err, parent_path, why);
    const mode = st.perm();
    if (mode & 0o200 == 0) {
        try chmodAt(parent, mode | 0o300, parent_path, why);
        // This write stores the recorded bytes from the journal. The chmod
        // below restores the live mode, and the following write fits the list.
        writeLists(a, parent, ticket.acls, parent_path, why) catch |err| {
            chmodAt(parent, mode, parent_path, why) catch {};
            return err;
        };
        try chmodAt(parent, mode, parent_path, why);
    }
    // A POSIX access list stores the live mode in its owner, mask and other
    // entries. Writing the recorded bytes would clear an owner write bit the
    // journal's mode does not have, and the next create in this parent would
    // be refused. Keep those entries equal to the live mode and restore the
    // named entries. An NFSv4 list has no mode bits, so it is written as recorded.
    const lists = try listsForLiveMode(a, ticket.acls, mode);
    defer if (posixAccessSlot()) |index| if (lists.present[index]) |bytes| {
        const original = ticket.acls.present[index];
        if (original == null or bytes.ptr != original.?.ptr) a.free(bytes);
    };
    try writeLists(a, parent, lists, parent_path, why);
    return true;
}

fn posixAccessSlot() ?usize {
    for (atomic.acl_attributes, 0..) |name, i| if (std.mem.eql(u8, name, "system.posix_acl_access")) return i;
    return null;
}

/// Copy `acls`, rewriting a POSIX access list so its class entries match
/// `mode`. The copy shares every other attribute with `acls`. When the POSIX
/// list is absent, or an earlier attribute is the one `writeLists` stores,
/// `acls` is returned unchanged.
fn listsForLiveMode(a: Allocator, acls: atomic.Acls, mode: u32) Error!atomic.Acls {
    const index = posixAccessSlot() orelse return acls;
    const raw = acls.present[index] orelse return acls;
    for (acls.present[0..index]) |earlier| if (earlier != null) return acls;
    const fitted = a.dupe(u8, raw) catch return error.OutOfMemory;
    errdefer a.free(fitted);
    fitPosixClassBits(fitted, mode);
    var out = acls;
    out.present[index] = fitted;
    return out;
}

fn fitPosixClassBits(bytes: []u8, mode: u32) void {
    if (bytes.len < 4) return;
    if (std.mem.readInt(u32, bytes[0..4], .little) != 2) return;
    var has_mask = false;
    var off: usize = 4;
    while (off + 8 <= bytes.len) : (off += 8) {
        if (std.mem.readInt(u16, bytes[off..][0..2], .little) == 0x10) has_mask = true;
    }
    off = 4;
    while (off + 8 <= bytes.len) : (off += 8) {
        const tag = std.mem.readInt(u16, bytes[off..][0..2], .little);
        var perm: ?u16 = null;
        if (tag == 0x01) perm = @intCast((mode >> 6) & 7);
        if (tag == 0x10) perm = @intCast((mode >> 3) & 7);
        if (tag == 0x20) perm = @intCast(mode & 7);
        if (tag == 0x04 and !has_mask) perm = @intCast((mode >> 3) & 7);
        if (perm) |value| std.mem.writeInt(u16, bytes[off + 2 ..][0..2], value, .little);
    }
}

fn dropJournal(a: Allocator, parent: sys.fd_t, parent_path: []const u8, journal: []const u8, why: *[]const u8) Error!void {
    sys.unlinkat(parent, journal, 0) catch |err| switch (err) {
        // The child journal is already gone. An earlier call can have
        // unlinked it and then failed the write-back. Retry that write-back
        // from the parent's own journal, and flush only when one was there.
        error.NotFound => {
            if (try restoreOwnJournal(a, parent, parent_path, why)) try fsyncAt(parent, parent_path, why);
            return;
        },
        error.AccessDenied => return dropLocked(a, parent, parent_path, journal, why),
        else => |e| return osFail(a, e, parent_path, why),
    };
    // Unlink while `parent` is still writable, then put its own journal
    // back before the flush. That journal is not dropped here.
    _ = try restoreOwnJournal(a, parent, parent_path, why);
    try fsyncAt(parent, parent_path, why);
}

/// `parent` refused the unlink.
/// When a journal names `parent`, remove the child journal, then put the
/// recorded mode and lists back before the flush.
/// When no journal names `parent`, the mode stays, and the flush runs only
/// when this call removed the child journal.
fn dropLocked(a: Allocator, parent: sys.fd_t, parent_path: []const u8, journal: []const u8, why: *[]const u8) Error!void {
    const up = parentOf(parent_path) orelse {
        why.* = "a sealed directory has no parent";
        return error.Refused;
    };
    const gfd = openNoFollow(up.dir) catch |err| return osFail(a, err, up.dir, why);
    defer sys.close(gfd);
    var ticket = (try arm(a, parent, gfd, up.name, parent_path, why)) orelse {
        sys.unlinkat(parent, journal, 0) catch |err| switch (err) {
            error.NotFound => return,
            else => |e| return osFail(a, e, parent_path, why),
        };
        _ = try restoreOwnJournal(a, parent, parent_path, why);
        return fsyncAt(parent, parent_path, why);
    };
    sys.unlinkat(parent, journal, 0) catch |err| switch (err) {
        error.NotFound => {},
        else => |e| {
            ticket.deinit();
            return osFail(a, e, parent_path, why);
        },
    };
    return commit(a, parent, gfd, &ticket, parent_path, why);
}

fn writeLists(a: Allocator, fd: sys.fd_t, want: atomic.Acls, path: []const u8, why: *[]const u8) Error!void {
    const now = try readDirectory(a, fd, path, why);
    defer now.deinit(a);
    if (!now.eql(want)) {
        for (want.present, 0..) |present, i| if (present) |value| {
            const failed = xattrSet(fd, atomic.acl_attributes[i], value);
            if (failed != .SUCCESS) return osErrno(a, failed, path, why);
            break;
        };
    }
    for (0..atomic.acl_attributes.len) |_| {
        const present = try readDirectory(a, fd, path, why);
        defer present.deinit(a);
        var extra: ?usize = null;
        for (present.present, want.present, 0..) |have, wanted, i| if (have != null and wanted == null) {
            extra = i;
            break;
        };
        const i = extra orelse break;
        const failed = xattrRemove(fd, atomic.acl_attributes[i]);
        if (failed != .SUCCESS) return osErrno(a, failed, path, why);
    }
    const after = try readDirectory(a, fd, path, why);
    defer after.deinit(a);
    if (!after.eql(want)) {
        why.* = "the access list of a sealed directory did not round-trip";
        return error.Refused;
    }
}

fn restoreFile(a: Allocator, fd: sys.fd_t, meta: atomic.Metadata, path: []const u8, why: *[]const u8) Error!void {
    _ = path;
    if (linux.errno(atomic.ops.fchown(fd, meta.info.uid, meta.info.gid)) != .SUCCESS) {
        why.* = "cannot preserve ownership of a rewritten file";
        return error.Refused;
    }
    if (linux.errno(atomic.ops.fchmod(fd, meta.info.perm())) != .SUCCESS) {
        why.* = "cannot preserve the mode of a rewritten file";
        return error.Refused;
    }
    var inner: atomic.Why = .{};
    const now = atomic.readAcls(a, fd, &inner) catch {
        why.* = if (inner.msg.len > 0) inner.msg else "cannot read access metadata";
        return error.Refused;
    };
    defer now.deinit(a);
    if (!now.eql(meta.acls)) {
        for (meta.acls.present, 0..) |present, i| if (present) |value| {
            if (linux.errno(atomic.ops.fsetxattr(fd, atomic.acl_attributes[i], value)) != .SUCCESS) {
                why.* = "cannot preserve access control of a rewritten file";
                return error.Refused;
            }
            break;
        };
    }
    for (0..atomic.acl_attributes.len) |_| {
        const present = atomic.readAcls(a, fd, &inner) catch {
            why.* = if (inner.msg.len > 0) inner.msg else "cannot read access metadata";
            return error.Refused;
        };
        defer present.deinit(a);
        var extra: ?usize = null;
        for (present.present, meta.acls.present, 0..) |have, wanted, i| if (have != null and wanted == null) {
            extra = i;
            break;
        };
        const i = extra orelse break;
        if (linux.errno(atomic.ops.fremovexattr(fd, atomic.acl_attributes[i])) != .SUCCESS) {
            why.* = "cannot preserve access control of a rewritten file";
            return error.Refused;
        }
    }
}

fn readDirectory(a: Allocator, fd: sys.fd_t, path: []const u8, why: *[]const u8) Error!atomic.Acls {
    const before = fsx.fstat(fd) catch |err| return osFail(a, err, path, why);
    const acls = try readOnce(a, fd, path, why);
    errdefer acls.deinit(a);
    const again = try readOnce(a, fd, path, why);
    defer again.deinit(a);
    const after = fsx.fstat(fd) catch |err| return osFail(a, err, path, why);
    if (!acls.eql(again) or !sameStat(before, after)) {
        why.* = "access metadata changed during inspection";
        return error.Refused;
    }
    return acls;
}

fn sameStat(x: fsx.Stat, y: fsx.Stat) bool {
    return x.dev == y.dev and x.ino == y.ino and x.uid == y.uid and x.gid == y.gid and x.mode == y.mode and x.ctime.sec == y.ctime.sec and x.ctime.nsec == y.ctime.nsec;
}

fn readOnce(a: Allocator, fd: sys.fd_t, path: []const u8, why: *[]const u8) Error!atomic.Acls {
    var buf: [64 * 1024]u8 = undefined;
    const n = while (true) {
        const rc = atomic.ops.flistxattr(fd, &buf);
        if (linux.errno(rc) == .INTR) continue;
        if (linux.errno(rc) != .SUCCESS) return osErrno(a, linux.errno(rc), path, why);
        break rc;
    };
    var listed = [_]bool{ false, false, false };
    var it = std.mem.splitScalar(u8, buf[0..n], 0);
    while (it.next()) |attr| {
        if (attr.len == 0 or std.mem.eql(u8, attr, default_acl)) continue;
        var known = false;
        for (atomic.acl_attributes, 0..) |acl, i| if (std.mem.eql(u8, acl, attr)) {
            listed[i] = true;
            known = true;
        };
        if (!known and std.mem.startsWith(u8, attr, "system.")) {
            why.* = try a.print("unsupported access-control attribute {s}", .{attr});
            return error.Refused;
        }
    }
    var acls: atomic.Acls = .{};
    errdefer acls.deinit(a);
    for (atomic.acl_attributes, 0..) |name, i| {
        const rc = xattrGet(fd, name, &buf);
        const e = linux.errno(rc);
        if (e == .SUCCESS) {
            acls.present[i] = a.dupe(u8, buf[0..rc]) catch return error.OutOfMemory;
            continue;
        }
        if (listed[i]) {
            if (e == .NODATA) {
                why.* = try a.print("{s} was listed but is no longer readable", .{name});
                return error.Refused;
            }
            return osErrno(a, e, path, why);
        }
        if (e == .NODATA or e == .OPNOTSUPP) continue;
        if (e == .INVAL and isNfs4(name) and listed[2]) continue;
        return osErrno(a, e, path, why);
    }
    return acls;
}

fn isNfs4(name: []const u8) bool {
    return std.mem.eql(u8, name, "system.gpfs_nfs4_acl") or std.mem.eql(u8, name, "system.nfs4_acl");
}

fn xattrGet(fd: sys.fd_t, name: [:0]const u8, buf: []u8) usize {
    while (true) {
        const rc = atomic.ops.fgetxattr(fd, name, buf);
        if (linux.errno(rc) != .INTR) return rc;
    }
}

fn xattrSet(fd: sys.fd_t, name: [:0]const u8, value: []const u8) linux.E {
    while (true) {
        const failed = linux.errno(atomic.ops.fsetxattr(fd, name, value));
        if (failed != .INTR) return failed;
    }
}

fn xattrRemove(fd: sys.fd_t, name: [:0]const u8) linux.E {
    while (true) {
        const failed = linux.errno(atomic.ops.fremovexattr(fd, name));
        if (failed != .INTR) return failed;
    }
}

fn chmodAt(fd: sys.fd_t, mode: u32, path: []const u8, why: *[]const u8) Error!void {
    while (true) {
        const failed = linux.errno(atomic.ops.fchmod(fd, mode));
        if (failed == .INTR) continue;
        if (failed != .SUCCESS) return osErrno(std.heap.page_allocator, failed, path, why);
        return;
    }
}

fn fsyncAt(fd: sys.fd_t, path: []const u8, why: *[]const u8) Error!void {
    while (true) {
        const failed = linux.errno(atomic.ops.fsync(fd));
        if (failed == .INTR) continue;
        if (failed != .SUCCESS) return osErrno(std.heap.page_allocator, failed, path, why);
        return;
    }
}

fn closeOnce(fd: sys.fd_t) sys.Error!void {
    if (try sys.result(atomic.ops.close(fd))) |_| return;
}

fn unlinkAt(dir: sys.fd_t, name: []const u8) void {
    const saved = sys.last_errno;
    defer sys.last_errno = saved;
    sys.unlinkat(dir, name, 0) catch {};
}

fn sealFileName(a: Allocator, name: []const u8) Error![]u8 {
    return std.fmt.allocPrint(a, ".{s}.ebsr-seal", .{name}) catch error.OutOfMemory;
}

fn sealedBase(name: []const u8) ?[]const u8 {
    const suffix = ".ebsr-seal";
    if (name.len < suffix.len + 1 or name[0] != '.') return null;
    if (!std.mem.endsWith(u8, name, suffix)) return null;
    return name[1 .. name.len - suffix.len];
}

fn escapes(base: []const u8) bool {
    return base.len == 0 or std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..") or std.mem.indexOfScalar(u8, base, '/') != null;
}

const Part = struct { dir: []const u8, name: []const u8 };

fn parentOf(path: []const u8) ?Part {
    if (path.len == 0 or std.mem.eql(u8, path, "/")) return null;
    const trimmed = std.mem.trimEnd(u8, path, "/");
    if (trimmed.len == 0) return null;
    const slash = std.mem.lastIndexOfScalar(u8, trimmed, '/') orelse return .{ .dir = ".", .name = trimmed };
    if (slash == 0) return .{ .dir = "/", .name = trimmed[1..] };
    return .{ .dir = trimmed[0..slash], .name = trimmed[slash + 1 ..] };
}

fn openNoFollow(path: []const u8) sys.Error!sys.fd_t {
    return pathwalk.openDir(path, false);
}

fn osErrno(a: Allocator, e: linux.E, path: []const u8, why: *[]const u8) Error {
    why.* = pytext.osErrorErrno(a, e, path) catch return error.OutOfMemory;
    return error.Refused;
}

fn osFail(a: Allocator, err: anyerror, path: []const u8, why: *[]const u8) Error {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    why.* = pytext.osError(a, err, path) catch return error.OutOfMemory;
    return error.Refused;
}

var stamp_seq: u32 = 0;

fn nextStamp() u32 {
    stamp_seq += 1;
    return stamp_seq;
}

fn injected(a: Allocator, step: []const u8, why: *[]const u8) Error {
    why.* = std.fmt.allocPrint(a, "[Errno 5] injected failure at {s}", .{step}) catch return error.OutOfMemory;
    return error.Refused;
}

fn writePosixEntry(buf: []u8, off: *usize, tag: u16, perm: u16, id: u32) void {
    std.mem.writeInt(u16, buf[off.*..][0..2], tag, .little);
    std.mem.writeInt(u16, buf[off.* + 2 ..][0..2], perm, .little);
    std.mem.writeInt(u32, buf[off.* + 4 ..][0..4], id, .little);
    off.* += 8;
}

fn chmodPath(path: []const u8, mode: u32) !void {
    var zbuf: [sys.path_max:0]u8 = undefined;
    if (linux.errno(linux.fchmodat(fsx.cwd, (try sys.z(&zbuf, path)).ptr, mode)) != .SUCCESS) return error.TestUnexpectedResult;
}

fn setPosix(path: []const u8, value: []const u8) !void {
    var zbuf: [sys.path_max:0]u8 = undefined;
    const name: [:0]const u8 = "system.posix_acl_access";
    const rc = linux.setxattr((try sys.z(&zbuf, path)).ptr, name.ptr, value.ptr, value.len, 0);
    if (linux.errno(rc) != .SUCCESS) {
        std.debug.print("setxattr {s}: {}\n", .{ path, linux.errno(rc) });
        return error.TestUnexpectedResult;
    }
}

fn readPosix(a: Allocator, path: []const u8) ![]u8 {
    var zbuf: [sys.path_max:0]u8 = undefined;
    var buf: [256]u8 = undefined;
    const name: [:0]const u8 = "system.posix_acl_access";
    const n = linux.getxattr((try sys.z(&zbuf, path)).ptr, name.ptr, &buf, buf.len);
    if (linux.errno(n) != .SUCCESS) {
        std.debug.print("getxattr {s}: {}\n", .{ path, linux.errno(n) });
        return error.TestUnexpectedResult;
    }
    return a.dupe(u8, buf[0..n]) catch error.OutOfMemory;
}

fn namedUserPerm(bytes: []const u8, id: u32) ?u16 {
    if (bytes.len < 4) return null;
    var off: usize = 4;
    while (off + 8 <= bytes.len) : (off += 8) {
        const tag = std.mem.readInt(u16, bytes[off..][0..2], .little);
        const perm = std.mem.readInt(u16, bytes[off + 2 ..][0..2], .little);
        const ident = std.mem.readInt(u32, bytes[off + 4 ..][0..4], .little);
        if (tag == 0x02 and ident == id) return perm;
    }
    return null;
}

fn writeBytesAt(path: []const u8, body: []const u8) !void {
    const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    defer sys.close(fd);
    try sys.writeAll(fd, body);
}

fn mkdirPath(path: []const u8) !void {
    var zbuf: [sys.path_max:0]u8 = undefined;
    if (linux.errno(linux.mkdirat(fsx.cwd, (try sys.z(&zbuf, path)).ptr, 0o755)) != .SUCCESS) return error.TestUnexpectedResult;
}

test "an owner-writable parent keeps its mode when its journal records a POSIX access list" {
    try std.testing.expect(linux.geteuid() != 0);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var rb: [96]u8 = undefined;
    const root = try std.fmt.bufPrint(&rb, "/tmp/dirseal-posix-{d}", .{linux.getpid()});
    const parent = try std.fmt.allocPrint(a, "{s}/parent", .{root});
    const child = try std.fmt.allocPrint(a, "{s}/child", .{parent});
    const journal = try std.fmt.allocPrint(a, "{s}/.parent.ebsr-seal", .{root});
    defer {
        chmodPath(parent, 0o755) catch {};
        fsx.deleteTree(a, fsx.cwd, root) catch {};
    }
    try atomic.makedirs(parent);
    var acl_buf: [44]u8 = undefined;
    std.mem.writeInt(u32, acl_buf[0..4], 2, .little);
    var at: usize = 4;
    writePosixEntry(&acl_buf, &at, 0x01, 7, 0xffffffff);
    writePosixEntry(&acl_buf, &at, 0x02, 7, 65534);
    writePosixEntry(&acl_buf, &at, 0x04, 5, 0xffffffff);
    writePosixEntry(&acl_buf, &at, 0x10, 7, 0xffffffff);
    writePosixEntry(&acl_buf, &at, 0x20, 5, 0xffffffff);
    try setPosix(parent, &acl_buf);
    try chmodPath(parent, 0o555);
    const recorded = try readPosix(a, parent);
    try std.testing.expect(namedUserPerm(recorded, 65534) != null);
    try chmodPath(parent, 0o755);
    // The live list is gone, so the write-back has to store the fitted bytes.
    {
        var zbuf: [sys.path_max:0]u8 = undefined;
        const name: [:0]const u8 = "system.posix_acl_access";
        const rc = linux.removexattr((try sys.z(&zbuf, parent)).ptr, name.ptr);
        if (linux.errno(rc) != .SUCCESS) return error.TestUnexpectedResult;
    }
    var slot: usize = 0;
    for (atomic.acl_attributes, 0..) |name, i| if (std.mem.eql(u8, name, "system.posix_acl_access")) {
        slot = i;
    };
    var acls: atomic.Acls = .{};
    acls.present[slot] = recorded;
    const body = try formatSeal(a, 0o555, acls);
    defer a.free(body);
    try writeBytesAt(journal, body);
    const fd = try sys.openat(fsx.cwd, parent, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
    defer sys.close(fd);
    var why: []const u8 = "";
    const restored = restoreOwnJournal(a, fd, parent, &why) catch |err| {
        std.debug.print("restoreOwnJournal {s}: {s}\n", .{ @errorName(err), why });
        return err;
    };
    try std.testing.expect(restored);
    const mode = (try fsx.fstat(fd)).perm();
    if (mode != 0o755) {
        std.debug.print("parent mode {o} after the list write-back\n", .{mode});
        return error.TestUnexpectedResult;
    }
    const after = try readPosix(a, parent);
    const named = namedUserPerm(after, 65534) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 7), named);
    try mkdirPath(child);
}

fn tagPerm(bytes: []const u8, tag: u16) ?u16 {
    if (bytes.len < 4) return null;
    var off: usize = 4;
    while (off + 8 <= bytes.len) : (off += 8) {
        const got = std.mem.readInt(u16, bytes[off..][0..2], .little);
        const perm = std.mem.readInt(u16, bytes[off + 2 ..][0..2], .little);
        if (got == tag) return perm;
    }
    return null;
}

test "a non-writable parent keeps its mode when its journal records a POSIX access list" {
    try std.testing.expect(linux.geteuid() != 0);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var rb: [96]u8 = undefined;
    const root = try std.fmt.bufPrint(&rb, "/tmp/dirseal-posix-ro-{d}", .{linux.getpid()});
    const parent = try std.fmt.allocPrint(a, "{s}/parent", .{root});
    const child = try std.fmt.allocPrint(a, "{s}/child", .{parent});
    const journal = try std.fmt.allocPrint(a, "{s}/.parent.ebsr-seal", .{root});
    defer {
        chmodPath(parent, 0o755) catch {};
        fsx.deleteTree(a, fsx.cwd, root) catch {};
    }
    try atomic.makedirs(parent);
    var acl_buf: [44]u8 = undefined;
    std.mem.writeInt(u32, acl_buf[0..4], 2, .little);
    var at: usize = 4;
    writePosixEntry(&acl_buf, &at, 0x01, 7, 0xffffffff);
    writePosixEntry(&acl_buf, &at, 0x02, 7, 65534);
    writePosixEntry(&acl_buf, &at, 0x04, 5, 0xffffffff);
    writePosixEntry(&acl_buf, &at, 0x10, 7, 0xffffffff);
    writePosixEntry(&acl_buf, &at, 0x20, 5, 0xffffffff);
    try setPosix(parent, &acl_buf);
    try chmodPath(parent, 0o555);
    const recorded = try readPosix(a, parent);
    try std.testing.expectEqual(@as(u16, 7), namedUserPerm(recorded, 65534).?);
    // The live list is removed while the parent is briefly writable, then the
    // live mode goes back to 0555. The journal still holds the 0555 bytes.
    // The first write in the non-writable branch stores those bytes, which
    // the following chmod and the fitted write replace. The mode stays 0555.
    try chmodPath(parent, 0o755);
    {
        var zbuf: [sys.path_max:0]u8 = undefined;
        const name: [:0]const u8 = "system.posix_acl_access";
        const rc = linux.removexattr((try sys.z(&zbuf, parent)).ptr, name.ptr);
        if (linux.errno(rc) != .SUCCESS) return error.TestUnexpectedResult;
    }
    try chmodPath(parent, 0o555);
    var slot: usize = 0;
    for (atomic.acl_attributes, 0..) |name, i| if (std.mem.eql(u8, name, "system.posix_acl_access")) {
        slot = i;
    };
    var acls: atomic.Acls = .{};
    acls.present[slot] = recorded;
    const body = try formatSeal(a, 0o555, acls);
    defer a.free(body);
    try writeBytesAt(journal, body);
    const fd = try sys.openat(fsx.cwd, parent, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
    defer sys.close(fd);
    var why: []const u8 = "";
    const restored = restoreOwnJournal(a, fd, parent, &why) catch |err| {
        std.debug.print("restoreOwnJournal {s}: {s}\n", .{ @errorName(err), why });
        return err;
    };
    try std.testing.expect(restored);
    const mode = (try fsx.fstat(fd)).perm();
    if (mode != 0o555) {
        std.debug.print("parent mode {o} after the non-writable list write-back\n", .{mode});
        return error.TestUnexpectedResult;
    }
    const after = try readPosix(a, parent);
    const named = namedUserPerm(after, 65534) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 7), named);
    const owner = tagPerm(after, 0x01) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 5), owner);
    var zbuf: [sys.path_max:0]u8 = undefined;
    const rc = linux.mkdirat(fsx.cwd, (try sys.z(&zbuf, child)).ptr, 0o755);
    if (linux.errno(rc) == .SUCCESS) {
        std.debug.print("mkdir succeeded in a mode 0555 parent\n", .{});
        return error.TestUnexpectedResult;
    }
}

test "a non-writable parent keeps mode 0555 when the recorded POSIX class entries differ" {
    try std.testing.expect(linux.geteuid() != 0);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var rb: [96]u8 = undefined;
    const root = try std.fmt.bufPrint(&rb, "/tmp/dirseal-posix-ro-diff-{d}", .{linux.getpid()});
    const parent = try std.fmt.allocPrint(a, "{s}/parent", .{root});
    const child = try std.fmt.allocPrint(a, "{s}/child", .{parent});
    const journal = try std.fmt.allocPrint(a, "{s}/.parent.ebsr-seal", .{root});
    defer {
        chmodPath(parent, 0o755) catch {};
        fsx.deleteTree(a, fsx.cwd, root) catch {};
    }
    try atomic.makedirs(parent);
    // The recorded class entries are mode 0777, with group 1 beside a mask.
    // The live mode is 0555. The first write stores the recorded bytes while
    // the mode is briefly writable. The chmod back and the fitted write are
    // what stay: owner, mask and other follow 0555, and the group entry stays 1.
    var acl_buf: [44]u8 = undefined;
    std.mem.writeInt(u32, acl_buf[0..4], 2, .little);
    var at: usize = 4;
    writePosixEntry(&acl_buf, &at, 0x01, 7, 0xffffffff);
    writePosixEntry(&acl_buf, &at, 0x02, 7, 65534);
    writePosixEntry(&acl_buf, &at, 0x04, 1, 0xffffffff);
    writePosixEntry(&acl_buf, &at, 0x10, 7, 0xffffffff);
    writePosixEntry(&acl_buf, &at, 0x20, 7, 0xffffffff);
    try setPosix(parent, &acl_buf);
    const recorded = try readPosix(a, parent);
    try std.testing.expectEqual(@as(u16, 1), tagPerm(recorded, 0x04).?);
    try std.testing.expectEqual(@as(u16, 7), tagPerm(recorded, 0x01).?);
    {
        var zbuf: [sys.path_max:0]u8 = undefined;
        const name: [:0]const u8 = "system.posix_acl_access";
        const rc = linux.removexattr((try sys.z(&zbuf, parent)).ptr, name.ptr);
        if (linux.errno(rc) != .SUCCESS) return error.TestUnexpectedResult;
    }
    try chmodPath(parent, 0o555);
    var slot: usize = 0;
    for (atomic.acl_attributes, 0..) |name, i| if (std.mem.eql(u8, name, "system.posix_acl_access")) {
        slot = i;
    };
    var acls: atomic.Acls = .{};
    acls.present[slot] = recorded;
    const body = try formatSeal(a, 0o555, acls);
    defer a.free(body);
    try writeBytesAt(journal, body);
    const fd = try sys.openat(fsx.cwd, parent, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
    defer sys.close(fd);
    var why: []const u8 = "";
    const restored = restoreOwnJournal(a, fd, parent, &why) catch |err| {
        std.debug.print("restoreOwnJournal {s}: {s}\n", .{ @errorName(err), why });
        return err;
    };
    try std.testing.expect(restored);
    const mode = (try fsx.fstat(fd)).perm();
    if (mode != 0o555) {
        std.debug.print("parent mode {o} after a differing recorded list\n", .{mode});
        return error.TestUnexpectedResult;
    }
    const after = try readPosix(a, parent);
    try std.testing.expectEqual(@as(u16, 7), namedUserPerm(after, 65534).?);
    try std.testing.expectEqual(@as(u16, 5), tagPerm(after, 0x01).?);
    try std.testing.expectEqual(@as(u16, 1), tagPerm(after, 0x04).?);
    try std.testing.expectEqual(@as(u16, 5), tagPerm(after, 0x10).?);
    try std.testing.expectEqual(@as(u16, 5), tagPerm(after, 0x20).?);
    var zbuf: [sys.path_max:0]u8 = undefined;
    const rc = linux.mkdirat(fsx.cwd, (try sys.z(&zbuf, child)).ptr, 0o755);
    if (linux.errno(rc) == .SUCCESS) {
        std.debug.print("mkdir succeeded after a differing recorded list\n", .{});
        return error.TestUnexpectedResult;
    }
}

test "an owner-writable parent keeps group and other bits when its journal records a POSIX access list" {
    try std.testing.expect(linux.geteuid() != 0);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var rb: [96]u8 = undefined;
    const root = try std.fmt.bufPrint(&rb, "/tmp/dirseal-posix-class-{d}", .{linux.getpid()});
    const parent = try std.fmt.allocPrint(a, "{s}/parent", .{root});
    const child = try std.fmt.allocPrint(a, "{s}/child", .{parent});
    const journal = try std.fmt.allocPrint(a, "{s}/.parent.ebsr-seal", .{root});
    defer {
        chmodPath(parent, 0o755) catch {};
        fsx.deleteTree(a, fsx.cwd, root) catch {};
    }
    try atomic.makedirs(parent);
    // A mask entry is present, so group stays 1. The live mode 0741 gives
    // owner 7, mask 4 and other 1, so each entry must come from its own
    // bits. The recorded bytes do not.
    var acl_buf: [44]u8 = undefined;
    std.mem.writeInt(u32, acl_buf[0..4], 2, .little);
    var at: usize = 4;
    writePosixEntry(&acl_buf, &at, 0x01, 5, 0xffffffff);
    writePosixEntry(&acl_buf, &at, 0x02, 7, 65534);
    writePosixEntry(&acl_buf, &at, 0x04, 1, 0xffffffff);
    writePosixEntry(&acl_buf, &at, 0x10, 5, 0xffffffff);
    writePosixEntry(&acl_buf, &at, 0x20, 5, 0xffffffff);
    try setPosix(parent, &acl_buf);
    const recorded = try readPosix(a, parent);
    try std.testing.expectEqual(@as(u16, 1), tagPerm(recorded, 0x04).?);
    {
        var zbuf: [sys.path_max:0]u8 = undefined;
        const name: [:0]const u8 = "system.posix_acl_access";
        const rc = linux.removexattr((try sys.z(&zbuf, parent)).ptr, name.ptr);
        if (linux.errno(rc) != .SUCCESS) return error.TestUnexpectedResult;
    }
    try chmodPath(parent, 0o741);
    var slot: usize = 0;
    for (atomic.acl_attributes, 0..) |name, i| if (std.mem.eql(u8, name, "system.posix_acl_access")) {
        slot = i;
    };
    var acls: atomic.Acls = .{};
    acls.present[slot] = recorded;
    const body = try formatSeal(a, 0o555, acls);
    defer a.free(body);
    try writeBytesAt(journal, body);
    const fd = try sys.openat(fsx.cwd, parent, .{ .DIRECTORY = true, .NOFOLLOW = true }, 0);
    defer sys.close(fd);
    var why: []const u8 = "";
    const restored = restoreOwnJournal(a, fd, parent, &why) catch |err| {
        std.debug.print("restoreOwnJournal {s}: {s}\n", .{ @errorName(err), why });
        return err;
    };
    try std.testing.expect(restored);
    const mode = (try fsx.fstat(fd)).perm();
    if (mode != 0o741) {
        std.debug.print("parent mode {o} after the class fit\n", .{mode});
        return error.TestUnexpectedResult;
    }
    const after = try readPosix(a, parent);
    try std.testing.expectEqual(@as(u16, 7), namedUserPerm(after, 65534).?);
    try std.testing.expectEqual(@as(u16, 7), tagPerm(after, 0x01).?);
    try std.testing.expectEqual(@as(u16, 1), tagPerm(after, 0x04).?);
    try std.testing.expectEqual(@as(u16, 4), tagPerm(after, 0x10).?);
    try std.testing.expectEqual(@as(u16, 1), tagPerm(after, 0x20).?);
    try mkdirPath(child);
}

test "listsForLiveMode leaves a POSIX list unchanged when an earlier attribute is stored" {
    const slot = posixAccessSlot() orelse return error.TestUnexpectedResult;
    try std.testing.expect(slot > 0);
    var acls: atomic.Acls = .{};
    const raw: []const u8 = "posix-bytes-stay";
    acls.present[slot] = raw;
    acls.present[slot - 1] = "site-nfs4-acl";
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const out = try listsForLiveMode(arena_state.allocator(), acls, 0o755);
    const got = out.present[slot] orelse return error.TestUnexpectedResult;
    try std.testing.expect(got.ptr == raw.ptr);
    try std.testing.expectEqualSlices(u8, raw, got);
}
