The long-path unit test in `zig/inuse.zig` now runs a copy of the Zig program `builders-child` in place of the host's `/bin/sleep`.
The Rust coreutils `sleep` exits when its own path is too long, so that test could fail.
Eight unit tests in `zig/inuse.zig` now take one shared lock, so only one of them runs at a time across parallel test processes.
Each child process that these tests start now dies with its test process, so a killed test run leaves that lock free.
