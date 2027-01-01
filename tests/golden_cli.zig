//! The golden command-line tests of eb-staged-rebuild.
//! Each case runs the binary and compares its exit code, stdout and stderr
//! with the file tests/golden/golden_cli/ holds for its label.
//! RECORD=1 writes the files instead of comparing.

const std = @import("std");
const linux = std.os.linux;
const build_options = @import("build_options");
const tool_options = @import("tool_options");
const double = @import("golden_double.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const EnvMap = std.process.Environ.Map;

const Ran = struct {
    code: u8,
    stdout: []u8,
    stderr: []u8,
};

const G = struct {
    a: Allocator,
    io: Io,
    env: *EnvMap,
    work: []const u8,
    site: []const u8,
    repo: []const u8,
    golden: []const u8,
    tool: []const u8,
    double: []const u8,
    diffs: u32 = 0,
    seen: std.StringHashMapUnmanaged(u32) = .empty,
    norm_hash: bool = false,
    userns_clone: []const u8 = "",
    record: bool = false,
    last_retire: []const u8 = "",

    fn format(g: *G, comptime text: []const u8, args: anytype) []u8 {
        return std.fmt.allocPrint(g.a, text, args) catch g.die("out of memory");
    }

    fn die(g: *G, msg: []const u8) noreturn {
        _ = g;
        say(2, "golden-cli: {s}\n", .{msg});
        std.process.exit(1);
    }

    fn get(g: *G, name: []const u8) ?[]const u8 {
        return g.env.get(name);
    }

    fn set(g: *G, name: []const u8, value: []const u8) void {
        g.env.put(name, value) catch g.die("out of memory");
    }

    fn unset(g: *G, name: []const u8) void {
        _ = g.env.swapRemove(name);
    }

    fn mkdirp(g: *G, dir: []const u8) void {
        Io.Dir.cwd().createDirPath(g.io, dir) catch g.die("mkdir");
    }

    fn write(g: *G, file: []const u8, data: []const u8) void {
        if (std.fs.path.dirname(file)) |dir| g.mkdirp(dir);
        Io.Dir.cwd().writeFile(g.io, .{ .sub_path = file, .data = data }) catch g.die("write");
    }

    fn read(g: *G, file: []const u8) []u8 {
        return Io.Dir.cwd().readFileAlloc(g.io, file, g.a, .limited(16 << 20)) catch &.{};
    }

    fn readOr(g: *G, file: []const u8) ?[]u8 {
        return Io.Dir.cwd().readFileAlloc(g.io, file, g.a, .limited(16 << 20)) catch null;
    }

    fn chmod(g: *G, file: []const u8, mode: linux.mode_t) void {
        const z = g.a.dupeSentinel(u8, file, 0) catch g.die("out of memory");
        _ = linux.chmod(z.ptr, mode);
    }

    fn symlink(g: *G, target: []const u8, link: []const u8) void {
        Io.Dir.cwd().symLink(g.io, target, link, .{}) catch g.die("symlink");
    }

    fn remove(g: *G, file: []const u8) void {
        Io.Dir.cwd().deleteTree(g.io, file) catch {};
    }

    fn copy(g: *G, from: []const u8, to: []const u8) void {
        Io.Dir.copyFileAbsolute(from, to, g.io, .{ .replace = true }) catch g.die("copy");
    }

    fn exists(g: *G, file: []const u8) bool {
        _ = Io.Dir.cwd().statFile(g.io, file, .{ .follow_symlinks = false }) catch return false;
        return true;
    }

    fn touch(g: *G, file: []const u8) void {
        if (g.exists(file)) return;
        g.write(file, "");
    }

    fn run(g: *G, argv: []const []const u8, cwd: []const u8, env: *EnvMap) Ran {
        const exe = g.which(argv[0], env) orelse {
            return .{ .code = 127, .stdout = &.{}, .stderr = g.format("{s}: command not found\n", .{argv[0]}) };
        };
        const ran = std.process.run(g.a, g.io, .{
            .exe = .{ .explicit = .{ .dir = .cwd(), .path = exe } },
            .argv = argv,
            .cwd = .{ .path = cwd },
            .environ_map = env,
            .stdout_limit = .limited(16 << 20),
            .stderr_limit = .limited(4 << 20),
        }) catch return .{ .code = 127, .stdout = &.{}, .stderr = &.{} };
        return .{ .code = codeOf(ran.term), .stdout = ran.stdout, .stderr = ran.stderr };
    }

    fn which(g: *G, name: []const u8, env: *EnvMap) ?[]const u8 {
        if (std.mem.indexOfScalar(u8, name, '/') != null) {
            if (isExec(g.a, name)) return name;
            return null;
        }
        const path_env = env.get("PATH") orelse "/usr/bin:/bin";
        var it = std.mem.splitScalar(u8, path_env, ':');
        while (it.next()) |dir| {
            const base = if (dir.len == 0) "." else dir;
            const candidate = g.format("{s}/{s}", .{ base, name });
            if (isExec(g.a, candidate)) return candidate;
        }
        return null;
    }
};

fn codeOf(term: std.process.Child.Term) u8 {
    return switch (term) {
        .exited => |c| c,
        .signal => |s| @intCast(128 + @as(u32, @backingInt(s))),
        else => 255,
    };
}

fn writeAll(fd: i32, bytes: []const u8) void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = linux.write(fd, rest.ptr, rest.len);
        if (linux.errno(n) != .SUCCESS) return;
        rest = rest[n..];
    }
}

fn say(fd: i32, comptime fmt: []const u8, args: anytype) void {
    var buf: [4096]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, fmt, args) catch {
        const big = std.fmt.allocPrint(std.heap.page_allocator, fmt, args) catch return;
        writeAll(fd, big);
        return;
    };
    writeAll(fd, text);
}

fn isExec(a: Allocator, path: []const u8) bool {
    const z = a.dupeSentinel(u8, path, 0) catch return false;
    return linux.errno(linux.faccessat(linux.AT.FDCWD, z.ptr, linux.X_OK, 0)) == .SUCCESS;
}

fn labelName(a: Allocator, label: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    var dash = false;
    for (label) |c0| {
        const c = std.ascii.toLower(c0);
        if (std.ascii.isAlphanumeric(c)) {
            out.append(a, c) catch unreachable;
            dash = false;
        } else if (!dash) {
            out.append(a, '-') catch unreachable;
            dash = true;
        }
    }
    var s = out.items;
    while (s.len > 0 and s[0] == '-') s = s[1..];
    while (s.len > 0 and s[s.len - 1] == '-') s = s[0 .. s.len - 1];
    // The caller frees this slice. It has to be its own allocation, not a
    // view of the list buffer.
    const owned = a.dupe(u8, s) catch unreachable;
    out.deinit(a);
    return owned;
}

fn showDiff(want: []const u8, got: []const u8) void {
    var left = std.mem.splitScalar(u8, want, '\n');
    var right = std.mem.splitScalar(u8, got, '\n');
    var shown: u32 = 0;
    while (shown < 20) {
        const a = left.next();
        const b = right.next();
        if (a == null and b == null) break;
        if (a == null or b == null or !std.mem.eql(u8, a.?, b.?)) {
            say(1, "     -{s}\n     +{s}\n", .{ a orelse "", b orelse "" });
            shown += 1;
        }
    }
}

fn settle(g: *G, label: []const u8, body: []const u8) void {
    var name = labelName(g.a, label);
    const entry = g.seen.getOrPut(g.a, name) catch g.die("out of memory");
    if (!entry.found_existing) entry.value_ptr.* = 0;
    entry.value_ptr.* += 1;
    if (entry.value_ptr.* > 1) name = g.format("{s}-{d}", .{ name, entry.value_ptr.* });
    const path = g.format("{s}/{s}", .{ g.golden, name });
    if (g.record) {
        g.mkdirp(g.golden);
        g.write(path, body);
        say(1, "recorded {s}\n", .{label});
        return;
    }
    const want = g.readOr(path) orelse {
        say(1, "DIFF {s}: no golden file tests/golden/golden_cli/{s}\n", .{ label, name });
        g.diffs += 1;
        return;
    };
    if (std.mem.eql(u8, want, body)) {
        say(1, "same {s}\n", .{label});
    } else {
        say(1, "DIFF {s}\n", .{label});
        showDiff(want, body);
        g.diffs += 1;
    }
}

fn replaceAll(a: Allocator, text: []const u8, from: []const u8, to: []const u8) []u8 {
    return std.mem.replaceOwned(u8, a, text, from, to) catch unreachable;
}

fn sandbox(g: *G, text: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    const quoted = g.format("\"{s}\",\n", .{g.tool});
    const inline_marker = g.format("{s} __userns-sandbox", .{g.tool});
    const marker = "\"__userns-sandbox\",";
    var i: usize = 0;
    while (i < text.len) {
        if (std.mem.startsWith(u8, text[i..], quoted)) {
            var j = i + quoted.len;
            while (j < text.len and std.ascii.isWhitespace(text[j])) j += 1;
            if (std.mem.startsWith(u8, text[j..], marker)) {
                out.appendSlice(g.a, "\"SANDBOX\",") catch g.die("out of memory");
                i = j + marker.len;
                continue;
            }
        }
        if (std.mem.startsWith(u8, text[i..], inline_marker)) {
            out.appendSlice(g.a, "SANDBOX") catch g.die("out of memory");
            i += inline_marker.len;
            continue;
        }
        out.append(g.a, text[i]) catch g.die("out of memory");
        i += 1;
    }
    return out.items;
}

fn homeOf(g: *G) []const u8 {
    const h = g.get("HOME") orelse "/nonexistent";
    return if (h.len == 0) "/nonexistent" else h;
}

fn maskPaths(g: *G, text: []const u8) []u8 {
    var t = replaceAll(g.a, text, g.format("{s}/site", .{g.work}), "@SITE@");
    t = replaceAll(g.a, t, g.work, "@WORK@");
    t = replaceAll(g.a, t, homeOf(g), "@HOME@");
    return t;
}

fn isDigit(c: u8) bool {
    return std.ascii.isDigit(c);
}

fn hostfacts(g: *G, text: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) out.append(g.a, '\n') catch g.die("out of memory");
        first = false;
        out.appendSlice(g.a, hostLine(g, line)) catch g.die("out of memory");
    }
    return out.items;
}

fn hostLine(g: *G, line0: []const u8) []const u8 {
    var line = line0;
    line = subCount(g, line, "user.max_user_namespaces: ", "HOST");
    line = subCount(g, line, "kernel.unprivileged_userns_clone: ", "HOST");
    line = renameExchange(g, line);
    if (std.mem.indexOf(u8, line, "bubblewrap 0.11.0") == null) {
        line = bubblewrap(g, line);
    }
    line = jsonStringHost(g, line, "\"mount\": \"");
    line = jsonStringHost(g, line, "\"fstype\": \"");
    line = jsonStringHost(g, line, "\"device\": \"");
    line = jsonIntHost(g, line, "\"max_user_namespaces\": ");
    line = jsonIntHost(g, line, "\"unprivileged_userns_clone\": ");
    line = replaceAll(g.a, line, "\"unprivileged_userns_clone\": null", "\"unprivileged_userns_clone\": HOST");
    line = versionText(g, line);
    return line;
}

fn subCount(g: *G, line: []const u8, prefix: []const u8, repl: []const u8) []const u8 {
    const at_ = std.mem.indexOf(u8, line, prefix) orelse return line;
    var j = at_ + prefix.len;
    const start = j;
    while (j < line.len and isDigit(line[j])) j += 1;
    if (j == start) return line;
    return g.format("{s}{s}{s}", .{ line[0 .. at_ + prefix.len], repl, line[j..] });
}

fn renameExchange(g: *G, line: []const u8) []const u8 {
    const prefix = "RENAME_EXCHANGE on ";
    const at_ = std.mem.indexOf(u8, line, prefix) orelse return line;
    var j = at_ + prefix.len;
    const start = j;
    while (j < line.len and (std.ascii.isAlphanumeric(line[j]) or line[j] == '_' or line[j] == '.')) j += 1;
    if (j == start or j >= line.len or line[j] != ':') return line;
    return g.format("{s}HOST{s}", .{ line[0 .. at_ + prefix.len], line[j..] });
}

fn bubblewrap(g: *G, line: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < line.len) {
        const prefixes = [_][]const u8{ "(bubblewrap ", "\"version\": \"bubblewrap " };
        var matched = false;
        for (prefixes) |p| {
            if (std.mem.startsWith(u8, line[i..], p)) {
                var j = i + p.len;
                const start = j;
                while (j < line.len and (isDigit(line[j]) or line[j] == '.')) j += 1;
                if (j > start and isDigit(line[start])) {
                    out.appendSlice(g.a, p) catch g.die("out of memory");
                    out.appendSlice(g.a, "HOST") catch g.die("out of memory");
                    i = j;
                    matched = true;
                    break;
                }
            }
        }
        if (matched) continue;
        out.append(g.a, line[i]) catch g.die("out of memory");
        i += 1;
    }
    return out.items;
}

fn jsonStringHost(g: *G, line: []const u8, prefix: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < line.len) {
        if (std.mem.startsWith(u8, line[i..], prefix)) {
            var j = i + prefix.len;
            while (j < line.len and line[j] != '"') j += 1;
            if (j < line.len) {
                out.appendSlice(g.a, prefix) catch g.die("out of memory");
                out.appendSlice(g.a, "HOST") catch g.die("out of memory");
                i = j;
                continue;
            }
        }
        out.append(g.a, line[i]) catch g.die("out of memory");
        i += 1;
    }
    return out.items;
}

fn jsonIntHost(g: *G, line: []const u8, prefix: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < line.len) {
        if (std.mem.startsWith(u8, line[i..], prefix)) {
            var j = i + prefix.len;
            const start = j;
            while (j < line.len and isDigit(line[j])) j += 1;
            if (j > start) {
                out.appendSlice(g.a, prefix) catch g.die("out of memory");
                out.appendSlice(g.a, "HOST") catch g.die("out of memory");
                i = j;
                continue;
            }
        }
        out.append(g.a, line[i]) catch g.die("out of memory");
        i += 1;
    }
    return out.items;
}

fn versionText(g: *G, line: []const u8) []const u8 {
    const prefix = "\"version_text\": \"false (";
    const at_ = std.mem.indexOf(u8, line, prefix) orelse return line;
    var j = at_ + prefix.len;
    while (j < line.len and line[j] != '"') j += 1;
    if (j >= line.len) return line;
    return g.format("{s}\"version_text\": \"HOST\"{s}", .{ line[0..at_], line[j + 1 ..] });
}

fn scrub(g: *G, text: []const u8) []u8 {
    return hostfacts(g, maskPaths(g, sandbox(g, text)));
}

fn norm(g: *G, text: []const u8) []u8 {
    var t = sandbox(g, text);
    t = stampNorm(g, t);
    t = isoNorm(g, t);
    t = timeNorm(g, t);
    t = replaceAll(g.a, t, g.site, "@SITE@");
    t = replaceAll(g.a, t, g.work, "@WORK@");
    t = replaceAll(g.a, t, homeOf(g), "@HOME@");
    t = generationBytes(g, t);
    t = retiredPath(g, t);
    t = jsonStringHost(g, t, "\"mount\": \"");
    t = jsonStringHost(g, t, "\"fstype\": \"");
    t = jsonStringHost(g, t, "\"device\": \"");
    t = jsonIntHost(g, t, "\"device\": ");
    t = jsonIntHost(g, t, "\"inode\": ");
    t = inodeLines(g, t);
    t = pidNorm(g, t);
    t = groupNorm(g, t);
    t = hostfacts(g, t);
    if (g.norm_hash) {
        t = hashNorm(g, t);
        t = scopeNorm(g, t);
    }
    t = sandboxObjects(g, t);
    return t;
}

fn digits(text: []const u8, at_: usize, n: usize) bool {
    if (at_ + n > text.len) return false;
    for (text[at_ .. at_ + n]) |c| if (!isDigit(c)) return false;
    return true;
}

fn stampNorm(g: *G, text: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (digits(text, i, 8) and i + 15 < text.len and text[i + 8] == 'T' and digits(text, i + 9, 6) and text[i + 15] == 'Z') {
            var j = i + 16;
            if (j < text.len and text[j] == '-') {
                var k = j + 1;
                while (k < text.len and isDigit(text[k])) k += 1;
                if (k > j + 1) j = k;
            }
            out.appendSlice(g.a, "STAMP") catch g.die("out of memory");
            i = j;
            continue;
        }
        out.append(g.a, text[i]) catch g.die("out of memory");
        i += 1;
    }
    return out.items;
}

fn isoNorm(g: *G, text: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (i + 20 <= text.len and digits(text, i, 4) and text[i + 4] == '-' and digits(text, i + 5, 2) and text[i + 7] == '-' and digits(text, i + 8, 2) and text[i + 10] == 'T' and digits(text, i + 11, 2) and text[i + 13] == ':' and digits(text, i + 14, 2) and text[i + 16] == ':' and digits(text, i + 17, 2) and text[i + 19] == 'Z') {
            out.appendSlice(g.a, "ISO") catch g.die("out of memory");
            i += 20;
            continue;
        }
        out.append(g.a, text[i]) catch g.die("out of memory");
        i += 1;
    }
    return out.items;
}

fn timeNorm(g: *G, text: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (digits(text, i, 10) and i + 11 < text.len and text[i + 10] == '.' and isDigit(text[i + 11])) {
            var j = i + 11;
            while (j < text.len and isDigit(text[j])) j += 1;
            out.appendSlice(g.a, "TIME") catch g.die("out of memory");
            i = j;
            continue;
        }
        out.append(g.a, text[i]) catch g.die("out of memory");
        i += 1;
    }
    return out.items;
}

fn generationBytes(g: *G, text: []const u8) []u8 {
    const prefix = "generation filesystem has ";
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (std.mem.startsWith(u8, text[i..], prefix)) {
            var j = i + prefix.len;
            const start = j;
            while (j < text.len and isDigit(text[j])) j += 1;
            if (j > start and std.mem.startsWith(u8, text[j..], " bytes")) {
                out.appendSlice(g.a, prefix) catch g.die("out of memory");
                out.appendSlice(g.a, "BYTES") catch g.die("out of memory");
                i = j;
                continue;
            }
        }
        out.append(g.a, text[i]) catch g.die("out of memory");
        i += 1;
    }
    return out.items;
}

fn retiredPath(g: *G, text: []const u8) []u8 {
    const prefix = "retired/STAMP/";
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) out.append(g.a, '\n') catch g.die("out of memory");
        first = false;
        if (std.mem.indexOf(u8, line, prefix)) |at_| {
            var j = at_ + prefix.len;
            while (j < line.len and line[j] != ' ') j += 1;
            out.appendSlice(g.a, line[0 .. at_ + prefix.len]) catch g.die("out of memory");
            out.appendSlice(g.a, "PATH") catch g.die("out of memory");
            out.appendSlice(g.a, line[j..]) catch g.die("out of memory");
        } else out.appendSlice(g.a, line) catch g.die("out of memory");
    }
    return out.items;
}

fn inodeLines(g: *G, text: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) out.append(g.a, '\n') catch g.die("out of memory");
        first = false;
        if (std.mem.startsWith(u8, line, "      ")) {
            var j: usize = 6;
            while (j < line.len and isDigit(line[j])) j += 1;
            const rest = line[j..];
            if (j - 6 >= 5 and (rest.len == 0 or std.mem.eql(u8, rest, ","))) {
                out.appendSlice(g.a, "      INO") catch g.die("out of memory");
                out.appendSlice(g.a, rest) catch g.die("out of memory");
                continue;
            }
        }
        out.appendSlice(g.a, line) catch g.die("out of memory");
    }
    return out.items;
}

fn pidNorm(g: *G, text: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) out.append(g.a, '\n') catch g.die("out of memory");
        first = false;
        var done = false;
        if (std.mem.indexOf(u8, line, "pid ")) |at_| {
            var j = at_ + 4;
            const start = j;
            while (j < line.len and isDigit(line[j])) j += 1;
            if (j > start and std.mem.startsWith(u8, line[j..], " has a file open")) {
                out.appendSlice(g.a, line[0..at_]) catch g.die("out of memory");
                out.appendSlice(g.a, "pid PID") catch g.die("out of memory");
                out.appendSlice(g.a, line[j..]) catch g.die("out of memory");
                done = true;
            }
        }
        if (!done) out.appendSlice(g.a, line) catch g.die("out of memory");
    }
    return out.items;
}

