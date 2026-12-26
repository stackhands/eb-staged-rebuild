//! Stand-in for `$LMOD_CMD python load NAME`, as Lmod answers it.
//!
//! It finds NAME.lua on MODULEPATH and prints each setenv of the module file
//! as Lmod's python output assigns it, then `_LMFILES_` and `LOADEDMODULES`.
//! An unknown module gets Lmod's error and exit status 1.
//! `FAKE_LMOD_EBROOT` replaces the value of every `EBROOT*` variable when it is non-empty.

const std = @import("std");
const linux = std.os.linux;

const Allocator = std.mem.Allocator;
const Io = std.Io;
const EnvMap = std.process.Environ.Map;

fn writeAll(fd: i32, bytes: []const u8) void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = linux.write(fd, rest.ptr, rest.len);
        const err = linux.errno(n);
        if (err == .INTR) continue;
        if (err != .SUCCESS) return;
        rest = rest[n..];
    }
}

fn say(fd: i32, comptime fmt: []const u8, args: anytype) void {
    var buf: [4096]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, fmt, args) catch return;
    writeAll(fd, text);
}

fn wordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn atWord(text: []const u8, i: usize) bool {
    if (i == 0) return true;
    return !wordChar(text[i - 1]);
}

fn skipWs(text: []const u8, i: *usize) void {
    while (i.* < text.len and std.ascii.isWhitespace(text[i.*])) i.* += 1;
}

fn takeWord(text: []const u8, i: *usize) ?[]const u8 {
    const start = i.*;
    while (i.* < text.len and wordChar(text[i.*])) i.* += 1;
    if (i.* == start) return null;
    return text[start..i.*];
}

const Local = struct { name: []const u8, value: []u8 };

fn freeLocals(a: Allocator, names: []Local) void {
    for (names) |entry| a.free(entry.value);
    a.free(names);
}

fn decodeLuaString(a: Allocator, text: []const u8, i: *usize) !?[]u8 {
    if (i.* >= text.len or text[i.*] != '"') return null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var p = i.* + 1;
    while (p < text.len) : (p += 1) {
        const ch = text[p];
        if (ch == '\\') {
            p += 1;
            if (p >= text.len) {
                out.deinit(a);
                return null;
            }
            if (std.ascii.isDigit(text[p])) {
                var v: u16 = 0;
                var n: usize = 0;
                while (n < 3 and p < text.len and std.ascii.isDigit(text[p])) : (n += 1) {
                    v = v * 10 + (text[p] - '0');
                    p += 1;
                }
                if (v > 255) {
                    out.deinit(a);
                    return null;
                }
                p -= 1;
                try out.append(a, @intCast(v));
            } else {
                try out.append(a, switch (text[p]) {
                    'a' => 0x07,
                    'b' => 0x08,
                    'f' => 0x0c,
                    'n' => '\n',
                    'r' => '\r',
                    't' => '\t',
                    'v' => 0x0b,
                    else => text[p],
                });
            }
        } else if (ch == '"') {
            i.* = p + 1;
            return try out.toOwnedSlice(a);
        } else {
            try out.append(a, ch);
        }
    }
    out.deinit(a);
    return null;
}

fn locals(a: Allocator, text: []const u8) ![]Local {
    var out: std.ArrayList(Local) = .empty;
    errdefer {
        for (out.items) |entry| a.free(entry.value);
        out.deinit(a);
    }
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, text, pos, "local")) |at| {
        pos = at + 5;
        if (!atWord(text, at)) continue;
        var i = at + 5;
        if (i >= text.len or !std.ascii.isWhitespace(text[i])) continue;
        skipWs(text, &i);
        const name = takeWord(text, &i) orelse continue;
        skipWs(text, &i);
        if (i >= text.len or text[i] != '=') continue;
        i += 1;
        skipWs(text, &i);
        const value = (try decodeLuaString(a, text, &i)) orelse continue;
        out.append(a, .{ .name = name, .value = value }) catch |err| {
            a.free(value);
            return err;
        };
        pos = i;
    }
    return out.toOwnedSlice(a);
}

