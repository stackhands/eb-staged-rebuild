//! Fuzz tests for the readers of eb-staged-rebuild that open a path:
//! classify, classifyUnder and openProtected of zig/pathwalk.zig,
//! readInterface and readConsumer of zig/abi.zig, readElf of zig/verify.zig,
//! sonameOf of zig/soname.zig, the journal loaders of zig/main.zig and
//! zig/admin.zig, loadConfig of zig/publish.zig and readProcs of
//! zig/inuse.zig.
//! Every open goes through staysInside, so it stays in the scratch tree.
const std = @import("std");
const linux = std.os.linux;
const testing = std.testing;
const Smith = testing.Smith;
const corpus = @import("fuzz_corpus.zig");
const common = @import("zig_common");
const scratch = @import("fuzz_scratch.zig");
const pathwalk = @import("pathwalk.zig");
const abi = @import("abi.zig");
const verify = @import("verify.zig");
const soname = @import("soname.zig");
const main_mod = @import("main.zig");
const admin = @import("admin.zig");
const publish = @import("publish.zig");
const inuse = @import("inuse.zig");
const pyfmt = @import("pyfmt.zig");

const sys = common.sys;
const fsx = common.fsx;
const Scratch = scratch.Scratch;
const Allocator = std.mem.Allocator;
const max_input = 8192;

const elf_seeds = [_][]const u8{
    corpus.seed("elf-soname.bin"),
    corpus.seed("elf-plain.bin"),
    corpus.seed("elf-truncated.bin"),
    corpus.seed("text-mixed.bin"),
    corpus.seed("empty.bin"),
};

const doc_seeds = [_][]const u8{
    corpus.seed("journal.json"),
    corpus.seed("journal-ledger.json"),
    corpus.seed("journal-old.json"),
    corpus.seed("config.json"),
    corpus.seed("config-relative.json"),
    corpus.seed("json-object.json"),
    corpus.seed("text-mixed.bin"),
    corpus.seed("empty.bin"),
};

const path_seeds = [_][]const u8{
    corpus.seed("path-rel.txt"),
    corpus.seed("path-dir.txt"),
    corpus.seed("path-back.txt"),
    corpus.seed("path-escape.txt"),
    corpus.seed("path-abs.txt"),
    corpus.seed("path-link.txt"),
    corpus.seed("path-out.txt"),
    corpus.seed("path-self.txt"),
    corpus.seed("path-nul.bin"),
    corpus.seed("empty.bin"),
};

fn fixed(s: Scratch, gpa: Allocator, name: []const u8) ![]u8 {
    return (try s.join(gpa, name)) orelse error.OutsideScratch;
}

fn fuzzElf(_: void, smith: *Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [max_input]u8 = undefined;
    const raw = buf[0..smith.slice(&buf)];
    const s = try Scratch.init(a, "elf");
    defer s.deinit();
    try s.write("input", raw);
    const path = try fixed(s, a, "input");

    switch (try abi.readInterface(a, path)) {
        .ok => |iface| {
            const again = try abi.interfaceOfBytes(a, raw);
            switch (again) {
                .ok => |same| try testing.expectEqual(iface.symbols.len, same.symbols.len),
                .skip => return error.TestUnexpectedResult,
            }
        },
        .skip => |why| try testing.expect(why.len > 0),
    }
    switch (try abi.readConsumer(a, path)) {
        .ok => |c| try testing.expect(c.copied.len <= c.imports.len),
        .skip => |why| try testing.expect(why.len > 0),
    }

    const opened = try fsx.openRegularNoAtime(fsx.cwd, path, false);
    defer sys.close(opened.fd);
    if (soname.sonameOf(a, opened.fd)) |name| {
        try testing.expect(name.len > 0);
        switch (try abi.interfaceOfBytes(a, raw)) {
            .ok => |iface| if (iface.soname) |same| try testing.expectEqualStrings(name, same),
            .skip => {},
        }
    }
    if (verify.readElf(a, opened.fd, raw.len)) |maybe| {
        if (maybe) |elf| {
            for (elf.needed) |n| try testing.expect(n.len <= raw.len);
        }
    } else |err| switch (err) {
        error.UnreadableElf => {},
    }
}

