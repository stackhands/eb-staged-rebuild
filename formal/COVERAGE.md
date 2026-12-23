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
