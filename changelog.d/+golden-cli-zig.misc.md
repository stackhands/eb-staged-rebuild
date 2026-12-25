`zig build golden-cli` and `zig build build-version` run the golden command-line tests and the version check in Zig.
`formal/GoldenCli.lean` checks the golden label names, the difference count, the version line, and the prepare, bwrap and unshare doubles.
`formal/GoldenCli.tla` checks the label count, the version line, the difference count, and the prepare-ok counter in Temporal Logic of Actions.
When `TOOL_BIN`, `GOLDEN_REPO` or `GOLDEN_DOUBLE` is a missing absolute path, `tests/golden_cli.zig` keeps that path text after the environment map stores that path again.
`formal/CanonicalPath.lean` checks that a missing absolute `TOOL_BIN`, `GOLDEN_REPO` or `GOLDEN_DOUBLE` keeps its path text after the environment map stores that path again, and that a missing or existing absolute path is an arena allocation.
`formal/CanonicalPath.tla` checks that a missing absolute path keeps its text, that a missing absolute path is an arena allocation, and that an existing absolute path is an arena allocation, in Temporal Logic of Actions.
`dumpString` in `tests/golden_double.zig` escapes controls and non-ASCII characters as Python `json.dumps` does.
`jsonString` in `tests/golden_cli.zig` calls `dumpString`, so `ledgerEdit` and `renamePrepared` rewrite JSON with that spelling.
`formal/JsonEscape.lean` checks that `dumpString` writes the short escapes, lowercase `\u00XX` for other controls and U+007F, `\uXXXX` for other non-ASCII code points through U+FFFF, a surrogate pair above U+FFFF, and `\u00XX` for a byte that is not valid UTF-8.
`formal/JsonEscape.tla` checks those same escapes in Temporal Logic of Actions.
`prepare-context` in `tests/golden_double.zig` returns 1 when `linux.chmod` fails on a staged path, as the Python `prepare-context` double on develop raises when `os.chmod` fails.
`formal/PrepareContext.lean` checks that a failed `linux.chmod` makes `prepare-context` exit 1 and that a successful `linux.chmod` sets mode 0750.
`formal/PrepareContext.tla` checks that a failed `linux.chmod` leaves the exit at 1 and that a successful `linux.chmod` sets mode 0750, in Temporal Logic of Actions.