test "fuzz readInterface, readConsumer, readElf and sonameOf read any bytes" {
    try testing.fuzz({}, fuzzElf, .{ .corpus = &elf_seeds });
}

const Loader = enum { journal, own, run };

/// The exit status of a child that runs loader on path: 0 when the loader
/// returns, 2 when it refuses.
fn loadInChild(loader: Loader, a: Allocator, s: Scratch, path: []const u8) !u8 {
    const null_fd = try sys.openat(fsx.cwd, "/dev/null", .{ .ACCMODE = .WRONLY }, 0);
    defer sys.close(null_fd);
    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) return error.Fork;
    if (pid_rc == 0) {
        _ = linux.dup2(null_fd, 1);
        _ = linux.dup2(null_fd, 2);
        switch (loader) {
            .journal => _ = main_mod.loadJournal(a, path),
            .own => _ = admin.loadOwnJournal(a, path),
            .run => _ = admin.loadRunJournal(a, s.root, "r1"),
        }
        linux.exit_group(0);
    }
    const child: linux.pid_t = @intCast(pid_rc);
    var status: i32 = 0;
    var spins: usize = 0;
    while (spins < 20_000_000) : (spins += 1) {
        const wr = linux.waitpid(child, &status, linux.W.NOHANG);
        if (wr == child) break;
        if (wr != 0) return error.Wait;
    } else {
        _ = linux.kill(child, linux.SIG.KILL);
        _ = linux.waitpid(child, &status, 0);
        return error.ChildHung;
    }
    const bits: u32 = @bitCast(status);
    if (bits & 0x7f != 0) return error.ChildCrashed;
    return @intCast((bits >> 8) & 0xff);
}

fn fuzzJournal(_: void, smith: *Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [max_input]u8 = undefined;
    const raw = buf[0..smith.slice(&buf)];
    const s = try Scratch.init(a, "journal");
    defer s.deinit();
    try s.write("runs/r1/journal.json", raw);
    const path = try fixed(s, a, "runs/r1/journal.json");

    const plain = try loadInChild(.journal, a, s, path);
    try testing.expect(plain == 0 or plain == 2);
    const own = try loadInChild(.own, a, s, path);
    try testing.expectEqual(plain, own);
    const run = try loadInChild(.run, a, s, path);
    try testing.expect(run == 0 or run == 2);
    if (run == 0) try testing.expectEqual(@as(u8, 0), plain);
}

test "fuzz loadJournal, loadOwnJournal and loadRunJournal accept or refuse any bytes" {
    try testing.fuzz({}, fuzzJournal, .{ .corpus = &doc_seeds });
}

fn fuzzConfig(_: void, smith: *Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [max_input]u8 = undefined;
    const raw = buf[0..smith.slice(&buf)];
    const s = try Scratch.init(a, "config");
    defer s.deinit();
    try s.write("input", raw);
    const path = try fixed(s, a, "input");
    var why: []const u8 = "";
    if (publish.loadConfig(a, path, &why)) |config| {
        try testing.expect(config == .dict);
        for ([_][]const u8{ "eb_stack", "log", "key", "head" }) |k| {
            const v = pyfmt.get(config, k) orelse return error.TestUnexpectedResult;
            try testing.expect(v == .str and v.str.len > 0 and v.str[0] == '/');
        }
    } else |err| switch (err) {
        error.OutOfMemory => return err,
        error.Refused, error.NeedsIntervention => try testing.expect(why.len > 0),
    }
}

test "fuzz loadConfig accepts or refuses any ledger configuration bytes" {
    try testing.fuzz({}, fuzzConfig, .{ .corpus = &doc_seeds });
}

fn closeStop(s: Scratch, opened: pathwalk.OpenStop) !void {
    switch (opened) {
        .fd => |fd| {
            defer sys.close(fd);
            try testing.expect(s.holdsFd(fd));
        },
        .blocked => |b| sys.close(b.parent),
        .root, .outside => {},
    }
}