fn localOf(names: []const Local, name: []const u8) []const u8 {
    var found: []const u8 = "";
    for (names) |entry| if (std.mem.eql(u8, entry.name, name)) {
        found = entry.value;
    };
    return found;
}

fn appendFmt(a: Allocator, out: *std.ArrayList(u8), comptime fmt: []const u8, args: anytype) !void {
    const line = try std.fmt.allocPrint(a, fmt, args);
    defer a.free(line);
    try out.appendSlice(a, line);
}

fn isControl(c: u8) bool {
    return c < 0x20 or c == 0x7f;
}

fn appendLuaQuoted(a: Allocator, out: *std.ArrayList(u8), bytes: []const u8) !void {
    try out.append(a, '"');
    for (bytes, 0..) |c, i| {
        if (c == '"' or c == '\\' or c == '\n') {
            try out.append(a, '\\');
            try out.append(a, c);
        } else if (isControl(c)) {
            const next_digit = i + 1 < bytes.len and std.ascii.isDigit(bytes[i + 1]);
            // Lua %q writes three digits when the next byte is a digit, so that digit stays outside the escape.
            if (next_digit) {
                try appendFmt(a, out, "\\{d:0>3}", .{c});
            } else {
                try appendFmt(a, out, "\\{d}", .{c});
            }
        } else {
            try out.append(a, c);
        }
    }
    try out.append(a, '"');
}

fn appendAssign(a: Allocator, out: *std.ArrayList(u8), name: []const u8, value: []const u8) !void {
    try out.appendSlice(a, "os.environ[");
    try appendLuaQuoted(a, out, name);
    try out.appendSlice(a, "] = ");
    try appendLuaQuoted(a, out, value);
    try out.appendSlice(a, ";\n");
}

fn modulePath(a: Allocator, directory: []const u8, name: []const u8) ![]u8 {
    const file = try std.fmt.allocPrint(a, "{s}.lua", .{name});
    defer a.free(file);
    if (file[0] == '/' or directory.len == 0) return std.fmt.allocPrint(a, "{s}", .{file});
    if (directory[directory.len - 1] == '/') return std.fmt.allocPrint(a, "{s}{s}", .{ directory, file });
    return std.fmt.allocPrint(a, "{s}/{s}", .{ directory, file });
}

fn unknownModule(a: Allocator, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "Lmod has detected the following error: The following module(s) are unknown:\n\"{s}\"\n\nPlease check the spelling or version number.\n", .{name});
}

fn appendLoaded(a: Allocator, out: *std.ArrayList(u8), module_file: []const u8, name: []const u8) !void {
    try appendAssign(a, out, "_LMFILES_", module_file);
    try appendAssign(a, out, "LOADEDMODULES", name);
}

fn modulePython(a: Allocator, text: []const u8, ebroot: ?[]const u8) ![]u8 {
    const names = try locals(a, text);
    defer freeLocals(a, names);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "import os\n");
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, text, pos, "setenv(")) |at| {
        pos = at + 7;
        if (!atWord(text, at)) continue;
        var i = at + 7;
        skipWs(text, &i);
        if (i >= text.len or text[i] != '"') continue;
        i += 1;
        const key = takeWord(text, &i) orelse continue;
        if (i >= text.len or text[i] != '"') continue;
        i += 1;
        skipWs(text, &i);
        if (i >= text.len or text[i] != ',') continue;
        i += 1;
        skipWs(text, &i);
        if (i >= text.len) continue;
        var decoded: ?[]u8 = null;
        defer if (decoded) |bytes| a.free(bytes);
        var value: []const u8 = "";
        if (text[i] == '"') {
            decoded = (try decodeLuaString(a, text, &i)) orelse continue;
            value = decoded.?;
        } else if (wordChar(text[i])) {
            value = localOf(names, takeWord(text, &i) orelse continue);
        } else continue;
        skipWs(text, &i);
        if (i >= text.len or text[i] != ')') continue;
        pos = i + 1;
        if (std.mem.startsWith(u8, key, "EBROOT")) {
            if (ebroot) |root| if (root.len > 0) {
                value = root;
            };
        }
        try appendAssign(a, &out, key, value);
    }
    return out.toOwnedSlice(a);
}

