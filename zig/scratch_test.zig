//! Unit-test scratch roots. Honors `ZIG_TEST_TMPDIR`, then `TMPDIR`, then
//! `<cwd>/.zig-cache`, so scratch I/O can sit on tmpfs.
const std = @import("std");
const linux = std.os.linux;
const common = @import("zig_common");

const sys = common.sys;
const fsx = common.fsx;
const env = common.env;

/// The directory test trees are created under. `buf` holds the returned path.
pub fn root(buf: *[sys.path_max]u8) ![]const u8 {
    const process_env = env.Env.fromEnvp(std.testing.environ.block.slice.ptr);
    const candidates = [_]?[]const u8{
        process_env.get("ZIG_TEST_TMPDIR"),
        process_env.get("TMPDIR"),
    };
    for (candidates) |maybe| {
        const dir = maybe orelse continue;
        if (dir.len == 0) continue;
        if (fsx.realpath(fsx.cwd, dir, buf)) |real| {
            return real;
        } else |_| {}
    }
    var cwd_buf: [sys.path_max]u8 = undefined;
    const here = try fsx.realpath(fsx.cwd, ".", &cwd_buf);
    const cache = std.fmt.bufPrint(buf, "{s}/.zig-cache", .{here}) catch return error.NameTooLong;
    var zb: [sys.path_max:0]u8 = undefined;
    _ = linux.mkdirat(fsx.cwd, (try sys.z(&zb, cache)).ptr, 0o755);
    return cache;
}

/// `<root>/<tag>-<pid>`. The caller creates and removes the directory.
pub fn alloc(gpa: std.mem.Allocator, tag: []const u8) ![]u8 {
    var buf: [sys.path_max]u8 = undefined;
    const scratch_root = try root(&buf);
    return std.fmt.allocPrint(gpa, "{s}/{s}-{d}", .{ scratch_root, tag, linux.getpid() });
}
