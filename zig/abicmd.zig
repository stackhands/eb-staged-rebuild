//! `abi OLD NEW`: whether the libraries of NEW can stand in for those of OLD,
//! by the interface check a forwarder applies before a switch, with no
//! forwarder, journal or state root. OLD and NEW are two provider trees or two
//! shared library files.
//!
//! For two trees, every library under `lib` and `lib64` that both have under
//! one SONAME is compared, and a SONAME that only OLD has is reported as a
//! missing library. With `--consumer FILE` the findings narrow to what those
//! files use: the symbols they import, and the data symbols they hold a copy
//! relocation for.
const std = @import("std");
const common = @import("zig_common");
const oom = @import("oom.zig").oom;
const main_mod = @import("main.zig");
const admin = @import("admin.zig");
const abi_mod = @import("abi.zig");
const pathwalk = @import("pathwalk.zig");
const soname = @import("soname.zig");

const sys = common.sys;
const fsx = common.fsx;
const json = common.json;
const cli = common.cli;
const Allocator = std.mem.Allocator;
const Py = json.Py;

pub const Options = struct {
    old: []const u8,
    new: []const u8,
    consumers: []const []const u8 = &.{},
    json: bool = false,
};

/// What the comparison found.
pub const Result = struct {
    report: abi_mod.Report,
    missing_libraries: []const []const u8,

    pub fn compatible(self: Result) bool {
        return self.missing_libraries.len == 0 and self.report.clean();
    }
};

fn refuse(comptime f: []const u8, args: anytype) noreturn {
    main_mod.refuse(f, args);
}

const Kind = enum { tree, file };

fn kindOf(a: Allocator, path: []const u8, what: []const u8) Kind {
    const st = fsx.statAt(fsx.cwd, path, true) catch |err| refuse("cannot read {s}: {s}", .{ what, main_mod.osError(a, err, path) });
    if (st.isDir()) return .tree;
    if (st.isReg()) return .file;
    refuse("{s} is neither a directory nor a regular file: {s}", .{ what, path });
}

/// The SONAME of the library at `path`, or its file name when it has none.
fn keyOf(a: Allocator, path: []const u8) []const u8 {
    if (pathwalk.openFile(path, true)) |f| {
        defer sys.close(f.fd);
        if (soname.sonameOf(a, f.fd)) |name| return name;
    } else |_| {}
    return std.fs.path.basename(path);
}

fn interfaceOf(a: Allocator, path: []const u8, what: []const u8) abi_mod.Interface {
    return switch (abi_mod.readInterface(a, path) catch oom()) {
        .ok => |i| i,
        .skip => |why| refuse("cannot read the interface of {s} {s}: {s}", .{ what, path, why }),
    };
}

/// The comparison of two trees or two files.
pub fn compare(a: Allocator, o: Options) Result {
    const old = admin.abspath(a, o.old);
    const new = admin.abspath(a, o.new);
    const old_kind = kindOf(a, old, "OLD");
    const new_kind = kindOf(a, new, "NEW");
    if (old_kind != new_kind) refuse("OLD and NEW must both be directories or both be regular files: {s} and {s}", .{ old, new });
    var result: Result = undefined;
    if (old_kind == .tree) {
        var notes: std.ArrayList([]const u8) = .empty;
        const report = abi_mod.compare(a, old, new) catch oom();
        notes.appendSlice(a, report.notes) catch oom();
        if ((abi_mod.index(a, old) catch oom()).len == 0)
            notes.append(a, a.print("{s} has no shared library with a SONAME under lib or lib64; nothing was compared", .{old}) catch oom()) catch oom();
        result = .{
            .report = .{ .findings = report.findings, .notes = notes.items },
            .missing_libraries = abi_mod.missingSonames(a, old, new) catch oom(),
        };
    } else {
        const finding = abi_mod.diff(a, keyOf(a, old), interfaceOf(a, old, "OLD"), interfaceOf(a, new, "NEW")) catch oom();
        result = .{ .report = .{ .findings = a.dupe(abi_mod.Finding, &.{finding}) catch oom() }, .missing_libraries = &.{} };
    }
    if (o.consumers.len > 0) {
        const read = a.alloc(abi_mod.Consumer, o.consumers.len) catch oom();
        for (o.consumers, read) |path, *slot| {
            const full = admin.abspath(a, path);
            slot.* = switch (abi_mod.readConsumer(a, full) catch oom()) {
                .ok => |c| c,
                .skip => |why| refuse("cannot read the consumer {s}: {s}", .{ full, why }),
            };
        }
        result.report = abi_mod.restrict(a, result.report, read) catch oom();
    }
    return result;
}

fn plural(n: usize, one: []const u8, many: []const u8) []const u8 {
    return if (n == 1) one else many;
}

