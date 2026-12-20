//! The SONAMEs of the shared libraries in the `lib` and `lib64` directories
//! of an installation: the DT_SONAME of each ELF object that has one.
const std = @import("std");
const linux = std.os.linux;
const common = @import("zig_common");
const pathwalk = @import("pathwalk.zig");

const sys = common.sys;
const elfinfo = common.elfinfo;
const fsx = common.fsx;
const Py = common.json.Py;
const Allocator = std.mem.Allocator;

const dt_null = 0;
const dt_strtab = 5;
const dt_strsz = 10;
const dt_soname = 14;

/// The two directories of an installation that hold its libraries.
pub const library_dirs = [_][]const u8{ "lib", "lib64" };

/// The DT_SONAME of the ELF object `fd` holds, or null when the file is not
/// an ELF object, has no dynamic section or names no SONAME. A damaged
/// header yields null as well.
pub fn sonameOf(a: Allocator, fd: sys.fd_t) ?[]const u8 {
    const mapped = elfinfo.mapFile(std.heap.page_allocator, fd, std.math.maxInt(usize)) catch return null;
    defer mapped.deinit();
    const img = elfinfo.Image.parse(mapped.bytes) catch return null;
    const dyn = (img.dynamic() catch return null) orelse return null;
    const name = (dyn.soname() catch return null) orelse return null;
    if (name.len == 0) return null;
    return a.dupe(u8, name) catch null;
}

/// Open `name` in `dir`. A final symlink is followed only when its target
/// is one path component in the same directory, so a link cannot escape
/// `lib` or `lib64`. Anything else is skipped.
fn openLibrary(dir: sys.fd_t, name: []const u8) ?struct { fd: sys.fd_t, stat: fsx.Stat } {
    if (fsx.openRegularNoAtime(dir, name, false)) |opened| {
        return .{ .fd = opened.fd, .stat = opened.stat };
    } else |err| switch (err) {
        error.SymLink => {},
        else => return null,
    }
    var buf: [sys.path_max]u8 = undefined;
    var zb: [sys.path_max:0]u8 = undefined;
    const z = sys.z(&zb, name) catch return null;
    const n = sys.call(linux.readlinkat, .{ dir, z.ptr, &buf, buf.len }) catch return null;
    if (n == 0 or n >= buf.len) return null;
    const target = buf[0..n];
    if (std.mem.findScalar(u8, target, '/') != null) return null;
    if (std.mem.eql(u8, target, ".") or std.mem.eql(u8, target, "..")) return null;
    const opened = fsx.openRegularNoAtime(dir, target, false) catch return null;
    return .{ .fd = opened.fd, .stat = opened.stat };
}

/// The SONAMEs found in `tree`/lib and `tree`/lib64, sorted, each once. A
/// symbolic link is followed when it stays in the same directory; an entry
/// that is not a readable ELF object with a SONAME adds nothing.
pub fn collect(a: Allocator, tree: []const u8) Allocator.Error![]const []const u8 {
    var found: std.StringArrayHashMapUnmanaged(void) = .empty;
    var dir_buf: [64 * 1024]u8 align(8) = undefined;
    for (library_dirs) |sub| {
        const dir_path = try std.fs.path.join(a, &.{ tree, sub });
        const dir = pathwalk.openDir(dir_path, true) catch continue;
        defer sys.close(dir);
        var it = fsx.DirIter.initBorrowed(dir, &dir_buf);
        defer it.deinit(a);
        while (it.next() catch null) |e| {
            if (e.name.len == 0) continue;
            const f = openLibrary(dir, e.name) orelse continue;
            defer sys.close(f.fd);
            if (!f.stat.isReg()) continue;
            const name = sonameOf(a, f.fd) orelse continue;
            try found.put(a, name, {});
        }
    }
    const names = try a.dupe([]const u8, found.keys());
    std.mem.sort([]const u8, names, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    return names;
}

fn fileSha(fd: sys.fd_t) ?[]const u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [64 * 1024]u8 = undefined;
    var off: u64 = 0;
    while (true) {
        const rc = linux.pread(fd, &buf, buf.len, @intCast(off));
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return null,
        }
        if (rc == 0) break;
        h.update(buf[0..rc]);
        off += rc;
    }
    var out: [32]u8 = undefined;
    h.final(&out);
    fsx.adviseDontNeed(fd);
    const hex = std.fmt.bytesToHex(out, .lower);
    return std.heap.page_allocator.dupe(u8, &hex) catch null;
}

