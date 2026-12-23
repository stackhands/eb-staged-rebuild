"""gc and retire read only journals that this account owns and that others cannot write.

``gc`` deletes the trees a journal names and ``retire`` moves the paths a
retire journal names. Each test loosens one journal or run directory; the
command refuses with exit 2 and a message, before anything under the site
changes. Runs the program TOOL_BIN names.

    TOOL_BIN=zig-out/bin/eb-staged-rebuild python3 -m unittest -v tests.test_gc_retire_journal_cli
"""

import json
import os
import unittest

from tests.support import site as make_site
from tests.support import write
from tests.test_run_journal_cli import snapshot


def _mode_message(what, path, mode):
    return (
        f"{what} {path} has mode {mode:04o}, which lets group or others write it; "
        "it is not read. Check it, then remove that access with chmod go-w"
    )


class GcJournalCliTests(unittest.TestCase):
    def setUp(self):
        self.previous_umask = os.umask(0o022)

    def tearDown(self):
        os.umask(self.previous_umask)

    def published(self):
        """A site where runs r1 and r2 published demo/1 in turn, so each left a hidden tree."""
        site = make_site(self, "gc-journal-cli-")
        for run_id in ("r1", "r2"):
            done = site.run(run_id=run_id, verify=False, FAKE_EB_PAYLOAD=f"{run_id}\n")
            self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        return site

    def assert_refused(self, site, message):
        """``gc`` and ``gc --dry-run`` exit 2 with MESSAGE and write nothing."""
        for form in ([], ["--dry-run"], ["--include-failed"]):
            with self.subTest(gc=form):
                before = snapshot(site.root)
                done = site.cli("gc", "--state-root", site.state, "--grace-hours", "0", *form)
                self.assertEqual(
                    (done.returncode, done.stdout, done.stderr), (2, "", f"eb-staged-rebuild: {message}\n")
                )
                self.assertEqual(snapshot(site.root), before)

    def test_a_journal_that_group_or_others_may_write(self):
        site = self.published()
        retired = site.journal("r1")["modules_plan"][0]["retired"]
        self.assertTrue(os.path.isdir(retired))
        for run_id in ("r1", "r2"):
            path = site.journal_path(run_id)
            for mode in (0o664, 0o646, 0o666):
                with self.subTest(run=run_id, journal=oct(mode)):
                    os.chmod(path, mode)
                    self.assert_refused(site, _mode_message("journal", path, mode))
            os.chmod(path, 0o600)
        self.assertTrue(os.path.isdir(retired))

    def test_a_run_directory_that_group_or_others_may_write(self):
        site = self.published()
        retired = site.journal("r1")["modules_plan"][0]["retired"]
        for run_id in ("r1", "r2"):
            run_dir = os.path.dirname(site.journal_path(run_id))
            for mode in (0o770, 0o707, 0o777):
                with self.subTest(run=run_id, run_directory=oct(mode)):
                    os.chmod(run_dir, mode)
                    self.assert_refused(site, _mode_message("run directory", run_dir, mode))
            os.chmod(run_dir, 0o700)
        self.assertTrue(os.path.isdir(retired))

    def test_gc_removes_the_hidden_tree_once_the_modes_are_restored(self):
        site = self.published()
        retired = site.journal("r1")["modules_plan"][0]["retired"]
        path = site.journal_path("r2")
        os.chmod(path, 0o666)
        self.assert_refused(site, _mode_message("journal", path, 0o666))
        os.chmod(path, 0o600)
        done = site.cli("gc", "--state-root", site.state, "--grace-hours", "0")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn(f"remove: {retired} ", done.stdout)
        self.assertFalse(os.path.exists(retired))

    def test_a_journal_that_records_another_state_root(self):
        site = self.published()
        retired = site.journal("r1")["modules_plan"][0]["retired"]
        other = os.path.join(site.root, "elsewhere")
        for run_id in ("r1", "r2"):
            with self.subTest(run=run_id):
                original = site.journal(run_id)
                self.assertEqual(original["state_root"], site.state)
                changed = {**original, "state_root": other}
                write(site.journal_path(run_id), json.dumps(changed, indent=2, sort_keys=True) + "\n")
                self.assert_refused(site, f"journal state root {other} is not {site.state}")
                write(site.journal_path(run_id), json.dumps(original, indent=2, sort_keys=True) + "\n")
        self.assertTrue(os.path.isdir(retired))
        done = site.cli("gc", "--state-root", site.state, "--grace-hours", "0")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn(f"remove: {retired} ", done.stdout)
        self.assertFalse(os.path.exists(retired))

    def test_list_and_status_still_print_a_journal_others_may_write(self):
        site = self.published()
        os.chmod(site.journal_path("r2"), 0o666)
        for command in ("status", "list"):
            with self.subTest(command=command):
                done = site.cli(command, "--state-root", site.state)
                self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
                self.assertEqual(done.stderr, "")
                self.assertNotEqual(done.stdout, "")


class RetireJournalCliTests(unittest.TestCase):
    def setUp(self):
        self.previous_umask = os.umask(0o022)

    def tearDown(self):
        os.umask(self.previous_umask)

    def retired(self):
        """A site whose module file demo/1.lua a retire record moved, with the record's journal path."""
        site = make_site(self, "retire-journal-cli-")
        self.module = os.path.join(site.modules, "all", "demo", "1.lua")
        done = site.cli("retire", "--state-root", site.state, "--module-file", self.module)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        runs = os.path.join(site.state, "runs")
        (run_id,) = [name for name in os.listdir(runs) if name.startswith("retire-")]
        return site, run_id, os.path.join(runs, run_id, "journal.json")

    def assert_refused(self, site, message):
        before = snapshot(site.root)
        done = site.cli("retire", "--state-root", site.state, "--module-file", self.module)
        self.assertEqual((done.returncode, done.stdout, done.stderr), (2, "", f"eb-staged-rebuild: {message}\n"))
        self.assertEqual(snapshot(site.root), before)

    def test_a_retire_journal_that_group_or_others_may_write(self):
        site, run_id, path = self.retired()
        for mode in (0o664, 0o646):
            with self.subTest(journal=oct(mode)):
                os.chmod(path, mode)
                self.assert_refused(site, _mode_message("journal", path, mode))
        os.chmod(path, 0o600)
        run_dir = os.path.dirname(path)
        for mode in (0o770, 0o707):
            with self.subTest(run_directory=oct(mode)):
                os.chmod(run_dir, mode)
                self.assert_refused(site, _mode_message("run directory", run_dir, mode))
        os.chmod(run_dir, 0o700)
        self.assert_refused(site, f"{self.module} is already retired ({run_id})")

    def test_a_retire_journal_that_names_another_run_or_state_root(self):
        site, run_id, path = self.retired()
        with open(path, encoding="utf-8") as handle:
            original = json.load(handle)
        other = os.path.join(site.root, "elsewhere")
        write(path, json.dumps({**original, "state_root": other}, indent=2, sort_keys=True) + "\n")
        self.assert_refused(site, f"journal state root {other} is not {site.state}")
        copy = os.path.join(site.state, "runs", "retire-copy", "journal.json")
        write(path, json.dumps(original, indent=2, sort_keys=True) + "\n")
        os.rename(os.path.dirname(path), os.path.dirname(copy))
        self.assert_refused(site, "journal run id does not match its directory")


if __name__ == "__main__":
    unittest.main()
