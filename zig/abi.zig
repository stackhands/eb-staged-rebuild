//! The exported interface of the shared libraries of an installation, read
//! from ELF64 little-endian files without external tools: the defined
//! dynamic symbols of `.dynsym` with their type and size, and the version
//! definitions of `.gnu.version_d`.
//!
//! `compare` sets the libraries of the tree a link leaves against those of the
//! tree it will lead to, per SONAME. It reports a symbol the new library no
//! longer defines, a data symbol whose size changed, and a version definition
//! the new library lacks. It reads no types and no function signatures: a
//! changed struct layout or an inline function is invisible to it.
//!
//! `readConsumer` reads what an executable or library that uses a tree needs
//! from it: the dynamic symbols it leaves undefined and the symbols its copy
//! relocations fill. `restrict` narrows a report to one set of consumers.
//!
//! A file that is not ELF64 little-endian, or whose section headers, symbol
//! table or version section point outside the file, is skipped with a note.
const std = @import("std");
const common = @import("zig_common");
const pathwalk = @import("pathwalk.zig");
const soname = @import("soname.zig");

const sys = common.sys;
const fsx = common.fsx;
const json = common.json;
const Allocator = std.mem.Allocator;
const Py = json.Py;

const sht_strtab = 3;
const sht_rela = 4;
const sht_dynsym = 11;
const sht_verdef = 0x6ffffffd;

const ehdr_size = 64;
const shdr_min = 64;
const sym_size = 24;
const verdef_size = 20;
const verdaux_size = 8;
const rela_size = 24;

const em_x86_64 = 62;
const em_aarch64 = 183;
const r_x86_64_copy = 5;
const r_aarch64_copy = 1024;

const stb_local = 0;
const stt_object = 1;
const stt_func = 2;
const stt_tls = 6;
const stt_ifunc = 10;
const stv_default = 0;
const stv_protected = 3;
const shn_undef = 0;
const ver_flg_base = 1;

const max_section_table = 8 << 20;
const max_symbol_bytes = 256 << 20;
const max_string_bytes = 256 << 20;
const max_verdef_bytes = 16 << 20;
const max_verdefs = 65536;
const max_reloc_bytes = 256 << 20;

/// How many names a message lists before it counts the rest.
pub const list_limit = 10;

pub const Kind = enum { func, object, tls, ifunc };

/// One defined dynamic symbol: a global or weak one of default or protected
/// visibility.
pub const Symbol = struct { name: []const u8, kind: Kind, size: u64 };

pub const Interface = struct {
    symbols: []const Symbol,
    /// The version definitions other than the base one, which names the file.
    versions: []const []const u8,
};

/// The interface of one file, or why it was skipped.
pub const Read = union(enum) { ok: Interface, skip: []const u8 };

/// The bytes of a file, from a descriptor or from memory.
const Source = struct {
    fd: ?sys.fd_t = null,
    bytes: []const u8 = &.{},
    size: u64,

    fn read(self: Source, buf: []u8, off: u64) bool {
        const end = std.math.add(u64, off, buf.len) catch return false;
        if (end > self.size) return false;
        if (buf.len == 0) return true;
        if (self.fd) |fd| return soname.readAt(fd, buf, off);
        const start: usize = @intCast(off);
        @memcpy(buf, self.bytes[start..][0..buf.len]);
        return true;
    }

    /// `len` bytes at `off`, or null when they lie outside the file or
    /// exceed `cap`.
    fn slice(self: Source, a: Allocator, off: u64, len: u64, cap: u64) Allocator.Error!?[]u8 {
        if (len > cap) return null;
        const end = std.math.add(u64, off, len) catch return null;
        if (end > self.size) return null;
        const buf = try a.alloc(u8, @intCast(len));
        if (!self.read(buf, off)) return null;
        return buf;
    }
};

const Section = struct { kind: u32, offset: u64, size: u64, link: u32, info: u32, entsize: u64 };

fn u16At(buf: []const u8, off: usize) u16 {
    return std.mem.readInt(u16, buf[off..][0..2], .little);
}

fn u32At(buf: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, buf[off..][0..4], .little);
}

fn u64At(buf: []const u8, off: usize) u64 {
    return std.mem.readInt(u64, buf[off..][0..8], .little);
}

fn sectionAt(table: []const u8, shentsize: usize, i: usize) ?Section {
    const base = std.math.mul(usize, i, shentsize) catch return null;
    if (base > table.len or table.len - base < shdr_min) return null;
    const e = table[base..][0..shdr_min];
    return .{
        .kind = u32At(e, 4),
        .offset = u64At(e, 24),
        .size = u64At(e, 32),
        .link = u32At(e, 40),
        .info = u32At(e, 44),
        .entsize = u64At(e, 56),
    };
}

/// The NUL-terminated string at `off` in `strings`, or null when the offset
/// lies outside or the string has no terminator.
fn stringAt(strings: []const u8, off: u64) ?[]const u8 {
    if (off >= strings.len) return null;
    const rest = strings[@intCast(off)..];
    const end = std.mem.findScalar(u8, rest, 0) orelse return null;
    return rest[0..end];
}

fn loadStrings(a: Allocator, src: Source, table: []const u8, shentsize: usize, shnum: usize, which: u32) Allocator.Error!?[]const u8 {
    if (which >= shnum) return null;
    const sec = sectionAt(table, shentsize, which) orelse return null;
    if (sec.kind != sht_strtab) return null;
    return try src.slice(a, sec.offset, sec.size, max_string_bytes);
}

fn skip(why: []const u8) Read {
    return .{ .skip = why };
}

/// The ELF header and section header table of a file.
const Header = struct { machine: u16, table: []const u8, shentsize: usize, shnum: usize };

const Opened = union(enum) { ok: Header, skip: []const u8 };

fn openHeader(a: Allocator, src: Source) Allocator.Error!Opened {
    var magic: [4]u8 = undefined;
    if (!src.read(&magic, 0) or !std.mem.eql(u8, &magic, "\x7fELF")) return .{ .skip = "not an ELF object" };
    var eh: [ehdr_size]u8 = undefined;
    if (!src.read(&eh, 0)) return .{ .skip = "the ELF header is truncated" };
    if (eh[4] != 2 or eh[5] != 1) return .{ .skip = "not ELF64 little-endian" };
    const shoff = u64At(&eh, 40);
    const shentsize: usize = u16At(&eh, 58);
    const shnum: usize = u16At(&eh, 60);
    if (shoff == 0 or shnum == 0) return .{ .skip = "no section headers" };
    if (shentsize < shdr_min) return .{ .skip = "the section header entries are too small" };
    const table = (try src.slice(a, shoff, @as(u64, shnum) * shentsize, max_section_table)) orelse
        return .{ .skip = "the section header table lies outside the file" };
    return .{ .ok = .{ .machine = u16At(&eh, 18), .table = table, .shentsize = shentsize, .shnum = shnum } };
}

