# Formal coverage

`zig build formal -Dtla2tools=/path/to/tla2tools.jar` checks the Lean 4 proofs and the Temporal Logic of Actions models in `formal/`.
It needs `lean` from elan and `java`.
`-Dtla2tools=/path/to/tla2tools.jar` names `tla2tools.jar`.
`formal/lean-toolchain` pins `leanprover/lean4:v4.34.1`.
elan reads that pin from `formal/`.
The first Lean run needs the network to install that toolchain.

`formal/ReadHashed.lean` covers `readHashed` in `zig/run.zig`.
Chunked hashing of a sequence equals hashing the concatenation.
A length above the 1 GiB cap is refused.
When `keep` is true, the kept bytes equal the hashed bytes.
When `keep` is false, no bytes are kept.
The Temporal Logic of Actions model `formal/ReadHashed.tla` covers the order of the reads in `readHashed`.

The model bounds a module file to four bytes and a chunk to two bytes.
The model limit is three bytes.
The code limit is `module_byte_limit`, which is 1 GiB, and the code chunk is 64 KiB.

`formal/ReadHashed.cfg` keeps the hashed bytes and enforces the limit.
`zig build formal` runs that config.
The same step runs Lean in `formal/`, so `formal/lean-toolchain` selects Lean 4.34.1.
One `lean --version` run finishes before any Lean file is checked.

`formal/ReadHashed-broken.cfg` sets `KeepSameBytes = FALSE` and `EnforceLimit = FALSE`.
The model checker reports a violation of `RetainedEqualsHashed`.
The counterexample reads one chunk, hashes it, and leaves the kept bytes empty while `keep` is true.

`formal/ReadHashed-nolimit.cfg` sets `KeepSameBytes = TRUE` and `EnforceLimit = FALSE`.
That run reports a violation of `WithinLimit`.
The counterexample reads a four-byte file in two chunks, and the total becomes four.
The model limit is three, so the total is above it.
The counterexample has `keep` false, so it keeps no bytes.

`formal/ReadHashed-keepsunkept.cfg` sets `DropUnkept = FALSE`.
That run reports a violation of `DroppedWhenNotKept`.
The counterexample reads one chunk while `keep` is false and keeps that chunk.

`formal/ReadHashed-reread.cfg` sets `ReadInOrder = FALSE`.
That run reports a violation of `HashedIsPrefix`.
On `file = <<1, 2, 3>>`, the second read takes `<<1>>` from the start of the file.
The hashed bytes become `<<1, 2, 1>>`.

`formal/ReadHashed-retained-broken.lean` claims a dropped chunk is still the hashed bytes.
Lean rejects that file.
`formal/ReadHashed-limit-broken.lean` claims one past the cap is still inside it.
Lean rejects that file.
`formal/ReadHashed-unkept-broken.lean` changes `retain` so that a chunk is kept when `keep` is false.
Lean rejects its claim that an unkept read keeps nothing.
`formal/ReadHashed-chunked-broken.lean` changes `hashChunks` so that it skips every chunk.
Lean rejects its claim that chunked hashing equals hashing the concatenation.
`formal/ReadHashed-cap-broken.lean` changes `accept` so that a length equal to the cap is refused.
Lean rejects its claim that a file at the cap is accepted.
The `formal` build step requires each broken variant to fail on its intended property.

`formal/ReferenceScan.lean` checks `referencePartial` and `referenceCovered` in `zig/verify.zig`.
The scan limit is 67108864, which is 64 MiB.
A file of that size is fully covered and is not partial.
A file of 67108865 bytes is partial, and the covered count is 67108864.
A shorter file is fully covered and is not partial.
`formal/ReferenceScan-exact-broken.lean` treats equality as past the limit.
Lean rejects `exact_limit_is_complete` because `referencePartial scanLimit scanLimit = false` is false.
`formal/ReferenceScan-covered-broken.lean` drops the last byte of a file at the limit.
Lean rejects `exact_limit_is_complete` because that shorter count is not the limit.
`formal/ReferenceScan-one-past-broken.lean` treats one byte past the limit as inside it.
Lean rejects `one_past_is_partial` for that late comparison.
`formal/ReferenceScan-short-broken.lean` drops the last byte of a shorter file.
Lean rejects `shorter_is_whole` for that clipped count.
`formal/ReferenceScan.tla` models the chunked read in `Stage.file`.
The model bound is `Limit = 4` and `Chunk = 2`, and file size runs from 0 through `Limit + 1`.
The Zig limit is 67108864 and the Zig chunk is 65536.
The comparisons match the Zig functions.
`ExactLimitFullyCovered` says a finished file at the limit is fully covered and is not refused.
`OnePastIsPartial` says a finished file one past the limit covers the limit and is partial.
`ShorterIsWhole` says a finished shorter file is fully covered and is not partial.
`formal/ReferenceScan.cfg` sets `RefuseExact`, `DropPartial` and `ClipShort` to false.
`formal/ReferenceScan-exact-broken.cfg` sets `RefuseExact` to true.
That run violates `ExactLimitFullyCovered` after a read reaches the limit.
`formal/ReferenceScan-partial-broken.cfg` sets `DropPartial` to true.
That run violates `OnePastIsPartial` after the file is finished.
`formal/ReferenceScan-short-broken.cfg` sets `ClipShort` to true.
That run violates `ShorterIsWhole` after a shorter file is read.
`zig build formal` runs Lean 4 inside `formal/`, where `formal/lean-toolchain` pins the compiler.
One `lean --version` run finishes before any Lean file is checked.
That step also runs the model checker with `-noGenerateSpecTE`.
The synced develop commit is `b244bbab6a6fc08ff309c4dd0d833002f86f67f0`.

`formal/ModuleFile.lean` checks `readModuleChunks` in `zig/verify.zig`.
The cap is 1073741824, which is 1 GiB.
The chunk is 65536, which is 64 KiB.
A total that lands on the cap is accepted.
A total one byte past the cap is refused.
The chunked digest equals the digest of the concatenation.
The scanned bytes equal that concatenation.
`formal/ModuleFile-exact-broken.lean` treats a total at the cap as past it.
Lean rejects `exact_cap_is_accepted` because `accept 0 moduleByteLimit moduleByteLimit = true` is false.
`formal/ModuleFile-past-broken.lean` accepts one byte past the cap.
Lean rejects `one_past_cap_is_refused` because `accept moduleByteLimit 1 moduleByteLimit = false` is false.
`formal/ModuleFile-land-broken.lean` refuses a chunk that lands on the cap.
Lean rejects `chunk_that_lands_on_cap_is_accepted` because that chunk is treated as past the cap.
`formal/ModuleFile-pass-broken.lean` accepts a chunk that passes the cap.
Lean rejects `chunk_that_passes_cap_is_refused` because that chunk is treated as inside the cap.
`formal/ModuleFile-hash-broken.lean` leaves a later chunk out of the digest.
Lean rejects `chunked_hash_equals_concatenation` because the dropped chunk changes the digest.
`formal/ModuleFile-scan-broken.lean` leaves a chunk out of the scanned bytes.
Lean rejects `scanned_bytes_equal_concatenation` because a dropped chunk is missing from the scanned bytes.
`formal/ModuleFile.tla` models the chunked read in `readModuleChunks`.
The model bound is `Limit = 4` and `Chunk = 2`, and file length runs from 0 through `Limit + 1`.
The Zig cap is 1073741824 and the Zig chunk is 65536.
The comparisons match `readModuleChunks`.
`Stage.moduleFile` calls `Stage.moduleFileWithin` with `module_byte_limit`.
`Stage.moduleFileWithin` passes that limit to `readModuleChunks`.
`HashedIsPrefix` says the digest is the file prefix read so far.
`ScannedIsPrefix` says the reference scan sees that same prefix.
`WithinLimit` says an accepted total stays within the cap.
`ExactLimitAccepted` says a finished file at the cap is fully hashed and scanned.
`OnePastRefused` says a file one byte past the cap is refused.
`formal/ModuleFile.cfg` sets `DropScan`, `RefuseExact`, `AcceptPast`, `IgnoreLimit`, `Reread` and `LosePhase` to false.
`formal/ModuleFile-exact-broken.cfg` sets `RefuseExact` to true.
That run violates `ExactLimitAccepted`.
The trace is a file `<<1, 2, 3, 4>>`.
State 3 is refused, and the hashed prefix is `<<1, 2>>`.
`formal/ModuleFile-past-broken.cfg` sets `AcceptPast` to true.
That run violates `OnePastRefused`.
The trace is a file `<<1, 2, 3, 4, 5>>`.
State 4 is done and the total is 4.
`formal/ModuleFile-hash-broken.cfg` sets `Reread` to true.
That run violates `HashedIsPrefix`.
The trace is a file `<<1, 2, 3>>`.
State 3 has hashed `<<1, 2, 1>>` because the second read took `<<1>>` from the start.
`formal/ModuleFile-scan-broken.cfg` sets `DropScan` to true.
That run violates `ScannedIsPrefix`.
The trace is a file `<<1>>`.
State 2 has scanned `<<>>` while `pos` is 1.
`formal/ModuleFile-limit-broken.cfg` sets `IgnoreLimit` to true.
That run violates `WithinLimit`.
The trace is a file `<<1, 2, 3, 4, 5>>`.
State 4 has total 5, which is past `Limit` 4.
`formal/ModuleFile-type-broken.cfg` sets `LosePhase` to true.
That run violates `TypeOK`.

