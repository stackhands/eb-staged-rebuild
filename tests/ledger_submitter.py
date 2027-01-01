"""Check the submitter contract with the pinned ledger executable and a disposable key."""

import json
import os
from pathlib import Path
import tempfile
import unittest

from tests.test_ledger_bounded_cli import Case
from tests.test_ledger_eb_stack_cli import _keys
from tests.test_ledger_submitter_cli import executable


class SignedSubmission(unittest.TestCase):
    def test_two_verified_stages_without_a_builder_key(self):
        binary = str(Path(os.environ["EB_STACK_BIN"]).resolve(strict=True))
        with tempfile.TemporaryDirectory() as folder, tempfile.TemporaryDirectory() as signer:
            private, public = _keys(signer)
            root = Path(folder)
            case = Case(folder, 0)
            config = root / "ledger.json"
            policy = json.loads(config.read_text())
            del policy["key"]
            # Only the test service knows where to open its disposable key.
            submitter = executable(
                Path(signer) / "submit",
                f"""
import os
import sys
assert sys.argv[1:3] == ["ledger", "append"]
assert "--key" not in sys.argv
os.execv({binary!r}, [{binary!r}, *sys.argv[1:], "--key", {private!r}])
""",
            )
            policy.update(
                eb_stack=binary, submitter=submitter, public_key=public, origin="example/stack/release"
            )
            config.write_text(json.dumps(policy))
            done = case.tool(case.run_args)
            self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
            self.assertEqual(case.payload(), "v1\n")
            records = [json.loads(line) for line in Path(case.log).read_text().splitlines()]
            self.assertEqual([r["stage"] for r in records], ["started", "finished"])
            path = Path(case.state) / "runs" / "run1"
            self.assertNotIn(private, (path / "journal.json").read_text())
            outbox = json.loads((path / "outbox.json").read_text())
            self.assertEqual(len(outbox["events"]), 2)
            for event in outbox["events"]:
                self.assertEqual(event["status"], "acknowledged")
                self.assertIs(event["receipt"]["verified"], True)
