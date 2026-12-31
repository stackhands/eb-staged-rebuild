//! Crash-aware directory exchange delegated to `zig_common.swap`, using
//! `run.pinStageParent` to pin parent directories relative to the recorded
//! prefix.
const std = @import("std");
const pathwalk = @import("pathwalk.zig");
const linux = std.os.linux;
const common = @import("zig_common");
const main_mod = @import("main.zig");
const run_mod = @import("run.zig");
const prefix_mod = @import("prefix.zig");

const sys = common.sys;
const atomic = common.atomic;
const impl = common.swap;
const Allocator = std.mem.Allocator;

pub const fallback_hold_suffix = impl.fallback_hold_suffix;
pub const Method = impl.Method;
pub const Why = impl.Why;
pub const Error = impl.Error;
pub const Ops = impl.Ops;
pub const ops = impl.ops;

pub const landedStop = impl.landedStop;
pub const clearLandedStop = impl.clearLandedStop;
pub const clearIntent = impl.clearIntent;
pub const armLandedRenameFlush = impl.armLandedRenameFlush;
pub const disarmLandedFault = impl.disarmLandedFault;
const realRename = impl.realRename;
const stock_ops: Ops = .{};
const stock_exchange = stock_ops.exchange;
const stock_rename = stock_ops.rename;
const stock_sync = stock_ops.sync_dir;

fn kindOf(p: []const u8) []const u8 {
    return main_mod.lstatKind(p);
}

fn pinnedParentWrapper(path: []const u8) sys.Error!impl.PinnedParent {
    const p = run_mod.pinStageParent("/", path) catch |err| switch (err) {
        error.Outside => return error.NotDir,
        else => |e| return e,
    };
    return .{ .fd = p.fd, .name = p.name };
}

fn ensurePinOps() void {
    impl.setPinOps(.{ .pin_parent = pinnedParentWrapper });
}

fn fsyncPinned(path: []const u8) sys.Error!void {
    ensurePinOps();
    return impl.fsyncPinned(path);
}

pub fn recoverInterrupted(a: Allocator, live_in: []const u8, staged_in: []const u8, why: *Why) Error!void {
    ensurePinOps();
    return impl.recoverInterrupted(a, live_in, staged_in, why);
}

pub fn swapDirectories(a: Allocator, live_in: []const u8, staged_in: []const u8, allow_exchange: bool, allow_fallback: bool, faults: atomic.Faults, step_prefix: []const u8, why: *Why) Error!Method {
    ensurePinOps();
    return impl.swapDirectories(a, live_in, staged_in, allow_exchange, allow_fallback, faults, step_prefix, why);
}

fn isEntry(k: []const u8) bool {
    return std.mem.eql(u8, k, "dir") or std.mem.eql(u8, k, "symlink");
}

fn bothDirs(first: []const u8, second: []const u8) bool {
    return std.mem.eql(u8, kindOf(first), "dir") and std.mem.eql(u8, kindOf(second), "dir");
}

fn entryFail(a: Allocator, why: *Why, kind: Error, comptime f: []const u8, args: anytype) Error {
    why.msg = a.print(f, args) catch "swap failed";
    return kind;
}

fn entryText(a: Allocator, e: linux.E) []const u8 {
    return a.print("[Errno {d}] renameat2(RENAME_EXCHANGE): {s}", .{ @backingInt(e), sys.errnoText(e) orelse @tagName(e) }) catch "swap failed";
}

fn sameParent(live: []const u8, other: []const u8) bool {
    return std.mem.eql(u8, std.fs.path.dirname(live) orelse "", std.fs.path.dirname(other) orelse "");
}

fn baseName(path: []const u8) []const u8 {
    return std.fs.path.basename(path);
}

fn kindAt(pin: impl.PinnedParent, name: []const u8) []const u8 {
    const st = common.fsx.statAt(pin.fd, name, false) catch |err| switch (err) {
        error.NotFound => return "missing",
        else => return "error",
    };
    if (st.isLink()) return "symlink";
    if (st.isDir()) return "dir";
    return "other";
}

fn pinPair(a: Allocator, live: []const u8, other: []const u8, why: *Why) Error!impl.PinnedParent {
    if (!sameParent(live, other)) return entryFail(a, why, error.Refused, "the live and staged entries must be siblings", .{});
    ensurePinOps();
    const pin = pinnedParentWrapper(live) catch |err| return entryFail(a, why, error.Refused, "cannot pin the parent of {s}: {s}", .{ live, main_mod.osError(a, err, live) });
    const other_pin = pinnedParentWrapper(other) catch |err| {
        sys.close(pin.fd);
        return entryFail(a, why, error.Refused, "cannot pin the parent of {s}: {s}", .{ other, main_mod.osError(a, err, other) });
    };
    defer sys.close(other_pin.fd);
    const left = common.fsx.fstat(pin.fd) catch |err| {
        sys.close(pin.fd);
        return entryFail(a, why, error.Refused, "cannot pin the parent of {s}: {s}", .{ live, main_mod.osError(a, err, live) });
    };
    const right = common.fsx.fstat(other_pin.fd) catch |err| {
        sys.close(pin.fd);
        return entryFail(a, why, error.Refused, "cannot pin the parent of {s}: {s}", .{ other, main_mod.osError(a, err, other) });
    };
    if (left.dev != right.dev or left.ino != right.ino) {
        sys.close(pin.fd);
        return entryFail(a, why, error.Refused, "the live and staged entries must be siblings", .{});
    }
    return pin;
}

fn renameOnPin(pin: impl.PinnedParent, from_name: []const u8, to_name: []const u8, exchange: bool) linux.E {
    var zf: [sys.path_max:0]u8 = undefined;
    var zt: [sys.path_max:0]u8 = undefined;
    const from_z = sys.z(&zf, from_name) catch return .NAMETOOLONG;
    const to_z = sys.z(&zt, to_name) catch return .NAMETOOLONG;
    if (exchange) return linux.errno(linux.renameat2(pin.fd, from_z.ptr, pin.fd, to_z.ptr, .{ .EXCHANGE = true }));
    const noreplace = linux.errno(linux.renameat2(pin.fd, from_z.ptr, pin.fd, to_z.ptr, .{ .NOREPLACE = true }));
    if (noreplace != .NOSYS and noreplace != .OPNOTSUPP) return noreplace;
    if (!std.mem.eql(u8, kindAt(pin, to_name), "missing")) return .EXIST;
    return linux.errno(linux.renameat(pin.fd, from_z.ptr, pin.fd, to_z.ptr));
}

fn entryExchange(pin: impl.PinnedParent, live: []const u8, other: []const u8) linux.E {
    if (ops.exchange != stock_exchange) {
        impl.clearLandedStop();
        var za: [sys.path_max:0]u8 = undefined;
        var zb: [sys.path_max:0]u8 = undefined;
        const x = sys.z(&za, live) catch return .NAMETOOLONG;
        const y = sys.z(&zb, other) catch return .NAMETOOLONG;
        return ops.exchange(x, y);
    }
    return renameOnPin(pin, baseName(live), baseName(other), true);
}

/// One rename of the hold sequence. The destination has to be missing.
/// The names are looked up on the pinned parent, not by walking `from`.
fn entryRename(a: Allocator, pin: impl.PinnedParent, from: []const u8, to: []const u8, why: *Why) Error!void {
    if (!std.mem.eql(u8, kindAt(pin, baseName(to)), "missing"))
        return entryFail(a, why, error.Failed, "refusing to replace an existing path: {s}", .{to});
    if (ops.rename != stock_rename) {
        impl.clearLandedStop();
        ops.rename(from, to) catch |err| {
            const text = main_mod.osError(a, err, from);
            if (impl.landedStop()) return entryFail(a, why, error.NeedsIntervention, "rename landed but its close or flush failed for {s}: {s}", .{ from, text });
            return entryFail(a, why, error.Failed, "{s}", .{text});
        };
        return;
    }
    const e = renameOnPin(pin, baseName(from), baseName(to), false);
    if (e != .SUCCESS) return entryFail(a, why, error.Failed, "cannot rename {s} to {s}: [Errno {d}] {s}", .{ from, to, @backingInt(e), sys.errnoText(e) orelse @tagName(e) });
}

/// The names have already changed. A parent flush failure is intervention,
/// never a failure the caller may roll back.
fn entrySync(a: Allocator, pin: impl.PinnedParent, live: []const u8, why: *Why) Error!void {
    var failed: ?[]const u8 = null;
    if (ops.sync_dir != stock_sync) {
        const parent = std.fs.path.dirname(live) orelse "/";
        ops.sync_dir(parent) catch |err| {
            failed = main_mod.osError(a, err, parent);
        };
    }
    const e = linux.errno(linux.fsync(pin.fd));
    if (failed) |text| return entryFail(a, why, error.NeedsIntervention, "swap landed but its close or flush failed for {s}: {s}", .{ live, text });
    if (e != .SUCCESS) return entryFail(a, why, error.NeedsIntervention, "swap landed but its close or flush failed for {s}: {s}", .{ live, entryText(a, e) });
}

