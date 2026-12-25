# Releasing

The [release guide](https://github.com/stackhands/.github/blob/main/RELEASING.md) has the steps.
`main` takes changes from pull requests only, so a release gets a branch `chore/release-X.Y.Z`.
The release stays a draft until a person publishes it.

## Before the version moves

- `share/` names every command and option, which `tests/test_share.py` checks.
  Write the completions and the man page again if the command line changed.
- The example of `--version` in `docs/orgmode/reference/cli.org` names this release.

The checks of the pull request include the integration job with a real EasyBuild, and the ledger tests with a real eb-stack.

## What the release has

- A static binary for each architecture, built with `-Dcommit` of the tagged commit and tested there: unit tests, golden commands, the crash and fail matrices, and the signal tests.
- Two wheels for each architecture, `cp311-abi3` and `cp314t`, built in the manylinux2014 image with the binary inside.
- An archive of `share/`.

The workflow refuses a binary with a test hook, a build that takes `-Dtest-ops` together with `-Drelease`, and a binary whose `--version` names another version or commit.

## Before the draft is published

A local build of the tag has the same SHA-256 as the binary:

```sh
zig build -Drelease=true -Dcommit=COMMIT -Dtarget=ARCH-linux-musl
```

`COMMIT` is the first 7 characters of the tagged commit.

## After the release

`docs/orgmode/howto/install.org` walks through one release with its checksum and attestation.
Move it to this release.
