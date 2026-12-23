//! Find the module files EasyBuild wrote and decide which install directory
//! each names.
const std = @import("std");
const linux = std.os.linux;
const common = @import("zig_common");
const main_mod = @import("main.zig");
const admin = @import("admin.zig");
const modulefile = @import("modulefile.zig");
const pathwalk = @import("pathwalk.zig");

const sys = common.sys;
const fsx = common.fsx;
const json = common.json;
const Allocator = std.mem.Allocator;

/// Refused, with the reason in the caller's `why`, or out of memory.
pub const Error = error{Refused} || Allocator.Error;

/// A symbolic link in the module tree: its path relative to the tree, and
/// its target as readlink gives it.
pub const Link = struct { rel: []const u8, target: []const u8 };

fn lessText(_: void, x: []const u8, y: []const u8) bool {
    return json.pyTextLess(x, y);
}

fn lessLink(_: void, x: Link, y: Link) bool {
    if (!std.mem.eql(u8, x.rel, y.rel)) return json.pyTextLess(x.rel, y.rel);
    return json.pyTextLess(x.target, y.target);
}

fn readlinkAt(a: Allocator, dir: sys.fd_t, name: []const u8) []const u8 {
    var name_buf: [sys.path_max:0]u8 = undefined;
    var buf: [sys.path_max]u8 = undefined;
    const z = sys.z(&name_buf, name) catch return "";
    const n = sys.call(std.os.linux.readlinkat, .{ dir, z.ptr, &buf, buf.len }) catch return "";
    return a.dupe(u8, buf[0..n]) catch "";
}

/// Open one directory component with `O_NOFOLLOW`, `O_DIRECTORY`, and `O_CLOEXEC`.
fn openNoFollowDir(dir: sys.fd_t, name: []const u8) Error!sys.fd_t {
    var name_buf: [sys.path_max:0]u8 = undefined;
    const z = sys.z(&name_buf, name) catch return error.Refused;
    const flags: linux.O = .{
        .DIRECTORY = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    };
    const rc = sys.call(linux.openat, .{ dir, z.ptr, flags, @as(linux.mode_t, 0) }) catch return error.Refused;
    return @as(sys.fd_t, @intCast(rc));
}

fn unreadableTree(a: Allocator, root: []const u8, why: *[]const u8) Error {
    why.* = a.print("module tree is unreadable: {s}", .{root}) catch "module tree is unreadable";
    return error.Refused;
}

fn refuseNotDir(a: Allocator, path: []const u8, why: *[]const u8) Error {
    why.* = a.print("module tree is not a real directory: {s}", .{path}) catch "module tree is not a real directory";
    return error.Refused;
}

fn refuseUnclassified(a: Allocator, path: []const u8, err: sys.Error, why: *[]const u8) Error {
    why.* = a.print("module tree component cannot be classified: {s}: {s}", .{ path, main_mod.osError(a, err, path) }) catch "module tree component cannot be classified";
    return error.Refused;
}

/// Open `path` from `/`, one component at a time. Components above the last
/// are followed. The last component is opened with `O_NOFOLLOW`. A real
/// directory is returned open, whatever its length. A symlink, a plain file,
/// or a special file is refused. A stat that cannot classify a component is
/// refused. The caller closes the descriptor.
fn openModulesRoot(a: Allocator, path_in: []const u8, why: *[]const u8) Error!sys.fd_t {
    const abs = admin.abspath(a, path_in);
    const trimmed = std.mem.trimEnd(u8, abs, "/");
    const path = if (abs.len != 0 and trimmed.len == 0) "/" else trimmed;
    if (path.len == 0) return refuseNotDir(a, path_in, why);
    switch (pathwalk.openProtected(path, path)) {
        .fd => |fd| return fd,
        .root => |err| return refuseUnclassified(a, "/", err, why),
        .outside => return refuseNotDir(a, path, why),
        .blocked => |b| {
            const st = fsx.statAt(b.parent, b.comp, false) catch |sterr| {
                const here = b.here;
                sys.close(b.parent);
                return refuseUnclassified(a, here, sterr, why);
            };
            const here = b.here;
            sys.close(b.parent);
            if (st.isLink() or !st.isDir()) return refuseNotDir(a, here, why);
            return unreadableTree(a, path, why);
        },
    }
}

