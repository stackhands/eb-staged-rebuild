<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="branding/logo/logo-dark.svg">
    <img src="branding/logo/logo-light.svg" alt="eb-staged-rebuild" width="460">
  </picture>
</p>

# eb-staged-rebuild

eb-staged-rebuild rebuilds an existing EasyBuild installation in a versioned generation directory, then exchanges that complete tree with the stable `software/<name>/<version>` directory and publishes the module file with a same-directory replace. The previous tree stays on disk as `software/<name>/.<version>.<run-id>`.

EasyBuild `--rebuild` and `--force` empty an existing install before the new install has passed its sanity checks. This program sends EasyBuild at `<state-root>/generations/<run-id>` and exchanges the live directory only after that generation is complete.

On EESSI's CernVM-FS repositories you do not need it: the publish transaction is the atomic swap. EESSI's rebuild hook ([`eb_hooks.py`](https://github.com/EESSI/software-layer-scripts/blob/main/eb_hooks.py), `pre_fetch_hook_remove_install_dir_for_rebuilds`) warns that a rebuild over a live install can pick up its old files ([easybuild-framework#5362](https://github.com/easybuilders/easybuild-framework/issues/5362)), and removes the old install early only when `EESSI_FORCE_EARLY_REMOVAL_OF_INSTALL_DIR` is set, which EESSI's install script does for `/cvmfs` targets.
It is for a stack on NFS, Lustre or GPFS that jobs read while it is rebuilt, where there is no transaction.

EasyBuild's own `--bwrap` builds the new tree at a temporary path with the real path bound over it, and writes `bwrap_info.json` there; moving the tree into place is left to the caller. With `--backend bwrap`, the first one `auto` tries, this program runs that build and does the move: it exchanges the finished tree with the live one with `renameat2(RENAME_EXCHANGE)`, or with three ordinary renames that restore both names on failure where the filesystem refuses rename flags, publishes the module file with a same-directory replace, and keeps the previous tree for jobs that still have it open. `installpath` and `userns` are for hosts without bubblewrap and rewrite the generation path in each file before the exchange.

Documentation: <https://stackhands.github.io/eb-staged-rebuild/>, built from the Org pages in `docs/orgmode/`: a tutorial, how-to guides, explanation, and a reference, including the API generated from the Zig and Python code.

```console
pixi run -e docs docbld
```

The HTML is written to `docs/build/html`. `docs/orgmode/contributing.org` says how to write a page.

Release archives carry the bash and zsh completion scripts and the man page that `share/` holds.

## Install

Linux only. The `eb-staged-rebuild` command is one static Zig binary. The Python package `eb_staged_rebuild` is a thin layer over it: the wheel carries the binary, and `python3 -m eb_staged_rebuild` and the `eb-staged-rebuild` console script replace the Python process with it through `eb_staged_rebuild._launch`, a small C extension that calls `execv(2)`, so there is one implementation of every command. The package also holds the two Python-only parts: `eb_staged_rebuild.site_hooks`, the EasyBuild hook file ([how-to](https://stackhands.github.io/eb-staged-rebuild/howto/add-a-site-hook.html)), and `eb_staged_rebuild.ship`, the checksum list for a copied install, run as `python3 -m eb_staged_rebuild.ship` ([how-to](https://stackhands.github.io/eb-staged-rebuild/howto/check-a-copied-install.html)). Neither is a subcommand of the binary.

The static binary, one file per architecture, from the [latest release](https://github.com/stackhands/eb-staged-rebuild/releases/latest) (v3.7.0):

```bash
v=3.7.0 arch=x86_64   # or aarch64
curl -fsSLO "https://github.com/stackhands/eb-staged-rebuild/releases/download/v${v}/eb-staged-rebuild-${v}-${arch}-linux-musl"
curl -fsSLO "https://github.com/stackhands/eb-staged-rebuild/releases/download/v${v}/SHA256SUMS"
sha256sum --check --ignore-missing SHA256SUMS
install -m 0755 "eb-staged-rebuild-${v}-${arch}-linux-musl" ~/.local/bin/eb-staged-rebuild
eb-staged-rebuild --version
```

`gh attestation verify FILE --repo stackhands/eb-staged-rebuild` checks the build provenance. To build it yourself, Zig 0.17.1: `zig build -Drelease=true`.

The Python package, Python 3.11 or newer, no third-party dependencies. The release has wheels for x86_64 and aarch64 Linux (glibc 2.17 or newer): `cp311-abi3` for every CPython from 3.11 with the GIL, and `cp314t` for the free-threaded build, which installs no abi3 wheel. `pip` picks the one that fits. The extension uses only the stable ABI on a GIL CPython and declares free-threading support on the others. Installing from a clone compiles the extension, so it needs a C compiler and the Python headers; the build runs `zig build -Drelease=true`, and `EB_STAGED_REBUILD_BINARY=/path/to/eb-staged-rebuild` bundles a binary already built instead:

```bash
python3 -m pip install .
eb-staged-rebuild --version
```

From Python, `eb_staged_rebuild.binary_path()` names the bundled binary (else the first `eb-staged-rebuild` on an absolute `PATH` entry), `eb_staged_rebuild.run(*args)` runs it, and `eb_staged_rebuild.run_json("status", "--state-root", DIR)` parses the document of a command that takes `--json`.

## Usage

Rebuild `Example/1.0-GCCcore-15.2.0`, which EasyBuild installed under `/opt/site`, from the directory that holds its easyconfig, and look at the run:

```bash
eb-staged-rebuild probe --path /opt/site/software
eb-staged-rebuild run --software /opt/site/software --modules /opt/site/modules \
  --run-id example-1 -- Example-1.0-GCCcore-15.2.0.eb
eb-staged-rebuild status --state-root /opt/site/.eb-staged-rebuild example-1
```

`list --unpublished` lists each generation a run left under `generations/` and that `list` leaves out.
The listing is read-only, takes no lock, and leaves the state root unchanged.
`--json` prints that listing as one JSON document.
`list --size` ends each generation line with the bytes of that generation and ends the listing with `N bytes in total.`.
`status --unfinished` lists only the runs that still need an operator and ends each with its next step.

`probe` reports the sandboxes the machine has and whether the filesystem exchanges two directories in one call. `run` builds into `/opt/site/.eb-staged-rebuild/generations/example-1`, in the default state root for that software tree, and swaps the new tree in for `software/Example/1.0-GCCcore-15.2.0`, then its module file. With `--verify`, it first checks the new tree as `verify` does, and leaves a tree that fails unpublished unless `--force` is given. Arguments after `--` go to `eb`. `rollback` with the run id swaps the previous tree back, and `rollback --to RUN_ID` goes back over every run published after that one. The [how-to guide](https://stackhands.github.io/eb-staged-rebuild/howto/rebuild.html) covers the dry run and the output of each step, and the guides after it cover the checks, failed runs, rollback and `gc`.
Sites that keep a filesystem reserve can add `--min-free-bytes BYTES` to `run`; without it, and without `EB_STAGED_REBUILD_MIN_FREE_BYTES` in the environment, the command does not check free space.

`forward` makes a stable install path a link to the same tree of another stack, for a package that a read-only base stack provides, and writes that stack's module file with the root replaced by the stable path. Consumers built in the local layer then record the local path. `run` takes the link over by pointing it at a local build, and `forward` gives the path back to the base tree by pointing the link at it again; the stable path stays a link throughout. `forward --check` reports drift of the recorded forwarders, `forward --list` tabulates them, and `forward --users` lists the processes of a node that still hold a tree a forwarder led to before. `abi OLD NEW` compares the exported interface of two provider trees, or two shared libraries, before any of that, optionally for the executables that use the old one ([Check a replacement before a switch](https://stackhands.github.io/eb-staged-rebuild/howto/check-a-replacement-before-a-switch.html)). [Take a base module over for a fix and give it back](https://stackhands.github.io/eb-staged-rebuild/howto/take-over-a-base-module.html) shows the commands, and [Why a forwarder](https://stackhands.github.io/eb-staged-rebuild/explanation/forwarder.html) says what a forwarder does not reach.

## Formal checks

`zig build formal -Dtla2tools=/path/to/tla2tools.jar` checks the Lean 4 proofs and the Temporal Logic of Actions models in `formal/`.
It needs `lean` from elan and `java`.
`-Dtla2tools=/path/to/tla2tools.jar` names `tla2tools.jar`.
`formal/lean-toolchain` pins `leanprover/lean4:v4.34.1`.
elan reads that pin from `formal/`.
The first Lean run needs the network to install that toolchain.
`zig build formal` runs `zig build comparator` in that same step.
`zig build comparator` checks the Lean 4 theorems against `formal/ComparatorChallenges/`.
`zig build fuzz` runs the fuzz tests in safe optimization.
`-Dfuzz-limit` sets the fuzz bound from 1 to 1000000 and defaults to 1000.
`zig build fuzz-corpus-check` fails when `zig/fuzz_corpus/` contains a binary file, a `.bin` or `.gz` name in any letter case, a directory or a symlink.
It also fails on a file larger than 64 KiB, on an empty directory, and when the path `zig/fuzz_corpus` is absent, a file or a symlink.
Each test run under `zig build test`, `zig build fuzz-tests`, `zig build fuzz-size` and `zig build fuzz` waits for that check to pass.

```bash
zig build formal -Dtla2tools=/path/to/tla2tools.jar
```

## Changelog

A change adds a news fragment, `changelog.d/+<name>.<type>.md`, with type `feature`, `bugfix`, `doc`, `removal` or `misc`. `towncrier build --draft --version X.Y.Z` prints the release notes the fragments make. A release writes them into [CHANGELOG.md](CHANGELOG.md), as [RELEASING.md](RELEASING.md) describes.

## License

MIT, see [LICENSE](LICENSE). Author: Rohit Goswami &lt;rgoswami@ieee.org&gt;.

## Lesson

The [stackhands lesson](https://supersurf.rgoswami.me/stackhands/) runs `eb-staged-rebuild` on a production cluster. Each step shows the command, the output it printed, and the EasyBuild, EESSI and Slurm commands that do the same job by hand. Its [reference page](https://supersurf.rgoswami.me/stackhands/reference.html) maps every command to an episode.

- [Live rebuilds, durable logs and provenance](https://supersurf.rgoswami.me/stackhands/05-safe-rebuilds-logs-and-provenance.html)
- [Fix a base module locally, then give it back](https://supersurf.rgoswami.me/stackhands/11-fix-a-base-module-and-give-it-back.html)

<!-- stackhands:begin -->
## Part of stackhands

eb-staged-rebuild is one of the [stackhands](https://github.com/stackhands) tools for building, installing and maintaining an HPC software stack with EasyBuild on top of EESSI. See [supersurf.rgoswami.me](https://supersurf.rgoswami.me/) for the full stack walkthrough and comparison with stock EasyBuild, EESSI and Slurm.

| Tool | Job | Docs |
|---|---|---|
| [eb-stack](https://github.com/stackhands/eb-stack) | Turn conda-forge, Spack, PyPI, CRAN and Cargo recipes into easyconfigs; solve, shard and plan an EasyBuild build list | [docs](https://eb-stack.rgoswami.me/) |
| **eb-staged-rebuild** | Rebuild an installation beside the live one and swap it in, for a stack outside CernVM-FS that jobs read during the rebuild | [docs](https://stackhands.github.io/eb-staged-rebuild/) |
| [eessi-arch-guard](https://github.com/stackhands/eessi-arch-guard) | Reload EESSI and apply hardware-keyed [[env]] rules in a Slurm task that inherited a stack loaded for another CPU or GPU, as srun from a login shell does | [docs](https://stackhands.github.io/eessi-arch-guard/) |
| [eb-local](https://github.com/stackhands/eb-local) | Build on EESSI-extend inside a Slurm job's node-local disk, compile with RPATH, list/uninstall per CPU target, and export/promote/import signed relocatable module closures | [docs](https://stackhands.github.io/eb-local/) |
| [eb-keep-logs](https://github.com/stackhands/eb-keep-logs) | Keep a failed EasyBuild command's own output, which --tmp-logdir does not; rotate a pipeline's log tree | [docs](https://stackhands.github.io/eb-keep-logs/) |
| [eb-pipeline](https://github.com/stackhands/eb-pipeline) | Drive a site's EasyBuild builds and signed closure publication from one site file, through eb-stack, eb-local, eb-staged-rebuild and eb-keep-logs | [docs](https://stackhands.github.io/eb-pipeline/) |
| [rfc9162](https://github.com/stackhands/rfc9162) | Append-only Merkle logs hashed as RFC 9162, with tiled storage and signed checkpoints | [docs](https://stackhands.github.io/rfc9162/) |
| [zig-common](https://github.com/stackhands/zig-common) | The shared Zig library under the Zig tools: system calls, checked files, ELF/relocation/swap primitives, and child processes | [docs](https://stackhands.github.io/zig-common/) |
| [easybuild-workflow-template](https://github.com/stackhands/easybuild-workflow-template) | Content-addressed Snakemake workflow template for reproducible EasyBuild user prefixes and closure exports on EESSI | [docs](https://stackhands.github.io/easybuild-workflow-template/) |
<!-- stackhands:end -->
