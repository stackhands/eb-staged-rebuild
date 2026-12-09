Hardened builder teardown, verification, live snapshotting, and outbox handling:

- Stop polling the 2-second SIGTERM grace window as soon as the builder process group exits, re-send `SIGKILL` inside `killGroup` against concurrent fork races, and fall back when `close_range` returns `ENOSYS`.
- Open `EB_STAGED_REBUILD_PAUSE_READY` with `O_NOFOLLOW`, bound `EB_STAGED_REBUILD_PAUSE_SECONDS` to finite non-negative values, validate finiteness in `runGrace`, and open deep retired directories via `pathwalk.openDir` in `rollbackUnfinished`.
- Bound `verify.zig` memory with a per-file scratch arena during content scanning and grow ACL xattr buffers on `ERANGE`.
- Avoid opening non-regular special files (FIFOs/sockets/devices) in `livecheck.walk`, move `sha256File`'s read buffer off the stack, and open deep paths via `pathwalk.openFile`.
- Treat non-`ENOENT` `stat` failures on `outbox.json` as `NeedsIntervention` rather than an empty outbox, preserve sub-millisecond positive timeouts in `publish.bounded`, clean up `probe --probe-only` temporary directories, guard octal unescaping in `inuse.zig`, and fix `dup2`/`dup3` overlap and `waitpid` `EINTR` handling in `tests/fs_fail.c`.