/// The raw entries of a .dynsym and the string table it names.
const SymbolTable = union(enum) { ok: struct { raw: []const u8, strings: []const u8 }, skip: []const u8 };

fn loadSymbols(a: Allocator, src: Source, h: Header, ds: Section) Allocator.Error!SymbolTable {
    if (ds.entsize != 0 and ds.entsize != sym_size) return .{ .skip = "the .dynsym entry size is not 24" };
    const strings = (try loadStrings(a, src, h.table, h.shentsize, h.shnum, ds.link)) orelse
        return .{ .skip = ".dynsym names no readable string table" };
    const raw = (try src.slice(a, ds.offset, ds.size, max_symbol_bytes)) orelse
        return .{ .skip = ".dynsym lies outside the file" };
    return .{ .ok = .{ .raw = raw, .strings = strings } };
}

fn parse(a: Allocator, src: Source) Allocator.Error!Read {
    const h = switch (try openHeader(a, src)) {
        .ok => |x| x,
        .skip => |why| return skip(why),
    };
    const table = h.table;
    const shentsize = h.shentsize;
    const shnum = h.shnum;

    var dynsym: ?Section = null;
    var verdef: ?Section = null;
    var i: usize = 0;
    while (i < shnum) : (i += 1) {
        const sec = sectionAt(table, shentsize, i) orelse break;
        if (sec.kind == sht_dynsym and dynsym == null) dynsym = sec;
        if (sec.kind == sht_verdef and verdef == null) verdef = sec;
    }

    var symbols: std.ArrayList(Symbol) = .empty;
    if (dynsym) |ds| {
        const loaded = switch (try loadSymbols(a, src, h, ds)) {
            .ok => |x| x,
            .skip => |why| return skip(why),
        };
        const strings = loaded.strings;
        const raw = loaded.raw;
        const count = raw.len / sym_size;
        var n: usize = 1;
        while (n < count) : (n += 1) {
            const e = raw[n * sym_size ..][0..sym_size];
            const info = e[4];
            const visibility = e[5] & 3;
            if (u16At(e, 6) == shn_undef) continue;
            if ((info >> 4) == stb_local) continue;
            if (visibility != stv_default and visibility != stv_protected) continue;
            const kind: Kind = switch (info & 0xf) {
                stt_object => .object,
                stt_func => .func,
                stt_tls => .tls,
                stt_ifunc => .ifunc,
                else => continue,
            };
            const name = stringAt(strings, u32At(e, 0)) orelse return skip(".dynsym names a string outside .dynstr");
            try symbols.append(a, .{ .name = name, .kind = kind, .size = u64At(e, 16) });
        }
    }

    var versions: std.ArrayList([]const u8) = .empty;
    if (verdef) |vd| {
        const strings = (try loadStrings(a, src, table, shentsize, shnum, vd.link)) orelse
            return skip(".gnu.version_d names no readable string table");
        const raw = (try src.slice(a, vd.offset, vd.size, max_verdef_bytes)) orelse
            return skip(".gnu.version_d lies outside the file");
        const want: usize = @min(vd.info, max_verdefs);
        var pos: usize = 0;
        var seen: usize = 0;
        while (seen < want) : (seen += 1) {
            if (pos > raw.len or raw.len - pos < verdef_size) return skip(".gnu.version_d is truncated");
            const flags = u16At(raw, pos + 2);
            const cnt = u16At(raw, pos + 6);
            const aux = u32At(raw, pos + 12);
            const next = u32At(raw, pos + 16);
            if ((flags & ver_flg_base) == 0 and cnt >= 1) {
                const at = std.math.add(usize, pos, aux) catch return skip(".gnu.version_d is truncated");
                if (at > raw.len or raw.len - at < verdaux_size) return skip(".gnu.version_d is truncated");
                const name = stringAt(strings, u32At(raw, at)) orelse return skip(".gnu.version_d names a string outside .dynstr");
                try versions.append(a, name);
            }
            if (next == 0) break;
            pos = std.math.add(usize, pos, next) catch return skip(".gnu.version_d is truncated");
        }
    }
    return .{ .ok = .{ .symbols = symbols.items, .versions = versions.items } };
}

/// The interface of the file at `path`, or why it was skipped.
pub fn readInterface(a: Allocator, path: []const u8) Allocator.Error!Read {
    const f = pathwalk.openFile(path, true) catch return skip("cannot be opened");
    defer sys.close(f.fd);
    if (!f.stat.isReg()) return skip("not a regular file");
    return parse(a, .{ .fd = f.fd, .size = @intCast(f.stat.size) });
}

// ---- consumers ------------------------------------------------------------

/// What an executable or library asks of the libraries it uses.
pub const Consumer = struct {
    /// The names of the dynamic symbols it leaves undefined, and of the
    /// symbols a copy relocation fills: a copy relocation names a symbol that
    /// the file defines in its own data, yet it takes the value from a
    /// library.
    imports: []const []const u8,
    /// The names of the symbols a copy relocation fills.
    copied: []const []const u8,
};

pub const ReadConsumer = union(enum) { ok: Consumer, skip: []const u8 };

fn copyRelocation(machine: u16) ?u32 {
    return switch (machine) {
        em_x86_64 => r_x86_64_copy,
        em_aarch64 => r_aarch64_copy,
        else => null,
    };
}

fn sortedKeys(a: Allocator, set: std.StringHashMapUnmanaged(void)) Allocator.Error![]const []const u8 {
    const out = try a.alloc([]const u8, set.count());
    var it = set.keyIterator();
    var n: usize = 0;
    while (it.next()) |k| : (n += 1) out[n] = k.*;
    std.mem.sort([]const u8, out, {}, lessText);
    return out;
}

