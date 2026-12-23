# Security Policy

## Supported versions

Security fixes apply to the latest tagged release (`vX.Y.Z`) on `main`.

## Trust boundaries

- EasyBuild recipes, easyconfigs, patches, and source archives are executable
  build inputs; review untrusted recipes before building or publishing them.
- Run builds under a dedicated account or scheduler allocation with
  least-privilege credentials and without unrelated secrets in the build
  environment.
- Treat release checksums, GitHub build provenance attestations, and lockfiles
  (`build.zig.zon`, `pixi.lock`) as part of the security surface.
- The directory a command is started in is not trusted. A bare program name
  (`eb`, `bwrap`, `unshare`, `eb-keep-logs`, and `eb-staged-rebuild` for the
  Python package) is looked up on the absolute entries of `PATH` only; an
  empty or relative entry is skipped. The Python snippet `probe` runs to read
  EasyBuild's bwrap keys removes the current directory from `sys.path` before
  it imports anything. A relative path given on purpose, such as
  `--eb ./eb`, is run as given.
- `eb-staged-rebuild` publishes installation trees and module files. Callers
  must keep directory-descriptor anchoring and refuse a path that leaves the
  generation being published.

## Reporting a vulnerability

Please **do not** open a public GitHub issue for security vulnerabilities.

Email the maintainer privately at [rgoswami@ieee.org](mailto:rgoswami@ieee.org)
with the affected version/tag or commit SHA, a minimal reproducer, and the
observed impact. Do not include credentials or private site configuration.

## Response targets

- **Acknowledgment:** within 2 business days
- **Initial triage and severity assessment:** within 5 business days
- **Critical / High vulnerabilities:** patched, tagged (`security(...)`), and
  documented in `CHANGELOG.md` as a top priority

## Safe harbor

Good-faith security research that avoids degrading service availability or
exfiltrating user data will not face legal action.