`formal/RollbackPreview.lean` covers `previewRollbackRun` and `previewRollbackTo` in `zig/run.zig`, `previewRetire` in `zig/admin.zig`, `previewRollback` in `zig/forward.zig`, `preview` in `zig/rootlock.zig`, and `previewRecover` in `zig/swap.zig`.
A refused preview exits 2.
A preview that is told not to write records no write.
A preview that is not told to skip the restore names that restore.
The preview lock leaves the lock files as they are.
An interrupted fallback hold is read as recovered.
An undelivered outbox event is read as delivered.
A preview of a held lock exits 2.
`formal/RollbackPreview-exit-broken.lean` returns 0 for a refused preview.
Lean rejects `refused_preview_exits_2` because `exitCode true true = 2` is false.
`formal/RollbackPreview-write-broken.lean` records a write even when the preview was told not to write.
Lean rejects `preview_writes_nothing` because `previewWrites false = false` is false.
`formal/RollbackPreview-name-broken.lean` drops the restore when the preview was told to name it.
Lean rejects `preview_names_the_restore` because `namesRestore false = true` is false.
`formal/RollbackPreview-lock-broken.lean` writes the lock files during a preview.
Lean rejects `preview_lock_leaves_disk` because `lockDisk true = Disk.untouched` is false.
`formal/RollbackPreview-commit-lock-broken.lean` leaves the lock files of a commit untouched.
Lean rejects `commit_lock_writes_lock_files` because `lockDisk false = Disk.written` is false.
`formal/RollbackPreview-hold-broken.lean` reads the live tree of an interrupted fallback swap where the live name is.
Lean rejects `preview_reads_hold_as_live`.
`formal/RollbackPreview-other-broken.lean` reads the other tree of an interrupted fallback swap where that other name is.
Lean rejects `preview_reads_recovered_other`.
`formal/RollbackPreview-outbox-broken.lean` keeps an undelivered outbox event pending.
Lean rejects `preview_treats_pending_as_delivered`.
`formal/RollbackPreview-busy-broken.lean` lets a preview take a held lock.
Lean rejects `preview_refuses_a_held_lock`.
`formal/RollbackPreview.tla` models that preview and the commit that still rolls back.
`PreviewChangesNothing` says a preview leaves the swap, the journal and the ledger untouched.
`PreviewKeepsLockFile` says the lock step leaves the lock files as they are.
`PreviewMatchesRefusal` says a preview of a run that cannot roll back exits 2.
`PreviewNamesRestore` says a successful preview of a complete run names the restore.
`CommitStillRollsBack` says a commit of a complete run still swaps and writes the journal.
`PreviewRecoversHold` says a preview reads an interrupted fallback hold as recovered.
`PreviewAssumesDelivery` says a preview of a complete run exits 0 when outbox events are undelivered.
`formal/RollbackPreview.cfg` sets `WriteOnPreview`, `AcceptRefused`, `SkipRestore`, `SkipCommitWrite`, `CreateLock`, `IgnoreHold` and `RefusePending` to false.
`zig build formal` runs that config.
`formal/RollbackPreview-write.cfg` sets `WriteOnPreview` to true.
That run violates `PreviewChangesNothing`.
`formal/RollbackPreview-accept.cfg` sets `AcceptRefused` to true.
That run violates `PreviewMatchesRefusal`.
`formal/RollbackPreview-skip.cfg` sets `SkipRestore` to true.
That run violates `PreviewNamesRestore`.
`formal/RollbackPreview-commit.cfg` sets `SkipCommitWrite` to true.
That run violates `CommitStillRollsBack`.
`formal/RollbackPreview-lock.cfg` sets `CreateLock` to true.
That run violates `PreviewKeepsLockFile`.
`formal/RollbackPreview-lock.cfg` writes the lock file in the lock step.
`formal/RollbackPreview-hold.cfg` sets `IgnoreHold` to true.
That run violates `PreviewRecoversHold`.
`formal/RollbackPreview-hold.cfg` reads an interrupted fallback hold as it sits on disk.
`formal/RollbackPreview-pending.cfg` sets `RefusePending` to true.
That run violates `PreviewAssumesDelivery`.
`formal/RollbackPreview-pending.cfg` refuses a complete run whose outbox still holds events.
`formal/RollbackPreview.lean` also covers `previewStage` in `zig/run.zig` and `PreviewDisk.recover` in `zig/swap.zig`.
A chain preview recovers an interrupted fallback hold of the live pair after it recovers the adjacent pairs.
`formal/RollbackPreview-chain-broken.lean` skips the live pair once the chain has more than one run.
The broken file keeps `chain_preview_recovers_the_live_hold` word for word.
Lean rejects that theorem because a chain of more than one run leaves the live pair on the original name.
`formal/RollbackChain.tla` covers the same chain.
`formal/RollbackChain.cfg` sets `SkipLive` to false.
`formal/RollbackChain-skip.cfg` sets `SkipLive` to true.
That run violates `ChainPreviewRecoversLive`.

`formal/RollbackPreview.lean` also covers the swap intents of a chain preview.
`rollbackIntent` is the exit status of `rollbackTo` over a chain whose first `done` pairs already hold their own trees.
`rollbackTo` clears the intents of those pairs and reads the intent of every later pair before its swap.
`chain_preview_matches_rollback_on_swap_intents` proves the chain preview exits as `rollbackTo` does for every chain.
A chain preview refuses an unreadable swap intent on a later retired path.
A chain preview refuses a directory at the intent name of a done pair, which `rollbackTo` cannot clear.
A chain preview clears an unreadable intent on a done pair, as `rollbackTo` does.
After an earlier pair would exchange, the later pair reads its intent against the exchanged entries.
An entry that sits on a hold is read from that hold.
A chain preview writes nothing while it reads those intents.
A refused chain preview prints no would-undo line.
`formal/RollbackPreview-intent-broken.lean` leaves the intents of the pairs to swap unread.
Lean rejects `chain_preview_refuses_an_unreadable_swap_intent` because `chainIntent 2 Intent.unreadable false = 2` is false.
`formal/RollbackPreview-clear-broken.lean` leaves the intents of the done pairs unread.
Lean rejects `chain_preview_refuses_an_intent_it_cannot_clear` because `chainIntentWith 1 [Intent.directory, Intent.absent, Intent.absent] false false = 2` is false.
`formal/RollbackPreview-intent-done-broken.lean` reads a done pair's intent as a swap would.
Lean rejects `chain_preview_clears_an_unreadable_done_intent` because `chainDone Intent.unreadable false = 0` is false.
`formal/RollbackPreview-intent-hold-broken.lean` reads a recovered hold as the original name.
Lean rejects `chain_preview_reads_a_recovered_hold` because `heldEntry Seat.hold = "hold"` is false.
`formal/RollbackPreview-intent-exchange-broken.lean` reads the later intent against the entries from before the exchange.
Lean rejects `chain_preview_reads_the_exchanged_entry` because `exchangedEntry true = "exchanged"` is false.
`formal/RollbackPreview-intent-disk-broken.lean` reads the original name for a later pair.
Lean rejects `chain_preview_reads_the_entry_on_the_disk` because `intentEntry true Seat.hold = "exchanged"` is false.
`formal/RollbackPreview-intent-undo-broken.lean` prints a would-undo line for a refusal.
Lean rejects `chain_preview_refusal_names_no_undo` because `chainUndo (chainIntent 2 Intent.unreadable false) = false` is false.
`formal/RollbackIntent.tla` covers the same swap intents over every chain of three pairs and every done prefix.
`ChainPreviewMatchesRollback` states that the preview exits as `rollbackTo` does.
`formal/RollbackIntent.cfg` sets `SkipIntent`, `SkipClear`, `ReadDone`, `IgnoreHold`, `SkipExchange` and `PrintUndo` to false.
`formal/RollbackIntent-skip.cfg` sets `SkipIntent` to true.
That run violates `ChainPreviewRefusesUnreadableIntent`.
`formal/RollbackIntent-clear.cfg` sets `SkipClear` to true.
That run violates `ChainPreviewRefusesUnclearableIntent`.
`formal/RollbackIntent-done.cfg` sets `ReadDone` to true.
That run violates `ChainPreviewClearsUnreadableDoneIntent`.
`formal/RollbackIntent-hold.cfg` sets `IgnoreHold` to true.
That run violates `ChainPreviewReadsHold`.
`formal/RollbackIntent-exchange.cfg` sets `SkipExchange` to true.
That run violates `ChainPreviewReadsExchanged`.
`formal/RollbackIntent-undo.cfg` sets `PrintUndo` to true.
That run violates `ChainPreviewRefusalNamesNoUndo`.
`formal/RollbackPreview-match-broken.lean` reads only a directory at the intent name of a later pair.
Lean rejects `chain_preview_matches_rollback_on_swap_intents` because an unreadable later intent is left unread.
`formal/RollbackPreview-intent-writes-broken.lean` writes while a chain preview reads the swap intents.
Lean rejects `chain_preview_intent_writes_nothing` because `chainIntentWrites true = false` is false.
`formal/RollbackIntent-match.cfg` sets `SkipIntent` to true.
That run violates `ChainPreviewMatchesRollback`.
`formal/RollbackIntent-writes.cfg` sets `WriteIntent` to true.
That run violates `ChainPreviewIntentWritesNothing`.
`formal/RollbackPreview.lean` also covers a one-run preview of a tree that is already restored.
`restored_preview_refuses_a_directory_intent` proves that preview refuses a directory at the swap intent.
`formal/RollbackPreview-restored-broken.lean` leaves that directory unread.
Lean rejects `restored_preview_refuses_a_directory_intent` because `restoredIntent Intent.directory false = 2` is false.
`one_run_preview_matches_rollback_refusal` proves that a one-run preview prints the refusal `rollbackRun` prints, whether or not the tree is already restored.
A failed step of `rollbackRun` falls back to `restorePublished`, so a directory at the swap intent ends with the refusal of `restorePublished`.
`formal/RollbackPreview-refusal-broken.lean` keeps the first refusal for that directory.
Lean rejects `one_run_preview_matches_rollback_refusal` because `previewRefusal true Intent.directory false = rollbackRefusal true Intent.directory` is false.
`formal/RestoredIntent.tla` covers the same one-run preview of a restored tree and of a tree that is not yet restored.
`OneRunPreviewMatchesRollback` states that the preview exits and refuses as `rollbackRun` does.
`one_run_preview_reports_a_failed_restore` proves that a one-run preview prints the refusal of `restorePublished` when that restore cannot put a pair back.
`formal/RollbackPreview-stuck-broken.lean` keeps the first refusal of that failed step.
Lean rejects `one_run_preview_reports_a_failed_restore` because `previewStuck true true false = rollbackStuck true true` is false.
`formal/RestoredIntent.cfg` sets `SkipClear`, `BareMessage` and `SkipStuck` to false.
`formal/RestoredIntent-broken.cfg` sets `SkipClear` to true.
That run violates `RestoredPreviewRefusesDirectoryIntent`.
`formal/RestoredIntent-message.cfg` sets `BareMessage` to true.
That run violates `OneRunPreviewMatchesRollback`.
`formal/RestoredIntent-stuck.cfg` sets `SkipStuck` to true.
That run violates `OneRunPreviewMatchesRollback`.

