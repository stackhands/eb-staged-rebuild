"""run refuses a staged module file whose root is the software tree itself.

The ``root`` of a staged module file selects the live directory that the
run exchanges. A root that is the whole software tree is never a swap
target: the run fails before it plans a swap, and the live tree is as it was.

    TOOL_BIN=zig-out/bin/eb-staged-rebuild python3 -m unittest -v tests.test_run_software_root_target
"""

from __future__ import annotations

import json
import os
import tempfile
import unittest

from tests.support import run_cli

_FAKE_EB = """#!/usr/bin/env python3
import os
import sys

if "--dry-run" in sys.argv:
    sys.exit(0)

sw = os.environ["EASYBUILD_INSTALLPATH_SOFTWARE"]
mods = os.environ["EASYBUILD_INSTALLPATH_MODULES"]
root = os.path.join(sw, "demo", "1")
os.makedirs(root, exist_ok=True)
for directory in (sw, root):
    with open(os.path.join(directory, "PAYLOAD"), "w", encoding="utf-8") as handle:
        handle.write("new\\n")
mod_dir = os.path.join(mods, "demo")
os.makedirs(mod_dir, exist_ok=True)
named = {"live": os.environ["ESR_TEST_LIVE_SOFTWARE"], "stage": sw}[os.environ["ESR_TEST_ROOT"]]
with open(os.path.join(mod_dir, "1.lua"), "w", encoding="utf-8") as handle:
    handle.write(f'local root = "{named}{os.environ.get("ESR_TEST_SUFFIX", "")}"\\n')
"""


class RunSoftwareRootTargetTests(unittest.TestCase):
    def _run(self, tmp: str, which: str, suffix: str = ""):
        software = os.path.join(tmp, "software")
        modules = os.path.join(tmp, "modules", "all")
        state = os.path.join(tmp, "state")
        live_root = os.path.join(software, "demo", "1")
        os.makedirs(live_root)
        with open(os.path.join(live_root, "PAYLOAD"), "w", encoding="utf-8") as handle:
            handle.write("old\n")
        os.makedirs(os.path.join(modules, "demo"))
        module = os.path.join(modules, "demo", "1.lua")
        with open(module, "w", encoding="utf-8") as handle:
            handle.write(f'local root = "{live_root}"\n')
        fake_eb = os.path.join(tmp, "fake-eb")
        with open(fake_eb, "w", encoding="utf-8") as handle:
            handle.write(_FAKE_EB)
        os.chmod(fake_eb, 0o755)
        env = {"ESR_TEST_LIVE_SOFTWARE": software, "ESR_TEST_ROOT": which, "ESR_TEST_SUFFIX": suffix}
        done = run_cli(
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
            fake_eb,
            "--run-id",
            "root-target",
            "--module",
            "demo/1",
            "--skip-live-check",
            "--",
            "demo-1.eb",
            env=env,
        )
        with open(os.path.join(state, "runs", "root-target", "journal.json"), encoding="utf-8") as handle:
            journal = json.load(handle)
        return software, module, live_root, done, journal

    def _assert_refused(self, which: str, suffix: str = "") -> None:
        with tempfile.TemporaryDirectory(prefix="run-root-target-") as tmp:
            software, module, live_root, done, journal = self._run(tmp, which, suffix)
            self.assertNotEqual(done.returncode, 0, done.stdout + done.stderr)
            self.assertIn("the software root is never a swap target", done.stdout + done.stderr)
            self.assertNotEqual(journal["state"], "complete")
            self.assertEqual(journal["modules_plan"], [])
            self.assertEqual(sorted(os.listdir(software)), ["demo"])
            self.assertEqual(sorted(os.listdir(os.path.dirname(software))), ["fake-eb", "modules", "software", "state"])
            with open(os.path.join(live_root, "PAYLOAD"), encoding="utf-8") as handle:
                self.assertEqual(handle.read(), "old\n")
            with open(module, encoding="utf-8") as handle:
                self.assertEqual(handle.read(), f'local root = "{live_root}"\n')

    def test_a_root_that_is_the_live_software_tree(self) -> None:
        for suffix in ("", "/", "/.", "/demo/.."):
            with self.subTest(suffix=suffix):
                self._assert_refused("live", suffix)

    def test_a_root_that_is_the_stage_software_tree(self) -> None:
        for suffix in ("", "/", "/demo/.."):
            with self.subTest(suffix=suffix):
                self._assert_refused("stage", suffix)


if __name__ == "__main__":
    unittest.main()
