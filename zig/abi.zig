//! The exported interface of the shared libraries of an installation, read
//! with `zig_common.elfinfo` from ELF32 and ELF64 files of either byte
//! order, without external tools: the defined dynamic symbols with their
//! type and size, and the version definitions. A file whose section headers
//! are stripped reads the same as one that has them.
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
//! A file that is not ELF, or whose headers, symbol table or version
//! definitions point outside the file, is skipped with a note.
const std = @import("std");
const common = @import("zig_common");
const pathwalk = @import("pathwalk.zig");
const soname = @import("soname.zig");

const sys = common.sys;
const fsx = common.fsx;
const json = common.json;
const elfinfo = common.elfinfo;
const Allocator = std.mem.Allocator;
const Py = json.Py;

/// How many names a message lists before it counts the rest.
pub const list_limit = 10;

/// The defined, global or weak dynamic symbols of default or protected
/// visibility of one library, its version definitions other than the base
/// one, and its SONAME.
pub const Interface = elfinfo.Interface;

/// The interface of one file, or why it was skipped.
pub const Read = union(enum) { ok: Interface, skip: []const u8 };

fn skip(why: []const u8) Read {
    return .{ .skip = why };
}

/// The note for a file `elfinfo` refused: what the file lacks, in words.
fn refusal(err: elfinfo.Error, bytes: []const u8) []const u8 {
    return switch (err) {
        error.NotElf => if (bytes.len >= 4 and std.mem.eql(u8, bytes[0..4], "\x7fELF"))
            "the ELF header is truncated"
        else
            "not an ELF object",
        error.UnsupportedClass => "the ELF class is neither 32-bit nor 64-bit",
        error.UnsupportedEncoding => "the ELF byte order is neither little nor big endian",
        error.UnsupportedVersion => "the ELF version is not 1",
        error.Truncated => "the headers or tables are truncated or lie outside the file",
        error.Malformed => "a header or table is damaged",
        error.Unmapped => "a table lies outside the loaded segments of the file",
        error.LimitExceeded => "a table is larger than the reader accepts",
    };
}

/// The names of `iface` copied into `a`, which outlives the file bytes.
fn own(a: Allocator, iface: Interface) Allocator.Error!Interface {
    const symbols = try a.alloc(elfinfo.ExportedSymbol, iface.symbols.len);
    for (iface.symbols, symbols) |s, *slot| slot.* = .{
        .name = try a.dupe(u8, s.name),
        .kind = s.kind,
        .size = s.size,
        .version = if (s.version) |v| try a.dupe(u8, v) else null,
        .hidden = s.hidden,
    };
    const versions = try a.alloc([]const u8, iface.versions.len);
    for (iface.versions, versions) |v, *slot| slot.* = try a.dupe(u8, v);
    return .{ .soname = if (iface.soname) |n| try a.dupe(u8, n) else null, .symbols = symbols, .versions = versions };
}

/// The interface of the ELF file held in `bytes`, or why it was skipped.
pub fn interfaceOfBytes(a: Allocator, bytes: []const u8) Allocator.Error!Read {
    const img = elfinfo.Image.parse(bytes) catch |err| return skip(refusal(err, bytes));
    const found = img.interface(a) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |e| return skip(refusal(e, bytes)),
    };
    defer found.deinit(a);
    return .{ .ok = try own(a, found) };
}