`formal/UnlinkIntent.lean` and `formal/UnlinkIntent.tla` cover `previewUnlinkIntent` in `zig/swap.zig`.
`preview_unlink_matches_unlinkat` proves that the preview reports the errno `unlinkat` would return for a swap-intent name.
`preview_unlink_names_an_immutable_parent` proves that an immutable parent gives Errno 1 before its mode gives Errno 13.
`formal/UnlinkIntent-broken.lean` keeps `preview_unlink_matches_unlinkat` word for word and names only a directory.
Lean rejects `preview_unlink_matches_unlinkat`.
`preview_unlink_keeps_a_missing_parent` proves that a missing parent stays success for the preview and for `unlinkat`.
`formal/UnlinkIntent-parent-broken.lean` keeps that theorem word for word and reports a directory for a missing parent.
Lean rejects `preview_unlink_keeps_a_missing_parent`.
`formal/UnlinkIntent.cfg` sets `DirectoryOnly`, `SkipMissingParent` and `MissingFirst` to false.
`formal/UnlinkIntent-broken.cfg` sets `DirectoryOnly` to true and `SkipMissingParent` to false.
That run violates `PreviewUnlinkMatchesUnlinkat`.
`formal/UnlinkIntent-parent.cfg` sets `SkipMissingParent` to true and `DirectoryOnly` to false.
That run violates `MissingParentStaysSuccess`.

`preview_unlink_keeps_a_missing_name` proves that a missing swap-intent name stays success on a writable mount.
`formal/UnlinkIntent-missing-broken.lean` keeps that theorem word for word and returns Errno 2 from `unlinkErrno` and `previewErrno` when the name is missing and the parent is present.
Lean rejects `preview_unlink_keeps_a_missing_name`.
`preview_unlink_names_a_read_only_mount_for_a_missing_name` proves that a missing swap-intent name on a read-only mount gives Errno 30, because `unlinkat` checks the mount before it looks the name up.
`formal/UnlinkIntent-rofs-broken.lean` keeps that theorem word for word and reads a missing name before the read-only mount.
Lean rejects `preview_unlink_names_a_read_only_mount_for_a_missing_name`.
`ReadOnlyMissingIntentIsErofs` says that a missing swap-intent name on a read-only mount gives Errno 30 for the preview and for `unlinkat`.
`formal/UnlinkIntent-rofs-broken.cfg` sets `MissingFirst` to true.
That run violates `ReadOnlyMissingIntentIsErofs`.
`formal/UnlinkIntent-type-broken.cfg` sets `BadErrno` to true.
That run violates `TypeOK`.
`formal/ReadHashed-type-broken.cfg` sets `LosePhase` to true.
That run violates `TypeOK`.
`formal/ModuleFile-land-broken.lean` refuses a chunk that lands on the cap and still accepts the exact cap.

`formal/ClosedParent.lean` and `formal/ClosedParent.tla` cover a parent that cannot accept a new name, for `previewSwap` and `previewHoldRename` in `zig/swap.zig`, `previewModuleLine`, `previewLinkLine`, `previewJournalWrite` and `previewRestorePublished` in `zig/run.zig`, `previewRetire` in `zig/admin.zig`, `previewRollback` in `zig/forward.zig`, and `preview` in `zig/rootlock.zig`.
That parent holds the tree, the module file, a module link, a fallback hold, the journal, a lock file or a missing state root.
`preview_parent_matches_rollback` proves that the preview gives the errno `rollback` gives for a writable parent and for a parent of mode 0555.
`preview_names_a_closed_parent` proves that the preview names Errno 13 for that parent.
`preview_closed_parent_exits_2` proves that the preview exits as `rollback` does.
`preview_leaves_a_missing_lock_missing` proves that a preview leaves a missing lock file missing.
`preview_lock_matches_rollback_on_a_missing_lock` proves that the preview of a missing lock file gives the errno `rollback` gives.
`preview_restore_refusal_matches_rollback` proves that a preview of a refused undo prints the restore failure exactly when `rollback` prints it.
`preview_names_the_restore_of_a_closed_run_directory` proves that a run directory of mode 0555 gives that restore failure.
`preview_names_the_restore_of_a_restored_tree` proves the same for a tree that is already restored under a closed parent, when the module file cannot be restored.
`formal/ClosedParent-broken.lean` keeps those theorems word for word and leaves the parent's write permission unread.
Lean rejects `preview_parent_matches_rollback`.
`formal/ClosedParent-lock-broken.lean` keeps those theorems word for word and creates a missing lock file.
Lean rejects `preview_leaves_a_missing_lock_missing`.
`formal/ClosedParent-restore-broken.lean` keeps those theorems word for word and leaves the restore after a refused undo unread.
Lean rejects `preview_names_the_restore_of_a_restored_tree`.
`formal/ClosedParent.cfg` sets `SkipParent`, `CreateLock`, `SkipRestore` and `BadErrno` to false.
`formal/ClosedParent-broken.cfg` sets `SkipParent` to true.
That run violates `PreviewMatchesRollback`.
`formal/ClosedParent-refuses-broken.cfg` sets `SkipParent` to true.
That run violates `ClosedParentRefuses`.
`formal/ClosedParent-lock-broken.cfg` sets `CreateLock` to true.
That run violates `MissingLockStaysMissing`.
`formal/ClosedParent-restore-broken.cfg` sets `SkipRestore` to true.
That run violates `RestoreRefusalMatches`.
`formal/ClosedParent-type-broken.cfg` sets `BadErrno` to true.
That run violates `TypeOK`.

