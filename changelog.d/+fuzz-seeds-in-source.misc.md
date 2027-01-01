Nine of the 32 seeds in `zig/fuzz_corpus/` are now byte literals and strings in `zig/fuzz_corpus.zig`.
Seven contain binary bytes, and `empty.bin` and `module-masked.bin` move because their names end in `.bin`.
The other 23 seeds stay as plain-text files.
Every seed keeps its bytes and its place in each fuzz test.
`zig build fuzz-corpus-check` refuses a binary file in `zig/fuzz_corpus/`, a `.bin` or `.gz` name in any letter case, a directory and a symlink.
Each test run under `zig build test`, `zig build fuzz-tests`, `zig build fuzz-size` and `zig build fuzz` waits for that check to pass.