fn parseConsumer(a: Allocator, src: Source) Allocator.Error!ReadConsumer {
    const h = switch (try openHeader(a, src)) {
        .ok => |x| x,
        .skip => |why| return .{ .skip = why },
    };
    var dynsym: ?Section = null;
    var dynsym_index: u32 = 0;
    var i: usize = 0;
    while (i < h.shnum) : (i += 1) {
        const sec = sectionAt(h.table, h.shentsize, i) orelse break;
        if (sec.kind == sht_dynsym and dynsym == null) {
            dynsym = sec;
            dynsym_index = @intCast(i);
        }
    }
    // A file with no dynamic symbol table asks nothing of any library.
    const ds = dynsym orelse return .{ .ok = .{ .imports = &.{}, .copied = &.{} } };
    const loaded = switch (try loadSymbols(a, src, h, ds)) {
        .ok => |x| x,
        .skip => |why| return .{ .skip = why },
    };
    const raw = loaded.raw;
    const count = raw.len / sym_size;
    var imports: std.StringHashMapUnmanaged(void) = .empty;
    var copied: std.StringHashMapUnmanaged(void) = .empty;
    var n: usize = 1;
    while (n < count) : (n += 1) {
        const e = raw[n * sym_size ..][0..sym_size];
        if (u16At(e, 6) != shn_undef or (e[4] >> 4) == stb_local) continue;
        const name = stringAt(loaded.strings, u32At(e, 0)) orelse return .{ .skip = ".dynsym names a string outside .dynstr" };
        if (name.len == 0) continue;
        try imports.put(a, name, {});
    }
    const copy_type = copyRelocation(h.machine) orelse return .{ .skip = "the copy relocation type of this machine is not known" };
    i = 0;
    while (i < h.shnum) : (i += 1) {
        const sec = sectionAt(h.table, h.shentsize, i) orelse break;
        if (sec.kind != sht_rela or sec.link != dynsym_index) continue;
        if (sec.entsize != 0 and sec.entsize != rela_size) return .{ .skip = "a relocation section has an entry size other than 24" };
        const rel = (try src.slice(a, sec.offset, sec.size, max_reloc_bytes)) orelse
            return .{ .skip = "a relocation section lies outside the file" };
        var at: usize = 0;
        while (rel.len - at >= rela_size) : (at += rela_size) {
            const info = u64At(rel, at + 8);
            if (@as(u32, @truncate(info)) != copy_type) continue;
            const sym_at: u64 = info >> 32;
            if (sym_at == 0 or sym_at >= count) return .{ .skip = "a copy relocation names a symbol outside .dynsym" };
            const e = raw[@as(usize, @intCast(sym_at)) * sym_size ..][0..sym_size];
            const name = stringAt(loaded.strings, u32At(e, 0)) orelse return .{ .skip = ".dynsym names a string outside .dynstr" };
            try copied.put(a, name, {});
            try imports.put(a, name, {});
        }
    }
    return .{ .ok = .{ .imports = try sortedKeys(a, imports), .copied = try sortedKeys(a, copied) } };
}

/// The symbols the file at `path` imports and copies, or why it was skipped.
pub fn readConsumer(a: Allocator, path: []const u8) Allocator.Error!ReadConsumer {
    const f = pathwalk.openFile(path, true) catch return .{ .skip = "cannot be opened" };
    defer sys.close(f.fd);
    if (!f.stat.isReg()) return .{ .skip = "not a regular file" };
    return parseConsumer(a, .{ .fd = f.fd, .size = @intCast(f.stat.size) });
}

/// `report` as it concerns `consumers`: a missing symbol counts only when
/// one of them imports it, and a resized data symbol counts only when one of
/// them has a copy relocation for it. A symbol of the second kind that no
/// consumer copies moves to `resized_unreferenced`. Names are matched
/// without the SONAME or the symbol version.
pub fn restrict(a: Allocator, report: Report, consumers: []const Consumer) Allocator.Error!Report {
    var imported: std.StringHashMapUnmanaged(void) = .empty;
    var copied: std.StringHashMapUnmanaged(void) = .empty;
    for (consumers) |c| {
        for (c.imports) |name| try imported.put(a, name, {});
        for (c.copied) |name| try copied.put(a, name, {});
    }
    const out = try a.alloc(Finding, report.findings.len);
    for (report.findings, out) |f, *slot| {
        var missing: std.ArrayList([]const u8) = .empty;
        for (f.missing_symbols) |name| if (imported.contains(name)) try missing.append(a, name);
        var broken: std.ArrayList(Resized) = .empty;
        var loose: std.ArrayList(Resized) = .empty;
        for (f.resized_objects) |r| {
            if (copied.contains(r.name)) try broken.append(a, r) else try loose.append(a, r);
        }
        slot.* = .{
            .soname = f.soname,
            .missing_symbols = missing.items,
            .resized_objects = broken.items,
            .resized_unreferenced = loose.items,
            .missing_versions = f.missing_versions,
        };
    }
    return .{ .findings = out, .notes = report.notes, .scoped = true };
}

// ---- comparison -----------------------------------------------------------

pub const Resized = struct { name: []const u8, old: u64, new: u64 };

/// What one library of the current provider has that the library of the same
/// SONAME in the new tree does not.
pub const Finding = struct {
    soname: []const u8,
    missing_symbols: []const []const u8,
    resized_objects: []const Resized,
    missing_versions: []const []const u8,
    /// With consumers: the resized data symbols that none of them copies.
    /// They do not make a finding.
    resized_unreferenced: []const Resized = &.{},

    pub fn clean(self: Finding) bool {
        return self.missing_symbols.len == 0 and self.resized_objects.len == 0 and self.missing_versions.len == 0;
    }
};

pub const Report = struct {
    /// One entry for each SONAME present in both trees and readable in both.
    findings: []const Finding = &.{},
    /// One line for each library that was not compared, and why.
    notes: []const []const u8 = &.{},
    /// Whether `restrict` narrowed the findings to a set of consumers.
    scoped: bool = false,

    pub fn clean(self: Report) bool {
        for (self.findings) |f| if (!f.clean()) return false;
        return true;
    }
};

fn lessText(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

fn lessResized(_: void, x: Resized, y: Resized) bool {
    return std.mem.lessThan(u8, x.name, y.name);
}

fn hasName(list: []const []const u8, name: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, name)) return true;
    return false;
}