/// The interface of the file at `path`, or why it was skipped.
pub fn readInterface(a: Allocator, path: []const u8) Allocator.Error!Read {
    const f = pathwalk.openFile(path, true) catch return skip("cannot be opened");
    defer sys.close(f.fd);
    if (!f.stat.isReg()) return skip("not a regular file");
    const mapped = elfinfo.mapFile(std.heap.page_allocator, f.fd, std.math.maxInt(usize)) catch return skip("cannot be read");
    defer mapped.deinit();
    return interfaceOfBytes(a, mapped.bytes);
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

fn sortedKeys(a: Allocator, set: std.StringHashMapUnmanaged(void)) Allocator.Error![]const []const u8 {
    const out = try a.alloc([]const u8, set.count());
    var it = set.keyIterator();
    var n: usize = 0;
    while (it.next()) |k| : (n += 1) out[n] = k.*;
    std.mem.sort([]const u8, out, {}, lessText);
    return out;
}

fn consumerSkip(why_not: []const u8) ReadConsumer {
    return .{ .skip = why_not };
}

/// The symbols the ELF file held in `bytes` imports and copies, or why it was
/// skipped.
pub fn consumerOfBytes(a: Allocator, bytes: []const u8) Allocator.Error!ReadConsumer {
    const img = elfinfo.Image.parse(bytes) catch |err| return consumerSkip(refusal(err, bytes));
    const table = img.dynamicSymbols() catch |err| return consumerSkip(refusal(err, bytes));
    // A file with no dynamic symbol table asks nothing of any library.
    if (table.source == .none) return .{ .ok = .{ .imports = &.{}, .copied = &.{} } };
    var imports: std.StringHashMapUnmanaged(void) = .empty;
    var copied: std.StringHashMapUnmanaged(void) = .empty;
    var it = table.iterator();
    while (it.next() catch |err| return consumerSkip(refusal(err, bytes))) |s| {
        if (s.defined or s.binding == .local or s.name.len == 0) continue;
        try imports.put(a, try a.dupe(u8, s.name), {});
    }
    if (elfinfo.copyRelocationType(img.machine) == null) return consumerSkip("the copy relocation type of this machine is not known");
    var relocs = img.copyRelocations() catch |err| return consumerSkip(refusal(err, bytes));
    while (relocs.next() catch |err| return consumerSkip(refusal(err, bytes))) |r| {
        if (r.symbol_index == 0) return consumerSkip("a copy relocation names a symbol outside .dynsym");
        const name = try a.dupe(u8, r.name);
        try copied.put(a, name, {});
        try imports.put(a, name, {});
    }
    return .{ .ok = .{ .imports = try sortedKeys(a, imports), .copied = try sortedKeys(a, copied) } };
}

/// The symbols the file at `path` imports and copies, or why it was skipped.
pub fn readConsumer(a: Allocator, path: []const u8) Allocator.Error!ReadConsumer {
    const f = pathwalk.openFile(path, true) catch return .{ .skip = "cannot be opened" };
    defer sys.close(f.fd);
    if (!f.stat.isReg()) return .{ .skip = "not a regular file" };
    const mapped = elfinfo.mapFile(std.heap.page_allocator, f.fd, std.math.maxInt(usize)) catch return .{ .skip = "cannot be read" };
    defer mapped.deinit();
    return consumerOfBytes(a, mapped.bytes);
}

fn symbolBaseName(name: []const u8) []const u8 {
    return if (std.mem.indexOfScalar(u8, name, '@')) |at| name[0..at] else name;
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
        for (f.missing_symbols) |name| if (imported.contains(symbolBaseName(name))) try missing.append(a, name);
        var broken: std.ArrayList(Resized) = .empty;
        var loose: std.ArrayList(Resized) = .empty;
        for (f.resized_objects) |r| {
            if (copied.contains(r.name)) try broken.append(a, r) else try loose.append(a, r);
        }
        var kinds: std.ArrayList(ChangedKind) = .empty;
        for (f.changed_kinds) |ck| if (imported.contains(ck.name)) try kinds.append(a, ck);
        slot.* = .{
            .soname = f.soname,
            .missing_symbols = missing.items,
            .resized_objects = broken.items,
            .resized_unreferenced = loose.items,
            .changed_kinds = kinds.items,
            .missing_versions = f.missing_versions,
            .identity_changed = f.identity_changed,
            .missing_needed = f.missing_needed,
            .runpath_changed = f.runpath_changed,
            .unreadable = f.unreadable,
        };
    }
    return .{ .findings = out, .notes = report.notes, .also = report.also, .scoped = true };
}

// ---- comparison -----------------------------------------------------------

pub const Resized = elfinfo.Resized;
pub const ChangedKind = elfinfo.ChangedKind;

/// What one library of the current provider has that the library of the same
/// SONAME in the new tree does not.
pub const Finding = struct {
    soname: []const u8,
    missing_symbols: []const []const u8,
    resized_objects: []const Resized,
    missing_versions: []const []const u8,
    /// Symbols whose ELF type class changed incompatibly (`func <-> object/tls`
    /// or `object <-> tls`; `func <-> ifunc` is compatible).
    changed_kinds: []const ChangedKind = &.{},
    /// With consumers: the resized data symbols that none of them copies.
    /// They do not make a finding.
    resized_unreferenced: []const Resized = &.{},
    /// ELF class, encoding, machine, or flags differ.
    identity_changed: bool = false,
    /// DT_NEEDED names the new object adds that the new tree does not provide.
    missing_needed: []const []const u8 = &.{},
    /// DT_RPATH or DT_RUNPATH differs from the loader-chosen old file.
    runpath_changed: bool = false,
    /// Indexed by SONAME, but the interface or dynamic segment was not read.
    unreadable: bool = false,

    pub fn clean(self: Finding) bool {
        return self.missing_symbols.len == 0 and
            self.resized_objects.len == 0 and
            self.changed_kinds.len == 0 and
            self.missing_versions.len == 0 and
            !self.identity_changed and
            self.missing_needed.len == 0 and
            !self.runpath_changed and
            !self.unreadable;
    }
};

