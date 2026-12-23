"""A give back takes its library baseline only from journals others cannot write.

``forward --expect-lib-change`` refuses a give back while the base tree
still holds the libraries recorded at the take over. The record is in a run
journal, so a journal that group or others may write could record other
digests and let the give back through. A forward that changes the tree
refuses such a journal; a dry run still reports.

    TOOL_BIN=zig-out/bin/eb-staged-rebuild python3 -m unittest -v tests.test_forward_baseline_journal
"""

import os

from tests.test_forward_abi import OLD, OLD_VERSIONS, AbiCase


class GiveBackBaselineJournalTests(AbiCase):
    def setUp(self):
        super().setUp()
        self.previous_umask = os.umask(0o022)
        self.addCleanup(os.umask, self.previous_umask)
        self.old = self.abi_provider("abi-old", OLD, OLD_VERSIONS)
        self.ok(self.forward(self.old, "--convert-directory", run_id="f1"))
        self.ok(self.site.run(verify=False, FAKE_EB_PAYLOAD="local build\n"))
        self.generation = os.path.join(self.software, "demo", ".1.r1")

    def test_a_journal_others_may_write_does_not_let_the_give_back_through(self):
        loose = self.site.journal_path("r1")
        os.chmod(loose, 0o666)
        done = self.forward(self.old, "--expect-lib-change", run_id="f2")
        self.refused(
            done,
            f"journal {loose} has mode 0666, which lets group or others write it; "
            "it is not read. Check it, then remove that access with chmod go-w",
        )
        self.assertEqual(os.readlink(self.live), self.generation)
        self.assertEqual(self.runs(), ["f1", "r1"])

    def test_a_dry_run_still_reports_with_such_a_journal(self):
        os.chmod(self.site.journal_path("r1"), 0o666)
        done = self.ok(self.forward(self.old, "--expect-lib-change", "--dry-run"))
        self.assertIn("would refuse: ", done.stdout)
        self.assertEqual(os.readlink(self.live), self.generation)
