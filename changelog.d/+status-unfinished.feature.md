`status --unfinished` lists only the journals that still need an operator and ends each with its next step.
A recorded stop such as `landed_stopped` replaces that command with `intervention:` and its reason.
A `rolling_back` journal also gets that line when a later `complete` journal on one of the target's install paths records `landed_stopped`, because `rollback --to` stops on that journal.
`--json` with `--unfinished` adds that step as `next` to each run.
Without `--unfinished`, the stdout, stderr and exit status of `status` stay as they were.