fn entryRestore(a: Allocator, pin: impl.PinnedParent, live: []const u8, other: []const u8, hold: []const u8, why: *Why) Error!void {
    const lk = kindAt(pin, baseName(live));
    const ok = kindAt(pin, baseName(other));
    const hk = kindAt(pin, baseName(hold));
    if (std.mem.eql(u8, hk, "missing")) return;
    if (!isEntry(hk)) return entryFail(a, why, error.NeedsIntervention, "fallback recovery path is neither a directory nor a link: {s}", .{hold});
    if (std.mem.eql(u8, lk, "missing") and isEntry(ok)) {
        try entryRename(a, pin, hold, live, why);
    } else if (isEntry(lk) and std.mem.eql(u8, ok, "missing")) {
        // `swapEntries` exchanges any pair of real directory or symlink
        // (including dir <-> symlink during `forward convert`), so `live` and
        // `hold` legitimately have different entry kinds after step 2.
        try entryRename(a, pin, live, other, why);
        entryRename(a, pin, hold, live, why) catch |err| {
            if (err == error.NeedsIntervention) return err;
            return entryFail(a, why, error.NeedsIntervention, "recovery moved an entry and could not finish: {s}", .{why.msg});
        };
    } else {
        return entryFail(a, why, error.NeedsIntervention, "cannot recover interrupted fallback swap: live={s}, other={s}, hold={s}", .{ lk, ok, hk });
    }
    try entrySync(a, pin, live, why);
}

/// Repair a fallback exchange of two sibling entries, each a real directory
/// or a symbolic link, that a crash stopped half way: the names go back as
/// they were before the exchange began.
pub fn recoverEntries(a: Allocator, live_in: []const u8, other_in: []const u8, why: *Why) Error!void {
    const live = common.fsx.absPath(a, live_in) catch return entryFail(a, why, error.Failed, "cannot resolve {s}", .{live_in});
    const other = common.fsx.absPath(a, other_in) catch return entryFail(a, why, error.Failed, "cannot resolve {s}", .{other_in});
    if (!sameParent(live, other)) return entryFail(a, why, error.Refused, "the live and staged entries must be siblings", .{});
    // A name whose parent does not exist yet has no interrupted exchange.
    const parent = std.fs.path.dirname(live) orelse return entryFail(a, why, error.Refused, "cannot pin the parent of {s}", .{live});
    if (std.mem.eql(u8, kindOf(parent), "missing")) return;
    const hold = a.print("{s}" ++ fallback_hold_suffix, .{other}) catch return error.Failed;
    if (!sameParent(other, hold)) return entryFail(a, why, error.Refused, "the live and staged entries must be siblings", .{});
    const pin = try pinPair(a, live, other, why);
    defer sys.close(pin.fd);
    const hk = kindAt(pin, baseName(hold));
    if (std.mem.eql(u8, hk, "missing")) return;
    const lk = kindAt(pin, baseName(live));
    const ok = kindAt(pin, baseName(other));
    const plain = (std.mem.eql(u8, lk, "dir") or std.mem.eql(u8, lk, "missing")) and
        (std.mem.eql(u8, ok, "dir") or std.mem.eql(u8, ok, "missing")) and std.mem.eql(u8, hk, "dir");
    if (plain) return recoverInterrupted(a, live, other, why);
    try entryRestore(a, pin, live, other, hold, why);
    if (!std.mem.eql(u8, kindAt(pin, baseName(hold)), "missing")) return entryFail(a, why, error.NeedsIntervention, "fallback recovery left its hold path behind: {s}", .{hold});
}

pub const PreviewPair = struct {
    live: []const u8,
    other: []const u8,
};

fn previewHold(a: Allocator, other: []const u8) Error![]const u8 {
    return a.print("{s}" ++ fallback_hold_suffix, .{other}) catch error.Failed;
}

/// The refusal of the first rename that takes a pair back from its hold.
/// `disk` is the name on `fd` that holds the entry the rename calls `from`.
/// recoverInterrupted moves a plain pair and names only `from`; entryRename names both paths.
/// A plain pair returns error.NeedsIntervention, because a refused rename leaves the hold occupied and recoverInterrupted then stops for intervention.
/// A pair with a symbolic link returns error.Failed, as entryRestore does.
fn previewHoldRename(a: Allocator, fd: sys.fd_t, disk: []const u8, from: []const u8, to: []const u8, plain: bool, why: *Why) Error!void {
    if (ops.rename != stock_rename) return;
    const e = renameErrno(fd, baseName(disk), "") orelse return;
    if (plain) return entryFail(a, why, error.NeedsIntervention, "{s}", .{main_mod.errnoPath(a, e, from)});
    return entryFail(a, why, error.Failed, "cannot rename {s} to {s}: [Errno {d}] {s}", .{ from, to, @backingInt(e), sys.errnoText(e) orelse @tagName(e) });
}

/// previewRecover: the refusals of recoverEntries, without moving a hold.
pub fn previewRecover(a: Allocator, live_in: []const u8, other_in: []const u8, why: *Why) Error!PreviewPair {
    const live = common.fsx.absPath(a, live_in) catch return entryFail(a, why, error.Failed, "cannot resolve {s}", .{live_in});
    const other = common.fsx.absPath(a, other_in) catch return entryFail(a, why, error.Failed, "cannot resolve {s}", .{other_in});
    if (!sameParent(live, other)) return entryFail(a, why, error.Refused, "the live and staged entries must be siblings", .{});
    const parent = std.fs.path.dirname(live) orelse return entryFail(a, why, error.Refused, "cannot pin the parent of {s}", .{live});
    if (std.mem.eql(u8, kindOf(parent), "missing")) return .{ .live = live, .other = other };
    const hold = try previewHold(a, other);
    if (!sameParent(other, hold)) return entryFail(a, why, error.Refused, "the live and staged entries must be siblings", .{});
    const pin = try pinPair(a, live, other, why);
    defer sys.close(pin.fd);
    const hk = kindAt(pin, baseName(hold));
    if (std.mem.eql(u8, hk, "missing")) return .{ .live = live, .other = other };
    const lk = kindAt(pin, baseName(live));
    const ok = kindAt(pin, baseName(other));
    const plain = (std.mem.eql(u8, lk, "dir") or std.mem.eql(u8, lk, "missing")) and
        (std.mem.eql(u8, ok, "dir") or std.mem.eql(u8, ok, "missing")) and std.mem.eql(u8, hk, "dir");
    if (plain) {
        if (std.mem.eql(u8, lk, "missing") and std.mem.eql(u8, ok, "dir")) {
            try previewHoldRename(a, pin.fd, hold, hold, live, true, why);
            return .{ .live = hold, .other = other };
        }
        if (std.mem.eql(u8, lk, "dir") and std.mem.eql(u8, ok, "missing")) {
            try previewHoldRename(a, pin.fd, live, live, other, true, why);
            return .{ .live = hold, .other = live };
        }
        return entryFail(a, why, error.NeedsIntervention, "cannot recover interrupted fallback swap: live={s}, staged={s}, hold={s}", .{ lk, ok, hk });
    }
    if (!isEntry(hk)) return entryFail(a, why, error.NeedsIntervention, "fallback recovery path is neither a directory nor a link: {s}", .{hold});
    if (std.mem.eql(u8, lk, "missing") and isEntry(ok)) {
        try previewHoldRename(a, pin.fd, hold, hold, live, false, why);
        return .{ .live = hold, .other = other };
    }
    if (isEntry(lk) and std.mem.eql(u8, ok, "missing")) {
        try previewHoldRename(a, pin.fd, live, live, other, false, why);
        return .{ .live = hold, .other = live };
    }
    return entryFail(a, why, error.NeedsIntervention, "cannot recover interrupted fallback swap: live={s}, other={s}, hold={s}", .{ lk, ok, hk });
}

const at_eaccess: u32 = 0x200;
const st_rdonly: i64 = 0x1;
// The kernel's STATX_ATTR bits. The fields of linux.STATX_ATTR in Zig 0.17.1 sit at other bits.
const attr_immutable: u64 = 0x10;
const attr_append: u64 = 0x20;
const attr_mount_root: u64 = 0x2000;

/// The capget and capset header for this process.
/// linux.cap_user_header_t declares pid as usize, and the kernel reads an int.
pub const CapHeader = extern struct { version: u32 = 0x20080522, pid: i32 = 0 };

/// Whether this process may remove another user's name from a sticky directory.
fn hasFowner() bool {
    const header: CapHeader = .{};
    var caps: [2]linux.cap_user_data_t = undefined;
    if (linux.errno(linux.syscall2(.capget, @intFromPtr(&header), @intFromPtr(&caps))) != .SUCCESS) return linux.geteuid() == 0;
    return caps[0].effective & (1 << linux.CAP.FOWNER) != 0;
}

fn parentAccess(fd: sys.fd_t) linux.E {
    const mode = linux.W_OK | linux.X_OK;
    const e = linux.errno(linux.faccessat(fd, ".", mode, at_eaccess));
    // Linux before 5.8 has no faccessat2, and a seccomp filter may answer it with EPERM.
    if (e != .NOSYS and e != .PERM) return e;
    return linux.errno(linux.faccessat(fd, ".", mode, 0));
}

