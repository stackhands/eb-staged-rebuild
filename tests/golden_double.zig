//! Doubles for the golden command-line tests of eb-staged-rebuild.
//! The name the double is started under chooses the double.
//! eb, ebstack and keep-logs hand their arguments to the existing Python doubles.
//! The prepare policies and the bwrap and unshare doubles are answered here.

const std = @import("std");
const linux = std.os.linux;

const Allocator = std.mem.Allocator;
const Io = std.Io;
const EnvMap = std.process.Environ.Map;

fn writeAll(fd: i32, bytes: []const u8) void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = linux.write(fd, rest.ptr, rest.len);
        if (linux.errno(n) != .SUCCESS) return;
        rest = rest[n..];
    }
}

fn say(fd: i32, comptime fmt: []const u8, args: anytype) void {
    var buf: [2048]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, fmt, args) catch return;
    writeAll(fd, text);
}

fn envGet(env: *EnvMap, name: []const u8) []const u8 {
    return env.get(name) orelse "";
}

fn readFile(a: Allocator, io: Io, path: []const u8) ?[]u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, a, .limited(16 << 20)) catch null;
}

fn writeFile(io: Io, path: []const u8, data: []const u8) bool {
    Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data }) catch return false;
    return true;
}

fn handOff(io: Io, env: *EnvMap, python: []const u8, script: []const u8, argv: []const []const u8, a: Allocator) u8 {
    var list: std.ArrayList([]const u8) = .empty;
    list.append(a, python) catch return 1;
    list.append(a, script) catch return 1;
    list.appendSlice(a, argv[1..]) catch return 1;
    _ = std.process.replace(io, .{
        .exe = .{ .explicit = .{ .dir = .cwd(), .path = python } },
        .argv = list.items,
        .environ_map = env,
    }) catch return 127;
    return 127;
}

fn siteRoot(self_path: []const u8) []const u8 {
    return std.fs.path.dirname(self_path) orelse ".";
}

/// The entry point: answer the double named by the executable and return
/// its status.
pub fn main(init: std.process.Init) u8 {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const a = arena_state.allocator();
    const io = init.io;
    const env = init.environ_map;
    const all = init.minimal.args.toSlice(a) catch return 1;
    var argv: std.ArrayList([]const u8) = .empty;
    for (all) |arg| argv.append(a, arg) catch return 1;
    const args = argv.items;
    const self_path = std.process.executablePathAlloc(io, a) catch return 1;
    const name = modeOf(a, io, self_path) orelse std.fs.path.basename(args[0]);
    if (std.mem.eql(u8, name, "golden-double") and args.len > 1) {
        return helper(a, io, env, args);
    }
    const python = env.get("GOLDEN_PYTHON") orelse "/usr/bin/python3";
    const repo = env.get("GOLDEN_REPO") orelse ".";

    if (std.mem.eql(u8, name, "eb")) return handOff(io, env, python, std.fmt.allocPrint(a, "{s}/tests/fake_eb.py", .{repo}) catch return 1, args, a);
    if (std.mem.eql(u8, name, "ebstack")) return handOff(io, env, python, std.fmt.allocPrint(a, "{s}/tests/fake_eb_stack.py", .{repo}) catch return 1, args, a);
    if (std.mem.eql(u8, name, "keep-logs")) return handOff(io, env, python, std.fmt.allocPrint(a, "{s}/tests/fake_eb_keep_logs.py", .{repo}) catch return 1, args, a);
    if (std.mem.eql(u8, name, "fake-lmod")) return @import("fake_lmod.zig").serve(a, io, env, args);

    if (std.mem.eql(u8, name, "prepare-fails") or std.mem.eql(u8, name, "prepare-later-fails")) return 42;
    if (std.mem.eql(u8, name, "prepare-later-ok")) return 0;
    if (std.mem.eql(u8, name, "prepare-ok")) {
        const root = siteRoot(self_path);
        const count_path = std.fmt.allocPrint(a, "{s}/prepare-count", .{root}) catch return 1;
        var count: u32 = 0;
        if (readFile(a, io, count_path)) |text| {
            count = std.fmt.parseInt(u32, std.mem.trim(u8, text, " \n"), 10) catch 0;
        }
        const next = std.fmt.allocPrint(a, "{d}\n", .{count + 1}) catch return 1;
        if (!writeFile(io, count_path, next)) return 1;
        return 0;
    }
    if (std.mem.eql(u8, name, "bwrap")) {
        if (args.len > 1 and std.mem.eql(u8, args[1], "--version")) {
            say(1, "bubblewrap 0.11.0\n", .{});
            return 0;
        }
        if (envGet(env, "FAKE_BWRAP_FAIL").len > 0) {
            say(2, "setting up uid map: Permission denied (user namespaces disabled)\n", .{});
            return 1;
        }
        return 0;
    }
    if (std.mem.eql(u8, name, "unshare")) {
        if (envGet(env, "FAKE_UNSHARE_FAIL").len > 0) {
            say(2, "unshare: unshare failed: Operation not permitted\n", .{});
            return 1;
        }
        const real = env.get("GOLDEN_UNSHARE") orelse "/usr/bin/unshare";
        _ = std.process.replace(io, .{
            .exe = .{ .explicit = .{ .dir = .cwd(), .path = real } },
            .argv = args,
            .environ_map = env,
        }) catch return 127;
        return 127;
    }
    if (std.mem.startsWith(u8, name, "prepare-barrier-") or std.mem.eql(u8, name, "prepare-context")) {
        if (args.len < 2) return 1;
        const context = readFile(a, io, args[1]) orelse return 1;
        if (std.mem.eql(u8, name, "prepare-context")) {
            const root = siteRoot(self_path);
            const copy = std.fmt.allocPrint(a, "{s}/context.json", .{root}) catch return 1;
            if (!writeFile(io, copy, context)) return 1;
        }
        return preparePolicy(a, io, name, context);
    }
    if (std.mem.eql(u8, name, "holder")) return holder(io, args);
    say(2, "golden-double: unknown name {s}\n", .{name});
    return 2;
}