pub const Report = struct {
    /// One entry for each SONAME present in both trees and readable in both.
    findings: []const Finding = &.{},
    /// One line for each library that was not compared, and why. A note is
    /// reported and does not by itself make the trees incompatible.
    notes: []const []const u8 = &.{},
    /// Extra providers that were compared. They do not by themselves fail `clean`.
    also: []const []const u8 = &.{},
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

/// The differences between two interfaces of one SONAME.
pub fn diff(a: Allocator, name: []const u8, old: Interface, new: Interface) Allocator.Error!Finding {
    const d = try elfinfo.diff(a, old, new);
    const missing: []const []const u8 = if (d.missing_versioned_symbols.len == 0)
        d.missing_symbols
    else blk: {
        var combined: std.ArrayList([]const u8) = .empty;
        try combined.appendSlice(a, d.missing_symbols);
        for (d.missing_versioned_symbols) |mv| {
            try combined.append(a, try a.print("{s}@{s}", .{ mv.name, mv.version }));
        }
        std.mem.sort([]const u8, combined.items, {}, lessText);
        break :blk combined.items;
    };
    return .{
        .soname = name,
        .missing_symbols = missing,
        .resized_objects = d.resized_objects,
        .changed_kinds = d.changed_kinds,
        .missing_versions = d.missing_versions,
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
        var dir_buf: [64 * 1024]u8 align(8) = undefined;
        var it = fsx.DirIter.initBorrowed(dir, &dir_buf);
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
    var also: std.ArrayList([]const u8) = .empty;
    for (old) |o| {
        var before_ok: ?Interface = null;
        var before_failed = false;
        var matches: usize = 0;
        for (new) |cand| {
            if (!std.mem.eql(u8, cand.soname, o.soname)) continue;
            matches += 1;
            if (matches > 1)
                try also.append(a, try a.print("{s}: also provided by {s}", .{ o.soname, cand.path }));
            if (!before_failed and before_ok == null) {
                switch (try readInterface(a, o.path)) {
                    .ok => |x| before_ok = x,
                    .skip => |why| {
                        before_failed = true;
                        try notes.append(a, try a.print("{s}: not compared, {s}: {s}", .{ o.soname, o.path, why }));
                    },
                }
            }
            if (before_failed or before_ok == null) continue;
            const after = switch (try readInterface(a, cand.path)) {
                .ok => |x| x,
                .skip => |why| {
                    try notes.append(a, try a.print("{s}: not compared, {s}: {s}", .{ o.soname, cand.path, why }));
                    continue;
                },
            };
            try findings.append(a, try diff(a, o.soname, before_ok.?, after));
        }
    }
    return .{ .findings = findings.items, .notes = notes.items, .also = also.items };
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
        if (f.changed_kinds.len > 0) {
            var shown: std.ArrayList([]const u8) = .empty;
            for (f.changed_kinds) |ck| {
                const label = if (ck.version) |v| try a.print("{s}@{s}", .{ ck.name, v }) else ck.name;
                try shown.append(a, try a.print("{s} ({s} to {s})", .{ label, @tagName(ck.old), @tagName(ck.new) }));
            }
            try out.append(a, try a.print(
                "{s} in {s} changes the ELF symbol type of {d} symbol(s) of {s}: {s}",
                .{ f.soname, new_tree, f.changed_kinds.len, old_tree, try joined(a, shown.items) },
            ));
        }
        if (f.missing_versions.len > 0)
            try out.append(a, try a.print("{s} in {s} lacks {d} symbol version definition(s) that {s} has: {s}", .{
                f.soname, new_tree, f.missing_versions.len, old_tree, try joined(a, f.missing_versions),
            }));
        if (f.identity_changed)
            try out.append(a, try a.print("{s} in {s} changes ELF class, byte order, machine, or flags relative to {s}", .{ f.soname, new_tree, old_tree }));
        if (f.missing_needed.len > 0)
            try out.append(a, try a.print("{s} in {s} adds DT_NEEDED entr(ies) that {s} does not provide: {s}", .{
                f.soname, new_tree, new_tree, try joined(a, f.missing_needed),
            }));
        if (f.runpath_changed)
            try out.append(a, try a.print("{s} in {s} changes DT_RPATH or DT_RUNPATH relative to {s}", .{ f.soname, new_tree, old_tree }));
    }
    for (report.also) |n| try out.append(a, n);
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
        if (f.changed_kinds.len > 0) try entries.append(a, .{ .key = "changed_kinds", .value = try changedKindsList(a, f.changed_kinds) });
        try entries.append(a, .{ .key = "missing_versions", .value = try stringList(a, f.missing_versions) });
        slot.* = .{ .key = f.soname, .value = .{ .dict = entries.items } };
    }
    return .{ .dict = out };
}