/// The errno unlinkat would give for an existing name, checked in the kernel's order.
fn unlinkErrno(fd: sys.fd_t, name: []const u8) ?linux.E {
    var zb: [sys.path_max:0]u8 = undefined;
    const z = sys.z(&zb, name) catch return .NAMETOOLONG;
    const mask: linux.STATX = .{ .TYPE = true, .MODE = true, .UID = true };
    var child: linux.Statx = undefined;
    switch (linux.errno(linux.statx(fd, z.ptr, linux.AT.NO_AUTOMOUNT | linux.AT.SYMLINK_NOFOLLOW, mask, &child))) {
        .SUCCESS => {},
        .NOENT => return null,
        else => |e| return e,
    }
    var parent: linux.Statx = undefined;
    switch (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, mask, &parent))) {
        .SUCCESS => {},
        else => |e| return e,
    }
    if (common.fsx.fstatfs(fd)) |fs| {
        if (fs.flags & st_rdonly != 0) return .ROFS;
    } else |_| {}
    switch (parentAccess(fd)) {
        .SUCCESS => {},
        else => |e| return e,
    }
    const parent_attributes: u64 = @as(u64, @bitCast(parent.attributes)) & @as(u64, @bitCast(parent.attributes_mask));
    if (parent_attributes & (attr_immutable | attr_append) != 0) return .PERM;
    const me = linux.geteuid();
    if (parent.mode & linux.S.ISVTX != 0 and me != parent.uid and me != child.uid and !hasFowner()) return .PERM;
    const attributes: u64 = @as(u64, @bitCast(child.attributes)) & @as(u64, @bitCast(child.attributes_mask));
    if (attributes & (attr_immutable | attr_append) != 0) return .PERM;
    if (child.mode & linux.S.IFMT == linux.S.IFDIR) return .ISDIR;
    if (attributes & attr_mount_root != 0) return .BUSY;
    return null;
}

fn parentStat(fd: sys.fd_t, out: *linux.Statx) linux.E {
    const mask: linux.STATX = .{ .TYPE = true, .MODE = true, .UID = true };
    const empty: u32 = linux.AT.EMPTY_PATH;
    return linux.errno(linux.statx(fd, "", empty, mask, out));
}

/// The errno openat(O_CREAT) would give for a new name in the directory `fd`.
fn createErrno(fd: sys.fd_t) ?linux.E {
    var parent: linux.Statx = undefined;
    switch (parentStat(fd, &parent)) {
        .SUCCESS => {},
        else => |e| return e,
    }
    if (common.fsx.fstatfs(fd)) |fs| {
        if (fs.flags & st_rdonly != 0) return .ROFS;
    } else |_| {}
    const parent_attributes: u64 = @as(u64, @bitCast(parent.attributes)) & @as(u64, @bitCast(parent.attributes_mask));
    if (parent_attributes & attr_immutable != 0) return .PERM;
    switch (parentAccess(fd)) {
        .SUCCESS => return null,
        else => |e| return e,
    }
}

fn childErrno(fd: sys.fd_t, parent: linux.Statx, name: []const u8) ?linux.E {
    if (name.len == 0) return null;
    var zb: [sys.path_max:0]u8 = undefined;
    const z = sys.z(&zb, name) catch return .NAMETOOLONG;
    const mask: linux.STATX = .{ .TYPE = true, .MODE = true, .UID = true };
    var child: linux.Statx = undefined;
    switch (linux.errno(linux.statx(fd, z.ptr, linux.AT.NO_AUTOMOUNT | linux.AT.SYMLINK_NOFOLLOW, mask, &child))) {
        .SUCCESS => {},
        .NOENT => return null,
        else => |e| return e,
    }
    const me = linux.geteuid();
    if (parent.mode & linux.S.ISVTX != 0 and me != parent.uid and me != child.uid and !hasFowner()) return .PERM;
    const attributes: u64 = @as(u64, @bitCast(child.attributes)) & @as(u64, @bitCast(child.attributes_mask));
    if (attributes & (attr_immutable | attr_append) != 0) return .PERM;
    if (attributes & attr_mount_root != 0) return .BUSY;
    return null;
}

/// The errno renameat would give for moving `from` onto `to` in the directory `fd`.
fn renameErrno(fd: sys.fd_t, from: []const u8, to: []const u8) ?linux.E {
    if (createErrno(fd)) |e| return e;
    var parent: linux.Statx = undefined;
    switch (parentStat(fd, &parent)) {
        .SUCCESS => {},
        else => |e| return e,
    }
    const parent_attributes: u64 = @as(u64, @bitCast(parent.attributes)) & @as(u64, @bitCast(parent.attributes_mask));
    if (parent_attributes & attr_append != 0) return .PERM;
    if (childErrno(fd, parent, from)) |e| return e;
    if (childErrno(fd, parent, to)) |e| return e;
    return null;
}

fn pinOf(a: Allocator, path_in: []const u8) ?impl.PinnedParent {
    const path = common.fsx.absPath(a, path_in) catch return null;
    ensurePinOps();
    return pinnedParentWrapper(path) catch null;
}

/// The errno creating a new sibling of `path` would give, or null when the parent accepts it.
pub fn previewCreateAt(a: Allocator, path: []const u8) ?linux.E {
    const pin = pinOf(a, path) orelse return null;
    defer sys.close(pin.fd);
    return createErrno(pin.fd);
}

/// The errno unlinkat would give for `path`, or null when it would remove that name or the name is missing.
pub fn previewUnlinkAt(a: Allocator, path: []const u8) ?linux.E {
    const pin = pinOf(a, path) orelse return null;
    defer sys.close(pin.fd);
    return unlinkErrno(pin.fd, pin.name);
}

/// The errno renameat would give for moving `from` to `to`, or null when both parents accept it.
pub fn previewRenameAt(a: Allocator, from: []const u8, to: []const u8) ?linux.E {
    const src = pinOf(a, from) orelse return null;
    defer sys.close(src.fd);
    const dst = pinOf(a, to) orelse return null;
    defer sys.close(dst.fd);
    if (renameErrno(src.fd, src.name, src.name)) |e| return e;
    if (renameErrno(dst.fd, dst.name, dst.name)) |e| return e;
    return null;
}

/// The errno unlinkat would give for a non-directory at `path`.
pub fn previewUnlinkNameAt(a: Allocator, path: []const u8) ?linux.E {
    const e = previewUnlinkAt(a, path) orelse return null;
    return if (e == .ISDIR) null else e;
}

fn previewStoreIntent(a: Allocator, fd: sys.fd_t, other: []const u8, why: *Why) Error!void {
    if (createErrno(fd)) |e| {
        const name = a.print("{s}.swap-intent", .{baseName(other)}) catch return error.Failed;
        return entryFail(a, why, error.Failed, "cannot create {s}: {s}", .{ name, main_mod.errnoPath(a, e, name) });
    }
}

/// The errno unlinkat would give for the swap intent beside staged_in.
/// The name stays where it is.
pub fn previewUnlinkIntent(a: Allocator, staged_in: []const u8, why: *Why) Error!void {
    const staged = common.fsx.absPath(a, staged_in) catch return entryFail(a, why, error.Failed, "cannot resolve {s}", .{staged_in});
    const path = a.print("{s}.swap-intent", .{staged}) catch return error.Failed;
    ensurePinOps();
    const pin = pinnedParentWrapper(path) catch |err| switch (err) {
        error.NotFound => return,
        else => return entryFail(a, why, error.NeedsIntervention, "cannot pin swap intent {s}: {s}", .{ path, main_mod.osError(a, err, path) }),
    };
    defer sys.close(pin.fd);
    // unlinkat checks whether the mount is writable before it looks the name up.
    // A missing name on a read-only mount is still EROFS.
    const read_only = if (common.fsx.fstatfs(pin.fd)) |fs| fs.flags & st_rdonly != 0 else |_| false;
    const errno = if (read_only) linux.E.ROFS else unlinkErrno(pin.fd, pin.name);
    if (errno) |e|
        return entryFail(a, why, error.NeedsIntervention, "cannot clear swap intent {s}: {s}", .{ path, main_mod.errnoPath(a, e, path) });
}