/// The lines of the text output: each finding, each note, then the summary.
fn textLines(a: Allocator, o: Options, r: Result, old: []const u8, new: []const u8) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (r.missing_libraries) |name|
        out.append(a, a.print("{s} lacks the shared library {s} that {s} provides", .{ new, name, old }) catch oom()) catch oom();
    const found = abi_mod.lines(a, r.report, old, new) catch oom();
    out.appendSlice(a, found) catch oom();
    out.appendSlice(a, abi_mod.unreferencedLines(a, r.report, old, new) catch oom()) catch oom();
    for (r.report.notes) |n| out.append(a, a.print("note: {s}", .{n}) catch oom()) catch oom();
    const count = r.missing_libraries.len + found.len;
    const compared = r.report.findings.len;
    const scope: []const u8 = if (o.consumers.len == 0) "" else a.print(" for {d} {s}", .{ o.consumers.len, plural(o.consumers.len, "consumer", "consumers") }) catch oom();
    out.append(a, a.print("result: {s} {s} stand in for {s}{s}: {d} {s} compared, {d} {s}", .{
        new,
        if (r.compatible()) "can" else "cannot",
        old,
        scope,
        compared,
        plural(compared, "library", "libraries"),
        count,
        plural(count, "finding", "findings"),
    }) catch oom()) catch oom();
    return out.items;
}

fn stringList(a: Allocator, items: []const []const u8) Py {
    const out = a.alloc(Py, items.len) catch oom();
    for (items, out) |x, *slot| slot.* = Py.s(x);
    return .{ .list = out };
}

fn document(a: Allocator, r: Result, old: []const u8, new: []const u8) Py {
    return .{ .dict = a.dupe(Py.Entry, &.{
        .{ .key = "old", .value = Py.s(old) },
        .{ .key = "new", .value = Py.s(new) },
        .{ .key = "compatible", .value = .{ .bool = r.compatible() } },
        .{ .key = "missing_libraries", .value = stringList(a, r.missing_libraries) },
        .{ .key = "abi", .value = abi_mod.toPy(a, r.report) catch oom() },
        .{ .key = "notes", .value = abi_mod.notesPy(a, r.report) catch oom() },
    }) catch oom() };
}

/// abi: returns 0 when NEW can stand in for OLD, 1 when it cannot. An
/// unreadable path or a malformed consumer refuses with status 2.
pub fn run(a: Allocator, o: Options) u8 {
    const old = admin.abspath(a, o.old);
    const new = admin.abspath(a, o.new);
    const r = compare(a, o);
    if (o.json) {
        const text = json.dumps(a, document(a, r, old, new), 2, true) catch oom();
        cli.put(1, text);
        cli.put(1, "\n");
    } else {
        for (textLines(a, o, r, old, new)) |line| {
            cli.put(1, line);
            cli.put(1, "\n");
        }
    }
    return if (r.compatible()) 0 else 1;
}

// ---- tests ----------------------------------------------------------------

test "plural picks the form by count" {
    try std.testing.expectEqualStrings("library", plural(1, "library", "libraries"));
    try std.testing.expectEqualStrings("libraries", plural(0, "library", "libraries"));
    try std.testing.expectEqualStrings("libraries", plural(2, "library", "libraries"));
}

test "a result is compatible with no missing library and no finding" {
    const clean: Result = .{ .report = .{}, .missing_libraries = &.{} };
    try std.testing.expect(clean.compatible());
    const lost: Result = .{ .report = .{}, .missing_libraries = &.{"libx.so.1"} };
    try std.testing.expect(!lost.compatible());
    const finding: abi_mod.Finding = .{ .soname = "libx.so.1", .missing_symbols = &.{"f"}, .resized_objects = &.{}, .missing_versions = &.{} };
    const broken: Result = .{ .report = .{ .findings = &.{finding} }, .missing_libraries = &.{} };
    try std.testing.expect(!broken.compatible());
}

test "the text ends with a summary line that counts libraries and findings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const finding: abi_mod.Finding = .{ .soname = "libx.so.1", .missing_symbols = &.{"f"}, .resized_objects = &.{}, .missing_versions = &.{} };
    const r: Result = .{ .report = .{ .findings = &.{finding}, .notes = &.{"skipped one"} }, .missing_libraries = &.{"liby.so.2"} };
    const out = textLines(a, .{ .old = "/o", .new = "/n" }, r, "/o", "/n");
    try std.testing.expectEqual(@as(usize, 4), out.len);
    try std.testing.expectEqualStrings("/n lacks the shared library liby.so.2 that /o provides", out[0]);
    try std.testing.expectEqualStrings("note: skipped one", out[2]);
    try std.testing.expectEqualStrings("result: /n cannot stand in for /o: 1 library compared, 2 findings", out[3]);
}