fn groupNorm(g: *G, text: []const u8) []u8 {
    const prefix = " and group ";
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) out.append(g.a, '\n') catch g.die("out of memory");
        first = false;
        var i: usize = 0;
        while (i < line.len) {
            if (std.mem.startsWith(u8, line[i..], prefix)) {
                var j = i + prefix.len;
                const start = j;
                while (j < line.len and isDigit(line[j])) j += 1;
                if (j > start and j < line.len and (line[j] == ',' or line[j] == ';')) {
                    out.appendSlice(g.a, line[i .. i + prefix.len]) catch g.die("out of memory");
                    out.appendSlice(g.a, "GID") catch g.die("out of memory");
                    out.append(g.a, line[j]) catch g.die("out of memory");
                    i = j + 1;
                    continue;
                }
            }
            out.append(g.a, line[i]) catch g.die("out of memory");
            i += 1;
        }
    }
    return out.items;
}

fn isHex(c: u8) bool {
    return isDigit(c) or (c >= 'a' and c <= 'f');
}

fn hashNorm(g: *G, text: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (i + 64 <= text.len) {
            var ok = true;
            for (text[i .. i + 64]) |c| if (!isHex(c)) {
                ok = false;
                break;
            };
            if (ok) {
                out.appendSlice(g.a, "HASH") catch g.die("out of memory");
                i += 64;
                continue;
            }
        }
        out.append(g.a, text[i]) catch g.die("out of memory");
        i += 1;
    }
    return out.items;
}

fn scopeNorm(g: *G, text: []const u8) []u8 {
    const prefix = "eb-staged-rebuild/";
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (std.mem.startsWith(u8, text[i..], prefix) and i + prefix.len + 17 <= text.len) {
            var ok = true;
            for (text[i + prefix.len .. i + prefix.len + 16]) |c| if (!isHex(c)) {
                ok = false;
                break;
            };
            if (ok and text[i + prefix.len + 16] == '/') {
                out.appendSlice(g.a, "eb-staged-rebuild/SCOPE/") catch g.die("out of memory");
                i += prefix.len + 17;
                continue;
            }
        }
        out.append(g.a, text[i]) catch g.die("out of memory");
        i += 1;
    }
    return out.items;
}

fn sandboxObjects(g: *G, text: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    const keys = [_][]const u8{ "\"bwrap\": {", "\"userns_sandbox\": {", "\"user_namespaces\": {" };
    while (i < text.len) {
        var hit = false;
        for (keys) |k| {
            if (std.mem.startsWith(u8, text[i..], k)) {
                var j = i + k.len;
                while (j < text.len and text[j] != '{' and text[j] != '}') j += 1;
                if (j < text.len and text[j] == '}') {
                    out.appendSlice(g.a, k[0 .. k.len - 1]) catch g.die("out of memory");
                    out.appendSlice(g.a, "HOST") catch g.die("out of memory");
                    i = j + 1;
                    hit = true;
                    break;
                }
            }
        }
        if (hit) continue;
        out.append(g.a, text[i]) catch g.die("out of memory");
        i += 1;
    }
    return out.items;
}

fn metricsNorm(g: *G, text: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) out.append(g.a, '\n') catch g.die("out of memory");
        first = false;
        const prefixes = [_][]const u8{ "eb_staged_rebuild_current_generation_age_seconds ", "eb_staged_rebuild_last_gc_timestamp_seconds " };
        var done = false;
        for (prefixes) |p| {
            if (std.mem.startsWith(u8, line, p)) {
                out.appendSlice(g.a, p) catch g.die("out of memory");
                out.appendSlice(g.a, "TIME") catch g.die("out of memory");
                done = true;
                break;
            }
        }
        if (!done) out.appendSlice(g.a, line) catch g.die("out of memory");
    }
    return out.items;
}

fn compare(g: *G, label: []const u8, args: []const []const u8) void {
    var argv: std.ArrayList([]const u8) = .empty;
    argv.append(g.a, g.tool) catch g.die("out of memory");
    argv.appendSlice(g.a, args) catch g.die("out of memory");
    const ran = g.run(argv.items, g.work, g.env);
    const body = g.format("exit {d}\n--- stdout\n{s}--- stderr\n{s}", .{ ran.code, scrub(g, ran.stdout), scrub(g, ran.stderr) });
    settle(g, label, body);
}

fn installDouble(g: *G, dest: []const u8, mode: []const u8) void {
    if (std.fs.path.dirname(dest)) |dir| g.mkdirp(dir);
    g.copy(g.double, dest);
    g.chmod(dest, 0o755);
    const trailer = g.format("\nGOLDEN-MODE:{s}\n", .{mode});
    const z = g.a.dupeSentinel(u8, dest, 0) catch g.die("out of memory");
    const fd = linux.open(z.ptr, .{ .ACCMODE = .WRONLY, .APPEND = true }, 0);
    if (linux.errno(fd) != .SUCCESS) g.die("mode");
    writeAll(@intCast(fd), trailer);
    _ = linux.close(@intCast(fd));
}

fn fixture(g: *G, root: []const u8) void {
    g.mkdirp(g.format("{s}/modules/all/demo", .{root}));
    g.mkdirp(g.format("{s}/software/demo/1/easybuild", .{root}));
    g.mkdirp(g.format("{s}/state/runs/r1", .{root}));
    g.touch(g.format("{s}/software/demo/1/easybuild/demo-1.eb", .{root}));
    g.write(g.format("{s}/modules/all/demo/1.lua", .{root}), "local root = \"software/demo/1\"\n");
    g.mkdirp(g.format("{s}/software/old/.2.0001/sub", .{root}));
    g.mkdirp(g.format("{s}/software/old/2", .{root}));
    g.touch(g.format("{s}/software/old/.2.0001/sub/file", .{root}));
    g.write(g.format("{s}/state/runs/r1/journal.json", .{root}), g.format("{{\"schema\": 2, \"run_id\": \"r1\", \"state\": \"complete\", \"backend\": \"bwrap\", \"modules_plan\": [{{\"rel\": \"old/2\", \"status\": \"published\", \"live_software\": \"{s}/software/old/2\", \"retired\": \"{s}/software/old/.2.0001\", \"published_at\": 1000.5}}]}}\n", .{ root, root }));
    installDouble(g, g.format("{s}/eb", .{root}), "eb");
    installDouble(g, g.format("{s}/ebstack", .{root}), "ebstack");
    installDouble(g, g.format("{s}/keep-logs", .{root}), "keep-logs");
    g.write(g.format("{s}/usage.log", .{root}), "{\"record\":\"x\"}\n");
    g.write(g.format("{s}/ledger.json", .{root}), g.format("{{\"eb_stack\": \"{s}/ebstack\", \"log\": \"{s}/ledger.jsonl\", \"key\": \"{s}/key.pem\", \"head\": \"{s}/head.json\", \"actor\": \"ci\", \"stack\": \"s\", \"target\": \"t\"}}\n", .{ root, root, root, root }));
    g.mkdirp(g.format("{s}/software/real/1/easybuild", .{root}));
    g.mkdirp(g.format("{s}/software/link", .{root}));
    g.mkdirp(g.format("{s}/modules/all/link", .{root}));
    g.symlink("../real/1", g.format("{s}/software/link/1", .{root}));
    g.write(g.format("{s}/modules/all/link/1.lua", .{root}), "local root = \"software/link/1\"\n");
    g.symlink("state", g.format("{s}/statelink", .{root}));
    g.symlink("1.lua", g.format("{s}/modules/all/demo/symlink.lua", .{root}));
    g.write(g.format("{s}/modules/all/demo/noroot.lua", .{root}), "whatis(\"no root\")\n");
    g.mkdirp(g.format("{s}/software/classy/1", .{root}));
    g.mkdirp(g.format("{s}/modules/all/classy", .{root}));
    g.mkdirp(g.format("{s}/modules/tools/classy", .{root}));
    g.mkdirp(g.format("{s}/modules/lib/classy", .{root}));
    g.write(g.format("{s}/modules/all/classy/1.lua", .{root}), "local root = \"software/classy/1\"\n");
    g.symlink(g.format("{s}/modules/all/classy/1.lua", .{root}), g.format("{s}/modules/tools/classy/1.lua", .{root}));
    g.symlink("../../all/classy/1.lua", g.format("{s}/modules/lib/classy/1.lua", .{root}));
    g.mkdirp(g.format("{s}/software/kept/.3.0001", .{root}));
    g.mkdirp(g.format("{s}/software/kept/3", .{root}));
    g.mkdirp(g.format("{s}/modules/all/kept", .{root}));
    g.mkdirp(g.format("{s}/state/runs/r9", .{root}));
    g.symlink(".3.0001", g.format("{s}/software/kept/alias", .{root}));
    g.write(g.format("{s}/modules/all/kept/3.lua", .{root}), g.format("local root = \"{s}/software/kept/alias\"\n", .{root}));
    g.write(g.format("{s}/state/runs/r9/journal.json", .{root}), g.format("{{\"schema\": 2, \"run_id\": \"r9\", \"state\": \"complete\", \"backend\": \"bwrap\", \"modules_plan\": [{{\"rel\": \"kept/3\", \"status\": \"published\", \"live_software\": \"{s}/software/kept/3\", \"retired\": \"{s}/software/kept/.3.0001\", \"live_module\": \"{s}/modules/all/kept/3.lua\", \"published_at\": 1000.5}}]}}\n", .{ root, root, root }));
    installDouble(g, g.format("{s}/prepare-fails", .{root}), "prepare-fails");
    installDouble(g, g.format("{s}/prepare-ok", .{root}), "prepare-ok");
    installDouble(g, g.format("{s}/bin/bwrap", .{root}), "bwrap");
    installDouble(g, g.format("{s}/bin/unshare", .{root}), "unshare");
    for ([_][]const u8{ "alpha", "beta" }) |mod| {
        g.mkdirp(g.format("{s}/software/{s}/1/easybuild", .{ root, mod }));
        g.mkdirp(g.format("{s}/modules/all/{s}", .{ root, mod }));
        g.touch(g.format("{s}/software/{s}/1/easybuild/{s}-1.eb", .{ root, mod, mod }));
        g.write(g.format("{s}/modules/all/{s}/1.lua", .{ root, mod }), g.format("local root = \"software/{s}/1\"\n", .{mod}));
    }
    installDouble(g, g.format("{s}/prepare-barrier-rename", .{root}), "prepare-barrier-rename");
    installDouble(g, g.format("{s}/prepare-barrier-chmod", .{root}), "prepare-barrier-chmod");
    installDouble(g, g.format("{s}/prepare-context", .{root}), "prepare-context");
}

fn lessThan(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.order(u8, x, y) == .lt;
}

fn retireNames(g: *G, root: []const u8) [][]const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    const dir_path = g.format("{s}/state/runs", .{root});
    var dir = Io.Dir.cwd().openDir(g.io, dir_path, .{ .iterate = true }) catch return names.items;
    defer dir.close(g.io);
    var it = dir.iterate();
    while (it.next(g.io) catch null) |entry| {
        if (std.mem.startsWith(u8, entry.name, "retire-")) {
            names.append(g.a, g.a.dupe(u8, entry.name) catch g.die("out of memory")) catch g.die("out of memory");
        }
    }
    std.mem.sort([]const u8, names.items, {}, lessThan);
    return names.items;
}

fn contains(list: []const []const u8, item: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, item)) return true;
    return false;
}

fn sortUnique(g: *G, text: []const u8) []u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    // find ends every record with a newline. The empty tail is not a path.
    const trimmed = std.mem.trimEnd(u8, text, "\n");
    if (trimmed.len == 0) return "";
    var it = std.mem.splitScalar(u8, trimmed, '\n');
    while (it.next()) |line| lines.append(g.a, line) catch g.die("out of memory");
    std.mem.sort([]const u8, lines.items, {}, lessThan);
    var out: std.ArrayList(u8) = .empty;
    var prev: ?[]const u8 = null;
    for (lines.items) |line| {
        if (prev) |p| if (std.mem.eql(u8, p, line)) continue;
        out.appendSlice(g.a, line) catch g.die("out of memory");
        out.append(g.a, '\n') catch g.die("out of memory");
        prev = line;
    }
    return out.items;
}

fn compareAdmin(g: *G, label: []const u8, given: []const []const u8) void {
    const root = g.site;
    const rid = std.mem.trimEnd(u8, g.read(g.format("{s}/.last-retire", .{root})), "\n");
    const before = retireNames(g, root);
    var args: std.ArrayList([]const u8) = .empty;
    for (given) |raw| {
        const a = replaceAll(g.a, raw, "@ROOT@", root);
        if (std.mem.eql(u8, a, "@DOUBLE@")) {
            args.append(g.a, g.double) catch g.die("out of memory");
        } else if (std.mem.eql(u8, a, "@CMD@")) {
            args.append(g.a, g.tool) catch g.die("out of memory");
        } else {
            args.append(g.a, replaceAll(g.a, a, "@RETIRE@", rid)) catch g.die("out of memory");
        }
    }
    var argv: std.ArrayList([]const u8) = .empty;
    if (args.items.len > 0 and std.mem.eql(u8, args.items[0], "env")) {
        argv.appendSlice(g.a, args.items) catch g.die("out of memory");
    } else {
        argv.append(g.a, g.tool) catch g.die("out of memory");
        argv.appendSlice(g.a, args.items) catch g.die("out of memory");
    }
    const ran = g.run(argv.items, root, g.env);
    const after = retireNames(g, root);
    var last: ?[]const u8 = null;
    for (after) |d| {
        if (!contains(before, d)) last = d;
    }
    if (last) |d| g.write(g.format("{s}/.last-retire", .{root}), g.format("{s}\n", .{d}));

    var journals: std.ArrayList(u8) = .empty;
    // std.process.run drops NUL bytes, so find separates the paths with newlines.
    const found = g.run(&.{ "find", root, "-name", "journal.json", "-printf", "%h\n" }, root, g.env);
    var dirs: std.ArrayList([]const u8) = .empty;
    var fit = std.mem.splitScalar(u8, std.mem.trimEnd(u8, found.stdout, "\n"), '\n');
    while (fit.next()) |d| if (d.len > 0) dirs.append(g.a, d) catch g.die("out of memory");
    std.mem.sort([]const u8, dirs.items, {}, lessThan);
    for (dirs.items) |d| journals.appendSlice(g.a, g.read(g.format("{s}/journal.json", .{d}))) catch g.die("out of memory");

    const tree = g.run(&.{ "find", ".", "-not", "-name", ".lock*", "-not", "-name", ".last-retire" }, root, g.env);

    var metrics: std.ArrayList(u8) = .empty;
    const prom = g.run(&.{ "find", root, "-name", "*.prom", "-type", "f", "-print" }, root, g.env);
    var proms: std.ArrayList([]const u8) = .empty;
    var pit = std.mem.splitScalar(u8, std.mem.trimEnd(u8, prom.stdout, "\n"), '\n');
    while (pit.next()) |d| if (d.len > 0) proms.append(g.a, d) catch g.die("out of memory");
    std.mem.sort([]const u8, proms.items, {}, lessThan);
    for (proms.items) |f| {
        const rel = if (std.mem.startsWith(u8, f, root) and f.len > root.len and f[root.len] == '/') f[root.len + 1 ..] else f;
        metrics.appendSlice(g.a, rel) catch g.die("out of memory");
        metrics.append(g.a, '\n') catch g.die("out of memory");
        metrics.appendSlice(g.a, g.read(f)) catch g.die("out of memory");
    }

    const tree_n = sortUnique(g, norm(g, tree.stdout));
    const body = g.format("exit {d}\n--- out\n{s}--- err\n{s}--- journals\n{s}--- metrics\n{s}--- tree\n{s}", .{
        ran.code,
        metricsNorm(g, norm(g, ran.stdout)),
        metricsNorm(g, norm(g, ran.stderr)),
        metricsNorm(g, norm(g, journals.items)),
        metricsNorm(g, norm(g, metrics.items)),
        tree_n,
    });
    settle(g, label, body);
}

fn deviceOf(g: *G, path: []const u8) ?u64 {
    const z = g.a.dupeSentinel(u8, path, 0) catch return null;
    var stx: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, z.ptr, 0, .{ .INO = true, .TYPE = true }, &stx)) != .SUCCESS) return null;
    return (@as(u64, stx.dev_major) << 32) | stx.dev_minor;
}

fn writableDir(g: *G, path: []const u8) bool {
    const z = g.a.dupeSentinel(u8, path, 0) catch return false;
    var stx: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, z.ptr, 0, .{ .TYPE = true }, &stx)) != .SUCCESS) return false;
    if ((stx.mode & linux.S.IFMT) != linux.S.IFDIR) return false;
    return linux.errno(linux.faccessat(linux.AT.FDCWD, z.ptr, linux.W_OK, 0)) == .SUCCESS;
}

fn otherFsBase(g: *G) ?[]const u8 {
    const here = deviceOf(g, g.work) orelse return null;
    const home = g.get("HOME") orelse "";
    for ([_][]const u8{ "/dev/shm", "/var/tmp", "/tmp", home }) |candidate| {
        if (candidate.len == 0 or !writableDir(g, candidate)) continue;
        const there = deviceOf(g, candidate) orelse continue;
        if (there != here) return candidate;
    }
    return null;
}

fn mktemp(g: *G, base: []const u8, prefix: []const u8) []u8 {
    var n: u32 = 0;
    while (n < 1000) : (n += 1) {
        var ts: linux.timespec = undefined;
        _ = linux.clock_gettime(.MONOTONIC, &ts);
        const dir = g.format("{s}/{s}{x}{x}", .{ base, prefix, @as(u64, @intCast(ts.nsec)) ^ (@as(u64, @intCast(linux.getpid())) << 20), n });
        Io.Dir.cwd().createDir(g.io, dir, .default_dir) catch continue;
        return dir;
    }
    g.die("mktemp");
}

fn compareCrossFilesystem(g: *G) void {
    const label = "run refuses a state root on another filesystem before the build";
    const base = otherFsBase(g) orelse {
        say(1, "DIFF {s}: no second filesystem among /dev/shm, /var/tmp, /tmp and HOME\n", .{label});
        g.diffs += 1;
        return;
    };
    const root = g.site;
    const other = mktemp(g, base, "esr-golden.");
    const state = g.format("{s}/state", .{other});
    const argv_file = g.format("{s}/cross-filesystem-argv", .{root});
    g.set("FAKE_EB_ARGV", argv_file);
    const ran = g.run(&.{ g.tool, "run", "--software", g.format("{s}/software", .{root}), "--modules", g.format("{s}/modules", .{root}), "--state-root", state, "--backend", "installpath", "--eb", g.format("{s}/eb", .{root}), "--run-id", "cross-filesystem", "--skip-live-check", "--module", "demo/1", "--", "demo-1.eb" }, g.work, g.env);
    g.unset("FAKE_EB_ARGV");
    var builds: u32 = 0;
    var lines = std.mem.splitScalar(u8, g.read(argv_file), '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "--installpath-software") != null) builds += 1;
    }
    const runs = if (g.exists(g.format("{s}/runs", .{state}))) "yes" else "no";
    const generations = if (g.exists(g.format("{s}/generations", .{state}))) "yes" else "no";
    const out = norm(g, replaceAll(g.a, ran.stdout, other, "@OTHER@"));
    const err = norm(g, replaceAll(g.a, ran.stderr, other, "@OTHER@"));
    const body = g.format("exit {d}\n--- stdout\n{s}--- stderr\n{s}--- state\nbuilds={d} runs={s} generations={s}\n", .{ ran.code, out, err, builds, runs, generations });
    g.remove(other);
    settle(g, label, body);
}

fn jsonString(g: *G, out: *std.ArrayList(u8), s: []const u8) void {
    double.dumpString(g.a, out, s) catch g.die("out of memory");
}

fn pyDump(g: *G, out: *std.ArrayList(u8), v: std.json.Value) void {
    switch (v) {
        .null => out.appendSlice(g.a, "null") catch g.die("out of memory"),
        .bool => |b| out.appendSlice(g.a, if (b) "true" else "false") catch g.die("out of memory"),
        .integer => |n| out.appendSlice(g.a, g.format("{d}", .{n})) catch g.die("out of memory"),
        .float => |f| {
            const t = g.format("{d}", .{f});
            out.appendSlice(g.a, t) catch g.die("out of memory");
            if (std.mem.indexOfAny(u8, t, ".eEn") == null) out.appendSlice(g.a, ".0") catch g.die("out of memory");
        },
        .number_string => |s| out.appendSlice(g.a, s) catch g.die("out of memory"),
        .string => |s| jsonString(g, out, s),
        .array => |arr| {
            out.append(g.a, '[') catch g.die("out of memory");
            for (arr.items, 0..) |item, i| {
                if (i > 0) out.appendSlice(g.a, ", ") catch g.die("out of memory");
                pyDump(g, out, item);
            }
            out.append(g.a, ']') catch g.die("out of memory");
        },
        .object => |obj| {
            out.append(g.a, '{') catch g.die("out of memory");
            var it = obj.iterator();
            var first = true;
            while (it.next()) |e| {
                if (!first) out.appendSlice(g.a, ", ") catch g.die("out of memory");
                first = false;
                jsonString(g, out, e.key_ptr.*);
                out.appendSlice(g.a, ": ") catch g.die("out of memory");
                pyDump(g, out, e.value_ptr.*);
            }
            out.append(g.a, '}') catch g.die("out of memory");
        },
    }
}