/// The differences between two interfaces of one SONAME.
pub fn diff(a: Allocator, name: []const u8, old: Interface, new: Interface) Allocator.Error!Finding {
    var defined: std.StringHashMapUnmanaged(Symbol) = .empty;
    for (new.symbols) |s| try defined.put(a, s.name, s);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var missing: std.ArrayList([]const u8) = .empty;
    var resized: std.ArrayList(Resized) = .empty;
    for (old.symbols) |s| {
        if ((try seen.fetchPut(a, s.name, {})) != null) continue;
        const now = defined.get(s.name) orelse {
            try missing.append(a, s.name);
            continue;
        };
        if ((s.kind == .object or s.kind == .tls) and now.size != s.size)
            try resized.append(a, .{ .name = s.name, .old = s.size, .new = now.size });
    }
    var lost: std.ArrayList([]const u8) = .empty;
    for (old.versions) |v| if (!hasName(new.versions, v) and !hasName(lost.items, v)) try lost.append(a, v);
    std.mem.sort([]const u8, missing.items, {}, lessText);
    std.mem.sort(Resized, resized.items, {}, lessResized);
    std.mem.sort([]const u8, lost.items, {}, lessText);
    return .{
        .soname = name,
        .missing_symbols = missing.items,
        .resized_objects = resized.items,
        .missing_versions = lost.items,
    };
}

/// One shared library of a tree, by SONAME.
pub const Lib = struct { soname: []const u8, path: []const u8 };

fn lessLib(_: void, x: Lib, y: Lib) bool {
    const order = std.mem.order(u8, x.soname, y.soname);
    if (order != .eq) return order == .lt;
    return std.mem.lessThan(u8, x.path, y.path);
}

/// The libraries with a SONAME in `tree`/lib and `tree`/lib64, one file for
/// each SONAME, sorted. Of several files with one SONAME the first path in
/// sorted order stands for it.
pub fn index(a: Allocator, tree: []const u8) Allocator.Error![]const Lib {
    var found: std.ArrayList(Lib) = .empty;
    for (soname.library_dirs) |sub| {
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
            const name = soname.sonameOf(a, f.fd) orelse continue;
            try found.append(a, .{ .soname = name, .path = path });
        }
    }
    std.mem.sort(Lib, found.items, {}, lessLib);
    var out: std.ArrayList(Lib) = .empty;
    for (found.items) |l| {
        if (out.items.len > 0 and std.mem.eql(u8, out.items[out.items.len - 1].soname, l.soname)) continue;
        try out.append(a, l);
    }
    return out.items;
}

/// Set each library of `old_tree` against the library of the same SONAME in
/// `new_tree`. A SONAME that only one tree has is the business of the SONAME
/// check and is not compared here.
pub fn compare(a: Allocator, old_tree: []const u8, new_tree: []const u8) Allocator.Error!Report {
    const old = try index(a, old_tree);
    const new = try index(a, new_tree);
    var findings: std.ArrayList(Finding) = .empty;
    var notes: std.ArrayList([]const u8) = .empty;
    for (old) |o| {
        var other: ?Lib = null;
        for (new) |cand| {
            if (std.mem.eql(u8, cand.soname, o.soname)) {
                other = cand;
                break;
            }
        }
        const n = other orelse continue;
        const before = switch (try readInterface(a, o.path)) {
            .ok => |x| x,
            .skip => |why| {
                try notes.append(a, try a.print("{s}: not compared, {s}: {s}", .{ o.soname, o.path, why }));
                continue;
            },
        };
        const after = switch (try readInterface(a, n.path)) {
            .ok => |x| x,
            .skip => |why| {
                try notes.append(a, try a.print("{s}: not compared, {s}: {s}", .{ n.soname, n.path, why }));
                continue;
            },
        };
        try findings.append(a, try diff(a, o.soname, before, after));
    }
    return .{ .findings = findings.items, .notes = notes.items };
}

/// The SONAMEs `old_tree` provides that `new_tree` does not, as the switch
/// of a forwarder counts them.
pub fn missingSonames(a: Allocator, old_tree: []const u8, new_tree: []const u8) Allocator.Error![]const []const u8 {
    const want = try soname.collect(a, old_tree);
    const have = try soname.collect(a, new_tree);
    return soname.missing(a, want, have);
}

/// `names` as one text: the first `list_limit` joined by commas, then how many
/// more there are.
pub fn joined(a: Allocator, names: []const []const u8) Allocator.Error![]const u8 {
    const shown = names[0..@min(names.len, list_limit)];
    const head = try std.mem.join(a, ", ", shown);
    if (names.len <= list_limit) return head;
    return a.print("{s}, and {d} more", .{ head, names.len - list_limit });
}

/// One line for each kind of difference of each library: the refusal or the
/// warning text.
pub fn lines(a: Allocator, report: Report, old_tree: []const u8, new_tree: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (report.findings) |f| {
        if (f.missing_symbols.len > 0)
            try out.append(a, try a.print("{s} in {s} lacks {d} exported symbol(s) that {s} defines: {s}", .{
                f.soname, new_tree, f.missing_symbols.len, old_tree, try joined(a, f.missing_symbols),
            }));
        if (f.resized_objects.len > 0) {
            var shown: std.ArrayList([]const u8) = .empty;
            for (f.resized_objects) |r| try shown.append(a, try a.print("{s} ({d} to {d} bytes)", .{ r.name, r.old, r.new }));
            try out.append(a, try a.print(
                "{s} in {s} changes the size of {d} data symbol(s) of {s}: {s}; a consumer's copy relocation fixes the size of a data symbol when it is linked, so a consumer built against the old size breaks",
                .{ f.soname, new_tree, f.resized_objects.len, old_tree, try joined(a, shown.items) },
            ));
        }
        if (f.missing_versions.len > 0)
            try out.append(a, try a.print("{s} in {s} lacks {d} symbol version definition(s) that {s} has: {s}", .{
                f.soname, new_tree, f.missing_versions.len, old_tree, try joined(a, f.missing_versions),
            }));
    }
    return out.items;
}

/// One line for each library with resized data symbols that no consumer
/// copies; the size change does not affect those consumers.
pub fn unreferencedLines(a: Allocator, report: Report, old_tree: []const u8, new_tree: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (report.findings) |f| {
        if (f.resized_unreferenced.len == 0) continue;
        var shown: std.ArrayList([]const u8) = .empty;
        for (f.resized_unreferenced) |r| try shown.append(a, try a.print("{s} ({d} to {d} bytes)", .{ r.name, r.old, r.new }));
        try out.append(a, try a.print(
            "{s} in {s} changes the size of {d} data symbol(s) of {s} that no consumer copies: {s}; not counted",
            .{ f.soname, new_tree, f.resized_unreferenced.len, old_tree, try joined(a, shown.items) },
        ));
    }
    return out.items;
}