fn isFile(io: Io, path: []const u8) bool {
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .file;
}

/// Answer `python load NAME` as Lmod's python dialect does.
/// `args` includes the program name.
/// Exit 0 writes one python assignment per setenv, then `_LMFILES_` and `LOADEDMODULES`.
/// Exit 1 is an unknown module.
/// Exit 2 is a usage error.
/// Storage taken from `a` stays with the caller.
pub fn serve(a: Allocator, io: Io, env: *EnvMap, args: []const []const u8) u8 {
    if (args.len < 4) {
        say(2, "usage: fake-lmod python load NAME\n", .{});
        return 2;
    }
    const argv = args[1..];
    if (argv.len != 3 or !std.mem.eql(u8, argv[0], "python") or !std.mem.eql(u8, argv[1], "load")) {
        say(2, "usage: fake-lmod python load NAME\n", .{});
        return 2;
    }
    const name = argv[2];
    var path: ?[]const u8 = null;
    var dirs = std.mem.splitScalar(u8, env.get("MODULEPATH") orelse "", ':');
    while (dirs.next()) |directory| {
        if (directory.len == 0) continue;
        const candidate = modulePath(a, directory, name) catch return 1;
        if (!isFile(io, candidate)) {
            a.free(candidate);
            continue;
        }
        path = candidate;
        break;
    }
    const module_file = path orelse {
        say(1, "false\n", .{});
        const paragraph = unknownModule(a, name) catch return 1;
        writeAll(2, paragraph);
        return 1;
    };
    const text = Io.Dir.cwd().readFileAlloc(io, module_file, a, .limited(16 << 20)) catch return 1;
    const ebroot = env.get("FAKE_LMOD_EBROOT");
    const body = modulePython(a, text, ebroot) catch return 1;
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(a, body) catch return 1;
    appendLoaded(a, &out, module_file, name) catch return 1;
    writeAll(1, out.items);
    return 0;
}

/// Run `serve` for this process and return its status.
pub fn main(init: std.process.Init) u8 {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const a = arena_state.allocator();
    const args = init.minimal.args.toSlice(a) catch return 1;
    return serve(a, init.io, init.environ_map, args);
}

test "a module setenv becomes a python assignment" {
    const a = std.testing.allocator;
    const text =
        \\local root = "/opt/demo"
        \\setenv("EBROOTDEMO", root)
        \\setenv("EBVERSIONDEMO", "1")
        \\
    ;
    const out = try modulePython(a, text, "/alt");
    defer a.free(out);
    try std.testing.expectEqualStrings(
        \\import os
        \\os.environ["EBROOTDEMO"] = "/alt";
        \\os.environ["EBVERSIONDEMO"] = "1";
        \\
    , out);

    const lmod = @import("zig_common").lmod;
    const odd =
        "setenv(\"EBROOTDEMO\", \"/opt/demo\")\n" ++
        "setenv(\"ODD\", \"q\\\"b\\\\c\x01d\x021e\nf\")\n";
    const root = "/opt/o\"b\\r\x03" ++ "1";
    const body = try modulePython(a, odd, root);
    defer a.free(body);
    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(a);
    try all.appendSlice(a, body);
    try appendLoaded(a, &all, "/mods/x\"y\\z\x04" ++ "2/demo.lua", "de\"mo\\");
    try std.testing.expectEqualStrings(
        "import os\n" ++
            "os.environ[\"EBROOTDEMO\"] = \"/opt/o\\\"b\\\\r\\0031\";\n" ++
            "os.environ[\"ODD\"] = \"q\\\"b\\\\c\\1d\\0021e\\\nf\";\n" ++
            "os.environ[\"_LMFILES_\"] = \"/mods/x\\\"y\\\\z\\0042/demo.lua\";\n" ++
            "os.environ[\"LOADEDMODULES\"] = \"de\\\"mo\\\\\";\n",
        all.items,
    );
    const changes = try lmod.parsePython(a, all.items);
    defer {
        for (changes) |c| {
            a.free(c.name);
            if (c.value) |v| a.free(v);
        }
        a.free(changes);
    }
    try std.testing.expectEqual(@as(usize, 4), changes.len);
    try std.testing.expectEqualStrings("EBROOTDEMO", changes[0].name);
    try std.testing.expectEqualStrings(root, changes[0].value.?);
    try std.testing.expectEqualStrings("ODD", changes[1].name);
    try std.testing.expectEqualStrings("q\"b\\c\x01d\x021e\nf", changes[1].value.?);
    try std.testing.expectEqualStrings("_LMFILES_", changes[2].name);
    try std.testing.expectEqualStrings("/mods/x\"y\\z\x042/demo.lua", changes[2].value.?);
    try std.testing.expectEqualStrings("LOADEDMODULES", changes[3].name);
    try std.testing.expectEqualStrings("de\"mo\\", changes[3].value.?);
}

