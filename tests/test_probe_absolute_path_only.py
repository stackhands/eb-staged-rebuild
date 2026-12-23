"""probe takes bwrap, unshare and eb from absolute PATH entries only.

An empty PATH entry and a relative one name a directory under the current
directory. A file there is never the program probe reports or runs.
"""

from __future__ import annotations

import json
import os
import tempfile
import unittest

from tests.support import run_cli

_MARK = "#!/bin/sh\n: > \"${0%/*}/ran-${0##*/}\"\necho 'This is EasyBuild 5.4.2'\n"


def _script(path: str) -> None:
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(_MARK)
    os.chmod(path, 0o755)


class ProbeAbsolutePathOnlyTests(unittest.TestCase):
    def _probe(self, cwd: str, path_env: str, eb: str = "eb") -> dict:
        work = os.path.join(cwd, "work")
        os.makedirs(work, exist_ok=True)
        env = {"PATH": path_env, "LC_ALL": "C.UTF-8", "LANG": "C.UTF-8"}
        done = run_cli("probe", "--json", "--no-create", "--path", work, "--eb", eb, env=env, cwd=cwd)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertEqual(done.stderr, "")
        return json.loads(done.stdout)

    def _assert_nothing_taken(self, report: dict, directory: str) -> None:
        self.assertIsNone(report["bwrap"]["path"])
        self.assertFalse(report["bwrap"]["installed"])
        self.assertIsNone(report["userns_sandbox"]["path"])
        self.assertFalse(report["userns_sandbox"]["installed"])
        self.assertIsNone(report["easybuild"]["path"])
        self.assertFalse(report["easybuild"]["found"])
        self.assertEqual([name for name in os.listdir(directory) if name.startswith("ran-")], [])

    def test_a_relative_path_directory_is_not_searched(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bindir = os.path.join(tmp, "bin")
            os.makedirs(bindir)
            for name in ("bwrap", "unshare", "eb"):
                _script(os.path.join(bindir, name))
            for path_env in ("bin", "./bin", "bin:"):
                with self.subTest(path=path_env):
                    self._assert_nothing_taken(self._probe(tmp, path_env), bindir)

    def test_an_empty_path_entry_is_not_the_current_directory(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            for name in ("bwrap", "unshare", "eb"):
                _script(os.path.join(tmp, name))
            for path_env in (":", ".", ".:", "::"):
                with self.subTest(path=path_env):
                    self._assert_nothing_taken(self._probe(tmp, path_env), tmp)

    def test_an_absolute_entry_after_a_relative_one_is_used(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            planted = os.path.join(tmp, "bin")
            real = os.path.join(tmp, "real")
            for directory in (planted, real):
                os.makedirs(directory)
                for name in ("bwrap", "unshare", "eb"):
                    _script(os.path.join(directory, name))
            report = self._probe(tmp, "bin::" + real)
            self.assertEqual(report["bwrap"]["path"], os.path.join(real, "bwrap"))
            self.assertEqual(report["userns_sandbox"]["path"], os.path.join(real, "unshare"))
            self.assertEqual(report["easybuild"]["path"], os.path.join(real, "eb"))
            self.assertEqual([name for name in os.listdir(planted) if name.startswith("ran-")], [])

    def test_a_relative_eb_given_on_purpose_is_run(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bindir = os.path.join(tmp, "bin")
            os.makedirs(bindir)
            _script(os.path.join(bindir, "eb"))
            report = self._probe(tmp, "/nonexistent", eb="bin/eb")
            self.assertTrue(report["easybuild"]["found"])
            self.assertEqual(report["easybuild"]["path"], "bin/eb")
            self.assertIn("ran-eb", os.listdir(bindir))


if __name__ == "__main__":
    unittest.main()