fn stringList(a: Allocator, items: []const []const u8) Allocator.Error!Py {
    const out = try a.alloc(Py, items.len);
    for (items, out) |x, *slot| slot.* = Py.s(x);
    return .{ .list = out };
}

fn sizeValue(v: u64) Py {
    return .{ .int = @intCast(@min(v, std.math.maxInt(i64))) };
}

/// The `abi` object of the JSON output and of the journal: for each compared
/// SONAME, `missing_symbols`, `resized_objects` and `missing_versions`, and
/// with a scoped report `resized_unreferenced` too.
pub fn toPy(a: Allocator, report: Report) Allocator.Error!Py {
    const out = try a.alloc(Py.Entry, report.findings.len);
    for (report.findings, out) |f, *slot| {
        var entries: std.ArrayList(Py.Entry) = .empty;
        try entries.append(a, .{ .key = "missing_symbols", .value = try stringList(a, f.missing_symbols) });
        try entries.append(a, .{ .key = "resized_objects", .value = try resizedList(a, f.resized_objects) });
        if (report.scoped) try entries.append(a, .{ .key = "resized_unreferenced", .value = try resizedList(a, f.resized_unreferenced) });
        try entries.append(a, .{ .key = "missing_versions", .value = try stringList(a, f.missing_versions) });
        slot.* = .{ .key = f.soname, .value = .{ .dict = entries.items } };
    }
    return .{ .dict = out };
}

fn resizedList(a: Allocator, items: []const Resized) Allocator.Error!Py {
    const resized = try a.alloc(Py, items.len);
    for (items, resized) |r, *cell| {
        cell.* = .{ .dict = try a.dupe(Py.Entry, &.{
            .{ .key = "name", .value = Py.s(r.name) },
            .{ .key = "old", .value = sizeValue(r.old) },
            .{ .key = "new", .value = sizeValue(r.new) },
        }) };
    }
    return .{ .list = resized };
}

/// The notes of a report as a JSON list.
pub fn notesPy(a: Allocator, report: Report) Allocator.Error!Py {
    return stringList(a, report.notes);
}

// ---- tests ----------------------------------------------------------------

const Spec = struct { name: []const u8, info: u8, other: u8 = 0, shndx: u16 = 1, size: u64 = 0 };

const global_func: u8 = 0x12;
const global_object: u8 = 0x11;
const global_tls: u8 = 0x16;
const global_ifunc: u8 = 0x1a;
const weak_func: u8 = 0x22;
const local_func: u8 = 0x02;

fn put(a: Allocator, out: *std.ArrayList(u8), comptime T: type, v: T) !void {
    var b: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &b, v, .little);
    try out.appendSlice(a, &b);
}

fn putSection(a: Allocator, out: *std.ArrayList(u8), kind: u32, offset: u64, size: u64, link: u32, info: u32, entsize: u64) !void {
    try put(a, out, u32, 0);
    try put(a, out, u32, kind);
    try put(a, out, u64, 0);
    try put(a, out, u64, 0);
    try put(a, out, u64, offset);
    try put(a, out, u64, size);
    try put(a, out, u32, link);
    try put(a, out, u32, info);
    try put(a, out, u64, 8);
    try put(a, out, u64, entsize);
}

// A shared object with a header, .dynstr, .dynsym, .gnu.version_d and a
// section header table, and no program headers.
fn fixture(a: Allocator, syms: []const Spec, versions: []const []const u8) ![]u8 {
    return fixtureFull(a, syms, versions, em_x86_64, &.{});
}

/// One relocation of a fixture: the .dynsym index of its symbol and its type.
const Reloc = struct { sym: u32, kind: u32 };

// The same, for `machine`, with a .rela.dyn that holds `relocs` when there
// are any.
fn fixtureFull(a: Allocator, syms: []const Spec, versions: []const []const u8, machine: u16, relocs: []const Reloc) ![]u8 {
    var strs: std.ArrayList(u8) = .empty;
    try strs.append(a, 0);
    const base_name = strs.items.len;
    try strs.appendSlice(a, "libfix.so.1\x00");
    var name_offs: std.ArrayList(u32) = .empty;
    for (syms) |s| {
        try name_offs.append(a, @intCast(strs.items.len));
        try strs.appendSlice(a, s.name);
        try strs.append(a, 0);
    }
    var ver_offs: std.ArrayList(u32) = .empty;
    for (versions) |v| {
        try ver_offs.append(a, @intCast(strs.items.len));
        try strs.appendSlice(a, v);
        try strs.append(a, 0);
    }
    var sym_bytes: std.ArrayList(u8) = .empty;
    try sym_bytes.appendNTimes(a, 0, sym_size);
    for (syms, name_offs.items) |s, off| {
        try put(a, &sym_bytes, u32, off);
        try put(a, &sym_bytes, u8, s.info);
        try put(a, &sym_bytes, u8, s.other);
        try put(a, &sym_bytes, u16, s.shndx);
        try put(a, &sym_bytes, u64, 0);
        try put(a, &sym_bytes, u64, s.size);
    }
    var ver_bytes: std.ArrayList(u8) = .empty;
    const total = versions.len + 1;
    for (0..total) |k| {
        const name_off: u32 = if (k == 0) @intCast(base_name) else ver_offs.items[k - 1];
        try put(a, &ver_bytes, u16, 1);
        try put(a, &ver_bytes, u16, if (k == 0) ver_flg_base else 0);
        try put(a, &ver_bytes, u16, @intCast(k + 1));
        try put(a, &ver_bytes, u16, 1);
        try put(a, &ver_bytes, u32, 0);
        try put(a, &ver_bytes, u32, verdef_size);
        try put(a, &ver_bytes, u32, if (k + 1 == total) 0 else verdef_size + verdaux_size);
        try put(a, &ver_bytes, u32, name_off);
        try put(a, &ver_bytes, u32, 0);
    }
    const str_off: u64 = ehdr_size;
    const sym_off = str_off + strs.items.len;
    const ver_off = sym_off + sym_bytes.items.len;
    const rela_off = ver_off + ver_bytes.items.len;
    const rela_len = relocs.len * rela_size;
    const sh_off = rela_off + rela_len;
    const shnum: u16 = if (relocs.len > 0) 5 else 4;

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "\x7fELF\x02\x01\x01");
    try out.appendNTimes(a, 0, 9);
    try put(a, &out, u16, 3);
    try put(a, &out, u16, machine);
    try put(a, &out, u32, 1);
    try put(a, &out, u64, 0);
    try put(a, &out, u64, 0);
    try put(a, &out, u64, sh_off);
    try put(a, &out, u32, 0);
    try put(a, &out, u16, ehdr_size);
    try put(a, &out, u16, 0);
    try put(a, &out, u16, 0);
    try put(a, &out, u16, shdr_min);
    try put(a, &out, u16, shnum);
    try put(a, &out, u16, 0);
    try out.appendSlice(a, strs.items);
    try out.appendSlice(a, sym_bytes.items);
    try out.appendSlice(a, ver_bytes.items);
    for (relocs) |r| {
        try put(a, &out, u64, 0x1000);
        try put(a, &out, u64, (@as(u64, r.sym) << 32) | r.kind);
        try put(a, &out, u64, 0);
    }
    try out.appendNTimes(a, 0, shdr_min);
    try putSection(a, &out, sht_strtab, str_off, strs.items.len, 0, 0, 0);
    try putSection(a, &out, sht_dynsym, sym_off, sym_bytes.items.len, 1, 1, sym_size);
    try putSection(a, &out, sht_verdef, ver_off, ver_bytes.items.len, 1, @intCast(total), 0);
    if (relocs.len > 0) try putSection(a, &out, sht_rela, rela_off, rela_len, 2, 0, rela_size);
    return out.items;
}

