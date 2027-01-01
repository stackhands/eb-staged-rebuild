//! --version carries the version build.zig.zon declares and the commit
//! -Dcommit names.
//! The check copies the Zig source, writes another version, and builds
//! that copy with -Dcommit.
//! The copy includes the builders child and the Lmod double, which the default build compiles.
//!
//!   zig build build-version

const std = @import("std");
const linux = std.os.linux;
const build_options = @import("build_options");

const Allocator = std.mem.Allocator;
const Io = std.Io;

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

fn copyTree(a: Allocator, io: Io, from: []const u8, to: []const u8) !void {
    var src = try Io.Dir.cwd().openDir(io, from, .{ .iterate = true });
    defer src.close(io);
    try Io.Dir.cwd().createDirPath(io, to);
    var it = src.iterate();
    while (try it.next(io)) |entry| {
        const src_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ from, entry.name });
        const dst_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ to, entry.name });
        switch (entry.kind) {
            .directory => try copyTree(a, io, src_path, dst_path),
            .sym_link => {
                var buf: [4096]u8 = undefined;
                const n = try Io.Dir.cwd().readLink(io, src_path, &buf);
                try Io.Dir.cwd().symLink(io, buf[0..n], dst_path, .{});
            },
            else => try Io.Dir.copyFileAbsolute(src_path, dst_path, io, .{ .replace = true }),
        }
    }
}

fn rewriteVersion(a: Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try out.append(a, '\n');
        first = false;
        const trimmed = std.mem.trimStart(u8, line, " ");
        const prefix = ".version = \"";
        if (std.mem.startsWith(u8, trimmed, prefix)) {
            const rest = trimmed[prefix.len..];
            if (std.mem.indexOfScalar(u8, rest, '"')) |end| {
                if (end > 0) {
                    try out.appendSlice(a, line[0 .. line.len - trimmed.len]);
                    try out.appendSlice(a, prefix);
                    try out.appendSlice(a, "0.0.0-check");
                    try out.appendSlice(a, rest[end..]);
                    continue;
                }
            }
        }
        try out.appendSlice(a, line);
    }
    return out.items;
}

fn carries(got: []const u8) bool {
    const prefix = "eb-staged-rebuild 0.0.0-check (";
    const suffix = ", 0123abc)";
    return std.mem.startsWith(u8, got, prefix) and std.mem.endsWith(u8, got, suffix) and got.len >= prefix.len + suffix.len;
}

/// copyFileAbsolute refuses a relative path.
fn absolute(a: Allocator, io: Io, path: []const u8) []const u8 {
    if (std.fs.path.isAbsolute(path)) return path;
    const cwd = std.process.currentPathAlloc(io, a) catch return path;
    if (std.mem.eql(u8, path, ".")) return cwd;
    return std.fmt.allocPrint(a, "{s}/{s}", .{ cwd, path }) catch path;
}

/// The entry point: check --version against build.zig.zon and -Dcommit,
/// and return the process status.
pub fn main(init: std.process.Init) u8 {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const a = arena_state.allocator();
    const io = init.io;
    const env = init.environ_map;
    const repo = absolute(a, io, env.get("GOLDEN_REPO") orelse build_options.repo_root);
    const tmp = env.get("TMPDIR") orelse "/tmp";
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    const work = std.fmt.allocPrint(a, "{s}/esr-version.{x}{x}", .{ tmp, @as(u64, @intCast(linux.getpid())), @as(u64, @intCast(ts.nsec)) }) catch return 1;
    Io.Dir.cwd().createDirPath(io, work) catch return 1;
    defer Io.Dir.cwd().deleteTree(io, work) catch {};
    for ([_][]const u8{ "build.zig", "build.zig.zon", "tests/builders_child.zig", "tests/fake_lmod.zig" }) |file| {
        const from = std.fmt.allocPrint(a, "{s}/{s}", .{ repo, file }) catch return 1;
        const to = std.fmt.allocPrint(a, "{s}/{s}", .{ work, file }) catch return 1;
        if (std.fs.path.dirname(to)) |parent| Io.Dir.cwd().createDirPath(io, parent) catch return 1;
        Io.Dir.copyFileAbsolute(from, to, io, .{ .replace = true }) catch return 1;
    }
    for ([_][]const u8{ "zig", "share", "eb_staged_rebuild" }) |dir| {
        const from = std.fmt.allocPrint(a, "{s}/{s}", .{ repo, dir }) catch return 1;
        const to = std.fmt.allocPrint(a, "{s}/{s}", .{ work, dir }) catch return 1;
        copyTree(a, io, from, to) catch return 1;
    }
    const zon_path = std.fmt.allocPrint(a, "{s}/build.zig.zon", .{work}) catch return 1;
    const zon = Io.Dir.cwd().readFileAlloc(io, zon_path, a, .limited(1 << 20)) catch return 1;
    const rewritten = rewriteVersion(a, zon) catch return 1;
    Io.Dir.cwd().writeFile(io, .{ .sub_path = zon_path, .data = rewritten }) catch return 1;
    const prefix = std.fmt.allocPrint(a, "{s}/out", .{work}) catch return 1;
    const built = std.process.run(a, io, .{
        .argv = &.{ "zig", "build", "-Dcommit=0123abc", "--prefix", prefix },
        .cwd = .{ .path = work },
        .environ_map = env,
    }) catch return 1;
    writeAll(1, built.stdout);
    writeAll(2, built.stderr);
    switch (built.term) {
        .exited => |c| if (c != 0) return c,
        else => return 1,
    }
    const bin = std.fmt.allocPrint(a, "{s}/bin/eb-staged-rebuild", .{prefix}) catch return 1;
    const ran = std.process.run(a, io, .{
        .argv = &.{ bin, "--version" },
        .environ_map = env,
    }) catch return 1;
    const got = std.mem.trimEnd(u8, ran.stdout, "\n");
    if (carries(got)) {
        say(1, "--version: {s}\n", .{got});
        return 0;
    }
    say(2, "--version '{s}' does not carry build.zig.zon's version and -Dcommit\n", .{got});
    return 1;
}

test "the version line carries the rewritten version and the commit" {
    try std.testing.expect(carries("eb-staged-rebuild 0.0.0-check (ReleaseSafe, 0123abc)"));
    try std.testing.expect(!carries("eb-staged-rebuild 0.1.0 (ReleaseSafe, 0123abc)"));
    try std.testing.expect(!carries("eb-staged-rebuild 0.0.0-check (ReleaseSafe, unknown)"));
}