/// The disk a preview of a chain of recoveries sees.
/// Each name maps to the disk path that holds its simulated entry.
/// An empty disk path means the simulated name is missing.
pub const PreviewDisk = struct {
    a: Allocator,
    at: std.StringHashMapUnmanaged([]const u8) = .empty,

    pub fn occupant(self: *const PreviewDisk, name: []const u8) []const u8 {
        return self.at.get(name) orelse name;
    }

    fn place(self: *PreviewDisk, name: []const u8, disk: []const u8, why: *Why) Error!void {
        self.at.put(self.a, name, disk) catch return entryFail(self.a, why, error.Failed, "out of memory", .{});
    }

    fn seen(pin: impl.PinnedParent, path: []const u8) []const u8 {
        if (path.len == 0) return "missing";
        return kindAt(pin, baseName(path));
    }

    /// recover: previewRecover of one pair, read through the
    /// entries earlier recoveries of this preview left.
    pub fn recover(self: *PreviewDisk, live_in: []const u8, other_in: []const u8, why: *Why) Error!void {
        const live = common.fsx.absPath(self.a, live_in) catch return entryFail(self.a, why, error.Failed, "cannot resolve {s}", .{live_in});
        const other = common.fsx.absPath(self.a, other_in) catch return entryFail(self.a, why, error.Failed, "cannot resolve {s}", .{other_in});
        if (!sameParent(live, other)) return entryFail(self.a, why, error.Refused, "the live and staged entries must be siblings", .{});
        const parent = std.fs.path.dirname(live) orelse return entryFail(self.a, why, error.Refused, "cannot pin the parent of {s}", .{live});
        if (std.mem.eql(u8, kindOf(parent), "missing")) return;
        const hold = try previewHold(self.a, other);
        if (!sameParent(other, hold)) return entryFail(self.a, why, error.Refused, "the live and staged entries must be siblings", .{});
        const pin = try pinPair(self.a, live, other, why);
        defer sys.close(pin.fd);
        const live_now = self.occupant(live);
        const other_now = self.occupant(other);
        const hold_now = self.occupant(hold);
        const hk = seen(pin, hold_now);
        if (std.mem.eql(u8, hk, "missing")) return;
        const lk = seen(pin, live_now);
        const ok = seen(pin, other_now);
        const plain = (std.mem.eql(u8, lk, "dir") or std.mem.eql(u8, lk, "missing")) and
            (std.mem.eql(u8, ok, "dir") or std.mem.eql(u8, ok, "missing")) and std.mem.eql(u8, hk, "dir");
        if (plain) {
            if (std.mem.eql(u8, lk, "missing") and std.mem.eql(u8, ok, "dir")) {
                try previewHoldRename(self.a, pin.fd, hold_now, hold, live, true, why);
                try self.place(live, hold_now, why);
                try self.place(hold, "", why);
                return;
            }
            if (std.mem.eql(u8, lk, "dir") and std.mem.eql(u8, ok, "missing")) {
                try previewHoldRename(self.a, pin.fd, live_now, live, other, true, why);
                try self.place(other, live_now, why);
                try self.place(live, hold_now, why);
                try self.place(hold, "", why);
                return;
            }
            return entryFail(self.a, why, error.NeedsIntervention, "cannot recover interrupted fallback swap: live={s}, staged={s}, hold={s}", .{ lk, ok, hk });
        }
        if (!isEntry(hk)) return entryFail(self.a, why, error.NeedsIntervention, "fallback recovery path is neither a directory nor a link: {s}", .{hold});
        if (std.mem.eql(u8, lk, "missing") and isEntry(ok)) {
            try previewHoldRename(self.a, pin.fd, hold_now, hold, live, false, why);
            try self.place(live, hold_now, why);
            try self.place(hold, "", why);
            return;
        }
        if (isEntry(lk) and std.mem.eql(u8, ok, "missing")) {
            try previewHoldRename(self.a, pin.fd, live_now, live, other, false, why);
            try self.place(other, live_now, why);
            try self.place(live, hold_now, why);
            try self.place(hold, "", why);
            return;
        }
        return entryFail(self.a, why, error.NeedsIntervention, "cannot recover interrupted fallback swap: live={s}, other={s}, hold={s}", .{ lk, ok, hk });
    }

    /// The disk path that holds the simulated entry named `name`.
    pub fn readAt(self: *const PreviewDisk, name_in: []const u8) []const u8 {
        const name = common.fsx.absPath(self.a, name_in) catch return name_in;
        const disk = self.occupant(name);
        return if (disk.len == 0) name else disk;
    }

    pub fn missing(self: *const PreviewDisk, name_in: []const u8) bool {
        const name = common.fsx.absPath(self.a, name_in) catch return false;
        return self.occupant(name).len == 0;
    }

    /// A copy of this disk, so a later simulated exchange leaves the recovered disk as it is.
    pub fn copy(self: *const PreviewDisk) Error!PreviewDisk {
        var dup: PreviewDisk = .{ .a = self.a };
        var it = self.at.iterator();
        while (it.next()) |entry| {
            dup.at.put(self.a, entry.key_ptr.*, entry.value_ptr.*) catch return error.Failed;
        }
        return dup;
    }

    /// previewSwapPair: the refusals of swapEntries for one pair, read through
    /// the entries this disk holds after earlier recoveries and simulated exchanges.
    /// The swap intent is the sibling `<other>.swap-intent` of the staged name.
    /// The recovered entries are read from the disk paths that hold them.
    /// After a preview that would exchange, this disk holds the exchanged entries.
    pub fn previewSwapPair(self: *PreviewDisk, live_in: []const u8, other_in: []const u8, allow_exchange: bool, allow_fallback: bool, why: *Why) Error!void {
        const live = common.fsx.absPath(self.a, live_in) catch return entryFail(self.a, why, error.Failed, "cannot resolve {s}", .{live_in});
        const other = common.fsx.absPath(self.a, other_in) catch return entryFail(self.a, why, error.Failed, "cannot resolve {s}", .{other_in});
        const live_now = self.occupant(live);
        const other_now = self.occupant(other);
        // swapDirectories reads the intent before it looks at the hold, and
        // recoverInterrupted refuses a hold beside two directories.
        if (sameParent(live, other) and bothDirs(live_now, other_now)) {
            const hold = try previewHold(self.a, other);
            const hold_now = self.occupant(hold);
            const hk = if (hold_now.len == 0) "missing" else kindOf(hold_now);
            if (std.mem.eql(u8, hk, "error")) return entryFail(self.a, why, error.NeedsIntervention, "cannot inspect fallback hold {s}", .{hold});
            _ = try previewIntent(self.a, other, why);
            if (std.mem.eql(u8, hk, "dir")) return entryFail(self.a, why, error.NeedsIntervention, "cannot recover interrupted fallback swap: live=dir, staged=dir, hold=dir", .{});
        }
        if (try previewSwap(self.a, live, other, live_now, other_now, allow_exchange, allow_fallback, why)) return;
        try self.place(live, other_now, why);
        try self.place(other, live_now, why);
    }

    /// previewClearIntent: the refusal of clearIntent for a pair that rollbackTo
    /// already counts as done.
    pub fn previewClearIntent(self: *const PreviewDisk, staged_in: []const u8, why: *Why) Error!void {
        return previewUnlinkIntent(self.a, staged_in, why);
    }
};

const IntentId = struct { dev: u64, ino: u64 };

fn parseIntentId(line: []const u8) ?IntentId {
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return null;
    const dev = std.fmt.parseInt(u64, line[0..colon], 10) catch return null;
    const ino = std.fmt.parseInt(u64, line[colon + 1 ..], 10) catch return null;
    return .{ .dev = dev, .ino = ino };
}

fn previewIntent(a: Allocator, staged: []const u8, why: *Why) Error!?[2]IntentId {
    const path = a.print("{s}.swap-intent", .{staged}) catch return error.Failed;
    const fd = sys.openat(common.fsx.cwd, path, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .CLOEXEC = true }, 0) catch |err| switch (err) {
        error.NotFound => return null,
        else => return entryFail(a, why, error.NeedsIntervention, "cannot read swap intent {s}: {s}", .{ path, main_mod.osError(a, err, path) }),
    };
    defer sys.close(fd);
    const st = common.fsx.fstat(fd) catch |err| return entryFail(a, why, error.NeedsIntervention, "cannot stat swap intent {s}: {s}", .{ path, main_mod.osError(a, err, path) });
    if (st.isLink() or !st.isReg()) return entryFail(a, why, error.NeedsIntervention, "swap intent is not a regular file: {s}", .{path});
    const text = common.fsx.readAll(a, fd, 256) catch |err| return entryFail(a, why, error.NeedsIntervention, "cannot read swap intent {s}: {s}", .{ path, main_mod.osError(a, err, path) });
    const trimmed = std.mem.trim(u8, text, " \r\n");
    var lines = std.mem.splitScalar(u8, trimmed, '\n');
    const method_text = std.mem.trim(u8, lines.next() orelse "", " \r");
    const live_text = std.mem.trim(u8, lines.next() orelse "", " \r");
    const staged_text = std.mem.trim(u8, lines.next() orelse "", " \r");
    if (!std.mem.eql(u8, method_text, "exchange") and !std.mem.eql(u8, method_text, "fallback"))
        return entryFail(a, why, error.NeedsIntervention, "unreadable swap intent for {s}", .{staged});
    const live_id = parseIntentId(live_text) orelse return entryFail(a, why, error.NeedsIntervention, "unreadable swap intent for {s}", .{staged});
    const staged_id = parseIntentId(staged_text) orelse return entryFail(a, why, error.NeedsIntervention, "unreadable swap intent for {s}", .{staged});
    return .{ live_id, staged_id };
}

fn previewId(path: []const u8) ?IntentId {
    const st = common.fsx.statAt(common.fsx.cwd, path, false) catch return null;
    if (!st.isDir()) return null;
    return .{ .dev = st.dev, .ino = st.ino };
}

fn sameId(x: IntentId, y: IntentId) bool {
    return x.dev == y.dev and x.ino == y.ino;
}

