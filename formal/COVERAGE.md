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

`formal/Unpublished.lean` covers `unpublished` and `printUnpublished` in `zig/generations.zig`.
`every_listed_generation_is_unpublished` holds for the sample.
`every_listed_generation_is_unpublished_any` holds for any list of generations.
`formal/Unpublished-listed-broken.lean` lists an on-disk generation that was published.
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
`formal/Unpublished-path-broken.lean` joins `generations` and the run id to the state root as given.
Lean rejects `a_relative_state_root_lists_an_absolute_path`.
`an_atime_change_leaves_the_state_record` says an atime change leaves the unchanged-state record as it was.
`formal/Unpublished-atime-broken.lean` keeps atime in that record.
Lean rejects `an_atime_change_leaves_the_state_record`.
`a_ctime_change_moves_the_state_record` says a ctime change moves that record.
`formal/Unpublished-ctime-broken.lean` leaves ctime out of that record.
Lean rejects `a_ctime_change_moves_the_state_record`.
`a_state_root_prefix_takes_the_next_token` says `listShowsNewOptions` takes the token after a unique prefix of `--state-root` as that option's value, and that `--state-root=VALUE` leaves the next token as an option.
`formal/Unpublished-prefix-broken.lean` takes a value only after the exact option `--state-root`.
Lean rejects `a_state_root_prefix_takes_the_next_token`.
`an_option_prefix_shows_the_new_options` says a unique prefix of `--help` or `--unpublished` shows the new options unless it is the value of `--state-root`.
`formal/Unpublished-option-prefix-broken.lean` shows the new options only for the exact `-h`, `--help` and `--unpublished`.
Lean rejects `an_option_prefix_shows_the_new_options`.
`unpublished_journals_come_from_the_absolute_state_root` says `list --unpublished` reads the run journals from the absolute state root that `unpublished` joins `generations` onto, and that `list` without `--unpublished` reads the state root as given.
`formal/Unpublished-root-broken.lean` reads the unpublished journals from the state root as given.
`formal/Unpublished-plain-broken.lean` reads the plain listing from the absolute state root.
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