test "escaped module strings reach parsePython through a local and a setenv value" {
    const a = std.testing.allocator;
    const lmod = @import("zig_common").lmod;
    const text =
        "local lit = \"q\\\"b\\\\c\\1d\\0021e\\nf\\tg\"\n" ++
        "setenv(\"LOCAL\", lit)\n" ++
        "setenv(\"ODD\", \"q\\\"b\\\\c\\1d\\0021e\\nf\\tg\")\n";
    const body = try modulePython(a, text, null);
    defer a.free(body);
    const want = "q\"b\\c\x01d\x021e\nf\tg";
    try std.testing.expectEqualStrings(
        "import os\n" ++
            "os.environ[\"LOCAL\"] = \"q\\\"b\\\\c\\1d\\0021e\\\nf\\9g\";\n" ++
            "os.environ[\"ODD\"] = \"q\\\"b\\\\c\\1d\\0021e\\\nf\\9g\";\n",
        body,
    );
    const changes = try lmod.parsePython(a, body);
    defer {
        for (changes) |c| {
            a.free(c.name);
            if (c.value) |v| a.free(v);
        }
        a.free(changes);
    }
    try std.testing.expectEqual(@as(usize, 2), changes.len);
    try std.testing.expectEqualStrings("LOCAL", changes[0].name);
    try std.testing.expectEqualStrings(want, changes[0].value.?);
    try std.testing.expectEqualStrings("ODD", changes[1].name);
    try std.testing.expectEqualStrings(want, changes[1].value.?);
}

test "a setenv glued to an identifier is ignored" {
    const a = std.testing.allocator;
    const text =
        \\mysetenv("EBROOTX", "/bad")
        \\x_setenv("EBROOTY", "/bad")
        \\setenv("EBROOTDEMO", "/good")
        \\
    ;
    const out = try modulePython(a, text, null);
    defer a.free(out);
    try std.testing.expectEqualStrings(
        \\import os
        \\os.environ["EBROOTDEMO"] = "/good";
        \\
    , out);
}

test "a MODULEPATH entry with a trailing slash joins with one slash" {
    const a = std.testing.allocator;
    const cases = [_][3][]const u8{
        .{ "/mods/", "demo", "/mods/demo.lua" },
        .{ "/mods", "demo", "/mods/demo.lua" },
        .{ "/", "demo", "/demo.lua" },
        .{ "/mods/", "/abs/demo", "/abs/demo.lua" },
        .{ "/mods", "/abs/demo", "/abs/demo.lua" },
    };
    for (cases) |c| {
        const got = try modulePath(a, c[0], c[1]);
        defer a.free(got);
        try std.testing.expectEqualStrings(c[2], got);
    }
}

test "an unknown module longer than 4096 bytes keeps its whole paragraph" {
    const a = std.testing.allocator;
    const name = try a.alloc(u8, 5000);
    defer a.free(name);
    @memset(name, 'm');
    const got = try unknownModule(a, name);
    defer a.free(got);
    const head = "Lmod has detected the following error: The following module(s) are unknown:\n\"";
    const tail = "\"\n\nPlease check the spelling or version number.\n";
    try std.testing.expectEqual(head.len + name.len + tail.len, got.len);
    try std.testing.expectEqualStrings(name, got[head.len .. head.len + name.len]);
    try std.testing.expectEqualStrings(tail, got[head.len + name.len ..]);
}
