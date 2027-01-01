`zig build fuzz` runs the fuzz tests of the eb-staged-rebuild parsers and path walkers in safe optimization.
`-Dfuzz-limit` sets the bound from 1 to 1000000 and defaults to 1000.
`zig build comparator` checks the new Lean 4 theorems against `formal/ComparatorChallenges/`.
`replacePath` keeps a marker that a module file already holds.
It picks a marker byte absent from the file, the old root and the new root, so the rewrite leaves that marker in place.
It refuses an old root that contains NUL and an empty new root.
The fuzz oracle `expectedReplace` rewrites an old root that an existing new root follows, as `replacePath` does.