fn preparePolicy(a: Allocator, io: Io, name: []const u8, context: []const u8) u8 {
    const doc = std.json.parseFromSliceLeaky(std.json.Value, a, context, .{}) catch return 1;
    if (doc != .object) return 1;
    const modules = doc.object.get("modules") orelse return 1;
    if (modules != .array) return 1;
    for (modules.array.items) |m| {
        if (m != .object) continue;
        if (std.mem.eql(u8, name, "prepare-context")) {
            const staged = m.object.get("staged") orelse continue;
            if (staged != .string) continue;
            const z = a.dupeSentinel(u8, staged.string, 0) catch return 1;
            if (linux.errno(linux.chmod(z.ptr, 0o750)) != .SUCCESS) return 1;
            continue;
        }
        const rel = m.object.get("rel") orelse continue;
        if (rel != .string or !std.mem.eql(u8, rel.string, "all/beta/1.lua")) continue;
        const generation = m.object.get("generation") orelse continue;
        if (generation != .string) continue;
        const payload = std.fmt.allocPrint(a, "{s}/PAYLOAD", .{generation.string}) catch return 1;
        Io.Dir.cwd().deleteFile(io, payload) catch return 1;
        const easybuild = std.fmt.allocPrint(a, "{s}/easybuild", .{generation.string}) catch return 1;
        if (std.mem.eql(u8, name, "prepare-barrier-rename")) {
            const disabled = std.fmt.allocPrint(a, "{s}/disabled-metadata", .{generation.string}) catch return 1;
            Io.Dir.renameAbsolute(easybuild, disabled, io) catch return 1;
        } else {
            const z = a.dupeSentinel(u8, easybuild, 0) catch return 1;
            if (linux.errno(linux.chmod(z.ptr, 0)) != .SUCCESS) return 1;
        }
    }
    return 0;
}

