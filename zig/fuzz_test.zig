//! Root of the eb-staged-rebuild fuzz tests.
//! zig build test replays the committed corpus.
//! zig build fuzz runs these tests in safe optimization under a bounded --fuzz limit.
test {
    _ = @import("fuzz_parsers_test.zig");
    _ = @import("fuzz_files_test.zig");
    _ = @import("fuzz_unfinished_test.zig");
    _ = @import("fuzz_recover_test.zig");
    _ = @import("fuzz_corpus_test.zig");
}