`formal/GoldenCli.lean` covers `labelName` and `settle` in `tests/golden_cli.zig`, `versionShape` in that file, `carries` in `tests/build_version.zig`, and the prepare, bwrap and unshare answers in `tests/golden_double.zig`.
A label is lowercased, and each run of other characters becomes one hyphen, with hyphens at either end removed.
The first use of that name is the name itself.
A later use appends a hyphen and the count, so the second use of `status` is `status-2`.
`Status, four journals` names `status-four-journals`, and a second use names `status-four-journals-2`.
`status --json, four journals` names `status-json-four-journals`.
A comparison that matches the golden file leaves the difference count unchanged.
A comparison that differs adds one.
`versionShape` accepts a line that starts with `eb-staged-rebuild`, then three numeric components, a space, an opening parenthesis, and ends with a closing parenthesis.
`carries` accepts `--version` only when the line starts with `eb-staged-rebuild 0.0.0-check (` and ends with `, 0123abc)`.
`prepare-fails` and `prepare-later-fails` exit 42.
`prepare-ok` and `prepare-later-ok` exit 0, and `prepare-ok` adds one to its count.
`bwrap --version` prints `bubblewrap 0.11.0` and exits 0, and that answer wins when the failure flag is also set.
A failing bwrap exits 1 with the user-namespace refusal.
A failing unshare exits 1, and any other unshare is replaced by the real unshare.
`formal/GoldenCli-broken-label.lean` keeps the slugged name and drops the count suffix.
Lean rejects `second_label_is_numbered` because `goldenName "status" 2 = "status-2"` is false.
`formal/GoldenCli-broken-version.lean` accepts a version line that omits the commit.
Lean rejects `missing_commit_is_refused` because `versionAccepted true false = false` is false.
`formal/GoldenCli-broken-diff.lean` counts a matching comparison as a difference.
Lean rejects `a_match_keeps_the_count` because `settled true 2 = 2` is false.
`formal/GoldenCli-broken-bwrap.lean` lets the failure flag win over `--version`.
Lean rejects `bwrap_version_wins_over_failure` because that call is answered as a failure.
`formal/GoldenCli-broken-prepare.lean` makes `prepare-fails` exit 0.
Lean rejects `prepare_fails_exits_42` because `prepareExit "prepare-fails" = some 42` is false.
The Temporal Logic of Actions model `formal/GoldenCli.tla` covers the same label count, the same version check, the same difference count, and the `prepare-ok` counter.
`NameFollowsCount` says the stored name equals the number of times it has been settled.
`VersionNeedsBoth` says an accepted version line carried both the rewritten version and the commit.
`MatchKeepsCount` says a run of matching comparisons leaves the difference count at zero, and a run of differing comparisons makes the count equal the number of comparisons.
`CountAdvances` says the `prepare-ok` count equals the number of times it ran.
`formal/GoldenCli.cfg` sets `ReuseName`, `IgnoreCommit`, `AlwaysDiff`, `FreezeCount` and `LoseDiff` to false.
`zig build formal` runs that config.
`formal/GoldenCli-broken-label.cfg` sets `ReuseName` to true.
That run violates `NameFollowsCount`.
`formal/GoldenCli-broken-version.cfg` sets `IgnoreCommit` to true.
That run violates `VersionNeedsBoth`.
`formal/GoldenCli-broken-diff.cfg` sets `AlwaysDiff` to true.
That run violates `MatchKeepsCount`.
`formal/GoldenCli-broken-count.cfg` sets `FreezeCount` to true.
That run violates `CountAdvances`.
`TypeOK` says the label count, the stored name, the difference count, the version flags and the prepare counter stay inside the model.
`formal/GoldenCli-broken-type.cfg` sets `LoseDiff` to true.
That run violates `TypeOK`.

`formal/ToolPath.lean` covers `toolSource` in `tests/golden_cli.zig` and the golden-cli step in `build.zig`.
`toolSource` returns `TOOL_BIN` when that variable is set, including an empty value.
When `TOOL_BIN` is unset, `toolSource` returns the emitted binary `tool_path`.
The golden-cli step leaves the install step out, so `zig build golden-cli` leaves `zig-out/bin/eb-staged-rebuild` unchanged.
`formal/ToolPath-broken-override.lean` ignores `TOOL_BIN` and returns the emitted binary.
Lean rejects `override_is_the_tool` on that file.
`formal/ToolPath-broken-unset.lean` sends an unset `TOOL_BIN` to `zig-out/bin/eb-staged-rebuild`.
Lean rejects `unset_tool_is_the_emitted_binary` because that call returns `zig-out/bin/eb-staged-rebuild`.
`formal/ToolPath-broken-install.lean` makes the golden-cli step depend on the install step.
Lean rejects `golden_cli_leaves_the_installed_binary` because that step writes the emitted binary over the installed binary.
The Temporal Logic of Actions model `formal/ToolPath.tla` covers a set `TOOL_BIN`, an unset `TOOL_BIN`, and the installed binary.
`OverrideWins` says a set `TOOL_BIN` is the binary the golden command-line tests run.
`UnsetUsesEmitted` says an unset `TOOL_BIN` runs the emitted binary.
`InstalledStays` says the installed binary stays the release binary after the golden-cli step.
`formal/ToolPath.cfg` sets `IgnoreOverride`, `FallbackInstalled`, `InstallOnGolden` and `LoseChosen` to false.
`zig build formal` runs that config.
`formal/ToolPath-broken-override.cfg` sets `IgnoreOverride` to true.
That run violates `OverrideWins`.
`formal/ToolPath-broken-unset.cfg` sets `FallbackInstalled` to true.
That run violates `UnsetUsesEmitted`.
`formal/ToolPath-broken-install.cfg` sets `InstallOnGolden` to true.
That run violates `InstalledStays`.
`TypeOK` says the override, the emitted binary, the installed binary, the chosen binary and the run counter stay inside the model.
`formal/ToolPath-broken-type.cfg` sets `LoseChosen` to true.
That run violates `TypeOK`.

`formal/CanonicalPath.lean` covers `canonical` and `absolute` in `tests/golden_cli.zig` for `TOOL_BIN`, `GOLDEN_REPO` and `GOLDEN_DOUBLE`.
When `Io.Dir.realPathFileAbsoluteAlloc` fails, `canonical` returns an arena duplicate of the caller's path.
`Environ.Map.put` copies the new value and frees the old environment-map value, so a missing absolute path keeps its text after `TOOL_BIN`, `GOLDEN_REPO` or `GOLDEN_DOUBLE` is stored again.
`formal/CanonicalPath-broken-alias.lean` returns the caller's slice when the path is missing.
Lean rejects `missing_absolute_tool_bin_keeps_its_path` because that slice is freed when the environment map stores the path again.
`formal/CanonicalPath-broken-existing.lean` leaves an existing path in the caller's cell.
Lean rejects `existing_absolute_path_is_arena_owned` because that path stays in the environment cell.
The Temporal Logic of Actions model `formal/CanonicalPath.tla` covers a missing absolute `TOOL_BIN`, `GOLDEN_REPO` and `GOLDEN_DOUBLE`.
`MissingPathKeepsText` says a missing absolute path keeps its text after the environment map stores that path again.
`MissingPathIsArenaOwned` says a missing absolute path is an arena allocation after `canonical`.
`ExistingPathIsArenaOwned` says an existing absolute path is an arena allocation after `canonical`.
`formal/CanonicalPath.cfg` sets `CopyMissing` and `CopyFound` to true and `LoseHeld` to false.
`zig build formal` runs that config.
`formal/CanonicalPath-broken-alias.cfg` sets `CopyMissing` to false and `CopyFound` to true.
That run violates `MissingPathKeepsText`.
`formal/CanonicalPath-broken-owner.cfg` sets `CopyMissing` to false and `CopyFound` to true.
That run violates `MissingPathIsArenaOwned`.
`formal/CanonicalPath-broken-existing.cfg` sets `CopyFound` to false and `CopyMissing` to true.
That run violates `ExistingPathIsArenaOwned`.
`TypeOK` says the phase, the name, the found flag, the held cell and the stored bytes stay inside the model.
`formal/CanonicalPath-broken-type.cfg` sets `LoseHeld` to true.
That run violates `TypeOK`.

