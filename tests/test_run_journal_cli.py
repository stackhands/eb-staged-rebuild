"""verify, resume and rollback check each run journal once, where they load it.

Each test changes a journal in one way the commands must not act on. Then
``verify``, ``resume --verify`` and ``resume`` run on a built run, or
``rollback RUN_ID``, ``rollback --latest`` and ``rollback --to GEN`` on
published ones; ``--latest`` and ``--to`` check every journal under
``runs/`` before they choose. Each refuses with exit 2 and a message,
before anything under the site is written. Runs the program TOOL_BIN names.

    TOOL_BIN=zig-out/bin/eb-staged-rebuild python3 -m unittest -v tests.test_run_journal_cli
"""

import json
import os
import shutil
import stat
import unittest

from tests.support import FAKE_LMOD, write
from tests.support import site as make_site

LOCK_FILES = (".lock", ".lock.posix")


def snapshot(root):
    """Every path under ROOT with its bytes or link target; the state root's lock files are left out."""
    found = {}
    for directory, dirs, files in os.walk(root):
        for name in dirs + files:
            path = os.path.join(directory, name)
            if name in LOCK_FILES:
                continue
            if os.path.islink(path):
                found[path] = ("link", os.readlink(path))
            elif os.path.isfile(path):
                with open(path, "rb") as handle:
                    found[path] = ("file", handle.read())
            else:
                found[path] = ("dir", None)
    return found