fn parseBytes(a: Allocator, bytes: []const u8) !Read {
    return parse(a, .{ .bytes = bytes, .size = bytes.len });
}

fn isSkip(r: Read) bool {
    return switch (r) {
        .skip => true,
        .ok => false,
    };
}

fn hasSymbol(i: Interface, name: []const u8, kind: Kind, size: u64) bool {
    for (i.symbols) |s| if (std.mem.eql(u8, s.name, name) and s.kind == kind and s.size == size) return true;
    return false;
}

test "parse reads the defined non-local symbols and the version definitions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try fixture(a, &.{
        .{ .name = "fn_a", .info = global_func },
        .{ .name = "data_b", .info = global_object, .size = 16 },
        .{ .name = "tls_c", .info = global_tls, .size = 8 },
        .{ .name = "ifunc_d", .info = global_ifunc },
        .{ .name = "weak_e", .info = weak_func },
        .{ .name = "protected_f", .info = global_func, .other = 3 },
        .{ .name = "local_g", .info = local_func },
        .{ .name = "undefined_h", .info = global_func, .shndx = 0 },
        .{ .name = "hidden_i", .info = global_func, .other = 2 },
        .{ .name = "notype_j", .info = 0x10 },
    }, &.{ "V_1", "V_2" });
    const got = switch (try parseBytes(a, bytes)) {
        .ok => |i| i,
        .skip => |why| {
            std.debug.print("skipped: {s}\n", .{why});
            return error.TestUnexpectedResult;
        },
    };
    try std.testing.expectEqual(@as(usize, 6), got.symbols.len);
    try std.testing.expect(hasSymbol(got, "fn_a", .func, 0));
    try std.testing.expect(hasSymbol(got, "data_b", .object, 16));
    try std.testing.expect(hasSymbol(got, "tls_c", .tls, 8));
    try std.testing.expect(hasSymbol(got, "ifunc_d", .ifunc, 0));
    try std.testing.expect(hasSymbol(got, "weak_e", .func, 0));
    try std.testing.expect(hasSymbol(got, "protected_f", .func, 0));
    try std.testing.expectEqual(@as(usize, 2), got.versions.len);
    try std.testing.expectEqualStrings("V_1", got.versions[0]);
    try std.testing.expectEqualStrings("V_2", got.versions[1]);
}

test "diff names missing symbols, resized objects and missing versions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old: Interface = .{
        .symbols = &.{
            .{ .name = "keep", .kind = .func, .size = 0 },
            .{ .name = "gone", .kind = .func, .size = 0 },
            .{ .name = "table", .kind = .object, .size = 8 },
            .{ .name = "same", .kind = .object, .size = 4 },
            .{ .name = "slot", .kind = .tls, .size = 4 },
            .{ .name = "fn_size", .kind = .func, .size = 10 },
        },
        .versions = &.{ "V_1", "V_2" },
    };
    const new: Interface = .{
        .symbols = &.{
            .{ .name = "keep", .kind = .func, .size = 0 },
            .{ .name = "table", .kind = .object, .size = 16 },
            .{ .name = "same", .kind = .object, .size = 4 },
            .{ .name = "slot", .kind = .tls, .size = 8 },
            .{ .name = "fn_size", .kind = .func, .size = 99 },
            .{ .name = "added", .kind = .func, .size = 0 },
        },
        .versions = &.{ "V_1", "V_3" },
    };
    const f = try diff(a, "libx.so.1", old, new);
    try std.testing.expectEqual(@as(usize, 1), f.missing_symbols.len);
    try std.testing.expectEqualStrings("gone", f.missing_symbols[0]);
    try std.testing.expectEqual(@as(usize, 2), f.resized_objects.len);
    try std.testing.expectEqualStrings("slot", f.resized_objects[0].name);
    try std.testing.expectEqualStrings("table", f.resized_objects[1].name);
    try std.testing.expectEqual(@as(u64, 8), f.resized_objects[1].old);
    try std.testing.expectEqual(@as(u64, 16), f.resized_objects[1].new);
    try std.testing.expectEqual(@as(usize, 1), f.missing_versions.len);
    try std.testing.expectEqualStrings("V_2", f.missing_versions[0]);
    try std.testing.expect(!f.clean());
    const clean = try diff(a, "libx.so.1", new, new);
    try std.testing.expect(clean.clean());
}

test "joined lists ten names and counts the rest" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = [_][]const u8{ "a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l" };
    try std.testing.expectEqualStrings("a, b, c, d, e, f, g, h, i, j, and 2 more", try joined(a, &names));
    try std.testing.expectEqualStrings("a, b", try joined(a, names[0..2]));
}

test "a file that is not ELF64 little-endian is skipped with a note" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(isSkip(try parseBytes(a, "")));
    try std.testing.expect(isSkip(try parseBytes(a, "text\n")));
    const good = try fixture(a, &.{.{ .name = "f", .info = global_func }}, &.{});
    const wide_big = try a.dupe(u8, good);
    wide_big[5] = 2;
    try std.testing.expect(isSkip(try parseBytes(a, wide_big)));
    const narrow = try a.dupe(u8, good);
    narrow[4] = 1;
    try std.testing.expect(isSkip(try parseBytes(a, narrow)));
}