/// previewSwap: the refusals of swapEntries for a pair, without exchanging it.
/// live_now and other_now are the paths that hold the recovered entries.
/// True when the swap intent says the exchange has already landed.
pub fn previewSwap(a: Allocator, live_in: []const u8, other_in: []const u8, live_now: []const u8, other_now: []const u8, allow_exchange: bool, allow_fallback: bool, why: *Why) Error!bool {
    const live = common.fsx.absPath(a, live_in) catch return entryFail(a, why, error.Failed, "cannot resolve {s}", .{live_in});
    const other = common.fsx.absPath(a, other_in) catch return entryFail(a, why, error.Failed, "cannot resolve {s}", .{other_in});
    if (!sameParent(live, other)) {
        if (bothDirs(live_now, other_now)) return entryFail(a, why, error.Refused, "the live and staged directories must be siblings", .{});
        return entryFail(a, why, error.Refused, "the live and staged entries must be siblings", .{});
    }
    const pin = try pinPair(a, live, other, why);
    defer sys.close(pin.fd);
    const lk = kindOf(live_now);
    const ok = kindOf(other_now);
    if (std.mem.eql(u8, lk, "dir") and std.mem.eql(u8, ok, "dir")) {
        const intent = try previewIntent(a, other, why);
        if (intent) |ids| {
            const live_id = previewId(live_now) orelse return entryFail(a, why, error.NeedsIntervention, "cannot stat {s}", .{live_now});
            const other_id = previewId(other_now) orelse return entryFail(a, why, error.NeedsIntervention, "cannot stat {s}", .{other_now});
            if (sameId(live_id, ids[1]) and sameId(other_id, ids[0])) {
                try previewUnlinkIntent(a, other, why);
                return true;
            }
            if (!(sameId(live_id, ids[0]) and sameId(other_id, ids[1])))
                return entryFail(a, why, error.NeedsIntervention, "swap intent does not match live and staged trees for {s}", .{live});
        }
        if (!allow_exchange and !allow_fallback) return entryFail(a, why, error.Failed, "RENAME_EXCHANGE is required", .{});
        if (intent == null or !allow_exchange) try previewStoreIntent(a, pin.fd, other, why);
        const renamed = if (allow_exchange and ops.exchange != stock_exchange) null else if (!allow_exchange and ops.rename != stock_rename) null else renameErrno(pin.fd, baseName(live_now), baseName(other_now));
        if (renamed) |e| {
            if (allow_exchange) {
                if (e == .NOSPC or e == .ROFS or e == .DQUOT) {
                    const described = main_mod.errnoPath(a, e, live);
                    const close = std.mem.indexOf(u8, described, "] ") orelse return entryFail(a, why, error.Failed, "{s}", .{entryText(a, e)});
                    return entryFail(a, why, error.Failed, "{s}] renameat2(RENAME_EXCHANGE): {s}", .{ described[0..close], described[close + 2 ..] });
                }
                return entryFail(a, why, error.Failed, "{s}", .{entryText(a, e)});
            }
            return entryFail(a, why, error.Failed, "{s}", .{main_mod.errnoPath(a, e, live)});
        }
        return false;
    }
    if (!isEntry(lk)) return entryFail(a, why, error.Refused, "live swap path is {s}, not a real directory or a symbolic link: {s}", .{ lk, live });
    if (!isEntry(ok)) return entryFail(a, why, error.Refused, "staged swap path is {s}, not a real directory or a symbolic link: {s}", .{ ok, other });
    if (!allow_exchange and !allow_fallback) return entryFail(a, why, error.Failed, "RENAME_EXCHANGE is required", .{});
    const renamed = if (allow_exchange and ops.exchange != stock_exchange) null else if (!allow_exchange and ops.rename != stock_rename) null else renameErrno(pin.fd, baseName(live_now), baseName(other_now));
    if (renamed) |e| {
        if (allow_exchange) return entryFail(a, why, error.Failed, "{s}", .{entryText(a, e)});
        const hold = try previewHold(a, other);
        return entryFail(a, why, error.Failed, "cannot rename {s} to {s}: [Errno {d}] {s}", .{ live, hold, @backingInt(e), sys.errnoText(e) orelse @tagName(e) });
    }
    return false;
}

/// Exchange two sibling entries `live_in` and `other_in`, each a real
/// directory or a symbolic link; afterwards `other_in` holds what `live_in`
/// held. Two real directories go through `swapDirectories`.
///
/// `renameat2(RENAME_EXCHANGE)` does it in one call. Where the filesystem
/// refuses the flag, three renames through the hold name
/// `<other>.fallback-old` do it: live to hold, other to live, hold to other.
/// rename(2) cannot put a directory over a link or a link over a directory,
/// so the live name is missing between the first two renames; a failure
/// before a rename restores the names, and `recoverEntries` finishes the
/// restoring after a crash.
pub fn swapEntries(a: Allocator, live_in: []const u8, other_in: []const u8, allow_exchange: bool, allow_fallback: bool, faults: atomic.Faults, step_prefix: []const u8, why: *Why) Error!Method {
    if (bothDirs(live_in, other_in)) return swapDirectories(a, live_in, other_in, allow_exchange, allow_fallback, faults, step_prefix, why);
    ensurePinOps();
    impl.clearLandedStop();
    const live = common.fsx.absPath(a, live_in) catch return entryFail(a, why, error.Failed, "cannot resolve {s}", .{live_in});
    const other = common.fsx.absPath(a, other_in) catch return entryFail(a, why, error.Failed, "cannot resolve {s}", .{other_in});
    if (!sameParent(live, other)) return entryFail(a, why, error.Refused, "the live and staged entries must be siblings", .{});
    const pin = try pinPair(a, live, other, why);
    defer sys.close(pin.fd);
    try recoverEntries(a, live, other, why);
    for ([_][2][]const u8{ .{ "live", baseName(live) }, .{ "staged", baseName(other) } }) |pair| {
        const k = kindAt(pin, pair[1]);
        if (!isEntry(k)) return entryFail(a, why, error.Refused, "{s} swap path is {s}, not a real directory or a symbolic link: {s}", .{ pair[0], k, if (std.mem.eql(u8, pair[0], "live")) live else other });
    }
    if (allow_exchange) {
        const before = a.print("{s}.exchange.before", .{step_prefix}) catch step_prefix;
        if (faults.fails(before)) {
            why.msg = a.print("[Errno 5] injected failure at {s}", .{before}) catch "swap failed";
            return error.Failed;
        }
        const e = entryExchange(pin, live, other);
        if (impl.landedStop()) {
            return entryFail(a, why, error.NeedsIntervention, "RENAME_EXCHANGE landed but its close or flush failed for {s}: {s}", .{ live, entryText(a, e) });
        }
        if (e == .SUCCESS) {
            const after = a.print("{s}.exchange.after", .{step_prefix}) catch step_prefix;
            if (faults.fails(after)) {
                _ = linux.fsync(pin.fd);
                why.msg = a.print("[Errno 5] injected failure at {s}", .{after}) catch "swap failed";
                return error.NeedsIntervention;
            }
            try entrySync(a, pin, live, why);
            return .@"renameat2-exchange";
        }
        if (e != .INVAL and e != .NOSYS and e != .OPNOTSUPP) return entryFail(a, why, error.Failed, "{s}", .{entryText(a, e)});
        if (!allow_fallback) return entryFail(a, why, error.Failed, "{s}", .{entryText(a, e)});
    }
    if (!allow_fallback) return entryFail(a, why, error.Failed, "RENAME_EXCHANGE is required", .{});
    const hold = a.print("{s}" ++ fallback_hold_suffix, .{other}) catch return error.Failed;
    fallback: {
        const names = [_][]const u8{ "live-to-hold", "staged-to-live", "hold-to-staged" };
        const from = [_][]const u8{ live, other, hold };
        const to = [_][]const u8{ hold, live, other };
        for (names, from, to) |name, f, t| {
            const step = a.print("{s}.fallback.{s}", .{ step_prefix, name }) catch step_prefix;
            if (faults.fails(step)) {
                why.msg = a.print("[Errno 5] injected failure at {s}", .{step}) catch "swap failed";
                break :fallback;
            }
            entryRename(a, pin, f, t, why) catch |err| {
                if (err == error.NeedsIntervention) return err;
                break :fallback;
            };
        }
        try entrySync(a, pin, live, why);
        return .@"rename-fallback";
    }
    const first = why.msg;
    var inner: Why = .{};
    entryRestore(a, pin, live, other, hold, &inner) catch
        return entryFail(a, why, error.NeedsIntervention, "fallback swap failed and could not restore {s}: {s}", .{ live, inner.msg });
    why.msg = first;
    return error.Failed;
}

test "swap exchanges two sibling directories and back" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const base = try a.print("/tmp/esr-swap-{d}", .{linux.getpid()});
    defer common.fsx.deleteTree(a, common.fsx.cwd, base) catch {};
    const live = try a.print("{s}/live", .{base});
    const staged = try a.print("{s}/.live.new", .{base});
    try atomic.makedirs(try a.print("{s}/L", .{live}));
    try atomic.makedirs(try a.print("{s}/S", .{staged}));
    var why: Why = .{};
    for ([_]bool{ true, false }) |allow| {
        _ = try swapDirectories(a, live, staged, allow, true, .{}, "swap", &why);
        try std.testing.expectEqualStrings("dir", kindOf(try a.print("{s}/S", .{live})));
        _ = try swapDirectories(a, live, staged, allow, true, .{}, "swap", &why);
        try std.testing.expectEqualStrings("dir", kindOf(try a.print("{s}/L", .{live})));
    }
    try std.testing.expectError(error.Refused, swapDirectories(a, live, base, true, true, .{}, "swap", &why));
}