class RunJournalCliTests(unittest.TestCase):
    def setUp(self):
        self.previous_umask = os.umask(0o022)

    def tearDown(self):
        os.umask(self.previous_umask)

    def built(self):
        """A site whose run r1 is built and not yet verified."""
        site = make_site(self, "run-journal-cli-")
        prepare = os.path.join(site.root, "prepare")
        write(prepare, "#!/bin/sh\nexit 42\n", 0o755)
        stopped = site.run("--prepare", prepare, verify=False)
        self.assertEqual(stopped.returncode, 42, stopped.stdout + stopped.stderr)
        self.assertEqual(site.journal()["state"], "built")
        write(prepare, "#!/bin/sh\nexit 0\n", 0o755)
        return site

    def assert_refused(
        self, site, message, run_id="r1", commands=(["verify"], ["resume", "--verify"], ["resume"]), state_root=None, **env
    ):
        """Each of COMMANDS on RUN_ID, given STATE_ROOT, exits 2 with MESSAGE and writes nothing."""
        for command in commands:
            with self.subTest(command=command[0], verify=command[1:]):
                before = snapshot(site.root)
                done = site.cli(*command, "--state-root", state_root or site.state, run_id, **env)
                self.assertEqual(
                    (done.returncode, done.stdout, done.stderr), (2, "", f"eb-staged-rebuild: {message}\n")
                )
                self.assertEqual(snapshot(site.root), before)

    def edit(self, site, change):
        journal = site.journal()
        change(journal)
        write(site.journal_path(), json.dumps(journal, indent=2, sort_keys=True) + "\n")

    def test_a_run_id_that_is_not_a_plain_name(self):
        site = self.built()
        for run_id in ("../state/runs/r1", ".", ".."):
            self.assert_refused(site, f"run id is not a plain name: '{run_id}'", run_id)

    def test_a_journal_that_names_another_run(self):
        site = self.built()
        shutil.copytree(os.path.join(site.state, "runs", "r1"), os.path.join(site.state, "runs", "r2"))
        self.assert_refused(site, "journal run id does not match its directory", "r2")
        self.edit(site, lambda journal: journal.pop("run_id"))
        self.assert_refused(site, "journal run id does not match its directory")
        self.edit(site, lambda journal: journal.update(run_id="../r1"))
        self.assert_refused(site, "journal run id does not match its directory")

    def test_a_journal_that_group_or_others_may_write(self):
        site = self.built()
        path = site.journal_path()
        for mode in (0o664, 0o646, 0o666):
            with self.subTest(journal=oct(mode)):
                os.chmod(path, mode)
                self.assert_refused(
                    site,
                    f"journal {path} has mode {mode:04o}, which lets group or others write it; "
                    "it is not read. Check it, then remove that access with chmod go-w",
                )
        os.chmod(path, 0o644)
        run_dir = os.path.dirname(path)
        for mode in (0o775, 0o757):
            with self.subTest(run_directory=oct(mode)):
                os.chmod(run_dir, mode)
                self.assert_refused(
                    site,
                    f"run directory {run_dir} has mode {mode:04o}, which lets group or others write it; "
                    "it is not read. Check it, then remove that access with chmod go-w",
                )
        os.chmod(run_dir, 0o700)
        done = site.cli("resume", "--state-root", site.state, "r1")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertEqual(site.journal()["state"], "complete")

    def test_the_run_directory_is_private_under_an_open_umask(self):
        site = make_site(self, "run-journal-cli-")
        prepare = os.path.join(site.root, "prepare")
        write(prepare, "#!/bin/sh\nexit 42\n", 0o755)
        os.umask(0o002)
        try:
            stopped = site.run("--prepare", prepare, verify=False)
        finally:
            os.umask(0o022)
        self.assertEqual(stopped.returncode, 42, stopped.stdout + stopped.stderr)
        runs = os.path.join(site.state, "runs")
        for directory in (runs, os.path.join(runs, "r1")):
            with self.subTest(directory=directory):
                self.assertEqual(stat.S_IMODE(os.stat(directory).st_mode) & 0o777, 0o700)
        self.assertEqual(stat.S_IMODE(os.stat(site.journal_path()).st_mode) & 0o022, 0)

    def test_a_journal_that_describes_another_state_root(self):
        site = self.built()
        elsewhere = os.path.join(site.root, "elsewhere")
        shutil.copytree(site.state, elsewhere)
        for recorded in (elsewhere, os.path.join(site.state, "runs"), "elsewhere"):
            with self.subTest(recorded=recorded):
                self.edit(site, lambda journal: journal.update(state_root=recorded))
                self.assert_refused(site, f"journal state root {recorded} is not {site.state}")

    def test_a_journal_state_root_that_begins_with_two_slashes(self):
        """POSIX leaves a leading ``//`` to the system, so it is another state root, either way round."""
        site = self.built()
        doubled = "/" + site.state
        self.edit(site, lambda journal: journal.update(state_root=doubled))
        self.assert_refused(site, f"journal state root {doubled} is not {site.state}")
        self.edit(site, lambda journal: journal.update(state_root=site.state))
        self.assert_refused(site, f"journal state root {site.state} is not {doubled}", state_root=doubled)

    def test_a_state_root_that_begins_with_two_slashes(self):
        """The lock path keeps a leading ``//``, so a symbolic link is named as it was given."""
        site = self.built()
        link = os.path.join(site.root, "link")
        os.symlink(site.state, link)
        self.assert_refused(
            site, f"state root is unsafe: /{link} is a symlink", commands=(["verify"],), state_root="/" + link
        )

    def test_a_journal_without_a_field_the_commands_read(self):
        site = self.built()
        original = site.journal()
        for field in ("state_root", "software", "modules", "generation_root", "state", "backend"):
            for value in (None, "", 7):
                with self.subTest(field=field, value=value):
                    self.edit(site, lambda journal: journal.update({field: value}))
                    self.assert_refused(site, f"journal does not record {field}")
            self.edit(site, lambda journal: journal.pop(field))
            self.assert_refused(site, f"journal does not record {field}")
            self.edit(site, lambda journal: journal.update(original))
        self.edit(site, lambda journal: journal.pop("modules_plan"))
        self.assert_refused(site, "journal does not record modules_plan")
        self.edit(site, lambda journal: journal.update(modules_plan={}))
        self.assert_refused(site, "journal does not record modules_plan")

    def test_a_module_plan_entry_without_a_field_the_commands_read(self):
        site = self.built()
        original = site.journal()
        for field in ("rel", "live_module", "prepared", "staged", "live_software", "retired"):
            for value in (None, "", ["x"]):
                with self.subTest(field=field, value=value):
                    self.edit(site, lambda journal: journal["modules_plan"][0].update({field: value}))
                    self.assert_refused(site, f"journal module plan does not record {field}")
            self.edit(site, lambda journal: journal.update(original))
        for field in ("rel", "live_module", "prepared", "staged"):
            with self.subTest(field=field, value="absent"):
                self.edit(site, lambda journal: journal["modules_plan"][0].pop(field))
                self.assert_refused(site, f"journal module plan does not record {field}")
                self.edit(site, lambda journal: journal.update(original))


    def test_with_lmod_a_journal_without_its_staged_module_tree(self):
        verifying = (["verify"], ["resume", "--verify"])
        site = self.built()
        original = site.journal()
        for change in (lambda journal: journal.pop("stage_modules"), lambda journal: journal.update(stage_modules="")):
            self.edit(site, change)
            self.assert_refused(site, "journal does not record stage_modules", commands=verifying, LMOD_CMD=FAKE_LMOD)
            self.edit(site, lambda journal: journal.update(original))



