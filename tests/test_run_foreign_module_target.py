"""run refuses a staged module file whose root names an installation the run did not set out to replace.

The ``root`` of a staged module file selects the live directory that the
run exchanges. A run records the modules it replaces; a module file that
names another package under the software tree fails the run before a swap
is planned, and that package is as it was.

    TOOL_BIN=zig-out/bin/eb-staged-rebuild python3 -m unittest -v tests.test_run_foreign_module_target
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
for rel in ("demo/1", "other/2"):
    root = os.path.join(sw, rel)
    os.makedirs(root, exist_ok=True)
    with open(os.path.join(root, "PAYLOAD"), "w", encoding="utf-8") as handle:
        handle.write("new\\n")
mod_dir = os.path.join(mods, "demo")
os.makedirs(mod_dir, exist_ok=True)
top = {"live": os.environ["ESR_TEST_LIVE_SOFTWARE"], "stage": sw}[os.environ["ESR_TEST_ROOT"]]
with open(os.path.join(mod_dir, "1.lua"), "w", encoding="utf-8") as handle:
    handle.write(f'local root = "{top}/other/2"\\n')
"""


def _write(path: str, text: str) -> None:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(text)


def _read(path: str) -> str:
    with open(path, encoding="utf-8") as handle:
        return handle.read()


class RunForeignModuleTargetTests(unittest.TestCase):
    def _assert_refused(self, which: str) -> None:
        with tempfile.TemporaryDirectory(prefix="run-foreign-target-") as tmp:
            software = os.path.join(tmp, "software")
            modules = os.path.join(tmp, "modules", "all")
            state = os.path.join(tmp, "state")
            demo = os.path.join(software, "demo", "1")
            other = os.path.join(software, "other", "2")
            _write(os.path.join(demo, "PAYLOAD"), "demo-old\n")
            _write(os.path.join(other, "PAYLOAD"), "other-old\n")
            demo_module = os.path.join(modules, "demo", "1.lua")
            other_module = os.path.join(modules, "other", "2.lua")
            _write(demo_module, f'local root = "{demo}"\n')
            _write(other_module, f'local root = "{other}"\n')
            fake_eb = os.path.join(tmp, "fake-eb")
            _write(fake_eb, _FAKE_EB)
            os.chmod(fake_eb, 0o755)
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
                "foreign-target",
                "--module",
                "demo/1",
                "--skip-live-check",
                "--",
                "demo-1.eb",
                env={"ESR_TEST_LIVE_SOFTWARE": software, "ESR_TEST_ROOT": which},
            )
            journal = json.loads(_read(os.path.join(state, "runs", "foreign-target", "journal.json")))
            detail = done.stdout + done.stderr
            self.assertNotEqual(done.returncode, 0, detail)
            self.assertIn(f"module file demo/1.lua names {other}, which is not one of the modules", detail)
            self.assertIn("of this run (demo/1); nothing is exchanged", detail)
            self.assertIn("start a new run that names it with --module other/2", detail)
            self.assertEqual(journal["module_rels"], ["demo/1"])
            self.assertEqual(journal["modules_plan"], [])
            self.assertNotEqual(journal["state"], "complete")
            self.assertEqual(_read(os.path.join(other, "PAYLOAD")), "other-old\n")
            self.assertEqual(os.listdir(os.path.join(software, "other")), ["2"])
            self.assertEqual(_read(os.path.join(demo, "PAYLOAD")), "demo-old\n")
            self.assertEqual(os.listdir(os.path.join(software, "demo")), ["1"])
            self.assertEqual(_read(demo_module), f'local root = "{demo}"\n')
            self.assertEqual(_read(other_module), f'local root = "{other}"\n')

    def test_a_root_under_the_live_tree_that_names_another_package(self) -> None:
        self._assert_refused("live")

    def test_a_root_under_the_stage_tree_that_names_another_package(self) -> None:
        self._assert_refused("stage")


if __name__ == "__main__":
    unittest.main()