fn changedKindsList(a: Allocator, items: []const ChangedKind) Allocator.Error!Py {
    const out = try a.alloc(Py, items.len);
    for (items, out) |ck, *cell| {
        const label = if (ck.version) |v| try a.print("{s}@{s}", .{ ck.name, v }) else ck.name;
        cell.* = .{ .dict = try a.dupe(Py.Entry, &.{
            .{ .key = "name", .value = Py.s(label) },
            .{ .key = "old", .value = Py.s(@tagName(ck.old)) },
            .{ .key = "new", .value = Py.s(@tagName(ck.new)) },
        }) };
    }
    return .{ .list = out };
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

const em_mips = 8;
const r_x86_64_copy = 5;
const r_aarch64_copy = 1024;
const r_arm_copy = 20;
const r_386_copy = 5;
const r_ppc_copy = 19;

const verdef_size = 20;
const verdaux_size = 8;
const shdr_min = 64;
const sym_size = 24;

/// One relocation of a fixture: the .dynsym index of its symbol and its type.
const Reloc = struct { sym: u32, kind: u32 };

/// What a fixture holds besides its symbols and versions.
const Opts = struct {
    wide: bool = true,
    endian: std.builtin.Endian = .little,
    machine: u16 = elfinfo.em.x86_64,
    relocs: []const Reloc = &.{},
    /// A DT_HASH, whose chain count sizes the symbol table.
    hash: bool = false,
    /// The section header table; without it `.dynsym` is sized by the hash.
    sections: bool = true,
    /// DT_SYMTAB and DT_SYMENT.
    symtab: bool = true,
};

const Writer = struct {
    a: Allocator,
    out: std.ArrayList(u8) = .empty,
    wide: bool,
    endian: std.builtin.Endian,

    fn int(self: *Writer, comptime T: type, v: T) !void {
        var b: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &b, v, self.endian);
        try self.out.appendSlice(self.a, &b);
    }

    fn word(self: *Writer, v: u64) !void {
        if (self.wide) try self.int(u64, v) else try self.int(u32, @intCast(v));
    }

    fn padTo(self: *Writer, off: usize) !void {
        try self.out.appendNTimes(self.a, 0, off - self.out.items.len);
    }

    fn section(self: *Writer, kind: u32, offset: u64, size: u64, link: u32, info: u32, entsize: u64) !void {
        try self.int(u32, 0);
        try self.int(u32, kind);
        try self.word(0);
        try self.word(0);
        try self.word(offset);
        try self.word(size);
        try self.int(u32, link);
        try self.int(u32, info);
        try self.word(8);
        try self.word(entsize);
    }

    fn program(self: *Writer, kind: u32, offset: u64, vaddr: u64, size: u64, align_to: u64) !void {
        try self.int(u32, kind);
        if (self.wide) try self.int(u32, 6);
        try self.word(offset);
        try self.word(vaddr);
        try self.word(vaddr);
        try self.word(size);
        try self.word(size);
        if (!self.wide) try self.int(u32, 6);
        try self.word(align_to);
    }
};

fn alignUp(n: usize) usize {
    return (n + 7) / 8 * 8;
}

const load_base: usize = 0x400000;

