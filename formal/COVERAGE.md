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
