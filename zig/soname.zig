//! The SONAMEs of the shared libraries in the `lib` and `lib64` directories
//! of an installation: the DT_SONAME of each ELF object that has one.
const std = @import("std");
const linux = std.os.linux;
const common = @import("zig_common");
const pathwalk = @import("pathwalk.zig");

const sys = common.sys;
const fsx = common.fsx;
const Py = common.json.Py;
const Allocator = std.mem.Allocator;

const pt_load = 1;
const pt_dynamic = 2;
const dt_null = 0;
const dt_strtab = 5;
const dt_strsz = 10;
const dt_soname = 14;

const max_phnum = 4096;
const max_dynamic = 64 * 1024;
const max_name = 4096;

/// The two directories of an installation that hold its libraries.
pub const library_dirs = [_][]const u8{ "lib", "lib64" };

const Class = struct {
    wide: bool,
    endian: std.builtin.Endian,

    fn word(self: Class) usize {
        return if (self.wide) 8 else 4;
    }

    fn read(self: Class, buf: []const u8, off: usize) ?u64 {
        if (off + self.word() > buf.len) return null;
        if (self.wide) return std.mem.readInt(u64, buf[off..][0..8], self.endian);
        return std.mem.readInt(u32, buf[off..][0..4], self.endian);
    }

    fn read32(self: Class, buf: []const u8, off: usize) ?u32 {
        if (off + 4 > buf.len) return null;
        return std.mem.readInt(u32, buf[off..][0..4], self.endian);
    }

    fn read16(self: Class, buf: []const u8, off: usize) ?u16 {
        if (off + 2 > buf.len) return null;
        return std.mem.readInt(u16, buf[off..][0..2], self.endian);
    }
};

pub fn readAt(fd: sys.fd_t, buf: []u8, off: u64) bool {
    if (off > std.math.maxInt(i64)) return false;
    var done: usize = 0;
    while (done < buf.len) {
        const at = std.math.add(u64, off, done) catch return false;
        if (at > std.math.maxInt(i64)) return false;
        const rc = linux.pread(fd, buf[done..].ptr, buf.len - done, @intCast(at));
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return false,
        }
        if (rc == 0) return false;
        done += rc;
    }
    return true;
}

const Load = struct { offset: u64, vaddr: u64, filesz: u64 };