// A shared object a loader could map: one PT_LOAD over the whole file and a
// PT_DYNAMIC with DT_STRTAB, DT_STRSZ, DT_SYMTAB, DT_SYMENT, DT_VERDEF,
// DT_VERDEFNUM and, with relocations, DT_RELA, DT_RELASZ and DT_RELAENT. The
// section header table (.dynstr, .dynsym, .gnu.version_d, and .rela.dyn with
// relocations) follows the program headers, and .dynstr ends the file, so a
// file cut anywhere lacks a table it needs.
fn fixtureWith(a: Allocator, syms: []const Spec, versions: []const []const u8, o: Opts) ![]u8 {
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
    const wide = o.wide;
    const ws: usize = if (wide) 8 else 4;
    const eh: usize = if (wide) 64 else 52;
    const ph: usize = if (wide) 56 else 32;
    const sh: usize = if (wide) 64 else 40;
    const symsz: usize = if (wide) 24 else 16;
    const relsz: usize = if (wide) 24 else 12;
    const shnum: usize = if (!o.sections) 0 else if (o.relocs.len > 0) 5 else 4;
    const total_versions = versions.len + 1;
    const nsyms = syms.len + 1;
    const dyn_count: usize = 2 + (if (o.symtab) @as(usize, 2) else 0) + 2 + (if (o.hash) @as(usize, 1) else 0) + (if (o.relocs.len > 0) @as(usize, 3) else 0) + 1;
    const sh_off = eh + 2 * ph;
    const dyn_off = alignUp(sh_off + shnum * sh);
    const dyn_len = dyn_count * 2 * ws;
    const sym_off = alignUp(dyn_off + dyn_len);
    const sym_len = nsyms * symsz;
    const hash_off = alignUp(sym_off + sym_len);
    const hash_len: usize = if (o.hash) 4 * (3 + nsyms) else 0;
    const ver_off = alignUp(hash_off + hash_len);
    const ver_len = total_versions * (verdef_size + verdaux_size);
    const rela_off = alignUp(ver_off + ver_len);
    const rela_len = o.relocs.len * relsz;
    const str_off = alignUp(rela_off + rela_len);
    const total = str_off + strs.items.len;

    var w: Writer = .{ .a = a, .wide = wide, .endian = o.endian };
    try w.out.appendSlice(a, "\x7fELF");
    try w.out.append(a, if (wide) 2 else 1);
    try w.out.append(a, if (o.endian == .little) 1 else 2);
    try w.out.append(a, 1);
    try w.out.appendNTimes(a, 0, 9);
    try w.int(u16, 3);
    try w.int(u16, o.machine);
    try w.int(u32, 1);
    try w.word(0);
    try w.word(eh);
    try w.word(if (o.sections) sh_off else 0);
    try w.int(u32, 0);
    try w.int(u16, @intCast(eh));
    try w.int(u16, @intCast(ph));
    try w.int(u16, 2);
    try w.int(u16, @intCast(sh));
    try w.int(u16, @intCast(shnum));
    try w.int(u16, 0);
    try w.program(1, 0, load_base, total, 0x1000);
    try w.program(2, dyn_off, load_base + dyn_off, dyn_len, 8);
    if (o.sections) {
        try w.out.appendNTimes(a, 0, sh);
        try w.section(elfinfo.sht.strtab, str_off, strs.items.len, 0, 0, 0);
        try w.section(elfinfo.sht.dynsym, sym_off, sym_len, 1, 1, symsz);
        try w.section(elfinfo.sht.gnu_verdef, ver_off, ver_len, 1, @intCast(total_versions), 0);
        if (o.relocs.len > 0) try w.section(elfinfo.sht.rela, rela_off, rela_len, 2, 0, relsz);
    }
    try w.padTo(dyn_off);
    const dt = elfinfo.dt;
    try w.word(dt.strtab);
    try w.word(load_base + str_off);
    try w.word(dt.strsz);
    try w.word(strs.items.len);
    if (o.symtab) {
        try w.word(dt.symtab);
        try w.word(load_base + sym_off);
        try w.word(dt.syment);
        try w.word(symsz);
    }
    if (o.hash) {
        try w.word(dt.hash);
        try w.word(load_base + hash_off);
    }
    try w.word(dt.verdef);
    try w.word(load_base + ver_off);
    try w.word(dt.verdefnum);
    try w.word(total_versions);
    if (o.relocs.len > 0) {
        try w.word(dt.rela);
        try w.word(load_base + rela_off);
        try w.word(dt.relasz);
        try w.word(rela_len);
        try w.word(dt.relaent);
        try w.word(relsz);
    }
    try w.word(dt.end);
    try w.word(0);
    try w.padTo(sym_off);
    try w.out.appendNTimes(a, 0, symsz);
    for (syms, name_offs.items) |s, off| {
        try w.int(u32, off);
        if (wide) {
            try w.int(u8, s.info);
            try w.int(u8, s.other);
            try w.int(u16, s.shndx);
            try w.int(u64, 0);
            try w.int(u64, s.size);
        } else {
            try w.int(u32, 0);
            try w.int(u32, @intCast(s.size));
            try w.int(u8, s.info);
            try w.int(u8, s.other);
            try w.int(u16, s.shndx);
        }
    }
    try w.padTo(hash_off);
    if (o.hash) {
        try w.int(u32, 1);
        try w.int(u32, @intCast(nsyms));
        try w.int(u32, 0);
        for (0..nsyms) |_| try w.int(u32, 0);
    }
    try w.padTo(ver_off);
    for (0..total_versions) |k| {
        const name_off: u32 = if (k == 0) @intCast(base_name) else ver_offs.items[k - 1];
        try w.int(u16, 1);
        try w.int(u16, if (k == 0) 1 else 0);
        try w.int(u16, @intCast(k + 1));
        try w.int(u16, 1);
        try w.int(u32, 0);
        try w.int(u32, verdef_size);
        try w.int(u32, if (k + 1 == total_versions) 0 else verdef_size + verdaux_size);
        try w.int(u32, name_off);
        try w.int(u32, 0);
    }
    try w.padTo(rela_off);
    for (o.relocs) |r| {
        if (wide) {
            try w.int(u64, 0x1000);
            try w.int(u64, (@as(u64, r.sym) << 32) | r.kind);
            try w.int(u64, 0);
        } else {
            try w.int(u32, 0x1000);
            try w.int(u32, (r.sym << 8) | r.kind);
            try w.int(u32, 0);
        }
    }
    try w.padTo(str_off);
    try w.out.appendSlice(a, strs.items);
    return w.out.items;
}

fn fixture(a: Allocator, syms: []const Spec, versions: []const []const u8) ![]u8 {
    return fixtureWith(a, syms, versions, .{});
}

fn u16At(buf: []const u8, off: usize) u16 {
    return std.mem.readInt(u16, buf[off..][0..2], .little);
}

fn u32At(buf: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, buf[off..][0..4], .little);
}

fn u64At(buf: []const u8, off: usize) u64 {
    return std.mem.readInt(u64, buf[off..][0..8], .little);
}

/// The offset of the value of dynamic entry `tag` in an ELF64 little-endian
/// fixture.
fn dynValueAt(bytes: []const u8, tag: u64) usize {
    var at: usize = @intCast(u64At(bytes, 64 + 56 + 8));
    while (u64At(bytes, at) != elfinfo.dt.end) : (at += 16) {
        if (u64At(bytes, at) == tag) return at + 8;
    }
    unreachable;
}

