A failed rename while a pair of directories is put back from its fallback hold name now records `landed_stopped` in the journal.
The command exits 2 with the error of that rename when the record is saved, and with the error of the save when it is not.
A later `resume`, `rollback` or `rollback --dry-run` of that run stops for intervention and moves nothing.
The preview that meets the failure gives the same internal error class as that recovery and records nothing.
zig-common is pinned to commit 163e657, which brings this stop.