`formal/JsonEscape.lean` covers `dumpString` and `appendHex4` in `tests/golden_double.zig` and `jsonString` in `tests/golden_cli.zig`.
`jsonString` calls `dumpString`.
`escape` writes the bytes `dumpString` writes for one code point.
`encodeBytes` walks a byte string the way `dumpString` does.
A quote, a backslash, a backspace, a form feed, a newline, a carriage return and a tab take their two-byte escapes.
Other controls below U+0020 and U+007F take `\u00XX`.
A code point from U+0080 through U+FFFF takes `\uXXXX`.
A code point above U+FFFF takes a surrogate pair.
`formal/JsonEscape-broken-tab.lean` copies a tab through.
Lean rejects `short_controls_use_their_letters` on that file.
`formal/JsonEscape-broken-delete.lean` copies U+007F through.
Lean rejects `other_controls_use_hex` on that file.
`formal/JsonEscape-broken-latin.lean` copies a code point from U+0080 through U+FFFF unchanged.
Lean rejects `non_ascii_uses_hex` on that file.
`formal/JsonEscape-broken-pair.lean` writes one `\uXXXX` escape for a code point above U+FFFF.
Lean rejects `above_ffff_is_a_surrogate_pair` on that file.
`hex_digits_are_lowercase` says U+000B is `\u000b` and U+001F is `\u001f`.
`formal/JsonEscape-broken-hex.lean` writes the four digits of a `\u` escape in decimal.
Lean rejects `hex_digits_are_lowercase` on that file.
`invalid_bytes_use_hex` says a byte that is not valid UTF-8 takes `\u00XX`.
That byte is an invalid lead byte, a truncated sequence, or a sequence `utf8Decode` refuses.
`formal/JsonEscape-broken-byte.lean` copies that byte through.
Lean rejects `invalid_bytes_use_hex` on that file.
`bytes_follow_escape` says a valid UTF-8 sequence takes the escape of its code point.
`formal/JsonEscape-broken-utf8.lean` escapes each byte of a valid UTF-8 sequence on its own.
Lean rejects `bytes_follow_escape` on that file.
The Temporal Logic of Actions model `formal/JsonEscape.tla` covers the same escapes of `dumpString` and `jsonString`.
`ShortEscapes` says a quote, a backslash and the five short controls take their two-byte escapes.
`OtherControls` says other controls below U+0020 and U+007F take `\u00XX`.
`NonAscii` says a code point from U+0080 through U+FFFF takes `\uXXXX`.
`AstralPair` says a code point above U+FFFF takes a surrogate pair.
`LowerHex` says U+000B is `\u000b` and U+001F is `\u001f`.
`InvalidBytes` says a byte that is not valid UTF-8 takes `\u00XX`.
`ByteWalk` says a valid UTF-8 sequence takes the escape of its code point.
`formal/JsonEscape.cfg` sets `RawTab`, `RawDelete`, `RawLatin`, `OneEscape`, `LoseOut`, `DecimalHex`, `RawByte` and `SplitBytes` to false.
`zig build formal` runs that config, which finds 114 initial states, 342 generated states and 228 distinct states.
`formal/JsonEscape-broken-tab.cfg` sets `RawTab` to true.
That run violates `ShortEscapes`.
`formal/JsonEscape-broken-delete.cfg` sets `RawDelete` to true.
That run violates `OtherControls`.
`formal/JsonEscape-broken-latin.cfg` sets `RawLatin` to true.
That run violates `NonAscii`.
`formal/JsonEscape-broken-pair.cfg` sets `OneEscape` to true.
That run violates `AstralPair`.
`TypeOK` says the code point, the written bytes, the done flag, the input bytes and the encoded string stay inside the model.
`formal/JsonEscape-broken-type.cfg` sets `LoseOut` to true.
That run violates `TypeOK`.
`formal/JsonEscape-broken-hex.cfg` sets `DecimalHex` to true.
That run violates `LowerHex`.
`formal/JsonEscape-broken-byte.cfg` sets `RawByte` to true.
That run violates `InvalidBytes`.
`formal/JsonEscape-broken-utf8.cfg` sets `SplitBytes` to true.
That run violates `ByteWalk`.

`formal/PrepareContext.lean` covers `preparePolicy` in `tests/golden_double.zig` when the double is `prepare-context`.
Each entry of `prepareContext` is whether `linux.chmod` succeeded and the mode of that staged path before it.
`stagedMode` is 488, which is mode 0750.
A failed `linux.chmod` ends `prepareContext` with exit 1 and leaves that staged path and the later ones at their modes.
A successful `linux.chmod` sets that staged path to 488.
`failed_chmod_exits_1` says a failed `linux.chmod` after a successful one exits 1.
`successful_chmod_sets_mode_0750` says a successful `linux.chmod` on a path at mode 0755 leaves it at 488.
`formal/PrepareContext-broken-failure.lean` returns 0 after a failed `linux.chmod`.
Lean rejects `failed_chmod_exits_1` because `(prepareContext [(true, 493), (false, 493)]).exit = 1` is false.
`formal/PrepareContext-broken-mode.lean` keeps the mode a staged path had before a successful `linux.chmod`.
Lean rejects `successful_chmod_sets_mode_0750` because `(prepareContext [(true, 493)]).modes = [488]` is false.
The Temporal Logic of Actions model `formal/PrepareContext.tla` covers the same `prepare-context` walk over two staged paths.
`FailedChmodFails` says a failed `linux.chmod` leaves the exit at 1.
`SuccessfulChmodSetsMode` says each staged path whose `linux.chmod` succeeded is at 488, and a run with no failed `linux.chmod` exits 0.
`formal/PrepareContext.cfg` sets `IgnoreFailure`, `KeepMode` and `LoseExit` to false.
`zig build formal` runs that config, which finds 4 initial states, 14 generated states and 10 distinct states.
`formal/PrepareContext-broken-failure.cfg` sets `IgnoreFailure` to true.
That run violates `FailedChmodFails`.
`formal/PrepareContext-broken-mode.cfg` sets `KeepMode` to true.
That run violates `SuccessfulChmodSetsMode`.
`TypeOK` says the outcomes, the index, the exit, the modes, the changed flags, the failed flag and the done flag stay inside the model.
`formal/PrepareContext-broken-type.cfg` sets `LoseExit` to true.
That run violates `TypeOK`.

`formal/Unpublished.lean` covers `unpublished` and `printUnpublished` in `zig/generations.zig`.
`every_listed_generation_is_unpublished` holds for the sample.
`every_listed_generation_is_unpublished_any` holds for any list of generations.
`formal/Unpublished-broken-listed.lean` lists an on-disk generation that was published.
`every_listed_generation_is_unpublished` and `every_listed_generation_is_unpublished_any` stay word for word.
Lean rejects that file because `listed` keeps a generation that was published.
`formal/Unpublished.tla` is the Temporal Logic of Actions model of the listing.
`EveryListedIsUnpublished` says each listed run is an on-disk unpublished generation.
`WritesNothing` says the state root and the generation set stay as the listing started.
`formal/Unpublished.cfg` checks those invariants.
`formal/Unpublished-broken-write.cfg` writes the state root after the listing.
That run violates `WritesNothing`.
`formal/Unpublished-broken-listed.cfg` lists a published generation.
That run violates `EveryListedIsUnpublished`.
`formal/Unpublished-broken-type.cfg` sets `LosePhase` to true.
That run violates `TypeOK`.
`a_relative_state_root_lists_an_absolute_path` says `unpublished` builds an absolute path from a relative state root and from an absolute state root.
`formal/Unpublished-broken-path.lean` joins `generations` and the run id to the state root as given.
Lean rejects `a_relative_state_root_lists_an_absolute_path`.
`an_atime_change_leaves_the_state_record` says an atime change leaves the unchanged-state record as it was.
`formal/Unpublished-broken-atime.lean` keeps atime in that record.
Lean rejects `an_atime_change_leaves_the_state_record`.
`a_ctime_change_moves_the_state_record` says a ctime change moves that record.
`formal/Unpublished-broken-ctime.lean` leaves ctime out of that record.
Lean rejects `a_ctime_change_moves_the_state_record`.
`a_state_root_prefix_takes_the_next_token` says `listShowsNewOptions` takes the token after a unique prefix of `--state-root` as that option's value, and that `--state-root=VALUE` leaves the next token as an option.
`formal/Unpublished-broken-prefix.lean` takes a value only after the exact option `--state-root`.
Lean rejects `a_state_root_prefix_takes_the_next_token`.
`an_option_prefix_shows_the_new_options` says a unique prefix of `--help` or `--unpublished` shows the new options unless it is the value of `--state-root`.
`formal/Unpublished-broken-option-prefix.lean` shows the new options only for the exact `-h`, `--help` and `--unpublished`.
Lean rejects `an_option_prefix_shows_the_new_options`.
`unpublished_journals_come_from_the_absolute_state_root` says `list --unpublished` reads the run journals from the absolute state root that `unpublished` joins `generations` onto, and that `list` without `--unpublished` reads the state root as given.
`formal/Unpublished-broken-root.lean` reads the unpublished journals from the state root as given.
`formal/Unpublished-broken-plain.lean` reads the plain listing from the absolute state root.
Lean rejects `unpublished_journals_come_from_the_absolute_state_root`.
Each broken Lean file keeps its theorem word for word.
`formal/UnpublishedPath.tla` is the Temporal Logic of Actions model of the unpublished path.
`UnpublishedPathIsAbsolute` says that path is absolute.
`formal/UnpublishedPath.cfg` generates 6 states and finds 4 distinct states.
`formal/UnpublishedPath-broken-relative.cfg` sets `KeepRelative` to true and violates `UnpublishedPathIsAbsolute`.
`formal/UnpublishedRecord.tla` is the Temporal Logic of Actions model of the unchanged-state records.
`CtimeMovesRecord` says a ctime change moves the record.
`AtimeLeavesRecord` says an atime change leaves the record.
`formal/UnpublishedRecord.cfg` generates 9 states and finds 6 distinct states.
`formal/UnpublishedRecord-broken-ctime.cfg` sets `DropCtime` to true and violates `CtimeMovesRecord`.
`formal/UnpublishedRecord-broken-atime.cfg` sets `KeepAtime` to true and violates `AtimeLeavesRecord`.
`formal/UnpublishedPrefix.tla` is the Temporal Logic of Actions model of `listShowsNewOptions`.
`PrefixTakesNextToken` says the token after `--state-root` or a unique prefix of it is its value.
`EqualsKeepsNextOption` says `--state-root=VALUE` leaves the next token as an option.
`OptionPrefixShowsNew` says a unique prefix of `--help` or `--unpublished` after `--state-root=VALUE` shows the new options.
`formal/UnpublishedPrefix.cfg` generates 90 states and finds 60 distinct states.
`formal/UnpublishedPrefix-broken-exact.cfg` sets `ExactStateRoot` to true and violates `PrefixTakesNextToken`.
`formal/UnpublishedPrefix-broken-equals.cfg` sets `EqualsTakesNext` to true and violates `EqualsKeepsNextOption`.
`formal/UnpublishedPrefix-broken-option.cfg` sets `ExactOptionsOnly` to true and violates `OptionPrefixShowsNew`.
`formal/UnpublishedRoot.tla` is the Temporal Logic of Actions model of the directory `cmdList` reads journals from.
`JournalsFromAbsoluteRoot` says `list --unpublished` reads journals from the absolute state root that `unpublished` joins `generations` onto.
`PlainListKeepsGivenRoot` says `list` without `--unpublished` reads the state root as given.
`formal/UnpublishedRoot.cfg` generates 9 states and finds 6 distinct states.
`formal/UnpublishedRoot-broken-given.cfg` sets `JournalsAsGiven` to true and violates `JournalsFromAbsoluteRoot`.
`formal/UnpublishedRoot-broken-plain.cfg` sets `PlainAbsolute` to true and violates `PlainListKeepsGivenRoot`.