fn interfaceBytes(a: Allocator, bytes: []const u8) !Read {
    return interfaceOfBytes(a, bytes);
}

fn isSkip(r: Read) bool {
    return switch (r) {
        .skip => true,
        .ok => false,
    };
}

fn skipText(r: Read) []const u8 {
    return switch (r) {
        .skip => |t| t,
        .ok => "",
    };
}

fn hasName(list: []const []const u8, name: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, name)) return true;
    return false;
}

fn hasSymbol(i: Interface, name: []const u8, kind: elfinfo.ExportKind, size: u64) bool {
    for (i.symbols) |s| if (std.mem.eql(u8, s.name, name) and s.kind == kind and s.size == size) return true;
    return false;
}

fn interfaceFrom(a: Allocator, bytes: []const u8) !Interface {
    return switch (try interfaceBytes(a, bytes)) {
        .ok => |i| i,
        .skip => |text| {
            std.debug.print("skipped: {s}\n", .{text});
            return error.TestUnexpectedResult;
        },
    };
}

const listing = [_]Spec{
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
};

fn expectListing(got: Interface) !void {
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

test "the interface holds the defined non-local symbols and the version definitions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try fixture(a, &listing, &.{ "V_1", "V_2" });
    try expectListing(try interfaceFrom(a, bytes));
}

test "diff names missing symbols, resized objects and missing versions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old: Interface = .{
        .soname = null,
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
        .soname = null,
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

test "a file that is not ELF is skipped with a note" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("not an ELF object", skipText(try interfaceBytes(a, "")));
    try std.testing.expectEqualStrings("not an ELF object", skipText(try interfaceBytes(a, "text\n")));
    try std.testing.expectEqualStrings("the ELF header is truncated", skipText(try interfaceBytes(a, "\x7fELF")));
    const good = try fixture(a, &.{.{ .name = "f", .info = global_func }}, &.{});
    const bad_class = try a.dupe(u8, good);
    bad_class[4] = 3;
    try std.testing.expect(isSkip(try interfaceBytes(a, bad_class)));
    const bad_order = try a.dupe(u8, good);
    bad_order[5] = 0;
    try std.testing.expect(isSkip(try interfaceBytes(a, bad_order)));
    const bad_version = try a.dupe(u8, good);
    bad_version[6] = 2;
    try std.testing.expect(isSkip(try interfaceBytes(a, bad_version)));
}

test "ELF32 and big-endian libraries are read and compared" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const combos = [_]Opts{
        .{ .wide = false, .machine = elfinfo.em.x86 },
        .{ .endian = .big, .machine = elfinfo.em.ppc64 },
        .{ .wide = false, .endian = .big, .machine = elfinfo.em.ppc },
    };
    for (combos) |o| {
        const bytes = try fixtureWith(a, &listing, &.{ "V_1", "V_2" }, o);
        try expectListing(try interfaceFrom(a, bytes));
        const old = try fixtureWith(a, &.{
            .{ .name = "keep", .info = global_func },
            .{ .name = "gone", .info = global_func },
            .{ .name = "table", .info = global_object, .size = 8 },
        }, &.{ "V_1", "V_2" }, o);
        const new = try fixtureWith(a, &.{
            .{ .name = "keep", .info = global_func },
            .{ .name = "table", .info = global_object, .size = 16 },
        }, &.{"V_1"}, .{});
        const f = try diff(a, "libfix.so.1", try interfaceFrom(a, old), try interfaceFrom(a, new));
        try std.testing.expectEqual(@as(usize, 1), f.missing_symbols.len);
        try std.testing.expectEqualStrings("gone", f.missing_symbols[0]);
        try std.testing.expectEqual(@as(usize, 1), f.resized_objects.len);
        try std.testing.expectEqualStrings("table", f.resized_objects[0].name);
        try std.testing.expectEqual(@as(u64, 8), f.resized_objects[0].old);
        try std.testing.expectEqual(@as(u64, 16), f.resized_objects[0].new);
        try std.testing.expectEqual(@as(usize, 1), f.missing_versions.len);
        try std.testing.expectEqualStrings("V_2", f.missing_versions[0]);
    }
}