// Ports of tests/test_swap.py. Each failure the Python test raises through
// its own rename or exchange_call (or a FaultInjector before that call) is
// the same call failing here through `ops`.
const testing = std.testing;

const Pair = struct { base: []const u8, live: []const u8, staged: []const u8 };

fn testPair(a: Allocator, name: []const u8) !Pair {
    const base = try a.print("/tmp/esr-swap-{s}-{d}", .{ name, linux.getpid() });
    common.fsx.deleteTree(a, common.fsx.cwd, base) catch {};
    const live = try a.print("{s}/live", .{base});
    const staged = try a.print("{s}/.live.staged", .{base});
    try atomic.makedirs(live);
    try atomic.makedirs(staged);
    var why: atomic.Why = .{};
    try atomic.atomicWrite(a, try a.print("{s}/PAYLOAD", .{live}), "old\n", .{}, &why);
    try atomic.atomicWrite(a, try a.print("{s}/PAYLOAD", .{staged}), "new\n", .{}, &why);
    return .{ .base = base, .live = live, .staged = staged };
}

fn payload(a: Allocator, dir: []const u8) ![]const u8 {
    const f = try pathwalk.openFile(try a.print("{s}/PAYLOAD", .{dir}), false);
    defer sys.close(f.fd);
    return common.fsx.readAll(a, f.fd, 64);
}

fn expectOriginal(a: Allocator, p: Pair) !void {
    try testing.expectEqualStrings("old\n", try payload(a, p.live));
    try testing.expectEqualStrings("new\n", try payload(a, p.staged));
    try testing.expectEqualStrings("missing", kindOf(try a.print("{s}" ++ fallback_hold_suffix, .{p.staged})));
}

fn expectSwapped(a: Allocator, p: Pair) !void {
    try testing.expectEqualStrings("new\n", try payload(a, p.live));
    try testing.expectEqualStrings("old\n", try payload(a, p.staged));
    try testing.expectEqualStrings("missing", kindOf(try a.print("{s}" ++ fallback_hold_suffix, .{p.staged})));
}

var failing_call: usize = 0;
var calls: usize = 0;

fn failingRename(from: []const u8, to: []const u8) sys.Error!void {
    calls += 1;
    if (calls == failing_call) return error.Unexpected;
    return realRename(from, to);
}

fn failingSync(path: []const u8) sys.Error!void {
    calls += 1;
    if (calls == failing_call) return error.Unexpected;
    return atomic.fsyncDir(path);
}

fn deniedExchange(_: [:0]const u8, _: [:0]const u8) linux.E {
    return .PERM;
}

var exchange_errno: linux.E = .NOSPC;

fn configuredExchange(_: [:0]const u8, _: [:0]const u8) linux.E {
    return exchange_errno;
}

fn unsupportedExchange(_: [:0]const u8, _: [:0]const u8) linux.E {
    return .OPNOTSUPP;
}

test "a failed parent flush names the parent directory" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try testPair(a, "parent");
    defer common.fsx.deleteTree(a, common.fsx.cwd, p.base) catch {};
    defer ops.* = .{};
    calls = 0;
    failing_call = 1;
    ops.sync_dir = failingSync;
    var why: Why = .{};
    try testing.expectError(error.NeedsIntervention, swapDirectories(a, p.live, p.staged, true, true, .{}, "swap", &why));
    const parent = std.fs.path.dirname(p.live).?;
    try testing.expect(std.mem.indexOf(u8, why.msg, parent) != null);
    try testing.expect(std.mem.indexOf(u8, why.msg, p.live) == null);
    ops.* = .{};
    try expectSwapped(a, p);
}

test "an exchange whose sync fails keeps the landed names" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try testPair(a, "after");
    defer common.fsx.deleteTree(a, common.fsx.cwd, p.base) catch {};
    defer ops.* = .{};
    calls = 0;
    failing_call = 1;
    ops.sync_dir = failingSync;
    var why: Why = .{};
    try testing.expectError(error.NeedsIntervention, swapDirectories(a, p.live, p.staged, true, true, .{}, "swap", &why));
    ops.* = .{};
    try expectSwapped(a, p);
}

test "a parent sync that fails after an exchange stops for intervention" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try testPair(a, "undo-flush-fail");
    defer common.fsx.deleteTree(a, common.fsx.cwd, p.base) catch {};
    defer ops.* = .{};
    calls = 0;
    failing_call = 1;
    ops.sync_dir = failingSync;
    var why: Why = .{};
    try testing.expectError(error.NeedsIntervention, swapDirectories(a, p.live, p.staged, true, true, .{}, "swap", &why));
    const parent = std.fs.path.dirname(p.live).?;
    try testing.expect(std.mem.indexOf(u8, why.msg, parent) != null);
    try testing.expect(std.mem.indexOf(u8, why.msg, p.live) == null);
    ops.* = .{};
    try expectSwapped(a, p);
}

test "an exchange error other than unsupported leaves live unchanged" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try testPair(a, "denied");
    defer common.fsx.deleteTree(a, common.fsx.cwd, p.base) catch {};
    defer ops.* = .{};
    ops.exchange = deniedExchange;
    var why: Why = .{};
    try testing.expectError(error.Failed, swapDirectories(a, p.live, p.staged, true, true, .{}, "swap", &why));
    try testing.expectEqualStrings("[Errno 1] renameat2(RENAME_EXCHANGE): Operation not permitted", why.msg);
    ops.* = .{};
    try expectOriginal(a, p);
}

test "a full or read-only exchange names the live directory" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    defer ops.* = .{};
    const cases = [_]linux.E{ .NOSPC, .ROFS, .DQUOT };
    for (cases) |errno_value| {
        const p = try testPair(a, "full");
        defer common.fsx.deleteTree(a, common.fsx.cwd, p.base) catch {};
        exchange_errno = errno_value;
        ops.exchange = configuredExchange;
        var why: Why = .{};
        try testing.expectError(error.Failed, swapDirectories(a, p.live, p.staged, true, true, .{}, "swap", &why));
        try testing.expect(std.mem.indexOf(u8, why.msg, "[Errno ") != null);
        try testing.expect(std.mem.indexOf(u8, why.msg, "renameat2(RENAME_EXCHANGE): ") != null);
        try testing.expect(std.mem.indexOf(u8, why.msg, p.live) != null);
        try testing.expect(std.mem.endsWith(u8, why.msg, "'"));
        ops.* = .{};
        try expectOriginal(a, p);
    }
}

test "an unsupported exchange uses the fallback" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try testPair(a, "unsupported");
    defer common.fsx.deleteTree(a, common.fsx.cwd, p.base) catch {};
    defer ops.* = .{};
    ops.exchange = unsupportedExchange;
    var why: Why = .{};
    try testing.expectEqual(Method.@"rename-fallback", try swapDirectories(a, p.live, p.staged, true, true, .{}, "swap", &why));
    ops.* = .{};
    try testing.expectEqualStrings("new\n", try payload(a, p.live));
    try testing.expectEqualStrings("old\n", try payload(a, p.staged));
}

test "an unsupported exchange is refused when fallback is disabled" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try testPair(a, "required");
    defer common.fsx.deleteTree(a, common.fsx.cwd, p.base) catch {};
    defer ops.* = .{};
    ops.exchange = unsupportedExchange;
    var why: Why = .{};
    try testing.expectError(error.Failed, swapDirectories(a, p.live, p.staged, true, false, .{}, "swap", &why));
    try testing.expectEqualStrings("[Errno 95] renameat2(RENAME_EXCHANGE): Operation not supported", why.msg);
    ops.* = .{};
    try expectOriginal(a, p);
}

test "every failed fallback rename or sync restores live" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    defer ops.* = .{};
    // Calls 1-3 are the three renames, call 4 the parent sync.
    for (1..5) |k| {
        const p = try testPair(a, "fallback");
        defer common.fsx.deleteTree(a, common.fsx.cwd, p.base) catch {};
        calls = 0;
        failing_call = k;
        ops.rename = failingRename;
        ops.sync_dir = if (k == 4) failingSync else atomic.fsyncDir;
        var why: Why = .{};
        // The three renames land before the parent flush. A flush error
        // after that is intervention and the new names stay: the renames
        // held the parent, so the flush is not a failure the caller rolls
        // back. The first rename fails before a hold exists, so the names
        // never move. A later rename that leaves the hold occupied stops
        // for intervention.
        if (k == 4) {
            try testing.expectError(error.NeedsIntervention, swapDirectories(a, p.live, p.staged, false, true, .{}, "swap", &why));
            ops.* = .{};
            try expectSwapped(a, p);
        } else if (k == 1) {
            try testing.expectError(error.Failed, swapDirectories(a, p.live, p.staged, false, true, .{}, "swap", &why));
            ops.* = .{};
            try expectOriginal(a, p);
        } else {
            try testing.expectError(error.NeedsIntervention, swapDirectories(a, p.live, p.staged, false, true, .{}, "swap", &why));
            try testing.expect(std.mem.indexOf(u8, why.msg, "cannot recover interrupted fallback swap") != null);
            ops.* = .{};
            const hold = try a.print("{s}" ++ fallback_hold_suffix, .{p.staged});
            try testing.expectEqualStrings("old\n", try payload(a, hold));
            if (k == 2) {
                try testing.expectEqualStrings("missing", kindOf(p.live));
                try testing.expectEqualStrings("new\n", try payload(a, p.staged));
            } else {
                try testing.expectEqualStrings("new\n", try payload(a, p.live));
                try testing.expectEqualStrings("missing", kindOf(p.staged));
            }
        }
    }
}