test "every prefix of a library parses or is skipped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try fixture(a, &.{
        .{ .name = "fn_a", .info = global_func },
        .{ .name = "data_b", .info = global_object, .size = 16 },
    }, &.{"V_1"});
    var n: usize = 0;
    while (n < bytes.len) : (n += 1) {
        const got = try parseBytes(a, bytes[0..n]);
        try std.testing.expect(isSkip(got));
    }
    try std.testing.expect(!isSkip(try parseBytes(a, bytes)));
}

test "a damaged field is skipped and never read out of range" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try fixture(a, &.{
        .{ .name = "fn_a", .info = global_func },
        .{ .name = "data_b", .info = global_object, .size = 16 },
    }, &.{ "V_1", "V_2" });
    const sh_off: usize = @intCast(u64At(bytes, 40));
    const dynsym_at = sh_off + 2 * shdr_min;
    const verdef_at = sh_off + 3 * shdr_min;
    const Case = struct { at: usize, value: u64, width: u8 };
    const cases = [_]Case{
        .{ .at = 40, .value = 0xffff_ffff_ffff_fff0, .width = 8 },
        .{ .at = 40, .value = bytes.len - 10, .width = 8 },
        .{ .at = 60, .value = 0xffff, .width = 2 },
        .{ .at = 58, .value = 10, .width = 2 },
        .{ .at = 58, .value = 0xffff, .width = 2 },
        .{ .at = dynsym_at + 24, .value = 0xffff_ffff_ffff_0000, .width = 8 },
        .{ .at = dynsym_at + 32, .value = 0xffff_ffff_ffff_0000, .width = 8 },
        .{ .at = dynsym_at + 32, .value = 0xffff_ffff, .width = 8 },
        .{ .at = dynsym_at + 40, .value = 99, .width = 4 },
        .{ .at = dynsym_at + 40, .value = 0, .width = 4 },
        .{ .at = dynsym_at + 56, .value = 7, .width = 8 },
        .{ .at = verdef_at + 24, .value = 0xffff_ffff_ffff_0000, .width = 8 },
        .{ .at = verdef_at + 32, .value = 3, .width = 8 },
        .{ .at = verdef_at + 40, .value = 99, .width = 4 },
    };
    for (cases) |c| {
        const copy = try a.dupe(u8, bytes);
        switch (c.width) {
            2 => std.mem.writeInt(u16, copy[c.at..][0..2], @intCast(c.value), .little),
            4 => std.mem.writeInt(u32, copy[c.at..][0..4], @intCast(c.value), .little),
            else => std.mem.writeInt(u64, copy[c.at..][0..8], c.value, .little),
        }
        const got = try parseBytes(a, copy);
        try std.testing.expect(isSkip(got));
    }
}

test "a symbol name outside .dynstr and a version chain that runs off the end are skipped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try fixture(a, &.{.{ .name = "fn_a", .info = global_func }}, &.{ "V_1", "V_2" });
    const sh_off: usize = @intCast(u64At(bytes, 40));
    const sym_off: usize = @intCast(u64At(bytes[sh_off + 2 * shdr_min ..], 24));
    const name_out = try a.dupe(u8, bytes);
    std.mem.writeInt(u32, name_out[sym_off + sym_size ..][0..4], 0x7fff_ffff, .little);
    try std.testing.expect(isSkip(try parseBytes(a, name_out)));
    const ver_off: usize = @intCast(u64At(bytes[sh_off + 3 * shdr_min ..], 24));
    const far = try a.dupe(u8, bytes);
    std.mem.writeInt(u32, far[ver_off + 16 ..][0..4], 0x7fff_ffff, .little);
    try std.testing.expect(isSkip(try parseBytes(a, far)));
    const aux_far = try a.dupe(u8, bytes);
    std.mem.writeInt(u32, aux_far[ver_off + verdef_size + verdaux_size + 12 ..][0..4], 0x7fff_ffff, .little);
    try std.testing.expect(isSkip(try parseBytes(a, aux_far)));
}

test "no byte of a library, set to 0x00 or 0xff, makes the parser read out of range" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try fixture(a, &.{
        .{ .name = "fn_a", .info = global_func },
        .{ .name = "data_b", .info = global_object, .size = 16 },
    }, &.{ "V_1", "V_2" });
    const copy = try a.dupe(u8, bytes);
    for (0..bytes.len) |at| {
        for ([_]u8{ 0x00, 0xff, 0x80 }) |value| {
            copy[at] = value;
            _ = try parseBytes(a, copy);
        }
        copy[at] = bytes[at];
    }
}

fn consumerFrom(a: Allocator, bytes: []const u8) !Consumer {
    return switch (try parseConsumerBytes(a, bytes)) {
        .ok => |c| c,
        .skip => |why| {
            std.debug.print("skipped: {s}\n", .{why});
            return error.TestUnexpectedResult;
        },
    };
}

fn parseConsumerBytes(a: Allocator, bytes: []const u8) !ReadConsumer {
    return parseConsumer(a, .{ .bytes = bytes, .size = bytes.len });
}

fn isConsumerSkip(r: ReadConsumer) bool {
    return switch (r) {
        .skip => true,
        .ok => false,
    };
}

const consumer_syms = [_]Spec{
    .{ .name = "func_in", .info = global_func, .shndx = 0 },
    .{ .name = "weak_in", .info = weak_func, .shndx = 0 },
    .{ .name = "table", .info = global_object, .shndx = 1, .size = 8 },
    .{ .name = "local_in", .info = local_func, .shndx = 0 },
    .{ .name = "defined_out", .info = global_func, .shndx = 1 },
};

test "readConsumer lists the undefined symbols and the symbols a copy relocation fills" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try fixtureFull(a, &consumer_syms, &.{}, em_x86_64, &.{
        .{ .sym = 3, .kind = r_x86_64_copy },
        .{ .sym = 1, .kind = 7 },
    });
    const c = try consumerFrom(a, bytes);
    try std.testing.expectEqual(@as(usize, 3), c.imports.len);
    try std.testing.expect(hasName(c.imports, "func_in"));
    try std.testing.expect(hasName(c.imports, "weak_in"));
    try std.testing.expect(hasName(c.imports, "table"));
    try std.testing.expect(!hasName(c.imports, "local_in"));
    try std.testing.expect(!hasName(c.imports, "defined_out"));
    try std.testing.expectEqual(@as(usize, 1), c.copied.len);
    try std.testing.expectEqualStrings("table", c.copied[0]);
}