`formal/StagedRuntime.lean` covers the runtime launches in `zig/builders.zig`, `zig/inuse.zig` and `zig/verify.zig`.
`verify` passes `python` to `LMOD_CMD`, and the model of `parsePython` reads `os.environ` assignments.
A bash assignment leaves `_LMFILES_` unset.
The builders child, the inuse holder and the Lmod double are Zig programs.
`descendLong` makes 25 directories of 180 bytes, and each step also adds the slash before that name.
`path_max` is 4096.
The names alone after 25 steps are past that page.
Zero steps stay inside the page.
`verify` accepts a load only when Lmod exited 0 and the parsed `_LMFILES_` value is the staged module file.
A failed exit, another module file, a bash line, or a deletion of `_LMFILES_` is refused.
`formal/StagedRuntime-broken-dialect.lean` asks Lmod through its bash output, and its parser keeps a bash assignment.
Lean rejects `verify_asks_lmod_in_python` because `lmodDialect = Dialect.python` is false.
`formal/StagedRuntime-broken-child.lean` starts Python for the inuse holder.
Lean rejects `inuse_holder_is_native` because `startsInterpreter Child.inuse = false` is false.
`formal/StagedRuntime-broken-load.lean` accepts a load without looking at the module file it named.
Lean rejects `other_module_file_is_refused` because `loadAccepted true [Stmt.set lmfiles otherFile] = false` is false.
`formal/StagedRuntime-broken-ready.lean` treats every length as past the page.
Lean rejects `no_ready_before_long_path` because `holderReady 0 = false` is false.
`formal/StagedRuntime-broken-builders.lean` starts Python for the builders child.
That model contradicts `builders_child_is_native`.
`formal/StagedRuntime-broken-lmod.lean` starts Python for the Lmod double.
That model contradicts `lmod_double_is_native`.
`formal/StagedRuntime-broken-short.lean` holds for zero steps.
That model contradicts `ready_after_long_path`.
`formal/StagedRuntime-broken-refused.lean` refuses every load.
That model contradicts `staged_load_is_accepted`.
`formal/StagedRuntime-broken-failed.lean` accepts a load whose exit status failed.
That model contradicts `failed_load_is_refused`.
The theorems in each broken file are the theorems of `formal/StagedRuntime.lean`, including `by decide`.
`formal/StagedRuntime.tla` is the Temporal Logic of Actions model of the same launches.
Launch, descent, the ready signal and the load are separate actions.
`PythonDialect` says the load word stays python.
`NativeChildren` says none of those launches is an interpreter.
`ReadyNeedsLongPath` says a ready signal has a path of at least 4096 bytes.
`ReadyAfterHold` says a signal after 25 steps is ready.
`AcceptedIsStaged` says an accepted load exited 0, named the staged file, and used the python dialect.
`formal/StagedRuntime.cfg` keeps those invariants.
`formal/StagedRuntime-broken-dialect.cfg` sets `BashDialect`.
The run violates `PythonDialect`.
`formal/StagedRuntime-broken-child.cfg` sets `InterpreterChild`.
The run violates `NativeChildren` when the inuse holder is launched.
`formal/StagedRuntime-broken-load.cfg` sets `AcceptOther`.
The run violates `AcceptedIsStaged`.
`formal/StagedRuntime-broken-ready.cfg` sets `ReadyEarly`.
The run violates `ReadyNeedsLongPath`.
`formal/StagedRuntime-broken-hold.cfg` sets `SkipReady`.
The run violates `ReadyAfterHold`.
`formal/StagedRuntime-broken-type.cfg` sets `LoseChild`.
The run violates `TypeOK`.

`formal/LuaQuote.lean` covers the Lua `%q` encoding that `tests/fake_lmod.zig` writes for every inserted name, value, module path and module name.
`common.lmod.parsePython` decodes that encoding back to the inserted bytes.
A quote, a backslash and a newline each take a backslash before them.
Other control bytes take a decimal escape, with three digits when the next byte is a digit.
`formal/LuaQuote-broken-quote.lean` writes a quote raw.
Lean rejects `quote_backslash_and_control_round_trip` because `decode (quote [113, 34, 98, 92, 99, 1, 100, 2, 49, 10, 102]) = some ([113, 34, 98, 92, 99, 1, 100, 2, 49, 10, 102], [])` is false.
`formal/LuaQuote-broken-slash.lean` writes a backslash raw.
Lean rejects `quote_backslash_and_control_round_trip` because `decode (quote [113, 34, 98, 92, 99, 1, 100, 2, 49, 10, 102]) = some ([113, 34, 98, 92, 99, 1, 100, 2, 49, 10, 102], [])` is false.
`formal/LuaQuote-broken-decimal.lean` writes a short decimal escape before a digit.
Lean rejects `control_before_digit_takes_three_digits` because `encode [2, 49] = [92, 48, 48, 50, 49]` is false.
`formal/LuaQuote-broken-head.lean` writes a digit before every encoded byte.
That model contradicts `encode_head`.
`formal/LuaQuote-broken-stop.lean` reads every following byte as part of a decimal escape.
That model contradicts `digits_stop`.
`formal/LuaQuote-broken-three.lean` reads four digits of a decimal escape.
That model contradicts `digits_three`.
`formal/LuaQuote-broken-escape.lean` drops the byte after a backslash.
That model contradicts `decodeBody_escape`.
`formal/LuaQuote-broken-plain.lean` drops a plain byte.
That model contradicts `decodeBody_plain`.
`formal/LuaQuote-broken-close.lean` refuses the closing quote.
That model contradicts `decodeBody_close`.
`formal/LuaQuote-broken-decode.lean` refuses every quoted string.
That model contradicts `lua_quote_round_trips`.
`formal/LuaQuote-broken-letter.lean` writes three digits for a control byte before a letter.
That model contradicts `control_before_letter_takes_short_escape`.
`formal/LuaQuote-broken-newline.lean` writes a newline as a decimal escape.
That model contradicts `newline_is_backslash_newline`.
The theorems in each broken file are the theorems of `formal/LuaQuote.lean`, including `by decide`.
`formal/LuaQuote.tla` is the Temporal Logic of Actions model of the same encoding.
`RoundTrip` says the decoded bytes are the inserted bytes.
`formal/LuaQuote.cfg` keeps `TypeOK` and `RoundTrip`.
`formal/LuaQuote-broken-quote.cfg` sets `RawQuote`.
The run violates `RoundTrip`.
`formal/LuaQuote-broken-slash.cfg` sets `RawSlash`.
The run violates `RoundTrip`.
`formal/LuaQuote-broken-decimal.cfg` sets `ShortDecimal`.
The run violates `RoundTrip`.

`formal/LuaQuote.lean` also reads a module-file literal with `readModule`, writes the bytes with Lua `%q`, and reads that output with `decode`.
`module_escapes_survive` says a quote, a backslash, a decimal escape, a newline escape and a tab escape in that literal survive into the decoded output.
`formal/LuaQuote-broken-module.lean` stops `readModule` at the first quote.
Lean rejects `module_escapes_survive` because `relay moduleLiteral = some ([113, 34, 98, 92, 99, 1, 100, 2, 49, 101, 10, 102, 9, 103], [])` is false.
`formal/LuaQuote.tla` quotes each source of length at most three, reads that quote with `ReadModule`, and checks `ModuleSurvives`.
`ModuleSurvives` says the decoded output equals that source.
`formal/LuaQuote-broken-module.cfg` sets `StopAtQuote`.
The run violates `ModuleSurvives`.
`formal/LuaQuote-broken-type.cfg` sets `LosePhase`.
The run violates `TypeOK`.
`formal/FuzzInputs.lean` covers the fuzz step and the parsers it checks.
`staysInside` is in `zig/fuzz_scratch.zig`, and the `fuzz` step is in `build.zig`.
`parseRoot` and `replacePath` are in `zig/modulefile.zig`.
`loadJournalFd` is in `zig/main.zig`, and `loadConfig` is in `zig/publish.zig`.
`classifyUnder` is in `zig/pathwalk.zig`.
`unescape` is in `zig/inuse.zig`, and `str` is in `zig/pyfmt.zig`.
`formal/FuzzInputs.lean` has 19 theorems.
The vocabulary is in `formal/ComparatorChallenges/Model.lean`.
Each theorem has one `formal/FuzzInputs-broken-*.lean` file.
That file changes the model and keeps every theorem of `formal/FuzzInputs.lean`.
`formal/ComparatorChallenges/` states the same 19 theorems as Comparator challenges.
`zig build comparator` checks those challenges.