fn holder(io: Io, args: []const []const u8) u8 {
    for (args[1..]) |path| {
        _ = Io.Dir.cwd().openFile(io, path, .{}) catch return 1;
    }
    say(1, "ready\n", .{});
    var buf: [64]u8 = undefined;
    _ = linux.read(0, &buf, buf.len);
    return 0;
}

fn modeOf(a: Allocator, io: Io, self_path: []const u8) ?[]const u8 {
    const bytes = readFile(a, io, self_path) orelse return null;
    const tag = "\nGOLDEN-MODE:";
    const at_ = std.mem.lastIndexOf(u8, bytes, tag) orelse return null;
    const rest = bytes[at_ + tag.len ..];
    const end = std.mem.indexOfScalar(u8, rest, '\n') orelse return null;
    if (end + 1 != rest.len) return null;
    return rest[0..end];
}

fn helper(a: Allocator, io: Io, env: *EnvMap, args: []const []const u8) u8 {
    const mode = args[1];
    if (std.mem.eql(u8, mode, "grace-minus")) {
        const site = env.get("GOLDEN_SITE") orelse return 1;
        const path = std.fmt.allocPrint(a, "{s}/state/runs/g1/journal.json", .{site}) catch return 1;
        const text = readFile(a, io, path) orelse return 1;
        var doc = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch return 1;
        if (doc != .object) return 1;
        doc.object.put(a, "grace_hours", .{ .integer = -5 }) catch return 1;
        const dumped = dumpPy(a, doc) catch return 1;
        if (!writeFile(io, path, dumped)) return 1;
        return 0;
    }
    if (std.mem.eql(u8, mode, "modes")) {
        if (args.len < 3) return 1;
        return modes(a, io, args[2]);
    }
    return 2;
}

fn dumpPy(a: Allocator, v: std.json.Value) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try dumpValue(a, &out, v);
    return out.items;
}

fn dumpValue(a: Allocator, out: *std.ArrayList(u8), v: std.json.Value) !void {
    switch (v) {
        .null => try out.appendSlice(a, "null"),
        .bool => |b| try out.appendSlice(a, if (b) "true" else "false"),
        .integer => |n| try out.appendSlice(a, try std.fmt.allocPrint(a, "{d}", .{n})),
        .float => |f| {
            const text = try std.fmt.allocPrint(a, "{d}", .{f});
            try out.appendSlice(a, text);
            if (std.mem.indexOfAny(u8, text, ".eEn") == null) try out.appendSlice(a, ".0");
        },
        .number_string => |s| try out.appendSlice(a, s),
        .string => |s| try dumpString(a, out, s),
        .array => |arr| {
            try out.append(a, '[');
            for (arr.items, 0..) |item, i| {
                if (i > 0) try out.appendSlice(a, ", ");
                try dumpValue(a, out, item);
            }
            try out.append(a, ']');
        },
        .object => |obj| {
            try out.append(a, '{');
            var it = obj.iterator();
            var first = true;
            while (it.next()) |e| {
                if (!first) try out.appendSlice(a, ", ");
                first = false;
                try dumpString(a, out, e.key_ptr.*);
                try out.appendSlice(a, ": ");
                try dumpValue(a, out, e.value_ptr.*);
            }
            try out.append(a, '}');
        },
    }
}

/// A string as Python `json.dumps` writes it, with controls and non-ASCII escaped.
/// A byte that is not valid UTF-8 is written as `\u00XX`.
pub fn dumpString(a: Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(a, '"');
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c < 0x80) {
            switch (c) {
                '"' => try out.appendSlice(a, "\\\""),
                '\\' => try out.appendSlice(a, "\\\\"),
                0x08 => try out.appendSlice(a, "\\b"),
                0x0c => try out.appendSlice(a, "\\f"),
                '\n' => try out.appendSlice(a, "\\n"),
                '\r' => try out.appendSlice(a, "\\r"),
                '\t' => try out.appendSlice(a, "\\t"),
                else => if (c < 0x20 or c == 0x7f) try appendHex4(a, out, c) else try out.append(a, c),
            }
            i += 1;
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(c) catch {
            try appendHex4(a, out, c);
            i += 1;
            continue;
        };
        if (i + len > s.len) {
            try appendHex4(a, out, c);
            i += 1;
            continue;
        }
        const cp = std.unicode.utf8Decode(s[i..][0..len]) catch {
            try appendHex4(a, out, c);
            i += 1;
            continue;
        };
        if (cp <= 0xFFFF) {
            try appendHex4(a, out, cp);
        } else {
            const v = cp - 0x10000;
            try appendHex4(a, out, 0xD800 + (v >> 10));
            try appendHex4(a, out, 0xDC00 + (v & 0x3FF));
        }
        i += len;
    }
    try out.append(a, '"');
}

