"""Require the packaging check to distinguish a match from an input error."""

from pathlib import Path
import subprocess
import tempfile
import unittest


CHECK = Path(__file__).resolve().parents[1] / "tools" / "check-release"
MARKERS = (
    "EB_STAGED_REBUILD_ACL_MODEL",
    "EB_STAGED_REBUILD_ACL_FAULT",
    "EB_STAGED_REBUILD_ACL_STORE",
    "EB_STAGED_REBUILD_FAIL_AT",
    "EB_STAGED_REBUILD_PAUSE_AT",
    "EB_STAGED_REBUILD_PAUSE_READY",
    "EB_STAGED_REBUILD_PAUSE_SECONDS",
    "EB_STAGED_REBUILD_NOW",
)


class ReleaseControls(unittest.TestCase):
    def check_status(self, path, status):
        result = subprocess.run(["bash", CHECK, path], capture_output=True, timeout=20)
        self.assertEqual(result.returncode, status, result.stderr)

    def test_binary(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "candidate"
            self.check_status(path, 2)
            self.check_status(folder, 2)
            path.touch()
            self.check_status(path, 2)
            path.write_bytes(b"\x7fELF\x00program\xff")
            self.check_status(path, 0)
            alias = path.with_suffix(".link")
            alias.symlink_to(path)
            self.check_status(alias, 2)
            for marker in MARKERS:
                with self.subTest(control=marker):
                    path.write_bytes(b"\x7fELF\x00" + marker.encode() + b"\x00")
                    self.check_status(path, 1)


if __name__ == "__main__":
    unittest.main()