`formal/FuzzInputs.tla` models the fuzz step and the scratch gate.
It also models the journal schema, the ledger configuration paths and the rewrite marker.
`formal/FuzzInputs.cfg` checks `TypeOK` and seven invariants.
Each invariant has one `formal/FuzzInputs-broken-*.cfg` that violates it.

`oracle_follows_masked_boundary` in `formal/FuzzInputs.lean` compares `oracleModel` with `replaceModel`.
`replaceModel` masks each existing new root with the zero byte before it reads the byte after an old root.
`oracleModel` reads that existing new root as open.
`formal/FuzzInputs-broken-oracle.lean` makes `oracleModel` read an existing new root as a path byte.
`formal/ReplaceOracle.tla` models the same boundary on every text of four cells.
`formal/ReplaceOracle.cfg` checks `TypeOK`, `OracleAgrees`, `MaskedBoundaryRewrites` and `PathBoundaryKeeps`.
Each of those four invariants has one `formal/ReplaceOracle-broken-*.cfg` that violates it.

`formal/ListSize.lean` covers the size accounting in `zig/listsize.zig`.
It also covers `sizeOption` in `zig/main.zig`.
`link_adds_nothing` says a symbolic link adds no bytes.
`second_name_counted_once` says a second name of one inode adds no bytes.
`other_mount_adds_nothing` says a child on another mount or a child mount root adds no bytes.
`total_is_sum_of_listed` says the total grows by each listed size.
`plain_listing_without_size` says a line without `--size` is the existing line and a line with `--size` gains the bytes.
`short_s_stays_state_root` says `--s` stays a prefix of `--state-root`.
`finished_walks_leave_no_ledger` says the ledger of each finished tree walk is freed.
`formal/ComparatorChallenges/ListSize.lean` states the same seven theorems for Comparator.
`formal/ListSize.tla` checks `TypeOK` and the same six properties over every listing of three entries.
One of the six pool entries is a regular file on the listed mount and a mount root, so `OtherMountAddsNothing` leaves that file out.
`OnMount` is the clause shared by `counts` and `enters`: on the listed mount and not a mount root.
Each property has one `formal/ListSize-broken-*.cfg` that violates it.
`formal/ListWalk.tla` opens and closes three tree walks and checks `TypeOK` and `FinishedWalksLeaveNoLedger`.
`FinishedWalksLeaveNoLedger` says a closed walk holds no ledger.
Each of those two invariants has one `formal/ListWalk-broken-*.cfg` that violates it.

`formal/Unfinished.lean` covers `next`, `select`, `selectAmong` and `targetLanded` in `zig/unfinished.zig`.
It also covers `cmdStatus` and `unfinishedOption` in `zig/main.zig`.
`every_state_is_classified` says which kind and state pairs of a journal still need an operator.
It compares `uNext` with `uNeeds` in `formal/ComparatorChallenges/UnfinishedModel.lean`.
`EveryStateIsClassified` likewise compares `NextOf` with `Needs`.
`resume_states_name_resume` says a journal names `resume` exactly when it is a rebuild journal in a state that `resumeLocked` in `zig/run.zig` rebuilds or publishes, and it records no stop.
`interrupted_rollback_names_rollback` says an interrupted rollback names `rollback`, and `rollback --to` when the journal records a target.
`selected_is_ordered_subset` says the listed journals are a subsequence of the full list.
`selected_holds_every_unfinished` says every unfinished journal of the full list is listed, and no other.
`plain_status_without_unfinished` says `status` without `--unfinished` lists every journal.
`only_full_unfinished_option` says only the full name `--unfinished` selects the option.
`landed_stop_names_intervention` says a rebuild journal with `landed_stopped` names intervention in every state.
`held_resume_names_intervention` says a rebuild journal names intervention when `seal_stopped` or `stage_scan_error` blocks `resume` in its state.
`shared_landed_stop_names_intervention` says a landed stop on one `rolling_back` journal also stops the others that roll back to the same target.
`complete_landed_stop_names_intervention` says a `rolling_back` journal names intervention when a complete journal that `runsOver` picks records `landed_stopped`.
`uHeld` models `seal_stopped` in `built` and `publishing` and `stage_scan_error` in `created`, `building` and `failed`.
In `uAmong`, every journal with a target rolls back to the same one.
`uCovers` uses `canRepeat` on a complete rebuild journal as the `runsOver` pick.
`uNext` uses `canRepeat` for retire and forward journals, and a complete rebuild journal keeps that flag for this pick.
`formal/ComparatorChallenges/Unfinished.lean` states and proves the same eleven theorems for Comparator.
`formal/Unfinished.tla` walks every pair of journals drawn from each kind and state, with the recorded stops, and checks `TypeOK` and the same eleven properties.
`repeat` on a complete rebuild journal whose stop is `landed` is that `runsOver` pick.
Each property has one `formal/Unfinished-broken-*.cfg` that violates it.

`formal/Unpublished.lean`, `formal/ModuleFile.lean` and `formal/ReadHashed.lean` now import their definitions from `formal/ComparatorChallenges/`.
`formal/ComparatorChallenges/Unpublished.lean`, `formal/ComparatorChallenges/ModuleFile.lean` and `formal/ComparatorChallenges/ReadHashed.lean` state and prove their 19 theorems for Comparator.

`formal/RecoverStop.lean` covers `recoverEntries`, `previewRecover`, `PreviewDisk.recover` and `previewHoldRename` in `zig/swap.zig`.
It also covers `recoverPair`, `swapPair`, `persistLandedStop` and `stopIfLanded` in `zig/run.zig`, `outcome` in `zig/admin.zig`, and `recoverInterrupted` and `swapDirectories` in zig-common's `src/swap.zig`.
A plain pair has two directories, and a linked pair has a symbolic link in one place.
`refused_plain_recovery_needs_intervention` says a refused rename in the recovery of a plain pair needs intervention and sets the stop flag of `landedStop`.
`refused_linked_recovery_stays_failed` says a refused first rename of a linked pair is still a plain failure.
`preview_gives_the_recovery_outcome` says the preview gives the outcome of the recovery for an open parent and for a closed one.
`preview_records_and_moves_nothing` says the preview records no stop and moves no tree.
`recovery_keeps_both_trees` says where the old tree 17 and the new tree 42 sit after a recovery.
`failed_retry_flush_needs_intervention` says a failed parent flush on a retry of a finished swap with its intent still on disk needs intervention.
`only_a_plain_stop_is_recorded` says the journal records a stop exactly when a rename of a plain recovery is refused.
`recorded_stop_keeps_the_names` says a later command leaves the names alone once the stop is recorded.
`recorded_stop_skips_the_restore` says a failure inside the steps of `publish` or `rollbackRun` leads to no restore after such a stop.
`both_refusals_exit_2` says both kinds of refusal exit 2.
Each theorem has one `formal/RecoverStop-broken-*.lean` that keeps it word for word and changes one definition.
`formal/ComparatorChallenges/RecoverStop.lean` states the same ten theorems with their proofs for Comparator.
`formal/RecoverStop.tla` runs a preview, a recovery or such a retry, the journal record and a later command, and checks `TypeOK` and the same ten properties.
The preview in both files foresees only a refused first rename, as `previewHoldRename` does.
Each property has one `formal/RecoverStop-broken-*.cfg` that violates it.

`formal/ClosedParent.lean` now imports its definitions from `formal/ComparatorChallenges/ClosedParentModel.lean`.
`formal/ComparatorChallenges/ClosedParent.lean` states its eight theorems with their proofs for Comparator.

`formal/FuzzSeeds.lean` has nine theorems over Lean 4 definitions written after `raw`, `seed`, `entry`, `checkFrames`, `checkFile`, `checkEntry` and `checkDir` in `zig/fuzz_corpus.zig` and `gateRuns` in `build.zig`.
Those definitions take the kind of each name and content as given and leave out the 64 KiB limit.
`moved_seed_keeps_bytes` states that a sample seed of four bytes moved from a file into source keeps those bytes and is stored in source.
`moved_seeds_keep_their_order` states that three sample seeds replay in their old order, and an entry of two seeds frames them in the order given.
`seed_slices_fit_their_buffers` states that sample slice lengths up to their buffer sizes pass, while a longer slice and an extra slice fail.
`binary_name_refused` states that `fsCheckFile` refuses a binary name with either kind of content.
`binary_content_refused` states that `fsCheckFile` refuses binary content under a plain name.
`other_entry_refused` states that `fsCheckEntry` and `fsCheckDir` refuse an entry other than a regular file.
`plain_file_accepted` states that `fsCheckFile` accepts one plain-text file and `fsCheckDir` accepts two.
`corpus_check_stops_at_first_refusal` states that `fsCheckDir` returns the first refusal in two sample lists.
`every_run_waits_for_corpus` states that none of three test runs starts after a refusal, and all three start after a clean corpus.
Each theorem has one `formal/FuzzSeeds-broken-*.lean` that keeps it word for word and changes one definition.
`formal/ComparatorChallenges/FuzzSeeds.lean` states the same nine theorems with their proofs for Comparator.
`formal/FuzzSeeds.tla` moves two seeds into source, scans a corpus of two entries and starts up to two test runs.
It checks `TypeOK` and nine properties.
`SeedsKept` requires that the two seeds stored in source are the two seeds of the old files.
`OrderKept` requires that those two seeds stay in their old order.
`SlicesFit` requires that the length of the stored seed fits the buffer of the fuzz test.
`BinaryNameRefused` requires that the scan refuses a corpus with a binary name.
`BinaryContentRefused` requires that the scan refuses a corpus with binary content.
`OtherEntryRefused` requires that the scan refuses a corpus with an entry other than a regular file.
`PlainCorpusAccepted` requires that the scan accepts a corpus of two plain-text files.
`StopsAtFirstRefusal` requires that the scan stops at the first bad entry and reports that entry.
`EveryRunGated` requires that a test run starts only after the scan, and only when both entries are plain text.
Each property has one `formal/FuzzSeeds-broken-*.cfg` that violates it.