fn walkOpened(
    a: Allocator,
    modules_root: []const u8,
    dir_path: []const u8,
    fd: sys.fd_t,
    dir_buf: []align(8) u8,
    files: *std.ArrayList([]const u8),
    links: *std.ArrayList(Link),
    why: *[]const u8,
) Error!void {
    var subdirs: std.ArrayList([]const u8) = .empty;
    var it = fsx.DirIter.initBorrowed(fd, dir_buf);
    defer it.deinit(a);
    while (it.next() catch {
        sys.close(fd);
        return unreadableTree(a, modules_root, why);
    }) |e| {
        if (e.name.len == 0 or std.mem.eql(u8, e.name, ".") or std.mem.eql(u8, e.name, "..")) continue;
        const name = a.dupe(u8, e.name) catch {
            sys.close(fd);
            return error.OutOfMemory;
        };
        const child = std.fs.path.join(a, &.{ dir_path, name }) catch {
            sys.close(fd);
            return error.OutOfMemory;
        };
        const st = fsx.statAtFlags(fd, name, linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT | linux.AT.STATX_DONT_SYNC, fsx.type_statx_mask) catch |err| {
            sys.close(fd);
            return refuseUnclassified(a, child, err, why);
        };
        if (st.isLink()) {
            links.append(a, .{ .rel = modulefile.relpath(a, child, modules_root), .target = readlinkAt(a, fd, name) }) catch {
                sys.close(fd);
                return error.OutOfMemory;
            };
        } else if (st.isDir()) {
            subdirs.append(a, name) catch {
                sys.close(fd);
                return error.OutOfMemory;
            };
        } else if (st.isReg() and (std.mem.endsWith(u8, name, ".lua") or std.mem.endsWith(u8, name, ".tcl"))) {
            files.append(a, child) catch {
                sys.close(fd);
                return error.OutOfMemory;
            };
        }
    }
    for (subdirs.items) |name| {
        const child = std.fs.path.join(a, &.{ dir_path, name }) catch {
            sys.close(fd);
            return error.OutOfMemory;
        };
        const child_fd = openNoFollowDir(fd, name) catch {
            sys.close(fd);
            // EACCES, EIO and ENOTDIR on a directory the walk already
            // classified are the same refusal: the module tree cannot be read.
            return unreadableTree(a, modules_root, why);
        };
        walkOpened(a, modules_root, child, child_fd, dir_buf, files, links, why) catch |err| {
            sys.close(fd);
            return err;
        };
    }
    sys.close(fd);
}

/// walk_module_tree: the regular .lua and .tcl files (sorted), and every
/// symbolic link as (relative path, link text); linked directories are not
/// entered. The root is opened one component at a time from `/`. Each child
/// is classified with `statAt` on the open parent descriptor, and a
/// subdirectory is opened `O_NOFOLLOW` from that descriptor before the
/// parent fd is closed. A stat that cannot classify the child is refused.
pub fn walkModuleTree(a: Allocator, modules_root: []const u8, why: *[]const u8) Error!struct { files: []const []const u8, links: []const Link } {
    const root = admin.abspath(a, modules_root);
    if (root.len < sys.path_max) {
        const st = fsx.statAtFlags(fsx.cwd, root, linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT | linux.AT.STATX_DONT_SYNC, fsx.type_statx_mask) catch return refuseNotDir(a, root, why);
        if (st.isLink() or !st.isDir()) return refuseNotDir(a, root, why);
    }
    const fd = try openModulesRoot(a, root, why);
    var files: std.ArrayList([]const u8) = .empty;
    var links: std.ArrayList(Link) = .empty;
    var dir_buf: [64 * 1024]u8 align(8) = undefined;
    try walkOpened(a, root, root, fd, &dir_buf, &files, &links, why);
    std.mem.sort([]const u8, files.items, {}, lessText);
    std.mem.sort(Link, links.items, {}, lessLink);
    return .{ .files = files.items, .links = links.items };
}