fn parseJson(g: *G, text: []const u8) std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, g.a, text, .{}) catch g.die("json");
}

fn dumpJson(g: *G, v: std.json.Value) []u8 {
    var out: std.ArrayList(u8) = .empty;
    pyDump(g, &out, v);
    return out.items;
}

fn ledgerEdit(g: *G, key: []const u8, raw: []const u8) void {
    const path = g.format("{s}/ledger.json", .{g.site});
    var doc = parseJson(g, g.read(path));
    const value = parseJson(g, replaceAll(g.a, raw, "@ROOT@", g.site));
    doc.object.put(g.a, key, value) catch g.die("json");
    g.write(path, dumpJson(g, doc));
}

fn ledgerRestore(g: *G) void {
    g.copy(g.format("{s}/ledger.json.orig", .{g.site}), g.format("{s}/ledger.json", .{g.site}));
}

fn renamePrepared(g: *G, from: []const u8, to: []const u8) void {
    // Run journals live under state/runs, so state/journal/r12.json is absent
    // and the golden files expect the case unchanged.
    const path = g.format("{s}/state/journal/r12.json", .{g.site});
    const text = g.readOr(path) orelse return;
    var doc = std.json.parseFromSliceLeaky(std.json.Value, g.a, text, .{}) catch return;
    if (doc != .object) return;
    const plan = doc.object.getPtr("modules_plan") orelse return;
    if (plan.* != .array or plan.array.items.len == 0 or plan.array.items[0] != .object) return;
    const first = &plan.array.items[0].object;
    const value = first.get(from) orelse return;
    _ = first.orderedRemove(from);
    first.put(g.a, to, value) catch return;
    g.write(path, dumpJson(g, doc));
}

fn shapeType(v: std.json.Value) []const u8 {
    return switch (v) {
        .null => "null",
        .bool => "bool",
        .integer => "int",
        .float => "float",
        .number_string => |s| if (std.mem.indexOfAny(u8, s, ".eE") != null) "float" else "int",
        .string => "str",
        .array => "list",
        .object => "dict",
    };
}

fn shapePaths(g: *G, out: *std.ArrayList(u8), v: std.json.Value, prefix: []const u8) void {
    if (v == .object) {
        var keys: std.ArrayList([]const u8) = .empty;
        var it = v.object.iterator();
        while (it.next()) |e| keys.append(g.a, e.key_ptr.*) catch g.die("out of memory");
        std.mem.sort([]const u8, keys.items, {}, lessThan);
        for (keys.items) |k| shapePaths(g, out, v.object.get(k).?, g.format("{s}.{s}", .{ prefix, k }));
    } else {
        out.appendSlice(g.a, g.format("{s} {s}\n", .{ prefix, shapeType(v) })) catch g.die("out of memory");
    }
}

fn probeShape(g: *G, label: []const u8, args: []const []const u8) void {
    var argv: std.ArrayList([]const u8) = .empty;
    argv.append(g.a, g.tool) catch g.die("out of memory");
    argv.appendSlice(g.a, args) catch g.die("out of memory");
    const ran = g.run(argv.items, g.work, g.env);
    var keys: std.ArrayList(u8) = .empty;
    shapePaths(g, &keys, parseJson(g, ran.stdout), "");
    g.userns_clone = "";
    var lines = std.mem.splitScalar(u8, keys.items, '\n');
    const prefix = ".user_namespaces.unprivileged_userns_clone ";
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, prefix)) g.userns_clone = line[prefix.len..];
    }
    var keys_n = replaceAll(g.a, keys.items, ".user_namespaces.unprivileged_userns_clone int\n", ".user_namespaces.unprivileged_userns_clone int|null\n");
    keys_n = replaceAll(g.a, keys_n, ".user_namespaces.unprivileged_userns_clone null\n", ".user_namespaces.unprivileged_userns_clone int|null\n");
    const body = g.format("exit {d}\n--- keys\n{s}--- stderr\n{s}", .{ ran.code, keys_n, scrub(g, ran.stderr) });
    settle(g, label, body);
}

fn probeLabels(g: *G, text: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) out.append(g.a, '\n') catch g.die("out of memory");
        first = false;
        var j: usize = 0;
        while (j < line.len and (std.ascii.isAlphabetic(line[j]) or line[j] == '_' or line[j] == ' ')) j += 1;
        if (j > 0 and j < line.len and line[j] == ':') {
            out.appendSlice(g.a, line[0..j]) catch g.die("out of memory");
        } else {
            out.appendSlice(g.a, line) catch g.die("out of memory");
        }
    }
    return out.items;
}

fn usernsCloneLine(g: *G, text: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    var clone_marked = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) out.append(g.a, '\n') catch g.die("out of memory");
        first = false;
        if (std.mem.eql(u8, line, "kernel.unprivileged_userns_clone: HOST")) {
            clone_marked = true;
            if (std.mem.eql(u8, g.userns_clone, "int")) {
                out.appendSlice(g.a, "kernel.unprivileged_userns_clone: label|absent") catch g.die("out of memory");
            } else out.appendSlice(g.a, line) catch g.die("out of memory");
        } else if (std.mem.eql(u8, line, "user-namespace sandbox: usable") or std.mem.eql(u8, line, "user-namespace sandbox: not usable")) {
            if (!clone_marked and std.mem.eql(u8, g.userns_clone, "null")) {
                out.appendSlice(g.a, "kernel.unprivileged_userns_clone: label|absent\n") catch g.die("out of memory");
            }
            out.appendSlice(g.a, line) catch g.die("out of memory");
        } else out.appendSlice(g.a, line) catch g.die("out of memory");
    }
    return out.items;
}

fn compareProbeText(g: *G, label: []const u8, args: []const []const u8) void {
    var argv: std.ArrayList([]const u8) = .empty;
    argv.append(g.a, g.tool) catch g.die("out of memory");
    argv.appendSlice(g.a, args) catch g.die("out of memory");
    const ran = g.run(argv.items, g.work, g.env);
    const labels = usernsCloneLine(g, hostfacts(g, probeLabels(g, ran.stdout)));
    const body = g.format("exit {d}\n--- labels\n{s}--- stderr\n{s}", .{ ran.code, labels, scrub(g, ran.stderr) });
    settle(g, label, body);
}

fn versionShape(text: []const u8) bool {
    const prefix = "eb-staged-rebuild ";
    if (!std.mem.startsWith(u8, text, prefix)) return false;
    var i = prefix.len;
    var parts: usize = 0;
    while (parts < 3) : (parts += 1) {
        const start = i;
        while (i < text.len and isDigit(text[i])) i += 1;
        if (i == start) return false;
        if (parts < 2) {
            if (i >= text.len or text[i] != '.') return false;
            i += 1;
        }
    }
    if (i + 2 > text.len or text[i] != ' ' or text[i + 1] != '(') return false;
    return text.len > 0 and text[text.len - 1] == ')';
}

fn zonVersion(g: *G) []const u8 {
    const text = g.read(g.format("{s}/build.zig.zon", .{g.repo}));
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trimStart(u8, line, " ");
        const prefix = ".version = \"";
        if (!std.mem.startsWith(u8, trimmed, prefix)) continue;
        const rest = trimmed[prefix.len..];
        const end = std.mem.indexOfScalar(u8, rest, '"') orelse continue;
        if (end == 0) continue;
        return rest[0..end];
    }
    return "";
}

fn isRoot() bool {
    return linux.geteuid() == 0;
}

fn chmodTree(g: *G, path: []const u8) void {
    _ = g.run(&.{ "chmod", "-R", "u+rwX", path }, g.work, g.env);
}

fn cat(g: *G, parts: []const []const u8) []u8 {
    return std.mem.concat(g.a, u8, parts) catch g.die("out of memory");
}

fn checkVersionShape(g: *G) void {
    const ran = g.run(&.{ g.tool, "--version" }, g.work, g.env);
    const text = std.mem.trimEnd(u8, cat(g, &.{ ran.stdout, ran.stderr }), "\n");
    if (ran.code == 0 and versionShape(text)) {
        say(1, "same --version, the program, its version and its build\n", .{});
    } else {
        say(1, "DIFF --version: '{s}'\n", .{text});
        g.diffs += 1;
    }
}

fn checkZonVersion(g: *G) void {
    const zon = zonVersion(g);
    const ran = g.run(&.{ g.tool, "--version" }, g.work, g.env);
    if (zon.len > 0 and std.mem.indexOf(u8, ran.stdout, zon) != null) {
        say(1, "same version as build.zig.zon\n", .{});
    } else {
        say(1, "DIFF version: build.zig.zon says {s}\n", .{zon});
        g.diffs += 1;
    }
}

fn snapshotCases(g: *G, snap: []const u8) void {
    for ([_][]const u8{ snap, cat(g, &.{ snap, "/top" }), cat(g, &.{ snap, "/filelink" }), cat(g, &.{ snap, "/missing" }) }) |p| {
        const ran = g.run(&.{ g.tool, "__snapshot", p }, g.work, g.env);
        const merged = cat(g, &.{ ran.stdout, ran.stderr });
        settle(g, cat(g, &.{ "snapshot ", std.fs.path.basename(p) }), norm(g, scrub(g, merged)));
    }
}

var holder_child: ?std.process.Child = null;

fn holderStart(g: *G) void {
    const holder = cat(g, &.{ g.work, "/holder" });
    installDouble(g, holder, "holder");
    const argv = [_][]const u8{ holder, cat(g, &.{ g.site, "/software/demo/.1.l2" }), cat(g, &.{ g.site, "/state/generations/l1" }) };
    const child = std.process.spawn(g.io, .{
        .exe = .{ .explicit = .{ .dir = .cwd(), .path = holder } },
        .argv = &argv,
        .environ_map = g.env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .inherit,
    }) catch g.die("holder");
    var buf: [16]u8 = undefined;
    const fd = child.stdout.?.handle;
    _ = linux.read(fd, &buf, buf.len);
    holder_child = child;
}

fn holderRelease(g: *G) void {
    var child = holder_child orelse g.die("holder");
    writeAll(child.stdin.?.handle, "release\n");
    _ = child.wait(g.io) catch g.die("holder");
    holder_child = null;
}

fn dropEbFromPath(g: *G, path_env: []const u8) []u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        if (isExec(g.a, cat(g, &.{ dir, "/eb" }))) continue;
        if (out.items.len > 0) out.append(g.a, ':') catch g.die("out of memory");
        out.appendSlice(g.a, dir) catch g.die("out of memory");
    }
    return out.items;
}

fn toolSource(override: ?[]const u8, emitted: []const u8) []const u8 {
    return override orelse emitted;
}

fn absolute(g: *G, path: []const u8) []const u8 {
    if (std.fs.path.isAbsolute(path)) return path;
    const cwd = std.process.currentPathAlloc(g.io, g.a) catch g.die("cwd");
    return cat(g, &.{ cwd, "/", path });
}

/// The binary records the canonical path of its own executable.
/// A lexical path such as `/repo/./zig-out/...` would not match that text.
fn canonical(g: *G, path: []const u8) []const u8 {
    return Io.Dir.realPathFileAbsoluteAlloc(g.io, path, g.a) catch (g.a.dupe(u8, path) catch g.die("out of memory"));
}

