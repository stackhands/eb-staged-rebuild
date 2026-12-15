"""--prepare-arg: the preparation program gets its arguments before the context path.

A run records them in its journal, so a resumed run calls the program with
the same argv. A run without them records nothing new. Runs the program
TOOL_BIN names.

    TOOL_BIN=zig-out/bin/eb-staged-rebuild python3 -m unittest -v tests.test_cli_prepare_args
"""

import os
import unittest

from tests.support import write
from tests.support import site as make_site


def recorder(path, argv_file, status):
    write(path, f'#!/bin/sh\nprintf "%s\\n" "$0" "$@" > "{argv_file}"\nexit {status}\n', 0o755)


class PrepareArgsCliTests(unittest.TestCase):
    def setUp(self):
        self.previous_umask = os.umask(0o022)

    def tearDown(self):
        os.umask(self.previous_umask)

    def test_the_arguments_come_first_and_a_resume_passes_them_again(self):
        site = make_site(self, "prepare-args-")
        prepare = os.path.join(site.root, "prepare")
        argv_file = os.path.join(site.root, "argv")
        context = os.path.join(site.state, "runs", "r1", "prepare-context.json")
        expected = [prepare, "exec", "staged-prepare", "--gid=4242", context]
        recorder(prepare, argv_file, 42)
        stopped = site.run("--prepare", prepare, "--prepare-arg", "exec", "--prepare-arg", "staged-prepare",
                           "--prepare-arg=--gid=4242", verify=False)
        self.assertEqual(stopped.returncode, 42, stopped.stdout + stopped.stderr)
        with open(argv_file, encoding="utf-8") as handle:
            self.assertEqual(handle.read().splitlines(), expected)
        self.assertEqual(site.journal()["prepare_args"], expected[1:-1])
        os.unlink(argv_file)
        recorder(prepare, argv_file, 0)
        done = site.cli("resume", "--state-root", site.state, "r1")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        with open(argv_file, encoding="utf-8") as handle:
            self.assertEqual(handle.read().splitlines(), expected)

    def test_a_run_without_them_records_none(self):
        site = make_site(self, "prepare-args-none-")
        prepare = os.path.join(site.root, "prepare")
        argv_file = os.path.join(site.root, "argv")
        recorder(prepare, argv_file, 42)
        stopped = site.run("--prepare", prepare, verify=False)
        self.assertEqual(stopped.returncode, 42, stopped.stdout + stopped.stderr)
        with open(argv_file, encoding="utf-8") as handle:
            self.assertEqual(handle.read().splitlines(),
                             [prepare, os.path.join(site.state, "runs", "r1", "prepare-context.json")])
        self.assertNotIn("prepare_args", site.journal())

    def test_an_argument_without_a_program_is_refused(self):
        site = make_site(self, "prepare-args-alone-")
        done = site.run("--prepare-arg", "exec", verify=False)
        self.assertEqual(done.returncode, 2, done.stdout + done.stderr)
        self.assertIn("--prepare-arg needs --prepare", done.stderr)
        self.assertFalse(os.path.exists(site.journal_path()))


if __name__ == "__main__":
    unittest.main()