class RollbackJournalCliTests(unittest.TestCase):
    def setUp(self):
        self.previous_umask = os.umask(0o022)

    def tearDown(self):
        os.umask(self.previous_umask)

    def published(self):
        """A site where runs r1, r2 and r3 published demo/1 in turn."""
        site = make_site(self, "rollback-journal-cli-")
        for run_id in ("r1", "r2", "r3"):
            done = site.run(run_id=run_id, verify=False, FAKE_EB_PAYLOAD=f"{run_id}\n")
            self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        return site

    def edit(self, site, run_id, change):
        journal = site.journal(run_id)
        change(journal)
        write(site.journal_path(run_id), json.dumps(journal, indent=2, sort_keys=True) + "\n")

    def assert_refused(self, site, message, *forms):
        """``rollback`` with each of FORMS exits 2 with MESSAGE and writes nothing."""
        for form in forms or (["--latest"], ["--to", "r1"], ["r3"]):
            with self.subTest(rollback=form):
                before = snapshot(site.root)
                done = site.cli("rollback", "--state-root", site.state, *form)
                self.assertEqual(
                    (done.returncode, done.stdout, done.stderr), (2, "", f"eb-staged-rebuild: {message}\n")
                )
                self.assertEqual(snapshot(site.root), before)

    def test_to_a_generation_that_is_not_a_plain_name(self):
        site = self.published()
        for gen in ("../state/runs/r1", ".", ".."):
            self.assert_refused(site, f"run id is not a plain name: '{gen}'", ["--to", gen])

    def test_any_journal_that_names_another_run(self):
        site = self.published()
        copy = os.path.join(site.state, "runs", "r9")
        shutil.copytree(os.path.join(site.state, "runs", "r3"), copy)
        self.assert_refused(site, "journal run id does not match its directory", ["--latest"], ["--to", "r1"])
        for change in (lambda journal: journal.pop("run_id"), lambda journal: journal.update(run_id="../r3")):
            self.edit(site, "r9", change)
            self.assert_refused(site, "journal run id does not match its directory", ["--latest"], ["--to", "r1"])
        shutil.rmtree(copy)
        self.edit(site, "r3", lambda journal: journal.update(run_id="r9"))
        self.assert_refused(site, "journal run id does not match its directory")

    def test_any_journal_that_group_or_others_may_write(self):
        site = self.published()
        path = site.journal_path("r3")
        os.chmod(path, 0o664)
        self.assert_refused(
            site,
            f"journal {path} has mode 0664, which lets group or others write it; "
            "it is not read. Check it, then remove that access with chmod go-w",
        )
        os.chmod(path, 0o644)
        run_dir = os.path.dirname(path)
        os.chmod(run_dir, 0o770)
        self.assert_refused(
            site,
            f"run directory {run_dir} has mode 0770, which lets group or others write it; "
            "it is not read. Check it, then remove that access with chmod go-w",
        )
        os.chmod(run_dir, 0o700)
        done = site.cli("rollback", "--state-root", site.state, "r3")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)

    def test_to_looks_the_generation_up_by_its_directory(self):
        site = self.published()
        self.edit(site, "r1", lambda journal: journal.update(run_id="g1"))
        self.assert_refused(site, "journal run id does not match its directory", ["--to", "g1"], ["--to", "r1"])

    def test_any_journal_that_describes_another_state_root(self):
        site = self.published()
        elsewhere = os.path.join(site.root, "elsewhere")
        for run_id in ("r1", "r3"):
            with self.subTest(journal=run_id):
                self.edit(site, run_id, lambda journal: journal.update(state_root=elsewhere))
                forms = (["--latest"], ["--to", "r1"]) + ((["r3"],) if run_id == "r3" else ())
                self.assert_refused(site, f"journal state root {elsewhere} is not {site.state}", *forms)
                self.edit(site, run_id, lambda journal: journal.update(state_root=site.state))

    def test_any_journal_without_a_field_the_commands_read(self):
        site = self.published()
        for run_id in ("r1", "r3"):
            forms = (["--latest"], ["--to", "r1"]) + ((["r3"],) if run_id == "r3" else ())
            original = site.journal(run_id)
            with self.subTest(journal=run_id, field="backend"):
                self.edit(site, run_id, lambda journal: journal.pop("backend"))
                self.assert_refused(site, "journal does not record backend", *forms)
                self.edit(site, run_id, lambda journal: journal.update(original))
            with self.subTest(journal=run_id, field="live_software"):
                self.edit(site, run_id, lambda journal: journal["modules_plan"][0].update(live_software=""))
                self.assert_refused(site, "journal module plan does not record live_software", *forms)
                self.edit(site, run_id, lambda journal: journal.update(original))


if __name__ == "__main__":
    unittest.main()