/// The entry point: compare eb-staged-rebuild with the golden files and
/// return the process status.
pub fn main(init: std.process.Init) u8 {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const a = arena_state.allocator();
    const env = init.environ_map;
    var g: G = .{
        .a = a,
        .io = init.io,
        .env = env,
        .work = "",
        .site = "",
        .repo = "",
        .golden = "",
        .tool = "",
        .double = "",
    };
    g.repo = canonical(&g, absolute(&g, g.get("GOLDEN_REPO") orelse build_options.repo_root));
    const tool = toolSource(g.get("TOOL_BIN"), tool_options.tool_path);
    g.tool = canonical(&g, absolute(&g, tool));
    g.set("TOOL_BIN", g.tool);
    for ([_][]const u8{ "LMOD_CMD", "EESSI_CVMFS_REPO", "EESSI_EPREFIX", "MODULEPATH" }) |name| g.unset(name);
    const path_env = dropEbFromPath(&g, g.get("PATH") orelse "");
    g.set("PATH", path_env);
    g.golden = cat(&g, &.{ g.repo, "/tests/golden/golden_cli" });
    g.double = canonical(&g, absolute(&g, g.get("GOLDEN_DOUBLE") orelse build_options.double_path));
    const tmp = g.get("TMPDIR") orelse "/tmp";
    g.work = mktemp(&g, if (tmp.len == 0) "/tmp" else tmp, "esr-golden.");
    g.unset("TMPDIR");
    g.site = cat(&g, &.{ g.work, "/site" });
    g.record = std.mem.eql(u8, g.get("RECORD") orelse "", "1");
    g.set("GOLDEN_REPO", g.repo);
    g.set("GOLDEN_SITE", g.site);
    if (g.get("GOLDEN_PYTHON") == null) {
        g.set("GOLDEN_PYTHON", g.which("python3", g.env) orelse "/usr/bin/python3");
    }
    if (g.get("GOLDEN_UNSHARE") == null) {
        g.set("GOLDEN_UNSHARE", g.which("unshare", g.env) orelse "/usr/bin/unshare");
    }
    const m = cat(&g, &.{ g.work, "/modules" });
    const s = cat(&g, &.{ g.work, "/software" });
    const st = cat(&g, &.{ g.work, "/state" });
    const snap = cat(&g, &.{ g.work, "/snaptree" });
    var bw_words = [_][]const u8{ "env", "" };
    const pr_words = [_][]const u8{ "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--skip-live-check" };
    const vr_words = [_][]const u8{ "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--skip-live-check", "--module", "demo/1" };
    const vx = "{\"elf\": {\"bin/demo\": {\"needed\": [\"libgone.so.1\", \"libdemo.so.1\"], \"runpath\": \"$ORIGIN/../lib\"}, \"lib/libdemo.so.1\": {\"wide\": false, \"machine\": 3}}, \"text\": {\"share/demo.pc\": \"prefix=@ROOT@/build/demo/1\\n\"}, \"links\": {\"lib/libt.so\": \"/tmp/eb-abcd1234/libt.so\"}}";
    g.mkdirp(m);
    g.mkdirp(cat(&g, &.{ s, "/done/1/easybuild" }));
    g.mkdirp(cat(&g, &.{ s, "/stamp/1" }));
    g.mkdirp(cat(&g, &.{ s, "/payload/1" }));
    g.mkdirp(cat(&g, &.{ s, "/empty/1" }));
    g.mkdirp(cat(&g, &.{ s, "/ebdir/1/easybuild/x.eb" }));
    g.touch(cat(&g, &.{ s, "/done/1/easybuild/done-1.eb" }));
    g.touch(cat(&g, &.{ s, "/stamp/1/.eb-staged-rebuild-complete" }));
    g.touch(cat(&g, &.{ s, "/payload/1/PAYLOAD" }));
    g.write(cat(&g, &.{ m, "/lua.lua" }), cat(&g, &.{ "local root = \"", s, "/done/1\"\nsetenv(\"EBROOTDONE\", root)\n" }));
    g.write(cat(&g, &.{ m, "/tcl" }), cat(&g, &.{ "set root ", s, "/stamp/1\n" }));
    g.write(cat(&g, &.{ m, "/tclq" }), cat(&g, &.{ "set root \"", s, "/payload/1\"\n" }));
    g.write(cat(&g, &.{ m, "/empty.lua" }), cat(&g, &.{ "local root = \"", s, "/empty/1\"\n" }));
    g.write(cat(&g, &.{ m, "/ebdir.lua" }), cat(&g, &.{ "local root = \"", s, "/ebdir/1\"\n" }));
    g.write(cat(&g, &.{ m, "/missing.lua" }), cat(&g, &.{ "local root = \"", s, "/missing/1\"\n" }));
    g.write(cat(&g, &.{ m, "/noroot.lua" }), "whatis(\"no root\")\n");
    g.write(cat(&g, &.{ m, "/spread.lua" }), cat(&g, &.{ "local root\n=\n\"", s, "/done/1\"\n" }));
    g.write(cat(&g, &.{ m, "/escaped.lua" }), "local root = \"a\\\"b\\u00e9\"\n");
    g.write(cat(&g, &.{ m, "/utf8.lua" }), "local root = \"/tmp/\xc3\xa9t\xc3\xa9\"\n");
    g.symlink(cat(&g, &.{ m, "/lua.lua" }), cat(&g, &.{ m, "/link.lua" }));
    g.symlink(cat(&g, &.{ s, "/done/1" }), cat(&g, &.{ s, "/linkroot" }));
    g.write(cat(&g, &.{ m, "/linkroot.lua" }), cat(&g, &.{ "local root = \"", s, "/linkroot\"\n" }));
    g.write(cat(&g, &.{ m, "/non-utf8.lua" }), "local root = \"/bad\xc0\xaa\"\n");
    for ([_][]const u8{ "lua.lua", "tcl", "tclq", "empty.lua", "ebdir.lua", "missing.lua", "noroot.lua", "spread.lua", "escaped.lua", "utf8.lua", "non-utf8.lua", "link.lua", "linkroot.lua" }) |f| {
        compare(&g, cat(&g, &.{ "resolve ", f }), &.{ "resolve", cat(&g, &.{ m, "/", f }) });
    }
    compare(&g, "resolve a directory", &.{ "resolve", m });
    compare(&g, "resolve nothing there", &.{ "resolve", cat(&g, &.{ m, "/nope.lua" }) });
    compare(&g, "resolve relative", &.{ "resolve", "modules/lua.lua" });
    compare(&g, "resolve, no argument", &.{"resolve"});
    compare(&g, "resolve, two arguments", &.{ "resolve", "a", "b" });
    compare(&g, "resolve -h", &.{ "resolve", "-h" });
    if (!isRoot()) {
        g.copy(cat(&g, &.{ m, "/lua.lua" }), cat(&g, &.{ m, "/unreadable.lua" }));
        g.chmod(cat(&g, &.{ m, "/unreadable.lua" }), 0o0);
        compare(&g, "resolve an unreadable file", &.{ "resolve", cat(&g, &.{ m, "/unreadable.lua" }) });
        g.remove(cat(&g, &.{ m, "/unreadable.lua" }));
    }
    g.mkdirp(cat(&g, &.{ st, "/runs/r1" }));
    g.mkdirp(cat(&g, &.{ st, "/runs/r2" }));
    g.mkdirp(cat(&g, &.{ st, "/runs/r3" }));
    g.mkdirp(cat(&g, &.{ st, "/runs/r0" }));
    g.write(cat(&g, &.{ st, "/runs/r1/journal.json" }), "{\"schema\": 2, \"run_id\": \"r1\", \"state\": \"done\", \"backend\": \"bwrap\", \"message\": \"all published\",\n \"modules_plan\": [\n  {\"rel\": \"demo/1\", \"status\": \"published\", \"live_software\": \"/sw/demo/1\", \"retired\": \"/sw/demo/.1.old\"},\n  {\"rel\": \"other/2\", \"status\": \"pending\", \"live_software\": \"/sw/other/2\", \"retired\": null}\n ]}\n");
    g.write(cat(&g, &.{ st, "/runs/r2/journal.json" }), "{\"schema\": 2, \"kind\": \"retire\", \"run_id\": \"r2\", \"state\": \"retired\", \"module_path\": \"/m/x/1.lua\", \"software_dir\": \"/sw/x/1\"}\n");
    g.write(cat(&g, &.{ st, "/runs/r3/journal.json" }), "{\"schema\": 4, \"publication\": \"directory-swap\", \"ledger_policy\": {\"mode\": \"x\"}, \"run_id\": \"r3\", \"state\": 7, \"backend\": null, \"modules_plan\": [], \"message\": \"\"}\n");
    g.write(cat(&g, &.{ st, "/runs/r0/journal.json" }), "{\"schema\": 2, \"run_id\": \"r0\", \"state\": \"planned\", \"backend\": \"userns\", \"message\": [\"a\", 1, null, 1.5, true], \"modules_plan\": [{\"rel\": \"z/9\", \"status\": \"built\", \"live_software\": \"/x\", \"retired\": \"/y \xc3\xa9\"}]}\n");
    compare(&g, "status, four journals", &.{ "status", "--state-root", st });
    compare(&g, "status --json, four journals", &.{ "status", "--state-root", st, "--json" });
    compare(&g, "status --json, one run", &.{ "status", "--state-root", st, "--json", "r1" });
    compare(&g, "status r3", &.{ "status", "--state-root", st, "r3" });
    compare(&g, "status, no such run", &.{ "status", "--state-root", st, "r9" });
    compare(&g, "status --json, no such run", &.{ "status", "--state-root", st, "--json", "r9" });
    compare(&g, "status, no runs dir", &.{ "status", "--state-root", cat(&g, &.{ g.work, "/nostate" }) });
    compare(&g, "status --json, no runs dir", &.{ "status", "--state-root", cat(&g, &.{ g.work, "/nostate" }), "--json" });
    compare(&g, "status, abbreviated option", &.{ "status", "--state", st });
    compare(&g, "status, no option", &.{"status"});
    g.mkdirp(cat(&g, &.{ st, "/runs/r4" }));
    g.write(cat(&g, &.{ st, "/runs/r4/journal.json" }), "{\"schema\": 1}\n");
    compare(&g, "status, schema 1", &.{ "status", "--state-root", st });
    g.write(cat(&g, &.{ st, "/runs/r4/journal.json" }), "{\"schema\": 5}\n");
    compare(&g, "status, schema 5", &.{ "status", "--state-root", st });
    g.write(cat(&g, &.{ st, "/runs/r4/journal.json" }), "{\"schema\": 2, \"publication\": \"pointer\"}\n");
    compare(&g, "status, other publication", &.{ "status", "--state-root", st });
    g.write(cat(&g, &.{ st, "/runs/r4/journal.json" }), "{\"schema\": 2, \"modules_plan\": [{\"rel\": \"a\"}]}\n");
    compare(&g, "status, plan without a swap", &.{ "status", "--state-root", st });
    g.write(cat(&g, &.{ st, "/runs/r4/journal.json" }), "[]\n");
    compare(&g, "status, journal array", &.{ "status", "--state-root", st });
    g.write(cat(&g, &.{ st, "/runs/r4/journal.json" }), "{\"schema\": 2, \"modules_plan\": \"entry\"}\n");
    compare(&g, "status, journal plan string", &.{ "status", "--state-root", st });
    g.write(cat(&g, &.{ st, "/runs/r4/journal.json" }), "{\"schema\": 2, \"modules_plan\": [1]}\n");
    compare(&g, "status, journal plan number", &.{ "status", "--state-root", st });
    g.remove(cat(&g, &.{ st, "/runs/r4" }));
    compare(&g, "list, journals without a software root", &.{ "list", "--state-root", st });
    g.mkdirp(cat(&g, &.{ st, "/runs/r5" }));
    g.mkdirp(cat(&g, &.{ g.work, "/sw/demo/1" }));
    g.mkdirp(cat(&g, &.{ g.work, "/sw/demo/.1.r5" }));
    g.mkdirp(cat(&g, &.{ g.work, "/sw/demo/.1.r6" }));
    g.write(cat(&g, &.{ g.work, "/sw/demo/.1.r5/.eb-staged-rebuild-complete" }), "{\"run_id\": \"r5\"}");
    g.write(cat(&g, &.{ g.work, "/sw/demo/.1.r6/.eb-staged-rebuild-complete" }), "{\"run_id\": 5}");
    g.write(cat(&g, &.{ st, "/runs/r5/journal.json" }), cat(&g, &.{ "{\"schema\": 2, \"run_id\": \"r5\", \"state\": \"complete\", \"software\": \"", g.work, "/sw\", \"verify\": {\"result\": \"fail\", \"forced\": 1, \"checks\": {\"elf\": 2, \"references\": true, \"modules\": null, \"access\": \"x\"}},\n \"modules_plan\": [{\"live_software\": \"", g.work, "/sw/demo/1\", \"retired\": \"", g.work, "/sw/demo/.1.r5\", \"published_at\": \"soon\"}, {\"live_software\": \"", g.work, "/sw/demo/1\", \"retired\": \"", g.work, "/sw/demo/.1.r6\"}, {\"live_software\": \"\", \"retired\": \"x\"}]}\n" }));
    compare(&g, "list, odd values", &.{ "list", "--state-root", st });
    g.write(cat(&g, &.{ st, "/runs/r5/journal.json" }), replaceAll(g.a, g.read(cat(&g, &.{ st, "/runs/r5/journal.json" })), "\"published_at\": \"soon\"", "\"published_at\": 1.5e9"));
    compare(&g, "list, a published tree", &.{ "list", "--state-root", st });
    g.remove(cat(&g, &.{ st, "/runs/r5" }));
    compare(&g, "list, no runs dir", &.{ "list", "--state-root", cat(&g, &.{ g.work, "/nostate" }) });
    compare(&g, "list, no option", &.{"list"});
    compare(&g, "list, a positional", &.{ "list", "--state-root", st, "extra" });
    probeShape(&g, "probe --json", &.{ "probe", "--path", cat(&g, &.{ g.work, "/p" }), "--json", "--eb", "missing-eb" });
    compareProbeText(&g, "probe text", &.{ "probe", "--path", cat(&g, &.{ g.work, "/p" }), "--eb", "missing-eb" });
    compare(&g, "probe -h", &.{ "probe", "-h" });
    compare(&g, "probe --path without a value", &.{ "probe", "--path" });
    compare(&g, "top level, nothing", &.{});
    compare(&g, "top level --help", &.{"--help"});
    checkVersionShape(&g);
    for ([_][]const u8{ "run", "resume", "verify", "rollback", "status", "list", "gc", "retire" }) |c| {
        compare(&g, cat(&g, &.{ c, " -h" }), &.{ c, "-h" });
    }
    compare(&g, "verify, nothing", &.{"verify"});
    compare(&g, "verify, two stages", &.{ "verify", "--state-root", "x", "a", "b" });
    checkZonVersion(&g);
    compare(&g, "unknown command", &.{"bogus"});
    compare(&g, "a negative number for a command", &.{"-5"});
    compare(&g, "a dash for a command", &.{"-"});
    compare(&g, "status, a run id that looks like a negative number", &.{ "status", "--state-root", st, "-5" });
    compare(&g, "resume, a lock timeout below 0", &.{ "resume", "--state-root", st, "--lock-timeout", "-5", "r9" });
    compare(&g, "run, a run id with path components", &.{ "run", "--software", "software", "--modules", "modules", "--state-root", "state", "--run-id", "../escaped", "--", "demo-1.eb" });
    compare(&g, "resume, a run id with path components", &.{ "resume", "--state-root", "state", "../escaped" });
    compare(&g, "rollback, a run id with path components", &.{ "rollback", "--state-root", "state", "../escaped" });
    compare(&g, "resume, a lock timeout with a quote", &.{ "resume", "--state-root", st, "--lock-timeout", "a'b", "r9" });
    compare(&g, "gc, a grace period with a quote", &.{ "gc", "--state-root", st, "--grace-hours", "a'b" });
    compare(&g, "a command with a quote", &.{"a'b"});
    compare(&g, "run, a backend with a quote", &.{ "run", "--backend", "a'b", "--", "x.eb" });
    compare(&g, "gc, a value with a quote for a flag", &.{ "gc", "--state-root", st, "--dry-run=a'b" });
    compare(&g, "run, a value with a quote for a flag", &.{ "run", "--dry-run=a'b", "--", "x.eb" });
    fixture(&g, g.site);
    compareCrossFilesystem(&g);
    compareAdmin(&g, "retire --dry-run", &.{ "retire", "--state-root", "@ROOT@/state", "--module-file", "@ROOT@/modules/all/demo/1.lua", "--dry-run" });
    compareAdmin(&g, "retire, --usage-log in use", &.{ "env", "FAKE_KEEP_LOGS_MODE=in-use", "@CMD@", "retire", "--state-root", "@ROOT@/state", "--module-file", "@ROOT@/modules/all/demo/1.lua", "--usage-log", "@ROOT@/usage.log", "--eb-keep-logs", "@ROOT@/keep-logs" });
    compareAdmin(&g, "retire, --usage-log helper failure", &.{ "env", "FAKE_KEEP_LOGS_MODE=error", "@CMD@", "retire", "--state-root", "@ROOT@/state", "--module-file", "@ROOT@/modules/all/demo/1.lua", "--usage-log", "@ROOT@/usage.log", "--eb-keep-logs", "@ROOT@/keep-logs" });
    compareAdmin(&g, "retire", &.{ "retire", "--state-root", "@ROOT@/state", "--module-file", "@ROOT@/modules/all/demo/1.lua", "--reason", "moved" });
    compareAdmin(&g, "retire again", &.{ "retire", "--state-root", "@ROOT@/state", "--module-file", "@ROOT@/modules/all/demo/1.lua" });
    compareAdmin(&g, "status after retire", &.{ "status", "--state-root", "@ROOT@/state" });
    compareAdmin(&g, "gc keeps within grace", &.{ "gc", "--state-root", "@ROOT@/state", "--dry-run" });
    compareAdmin(&g, "gc --json keeps within grace", &.{ "gc", "--state-root", "@ROOT@/state", "--dry-run", "--json" });
    compareAdmin(&g, "gc, --usage-log keeps an in-use tree", &.{ "env", "FAKE_KEEP_LOGS_MODE=in-use", "@CMD@", "gc", "--state-root", "@ROOT@/state", "--grace-hours", "0", "--usage-log", "@ROOT@/usage.log", "--eb-keep-logs", "@ROOT@/keep-logs" });
    compareAdmin(&g, "gc, --usage-log helper failure", &.{ "env", "FAKE_KEEP_LOGS_MODE=error", "@CMD@", "gc", "--state-root", "@ROOT@/state", "--grace-hours", "0", "--usage-log", "@ROOT@/usage.log", "--eb-keep-logs", "@ROOT@/keep-logs" });
    if (!isRoot()) {
        g.chmod(cat(&g, &.{ g.site, "/modules/all/kept" }), 0o0);
        compareAdmin(&g, "gc, an unreadable live module", &.{ "gc", "--state-root", "@ROOT@/state", "--grace-hours", "0" });
        g.chmod(cat(&g, &.{ g.site, "/modules/all/kept" }), 0o755);
    }
    compareAdmin(&g, "gc removes past grace", &.{ "gc", "--state-root", "@ROOT@/state", "--grace-hours", "0" });
    compareAdmin(&g, "gc again", &.{ "gc", "--state-root", "@ROOT@/state", "--grace-hours", "0" });
    g.mkdirp(cat(&g, &.{ g.site, "/gstate/runs/g1" }));
    g.mkdirp(cat(&g, &.{ g.site, "/gstate/runs/g2" }));
    g.mkdirp(cat(&g, &.{ g.site, "/gstate/runs/g3" }));
    g.mkdirp(cat(&g, &.{ g.site, "/gstate/generations/g1/modules/all/gen" }));
    g.mkdirp(cat(&g, &.{ g.site, "/gstate/generations/g2/software/gen/1/lib" }));
    g.mkdirp(cat(&g, &.{ g.site, "/gstate/generations/g3/software/gen" }));
    g.mkdirp(cat(&g, &.{ g.site, "/software/gen/.1.g1" }));
    g.mkdirp(cat(&g, &.{ g.site, "/software/gen/.1.g3" }));
    g.touch(cat(&g, &.{ g.site, "/gstate/generations/g1/modules/all/gen/1.lua" }));
    g.touch(cat(&g, &.{ g.site, "/gstate/generations/g2/software/gen/1/lib/partial.so" }));
    g.write(cat(&g, &.{ g.site, "/gstate/runs/g1/journal.json" }), cat(&g, &.{ "{\"schema\": 2, \"run_id\": \"g1\", \"state\": \"complete\", \"backend\": \"installpath\", \"generation_removed_at\": null, \"modules_plan\": [{\"rel\": \"gen/1\", \"status\": \"published\", \"live_software\": \"", g.site, "/software/gen/1\", \"retired\": \"", g.site, "/software/gen/.1.g1\", \"published_at\": 1000.5}], \"message\": \"\"}\n" }));
    g.write(cat(&g, &.{ g.site, "/gstate/runs/g2/journal.json" }), "{\"schema\": 2, \"run_id\": \"g2\", \"state\": \"failed\", \"backend\": \"installpath\", \"created_at\": 900.5, \"updated_at\": 1000.5, \"generation_removed_at\": null, \"modules_plan\": [], \"message\": \"eb exited 1\"}\n");
    g.write(cat(&g, &.{ g.site, "/gstate/runs/g3/journal.json" }), cat(&g, &.{ "{\"schema\": 2, \"run_id\": \"g3\", \"state\": \"complete\", \"backend\": \"installpath\", \"modules_plan\": [{\"rel\": \"gen/1\", \"status\": \"published\", \"live_software\": \"", g.site, "/software/gen/1\", \"retired\": \"", g.site, "/software/gen/.1.g3\", \"published_at\": 4102444800.5}]}\n" }));
    compareAdmin(&g, "gc --dry-run, generations", &.{ "gc", "--state-root", "@ROOT@/gstate", "--dry-run" });
    compareAdmin(&g, "gc removes a complete run's generation", &.{ "gc", "--state-root", "@ROOT@/gstate" });
    compareAdmin(&g, "gc --include-failed removes a failed build's generation", &.{ "gc", "--state-root", "@ROOT@/gstate", "--include-failed" });
    g.mkdirp(cat(&g, &.{ g.site, "/gstate/runs/g4" }));
    g.mkdirp(cat(&g, &.{ g.site, "/gstate/generations/g4" }));
    g.write(cat(&g, &.{ g.site, "/gstate/runs/g4/journal.json" }), cat(&g, &.{ "{\"schema\": 2, \"run_id\": \"../runs\", \"state\": \"complete\", \"backend\": \"installpath\", \"modules_plan\": [{\"rel\": \"gen/1\", \"status\": \"published\", \"live_software\": \"", g.site, "/software/gen/1\", \"retired\": \"", g.site, "/software/gen/.1.g4\", \"published_at\": 1000.5}]}\n" }));
    compareAdmin(&g, "gc refuses a generation for a run id that is not a plain name", &.{ "gc", "--state-root", "@ROOT@/gstate" });
    g.remove(cat(&g, &.{ g.site, "/gstate" }));
    g.remove(cat(&g, &.{ g.site, "/software/gen" }));
    compareAdmin(&g, "run, a failed build", &.{ "env", "FAKE_EB_FAIL=1", "@CMD@", "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/fstate", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "f1", "--skip-live-check", "--module", "demo/1", "--", "demo-1.eb" });
    compareAdmin(&g, "gc --include-failed removes the failed build's generation", &.{ "gc", "--state-root", "@ROOT@/fstate", "--grace-hours", "0", "--include-failed" });
    compareAdmin(&g, "resume builds the removed generation again", &.{ "env", "FAKE_EB_FAIL=1", "@CMD@", "resume", "--state-root", "@ROOT@/fstate", "f1" });
    g.remove(cat(&g, &.{ g.site, "/fstate" }));
    compareAdmin(&g, "rollback the retire", &.{ "rollback", "--state-root", "@ROOT@/state", "@RETIRE@" });
    compareAdmin(&g, "rollback again", &.{ "rollback", "--state-root", "@ROOT@/state", "@RETIRE@" });
    compareAdmin(&g, "retire --dry-run, class links", &.{ "retire", "--state-root", "@ROOT@/state", "--module-file", "@ROOT@/modules/all/classy/1.lua", "--dry-run" });
    compareAdmin(&g, "retire, class links", &.{ "retire", "--state-root", "@ROOT@/state", "--module-file", "@ROOT@/modules/all/classy/1.lua" });
    g.symlink("/elsewhere/1.lua", cat(&g, &.{ g.site, "/modules/tools/classy/1.lua" }));
    compareAdmin(&g, "rollback over a new class link", &.{ "rollback", "--state-root", "@ROOT@/state", "@RETIRE@" });
    g.remove(cat(&g, &.{ g.site, "/modules/tools/classy/1.lua" }));
    compareAdmin(&g, "rollback the retire with class links", &.{ "rollback", "--state-root", "@ROOT@/state", "@RETIRE@" });
    bw_words[1] = cat(&g, &.{ "PATH=@ROOT@/bin:", path_env });
    {
        var xs: std.ArrayList([]const u8) = .empty;
        xs.appendSlice(g.a, &bw_words) catch g.die("out of memory");
        xs.append(g.a, "FAKE_EB_VERSION=5.4.2") catch g.die("out of memory");
        xs.append(g.a, "@CMD@") catch g.die("out of memory");
        xs.append(g.a, "run") catch g.die("out of memory");
        xs.append(g.a, "--software") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/software") catch g.die("out of memory");
        xs.append(g.a, "--modules") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/modules") catch g.die("out of memory");
        xs.append(g.a, "--state-root") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/state") catch g.die("out of memory");
        xs.append(g.a, "--dry-run") catch g.die("out of memory");
        xs.append(g.a, "--module") catch g.die("out of memory");
        xs.append(g.a, "demo/1") catch g.die("out of memory");
        xs.append(g.a, "--") catch g.die("out of memory");
        xs.append(g.a, "demo-1.eb") catch g.die("out of memory");
        compareAdmin(&g, "run --dry-run, auto", xs.items);
    }
    compareAdmin(&g, "run --dry-run, installpath", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--dry-run", "--module", "demo/1", "--", "demo-1.eb", "--robot", "--prefix", "/x" });
    compareAdmin(&g, "run --dry-run, free-space environment unset", &.{ "env", "-u", "EB_STAGED_REBUILD_MIN_FREE_BYTES", "@CMD@", "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--dry-run", "--module", "demo/1", "--", "demo-1.eb", "--robot", "--prefix", "/x" });
    compareAdmin(&g, "run --dry-run, userns", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "userns", "--dry-run", "--", "demo-1.eb", "-f" });
    compareAdmin(&g, "run, no easyconfig", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--dry-run" });
    compareAdmin(&g, "run, no software", &.{ "run", "--dry-run", "--", "x.eb" });
    compareAdmin(&g, "run, bad backend", &.{ "run", "--backend", "nope", "--", "x.eb" });
    compareAdmin(&g, "run, empty prepare", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--prepare=", "--dry-run", "--", "x.eb" });
    compareAdmin(&g, "run, relative prepare", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--prepare=rel", "--dry-run", "--", "x.eb" });
    compareAdmin(&g, "run, negative --min-free-bytes", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--min-free-bytes=-1", "--", "x.eb" });
    compareAdmin(&g, "run, whitespace-padded negative --min-free-bytes", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--min-free-bytes= -1 ", "--", "x.eb" });
    compareAdmin(&g, "run --dry-run, whitespace-padded --min-free-bytes", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--dry-run", "--min-free-bytes= 4096 ", "--module", "demo/1", "--", "demo-1.eb" });
    compareAdmin(&g, "run --dry-run, maximum u128 --min-free-bytes", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--dry-run", "--min-free-bytes", "340282366920938463463374607431768211455", "--module", "demo/1", "--", "demo-1.eb" });
    compareAdmin(&g, "retire, no module file", &.{ "retire", "--state-root", "@ROOT@/state", "--module-file", "@ROOT@/modules/all/demo/none.lua" });
    compareAdmin(&g, "retire, missing options", &.{"retire"});
    compareAdmin(&g, "gc, bad grace", &.{ "gc", "--state-root", "@ROOT@/state", "--grace-hours", "x" });
    g.norm_hash = true;
    compareAdmin(&g, "run refuses below --min-free-bytes", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/space-state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "space1", "--skip-live-check", "--min-free-bytes", "18446744073709551615", "--module", "demo/1", "--", "demo-1.eb" });
    compareAdmin(&g, "run refuses below --min-free-bytes above u64", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/space64-state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "space65", "--skip-live-check", "--min-free-bytes", "18446744073709551616", "--module", "demo/1", "--", "demo-1.eb" });
    compareAdmin(&g, "run refuses below the environment reserve", &.{ "env", "EB_STAGED_REBUILD_MIN_FREE_BYTES=18446744073709551615", "@CMD@", "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/space-env-state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "space-env", "--skip-live-check", "--module", "demo/1", "--", "demo-1.eb" });
    compareAdmin(&g, "run, installpath", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "r2", "--skip-live-check", "--module", "demo/1", "--", "demo-1.eb" });
    compareAdmin(&g, "gc writes metrics", &.{ "gc", "--state-root", "@ROOT@/state", "--metrics-file", "@ROOT@/metrics.prom" });
    compareAdmin(&g, "gc refuses metrics on a dry run", &.{ "gc", "--state-root", "@ROOT@/state", "--dry-run", "--metrics-file", "@ROOT@/dry.prom" });
    compareAdmin(&g, "gc refuses an empty metrics path", &.{ "gc", "--state-root", "@ROOT@/state", "--metrics-file=" });
    g.write(cat(&g, &.{ g.site, "/metrics-target" }), "unchanged\n");
    g.symlink("metrics-target", cat(&g, &.{ g.site, "/metrics-link.prom" }));
    compareAdmin(&g, "gc refuses a symlinked metrics path", &.{ "gc", "--state-root", "@ROOT@/state", "--metrics-file", "@ROOT@/metrics-link.prom" });
    compareAdmin(&g, "run, installpath, recorded prefix", &.{ "env", "FAKE_EB_RECORD_PREFIX=1", "@CMD@", "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "rp1", "--skip-live-check", "--module", "demo/1", "--", "demo-1.eb" });
    compareAdmin(&g, "status after the run", &.{ "status", "--state-root", "@ROOT@/state", "r2" });
    compareAdmin(&g, "resume a complete run", &.{ "resume", "--state-root", "@ROOT@/state", "r2" });
    compareAdmin(&g, "rollback the run", &.{ "rollback", "--state-root", "@ROOT@/state", "r2" });
    compareAdmin(&g, "rollback the run again", &.{ "rollback", "--state-root", "@ROOT@/state", "r2" });
    compareAdmin(&g, "run, installpath, exchange required", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "r-required", "--skip-live-check", "--require-exchange", "--module", "demo/1", "--", "demo-1.eb" });
    compareAdmin(&g, "rollback the exchange-required run", &.{ "rollback", "--state-root", "@ROOT@/state", "r-required" });
    compareAdmin(&g, "resume a rolled-back run", &.{ "resume", "--state-root", "@ROOT@/state", "r2" });
    compareAdmin(&g, "run, userns", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "userns", "--eb", "@ROOT@/eb", "--run-id", "r4", "--skip-live-check", "--module", "demo/1", "--", "demo-1.eb" });
    compareAdmin(&g, "run, ledger", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "r5", "--skip-live-check", "--ledger-config", "@ROOT@/ledger.json", "--module", "demo/1", "--", "demo-1.eb" });
    compareAdmin(&g, "rollback a run a later run replaced", &.{ "rollback", "--state-root", "@ROOT@/state", "r4" });
    compareAdmin(&g, "status, ledger run", &.{ "status", "--state-root", "@ROOT@/state", "r5" });
    compareAdmin(&g, "resume a complete ledger run", &.{ "resume", "--state-root", "@ROOT@/state", "r5" });
    compareAdmin(&g, "rollback a ledger run", &.{ "rollback", "--state-root", "@ROOT@/state", "r5" });
    compareAdmin(&g, "rollback a ledger run again", &.{ "rollback", "--state-root", "@ROOT@/state", "r5" });
    compareAdmin(&g, "run, wrapped dry-run lines", &.{ "env", "FAKE_EB_WRAP=24", "@CMD@", "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "w1", "--skip-live-check", "--", "demo-1.eb" });
    compareAdmin(&g, "rollback the wrapped run", &.{ "rollback", "--state-root", "@ROOT@/state", "w1" });
    compareAdmin(&g, "run, --robot with installed dependencies", &.{ "env", "FAKE_EB_DEPS=M4/1.4.20,GCCcore/15.2.0", "@CMD@", "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "d1", "--skip-live-check", "--", "demo-1.eb", "--robot" });
    compareAdmin(&g, "rollback the --robot run", &.{ "rollback", "--state-root", "@ROOT@/state", "d1" });
    compareAdmin(&g, "run, --robot with dependencies eb would not build", &.{ "env", "FAKE_EB_DEPS=GCCcore/15.2.0", "FAKE_EB_UNBUILT=M4/1.4.20,zlib/1.3.1", "@CMD@", "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "d2", "--skip-live-check", "--", "demo-1.eb", "--robot" });
    compareAdmin(&g, "rollback the run with unbuilt dependencies", &.{ "rollback", "--state-root", "@ROOT@/state", "d2" });
    compareAdmin(&g, "run, --robot, wrapped extended dry-run lines", &.{ "env", "FAKE_EB_UNBUILT=M4/1.4.20", "FAKE_EB_WRAP=24", "@CMD@", "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "d3", "--skip-live-check", "--", "demo-1.eb", "--robot" });
    compareAdmin(&g, "rollback the wrapped --robot run", &.{ "rollback", "--state-root", "@ROOT@/state", "d3" });
    compareAdmin(&g, "run, --robot with a missing dependency eb would build", &.{ "env", "FAKE_EB_UNBUILT=M4/1.4.20", "FAKE_EB_MISSING=dep/2", "@CMD@", "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "d4", "--skip-live-check", "--", "demo-1.eb", "--robot" });
    compareAdmin(&g, "run, --robot, the extended dry run fails", &.{ "env", "FAKE_EB_UNBUILT=M4/1.4.20", "FAKE_EB_XFAIL=31", "@CMD@", "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "d5", "--skip-live-check", "--", "demo-1.eb", "--robot" });
    compareAdmin(&g, "run, --robot with FORCE_COLOR=0", &.{ "env", "FAKE_EB_RICH=1", "FORCE_COLOR=0", "TERM=xterm-256color", "EASYBUILD_OUTPUT_STYLE=rich", "FAKE_EB_UNBUILT=M4/1.4.20", "FAKE_EB_STYLE=@ROOT@/styles", "@CMD@", "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "c1", "--skip-live-check", "--", "demo-1.eb", "--robot" });
    compareAdmin(&g, "the output style each eb run got", &.{ "env", "cat", "@ROOT@/styles" });
    compareAdmin(&g, "remove the record of output styles", &.{ "env", "rm", "@ROOT@/styles" });
    compareAdmin(&g, "rollback the run with FORCE_COLOR=0", &.{ "rollback", "--state-root", "@ROOT@/state", "c1" });
    compareAdmin(&g, "run, --robot, --output-style=rich with FORCE_COLOR=1", &.{ "env", "FAKE_EB_RICH=1", "FORCE_COLOR=1", "TERM=xterm-256color", "FAKE_EB_UNBUILT=M4/1.4.20", "FAKE_EB_WRAP=24", "@CMD@", "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "c2", "--skip-live-check", "--", "demo-1.eb", "--robot", "--output-style=rich" });
    compareAdmin(&g, "rollback the run with --output-style=rich", &.{ "rollback", "--state-root", "@ROOT@/state", "c2" });
    compareAdmin(&g, "run, --module, --robot with FORCE_COLOR=1 and a missing dependency eb would build", &.{ "env", "FAKE_EB_RICH=1", "FORCE_COLOR=1", "TERM=xterm-256color", "FAKE_EB_MISSING=dep/2", "@CMD@", "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "c3", "--skip-live-check", "--module", "demo/1", "--", "demo-1.eb", "--robot" });
    compareAdmin(&g, "run, MODULEPATH names the live module files", &.{ "env", "MODULEPATH=/elsewhere/modules/all", "FAKE_EB_MODULEPATH=-", "@CMD@", "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "m1", "--skip-live-check", "--module", "demo/1", "--", "demo-1.eb" });
    compareAdmin(&g, "rollback the MODULEPATH run", &.{ "rollback", "--state-root", "@ROOT@/state", "m1" });
    compareAdmin(&g, "run, MODULEPATH with the suffix EasyBuild reads", &.{ "env", "MODULEPATH=/elsewhere/modules/all", "EASYBUILD_SUFFIX_MODULES_PATH=mods", "FAKE_EB_MODULEPATH=-", "@CMD@", "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "m2", "--skip-live-check", "--module", "demo/1", "--", "demo-1.eb", "--suffix-modules-path", "one" });
    compareAdmin(&g, "rollback the run with a modules suffix", &.{ "rollback", "--state-root", "@ROOT@/state", "m2" });
    compareAdmin(&g, "run, relative trees", &.{ "env", "MODULEPATH=/elsewhere/modules/all", "FAKE_EB_MODULEPATH=-", "@CMD@", "run", "--software", "software", "--modules", "modules", "--state-root", "state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "rel1", "--skip-live-check", "--module", "demo/1", "--", "demo-1.eb" });
    compareAdmin(&g, "rollback the run on relative trees from another directory", &.{ "env", "-C", "@ROOT@/state", "@CMD@", "rollback", "--state-root", "@ROOT@/state", "rel1" });
    compareAdmin(&g, "run --dry-run, userns, relative trees", &.{ "run", "--software", "software", "--modules", "modules", "--state-root", "state", "--backend", "userns", "--dry-run", "--", "demo-1.eb" });
    compareAdmin(&g, "run, userns, relative trees", &.{ "env", "FAKE_EB_MODULEPATH=-", "@CMD@", "run", "--software", "software", "--modules", "modules", "--state-root", "state", "--backend", "userns", "--eb", "@ROOT@/eb", "--run-id", "rel2", "--skip-live-check", "--module", "demo/1", "--", "demo-1.eb" });
    compareAdmin(&g, "rollback the userns run on relative trees", &.{ "rollback", "--state-root", "state", "rel2" });
    compareAdmin(&g, "run, the test hook EB_STAGED_REBUILD_FAIL_AT set", &.{ "env", "EB_STAGED_REBUILD_FAIL_AT=build.invoke", "@CMD@", "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "f1", "--skip-live-check", "--module", "demo/1", "--", "demo-1.eb" });
    compareAdmin(&g, "rollback the run with the test hook set", &.{ "rollback", "--state-root", "@ROOT@/state", "f1" });
    compareAdmin(&g, "run, an earlier run", &.{ "env", "FAKE_EB_PAYLOAD=earlier", "@CMD@", "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "o1", "--skip-live-check", "--module", "demo/1", "--", "demo-1.eb" });
    compareAdmin(&g, "run, a later run", &.{ "env", "FAKE_EB_PAYLOAD=later", "@CMD@", "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "o2", "--skip-live-check", "--module", "demo/1", "--", "demo-1.eb" });
    compareAdmin(&g, "rollback the earlier run while the later one is live", &.{ "rollback", "--state-root", "@ROOT@/state", "o1" });
    compareAdmin(&g, "rollback the later run", &.{ "rollback", "--state-root", "@ROOT@/state", "o2" });
    compareAdmin(&g, "move the marker of the earlier run away", &.{ "env", "mv", "@ROOT@/software/demo/1/.eb-staged-rebuild-complete", "@ROOT@/marker" });
    compareAdmin(&g, "rollback, the live tree has no marker of the run", &.{ "rollback", "--state-root", "@ROOT@/state", "o1" });
    compareAdmin(&g, "put the marker back", &.{ "env", "mv", "@ROOT@/marker", "@ROOT@/software/demo/1/.eb-staged-rebuild-complete" });
    compareAdmin(&g, "rollback the earlier run after the later one", &.{ "rollback", "--state-root", "@ROOT@/state", "o1" });
    compareAdmin(&g, "run, a grace period of 0 hours", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "g1", "--skip-live-check", "--grace-hours", "0", "--module", "demo/1", "--", "demo-1.eb" });
    compareAdmin(&g, "gc, the run's grace period", &.{ "gc", "--state-root", "@ROOT@/state", "--dry-run" });
    compareAdmin(&g, "gc, --grace-hours instead of the run's", &.{ "gc", "--state-root", "@ROOT@/state", "--grace-hours", "1", "--dry-run" });
    compareAdmin(&g, "gc, the environment does not replace the run's", &.{ "env", "EB_STAGED_REBUILD_GRACE_HOURS=1", "@CMD@", "gc", "--state-root", "@ROOT@/state", "--dry-run" });
    compareAdmin(&g, "record a grace period below 0", &.{ "env", "@DOUBLE@", "grace-minus" });
    compareAdmin(&g, "gc, a recorded grace period below 0", &.{ "env", "EB_STAGED_REBUILD_GRACE_HOURS=1", "@CMD@", "gc", "--state-root", "@ROOT@/state", "--dry-run" });
    compareAdmin(&g, "gc, --grace-hours below 0", &.{ "gc", "--state-root", "@ROOT@/state", "--grace-hours", "-5", "--dry-run" });
    compareAdmin(&g, "gc, --grace-hours=-5", &.{ "gc", "--state-root", "@ROOT@/state", "--grace-hours=-5", "--dry-run" });
    compareAdmin(&g, "gc, --grace-hours -1e3", &.{ "gc", "--state-root", "@ROOT@/state", "--grace-hours", "-1e3", "--dry-run" });
    compareAdmin(&g, "gc, --grace-hours nan", &.{ "gc", "--state-root", "@ROOT@/state", "--grace-hours", "nan", "--dry-run" });
    compareAdmin(&g, "gc, --grace-hours inf", &.{ "gc", "--state-root", "@ROOT@/state", "--grace-hours", "inf", "--dry-run" });
    compareAdmin(&g, "gc, --grace-hours -inf", &.{ "gc", "--state-root", "@ROOT@/state", "--grace-hours", "-inf", "--dry-run" });
    compareAdmin(&g, "gc, --grace-hours -0", &.{ "gc", "--state-root", "@ROOT@/state", "--grace-hours", "-0", "--dry-run" });
    compareAdmin(&g, "gc, a grace period below 0 in the environment", &.{ "env", "EB_STAGED_REBUILD_GRACE_HOURS=-5", "@CMD@", "gc", "--state-root", "@ROOT@/state", "--dry-run" });
    compareAdmin(&g, "gc, nan in the environment", &.{ "env", "EB_STAGED_REBUILD_GRACE_HOURS=nan", "@CMD@", "gc", "--state-root", "@ROOT@/state", "--dry-run" });
    compareAdmin(&g, "gc, inf and white space in the environment", &.{ "env", "EB_STAGED_REBUILD_GRACE_HOURS= inf\t", "@CMD@", "gc", "--state-root", "@ROOT@/state", "--dry-run" });
    compareAdmin(&g, "gc, a grace period in the environment that is not a number", &.{ "env", "EB_STAGED_REBUILD_GRACE_HOURS=5h", "@CMD@", "gc", "--state-root", "@ROOT@/state", "--dry-run" });
    compareAdmin(&g, "gc, an empty grace period in the environment", &.{ "env", "EB_STAGED_REBUILD_GRACE_HOURS=", "@CMD@", "gc", "--state-root", "@ROOT@/state", "--dry-run" });
    compareAdmin(&g, "gc, a grace period in the environment that needs quoting", &.{ "env", "EB_STAGED_REBUILD_GRACE_HOURS=it's\t", "@CMD@", "gc", "--state-root", "@ROOT@/state", "--dry-run" });
    compareAdmin(&g, "gc, --grace-hours instead of a bad environment", &.{ "env", "EB_STAGED_REBUILD_GRACE_HOURS=-5", "@CMD@", "gc", "--state-root", "@ROOT@/state", "--grace-hours", "1", "--dry-run" });
    compareAdmin(&g, "gc, a bad --lock-timeout before a bad environment", &.{ "env", "EB_STAGED_REBUILD_GRACE_HOURS=-5", "@CMD@", "gc", "--state-root", "@ROOT@/state", "--lock-timeout", "x", "--dry-run" });
    compareAdmin(&g, "gc, --lock-timeout -5", &.{ "gc", "--state-root", "@ROOT@/state", "--lock-timeout", "-5", "--dry-run" });
    compareAdmin(&g, "run, --grace-hours below 0", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--grace-hours", "-5", "--dry-run", "--", "demo-1.eb" });
    compareAdmin(&g, "run, a grace period below 0 in the environment", &.{ "env", "EB_STAGED_REBUILD_GRACE_HOURS=-5", "@CMD@", "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--dry-run", "--", "demo-1.eb" });
    compareAdmin(&g, "run, a grace period in the environment that is not a number", &.{ "env", "EB_STAGED_REBUILD_GRACE_HOURS=abc", "@CMD@", "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--dry-run", "--", "demo-1.eb" });
    compareAdmin(&g, "run, no easyconfig before a bad environment", &.{ "env", "EB_STAGED_REBUILD_GRACE_HOURS=-5", "@CMD@", "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--dry-run" });
    compareAdmin(&g, "run, a free-space reserve below 0 in the environment", &.{ "env", "EB_STAGED_REBUILD_MIN_FREE_BYTES=-1", "@CMD@", "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--dry-run", "--", "demo-1.eb" });
    compareAdmin(&g, "run, a free-space reserve in the environment that is not an integer", &.{ "env", "EB_STAGED_REBUILD_MIN_FREE_BYTES=site-policy", "@CMD@", "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--dry-run", "--", "demo-1.eb" });
    compareAdmin(&g, "run, an empty free-space reserve in the environment", &.{ "env", "EB_STAGED_REBUILD_MIN_FREE_BYTES=", "@CMD@", "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--dry-run", "--", "demo-1.eb" });
    compareAdmin(&g, "run, an environment reserve above the supported range", &.{ "env", "EB_STAGED_REBUILD_MIN_FREE_BYTES=18446744073709551616", "@CMD@", "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--dry-run", "--", "demo-1.eb" });
    compareAdmin(&g, "run, --min-free-bytes instead of a bad environment reserve", &.{ "env", "EB_STAGED_REBUILD_MIN_FREE_BYTES=site-policy", "@CMD@", "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--min-free-bytes", "0", "--dry-run", "--", "demo-1.eb" });
    compareAdmin(&g, "run, no easyconfig before a bad free-space environment reserve", &.{ "env", "EB_STAGED_REBUILD_MIN_FREE_BYTES=-1", "@CMD@", "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--dry-run" });
    compareAdmin(&g, "run --dry-run, whitespace-padded free-space environment", &.{ "env", "EB_STAGED_REBUILD_MIN_FREE_BYTES=\t4096 ", "@CMD@", "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--dry-run", "--module", "demo/1", "--", "demo-1.eb" });
    compareAdmin(&g, "run, whitespace-padded negative free-space environment", &.{ "env", "EB_STAGED_REBUILD_MIN_FREE_BYTES= -1 ", "@CMD@", "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--dry-run", "--", "demo-1.eb" });
    compareAdmin(&g, "run, eb arguments from a negative number on", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--dry-run", "-5", "demo-1.eb" });
    compareAdmin(&g, "rollback the run with a grace period of 0 hours", &.{ "rollback", "--state-root", "@ROOT@/state", "g1" });
    compareAdmin(&g, "run, a grace period of -0 hours", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "g2", "--skip-live-check", "--grace-hours", "-0", "--module", "demo/1", "--", "demo-1.eb" });
    compareAdmin(&g, "rollback the run with a grace period of -0 hours", &.{ "rollback", "--state-root", "@ROOT@/state", "g2" });
    compareAdmin(&g, "run, for the state root from the environment", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "s1", "--skip-live-check", "--module", "demo/1", "--", "demo-1.eb" });
    compareAdmin(&g, "status, the state root from the environment", &.{ "env", "EB_STAGED_REBUILD_STATE_ROOT=@ROOT@/state", "@CMD@", "status", "s1" });
    compareAdmin(&g, "resume, the state root from the environment", &.{ "env", "EB_STAGED_REBUILD_STATE_ROOT=@ROOT@/state", "@CMD@", "resume", "s1" });
    compareAdmin(&g, "verify, the state root from the environment", &.{ "env", "EB_STAGED_REBUILD_STATE_ROOT=@ROOT@/state", "@CMD@", "verify", "s1" });
    compareAdmin(&g, "list, the state root from the environment", &.{ "env", "EB_STAGED_REBUILD_STATE_ROOT=@ROOT@/state", "@CMD@", "list" });
    compareAdmin(&g, "gc, the state root from the environment", &.{ "env", "EB_STAGED_REBUILD_STATE_ROOT=@ROOT@/state", "@CMD@", "gc", "--dry-run" });
    compareAdmin(&g, "retire --dry-run, the state root from the environment", &.{ "env", "EB_STAGED_REBUILD_STATE_ROOT=@ROOT@/state", "@CMD@", "retire", "--module-file", "@ROOT@/modules/all/demo/1.lua", "--dry-run" });
    compareAdmin(&g, "rollback, the state root from the environment", &.{ "env", "EB_STAGED_REBUILD_STATE_ROOT=@ROOT@/state", "@CMD@", "rollback", "s1" });
    compareAdmin(&g, "status, --state-root instead of the environment", &.{ "env", "EB_STAGED_REBUILD_STATE_ROOT=@ROOT@/nostate", "@CMD@", "status", "--state-root", "@ROOT@/state", "s1" });
    compareAdmin(&g, "status, an empty state root in the environment", &.{ "env", "EB_STAGED_REBUILD_STATE_ROOT=", "@CMD@", "status" });
    compareAdmin(&g, "status --help, the state root from the environment", &.{ "env", "EB_STAGED_REBUILD_STATE_ROOT=@ROOT@/state", "@CMD@", "status", "--help" });
    compareAdmin(&g, "status, an unknown option with the state root from the environment", &.{ "env", "EB_STAGED_REBUILD_STATE_ROOT=@ROOT@/state", "@CMD@", "status", "--nope" });
    compareAdmin(&g, "resume --help, the state root from the environment", &.{ "env", "EB_STAGED_REBUILD_STATE_ROOT=@ROOT@/state", "@CMD@", "resume", "--help" });
    compareAdmin(&g, "verify --help, the state root from the environment", &.{ "env", "EB_STAGED_REBUILD_STATE_ROOT=@ROOT@/state", "@CMD@", "verify", "--help" });
    compareAdmin(&g, "list --help, the state root from the environment", &.{ "env", "EB_STAGED_REBUILD_STATE_ROOT=@ROOT@/state", "@CMD@", "list", "--help" });
    compareAdmin(&g, "rollback, no run id with the state root from the environment", &.{ "env", "EB_STAGED_REBUILD_STATE_ROOT=@ROOT@/state", "@CMD@", "rollback" });
    compareAdmin(&g, "gc, bad grace with the state root from the environment", &.{ "env", "EB_STAGED_REBUILD_STATE_ROOT=@ROOT@/state", "@CMD@", "gc", "--grace-hours", "x" });
    compareAdmin(&g, "retire, no module file with the state root from the environment", &.{ "env", "EB_STAGED_REBUILD_STATE_ROOT=@ROOT@/state", "@CMD@", "retire" });
    compareAdmin(&g, "put a file where an installation would be", &.{ "env", "touch", "@ROOT@/software/demo/file" });
    compareAdmin(&g, "run, --module names a file", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "n2", "--skip-live-check", "--module", "demo/file", "--", "demo-1.eb" });
    compareAdmin(&g, "remove the file", &.{ "env", "rm", "@ROOT@/software/demo/file" });
    g.write(cat(&g, &.{ g.site, "/plan" }), "fail-before\n");
    g.set("FAKE_LEDGER_PLAN_NAME", "plan");
    compareAdmin(&g, "run, ledger append fails", &.{ "env", "FAKE_LEDGER_PLAN=@ROOT@/plan", "@CMD@", "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "r6", "--skip-live-check", "--ledger-config", "@ROOT@/ledger.json", "--module", "demo/1", "--", "demo-1.eb" });
    compareAdmin(&g, "resume delivers the record", &.{ "resume", "--state-root", "@ROOT@/state", "r6" });
    compareAdmin(&g, "ledger records so far", &.{ "env", "cat", "@ROOT@/ledger.jsonl" });
    g.copy(cat(&g, &.{ g.site, "/ledger.json" }), cat(&g, &.{ g.site, "/ledger.json.orig" }));
    g.write(cat(&g, &.{ g.site, "/plan3" }), "fail-before\n");
    compareAdmin(&g, "run, ledger append fails again", &.{ "env", "FAKE_LEDGER_PLAN=@ROOT@/plan3", "@CMD@", "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "r14", "--skip-live-check", "--ledger-config", "@ROOT@/ledger.json", "--module", "demo/1", "--", "demo-1.eb" });
    ledgerEdit(&g, "required", "false");
    compareAdmin(&g, "resume after the ledger became optional", &.{ "resume", "--state-root", "@ROOT@/state", "r14" });
    ledgerRestore(&g);
    ledgerEdit(&g, "actor", "\"other\"");
    compareAdmin(&g, "resume after the ledger actor changed", &.{ "resume", "--state-root", "@ROOT@/state", "r14" });
    ledgerRestore(&g);
    compareAdmin(&g, "resume after the policy is restored", &.{ "resume", "--state-root", "@ROOT@/state", "r14" });
    ledgerEdit(&g, "log", "\"@ROOT@/redirected.jsonl\"");
    compareAdmin(&g, "resume a completed run with its ledger redirected", &.{ "resume", "--state-root", "@ROOT@/state", "r14" });
    ledgerRestore(&g);
    compareAdmin(&g, "run, the build changes the ledger policy", &.{ "env", "FAKE_EB_LEDGER_EDIT=@ROOT@/ledger.json", "@CMD@", "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "r15", "--skip-live-check", "--ledger-config", "@ROOT@/ledger.json", "--module", "demo/1", "--", "demo-1.eb" });
    ledgerRestore(&g);
    compareAdmin(&g, "ledger records after the policy cases", &.{ "env", "cat", "@ROOT@/ledger.jsonl" });
    g.write(cat(&g, &.{ g.site, "/plan4" }), "fail-before\n");
    g.write(cat(&g, &.{ g.site, "/plan5" }), "fail-before\nfail-before\n");
    g.write(cat(&g, &.{ g.site, "/plan6" }), "ok\nfail-before\n");
    compareAdmin(&g, "run, a ledger run to roll back", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "r16", "--skip-live-check", "--ledger-config", "@ROOT@/ledger.json", "--module", "demo/1", "--", "demo-1.eb" });
    compareAdmin(&g, "rollback, the ledger refuses the correction", &.{ "env", "FAKE_LEDGER_PLAN=@ROOT@/plan4", "@CMD@", "rollback", "--state-root", "@ROOT@/state", "r16" });
    compareAdmin(&g, "rollback again delivers the correction", &.{ "rollback", "--state-root", "@ROOT@/state", "r16" });
    ledgerEdit(&g, "required", "false");
    compareAdmin(&g, "run, an optional ledger", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "r17", "--skip-live-check", "--ledger-config", "@ROOT@/ledger.json", "--module", "demo/1", "--", "demo-1.eb" });
    compareAdmin(&g, "rollback, the correction records wait", &.{ "env", "FAKE_LEDGER_PLAN=@ROOT@/plan5", "@CMD@", "rollback", "--state-root", "@ROOT@/state", "r17" });
    compareAdmin(&g, "rollback again delivers the waiting records", &.{ "rollback", "--state-root", "@ROOT@/state", "r17" });
    ledgerRestore(&g);
    compareAdmin(&g, "run, the finished record waits", &.{ "env", "FAKE_LEDGER_PLAN=@ROOT@/plan6", "@CMD@", "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "r18", "--skip-live-check", "--ledger-config", "@ROOT@/ledger.json", "--module", "demo/1", "--", "demo-1.eb" });
    compareAdmin(&g, "resume delivers the finished record", &.{ "resume", "--state-root", "@ROOT@/state", "r18" });
    compareAdmin(&g, "rollback the run whose finished record waited", &.{ "rollback", "--state-root", "@ROOT@/state", "r18" });
    compareAdmin(&g, "ledger records after the rollback cases", &.{ "env", "cat", "@ROOT@/ledger.jsonl" });
    compareAdmin(&g, "run --verify, ledger, a stage that fails verify", &.{ "env", "FAKE_EB_EXTRA={\"elf\": {\"bin/demo\": {\"needed\": [\"libgone.so.1\"], \"runpath\": \"$ORIGIN/../lib\"}}}", "@CMD@", "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "f1", "--skip-live-check", "--verify", "--ledger-config", "@ROOT@/ledger.json", "--module", "demo/1", "--", "demo-1.eb" });
    compareAdmin(&g, "resume it with --force, ledger", &.{ "resume", "--state-root", "@ROOT@/state", "--force", "f1" });
    compareAdmin(&g, "rollback the forced ledger run", &.{ "rollback", "--state-root", "@ROOT@/state", "f1" });
    compareAdmin(&g, "ledger records after the forced run", &.{ "env", "cat", "@ROOT@/ledger.jsonl" });
    g.mkdirp(cat(&g, &.{ g.site, "/state/runs/foreign" }));
    g.write(cat(&g, &.{ g.site, "/state/runs/foreign/journal.json" }), cat(&g, &.{ "{\"schema\": 3, \"publication\": \"generation-pointer\", \"kind\": \"publish\", \"run_id\": \"foreign\", \"state\": \"built\", \"software\": \"", g.site, "/software\", \"modules\": \"", g.site, "/modules\", \"state_root\": \"", g.site, "/state\", \"modules_plan\": [{\"rel\": \"all/demo/1.lua\", \"generation\": \"", g.site, "/hidden-generation\", \"live_module\": \"", g.site, "/modules/all/demo/1.lua\"}], \"ledger_policy\": {\"actor\": \"x\"}}\n" }));
    compareAdmin(&g, "resume a generation-pointer record", &.{ "resume", "--state-root", "@ROOT@/state", "foreign" });
    compareAdmin(&g, "status of a generation-pointer record", &.{ "status", "--state-root", "@ROOT@/state", "foreign" });
    g.remove(cat(&g, &.{ g.site, "/state/runs/foreign" }));
    compareAdmin(&g, "run, eb fails", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "/bin/false", "--run-id", "r3", "--skip-live-check", "--module", "demo/1", "--", "demo-1.eb" });
    bw_words[1] = cat(&g, &.{ "PATH=@ROOT@/bin:", path_env });
    {
        var xs: std.ArrayList([]const u8) = .empty;
        xs.appendSlice(g.a, &bw_words) catch g.die("out of memory");
        xs.append(g.a, "FAKE_EB_VERSION=5.4.2") catch g.die("out of memory");
        xs.append(g.a, "@CMD@") catch g.die("out of memory");
        xs.append(g.a, "run") catch g.die("out of memory");
        xs.append(g.a, "--software") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/software") catch g.die("out of memory");
        xs.append(g.a, "--modules") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/modules") catch g.die("out of memory");
        xs.append(g.a, "--state-root") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/state") catch g.die("out of memory");
        xs.append(g.a, "--backend") catch g.die("out of memory");
        xs.append(g.a, "bwrap") catch g.die("out of memory");
        xs.append(g.a, "--eb") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/eb") catch g.die("out of memory");
        xs.append(g.a, "--run-id") catch g.die("out of memory");
        xs.append(g.a, "b1") catch g.die("out of memory");
        xs.append(g.a, "--skip-live-check") catch g.die("out of memory");
        xs.append(g.a, "--module") catch g.die("out of memory");
        xs.append(g.a, "demo/1") catch g.die("out of memory");
        xs.append(g.a, "--") catch g.die("out of memory");
        xs.append(g.a, "demo-1.eb") catch g.die("out of memory");
        compareAdmin(&g, "run, bwrap", xs.items);
    }
    {
        var xs: std.ArrayList([]const u8) = .empty;
        xs.appendSlice(g.a, &bw_words) catch g.die("out of memory");
        xs.append(g.a, "FAKE_EB_VERSION=5.3.1") catch g.die("out of memory");
        xs.append(g.a, "FAKE_EB_KEYS=legacy") catch g.die("out of memory");
        xs.append(g.a, "@CMD@") catch g.die("out of memory");
        xs.append(g.a, "run") catch g.die("out of memory");
        xs.append(g.a, "--software") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/software") catch g.die("out of memory");
        xs.append(g.a, "--modules") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/modules") catch g.die("out of memory");
        xs.append(g.a, "--state-root") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/state") catch g.die("out of memory");
        xs.append(g.a, "--backend") catch g.die("out of memory");
        xs.append(g.a, "bwrap") catch g.die("out of memory");
        xs.append(g.a, "--eb") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/eb") catch g.die("out of memory");
        xs.append(g.a, "--run-id") catch g.die("out of memory");
        xs.append(g.a, "b2") catch g.die("out of memory");
        xs.append(g.a, "--skip-live-check") catch g.die("out of memory");
        xs.append(g.a, "--module") catch g.die("out of memory");
        xs.append(g.a, "demo/1") catch g.die("out of memory");
        xs.append(g.a, "--") catch g.die("out of memory");
        xs.append(g.a, "demo-1.eb") catch g.die("out of memory");
        compareAdmin(&g, "run, bwrap, 5.3 layout without stage keys", xs.items);
    }
    {
        var xs: std.ArrayList([]const u8) = .empty;
        xs.appendSlice(g.a, &bw_words) catch g.die("out of memory");
        xs.append(g.a, "FAKE_EB_VERSION=5.5.0") catch g.die("out of memory");
        xs.append(g.a, "FAKE_EB_KEYS=legacy") catch g.die("out of memory");
        xs.append(g.a, "@CMD@") catch g.die("out of memory");
        xs.append(g.a, "run") catch g.die("out of memory");
        xs.append(g.a, "--software") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/software") catch g.die("out of memory");
        xs.append(g.a, "--modules") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/modules") catch g.die("out of memory");
        xs.append(g.a, "--state-root") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/state") catch g.die("out of memory");
        xs.append(g.a, "--backend") catch g.die("out of memory");
        xs.append(g.a, "bwrap") catch g.die("out of memory");
        xs.append(g.a, "--eb") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/eb") catch g.die("out of memory");
        xs.append(g.a, "--run-id") catch g.die("out of memory");
        xs.append(g.a, "b3") catch g.die("out of memory");
        xs.append(g.a, "--skip-live-check") catch g.die("out of memory");
        xs.append(g.a, "--module") catch g.die("out of memory");
        xs.append(g.a, "demo/1") catch g.die("out of memory");
        xs.append(g.a, "--") catch g.die("out of memory");
        xs.append(g.a, "demo-1.eb") catch g.die("out of memory");
        compareAdmin(&g, "run, bwrap, unknown release without stage keys", xs.items);
    }
    {
        var xs: std.ArrayList([]const u8) = .empty;
        xs.appendSlice(g.a, &bw_words) catch g.die("out of memory");
        xs.append(g.a, "FAKE_EB_VERSION=5.4.1") catch g.die("out of memory");
        xs.append(g.a, "FAKE_EB_KEYS=legacy") catch g.die("out of memory");
        xs.append(g.a, "@CMD@") catch g.die("out of memory");
        xs.append(g.a, "run") catch g.die("out of memory");
        xs.append(g.a, "--software") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/software") catch g.die("out of memory");
        xs.append(g.a, "--modules") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/modules") catch g.die("out of memory");
        xs.append(g.a, "--state-root") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/state") catch g.die("out of memory");
        xs.append(g.a, "--backend") catch g.die("out of memory");
        xs.append(g.a, "bwrap") catch g.die("out of memory");
        xs.append(g.a, "--eb") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/eb") catch g.die("out of memory");
        xs.append(g.a, "--run-id") catch g.die("out of memory");
        xs.append(g.a, "b7") catch g.die("out of memory");
        xs.append(g.a, "--skip-live-check") catch g.die("out of memory");
        xs.append(g.a, "--module") catch g.die("out of memory");
        xs.append(g.a, "demo/1") catch g.die("out of memory");
        xs.append(g.a, "--") catch g.die("out of memory");
        xs.append(g.a, "demo-1.eb") catch g.die("out of memory");
        compareAdmin(&g, "run, bwrap, 5.4.1 without stage keys", xs.items);
    }
    {
        var xs: std.ArrayList([]const u8) = .empty;
        xs.appendSlice(g.a, &bw_words) catch g.die("out of memory");
        xs.append(g.a, "FAKE_EB_VERSION=5.4.2") catch g.die("out of memory");
        xs.append(g.a, "FAKE_EB_UNBUILT=M4/1.4.20,zlib/1.3.1") catch g.die("out of memory");
        xs.append(g.a, "@CMD@") catch g.die("out of memory");
        xs.append(g.a, "run") catch g.die("out of memory");
        xs.append(g.a, "--software") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/software") catch g.die("out of memory");
        xs.append(g.a, "--modules") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/modules") catch g.die("out of memory");
        xs.append(g.a, "--state-root") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/state") catch g.die("out of memory");
        xs.append(g.a, "--backend") catch g.die("out of memory");
        xs.append(g.a, "bwrap") catch g.die("out of memory");
        xs.append(g.a, "--eb") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/eb") catch g.die("out of memory");
        xs.append(g.a, "--run-id") catch g.die("out of memory");
        xs.append(g.a, "b9") catch g.die("out of memory");
        xs.append(g.a, "--skip-live-check") catch g.die("out of memory");
        xs.append(g.a, "--") catch g.die("out of memory");
        xs.append(g.a, "demo-1.eb") catch g.die("out of memory");
        xs.append(g.a, "--robot") catch g.die("out of memory");
        compareAdmin(&g, "run, bwrap, --robot leaves no mount point behind", xs.items);
    }
    {
        var xs: std.ArrayList([]const u8) = .empty;
        xs.appendSlice(g.a, &bw_words) catch g.die("out of memory");
        xs.append(g.a, "FAKE_EB_VERSION=5.4.2") catch g.die("out of memory");
        xs.append(g.a, "FAKE_EB_OVERLAY=1") catch g.die("out of memory");
        xs.append(g.a, "@CMD@") catch g.die("out of memory");
        xs.append(g.a, "run") catch g.die("out of memory");
        xs.append(g.a, "--software") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/software") catch g.die("out of memory");
        xs.append(g.a, "--modules") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/modules") catch g.die("out of memory");
        xs.append(g.a, "--state-root") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/state") catch g.die("out of memory");
        xs.append(g.a, "--backend") catch g.die("out of memory");
        xs.append(g.a, "bwrap") catch g.die("out of memory");
        xs.append(g.a, "--eb") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/eb") catch g.die("out of memory");
        xs.append(g.a, "--run-id") catch g.die("out of memory");
        xs.append(g.a, "b4") catch g.die("out of memory");
        xs.append(g.a, "--skip-live-check") catch g.die("out of memory");
        xs.append(g.a, "--module") catch g.die("out of memory");
        xs.append(g.a, "demo/1") catch g.die("out of memory");
        xs.append(g.a, "--") catch g.die("out of memory");
        xs.append(g.a, "demo-1.eb") catch g.die("out of memory");
        compareAdmin(&g, "run, bwrap, overlay", xs.items);
    }
    {
        var xs: std.ArrayList([]const u8) = .empty;
        xs.appendSlice(g.a, &bw_words) catch g.die("out of memory");
        xs.append(g.a, "FAKE_EB_VERSION=5.4.2") catch g.die("out of memory");
        xs.append(g.a, "FAKE_BWRAP_FAIL=1") catch g.die("out of memory");
        xs.append(g.a, "@CMD@") catch g.die("out of memory");
        xs.append(g.a, "run") catch g.die("out of memory");
        xs.append(g.a, "--software") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/software") catch g.die("out of memory");
        xs.append(g.a, "--modules") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/modules") catch g.die("out of memory");
        xs.append(g.a, "--state-root") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/state") catch g.die("out of memory");
        xs.append(g.a, "--backend") catch g.die("out of memory");
        xs.append(g.a, "bwrap") catch g.die("out of memory");
        xs.append(g.a, "--eb") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/eb") catch g.die("out of memory");
        xs.append(g.a, "--run-id") catch g.die("out of memory");
        xs.append(g.a, "b5") catch g.die("out of memory");
        xs.append(g.a, "--skip-live-check") catch g.die("out of memory");
        xs.append(g.a, "--module") catch g.die("out of memory");
        xs.append(g.a, "demo/1") catch g.die("out of memory");
        xs.append(g.a, "--") catch g.die("out of memory");
        xs.append(g.a, "demo-1.eb") catch g.die("out of memory");
        compareAdmin(&g, "run, bwrap probe fails", xs.items);
    }
    {
        var xs: std.ArrayList([]const u8) = .empty;
        xs.appendSlice(g.a, &bw_words) catch g.die("out of memory");
        xs.append(g.a, "FAKE_EB_VERSION=5.4.2") catch g.die("out of memory");
        xs.append(g.a, "@CMD@") catch g.die("out of memory");
        xs.append(g.a, "run") catch g.die("out of memory");
        xs.append(g.a, "--software") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/software") catch g.die("out of memory");
        xs.append(g.a, "--modules") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/modules") catch g.die("out of memory");
        xs.append(g.a, "--state-root") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/state") catch g.die("out of memory");
        xs.append(g.a, "--backend") catch g.die("out of memory");
        xs.append(g.a, "auto") catch g.die("out of memory");
        xs.append(g.a, "--eb") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/eb") catch g.die("out of memory");
        xs.append(g.a, "--run-id") catch g.die("out of memory");
        xs.append(g.a, "b6") catch g.die("out of memory");
        xs.append(g.a, "--skip-live-check") catch g.die("out of memory");
        xs.append(g.a, "--module") catch g.die("out of memory");
        xs.append(g.a, "demo/1") catch g.die("out of memory");
        xs.append(g.a, "--") catch g.die("out of memory");
        xs.append(g.a, "demo-1.eb") catch g.die("out of memory");
        compareAdmin(&g, "run, auto prefers bwrap", xs.items);
    }
    {
        var xs: std.ArrayList([]const u8) = .empty;
        xs.appendSlice(g.a, &bw_words) catch g.die("out of memory");
        xs.append(g.a, "FAKE_EB_VERSION=5.4.2") catch g.die("out of memory");
        xs.append(g.a, "FAKE_BWRAP_FAIL=1") catch g.die("out of memory");
        xs.append(g.a, "@CMD@") catch g.die("out of memory");
        xs.append(g.a, "run") catch g.die("out of memory");
        xs.append(g.a, "--software") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/software") catch g.die("out of memory");
        xs.append(g.a, "--modules") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/modules") catch g.die("out of memory");
        xs.append(g.a, "--state-root") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/state") catch g.die("out of memory");
        xs.append(g.a, "--backend") catch g.die("out of memory");
        xs.append(g.a, "auto") catch g.die("out of memory");
        xs.append(g.a, "--eb") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/eb") catch g.die("out of memory");
        xs.append(g.a, "--dry-run") catch g.die("out of memory");
        xs.append(g.a, "--module") catch g.die("out of memory");
        xs.append(g.a, "demo/1") catch g.die("out of memory");
        xs.append(g.a, "--") catch g.die("out of memory");
        xs.append(g.a, "demo-1.eb") catch g.die("out of memory");
        compareAdmin(&g, "run --dry-run, auto when bwrap fails", xs.items);
    }
    {
        var xs: std.ArrayList([]const u8) = .empty;
        xs.appendSlice(g.a, &bw_words) catch g.die("out of memory");
        xs.append(g.a, "FAKE_EB_VERSION=5.4.2") catch g.die("out of memory");
        xs.append(g.a, "FAKE_BWRAP_FAIL=1") catch g.die("out of memory");
        xs.append(g.a, "FAKE_UNSHARE_FAIL=1") catch g.die("out of memory");
        xs.append(g.a, "@CMD@") catch g.die("out of memory");
        xs.append(g.a, "run") catch g.die("out of memory");
        xs.append(g.a, "--software") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/software") catch g.die("out of memory");
        xs.append(g.a, "--modules") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/modules") catch g.die("out of memory");
        xs.append(g.a, "--state-root") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/state") catch g.die("out of memory");
        xs.append(g.a, "--backend") catch g.die("out of memory");
        xs.append(g.a, "auto") catch g.die("out of memory");
        xs.append(g.a, "--eb") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/eb") catch g.die("out of memory");
        xs.append(g.a, "--run-id") catch g.die("out of memory");
        xs.append(g.a, "b8") catch g.die("out of memory");
        xs.append(g.a, "--skip-live-check") catch g.die("out of memory");
        xs.append(g.a, "--module") catch g.die("out of memory");
        xs.append(g.a, "demo/1") catch g.die("out of memory");
        xs.append(g.a, "--") catch g.die("out of memory");
        xs.append(g.a, "demo-1.eb") catch g.die("out of memory");
        compareAdmin(&g, "run, auto with no sandbox uses installpath", xs.items);
    }
    for ([_][]const u8{ "5.3.0", "5.3.1", "5.4.0", "5.4.1", "5.4.2", "5.5.0" }) |v| {
        {
            var xs: std.ArrayList([]const u8) = .empty;
            xs.appendSlice(g.a, &bw_words) catch g.die("out of memory");
            xs.append(g.a, cat(&g, &.{ "FAKE_EB_VERSION=", v })) catch g.die("out of memory");
            xs.append(g.a, "@CMD@") catch g.die("out of memory");
            xs.append(g.a, "probe") catch g.die("out of memory");
            xs.append(g.a, "--path") catch g.die("out of memory");
            xs.append(g.a, "@ROOT@/state") catch g.die("out of memory");
            xs.append(g.a, "--json") catch g.die("out of memory");
            xs.append(g.a, "--eb") catch g.die("out of memory");
            xs.append(g.a, "@ROOT@/eb") catch g.die("out of memory");
            compareAdmin(&g, cat(&g, &.{ "probe, EasyBuild ", v, " stage keys" }), xs.items);
        }
    }
    compareAdmin(&g, "gc, retire, gc and keeps", &.{ "gc", "--state-root", "@ROOT@/state", "--dry-run" });
    compareAdmin(&g, "retire --dry-run, a directory", &.{ "retire", "--state-root", "@ROOT@/state", "--module-file", "@ROOT@/modules/all/demo", "--dry-run" });
    compareAdmin(&g, "retire, a directory", &.{ "retire", "--state-root", "@ROOT@/state", "--module-file", "@ROOT@/modules/all/demo" });
    compareAdmin(&g, "retire, a symlinked module file", &.{ "retire", "--state-root", "@ROOT@/state", "--module-file", "@ROOT@/modules/all/demo/symlink.lua" });
    compareAdmin(&g, "retire, no root assignment", &.{ "retire", "--state-root", "@ROOT@/state", "--module-file", "@ROOT@/modules/all/demo/noroot.lua" });
    compareAdmin(&g, "resume a retire record", &.{ "resume", "--state-root", "@ROOT@/state", "@RETIRE@" });
    compareAdmin(&g, "retire after a rollback", &.{ "retire", "--state-root", "@ROOT@/state", "--module-file", "@ROOT@/modules/all/demo/1.lua" });
    g.write(cat(&g, &.{ g.site, "/modules/all/demo/1.lua" }), "local root = \"software/demo/1\"\n-- rewritten\n");
    compareAdmin(&g, "rollback over a new module file", &.{ "rollback", "--state-root", "@ROOT@/state", "@RETIRE@" });
    g.remove(cat(&g, &.{ g.site, "/modules/all/demo/1.lua" }));
    compareAdmin(&g, "rollback after the new file is gone", &.{ "rollback", "--state-root", "@ROOT@/state", "@RETIRE@" });
    compareAdmin(&g, "gc after the retire is rolled back", &.{ "gc", "--state-root", "@ROOT@/state", "--grace-hours", "0" });
    g.copy(cat(&g, &.{ g.site, "/modules/all/demo/1.lua" }), cat(&g, &.{ g.site, "/modules/all/demo/alias.lua" }));
    compareAdmin(&g, "retire an alias", &.{ "retire", "--state-root", "@ROOT@/state", "--module-file", "@ROOT@/modules/all/demo/alias.lua" });
    compareAdmin(&g, "rollback the alias retire", &.{ "rollback", "--state-root", "@ROOT@/state", "@RETIRE@" });
    compareAdmin(&g, "retire the module again", &.{ "retire", "--state-root", "@ROOT@/state", "--module-file", "@ROOT@/modules/all/demo/1.lua" });
    compareAdmin(&g, "gc keeps a directory a live module names", &.{ "gc", "--state-root", "@ROOT@/state", "--grace-hours", "0", "--dry-run" });
    compareAdmin(&g, "rollback the module retire", &.{ "rollback", "--state-root", "@ROOT@/state", "@RETIRE@" });
    if (otherFsBase(&g)) |other_base| {
        const shm = mktemp(&g, other_base, "esr-diff.");
        compareAdmin(&g, "retire, state root on another filesystem", &.{ "retire", "--state-root", cat(&g, &.{ shm, "/state" }), "--module-file", "@ROOT@/modules/all/link/1.lua" });
        g.remove(shm);
    } else {
        say(1, "DIFF retire, state root on another filesystem: no second filesystem among /dev/shm, /var/tmp, /tmp and HOME\n", .{});
        g.diffs += 1;
    }
    compareAdmin(&g, "run, no installed target", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "r10", "--skip-live-check", "--module", "nope/1", "--", "nope-1.eb" });
    compareAdmin(&g, "run, symlinked target", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "r10", "--skip-live-check", "--module", "link/1", "--", "demo-1.eb" });
    compareAdmin(&g, "run, module escapes", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "r10", "--skip-live-check", "--module", "../outside/1", "--", "demo-1.eb" });
    compareAdmin(&g, "run, symlinked state root", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/statelink", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "r10", "--skip-live-check", "--module", "demo/1", "--", "demo-1.eb" });
    compareAdmin(&g, "run, missing prepare", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "r11", "--skip-live-check", "--prepare", "@ROOT@/no-such-policy", "--module", "demo/1", "--", "demo-1.eb" });
    compareAdmin(&g, "run, prepare fails", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "r12", "--skip-live-check", "--prepare", "@ROOT@/prepare-fails", "--module", "demo/1", "--", "demo-1.eb" });
    g.copy(cat(&g, &.{ g.site, "/prepare-ok" }), cat(&g, &.{ g.site, "/prepare-fails" }));
    renamePrepared(&g, "prepared", "saved_prepared");
    compareAdmin(&g, "resume reports an incomplete publication plan", &.{ "resume", "--state-root", "@ROOT@/state", "r12" });
    renamePrepared(&g, "saved_prepared", "prepared");
    compareAdmin(&g, "resume after the prepare is fixed", &.{ "resume", "--state-root", "@ROOT@/state", "r12" });
    compareAdmin(&g, "the prepare ran once", &.{ "env", "cat", "@ROOT@/prepare-count" });
    compareAdmin(&g, "rollback a prepared run", &.{ "rollback", "--state-root", "@ROOT@/state", "r12" });
    {
        var xs: std.ArrayList([]const u8) = .empty;
        xs.append(g.a, "env") catch g.die("out of memory");
        xs.append(g.a, "FAKE_EB_RELS=alpha/1,beta/1") catch g.die("out of memory");
        xs.append(g.a, "@CMD@") catch g.die("out of memory");
        xs.append(g.a, "run") catch g.die("out of memory");
        xs.appendSlice(g.a, &pr_words) catch g.die("out of memory");
        xs.append(g.a, "--run-id") catch g.die("out of memory");
        xs.append(g.a, "p1") catch g.die("out of memory");
        xs.append(g.a, "--prepare") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/prepare-barrier-rename") catch g.die("out of memory");
        xs.append(g.a, "--module") catch g.die("out of memory");
        xs.append(g.a, "alpha/1") catch g.die("out of memory");
        xs.append(g.a, "--module") catch g.die("out of memory");
        xs.append(g.a, "beta/1") catch g.die("out of memory");
        xs.append(g.a, "--") catch g.die("out of memory");
        xs.append(g.a, "alpha-1.eb") catch g.die("out of memory");
        compareAdmin(&g, "run, prepare barrier, second generation incomplete", xs.items);
    }
    {
        var xs: std.ArrayList([]const u8) = .empty;
        xs.append(g.a, "env") catch g.die("out of memory");
        xs.append(g.a, "FAKE_EB_RELS=alpha/1,beta/1") catch g.die("out of memory");
        xs.append(g.a, "@CMD@") catch g.die("out of memory");
        xs.append(g.a, "run") catch g.die("out of memory");
        xs.appendSlice(g.a, &pr_words) catch g.die("out of memory");
        xs.append(g.a, "--run-id") catch g.die("out of memory");
        xs.append(g.a, "p2") catch g.die("out of memory");
        xs.append(g.a, "--prepare") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/prepare-barrier-chmod") catch g.die("out of memory");
        xs.append(g.a, "--module") catch g.die("out of memory");
        xs.append(g.a, "alpha/1") catch g.die("out of memory");
        xs.append(g.a, "--module") catch g.die("out of memory");
        xs.append(g.a, "beta/1") catch g.die("out of memory");
        xs.append(g.a, "--") catch g.die("out of memory");
        xs.append(g.a, "alpha-1.eb") catch g.die("out of memory");
        compareAdmin(&g, "run, prepare barrier, second generation unreadable", xs.items);
    }
    chmodTree(&g, cat(&g, &.{ g.site, "/state/generations/p2" }));
    compareAdmin(&g, "module files after the barrier", &.{ "env", "cat", "@ROOT@/modules/all/alpha/1.lua", "@ROOT@/modules/all/beta/1.lua" });
    {
        var xs: std.ArrayList([]const u8) = .empty;
        xs.append(g.a, "run") catch g.die("out of memory");
        xs.appendSlice(g.a, &pr_words) catch g.die("out of memory");
        xs.append(g.a, "--run-id") catch g.die("out of memory");
        xs.append(g.a, "p3") catch g.die("out of memory");
        xs.append(g.a, "--prepare") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/prepare-context") catch g.die("out of memory");
        xs.append(g.a, "--module") catch g.die("out of memory");
        xs.append(g.a, "demo/1") catch g.die("out of memory");
        xs.append(g.a, "--") catch g.die("out of memory");
        xs.append(g.a, "demo-1.eb") catch g.die("out of memory");
        compareAdmin(&g, "run, prepare restricts the staged tree", xs.items);
    }
    compareAdmin(&g, "the context the prepare saw", &.{ "env", "cat", "@ROOT@/context.json" });
    compareAdmin(&g, "modes after a restricting prepare", &.{ "env", "@DOUBLE@", "modes", "@ROOT@/software/demo/1" });
    g.chmod(cat(&g, &.{ g.site, "/software/demo/1" }), 0o755);
    compareAdmin(&g, "retire a published module", &.{ "retire", "--state-root", "@ROOT@/state", "--module-file", "@ROOT@/modules/all/demo/1.lua" });
    compareAdmin(&g, "gc after a published module is retired", &.{ "gc", "--state-root", "@ROOT@/state", "--grace-hours", "0" });
    compareAdmin(&g, "rollback the published module retire", &.{ "rollback", "--state-root", "@ROOT@/state", "@RETIRE@" });
    g.mkdirp(cat(&g, &.{ g.site, "/scratch-outside" }));
    g.symlink(cat(&g, &.{ g.site, "/scratch-outside" }), cat(&g, &.{ g.site, "/scratch-link" }));
    g.symlink(cat(&g, &.{ g.site, "/software/demo/via-link" }), cat(&g, &.{ g.site, "/bad-sw-link" }));
    g.symlink(cat(&g, &.{ g.site, "/modules/all/via-link" }), cat(&g, &.{ g.site, "/bad-mod-link" }));
    g.symlink(cat(&g, &.{ g.site, "/state/generations/via-link" }), cat(&g, &.{ g.site, "/bad-gen-link" }));
    g.write(cat(&g, &.{ g.site, "/build-file" }), "file\n");
    compareAdmin(&g, "run --dry-run, --build-dir", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--build-dir", "@ROOT@/scratch-outside", "--dry-run", "--module", "demo/1", "--", "demo-1.eb" });
    compareAdmin(&g, "run --dry-run, relative --build-dir", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--build-dir", "rel/build", "--dry-run", "--module", "demo/1", "--", "demo-1.eb" });
    compareAdmin(&g, "run, --build-dir overrides EASYBUILD_BUILDPATH and --buildpath", &.{ "env", "EASYBUILD_BUILDPATH=@ROOT@/ignored-env", "FAKE_EB_ARGV=@ROOT@/bp_argv", "@CMD@", "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "bd1", "--skip-live-check", "--build-dir", "@ROOT@/scratch-link", "--module", "demo/1", "--", "demo-1.eb", "--buildpath=@ROOT@/ignored-arg" });
    compareAdmin(&g, "the argv with --build-dir", &.{ "env", "cat", "@ROOT@/bp_argv" });
    compareAdmin(&g, "rollback the --build-dir run", &.{ "rollback", "--state-root", "@ROOT@/state", "bd1" });
    compareAdmin(&g, "run, without --build-dir keeps --buildpath", &.{ "env", "EASYBUILD_BUILDPATH=@ROOT@/kept-env", "FAKE_EB_ARGV=@ROOT@/nobp_argv", "@CMD@", "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "bd2", "--skip-live-check", "--module", "demo/1", "--", "demo-1.eb", "--buildpath=@ROOT@/kept-arg" });
    compareAdmin(&g, "the argv without --build-dir", &.{ "env", "cat", "@ROOT@/nobp_argv" });
    compareAdmin(&g, "rollback the run without --build-dir", &.{ "rollback", "--state-root", "@ROOT@/state", "bd2" });
    {
        var xs: std.ArrayList([]const u8) = .empty;
        xs.appendSlice(g.a, &bw_words) catch g.die("out of memory");
        xs.append(g.a, "FAKE_EB_VERSION=5.4.2") catch g.die("out of memory");
        xs.append(g.a, "FAKE_EB_ARGV=@ROOT@/bw_argv") catch g.die("out of memory");
        xs.append(g.a, "@CMD@") catch g.die("out of memory");
        xs.append(g.a, "run") catch g.die("out of memory");
        xs.append(g.a, "--software") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/software") catch g.die("out of memory");
        xs.append(g.a, "--modules") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/modules") catch g.die("out of memory");
        xs.append(g.a, "--state-root") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/state") catch g.die("out of memory");
        xs.append(g.a, "--backend") catch g.die("out of memory");
        xs.append(g.a, "bwrap") catch g.die("out of memory");
        xs.append(g.a, "--eb") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/eb") catch g.die("out of memory");
        xs.append(g.a, "--run-id") catch g.die("out of memory");
        xs.append(g.a, "bd3") catch g.die("out of memory");
        xs.append(g.a, "--skip-live-check") catch g.die("out of memory");
        xs.append(g.a, "--build-dir") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/scratch-outside") catch g.die("out of memory");
        xs.append(g.a, "--module") catch g.die("out of memory");
        xs.append(g.a, "demo/1") catch g.die("out of memory");
        xs.append(g.a, "--") catch g.die("out of memory");
        xs.append(g.a, "demo-1.eb") catch g.die("out of memory");
        compareAdmin(&g, "run, --build-dir, bwrap", xs.items);
    }
    compareAdmin(&g, "the bwrap argv with --build-dir", &.{ "env", "cat", "@ROOT@/bw_argv" });
    compareAdmin(&g, "rollback the bwrap --build-dir run", &.{ "rollback", "--state-root", "@ROOT@/state", "bd3" });
    compareAdmin(&g, "run, --build-dir, userns", &.{ "env", "FAKE_EB_ARGV=@ROOT@/ns_argv", "@CMD@", "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "userns", "--eb", "@ROOT@/eb", "--run-id", "bd4", "--skip-live-check", "--build-dir", "@ROOT@/scratch-outside", "--module", "demo/1", "--", "demo-1.eb" });
    compareAdmin(&g, "the userns argv with --build-dir", &.{ "env", "cat", "@ROOT@/ns_argv" });
    compareAdmin(&g, "rollback the userns --build-dir run", &.{ "rollback", "--state-root", "@ROOT@/state", "bd4" });
    compareAdmin(&g, "run, --build-dir fails then resume", &.{ "env", "FAKE_EB_FAIL=1", "FAKE_EB_ARGV=@ROOT@/res_argv", "@CMD@", "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--backend", "installpath", "--eb", "@ROOT@/eb", "--run-id", "bd5", "--skip-live-check", "--build-dir", "rel/resume-build", "--module", "demo/1", "--", "demo-1.eb" });
    compareAdmin(&g, "resume reuses recorded --build-dir", &.{ "env", "FAKE_EB_ARGV=@ROOT@/res_argv", "@CMD@", "resume", "--state-root", "@ROOT@/state", "bd5" });
    compareAdmin(&g, "the resume argv with --build-dir", &.{ "env", "cat", "@ROOT@/res_argv" });
    compareAdmin(&g, "rollback the resumed --build-dir run", &.{ "rollback", "--state-root", "@ROOT@/state", "bd5" });
    compareAdmin(&g, "run, empty --build-dir", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--build-dir=", "--dry-run", "--", "demo-1.eb" });
    compareAdmin(&g, "run, --build-dir is generations", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--build-dir", "@ROOT@/state/generations", "--dry-run", "--", "demo-1.eb" });
    compareAdmin(&g, "run, --build-dir inside generation", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--build-dir", "@ROOT@/state/generations/r1/build", "--dry-run", "--", "demo-1.eb" });
    compareAdmin(&g, "run, --build-dir inside live software", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--build-dir", "@ROOT@/software/demo", "--dry-run", "--", "demo-1.eb" });
    compareAdmin(&g, "run, --build-dir inside live modules", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--build-dir", "@ROOT@/modules/all", "--dry-run", "--", "demo-1.eb" });
    compareAdmin(&g, "run, --build-dir symlink into software", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--build-dir", "@ROOT@/bad-sw-link", "--dry-run", "--", "demo-1.eb" });
    compareAdmin(&g, "run, --build-dir symlink into modules", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--build-dir", "@ROOT@/bad-mod-link", "--dry-run", "--", "demo-1.eb" });
    compareAdmin(&g, "run, --build-dir symlink into generation", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--build-dir", "@ROOT@/bad-gen-link", "--dry-run", "--", "demo-1.eb" });
    compareAdmin(&g, "run, --build-dir is a file", &.{ "run", "--software", "@ROOT@/software", "--modules", "@ROOT@/modules", "--state-root", "@ROOT@/state", "--build-dir", "@ROOT@/build-file", "--dry-run", "--", "demo-1.eb" });
    {
        var xs: std.ArrayList([]const u8) = .empty;
        xs.append(g.a, "env") catch g.die("out of memory");
        xs.append(g.a, cat(&g, &.{ "FAKE_EB_EXTRA=", vx })) catch g.die("out of memory");
        xs.append(g.a, "@CMD@") catch g.die("out of memory");
        xs.append(g.a, "run") catch g.die("out of memory");
        xs.appendSlice(g.a, &vr_words) catch g.die("out of memory");
        xs.append(g.a, "--run-id") catch g.die("out of memory");
        xs.append(g.a, "v0") catch g.die("out of memory");
        xs.append(g.a, "--") catch g.die("out of memory");
        xs.append(g.a, "demo-1.eb") catch g.die("out of memory");
        xs.append(g.a, "--buildpath=@ROOT@/build") catch g.die("out of memory");
        compareAdmin(&g, "run, a stage verify would refuse", xs.items);
    }
    compareAdmin(&g, "a run without --verify writes no report", &.{ "env", "ls", "@ROOT@/state/runs/v0" });
    compareAdmin(&g, "rollback the run without --verify", &.{ "rollback", "--state-root", "@ROOT@/state", "v0" });
    {
        var xs: std.ArrayList([]const u8) = .empty;
        xs.append(g.a, "run") catch g.die("out of memory");
        xs.appendSlice(g.a, &vr_words) catch g.die("out of memory");
        xs.append(g.a, "--force") catch g.die("out of memory");
        xs.append(g.a, "--run-id") catch g.die("out of memory");
        xs.append(g.a, "v9") catch g.die("out of memory");
        xs.append(g.a, "--") catch g.die("out of memory");
        xs.append(g.a, "demo-1.eb") catch g.die("out of memory");
        compareAdmin(&g, "run, --force without --verify", xs.items);
    }
    g.chmod(cat(&g, &.{ g.site, "/software/demo/1" }), 0o750);
    {
        var xs: std.ArrayList([]const u8) = .empty;
        xs.append(g.a, "env") catch g.die("out of memory");
        xs.append(g.a, cat(&g, &.{ "FAKE_EB_EXTRA=", vx })) catch g.die("out of memory");
        xs.append(g.a, "@CMD@") catch g.die("out of memory");
        xs.append(g.a, "run") catch g.die("out of memory");
        xs.appendSlice(g.a, &vr_words) catch g.die("out of memory");
        xs.append(g.a, "--verify") catch g.die("out of memory");
        xs.append(g.a, "--run-id") catch g.die("out of memory");
        xs.append(g.a, "v1") catch g.die("out of memory");
        xs.append(g.a, "--") catch g.die("out of memory");
        xs.append(g.a, "demo-1.eb") catch g.die("out of memory");
        xs.append(g.a, "--buildpath=@ROOT@/build") catch g.die("out of memory");
        compareAdmin(&g, "run --verify, verify fails", xs.items);
    }
    compareAdmin(&g, "the verify report", &.{ "env", "cat", "@ROOT@/state/runs/v1/verify.json" });
    compareAdmin(&g, "verify the refused stage", &.{ "verify", "--state-root", "@ROOT@/state", "v1" });
    compareAdmin(&g, "verify, no such run", &.{ "verify", "--state-root", "@ROOT@/state", "nope" });
    compareAdmin(&g, "verify a complete run", &.{ "verify", "--state-root", "@ROOT@/state", "r2" });
    compareAdmin(&g, "verify a retire record", &.{ "verify", "--state-root", "@ROOT@/state", "@RETIRE@" });
    compareAdmin(&g, "resume, the journal keeps --verify", &.{ "resume", "--state-root", "@ROOT@/state", "v1" });
    compareAdmin(&g, "resume --force, a stage more open than the live tree", &.{ "resume", "--state-root", "@ROOT@/state", "--force", "v1" });
    g.chmod(cat(&g, &.{ g.site, "/state/generations/v1/software/demo/1" }), 0o700);
    compareAdmin(&g, "resume --force", &.{ "resume", "--state-root", "@ROOT@/state", "--force", "v1" });
    compareAdmin(&g, "rollback the forced run", &.{ "rollback", "--state-root", "@ROOT@/state", "v1" });
    compareAdmin(&g, "resume --force, a run without --verify", &.{ "resume", "--state-root", "@ROOT@/state", "--force", "r2" });
    compareAdmin(&g, "resume --verify, a complete run", &.{ "resume", "--state-root", "@ROOT@/state", "--verify", "r2" });
    installDouble(&g, cat(&g, &.{ g.site, "/prepare-later" }), "prepare-later-fails");
    {
        var xs: std.ArrayList([]const u8) = .empty;
        xs.append(g.a, "env") catch g.die("out of memory");
        xs.append(g.a, cat(&g, &.{ "FAKE_EB_EXTRA=", vx })) catch g.die("out of memory");
        xs.append(g.a, "@CMD@") catch g.die("out of memory");
        xs.append(g.a, "run") catch g.die("out of memory");
        xs.appendSlice(g.a, &vr_words) catch g.die("out of memory");
        xs.append(g.a, "--run-id") catch g.die("out of memory");
        xs.append(g.a, "v3") catch g.die("out of memory");
        xs.append(g.a, "--prepare") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/prepare-later") catch g.die("out of memory");
        xs.append(g.a, "--") catch g.die("out of memory");
        xs.append(g.a, "demo-1.eb") catch g.die("out of memory");
        xs.append(g.a, "--buildpath=@ROOT@/build") catch g.die("out of memory");
        compareAdmin(&g, "run, the prepare fails before a stage verify would refuse", xs.items);
    }
    installDouble(&g, cat(&g, &.{ g.site, "/prepare-later" }), "prepare-later-ok");
    compareAdmin(&g, "resume --verify checks the stage", &.{ "resume", "--state-root", "@ROOT@/state", "--verify", "v3" });
    compareAdmin(&g, "a later resume checks it too", &.{ "resume", "--state-root", "@ROOT@/state", "v3" });
    compareAdmin(&g, "resume --force publishes it", &.{ "resume", "--state-root", "@ROOT@/state", "--force", "v3" });
    compareAdmin(&g, "rollback the run resumed with --verify", &.{ "rollback", "--state-root", "@ROOT@/state", "v3" });
    {
        var xs: std.ArrayList([]const u8) = .empty;
        xs.append(g.a, "env") catch g.die("out of memory");
        xs.append(g.a, "LMOD_CMD=@ROOT@/no-lmod") catch g.die("out of memory");
        xs.append(g.a, "@CMD@") catch g.die("out of memory");
        xs.append(g.a, "run") catch g.die("out of memory");
        xs.appendSlice(g.a, &vr_words) catch g.die("out of memory");
        xs.append(g.a, "--verify") catch g.die("out of memory");
        xs.append(g.a, "--run-id") catch g.die("out of memory");
        xs.append(g.a, "v2") catch g.die("out of memory");
        xs.append(g.a, "--") catch g.die("out of memory");
        xs.append(g.a, "demo-1.eb") catch g.die("out of memory");
        compareAdmin(&g, "run --verify, Lmod missing", xs.items);
    }
    // The emitted tool lives in the cache. The Lmod double has to sit beside it.
    installDouble(&g, cat(&g, &.{ std.fs.path.dirname(g.tool) orelse ".", "/fake-lmod" }), "fake-lmod");
    compareAdmin(&g, "verify with Lmod", &.{ "env", cat(&g, &.{ "LMOD_CMD=", std.fs.path.dirname(g.tool) orelse ".", "/fake-lmod" }), "@CMD@", "verify", "--state-root", "@ROOT@/state", "v2" });
    compareAdmin(&g, "resume the verified stage", &.{ "env", cat(&g, &.{ "LMOD_CMD=", std.fs.path.dirname(g.tool) orelse ".", "/fake-lmod" }), "@CMD@", "resume", "--state-root", "@ROOT@/state", "v2" });
    compareAdmin(&g, "rollback the verified run", &.{ "rollback", "--state-root", "@ROOT@/state", "v2" });
    compareAdmin(&g, "list every generation", &.{ "list", "--state-root", "@ROOT@/state" });
    g.chmod(cat(&g, &.{ g.site, "/software/demo/1" }), 0o755);
    for ([_][]const u8{ "g1", "g2", "g3" }) |gen| {
        {
            var xs: std.ArrayList([]const u8) = .empty;
            xs.append(g.a, "env") catch g.die("out of memory");
            xs.append(g.a, cat(&g, &.{ "FAKE_EB_MODULE_NOTE=", gen })) catch g.die("out of memory");
            xs.append(g.a, "@CMD@") catch g.die("out of memory");
            xs.append(g.a, "run") catch g.die("out of memory");
            xs.appendSlice(g.a, &vr_words) catch g.die("out of memory");
            xs.append(g.a, "--run-id") catch g.die("out of memory");
            xs.append(g.a, gen) catch g.die("out of memory");
            xs.append(g.a, "--") catch g.die("out of memory");
            xs.append(g.a, "demo-1.eb") catch g.die("out of memory");
            compareAdmin(&g, cat(&g, &.{ "run, generation ", gen }), xs.items);
        }
    }
    compareAdmin(&g, "rollback, no run id", &.{ "rollback", "--state-root", "@ROOT@/state" });
    compareAdmin(&g, "rollback, a run id and --to", &.{ "rollback", "--state-root", "@ROOT@/state", "--to", "g1", "g2" });
    compareAdmin(&g, "rollback, a run id and --latest", &.{ "rollback", "--state-root", "@ROOT@/state", "--latest", "g2" });
    compareAdmin(&g, "rollback, --latest and --to", &.{ "rollback", "--state-root", "@ROOT@/state", "--latest", "--to", "g1" });
    compareAdmin(&g, "rollback, --to without a value", &.{ "rollback", "--state-root", "@ROOT@/state", "--to" });
    compareAdmin(&g, "rollback, two run ids", &.{ "rollback", "--state-root", "@ROOT@/state", "g2", "g3" });
    compareAdmin(&g, "rollback --to, no such run", &.{ "rollback", "--state-root", "@ROOT@/state", "--to", "nope" });
    compareAdmin(&g, "rollback --to a retire record", &.{ "rollback", "--state-root", "@ROOT@/state", "--to", "@RETIRE@" });
    compareAdmin(&g, "rollback --to a rolled-back run", &.{ "rollback", "--state-root", "@ROOT@/state", "--to", "v1" });
    compareAdmin(&g, "rollback --to over two runs", &.{ "rollback", "--state-root", "@ROOT@/state", "--to", "g1" });
    compareAdmin(&g, "rollback --to the live run", &.{ "rollback", "--state-root", "@ROOT@/state", "--to", "g1" });
    compareAdmin(&g, "list after rollback --to", &.{ "list", "--state-root", "@ROOT@/state" });
    compareAdmin(&g, "rollback --latest", &.{ "rollback", "--state-root", "@ROOT@/state", "--latest" });
    {
        var xs: std.ArrayList([]const u8) = .empty;
        xs.append(g.a, "run") catch g.die("out of memory");
        xs.appendSlice(g.a, &vr_words) catch g.die("out of memory");
        xs.append(g.a, "--run-id") catch g.die("out of memory");
        xs.append(g.a, "l1") catch g.die("out of memory");
        xs.append(g.a, "--") catch g.die("out of memory");
        xs.append(g.a, "demo-1.eb") catch g.die("out of memory");
        compareAdmin(&g, "run, generation l1", xs.items);
    }
    {
        var xs: std.ArrayList([]const u8) = .empty;
        xs.append(g.a, "run") catch g.die("out of memory");
        xs.appendSlice(g.a, &vr_words) catch g.die("out of memory");
        xs.append(g.a, "--run-id") catch g.die("out of memory");
        xs.append(g.a, "l2") catch g.die("out of memory");
        xs.append(g.a, "--ledger-config") catch g.die("out of memory");
        xs.append(g.a, "@ROOT@/ledger.json") catch g.die("out of memory");
        xs.append(g.a, "--") catch g.die("out of memory");
        xs.append(g.a, "demo-1.eb") catch g.die("out of memory");
        compareAdmin(&g, "run, a ledger generation", xs.items);
    }
    {
        var xs: std.ArrayList([]const u8) = .empty;
        xs.append(g.a, "run") catch g.die("out of memory");
        xs.appendSlice(g.a, &vr_words) catch g.die("out of memory");
        xs.append(g.a, "--run-id") catch g.die("out of memory");
        xs.append(g.a, "l3") catch g.die("out of memory");
        xs.append(g.a, "--") catch g.die("out of memory");
        xs.append(g.a, "demo-1.eb") catch g.die("out of memory");
        compareAdmin(&g, "run, generation l3", xs.items);
    }
    compareAdmin(&g, "rollback --to over a ledger run", &.{ "rollback", "--state-root", "@ROOT@/state", "--to", "l1" });
    compareAdmin(&g, "rollback --latest, no complete run", &.{ "rollback", "--latest", "--state-root", "@ROOT@/empty" });
    compareAdmin(&g, "gc --keep within grace", &.{ "gc", "--state-root", "@ROOT@/state", "--keep", "2", "--dry-run" });
    compareAdmin(&g, "gc --keep past grace, dry run", &.{ "gc", "--state-root", "@ROOT@/state", "--keep", "1", "--grace-hours", "0", "--dry-run" });
    compareAdmin(&g, "gc --keep, not a count", &.{ "gc", "--state-root", "@ROOT@/state", "--keep", "x" });
    compareAdmin(&g, "gc --keep, negative", &.{ "gc", "--state-root", "@ROOT@/state", "--keep=-1" });
    compareAdmin(&g, "gc --keep, a negative number as the next word", &.{ "gc", "--state-root", "@ROOT@/state", "--keep", "-1" });
    compareAdmin(&g, "gc --keep, a value with a quote", &.{ "gc", "--state-root", "@ROOT@/state", "--keep", "a'b" });
    holderStart(&g);
    compareAdmin(&g, "gc --keep, a tree in use without --check-in-use, dry run", &.{ "gc", "--state-root", "@ROOT@/state", "--keep", "1", "--grace-hours", "0", "--dry-run" });
    compareAdmin(&g, "gc --check-in-use keeps a tree and a generation in use", &.{ "gc", "--state-root", "@ROOT@/state", "--keep", "1", "--grace-hours", "0", "--check-in-use" });
    holderRelease(&g);
    compareAdmin(&g, "gc --keep once the tree is free", &.{ "gc", "--state-root", "@ROOT@/state", "--keep", "1", "--grace-hours", "0" });
    compareAdmin(&g, "list after gc --keep", &.{ "list", "--state-root", "@ROOT@/state" });
    g.norm_hash = false;
    g.mkdirp(cat(&g, &.{ snap, "/a/b" }));
    g.mkdirp(cat(&g, &.{ snap, "/c" }));
    g.write(cat(&g, &.{ snap, "/a/b/f" }), "x");
    g.write(cat(&g, &.{ snap, "/top" }), "y");
    g.symlink("../c", cat(&g, &.{ snap, "/a/dirlink" }));
    g.symlink("top", cat(&g, &.{ snap, "/filelink" }));
    snapshotCases(&g, snap);

    say(1, "{d} differences\n", .{g.diffs});
    cleanup(&g);
    return if (g.diffs == 0) 0 else 1;
}

fn cleanup(g: *G) void {
    chmodTree(g, g.work);
    g.remove(g.work);
}

test "a missing absolute TOOL_BIN keeps its path text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var env = EnvMap.init(std.testing.allocator);
    defer env.deinit();
    const missing_tool = "/esr-missing-absolute/tool-bin32";
    const missing_repo = "/esr-missing-absolute/repo";
    const missing_double = "/esr-missing-absolute/double";
    try env.put("TOOL_BIN", missing_tool);
    try env.put("GOLDEN_REPO", missing_repo);
    try env.put("GOLDEN_DOUBLE", missing_double);
    var g: G = .{
        .a = arena_state.allocator(),
        .io = std.testing.io,
        .env = &env,
        .work = "",
        .site = "",
        .repo = "",
        .golden = "",
        .tool = "",
        .double = "",
    };
    try std.testing.expect(std.fs.path.isAbsolute(missing_tool));
    try std.testing.expect(!g.exists(missing_tool));
    try std.testing.expect(!g.exists(missing_repo));
    try std.testing.expect(!g.exists(missing_double));
    const stored_tool = g.get("TOOL_BIN").?;
    const stored_repo = g.get("GOLDEN_REPO").?;
    const stored_double = g.get("GOLDEN_DOUBLE").?;
    g.repo = canonical(&g, absolute(&g, stored_repo));
    g.tool = canonical(&g, absolute(&g, toolSource(stored_tool, tool_options.tool_path)));
    g.double = canonical(&g, absolute(&g, stored_double));
    try std.testing.expect(g.tool.ptr != stored_tool.ptr);
    try std.testing.expect(g.repo.ptr != stored_repo.ptr);
    try std.testing.expect(g.double.ptr != stored_double.ptr);
    g.set("TOOL_BIN", g.tool);
    g.set("GOLDEN_REPO", g.repo);
    g.set("GOLDEN_DOUBLE", g.double);
    try std.testing.expectEqualStrings(missing_tool, g.tool);
    try std.testing.expectEqualStrings(missing_repo, g.repo);
    try std.testing.expectEqualStrings(missing_double, g.double);
    try std.testing.expectEqualStrings(missing_tool, g.get("TOOL_BIN").?);
}

test "TOOL_BIN overrides the emitted tool path" {
    try std.testing.expectEqualStrings("zig-out/bin/eb-staged-rebuild", toolSource("zig-out/bin/eb-staged-rebuild", ".zig-cache/o/eb-staged-rebuild"));
    try std.testing.expectEqualStrings(".zig-cache/o/eb-staged-rebuild", toolSource(null, ".zig-cache/o/eb-staged-rebuild"));
}

test "label names fold punctuation" {
    const a = std.testing.allocator;
    const name = labelName(a, "status --json, four journals");
    defer a.free(name);
    try std.testing.expectEqualStrings("status-json-four-journals", name);
}

test "version shape" {
    try std.testing.expect(versionShape("eb-staged-rebuild 0.1.0 (ReleaseSafe, abc)"));
    try std.testing.expect(!versionShape("eb-staged-rebuild 0.1.0"));
}

test "jsonString dumps controls and non-ASCII the way Python json.dumps does" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var env = EnvMap.init(std.testing.allocator);
    defer env.deinit();
    var g: G = .{
        .a = arena_state.allocator(),
        .io = std.testing.io,
        .env = &env,
        .work = "",
        .site = "",
        .repo = "",
        .golden = "",
        .tool = "",
        .double = "",
    };
    var out: std.ArrayList(u8) = .empty;
    const raw = "quote\"slash\\tab\tff\x0cbs\x08vt\x0bline\ncr\rbel\x01end\x1fdel\x7fcafe\u{e9}face\u{1f600}";
    jsonString(&g, &out, raw);
    try std.testing.expectEqualStrings("\"quote\\\"slash\\\\tab\\tff\\fbs\\bvt\\u000bline\\ncr\\rbel\\u0001end\\u001fdel\\u007fcafe\\u00e9face\\ud83d\\ude00\"", out.items);
}

test "jsonString writes \\u00XX for a byte that is not valid UTF-8" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var env = EnvMap.init(std.testing.allocator);
    defer env.deinit();
    var g: G = .{
        .a = arena_state.allocator(),
        .io = std.testing.io,
        .env = &env,
        .work = "",
        .site = "",
        .repo = "",
        .golden = "",
        .tool = "",
        .double = "",
    };
    var lone: std.ArrayList(u8) = .empty;
    jsonString(&g, &lone, "\xff");
    try std.testing.expectEqualStrings("\"\\u00ff\"", lone.items);
    var cut: std.ArrayList(u8) = .empty;
    jsonString(&g, &cut, "\xe0");
    try std.testing.expectEqualStrings("\"\\u00e0\"", cut.items);
    var overlong: std.ArrayList(u8) = .empty;
    jsonString(&g, &overlong, "\xc0\x80");
    try std.testing.expectEqualStrings("\"\\u00c0\\u0080\"", overlong.items);
    var surrogate: std.ArrayList(u8) = .empty;
    jsonString(&g, &surrogate, "\xed\xa0\x80");
    try std.testing.expectEqualStrings("\"\\u00ed\\u00a0\\u0080\"", surrogate.items);
}