fn fuzzPaths(_: void, smith: *Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [512]u8 = undefined;
    const rel = buf[0..smith.slice(&buf)];
    const s = try Scratch.init(a, "paths");
    defer s.deinit();

    const any = try s.under(a, rel);
    switch (pathwalk.classifyUnder(s.root, rel)) {
        .kind => {},
        .failed => |f| try testing.expect(f.here.len > 0),
    }
    try closeStop(s, pathwalk.openProtected(any, s.root));

    if (try s.join(a, rel)) |path| {
        try testing.expect(s.holds(path));
        switch (pathwalk.classify(path)) {
            .kind => {},
            .failed => |f| try testing.expect(f.here.len > 0),
        }
    } else {
        try testing.expect(!scratch.staysInside(s.fd, rel));
    }
}

test "fuzz classify, classifyUnder and openProtected stay in the scratch tree" {
    try testing.fuzz({}, fuzzPaths, .{ .corpus = &path_seeds });
}

fn fuzzProcs(_: void, smith: *Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [512]u8 = undefined;
    const rel = buf[0..smith.slice(&buf)];
    const s = try Scratch.init(a, "procs");
    defer s.deinit();
    const tree = (try s.join(a, rel)) orelse s.root;
    const procs = inuse.readProcs(a, a, &.{tree});
    for (procs) |p| {
        if (p.pid != 0) try testing.expect(p.pid > 0);
    }
    const seen = inuse.classify(a, &.{tree}, procs);
    try testing.expectEqual(@as(usize, 1), seen.trees.len);
}

test "fuzz readProcs reads the processes that hold a scratch tree" {
    try testing.fuzz({}, fuzzProcs, .{ .corpus = &path_seeds });
}

test "the scratch gate refuses a NUL byte, an absolute path, a climb and a link" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const s = try Scratch.init(a, "gate");
    defer s.deinit();
    try testing.expect(scratch.staysInside(s.fd, "d/b"));
    try testing.expect(scratch.staysInside(s.fd, "d/../input"));
    try testing.expect(!scratch.staysInside(s.fd, "d\x00/b"));
    try testing.expect(!scratch.staysInside(s.fd, "/etc"));
    try testing.expect(!scratch.staysInside(s.fd, "../x"));
    try testing.expect(!scratch.staysInside(s.fd, "link"));
    try testing.expect(!scratch.staysInside(s.fd, "out"));
    try testing.expect(!scratch.staysInside(s.fd, "self/b"));
}

test "the ELF, journal, configuration and path seeds reach their readers" {
    try corpus.replay(&elf_seeds, &.{max_input}, fuzzElf);
    try corpus.replay(&doc_seeds, &.{max_input}, fuzzConfig);
    try corpus.replay(&path_seeds, &.{512}, fuzzPaths);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [max_input]u8 = undefined;
    const s = try Scratch.init(a, "seeds");
    defer s.deinit();
    const path = try fixed(s, a, "input");

    const names = [_]?[]const u8{ "libdemo.so.1", null, null, null, null };
    for (elf_seeds, names) |framed, want| {
        try s.write("input", try corpus.payload(framed, &buf));
        const opened = try fsx.openRegularNoAtime(fsx.cwd, path, false);
        defer sys.close(opened.fd);
        const got = soname.sonameOf(a, opened.fd);
        if (want) |name| {
            try testing.expectEqualStrings(name, got orelse return error.TestUnexpectedResult);
        } else {
            try testing.expect(got == null);
        }
    }

    const journal = try fixed(s, a, "runs/r1/journal.json");
    const loads = [_]u8{ 0, 0, 2, 2, 2, 2, 2, 2 };
    for (doc_seeds, loads, 0..) |framed, want, i| {
        const raw = try corpus.payload(framed, &buf);
        try s.write("runs/r1/journal.json", raw);
        try testing.expectEqual(want, try loadInChild(.journal, a, s, journal));
        try s.write("input", raw);
        var why: []const u8 = "";
        if (i == 3) {
            const config = try publish.loadConfig(a, path, &why);
            try testing.expectEqualStrings("/usr/bin/eb-stack", pyfmt.get(config, "eb_stack").?.str);
        } else {
            try testing.expectError(error.Refused, publish.loadConfig(a, path, &why));
        }
    }

    const inside = [_]bool{ true, true, true, false, false, false, false, false, false, true };
    for (path_seeds, inside) |framed, want| {
        try testing.expectEqual(want, scratch.staysInside(s.fd, try corpus.payload(framed, buf[0..512])));
    }
}
