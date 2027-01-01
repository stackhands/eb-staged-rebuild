//! Child command for the builders and inuse unit tests of eb-staged-rebuild.

const std = @import("std");
const linux = std.os.linux;

/// Runs one unit-test action.
/// `exit-3` returns 3, `term` raises SIGTERM, and `leave-worker` forks a 30-second sleeper and returns 0.
/// `hold` writes "exec" to standard output and waits until it is killed, however long its own path is.
pub fn main(init: std.process.Init.Minimal) u8 {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const a = arena_state.allocator();
    const args = init.args.toSlice(a) catch return 1;
    if (args.len < 2) return 2;
    const mode = args[1];
    if (std.mem.eql(u8, mode, "exit-3")) return 3;
    if (std.mem.eql(u8, mode, "term")) {
        _ = linux.kill(linux.getpid(), .TERM);
        return 1;
    }
    if (std.mem.eql(u8, mode, "leave-worker")) {
        const pid = linux.fork();
        if (linux.errno(pid) != .SUCCESS) return 1;
        if (pid == 0) {
            var req: linux.timespec = .{ .sec = 30, .nsec = 0 };
            _ = linux.nanosleep(&req, null);
            linux.exit_group(0);
        }
        return 0;
    }
    if (std.mem.eql(u8, mode, "hold")) {
        const msg = "exec\n";
        if (linux.write(1, msg.ptr, msg.len) != msg.len) return 1;
        while (true) _ = linux.pause();
    }
    return 2;
}
