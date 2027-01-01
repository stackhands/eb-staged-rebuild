"""The submitting process cannot choose its verifier or change the queued event."""

import json
import os
from pathlib import Path
import sys
import tempfile
import unittest

from tests.test_ledger_bounded_cli import Case, FAKE


def executable(path, body):
    path.write_text(f"#!{sys.executable}\n" + body, encoding="utf-8")
    path.chmod(0o700)
    return str(path)


class Submission(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.case = Case(scratch.name, 0)
        self.config = self.root / "ledger.json"
        self.policy = json.loads(self.config.read_text(encoding="utf-8"))
        del self.policy["key"]
        del self.policy["required"]
        self.policy["origin"] = "example/software/release"
        common = f"""
import json
from pathlib import Path
import subprocess
import sys
here = Path(__file__).parent
args = sys.argv[1:]
assert "--key" not in args
assert args[args.index("--origin") + 1] == "example/software/release"
helper = [sys.executable, {FAKE!r}, *args]
"""
        self.policy["submitter"] = executable(
            self.root / "submit",
            common + """
assert args[:2] == ["ledger", "append"]
assert "--public-key" not in args
record = Path(args[2])
if (here / "change").exists():
    obj = json.loads(record.read_text())
    obj["actor"] = "changed"
    record.write_text(json.dumps(obj))
sys.exit(subprocess.call(helper))
""",
        )
        self.policy["eb_stack"] = executable(
            self.root / "verify",
            common + """
assert args[:2] == ["ledger", "verify"]
assert args[args.index("--public-key") + 1] == str(here / "unused.pub")
with (here / "verified").open("a") as stream:
    print(args[args.index("--record") + 1], file=stream)
if (here / "refuse").exists():
    sys.exit(1)
sys.exit(subprocess.call(helper))
""",
        )

    def execute(self, code, *, resume=False):
        self.config.write_text(json.dumps(self.policy), encoding="utf-8")
        args = ["resume", "--state-root", self.case.state, "run1"] if resume else self.case.run_args
        done = self.case.tool(args)
        self.assertEqual(done.returncode, code, done.stdout + done.stderr)

    def test_mandatory_receipts_and_replay(self):
        refusal = self.root / "refuse"
        refusal.touch()
        self.execute(75)
        self.assertEqual(self.case.payload(), "v0\n")
        self.assertEqual((self.root / "verified").read_text(), "0\n")
        refusal.unlink()
        self.execute(0, resume=True)
        self.assertEqual(self.case.payload(), "v1\n")
        rows = [json.loads(line) for line in Path(self.case.log).read_text().splitlines()]
        self.assertEqual([r["stage"] for r in rows], ["started", "finished"])
        ids = {r["build"]["event_id"] for r in rows}
        self.assertEqual(len(ids), 2)
        for event in ids:
            self.assertRegex(event, "^[0-9a-f]{64}$")
        self.assertIn("1", (self.root / "verified").read_text().splitlines())

    def test_changed_request_cannot_authorize_exchange(self):
        (self.root / "change").touch()
        self.execute(75)
        self.assertEqual(self.case.payload(), "v0\n")
        self.assertFalse((self.root / "verified").exists())

    def test_invalid_authority_fails_before_exchange(self):
        for field, value in (
            ("key", "/never/read"),
            ("public_key", None),
            ("origin", ""),
            ("required", False),
            ("submitter", "relative"),
        ):
            with self.subTest(field=field):
                original = self.policy.copy()
                self.policy[field] = value
                self.execute(2)
                self.assertEqual(self.case.payload(), "v0\n")
                self.assertFalse(os.path.exists(self.case.log))
                self.policy = original