/// One installation a module file names: the staged tree, the stable live
/// tree, and the module text with its root set to the live tree.
pub const Install = struct { staged: []const u8, live: []const u8, text: []const u8 };

/// The staged path `swapInstallFor` would use, and the relative path under
/// the stage software tree. The directory does not have to exist.
pub const StagedPath = struct { staged: []const u8, relative: []const u8 };

/// The staged path named by `text`. A root under the stage software tree is
/// that path. A root under the live software tree is the same relative path
/// under the stage software tree.
pub fn stagedInstallPath(a: Allocator, text: []const u8, stage_software: []const u8, live_software: []const u8, why: *[]const u8) Error!StagedPath {
    const r = modulefile.parseRoot(text) orelse {
        why.* = "module file has no root assignment";
        return error.Refused;
    };
    if (r.path.len == 0) {
        why.* = "module file has no root assignment";
        return error.Refused;
    }
    const root_abs = admin.abspath(a, r.path);
    const stage_abs = admin.abspath(a, stage_software);
    const live_abs = admin.abspath(a, live_software);
    // The root text of a staged module file selects the live directory
    // that is exchanged. A root that is the stage or the live software
    // tree itself would make the whole software tree the swap target, so it
    // is refused: an installation is a directory under the tree.
    if (std.mem.eql(u8, root_abs, stage_abs) or std.mem.eql(u8, root_abs, live_abs)) {
        why.* = try a.print("module root {s} is the software tree itself, not an installation under it; the software root is never a swap target", .{root_abs});
        return error.Refused;
    }
    if (admin.isWithin(a, root_abs, stage_abs)) {
        return .{ .staged = root_abs, .relative = try underTree(a, root_abs, stage_abs, why) };
    }
    if (admin.isWithin(a, root_abs, live_abs)) {
        const relative = try underTree(a, root_abs, live_abs, why);
        return .{ .staged = try std.fs.path.join(a, &.{ stage_abs, relative }), .relative = relative };
    }
    why.* = try a.print("module root {s} is outside both the stage software tree {s} and the live software tree {s}", .{ root_abs, stage_abs, live_abs });
    return error.Refused;
}

/// The path of `root_abs` under `tree_abs`, for a root inside that tree.
/// `.` would name the tree itself and a leading `..` a path outside it;
/// neither is an installation, whatever spelling of the two paths led
/// there.
fn underTree(a: Allocator, root_abs: []const u8, tree_abs: []const u8, why: *[]const u8) Error![]const u8 {
    const relative = modulefile.relpath(a, root_abs, tree_abs);
    if (relative.len == 0 or std.mem.eql(u8, relative, ".") or std.mem.eql(u8, relative, "..") or std.mem.startsWith(u8, relative, "../") or relative[0] == '/') {
        why.* = try a.print("module root {s} is not an installation under the software tree {s}; the software root is never a swap target", .{ root_abs, tree_abs });
        return error.Refused;
    }
    return relative;
}

fn refuseEscape(a: Allocator, staged: []const u8, why: *[]const u8) Error {
    why.* = try a.print("staged installation escapes this run: {s}", .{staged});
    return error.Refused;
}

fn openStageRoot(a: Allocator, stage_abs: []const u8, staged: []const u8, why: *[]const u8) Error!sys.fd_t {
    switch (pathwalk.openProtected(stage_abs, stage_abs)) {
        .fd => |fd| return fd,
        .root => return refuseEscape(a, staged, why),
        .outside => return refuseEscape(a, staged, why),
        .blocked => |b| {
            sys.close(b.parent);
            return refuseEscape(a, staged, why);
        },
    }
}