test "the copy relocation type depends on the machine" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const arm = try fixtureFull(a, &consumer_syms, &.{}, em_aarch64, &.{
        .{ .sym = 3, .kind = r_aarch64_copy },
        .{ .sym = 1, .kind = r_x86_64_copy },
    });
    const c = try consumerFrom(a, arm);
    try std.testing.expectEqual(@as(usize, 1), c.copied.len);
    try std.testing.expectEqualStrings("table", c.copied[0]);
    const other = try fixtureFull(a, &consumer_syms, &.{}, 40, &.{});
    try std.testing.expect(isConsumerSkip(try parseConsumerBytes(a, other)));
}

test "a file with no dynamic symbol table asks nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try a.dupe(u8, try fixture(a, &.{}, &.{}));
    const sh_off: usize = @intCast(u64At(bytes, 40));
    std.mem.writeInt(u32, bytes[sh_off + 2 * shdr_min + 4 ..][0..4], 0, .little);
    const c = try consumerFrom(a, bytes);
    try std.testing.expectEqual(@as(usize, 0), c.imports.len);
    try std.testing.expectEqual(@as(usize, 0), c.copied.len);
}

test "every prefix of a consumer is read or skipped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try fixtureFull(a, &consumer_syms, &.{}, em_x86_64, &.{.{ .sym = 3, .kind = r_x86_64_copy }});
    var n: usize = 0;
    while (n < bytes.len) : (n += 1) try std.testing.expect(isConsumerSkip(try parseConsumerBytes(a, bytes[0..n])));
    _ = try consumerFrom(a, bytes);
}

test "a damaged relocation section is skipped and never read out of range" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try fixtureFull(a, &consumer_syms, &.{}, em_x86_64, &.{.{ .sym = 3, .kind = r_x86_64_copy }});
    const sh_off: usize = @intCast(u64At(bytes, 40));
    const rela_at = sh_off + 4 * shdr_min;
    const rela_off: usize = @intCast(u64At(bytes[rela_at..], 24));
    const Case = struct { at: usize, value: u64, width: u8 };
    const cases = [_]Case{
        .{ .at = rela_at + 24, .value = 0xffff_ffff_ffff_0000, .width = 8 },
        .{ .at = rela_at + 32, .value = 0xffff_ffff, .width = 8 },
        .{ .at = rela_at + 32, .value = bytes.len, .width = 8 },
        .{ .at = rela_at + 56, .value = 7, .width = 8 },
        .{ .at = rela_off + 8, .value = (@as(u64, 99) << 32) | r_x86_64_copy, .width = 8 },
        .{ .at = rela_off + 8, .value = @as(u64, r_x86_64_copy), .width = 8 },
    };
    for (cases) |c| {
        const copy = try a.dupe(u8, bytes);
        std.mem.writeInt(u64, copy[c.at..][0..8], c.value, .little);
        try std.testing.expect(isConsumerSkip(try parseConsumerBytes(a, copy)));
    }
    const copy = try a.dupe(u8, bytes);
    for (0..bytes.len) |at| {
        for ([_]u8{ 0x00, 0xff, 0x80 }) |value| {
            copy[at] = value;
            _ = try parseConsumerBytes(a, copy);
        }
        copy[at] = bytes[at];
    }
}

test "restrict keeps the symbols a consumer imports and the sizes it copies" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const finding: Finding = .{
        .soname = "libx.so.1",
        .missing_symbols = &.{ "gone_used", "gone_unused" },
        .resized_objects = &.{
            .{ .name = "copied", .old = 4, .new = 8 },
            .{ .name = "imported_only", .old = 4, .new = 8 },
            .{ .name = "unknown", .old = 4, .new = 8 },
        },
        .missing_versions = &.{"V_2"},
    };
    const report: Report = .{ .findings = &.{finding}, .notes = &.{"n"} };
    const consumer: Consumer = .{
        .imports = &.{ "gone_used", "copied", "imported_only" },
        .copied = &.{"copied"},
    };
    const got = try restrict(a, report, &.{consumer});
    try std.testing.expect(got.scoped);
    try std.testing.expectEqual(@as(usize, 1), got.notes.len);
    const f = got.findings[0];
    try std.testing.expectEqual(@as(usize, 1), f.missing_symbols.len);
    try std.testing.expectEqualStrings("gone_used", f.missing_symbols[0]);
    try std.testing.expectEqual(@as(usize, 1), f.resized_objects.len);
    try std.testing.expectEqualStrings("copied", f.resized_objects[0].name);
    try std.testing.expectEqual(@as(usize, 2), f.resized_unreferenced.len);
    try std.testing.expectEqual(@as(usize, 1), f.missing_versions.len);
    try std.testing.expect(!f.clean());
    const none = try restrict(a, report, &.{.{ .imports = &.{}, .copied = &.{} }});
    try std.testing.expectEqual(@as(usize, 0), none.findings[0].missing_symbols.len);
    try std.testing.expectEqual(@as(usize, 0), none.findings[0].resized_objects.len);
    try std.testing.expectEqual(@as(usize, 3), none.findings[0].resized_unreferenced.len);
    const only_unreferenced: Finding = .{ .soname = "libx.so.1", .missing_symbols = &.{}, .resized_objects = none.findings[0].resized_unreferenced, .missing_versions = &.{} };
    const quiet = try restrict(a, .{ .findings = &.{only_unreferenced} }, &.{.{ .imports = &.{}, .copied = &.{} }});
    try std.testing.expect(quiet.clean());
    const lines_out = try unreferencedLines(a, quiet, "/old", "/new");
    try std.testing.expectEqual(@as(usize, 1), lines_out.len);
    try std.testing.expect(std.mem.indexOf(u8, lines_out[0], "that no consumer copies") != null);
}

test "toPy adds resized_unreferenced only to a scoped report" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const finding: Finding = .{ .soname = "libx.so.1", .missing_symbols = &.{}, .resized_objects = &.{}, .missing_versions = &.{} };
    const plain = try toPy(a, .{ .findings = &.{finding} });
    try std.testing.expectEqual(@as(usize, 3), plain.dict[0].value.dict.len);
    const scoped = try toPy(a, .{ .findings = &.{finding}, .scoped = true });
    try std.testing.expectEqual(@as(usize, 4), scoped.dict[0].value.dict.len);
    try std.testing.expectEqualStrings("resized_unreferenced", scoped.dict[0].value.dict[2].key);
}
