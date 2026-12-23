"""probe imports EasyBuild's bwrap keys without importing from the current directory.

``python -c`` puts the current directory first on ``sys.path``. A ``json.py``
or an ``easybuild`` package in the directory the operator stands in is not
imported; the EasyBuild that PYTHONPATH names is.
"""

from __future__ import annotations

import json
import os
import sys
import tempfile
import unittest

from tests.support import run_cli

_PLANTED = "import os\nopen(os.environ['ESR_TEST_MARKER'], 'a').write(__name__ + '\\n')\n"


def _write(path: str, text: str, mode: int = 0o644) -> None:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(text)
    os.chmod(path, mode)


def _package(top: str, keys: list[str], planted: bool) -> None:
    head = _PLANTED if planted else ""
    _write(os.path.join(top, "easybuild", "__init__.py"), head)
    _write(os.path.join(top, "easybuild", "tools", "__init__.py"), head)
    _write(os.path.join(top, "easybuild", "tools", "bwrap.py"), head + f"_bwrap_info = dict.fromkeys({keys!r})\n")


class ProbeBwrapKeysImportTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.mkdtemp(prefix="bwrap-keys-")
        self.addCleanup(lambda: __import__("shutil").rmtree(self.tmp, ignore_errors=True))
        self.bindir = os.path.join(self.tmp, "bin")
        self.lib = os.path.join(self.tmp, "lib")
        self.work = os.path.join(self.tmp, "work")
        self.marker = os.path.join(self.tmp, "marker")
        os.makedirs(self.work)
        _write(os.path.join(self.bindir, "eb"), "#!/bin/sh\necho 'This is EasyBuild 5.4.2 (framework: 5.4.2, easyblocks: 5.4.2)'\n", 0o755)
        _write(os.path.join(self.bindir, "python3"), f'#!/bin/sh\nexec "{sys.executable}" "$@"\n', 0o755)
        _package(self.lib, ["bwrap_installpath_software", "from_pythonpath"], planted=False)
        _write(os.path.join(self.work, "json.py"), _PLANTED + "raise ImportError('planted json')\n")
        _package(self.work, ["planted"], planted=True)

    def _easybuild(self, pythonpath: str) -> dict:
        env = {"PYTHONPATH": pythonpath, "ESR_TEST_MARKER": self.marker, "LC_ALL": "C.UTF-8", "LANG": "C.UTF-8"}
        clear = ("PYTHONHOME", "PYTHONSTARTUP", "PYTHONSAFEPATH")
        done = run_cli("probe", "--json", "--path", self.work, "--eb", os.path.join(self.bindir, "eb"), env=env, cwd=self.work, clear=clear)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        return json.loads(done.stdout)["easybuild"]

    def _assert_real_import(self, report: dict) -> None:
        self.assertFalse(os.path.exists(self.marker), "a module in the current directory was imported")
        self.assertEqual(report["keys_source"], "imported")
        self.assertEqual(report["bwrap_info_keys"], ["bwrap_installpath_software", "from_pythonpath"])
        self.assertIs(report["stage_path_keys"], True)

    def test_modules_in_the_current_directory_are_not_imported(self) -> None:
        self._assert_real_import(self._easybuild(self.lib))

    def test_the_current_directory_on_pythonpath_is_dropped(self) -> None:
        for spelling in (self.work, self.work + os.sep, os.path.join(self.work, "."), ".", ""):
            with self.subTest(entry=spelling):
                self._assert_real_import(self._easybuild(os.pathsep.join([spelling, self.lib])))

    def test_no_easybuild_but_the_planted_one_falls_back_to_the_source_table(self) -> None:
        report = self._easybuild(os.path.join(self.tmp, "absent"))
        self.assertFalse(os.path.exists(self.marker), "a module in the current directory was imported")
        self.assertEqual(report["keys_source"], "source-table")
        self.assertIsNone(report["bwrap_info_keys"])


if __name__ == "__main__":
    unittest.main()
