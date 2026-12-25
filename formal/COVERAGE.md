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
Lean rejects `exact_limit_is_not_partial` because `referencePartialAt scanLimit scanLimit = false` is false.
`formal/ReferenceScan-covered-broken.lean` drops the last byte of a file at the limit.
Lean rejects `exact_limit_is_covered` because that shorter count is not the limit.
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
Lean rejects `exact_cap_is_accepted` because `acceptShort 0 moduleByteLimit moduleByteLimit = true` is false.
`formal/ModuleFile-past-broken.lean` accepts one byte past the cap.
Lean rejects `one_past_cap_is_refused` because `acceptLate moduleByteLimit 1 moduleByteLimit = false` is false.
`formal/ModuleFile-land-broken.lean` refuses a chunk that lands on the cap.
Lean rejects `chunk_that_lands_on_cap_is_accepted` because that chunk is treated as past the cap.
`formal/ModuleFile-pass-broken.lean` accepts a chunk that passes the cap.
Lean rejects `chunk_that_passes_cap_is_refused` because that chunk is treated as inside the cap.
`formal/ModuleFile-hash-broken.lean` leaves a later chunk out of the digest.
Lean rejects `chunked_hash_equals_concatenation` because the dropped chunk changes the digest.
`formal/ModuleFile-scan-broken.lean` leaves a chunk out of the scanned bytes.
Lean rejects `scanned_bytes_equal_concatenation` because `dropChunk [] [1, 2] = [] ++ [1, 2]` is false.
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