fn appendHex4(a: Allocator, out: *std.ArrayList(u8), cp: u21) !void {
    try out.appendSlice(a, try std.fmt.allocPrint(a, "\\u{x:0>4}", .{cp}));
}

test "prepare-context fails when the staged path cannot be changed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const missing = "{\"modules\":[{\"staged\":\"/esr-missing-absolute/staged-tree\"}]}";
    try std.testing.expectEqual(@as(u8, 1), preparePolicy(a, std.testing.io, "prepare-context", missing));
}

test "prepare-context sets the staged directory to mode 750" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    const dir = try std.fmt.allocPrint(a, "/tmp/esr-prepare-context.{x}{x}", .{ @as(u64, @intCast(linux.getpid())), @as(u64, @intCast(ts.nsec)) });
    try Io.Dir.cwd().createDirPath(std.testing.io, dir);
    defer Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};
    const context = try std.fmt.allocPrint(a, "{{\"modules\":[{{\"staged\":\"{s}\"}}]}}", .{dir});
    try std.testing.expectEqual(@as(u8, 0), preparePolicy(a, std.testing.io, "prepare-context", context));
    const z = try a.dupeSentinel(u8, dir, 0);
    var stx: linux.Statx = undefined;
    try std.testing.expect(linux.errno(linux.statx(linux.AT.FDCWD, z.ptr, 0, .{ .MODE = true }, &stx)) == .SUCCESS);
    try std.testing.expectEqual(@as(u16, 0o750), stx.mode & 0o777);
}

test "grace-minus dumps a string the way Python json.dumps does" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const raw = "{\"d\":\"quote\\\"slash\\\\tab\\tline\\ncr\\rbel\\u0001del\\u007fcafe\\u00e9face\\ud83d\\ude00\"}";
    const parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
    defer parsed.deinit();
    const dumped = try dumpPy(a, parsed.value);
    try std.testing.expectEqualStrings("{\"d\": \"quote\\\"slash\\\\tab\\tline\\ncr\\rbel\\u0001del\\u007fcafe\\u00e9face\\ud83d\\ude00\"}", dumped);
}

fn lessThan(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.order(u8, x, y) == .lt;
}

fn modes(a: Allocator, io: Io, root: []const u8) u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    walkModes(a, io, root, ".", &lines) catch return 1;
    std.mem.sort([]const u8, lines.items, {}, lessThan);
    for (lines.items) |line| writeAll(1, line);
    return 0;
}

fn walkModes(a: Allocator, io: Io, root: []const u8, rel: []const u8, lines: *std.ArrayList([]const u8)) !void {
    const full = try std.fmt.allocPrint(a, "{s}/{s}", .{ root, rel });
    const z = try a.dupeSentinel(u8, full, 0);
    var stx: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, z.ptr, 0x100, .{ .MODE = true, .TYPE = true }, &stx)) != .SUCCESS) return error.Stat;
    try lines.append(a, try std.fmt.allocPrint(a, "{o} {s}\n", .{ stx.mode & 0o7777, rel }));
    if ((stx.mode & linux.S.IFMT) != linux.S.IFDIR) return;
    var dir = try Io.Dir.cwd().openDir(io, full, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const child = if (std.mem.eql(u8, rel, ".")) try std.fmt.allocPrint(a, "./{s}", .{entry.name}) else try std.fmt.allocPrint(a, "{s}/{s}", .{ rel, entry.name });
        try walkModes(a, io, root, child, lines);
    }
}