/// One shared library of an installation and the SHA-256 of its bytes.
pub const Digest = struct { name: []const u8, sha256: []const u8 };

/// The regular files whose name holds `.so` directly in `tree`/lib and
/// `tree`/lib64, each as `lib/NAME` or `lib64/NAME` with its digest, sorted by
/// name. A same-directory link is followed and hashed under the link's name.
/// A file or directory that cannot be read adds nothing.
pub fn digests(a: Allocator, tree: []const u8) Allocator.Error![]const Digest {
    var found: std.ArrayList(Digest) = .empty;
    var dir_buf: [64 * 1024]u8 align(8) = undefined;
    const so_finder = common.simd.Finder.init(".so");
    for (library_dirs) |sub| {
        const dir_path = try std.fs.path.join(a, &.{ tree, sub });
        const dir = pathwalk.openDir(dir_path, true) catch continue;
        defer sys.close(dir);
        var it = fsx.DirIter.initBorrowed(dir, &dir_buf);
        defer it.deinit(a);
        while (it.next() catch null) |e| {
            if (so_finder.find(e.name) == null) continue;
            const f = openLibrary(dir, e.name) orelse continue;
            defer sys.close(f.fd);
            if (!f.stat.isReg()) continue;
            const sha = fileSha(f.fd) orelse continue;
            try found.append(a, .{ .name = try std.fmt.allocPrint(a, "{s}/{s}", .{ sub, e.name }), .sha256 = sha });
        }
    }
    std.mem.sort(Digest, found.items, {}, struct {
        fn lt(_: void, x: Digest, y: Digest) bool {
            return std.mem.lessThan(u8, x.name, y.name);
        }
    }.lt);
    return found.items;
}

/// The digests as a JSON object from library name to SHA-256.
pub fn digestsPy(a: Allocator, libs: []const Digest) Allocator.Error!Py {
    const out = try a.alloc(Py.Entry, libs.len);
    for (libs, out) |l, *slot| slot.* = .{ .key = l.name, .value = Py.s(l.sha256) };
    return .{ .dict = out };
}

/// The names in `want` that `have` lacks, in the order of `want`.
pub fn missing(a: Allocator, want: []const []const u8, have: []const []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (want) |name| {
        var present = false;
        for (have) |h| present = present or std.mem.eql(u8, h, name);
        if (!present) try out.append(a, name);
    }
    return out.items;
}