/// The DT_SONAME of the ELF object `fd` holds, or null when the file is not
/// an ELF object, has no dynamic section or names no SONAME. A damaged
/// header yields null as well.
pub fn sonameOf(a: Allocator, fd: sys.fd_t) ?[]const u8 {
    var eh: [64]u8 = undefined;
    if (!readAt(fd, eh[0..16], 0)) return null;
    if (!std.mem.eql(u8, eh[0..4], "\x7fELF")) return null;
    const wide = switch (eh[4]) {
        1 => false,
        2 => true,
        else => return null,
    };
    const endian: std.builtin.Endian = switch (eh[5]) {
        1 => .little,
        2 => .big,
        else => return null,
    };
    const class: Class = .{ .wide = wide, .endian = endian };
    const ehsize: usize = if (wide) 64 else 52;
    if (!readAt(fd, eh[16..ehsize], 16)) return null;
    const phoff = class.read(eh[0..ehsize], if (wide) 32 else 28) orelse return null;
    const phentsize: usize = class.read16(eh[0..ehsize], if (wide) 54 else 42) orelse return null;
    const phnum: usize = class.read16(eh[0..ehsize], if (wide) 56 else 44) orelse return null;
    const ph_min: usize = if (wide) 56 else 32;
    if (phnum == 0 or phnum > max_phnum or phentsize < ph_min) return null;

    var loads: std.ArrayList(Load) = .empty;
    defer loads.deinit(a);
    var dyn: ?Load = null;
    var ph: [56]u8 = undefined;
    for (0..phnum) |i| {
        const at = std.math.add(u64, phoff, @as(u64, i) * phentsize) catch return null;
        if (!readAt(fd, ph[0..ph_min], at)) return null;
        const kind = class.read32(ph[0..ph_min], 0) orelse return null;
        const entry: Load = .{
            .offset = class.read(ph[0..ph_min], if (wide) 8 else 4) orelse return null,
            .vaddr = class.read(ph[0..ph_min], if (wide) 16 else 8) orelse return null,
            .filesz = class.read(ph[0..ph_min], if (wide) 32 else 16) orelse return null,
        };
        if (kind == pt_load) loads.append(a, entry) catch return null;
        if (kind == pt_dynamic) dyn = entry;
    }
    const d = dyn orelse return null;
    if (d.filesz == 0 or d.filesz > max_dynamic) return null;
    const raw = a.alloc(u8, @intCast(d.filesz)) catch return null;
    defer a.free(raw);
    if (!readAt(fd, raw, d.offset)) return null;

    var strtab: ?u64 = null;
    var strsz: u64 = 0;
    var soname: ?u64 = null;
    var pos: usize = 0;
    const step = class.word() * 2;
    while (pos + step <= raw.len) : (pos += step) {
        const tag = class.read(raw, pos) orelse return null;
        const val = class.read(raw, pos + class.word()) orelse return null;
        switch (tag) {
            dt_null => break,
            dt_strtab => strtab = val,
            dt_strsz => strsz = val,
            dt_soname => soname = val,
            else => {},
        }
    }
    const vaddr = strtab orelse return null;
    const name_off = soname orelse return null;
    if (strsz == 0 or name_off >= strsz) return null;
    const file_off = for (loads.items) |l| {
        const end = std.math.add(u64, l.vaddr, l.filesz) catch continue;
        if (vaddr >= l.vaddr and vaddr < end) break std.math.add(u64, l.offset, vaddr - l.vaddr) catch return null;
    } else return null;
    const want: usize = @intCast(@min(strsz - name_off, max_name));
    const buf = a.alloc(u8, want) catch return null;
    defer a.free(buf);
    const from = std.math.add(u64, file_off, name_off) catch return null;
    // A short read near the end of the file still holds the name when its
    // terminator is inside what was read.
    var got: usize = want;
    while (got > 0 and !readAt(fd, buf[0..got], from)) got -= 1;
    if (got == 0) return null;
    const name = std.mem.sliceTo(buf[0..got], 0);
    if (name.len == got or name.len == 0) return null;
    return a.dupe(u8, name) catch null;
}

/// The SONAMEs found in `tree`/lib and `tree`/lib64, sorted, each once. A
/// symbolic link is followed; an entry that is not a readable ELF object
/// with a SONAME adds nothing.
pub fn collect(a: Allocator, tree: []const u8) Allocator.Error![]const []const u8 {
    var found: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (library_dirs) |sub| {
        const dir_path = try std.fs.path.join(a, &.{ tree, sub });
        const dir = pathwalk.openDir(dir_path, true) catch continue;
        defer sys.close(dir);
        var it = fsx.DirIter.init(a, dir) catch continue;
        defer it.deinit(a);
        while (it.next() catch null) |e| {
            if (e.name.len == 0) continue;
            const path = try std.fs.path.join(a, &.{ dir_path, e.name });
            const f = pathwalk.openFile(path, true) catch continue;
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
    const hex = std.fmt.bytesToHex(out, .lower);
    return std.heap.page_allocator.dupe(u8, &hex) catch null;
}

/// One shared library of an installation and the SHA-256 of its bytes.
pub const Digest = struct { name: []const u8, sha256: []const u8 };

/// The regular files whose name holds `.so` directly in `tree`/lib and
/// `tree`/lib64, each as `lib/NAME` or `lib64/NAME` with its digest, sorted by
/// name. A link is followed. A file or directory that cannot be read adds
/// nothing.
pub fn digests(a: Allocator, tree: []const u8) Allocator.Error![]const Digest {
    var found: std.ArrayList(Digest) = .empty;
    for (library_dirs) |sub| {
        const dir_path = try std.fs.path.join(a, &.{ tree, sub });
        const dir = pathwalk.openDir(dir_path, true) catch continue;
        defer sys.close(dir);
        var it = fsx.DirIter.init(a, dir) catch continue;
        defer it.deinit(a);
        while (it.next() catch null) |e| {
            if (std.mem.find(u8, e.name, ".so") == null) continue;
            const path = try std.fs.path.join(a, &.{ dir_path, e.name });
            const f = pathwalk.openFile(path, true) catch continue;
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
