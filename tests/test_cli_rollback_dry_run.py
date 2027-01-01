"""rollback --dry-run names the restore and leaves the disk alone."""

import hashlib
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest

from tests.support import StateRootLock, _skip, classic_install, run_cli

_REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
_FAKE = os.path.join(_REPO, "tests", "fake_eb.py")


def _sha(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        digest.update(handle.read())
    return digest.hexdigest()


class RollbackDryRunTest(unittest.TestCase):
    def setUp(self):
        if not os.environ.get("TOOL_BIN"):
            _skip(self, "TOOL_BIN is unset")
        self.program = os.environ["TOOL_BIN"]

    def _layout(self):
        root = tempfile.mkdtemp(prefix="rb-dry-")
        self.addCleanup(shutil.rmtree, root, True)
        software = os.path.join(root, "software")
        modules = os.path.join(root, "modules")
        state = os.path.join(root, "state")
        os.makedirs(software)
        os.makedirs(modules)
        classic_install(software, modules, "demo/1", "old\n", "all/demo/1.lua")
        eb = os.path.join(root, "eb")
        with open(eb, "w", encoding="utf-8") as handle:
            handle.write(f'#!/bin/sh\nexec "{sys.executable}" "{_FAKE}" "$@"\n')
        os.chmod(eb, stat.S_IRWXU)
        env = {
            "LANG": "C.UTF-8",
            "FAKE_EB_VERSION": "5.4.2",
            "FAKE_EB_PAYLOAD": "new\n",
            "FAKE_EB_REL": "demo/1",
            "PATH": os.environ.get("PATH", ""),
        }
        return root, software, modules, state, eb, env

    def _publish(self, root, software, modules, state, eb, env, run_id, payload):
        env = dict(env)
        env["FAKE_EB_PAYLOAD"] = payload
        done = subprocess.run(
            [
                self.program,
                "run",
                "--software",
                software,
                "--modules",
                modules,
                "--state-root",
                state,
                "--backend",
                "installpath",
                "--eb",
                eb,
                "--run-id",
                run_id,
                "--skip-live-check",
                "--lock-timeout",
                "0",
                "--module",
                "demo/1",
                "--",
                "demo-1.eb",
            ],
            cwd=root,
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(done.returncode, 0, done.stderr)
        return env

    def _paths(self, root, state, run_id):
        payload = os.path.join(root, "software", "demo", "1", "PAYLOAD")
        module = os.path.join(root, "modules", "all", "demo", "1.lua")
        journal = os.path.join(state, "runs", run_id, "journal.json")
        outbox = os.path.join(state, "runs", run_id, "outbox.json")
        return payload, module, journal, outbox

    def _snap(self, payload, module, journal):
        return _sha(payload), _sha(module), _sha(journal)

    def test_help_names_dry_run(self):
        done = run_cli("rollback", "--help")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("--dry-run", done.stdout)
        self.assertIn("print what would be undone and restored, and change nothing", done.stdout)

    def test_preview_leaves_the_disk_and_a_real_rollback_still_restores(self):
        root, software, modules, state, eb, env = self._layout()
        env = self._publish(root, software, modules, state, eb, env, "run1", "new\n")
        payload, module, journal, outbox = self._paths(root, state, "run1")
        before = self._snap(payload, module, journal)
        preview = run_cli(
            "rollback",
            "--state-root",
            state,
            "--lock-timeout",
            "0",
            "--dry-run",
            "run1",
            env=env,
            cwd=root,
        )
        self.assertEqual(preview.returncode, 0, preview.stderr)
        self.assertIn("would undo run run1", preview.stdout)
        self.assertIn("would restore tree ", preview.stdout)
        self.assertIn("would restore module all/demo/1.lua", preview.stdout)
        self.assertEqual(before, self._snap(payload, module, journal))
        self.assertFalse(os.path.exists(outbox))
        latest = run_cli(
            "rollback",
            "--state-root",
            state,
            "--lock-timeout",
            "0",
            "--dry-run",
            "--latest",
            env=env,
            cwd=root,
        )
        self.assertEqual(latest.returncode, 0, latest.stderr)
        self.assertIn("would undo run run1", latest.stdout)
        self.assertEqual(before, self._snap(payload, module, journal))
        rolled = run_cli(
            "rollback",
            "--state-root",
            state,
            "--lock-timeout",
            "0",
            "run1",
            env=env,
            cwd=root,
        )
        self.assertEqual(rolled.returncode, 0, rolled.stderr)
        with open(payload, encoding="utf-8") as handle:
            self.assertEqual(handle.read(), "old\n")

    def test_preview_to_names_every_run_and_leaves_the_disk(self):
        root, software, modules, state, eb, env = self._layout()
        env = self._publish(root, software, modules, state, eb, env, "run1", "new\n")
        env = self._publish(root, software, modules, state, eb, env, "run2", "newer\n")
        env = self._publish(root, software, modules, state, eb, env, "run3", "newest\n")
        payload, module, journal, _outbox = self._paths(root, state, "run3")
        journal1 = os.path.join(state, "runs", "run1", "journal.json")
        journal2 = os.path.join(state, "runs", "run2", "journal.json")
        before = (_sha(payload), _sha(module), _sha(journal), _sha(journal1), _sha(journal2))
        preview = run_cli(
            "rollback",
            "--state-root",
            state,
            "--lock-timeout",
            "0",
            "--dry-run",
            "--to",
            "run1",
            env=env,
            cwd=root,
        )
        self.assertEqual(preview.returncode, 0, preview.stderr)
        self.assertIn("would undo run run3", preview.stdout)
        self.assertIn("would undo run run2", preview.stdout)
        self.assertIn("would restore tree ", preview.stdout)
        self.assertIn("would restore module ", preview.stdout)
        self.assertEqual(before, (_sha(payload), _sha(module), _sha(journal), _sha(journal1), _sha(journal2)))
        rolled = run_cli(
            "rollback",
            "--state-root",
            state,
            "--lock-timeout",
            "0",
            "--to",
            "run1",
            env=env,
            cwd=root,
        )
        self.assertEqual(rolled.returncode, 0, rolled.stderr)
        self.assertNotEqual(_sha(payload), before[0])

    def _retired(self, state, run_id):
        journal = os.path.join(state, "runs", run_id, "journal.json")
        with open(journal, encoding="utf-8") as handle:
            return json.load(handle)["modules_plan"][0]["retired"]

    def _to(self, state, env, root, *extra):
        return run_cli(
            "rollback",
            "--state-root",
            state,
            "--lock-timeout",
            "0",
            *extra,
            "--to",
            "run1",
            env=env,
            cwd=root,
        )

    def test_preview_to_recovers_a_live_fallback_hold_on_a_chain(self):
        root, software, modules, state, eb, env = self._layout()
        env = self._publish(root, software, modules, state, eb, env, "run1", "new\n")
        env = self._publish(root, software, modules, state, eb, env, "run2", "newer\n")
        env = self._publish(root, software, modules, state, eb, env, "run3", "newest\n")
        live = os.path.join(software, "demo", "1")
        hold = self._retired(state, "run3") + ".fallback-old"
        os.rename(live, hold)
        before = self._disk(root)
        dry = self._to(state, env, root, "--dry-run")
        self.assertEqual(dry.returncode, 0, dry.stderr)
        self.assertIn("would undo run run3", dry.stdout)
        self.assertIn("would undo run run2", dry.stdout)
        self.assertIn("would restore tree ", dry.stdout)
        self.assertEqual(before, self._disk(root))
        real = self._to(state, env, root)
        self.assertEqual(real.returncode, 0, real.stderr)
        self.assertTrue(os.path.isdir(live))
        self.assertFalse(os.path.lexists(hold))

    def test_preview_to_recovers_holds_across_adjacent_pairs(self):
        root, software, modules, state, eb, env = self._layout()
        env = self._publish(root, software, modules, state, eb, env, "run1", "new\n")
        env = self._publish(root, software, modules, state, eb, env, "run2", "newer\n")
        env = self._publish(root, software, modules, state, eb, env, "run3", "newest\n")
        older = self._retired(state, "run1")
        middle = self._retired(state, "run2")
        newer = self._retired(state, "run3")
        os.rename(middle, older + ".fallback-old")
        os.rename(newer, middle + ".fallback-old")
        before = self._disk(root)
        dry = self._to(state, env, root, "--dry-run")
        self.assertEqual(dry.returncode, 0, dry.stderr)
        self.assertIn("would undo run run3", dry.stdout)
        self.assertIn("would undo run run2", dry.stdout)
        self.assertEqual(before, self._disk(root))
        real = self._to(state, env, root)
        self.assertEqual(real.returncode, 0, real.stderr)
        self.assertFalse(os.path.lexists(older + ".fallback-old"))
        self.assertFalse(os.path.lexists(middle + ".fallback-old"))

    def test_refused_preview_matches_a_real_rollback(self):
        root, software, modules, state, eb, env = self._layout()
        env = self._publish(root, software, modules, state, eb, env, "run1", "new\n")
        env = self._publish(root, software, modules, state, eb, env, "run2", "newer\n")
        payload, module, journal, _outbox = self._paths(root, state, "run2")
        before = self._snap(payload, module, journal)
        dry = run_cli(
            "rollback",
            "--state-root",
            state,
            "--lock-timeout",
            "0",
            "--dry-run",
            "run1",
            env=env,
            cwd=root,
        )
        real = run_cli(
            "rollback",
            "--state-root",
            state,
            "--lock-timeout",
            "0",
            "run1",
            env=env,
            cwd=root,
        )
        self.assertEqual(dry.returncode, 2)
        self.assertEqual(real.returncode, 2)
        self.assertEqual(dry.stderr, real.stderr)
        self.assertIn("roll back run2 first", dry.stderr)
        self.assertEqual(before, self._snap(payload, module, journal))

    def test_missing_run_and_bad_selector_match(self):
        root, _software, _modules, state, _eb, env = self._layout()
        os.makedirs(state)
        pairs = [
            (["rollback", "--state-root", state, "--lock-timeout", "0", "--dry-run", "missing"], ["rollback", "--state-root", state, "--lock-timeout", "0", "missing"]),
            (["rollback", "--state-root", state, "--dry-run", "--latest", "--to", "gen"], ["rollback", "--state-root", state, "--latest", "--to", "gen"]),
            (["rollback", "--state-root", state, "--lock-timeout", "0", "--dry-run", "--latest"], ["rollback", "--state-root", state, "--lock-timeout", "0", "--latest"]),
        ]
        for dry_args, real_args in pairs:
            dry = run_cli(*dry_args, env=env, cwd=root)
            real = run_cli(*real_args, env=env, cwd=root)
            self.assertEqual(dry.returncode, real.returncode, dry.stderr)
            self.assertEqual(dry.stderr, real.stderr, dry_args)
            self.assertNotEqual(dry.returncode, 0)

    def test_a_held_lock_is_refused_the_same_way(self):
        root, software, modules, state, eb, env = self._layout()
        env = self._publish(root, software, modules, state, eb, env, "run1", "new\n")
        payload, module, journal, _outbox = self._paths(root, state, "run1")
        before = self._snap(payload, module, journal)
        lock = StateRootLock(state)
        lock.acquire()
        try:
            dry = run_cli("rollback", "--state-root", state, "--lock-timeout", "0", "--dry-run", "run1", env=env, cwd=root)
            real = run_cli("rollback", "--state-root", state, "--lock-timeout", "0", "run1", env=env, cwd=root)
        finally:
            lock.release()
        self.assertEqual(dry.returncode, real.returncode)
        self.assertEqual(dry.stderr, real.stderr)
        self.assertNotEqual(dry.returncode, 0)
        self.assertEqual(before, self._snap(payload, module, journal))


    def _disk(self, root):
        found = []
        for dirpath, dirnames, filenames in os.walk(root):
            dirnames.sort()
            for name in sorted(dirnames + filenames):
                path = os.path.join(dirpath, name)
                st = os.lstat(path)
                if stat.S_ISLNK(st.st_mode):
                    body = os.readlink(path)
                elif stat.S_ISREG(st.st_mode):
                    with open(path, "rb") as handle:
                        body = handle.read()
                else:
                    body = b""
                found.append((os.path.relpath(path, root), st.st_mode, body))
        return found

    def test_preview_of_a_missing_state_root_creates_nothing(self):
        root, _software, _modules, _state, _eb, env = self._layout()
        missing = os.path.join(root, "absent-state")
        preview = run_cli("rollback", "--state-root", missing, "--lock-timeout", "0", "--dry-run", "run1", env=env, cwd=root)
        self.assertNotEqual(preview.returncode, 0)
        self.assertFalse(os.path.exists(missing))

    def test_preview_leaves_the_lock_files_and_the_state_root_mode(self):
        root, software, modules, state, eb, env = self._layout()
        env = self._publish(root, software, modules, state, eb, env, "run1", "new\n")
        os.chmod(state, 0o770)
        before = self._disk(root)
        preview = run_cli("rollback", "--state-root", state, "--lock-timeout", "0", "--dry-run", "run1", env=env, cwd=root)
        self.assertEqual(preview.returncode, 0, preview.stderr)
        self.assertIn("would undo run run1", preview.stdout)
        self.assertEqual(before, self._disk(root))
        self.assertEqual(stat.S_IMODE(os.stat(state).st_mode), 0o770)

    def test_preview_of_a_retire_record_leaves_the_module_retired(self):
        root, _software, modules, state, _eb, env = self._layout()
        module = os.path.join(modules, "all", "demo", "1.lua")
        retired = run_cli("retire", "--state-root", state, "--module-file", module, "--reason", "replaced", env=env, cwd=root)
        self.assertEqual(retired.returncode, 0, retired.stdout + retired.stderr)
        self.assertFalse(os.path.lexists(module))
        run_id = next(name for name in os.listdir(os.path.join(state, "runs")) if name.startswith("retire-"))
        before = self._disk(root)
        preview = run_cli("rollback", "--state-root", state, "--lock-timeout", "0", "--dry-run", run_id, env=env, cwd=root)
        self.assertEqual(preview.returncode, 0, preview.stdout + preview.stderr)
        self.assertIn(f"would undo run {run_id}", preview.stdout)
        self.assertIn(f"would restore module {module} from ", preview.stdout)
        self.assertEqual(before, self._disk(root))
        self.assertFalse(os.path.lexists(module))
        real = run_cli("rollback", "--state-root", state, "--lock-timeout", "0", run_id, env=env, cwd=root)
        self.assertEqual(real.returncode, 0, real.stdout + real.stderr)
        self.assertTrue(os.path.isfile(module))


if __name__ == "__main__":
    unittest.main()