test "recovery after the first fallback rename" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try testPair(a, "recover1");
    defer common.fsx.deleteTree(a, common.fsx.cwd, p.base) catch {};
    const hold = try a.print("{s}" ++ fallback_hold_suffix, .{p.staged});
    try realRename(p.live, hold);
    var why: Why = .{};
    try recoverInterrupted(a, p.live, p.staged, &why);
    try expectOriginal(a, p);
}

test "recovery after the second fallback rename" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try testPair(a, "recover2");
    defer common.fsx.deleteTree(a, common.fsx.cwd, p.base) catch {};
    const hold = try a.print("{s}" ++ fallback_hold_suffix, .{p.staged});
    try realRename(p.live, hold);
    try realRename(p.staged, p.live);
    var why: Why = .{};
    try recoverInterrupted(a, p.live, p.staged, &why);
    try expectOriginal(a, p);
}

fn linkTo(target: []const u8, link: []const u8) !void {
    var zt: [sys.path_max:0]u8 = undefined;
    var zl: [sys.path_max:0]u8 = undefined;
    const left = try sys.z(&zt, target);
    const right = try sys.z(&zl, link);
    try testing.expect(linux.errno(linux.symlinkat(left.ptr, linux.AT.FDCWD, right.ptr)) == .SUCCESS);
}

fn linkText(a: Allocator, path: []const u8) ![]const u8 {
    var zb: [sys.path_max:0]u8 = undefined;
    var buf: [sys.path_max]u8 = undefined;
    const z = try sys.z(&zb, path);
    const n = try sys.call(linux.readlinkat, .{ linux.AT.FDCWD, z.ptr, &buf, buf.len });
    return a.dupe(u8, buf[0..n]);
}

test "an occupied fallback hold is not an interrupted swap" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const outside = try a.print("/tmp/esr-outside-{d}", .{linux.getpid()});
    defer common.fsx.deleteTree(a, common.fsx.cwd, outside) catch {};
    try atomic.makedirs(outside);
    var note: atomic.Why = .{};
    try atomic.atomicWrite(a, try a.print("{s}/PAYLOAD", .{outside}), "kept\n", .{}, &note);

    const linked = try testPair(a, "hold-link");
    defer common.fsx.deleteTree(a, common.fsx.cwd, linked.base) catch {};
    const link_hold = try a.print("{s}" ++ fallback_hold_suffix, .{linked.staged});
    try linkTo(outside, link_hold);
    var why: Why = .{};
    try testing.expectEqual(Method.@"renameat2-exchange", try swapDirectories(a, linked.live, linked.staged, true, true, .{}, "swap", &why));
    try testing.expectEqualStrings("new\n", try payload(a, linked.live));
    try testing.expectEqualStrings("old\n", try payload(a, linked.staged));
    try testing.expectEqualStrings(outside, try linkText(a, link_hold));
    try testing.expectEqualStrings("kept\n", try payload(a, outside));

    const parked = try testPair(a, "hold-dir");
    defer common.fsx.deleteTree(a, common.fsx.cwd, parked.base) catch {};
    const dir_hold = try a.print("{s}" ++ fallback_hold_suffix, .{parked.staged});
    try atomic.makedirs(dir_hold);
    try atomic.atomicWrite(a, try a.print("{s}/PAYLOAD", .{dir_hold}), "kept\n", .{}, &note);
    // A directory at the hold is not a spare name. Exchange does not use
    // it, and it still blocks the swap: the hold may be an interrupted
    // fallback the journal did not record.
    try testing.expectError(error.NeedsIntervention, swapDirectories(a, parked.live, parked.staged, true, true, .{}, "swap", &why));
    try testing.expect(std.mem.indexOf(u8, why.msg, "cannot recover interrupted fallback swap") != null);
    try testing.expectEqualStrings("kept\n", try payload(a, dir_hold));
    try testing.expectEqualStrings("old\n", try payload(a, parked.live));
    try testing.expectEqualStrings("new\n", try payload(a, parked.staged));

    const blocked = try testPair(a, "hold-fallback");
    defer common.fsx.deleteTree(a, common.fsx.cwd, blocked.base) catch {};
    const blocked_hold = try a.print("{s}" ++ fallback_hold_suffix, .{blocked.staged});
    try linkTo(outside, blocked_hold);
    try testing.expectError(error.NeedsIntervention, swapDirectories(a, blocked.live, blocked.staged, false, true, .{}, "swap", &why));
    try testing.expect(std.mem.indexOf(u8, why.msg, "refusing to fall back while fallback hold exists") != null);
    try testing.expect(std.mem.indexOf(u8, why.msg, blocked_hold) != null);
    try testing.expectEqualStrings("old\n", try payload(a, blocked.live));
    try testing.expectEqualStrings("new\n", try payload(a, blocked.staged));
    try testing.expectEqualStrings(outside, try linkText(a, blocked_hold));
    try testing.expectEqualStrings("kept\n", try payload(a, outside));
}

test "an occupied directory hold fails the fallback before any rename" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try testPair(a, "hold-refuse");
    defer common.fsx.deleteTree(a, common.fsx.cwd, p.base) catch {};
    const hold = try a.print("{s}" ++ fallback_hold_suffix, .{p.staged});
    try atomic.makedirs(hold);
    var note: atomic.Why = .{};
    try atomic.atomicWrite(a, try a.print("{s}/PAYLOAD", .{hold}), "kept\n", .{}, &note);
    var why: Why = .{};
    try testing.expectError(error.NeedsIntervention, swapDirectories(a, p.live, p.staged, false, true, .{}, "swap", &why));
    try testing.expect(std.mem.indexOf(u8, why.msg, "cannot recover interrupted fallback swap") != null);
    // The recovery report names each path's kind, not the hold pathname.
    try testing.expect(std.mem.indexOf(u8, why.msg, "live=dir, staged=dir, hold=dir") != null);
    try testing.expectEqualStrings("old\n", try payload(a, p.live));
    try testing.expectEqualStrings("new\n", try payload(a, p.staged));
    try testing.expectEqualStrings("kept\n", try payload(a, hold));
    try testing.expectEqualStrings("dir", kindOf(p.live));
    try testing.expectEqualStrings("dir", kindOf(p.staged));
}

test "a parent flush uses the pinned directory and does not follow a symlink" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const base = try a.print("/tmp/esr-flush-pin-{d}", .{linux.getpid()});
    defer common.fsx.deleteTree(a, common.fsx.cwd, base) catch {};
    const real = try a.print("{s}/real", .{base});
    const other = try a.print("{s}/other", .{base});
    const link = try a.print("{s}/link", .{base});
    try atomic.makedirs(try a.print("{s}/child", .{real}));
    try atomic.makedirs(other);
    var zt: [sys.path_max:0]u8 = undefined;
    var zl: [sys.path_max:0]u8 = undefined;
    _ = try sys.call(linux.symlinkat, .{ (try sys.z(&zt, real)).ptr, linux.AT.FDCWD, (try sys.z(&zl, link)).ptr });
    try testing.expectError(error.NotDir, fsyncPinned(link));
    try fsyncPinned(real);
    try testing.expectEqualStrings("dir", kindOf(try a.print("{s}/child", .{real})));
    try testing.expectEqualStrings("dir", kindOf(other));
}

test "a directory flush returns an error when close fails" {
    try testing.expectError(error.InvalidArgument, prefix_mod.closeChecked(-1));
}

fn clearLandedFaults() void {
    disarmLandedFault();
}

test "a close after a landed exchange keeps the names" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try testPair(a, "ex-close");
    defer common.fsx.deleteTree(a, common.fsx.cwd, p.base) catch {};
    defer clearLandedFaults();
    impl.armLandedFault(.exchange_close, 0);
    var why: Why = .{};
    try testing.expectError(error.NeedsIntervention, swapDirectories(a, p.live, p.staged, true, false, .{}, "swap", &why));
    try expectSwapped(a, p);
}

test "a flush after a landed exchange stops for intervention" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try testPair(a, "ex-flush");
    defer common.fsx.deleteTree(a, common.fsx.cwd, p.base) catch {};
    defer clearLandedFaults();
    impl.armLandedFault(.exchange_fsync, 0);
    var why: Why = .{};
    try testing.expectError(error.NeedsIntervention, swapDirectories(a, p.live, p.staged, true, false, .{}, "swap", &why));
    try expectSwapped(a, p);
}