`formal/CanonicalPath.lean`, `formal/ToolPath.lean`, `formal/PrepareContext.lean` and `formal/JsonEscape.lean` now import their definitions from the matching `*Model.lean` file in `formal/ComparatorChallenges/`.
`formal/ComparatorChallenges/CanonicalPath.lean`, `formal/ComparatorChallenges/ToolPath.lean`, `formal/ComparatorChallenges/PrepareContext.lean` and `formal/ComparatorChallenges/JsonEscape.lean` state their 21 theorems with their proofs for Comparator.
Each of those 21 theorems checks fixed example values of the Lean 4 definitions.

`formal/CaptureFiles.lean` has four theorems over Lean 4 definitions written after `openCaptureFile`, `readCapture` and `captureList` in `zig/main.zig`.
The definitions cover two captures and two sample outputs.
They cover five of the 20 possible orders of the open, write and read steps of those two captures.
Each of the four theorems ranges over every value of its arguments, and none has a hypothesis.
`each_capture_reads_its_own_output` states that after each of the five orders, and for every pair of sample outputs, each capture reads back the bytes it wrote.
`other_capture_leaves_content` states that for every pair of sample outputs, the content of one capture stays the bytes it wrote after the other capture opens and writes, in both directions.
`writes_read_back_in_order` states that for every pair of sample outputs, two writes to one capture read back in the order written.
`read_frees_only_its_own_file` states that for each capture, its file is open once opened, and reading it closes that file and leaves the file of the other capture open.
The first three theorems compare against `capWant`, a copy of the sample bytes in `capBytes`.
Each theorem has one `formal/CaptureFiles-broken-*.lean` that keeps it word for word and changes one definition.
`formal/ComparatorChallenges/CaptureFiles.lean` states the same four theorems with their proofs for Comparator.
`formal/CaptureFiles.tla` follows two processes that each open a capture file, write two values, read the file and close it.
Each of the two processes takes one of two sample outputs, so the checker starts from four states.
It checks `TypeOK` and four properties.
`OwnOutputOnly` requires that each process that has read its file got exactly the two values it wrote, in order.
`ContentIsOwn` requires that the file of each process contains exactly the values that process has written so far, in order.
`OrderKept` requires that when a process has read two values, they come in the order it wrote them.
`OpenUntilClosed` requires that the file of each process is open from its open step until its close step, and closed otherwise.
Each property has one `formal/CaptureFiles-broken-*.cfg` that violates it.
`formal/CaptureFiles-broken-own.cfg` sends both processes to one shared file.

`formal/StagedRuntime.lean`, `formal/UnlinkIntent.lean` and `formal/ReferenceScan.lean` now import their definitions from the matching `*Model.lean` file in `formal/ComparatorChallenges/`.
`formal/ComparatorChallenges/StagedRuntime.lean`, `formal/ComparatorChallenges/UnlinkIntent.lean` and `formal/ComparatorChallenges/ReferenceScan.lean` state their 22 theorems with their proofs for Comparator.
The function names in those theorems mean the Lean 4 functions.
Three of the 22 theorems range over every value of their arguments without a hypothesis, all three in `formal/UnlinkIntent.lean`.
Six have a hypothesis, five in `formal/UnlinkIntent.lean` and `shorter_is_whole` in `formal/ReferenceScan.lean`.
The other 13 check fixed example values, all 11 of `formal/StagedRuntime.lean` and two of `formal/ReferenceScan.lean`.

`formal/RollbackPreview.lean` now imports its definitions from `formal/ComparatorChallenges/RollbackPreviewModel.lean`.
`formal/ComparatorChallenges/RollbackPreview.lean` states its 22 theorems with their proofs for Comparator.
The function names in those theorems mean the Lean 4 functions.
Seven of the 22 theorems range over every value of their parameters without a hypothesis.
Six of those seven fix at least one other argument, and three of them compare two Lean 4 functions.
One theorem, `preview_reads_hold_as_live`, has a hypothesis in each of its two parts.
The other 14 check fixed example values.

`formal/LuaQuote.lean` now imports its definitions from `formal/ComparatorChallenges/LuaQuoteModel.lean`.
`formal/ComparatorChallenges/LuaQuote.lean` states its 13 theorems with their proofs for Comparator.
The function names in those theorems mean the Lean 4 functions.
Two of the 13 theorems, `digits_three` and `decodeBody_close`, range over every value of their parameters without a hypothesis, and each fixes another argument.
Six have a hypothesis.
The other five check fixed example values.

`formal/InuseHolders.lean` has five theorems over Lean 4 definitions written after `holdLongFile`, `dieWithParent`, `lockScans` and `unlockScans` in `zig/inuse.zig` and the `hold` action in `tests/builders_child.zig`.
`holdLongFile` and its test are the source for the choice of program and the wait before the scan.
The lock that a living holder keeps in `iuLeft` follows `holdLongCwd`, `holdXdev` and `holdDeepCwd`, the three holders that keep the lock descriptor.
The definitions cover two kinds of host, one whose `sleep` keeps running from an overlong path and one whose `sleep` exits there.
They cover two programs, that host `sleep` and the `hold` action, and three leads of zero, one or two steps that the child may have over the parent.
The lock definitions cover two test processes and three kinds of overlong path.
They also cover four orders of the steps that the processes request.
They also cover two points at which a test process inside the lock dies, before or after its scan.
They leave out failed system calls, the length of a path, processes outside the tests, the close of the lock descriptor at the exec in `holdLongFile` and the short delay before a killed holder is gone.
Each of the five theorems ranges over every value of its arguments, and none has a hypothesis.
`chosen_holder_runs_at_scan` states that for each host and each lead, the chosen program is running at the scan and the parent goes on to scan.
`scan_follows_start_or_refusal` states that for each host, program and lead, the phase the parent sees equals `iuWant`, and the parent scans exactly when `iuWant` is running.
`iuWant` is dead for the host `sleep` on a host that drops long paths, and running otherwise.
`idle_trees_stay_unused` states that for each kind of overlong path and each order, neither process marks its unused tree.
`both_processes_finish` states that for each kind of overlong path and each order, both processes reach their last stage.
`lock_passes_on_after_kill` states that for each kind of overlong path and each of those two points, the next test process reaches stage 3 and its unused tree stays unmarked.
In `formal/InuseHolders-broken-orphan.lean` the holder outlives its killed test process and keeps the lock.
Each theorem has one `formal/InuseHolders-broken-*.lean` that keeps it word for word and changes one definition.
`formal/ComparatorChallenges/InuseHolders.lean` states the same five theorems with their proofs for Comparator.
`formal/InuseHolders.tla` follows two test processes.
Each takes the lock and forks a holder, and the holder execs its program and starts it.
The process then scans and releases the lock.
A process inside the lock may also be killed at any step.
With `Outlive` false, its holder dies with it and the lock is free.
While a holder is alive, the scan of the other process sees that holder first, as `onTooLong` keeps every tree for some overlong paths.
The checker starts from two states, one for each kind of host.
It checks `TypeOK` and five properties.
`HolderAliveAtScan` requires that the holder of a process in its scan phase is alive.
`ScanAfterStart` requires that the holder of a process in its scan phase is running or dead.
`ScanSeesOnlyOwn` requires that each process has read nothing yet or saw only its own holder.
`LockFreeWhenOutside` requires that the lock is free when neither process is between taking and releasing it.
`KilledHoldsNothing` requires that the holder of a killed process is not forked, exec'd or running, and that the lock has another owner or none.
Each property has one `formal/InuseHolders-broken-*.cfg` that violates it.
`formal/InuseHolders-broken-alive.cfg` runs the host `sleep`, and `formal/InuseHolders-broken-idle.cfg` drops the lock.
`formal/InuseHolders-broken-orphan.cfg` lets the holder outlive its killed test process and keep the lock.
That case also follows `holdLongCwd`, `holdXdev` and `holdDeepCwd`.
