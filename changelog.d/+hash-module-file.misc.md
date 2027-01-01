`run`, `resume` and `rollback` hash a module file in 64 KiB chunks.
A hash-only check reads through a 64 KiB buffer and keeps no bytes.
The prepared module file that publish writes is still held, and its sha256 is the digest of those same bytes.
The chunked module-file hash in `zig/run.zig` has Lean 4 and Temporal Logic of Actions checks in `formal/`.
