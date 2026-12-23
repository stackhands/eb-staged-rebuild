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
The code limit is `module_byte_limit`, which is 1 GiB, and the code
chunk is 64 KiB.

`formal/ReadHashed.cfg` keeps the hashed bytes and enforces the limit.
`zig build formal` runs that config.
The same step runs Lean in `formal/`, so `formal/lean-toolchain` selects
Lean 4.34.1.
One `lean --version` run finishes before any Lean file is checked.

`formal/ReadHashed-broken.cfg` sets `KeepSameBytes = FALSE` and
`EnforceLimit = FALSE`.
The model checker reports a violation of `RetainedEqualsHashed`.
The counterexample reads one chunk, hashes it, and leaves the kept bytes
empty while `keep` is true.

`formal/ReadHashed-nolimit.cfg` keeps each hashed chunk and turns the
limit check off.
That run reports a violation of `WithinLimit`.
The counterexample reads a four-byte file in two chunks, and the total
becomes four.
The model limit is three, so the total is above it.

`formal/ReadHashed-retained-broken.lean` claims a dropped chunk is still
the hashed bytes.
Lean rejects that file.
`formal/ReadHashed-limit-broken.lean` claims one past the cap is still
inside it.
Lean rejects that file.
The `formal` build step requires each broken variant to fail on its
intended property.