fn stagedSuffix(stage_abs: []const u8, staged: []const u8) ?[]const u8 {
    const stage = if (std.mem.eql(u8, stage_abs, "/")) stage_abs else std.mem.trimEnd(u8, stage_abs, "/");
    const path = if (std.mem.eql(u8, staged, "/")) staged else std.mem.trimEnd(u8, staged, "/");
    if (std.mem.eql(u8, stage, "/")) {
        if (path.len == 0 or path[0] != '/') return null;
        if (std.mem.eql(u8, path, "/")) return ".";
        return path[1..];
    }
    if (std.mem.eql(u8, path, stage)) return ".";
    if (path.len > stage.len and std.mem.startsWith(u8, path, stage) and path[stage.len] == '/') return path[stage.len + 1 ..];
    return null;
}

fn canonicalStaysInside(a: Allocator, staged: []const u8, stage_abs: []const u8, why: *[]const u8) Error!void {
    var staged_buf: [sys.path_max]u8 = undefined;
    var stage_buf: [sys.path_max]u8 = undefined;
    const staged_real = fsx.realpath(fsx.cwd, staged, &staged_buf) catch return refuseEscape(a, staged, why);
    const stage_real = fsx.realpath(fsx.cwd, stage_abs, &stage_buf) catch return refuseEscape(a, staged, why);
    const staged_trim = if (std.mem.eql(u8, staged_real, "/")) staged_real else std.mem.trimEnd(u8, staged_real, "/");
    const stage_trim = if (std.mem.eql(u8, stage_real, "/")) stage_real else std.mem.trimEnd(u8, stage_real, "/");
    if (std.mem.eql(u8, staged_trim, stage_trim)) return;
    if (admin.isWithin(a, staged_trim, stage_trim)) return;
    return refuseEscape(a, staged, why);
}

fn requireRealStagedDir(a: Allocator, stage_abs: []const u8, staged: []const u8, why: *[]const u8) Error!void {
    const relative = stagedSuffix(stage_abs, staged) orelse return refuseEscape(a, staged, why);
    var fd = try openStageRoot(a, stage_abs, staged, why);
    defer sys.close(fd);
    if (std.mem.eql(u8, relative, ".")) return canonicalStaysInside(a, staged, stage_abs, why);
    var rest = relative;
    while (rest.len > 0) {
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
        const comp = rest[0..slash];
        rest = if (slash == rest.len) rest[rest.len..] else rest[slash + 1 ..];
        if (comp.len == 0 or std.mem.eql(u8, comp, ".") or std.mem.eql(u8, comp, "..")) return refuseEscape(a, staged, why);
        const st = fsx.statAtFlags(fd, comp, linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT | linux.AT.STATX_DONT_SYNC, fsx.type_statx_mask) catch return refuseEscape(a, staged, why);
        if (st.isLink() or !st.isDir()) return refuseEscape(a, staged, why);
        const next = openNoFollowDir(fd, comp) catch return refuseEscape(a, staged, why);
        sys.close(fd);
        fd = next;
    }
    try canonicalStaysInside(a, staged, stage_abs, why);
}

/// swap_install_for: the staged tree, the stable live tree, and the module
/// text pointing at the live tree.
pub fn swapInstallFor(a: Allocator, text: []const u8, stage_software: []const u8, live_software: []const u8, why: *[]const u8) Error!Install {
    const found = try stagedInstallPath(a, text, stage_software, live_software, why);
    const staged = found.staged;
    const relative = found.relative;
    const live_abs = admin.abspath(a, live_software);
    // stagedInstallPath refuses a root that is a software tree itself, so
    // `relative` names a directory under the tree and `live` is never the
    // software root.
    const live = try std.fs.path.join(a, &.{ live_abs, relative });
    if (!std.mem.eql(u8, main_mod.lstatKind(staged), "dir")) {
        why.* = try a.print("staged installation is not a real directory: {s}", .{staged});
        return error.Refused;
    }
    try requireRealStagedDir(a, admin.abspath(a, stage_software), staged, why);
    const new_text = modulefile.rewriteRoot(a, text, live, why) catch |err| return switch (err) {
        error.Refused => error.Refused,
        error.OutOfMemory => error.OutOfMemory,
    };
    return .{ .staged = staged, .live = live, .text = new_text };
}