test "a close after a landed fallback rename keeps the names" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try testPair(a, "fb-close");
    defer common.fsx.deleteTree(a, common.fsx.cwd, p.base) catch {};
    defer clearLandedFaults();
    impl.armLandedFault(.rename_close, 3);
    var why: Why = .{};
    try testing.expectError(error.NeedsIntervention, swapDirectories(a, p.live, p.staged, false, true, .{}, "swap", &why));
    try expectSwapped(a, p);
}

test "a flush after a landed fallback rename stops for intervention" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try testPair(a, "fb-flush");
    defer common.fsx.deleteTree(a, common.fsx.cwd, p.base) catch {};
    defer clearLandedFaults();
    impl.armLandedFault(.rename_fsync, 3);
    var why: Why = .{};
    try testing.expectError(error.NeedsIntervention, swapDirectories(a, p.live, p.staged, false, true, .{}, "swap", &why));
    try expectSwapped(a, p);
}

test "a preview disk recovers a chain of fallback holds without moving them" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const base = try a.print("/tmp/esr-swap-preview-disk-{d}", .{linux.getpid()});
    common.fsx.deleteTree(a, common.fsx.cwd, base) catch {};
    defer common.fsx.deleteTree(a, common.fsx.cwd, base) catch {};
    const older = try a.print("{s}/.live.r1", .{base});
    const middle = try a.print("{s}/.live.r2", .{base});
    const newer = try a.print("{s}/.live.r3", .{base});
    const live = try a.print("{s}/live", .{base});
    try atomic.makedirs(older);
    try atomic.makedirs(middle);
    try atomic.makedirs(newer);
    try atomic.makedirs(live);
    var atomic_why: atomic.Why = .{};
    try atomic.atomicWrite(a, try a.print("{s}/PAYLOAD", .{older}), "r1\n", .{}, &atomic_why);
    try atomic.atomicWrite(a, try a.print("{s}/PAYLOAD", .{middle}), "r2\n", .{}, &atomic_why);
    try atomic.atomicWrite(a, try a.print("{s}/PAYLOAD", .{newer}), "r3\n", .{}, &atomic_why);
    try atomic.atomicWrite(a, try a.print("{s}/PAYLOAD", .{live}), "live\n", .{}, &atomic_why);
    const older_hold = try a.print("{s}" ++ fallback_hold_suffix, .{older});
    const middle_hold = try a.print("{s}" ++ fallback_hold_suffix, .{middle});
    const newer_hold = try a.print("{s}" ++ fallback_hold_suffix, .{newer});
    try realRename(middle, older_hold);
    try realRename(newer, middle_hold);
    try realRename(live, newer_hold);

    var disk: PreviewDisk = .{ .a = a };
    var why: Why = .{};
    try disk.recover(middle, older, &why);
    try disk.recover(newer, middle, &why);
    try disk.recover(live, newer, &why);
    try testing.expectEqualStrings("r1\n", try payload(a, disk.readAt(older)));
    try testing.expectEqualStrings("r2\n", try payload(a, disk.readAt(middle)));
    try testing.expectEqualStrings("r3\n", try payload(a, disk.readAt(newer)));
    try testing.expectEqualStrings("live\n", try payload(a, disk.readAt(live)));
    try testing.expect(!disk.missing(live));
    try testing.expect(disk.missing(newer_hold));
    try testing.expectEqualStrings("missing", kindOf(live));
    try testing.expectEqualStrings("dir", kindOf(newer_hold));

    try recoverEntries(a, middle, older, &why);
    try recoverEntries(a, newer, middle, &why);
    try recoverEntries(a, live, newer, &why);
    try testing.expectEqualStrings("r1\n", try payload(a, older));
    try testing.expectEqualStrings("r2\n", try payload(a, middle));
    try testing.expectEqualStrings("r3\n", try payload(a, newer));
    try testing.expectEqualStrings("live\n", try payload(a, live));
}

test "a preview refuses a hold in a parent of mode 0555 as the recovery does" {
    if (linux.geteuid() == 0) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_]bool{ true, false }) |plain| for ([_]bool{ true, false }) |live_missing| {
        const base = try a.print("/tmp/esr-swap-closed-hold-{d}-{}-{}", .{ linux.getpid(), plain, live_missing });
        const live = try a.print("{s}/live", .{base});
        const other = try a.print("{s}/.live.r1", .{base});
        const hold = try a.print("{s}" ++ fallback_hold_suffix, .{other});
        const kept = if (live_missing) other else live;
        var zb: [sys.path_max:0]u8 = undefined;
        try atomic.makedirs(kept);
        defer {
            clearLandedStop();
            _ = linux.fchmodat(common.fsx.cwd, (sys.z(&zb, base) catch unreachable).ptr, 0o755);
            common.fsx.deleteTree(a, common.fsx.cwd, base) catch {};
        }
        if (plain) try atomic.makedirs(hold) else {
            const made = linux.symlinkat("/", common.fsx.cwd, (try sys.z(&zb, hold)).ptr);
            try testing.expectEqual(linux.E.SUCCESS, linux.errno(made));
        }
        _ = linux.fchmodat(common.fsx.cwd, (try sys.z(&zb, base)).ptr, 0o555);

        var real: Why = .{};
        var one: Why = .{};
        var chain: Why = .{};
        var disk: PreviewDisk = .{ .a = a };
        const want: Error = if (plain) error.NeedsIntervention else error.Failed;
        clearLandedStop();
        try testing.expectError(want, previewRecover(a, live, other, &one));
        try testing.expectError(want, disk.recover(live, other, &chain));
        try testing.expect(!landedStop());
        try testing.expectError(want, recoverEntries(a, live, other, &real));
        try testing.expectEqual(plain, landedStop());
        try testing.expect(std.mem.indexOf(u8, real.msg, "[Errno 13] Permission denied") != null);
        try testing.expectEqualStrings(real.msg, one.msg);
        try testing.expectEqualStrings(real.msg, chain.msg);
        try testing.expect(!disk.missing(hold));
    };
}

test "a refused recovery rename stops for intervention while the hold stays occupied" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    defer {
        ops.* = .{};
        clearLandedStop();
    }
    for ([_]struct { swapped: bool, call: usize }{
        .{ .swapped = false, .call = 1 },
        .{ .swapped = true, .call = 1 },
        .{ .swapped = true, .call = 2 },
    }) |case| {
        const p = try testPair(a, "recover-refused");
        defer common.fsx.deleteTree(a, common.fsx.cwd, p.base) catch {};
        const hold = try a.print("{s}" ++ fallback_hold_suffix, .{p.staged});
        try realRename(p.live, hold);
        if (case.swapped) try realRename(p.staged, p.live);
        calls = 0;
        failing_call = case.call;
        ops.rename = failingRename;
        clearLandedStop();
        var why: Why = .{};
        try testing.expectError(error.NeedsIntervention, recoverEntries(a, p.live, p.staged, &why));
        try testing.expect(landedStop());
        try testing.expectEqual(case.call, calls);
        ops.* = .{};
        try testing.expectEqualStrings("old\n", try payload(a, hold));
        const moved = case.swapped and case.call == 1;
        try testing.expectEqualStrings(if (moved) "missing" else "dir", kindOf(p.staged));
        try testing.expectEqualStrings(if (moved) "dir" else "missing", kindOf(p.live));
        try testing.expectEqualStrings("new\n", try payload(a, if (moved) p.live else p.staged));
        clearLandedStop();
        try recoverEntries(a, p.live, p.staged, &why);
        try expectOriginal(a, p);
    }
}

test "a failed parent flush on a landed retry stops for intervention and keeps the intent" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try testPair(a, "landed-retry");
    defer common.fsx.deleteTree(a, common.fsx.cwd, p.base) catch {};
    defer {
        ops.* = .{};
        clearLandedStop();
    }
    const before_live = try common.fsx.statAt(common.fsx.cwd, p.live, false);
    const before_staged = try common.fsx.statAt(common.fsx.cwd, p.staged, false);
    try realRename(p.live, try a.print("{s}/aside", .{p.base}));
    try realRename(p.staged, p.live);
    try realRename(try a.print("{s}/aside", .{p.base}), p.staged);
    const intent = try a.print("{s}.swap-intent", .{p.staged});
    var note: atomic.Why = .{};
    try atomic.atomicWrite(a, intent, try a.print("exchange\n{d}:{d}\n{d}:{d}\n", .{ before_live.dev, before_live.ino, before_staged.dev, before_staged.ino }), .{}, &note);
    calls = 0;
    failing_call = 1;
    ops.sync_dir = failingSync;
    var why: Why = .{};
    try testing.expectError(error.NeedsIntervention, swapDirectories(a, p.live, p.staged, true, true, .{}, "swap", &why));
    try testing.expect(landedStop());
    ops.* = .{};
    try testing.expectEqualStrings("file", kindOf(intent));
    try expectSwapped(a, p);
    try testing.expectEqual(Method.@"renameat2-exchange", try swapDirectories(a, p.live, p.staged, true, true, .{}, "swap", &why));
    try testing.expect(!landedStop());
    try testing.expectEqualStrings("missing", kindOf(intent));
    try expectSwapped(a, p);
}