test "a library without section headers is read through its dynamic section" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const combos = [_]Opts{
        .{ .hash = true, .sections = false },
        .{ .wide = false, .hash = true, .sections = false, .machine = elfinfo.em.x86 },
        .{ .endian = .big, .hash = true, .sections = false, .machine = elfinfo.em.ppc64 },
    };
    for (combos) |o| {
        const bytes = try fixtureWith(a, &listing, &.{ "V_1", "V_2" }, o);
        try expectListing(try interfaceFrom(a, bytes));
    }
    // Nothing gives the length of the symbol table.
    const sized_by_nothing = try fixtureWith(a, &listing, &.{ "V_1", "V_2" }, .{ .sections = false });
    try std.testing.expect(isSkip(try interfaceBytes(a, sized_by_nothing)));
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
        const got = try interfaceBytes(a, bytes[0..n]);
        try std.testing.expect(isSkip(got));
    }
    try std.testing.expect(!isSkip(try interfaceBytes(a, bytes)));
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
        // The version definitions are read through the dynamic section.
        .{ .at = dynValueAt(bytes, elfinfo.dt.verdef), .value = 0xffff_ffff_ffff_0000, .width = 8 },
        .{ .at = dynValueAt(bytes, elfinfo.dt.verdefnum), .value = 99999, .width = 8 },
        .{ .at = dynValueAt(bytes, elfinfo.dt.strsz), .value = 3, .width = 8 },
    };
    for (cases) |c| {
        const copy = try a.dupe(u8, bytes);
        switch (c.width) {
            2 => std.mem.writeInt(u16, copy[c.at..][0..2], @intCast(c.value), .little),
            4 => std.mem.writeInt(u32, copy[c.at..][0..4], @intCast(c.value), .little),
            else => std.mem.writeInt(u64, copy[c.at..][0..8], c.value, .little),
        }
        const got = try interfaceBytes(a, copy);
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
    try std.testing.expect(isSkip(try interfaceBytes(a, name_out)));
    const ver_off: usize = @intCast(u64At(bytes[sh_off + 3 * shdr_min ..], 24));
    const far = try a.dupe(u8, bytes);
    std.mem.writeInt(u32, far[ver_off + 16 ..][0..4], 0x7fff_ffff, .little);
    try std.testing.expect(isSkip(try interfaceBytes(a, far)));
    const aux_far = try a.dupe(u8, bytes);
    std.mem.writeInt(u32, aux_far[ver_off + verdef_size + verdaux_size + 12 ..][0..4], 0x7fff_ffff, .little);
    try std.testing.expect(isSkip(try interfaceBytes(a, aux_far)));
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
            _ = try interfaceBytes(a, copy);
        }
        copy[at] = bytes[at];
    }
}

fn consumerFrom(a: Allocator, bytes: []const u8) !Consumer {
    return switch (try consumerOfBytes(a, bytes)) {
        .ok => |c| c,
        .skip => |text| {
            std.debug.print("skipped: {s}\n", .{text});
            return error.TestUnexpectedResult;
        },
    };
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
    const bytes = try fixtureWith(a, &consumer_syms, &.{}, .{ .relocs = &.{
        .{ .sym = 3, .kind = r_x86_64_copy },
        .{ .sym = 1, .kind = 7 },
    } });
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

test "ELF32 and big-endian consumers are read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const combos = [_]Opts{
        .{ .wide = false, .machine = elfinfo.em.x86, .relocs = &.{ .{ .sym = 3, .kind = r_386_copy }, .{ .sym = 1, .kind = 7 } } },
        .{ .endian = .big, .relocs = &.{ .{ .sym = 3, .kind = r_x86_64_copy }, .{ .sym = 1, .kind = 7 } } },
        .{ .wide = false, .endian = .big, .machine = elfinfo.em.ppc, .relocs = &.{ .{ .sym = 3, .kind = r_ppc_copy }, .{ .sym = 1, .kind = 7 } } },
    };
    for (combos) |o| {
        const c = try consumerFrom(a, try fixtureWith(a, &consumer_syms, &.{}, o));
        try std.testing.expectEqual(@as(usize, 3), c.imports.len);
        try std.testing.expect(hasName(c.imports, "func_in"));
        try std.testing.expectEqual(@as(usize, 1), c.copied.len);
        try std.testing.expectEqualStrings("table", c.copied[0]);
    }
}

test "the copy relocation type depends on the machine" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const arm64 = try fixtureWith(a, &consumer_syms, &.{}, .{ .machine = elfinfo.em.aarch64, .relocs = &.{
        .{ .sym = 3, .kind = r_aarch64_copy },
        .{ .sym = 1, .kind = r_x86_64_copy },
    } });
    const c = try consumerFrom(a, arm64);
    try std.testing.expectEqual(@as(usize, 1), c.copied.len);
    try std.testing.expectEqualStrings("table", c.copied[0]);
    const arm32 = try fixtureWith(a, &consumer_syms, &.{}, .{ .wide = false, .machine = elfinfo.em.arm, .relocs = &.{.{ .sym = 3, .kind = r_arm_copy }} });
    const arm = try consumerFrom(a, arm32);
    try std.testing.expectEqual(@as(usize, 1), arm.copied.len);
    try std.testing.expectEqualStrings("table", arm.copied[0]);
    const other = try fixtureWith(a, &consumer_syms, &.{}, .{ .machine = em_mips });
    try std.testing.expect(isConsumerSkip(try consumerOfBytes(a, other)));
}