/// Texts of the module files that could be read, plus the first read or
/// UTF-8 failure. A bad file does not drop the files already read.
pub const ModuleTexts = struct {
    files: []const []const u8,
    texts: std.StringArrayHashMapUnmanaged([]const u8),
    why: []const u8 = "",
};

pub fn readModuleTexts(a: Allocator, files: []const []const u8) Allocator.Error!ModuleTexts {
    var texts: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    var good: std.ArrayList([]const u8) = .empty;
    var why: []const u8 = "";
    for (files) |p| {
        const opened = pathwalk.openFile(p, true) catch |err| {
            if (why.len == 0) why = try a.print("cannot read staged module file {s}: {s}", .{ p, main_mod.osError(a, err, p) });
            continue;
        };
        defer sys.close(opened.fd);
        const t = fsx.readAll(a, opened.fd, 64 << 20) catch |err| {
            if (why.len == 0) why = try a.print("cannot read staged module file {s}: {s}", .{ p, main_mod.osError(a, err, p) });
            continue;
        };
        if (!std.unicode.utf8ValidateSlice(t)) {
            if (why.len == 0) why = try a.print("{s} is not UTF-8 text", .{p});
            continue;
        }
        try texts.put(a, p, t);
        try good.append(a, p);
    }
    return .{ .files = good.items, .texts = texts, .why = why };
}

/// order_module_files: dependencies first, ties and the remainder of a
/// cycle in path order. Returns the order and each file's text. Every file
/// is read; the first unreadable or non-UTF-8 file is reported after that.
pub fn orderModuleFiles(a: Allocator, files: []const []const u8, modules_root: []const u8, why: *[]const u8) Error!struct { order: []const []const u8, texts: std.StringArrayHashMapUnmanaged([]const u8) } {
    const read = try readModuleTexts(a, files);
    if (read.why.len != 0) {
        why.* = read.why;
        return error.Refused;
    }
    const texts = read.texts;
    var by_identity: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    for (files) |p| {
        const id = modulefile.moduleIdentity(a, modules_root, p);
        if (!by_identity.contains(id)) try by_identity.put(a, id, p);
    }
    var incoming: std.StringArrayHashMapUnmanaged(usize) = .empty;
    var children: std.StringArrayHashMapUnmanaged(std.ArrayList([]const u8)) = .empty;
    for (files) |p| {
        try incoming.put(a, p, 0);
        try children.put(a, p, .empty);
    }
    for (files) |p| {
        for (try modulefile.loads(a, texts.get(p).?)) |name| {
            const earlier = by_identity.get(name) orelse continue;
            if (std.mem.eql(u8, earlier, p)) continue;
            incoming.getPtr(p).?.* += 1;
            try children.getPtr(earlier).?.append(a, p);
        }
    }
    var ready: std.ArrayList([]const u8) = .empty;
    for (files) |p| if (incoming.get(p).? == 0) try ready.append(a, p);
    std.mem.sort([]const u8, ready.items, {}, lessText);
    var ordered: std.ArrayList([]const u8) = .empty;
    var seen: std.StringArrayHashMapUnmanaged(void) = .empty;
    while (ready.items.len > 0) {
        const p = ready.orderedRemove(0);
        if (seen.contains(p)) continue;
        try seen.put(a, p, {});
        try ordered.append(a, p);
        for (children.get(p).?.items) |c| {
            const n = incoming.getPtr(c).?;
            n.* -= 1;
            if (n.* == 0) try ready.append(a, c);
        }
        std.mem.sort([]const u8, ready.items, {}, lessText);
    }
    for (files) |p| if (!seen.contains(p)) try ordered.append(a, p);
    return .{ .order = ordered.items, .texts = texts };
}

/// map_link_target: an absolute target inside the staged module tree points
/// at the same relative path in the live tree.
pub fn mapLinkTarget(a: Allocator, target: []const u8, stage_modules: []const u8, live_modules: []const u8) []const u8 {
    if (target.len == 0 or target[0] != '/') return target;
    const target_abs = admin.abspath(a, target);
    const stage_abs = admin.abspath(a, stage_modules);
    if (admin.isWithin(a, target_abs, stage_abs)) {
        const rel = modulefile.relpath(a, target_abs, stage_abs);
        if (std.mem.eql(u8, rel, ".")) return admin.abspath(a, live_modules);
        return std.fs.path.join(a, &.{ admin.abspath(a, live_modules), rel }) catch target_abs;
    }
    return target_abs;
}