// An ELF64 little-endian shared object with one PT_LOAD over the whole file
// and one PT_DYNAMIC holding DT_STRTAB, DT_STRSZ and, with `soname`, DT_SONAME.
fn elfWithSoname(a: Allocator, soname: ?[]const u8) ![]u8 {
    var strs: std.ArrayList(u8) = .empty;
    try strs.append(a, 0);
    const name_off = strs.items.len;
    if (soname) |n| {
        try strs.appendSlice(a, n);
        try strs.append(a, 0);
    }
    const ehsize = 64;
    const phsize = 56;
    const dyn_off = ehsize + 2 * phsize;
    const entries: usize = if (soname != null) 4 else 3;
    const str_off = dyn_off + entries * 16;
    const total = str_off + strs.items.len;
    const base: u64 = 0x400000;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "\x7fELF\x02\x01\x01");
    try out.appendNTimes(a, 0, 9);
    const w = struct {
        fn put(al: Allocator, list: *std.ArrayList(u8), comptime T: type, v: T) !void {
            var b: [@sizeOf(T)]u8 = undefined;
            std.mem.writeInt(T, &b, v, .little);
            try list.appendSlice(al, &b);
        }
    };
    try w.put(a, &out, u16, 3);
    try w.put(a, &out, u16, 62);
    try w.put(a, &out, u32, 1);
    try w.put(a, &out, u64, 0);
    try w.put(a, &out, u64, ehsize);
    try w.put(a, &out, u64, 0);
    try w.put(a, &out, u32, 0);
    try w.put(a, &out, u16, ehsize);
    try w.put(a, &out, u16, phsize);
    try w.put(a, &out, u16, 2);
    try w.put(a, &out, u16, 0);
    try w.put(a, &out, u16, 0);
    try w.put(a, &out, u16, 0);
    // PT_LOAD
    try w.put(a, &out, u32, 1);
    try w.put(a, &out, u32, 6);
    try w.put(a, &out, u64, 0);
    try w.put(a, &out, u64, base);
    try w.put(a, &out, u64, base);
    try w.put(a, &out, u64, total);
    try w.put(a, &out, u64, total);
    try w.put(a, &out, u64, 0x1000);
    // PT_DYNAMIC
    try w.put(a, &out, u32, 2);
    try w.put(a, &out, u32, 6);
    try w.put(a, &out, u64, dyn_off);
    try w.put(a, &out, u64, base + dyn_off);
    try w.put(a, &out, u64, base + dyn_off);
    try w.put(a, &out, u64, entries * 16);
    try w.put(a, &out, u64, entries * 16);
    try w.put(a, &out, u64, 8);
    try w.put(a, &out, u64, dt_strtab);
    try w.put(a, &out, u64, base + str_off);
    try w.put(a, &out, u64, dt_strsz);
    try w.put(a, &out, u64, strs.items.len);
    if (soname != null) {
        try w.put(a, &out, u64, dt_soname);
        try w.put(a, &out, u64, name_off);
    }
    try w.put(a, &out, u64, dt_null);
    try w.put(a, &out, u64, 0);
    try out.appendSlice(a, strs.items);
    return out.items;
}

fn writeFile(path: []const u8, data: []const u8) !void {
    const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    defer sys.close(fd);
    try sys.writeAll(fd, data);
}

test "collect reads the SONAME of each library in lib and lib64" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try a.print("/tmp/esr-soname-{d}", .{linux.getpid()});
    defer fsx.deleteTree(a, fsx.cwd, root) catch {};
    try common.atomic.makedirs(try a.print("{s}/lib", .{root}));
    try common.atomic.makedirs(try a.print("{s}/lib64", .{root}));
    try writeFile(try a.print("{s}/lib/libfoo.so.1.2.3", .{root}), try elfWithSoname(a, "libfoo.so.1"));
    try writeFile(try a.print("{s}/lib64/libbar.so.4", .{root}), try elfWithSoname(a, "libbar.so.4"));
    try writeFile(try a.print("{s}/lib/libnone.so", .{root}), try elfWithSoname(a, null));
    try writeFile(try a.print("{s}/lib/notes.txt", .{root}), "text\n");
    const link = try a.print("{s}/lib/libfoo.so.1", .{root});
    var zt: [sys.path_max:0]u8 = undefined;
    var zl: [sys.path_max:0]u8 = undefined;
    _ = try sys.call(linux.symlinkat, .{ (try sys.z(&zt, "libfoo.so.1.2.3")).ptr, linux.AT.FDCWD, (try sys.z(&zl, link)).ptr });
    const names = try collect(a, root);
    try std.testing.expectEqual(@as(usize, 2), names.len);
    try std.testing.expectEqualStrings("libbar.so.4", names[0]);
    try std.testing.expectEqualStrings("libfoo.so.1", names[1]);
    const sums = try digests(a, root);
    try std.testing.expectEqual(@as(usize, 4), sums.len);
    try std.testing.expectEqualStrings("lib/libfoo.so.1", sums[0].name);
    try std.testing.expectEqualStrings("lib/libfoo.so.1.2.3", sums[1].name);
    try std.testing.expectEqualStrings(sums[0].sha256, sums[1].sha256);
    try std.testing.expectEqualStrings("lib64/libbar.so.4", sums[3].name);
    const gone = try missing(a, names, &.{"libfoo.so.1"});
    try std.testing.expectEqual(@as(usize, 1), gone.len);
    try std.testing.expectEqualStrings("libbar.so.4", gone[0]);
}
