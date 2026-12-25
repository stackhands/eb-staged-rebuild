`rollback --dry-run` prints the runs a rollback would undo and the trees and module files it would restore.
The preview does no swap, writes no journal, writes no ledger record, and creates no lock file.
A rollback that would be refused is refused with the same message and the same exit status.
A chain preview reads the swap intent of every pair a rollback to a generation would swap.
That preview refuses an unreadable swap intent on a later retired path with the same message and the same exit status.
A swap intent that a rollback to a generation cannot clear on a pair that the rollback counts as done is refused the same way.
A later pair reads its intent against the entries the earlier exchange left, including an entry that sits on a hold.
A preview names the errno that `unlinkat` would return for a swap intent, with the same message and the same exit status as that rollback.
That rollback falls back to `restorePublished`, which stops on the same swap intent, so the preview prints the refusal of `restorePublished`.
A missing swap intent on a read-only mount is refused with Errno 30, because `unlinkat` checks the mount before it looks the name up.
A directory of mode 0555 that cannot accept a write the rollback would make is refused with Errno 13, with the same message and the same exit status as that rollback.
When a lock file is absent and the state root cannot create it, the preview names Errno 13 and exits 2.
When that state root can accept the lock file, the preview leaves the lock file missing.
When a state root is absent and its parent cannot create it, the preview names Errno 13 and exits 2.
The changed behaviour has Lean 4 and Temporal Logic of Actions checks in `formal/`.