test "a file with no dynamic symbol table asks nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try a.dupe(u8, try fixtureWith(a, &.{}, &.{}, .{ .symtab = false }));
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
    const bytes = try fixtureWith(a, &consumer_syms, &.{}, .{ .relocs = &.{.{ .sym = 3, .kind = r_x86_64_copy }} });
    var n: usize = 0;
    while (n < bytes.len) : (n += 1) try std.testing.expect(isConsumerSkip(try consumerOfBytes(a, bytes[0..n])));
    _ = try consumerFrom(a, bytes);
}

test "a damaged relocation section is skipped and never read out of range" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try fixtureWith(a, &consumer_syms, &.{}, .{ .relocs = &.{.{ .sym = 3, .kind = r_x86_64_copy }} });
    const sh_off: usize = @intCast(u64At(bytes, 40));
    const rela_off: usize = @intCast(u64At(bytes[sh_off + 4 * shdr_min ..], 24));
    const Case = struct { at: usize, value: u64 };
    // The relocations are read through the dynamic section.
    const cases = [_]Case{
        .{ .at = dynValueAt(bytes, elfinfo.dt.rela), .value = 0xffff_ffff_ffff_0000 },
        .{ .at = dynValueAt(bytes, elfinfo.dt.relasz), .value = 0xffff_ffff },
        .{ .at = dynValueAt(bytes, elfinfo.dt.relasz), .value = bytes.len },
        .{ .at = dynValueAt(bytes, elfinfo.dt.relaent), .value = 7 },
        .{ .at = rela_off + 8, .value = (@as(u64, 99) << 32) | r_x86_64_copy },
        .{ .at = rela_off + 8, .value = @as(u64, r_x86_64_copy) },
    };
    for (cases) |c| {
        const copy = try a.dupe(u8, bytes);
        std.mem.writeInt(u64, copy[c.at..][0..8], c.value, .little);
        try std.testing.expect(isConsumerSkip(try consumerOfBytes(a, copy)));
    }
    const copy = try a.dupe(u8, bytes);
    for (0..bytes.len) |at| {
        for ([_]u8{ 0x00, 0xff, 0x80 }) |value| {
            copy[at] = value;
            _ = try consumerOfBytes(a, copy);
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

test "diff and restrict catch versioned symbol moves and incompatible kind transitions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old: Interface = .{
        .soname = "libv.so.1",
        .symbols = &.{
            .{ .name = "keep", .kind = .func, .size = 8, .version = "V_1", .hidden = true },
            .{ .name = "keep", .kind = .func, .size = 8, .version = "V_2", .hidden = false },
            .{ .name = "moved", .kind = .func, .size = 8, .version = "V_1", .hidden = false },
            .{ .name = "turned_data", .kind = .func, .size = 8 },
            .{ .name = "turned_ifunc", .kind = .func, .size = 8 },
        },
        .versions = &.{ "V_1", "V_2" },
    };
    const new: Interface = .{
        .soname = "libv.so.1",
        .symbols = &.{
            .{ .name = "keep", .kind = .func, .size = 8, .version = "V_1", .hidden = true },
            .{ .name = "keep", .kind = .func, .size = 8, .version = "V_2", .hidden = false },
            .{ .name = "moved", .kind = .func, .size = 8, .version = "V_2", .hidden = false },
            .{ .name = "turned_data", .kind = .object, .size = 8 },
            .{ .name = "turned_ifunc", .kind = .ifunc, .size = 8 },
        },
        .versions = &.{ "V_1", "V_2" },
    };
    const f = try diff(a, "libv.so.1", old, new);
    try std.testing.expect(!f.clean());
    try std.testing.expectEqual(@as(usize, 1), f.missing_symbols.len);
    try std.testing.expectEqualStrings("moved@V_1", f.missing_symbols[0]);
    try std.testing.expectEqual(@as(usize, 1), f.changed_kinds.len);
    try std.testing.expectEqualStrings("turned_data", f.changed_kinds[0].name);
    const out_lines = try lines(a, .{ .findings = &.{f} }, "/old", "/new");
    try std.testing.expectEqual(@as(usize, 2), out_lines.len);
    try std.testing.expect(std.mem.indexOf(u8, out_lines[1], "changes the ELF symbol type") != null);
    const py = try toPy(a, .{ .findings = &.{f} });
    try std.testing.expectEqual(@as(usize, 4), py.dict[0].value.dict.len);
    // Consumer importing `moved` and `turned_data` keeps both; importing neither clears both.
    const kept = try restrict(a, .{ .findings = &.{f} }, &.{.{ .imports = &.{ "moved", "turned_data" }, .copied = &.{} }});
    try std.testing.expect(!kept.clean());
    try std.testing.expectEqual(@as(usize, 1), kept.findings[0].missing_symbols.len);
    try std.testing.expectEqual(@as(usize, 1), kept.findings[0].changed_kinds.len);
    const dropped = try restrict(a, .{ .findings = &.{f} }, &.{.{ .imports = &.{"keep"}, .copied = &.{} }});
    try std.testing.expect(dropped.clean());
}
