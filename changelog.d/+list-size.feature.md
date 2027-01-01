`list --size` ends each generation line with the bytes of that generation and ends the listing with `N bytes in total.`.
`--json` with `--size` prints one JSON document with `bytes` on each generation and `total`.
Without `--size`, the stdout, stderr and exit status of `list` stay as they were.
Each tree walk of `list --size` frees its paths and inode ledger before the next walk.