test "ordering puts dependencies first and maps links" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const base = try a.print("/tmp/esr-discover-{d}", .{std.os.linux.getpid()});
    defer fsx.deleteTree(a, fsx.cwd, base) catch {};
    const m = try a.print("{s}/all", .{base});
    try common.atomic.makedirs(try a.print("{s}/zlib", .{m}));
    try common.atomic.makedirs(try a.print("{s}/app", .{m}));
    var why: common.atomic.Why = .{};
    try common.atomic.atomicWrite(a, try a.print("{s}/app/1.lua", .{m}), "load(\"zlib/2\")\n", .{}, &why);
    try common.atomic.atomicWrite(a, try a.print("{s}/zlib/2.lua", .{m}), "whatis(\"z\")\n", .{}, &why);
    var w: []const u8 = "";
    const tree = try walkModuleTree(a, m, &w);
    try std.testing.expectEqual(@as(usize, 2), tree.files.len);
    const o = try orderModuleFiles(a, tree.files, m, &w);
    try std.testing.expect(std.mem.endsWith(u8, o.order[0], "zlib/2.lua"));
    const bad = try a.print("{s}/app/bad.lua", .{m});
    try common.atomic.atomicWrite(a, bad, "local root = \"/x\"\n\xff\n", .{}, &why);
    try std.testing.expectError(error.Refused, orderModuleFiles(a, &.{bad}, m, &w));
    try std.testing.expect(std.mem.endsWith(u8, w, " is not UTF-8 text"));
    try std.testing.expectEqualStrings("/live/all/x", mapLinkTarget(a, "/stage/all/x", "/stage", "/live"));
    try std.testing.expectEqualStrings("rel/x", mapLinkTarget(a, "rel/x", "/stage", "/live"));
}

test "a module root that is the software tree itself is refused" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const stage = "/apps/demo/state/generations/r1/software";
    const live = "/apps/demo/software";
    const roots = [_][]const u8{
        live,
        live ++ "/",
        live ++ "/.",
        live ++ "/zlib/..",
        "/apps/demo/./software",
        stage,
        stage ++ "/",
        stage ++ "/zlib/1/../..",
    };
    for (roots) |root| {
        const text = try a.print("local root = \"{s}\"\n", .{root});
        var why: []const u8 = "";
        try std.testing.expectError(error.Refused, stagedInstallPath(a, text, stage, live, &why));
        try std.testing.expect(std.mem.endsWith(u8, why, "the software root is never a swap target"));
        why = "";
        try std.testing.expectError(error.Refused, swapInstallFor(a, text, stage, live, &why));
        try std.testing.expect(std.mem.endsWith(u8, why, "the software root is never a swap target"));
    }
    // A trailing slash on the tree arguments names the same tree.
    var why: []const u8 = "";
    try std.testing.expectError(error.Refused, stagedInstallPath(a, "local root = \"" ++ live ++ "\"\n", stage ++ "/", live ++ "/", &why));

    const from_live = try stagedInstallPath(a, "local root = \"" ++ live ++ "/zlib/1\"\n", stage, live, &why);
    try std.testing.expectEqualStrings(stage ++ "/zlib/1", from_live.staged);
    try std.testing.expectEqualStrings("zlib/1", from_live.relative);
    const from_stage = try stagedInstallPath(a, "local root = \"" ++ stage ++ "/zlib/1\"\n", stage, live, &why);
    try std.testing.expectEqualStrings(stage ++ "/zlib/1", from_stage.staged);
    try std.testing.expectEqualStrings("zlib/1", from_stage.relative);
    try std.testing.expectError(error.Refused, stagedInstallPath(a, "local root = \"/apps/demo/softwarex/zlib/1\"\n", stage, live, &why));
}
