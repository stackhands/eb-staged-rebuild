The `list` and `status` unit tests in `zig/main.zig` now capture output in a separate file for each call.
Before, every call wrote to `.zig-cache/esr-list-out-absroot`, so test processes that `zig build test` runs in parallel could read each other's output.
