"""forward --users and --list: who on this node still runs an old copy, and what the state root records."""

import json
import os
import re
import subprocess
import sys
import unittest

from tests.fake_eb import elf_bytes
from tests.support import lua, write
from tests.test_forward import ForwardCase

HOLDER = (
    "import mmap, sys\n"
    "f = open(sys.argv[1], 'rb')\n"
    "m = mmap.mmap(f.fileno(), 0, prot=mmap.PROT_READ)\n"
    "f.close()\n"
    "print('ready', flush=True)\n"
    "sys.stdin.read()\n"
)

ISO = re.compile(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z")


class Holder:
    """A child process that maps a file and waits."""

    def __init__(self, test, path):
        self.proc = subprocess.Popen(
            [sys.executable, "-c", HOLDER, path], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True
        )
        test.addCleanup(self.stop)
        self.proc.stdout.readline()

    @property
    def pid(self):
        return self.proc.pid

    def stop(self):
        if self.proc.poll() is None:
            self.proc.stdin.close()
            self.proc.wait(timeout=30)
        for stream in (self.proc.stdin, self.proc.stdout):
            if stream and not stream.closed:
                stream.close()


class UsersCase(ForwardCase):
    def users(self, *extra):
        return self.site.cli(
            "forward", "--users", "--software", self.software, "--state-root", self.state, *extra
        )

    def report(self, *extra, code=None):
        done = self.users("--json", *extra)
        if code is not None:
            self.assertEqual(done.returncode, code, done.stdout + done.stderr)
        return json.loads(done.stdout)

    def pids(self, rows):
        return {row["pid"] for row in rows}


class RetargetUsersTests(UsersCase):
    def setUp(self):
        super().setUp()
        self.other = self._provider("base2", "from base 2\n")
        self.remove_live()
        self.ok(self.forward(self.base, run_id="f1"))

    def test_a_process_on_the_tree_the_link_left_is_stale_until_it_exits(self):
        old_file = os.path.join(self.base[0], "PAYLOAD")
        holder = Holder(self, old_file)
        self.ok(self.forward(self.other, run_id="f2"))
        document = self.report(code=1)
        self.assertEqual(document["scope"], "this node")
        self.assertEqual(document["stale_processes"], 1)
        self.assertIsInstance(document["unreadable"], int)
        (row,) = document["forwarders"]
        self.assertEqual(row["live"], self.live)
        self.assertEqual(row["module"], "demo/1")
        self.assertEqual(row["target"], self.other[0])
        self.assertEqual(self.pids(row["stale"]), {holder.pid})
        stale = row["stale"][0]
        self.assertEqual(stale["uid"], os.getuid())
        self.assertEqual(stale["comm"], os.path.basename(sys.executable)[:15])
        self.assertEqual(stale["path"], os.path.realpath(old_file))
        self.assertEqual(stale["tree"], os.path.realpath(self.base[0]))
        self.assertEqual(stale["what"], "mapped file")
        self.assertRegex(stale["start"], ISO)
        self.assertEqual(row["current"], [])
        holder.stop()
        document = self.report(code=0)
        self.assertEqual(document["stale_processes"], 0)
        self.assertEqual(document["forwarders"][0]["stale"], [])

    def test_a_process_on_the_current_tree_is_current_and_not_stale(self):
        new_file = os.path.join(self.other[0], "PAYLOAD")
        self.ok(self.forward(self.other, run_id="f2"))
        holder = Holder(self, new_file)
        document = self.report(code=0)
        (row,) = document["forwarders"]
        self.assertEqual(row["stale"], [])
        self.assertEqual(self.pids(row["current"]), {holder.pid})

    def test_a_process_that_holds_a_file_through_the_link_is_found_by_its_real_path(self):
        holder = Holder(self, os.path.join(self.live, "PAYLOAD"))
        self.ok(self.forward(self.other, run_id="f2"))
        (row,) = self.report(code=1)["forwarders"]
        self.assertEqual(self.pids(row["stale"]), {holder.pid})

    def test_a_working_directory_counts(self):
        proc = subprocess.Popen(
            [sys.executable, "-c", "import sys; print('ready', flush=True); sys.stdin.read()"],
            cwd=self.base[0], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
        )
        self.addCleanup(lambda: (proc.stdin.close(), proc.wait(timeout=30), proc.stdout.close()))
        proc.stdout.readline()
        self.ok(self.forward(self.other, run_id="f2"))
        (row,) = self.report(code=1)["forwarders"]
        found = [r for r in row["stale"] if r["pid"] == proc.pid]
        self.assertEqual(len(found), 1)
        self.assertEqual(found[0]["what"], "working directory")

    def test_the_text_lists_counts_and_says_it_read_one_node(self):
        holder = Holder(self, os.path.join(self.base[0], "PAYLOAD"))
        self.ok(self.forward(self.other, run_id="f2"))
        done = self.users()
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn(f"{self.live} (demo/1) leads to {self.other[0]}", done.stdout)
        self.assertIn("  stale: 1 process(es)", done.stdout)
        self.assertIn(f"pid {holder.pid} uid {os.getuid()} ", done.stdout)
        self.assertIn("mapped file ", done.stdout)
        self.assertIn("  current: 0 process(es)", done.stdout)
        self.assertIn("1 forwarder(s) checked on this node, 1 stale process(es)", done.stdout)

    def test_no_stale_process_exits_0(self):
        self.ok(self.forward(self.other, run_id="f2"))
        done = self.users()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("  stale: 0 process(es)", done.stdout)
        self.assertIn("0 stale process(es)", done.stdout)

    def test_the_text_lists_ten_rows_and_counts_the_rest(self):
        holders = [Holder(self, os.path.join(self.base[0], "PAYLOAD")) for _ in range(12)]
        self.ok(self.forward(self.other, run_id="f2"))
        done = self.users()
        self.assertEqual(done.returncode, 1)
        self.assertIn("  stale: 12 process(es)", done.stdout)
        self.assertEqual(done.stdout.count("    pid "), 10)
        self.assertIn("and 2 more; --json lists all", done.stdout)
        document = self.report(code=1)
        self.assertEqual(self.pids(document["forwarders"][0]["stale"]), {h.pid for h in holders})

    def test_a_rolled_back_forward_leaves_its_tree_stale(self):
        self.ok(self.forward(self.other, run_id="f2"))
        holder = Holder(self, os.path.join(self.other[0], "PAYLOAD"))
        self.ok(self.rollback("f2"))
        (row,) = self.report(code=1)["forwarders"]
        self.assertEqual(row["target"], self.base[0])
        self.assertEqual(self.pids(row["stale"]), {holder.pid})

    def test_the_unreadable_processes_are_named_in_the_text_when_there_are_any(self):
        done = self.users()
        match = re.search(r"^unreadable: (\d+) process\(es\) could not be read", done.stdout, re.M)
        if match:
            self.assertGreater(int(match.group(1)), 0)
            self.assertIn("they are in none of the counts above", done.stdout)
        self.assertGreaterEqual(self.report()["unreadable"], 0)

    def test_users_does_not_need_a_module_directory_or_write_the_state_root(self):
        before = sorted(os.listdir(self.state))
        done = self.site.cli("forward", "--users", "--state-root", self.state)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertEqual(sorted(os.listdir(self.state)), before)

    def test_users_with_no_state_root_and_no_software_is_refused(self):
        done = self.site.cli("forward", "--users")
        self.refused(done, "--state-root or --software")

    def test_one_report_at_a_time(self):
        for other in ("--check", "--list", "--print-rpath-filter"):
            done = self.users(other)
            self.refused(done, "each report on their own")
        done = self.site.cli("forward", "--list", "--check", "--software", self.software)
        self.refused(done, "each report on their own")

    def test_a_state_root_with_no_forwarder_reports_none(self):
        empty = os.path.join(self.root, "empty-state")
        os.makedirs(empty)
        done = self.site.cli("forward", "--users", "--json", "--state-root", empty)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        document = json.loads(done.stdout)
        self.assertEqual(document["forwarders"], [])
        self.assertEqual(document["stale_processes"], 0)


class TakeOverUsersTests(UsersCase):
    def setUp(self):
        super().setUp()
        self.ok(self.forward(self.base, "--convert-directory", run_id="f1"))

    def test_a_process_on_a_generation_given_back_is_stale(self):
        self.ok(self.site.run(verify=False, FAKE_EB_PAYLOAD="local build\n"))
        generation = os.path.join(self.software, "demo", ".1.r1")
        holder = Holder(self, os.path.join(generation, "PAYLOAD"))
        document = self.report(code=0)
        (row,) = document["forwarders"]
        self.assertEqual(row["target"], generation)
        self.assertEqual(self.pids(row["stale"]), set(), "the generation is the current target")
        self.assertEqual(self.pids(row["current"]), {holder.pid})
        self.ok(self.forward(self.base, run_id="f2"))
        document = self.report(code=1)
        (row,) = document["forwarders"]
        self.assertEqual(row["target"], self.base[0])
        self.assertEqual(self.pids(row["stale"]), {holder.pid})
        self.assertEqual(row["stale"][0]["tree"], os.path.realpath(generation))

    def test_a_process_on_the_base_tree_is_stale_after_a_take_over(self):
        holder = Holder(self, os.path.join(self.base[0], "PAYLOAD"))
        self.report(code=0)
        self.ok(self.site.run(verify=False, FAKE_EB_PAYLOAD="local build\n"))
        (row,) = self.report(code=1)["forwarders"]
        self.assertEqual(self.pids(row["stale"]), {holder.pid})
        self.assertEqual(row["stale"][0]["tree"], os.path.realpath(self.base[0]))

    def test_the_directory_a_conversion_moved_aside_is_a_past_tree(self):
        hidden = os.path.join(self.software, "demo", ".1.f1")
        self.assertTrue(os.path.isfile(os.path.join(hidden, "PAYLOAD")))
        holder = Holder(self, os.path.join(hidden, "PAYLOAD"))
        (row,) = self.report(code=1)["forwarders"]
        self.assertEqual(self.pids(row["stale"]), {holder.pid})
        self.assertEqual(row["stale"][0]["tree"], os.path.realpath(hidden))


class ListTests(UsersCase):
    def setUp(self):
        super().setUp()
        self.other = self._provider("base2", "from base 2\n")
        self.remove_live()
        self.ok(self.forward(self.base, "--end-condition", "base 1.1 ships", reason="adopt the base build", run_id="f1"))

    def list(self, *extra):
        return self.site.cli("forward", "--list", "--software", self.software, "--state-root", self.state, *extra)

    def rows(self, *extra):
        done = self.list("--json", *extra)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        return json.loads(done.stdout)["forwarders"]

    def test_a_row_names_the_target_its_kind_and_the_record(self):
        (row,) = self.rows()
        self.assertEqual(row["module"], "demo/1")
        self.assertEqual(row["live"], self.live)
        self.assertEqual(row["target"], self.base[0])
        self.assertEqual(row["target_kind"], "base")
        self.assertRegex(row["since"], ISO)
        self.assertEqual(row["reason"], "adopt the base build")
        self.assertEqual(row["end_condition"], "base 1.1 ships")
        self.assertIs(row["check_findings"], False)
        self.assertEqual(row["run_id"], "f1")

    def test_a_target_under_no_recorded_base_root_is_other(self):
        self.ok(self.forward(self.other, "--allow-foreign-target", trusted=False, run_id="f2"))
        (row,) = self.rows()
        self.assertEqual(row["target"], self.other[0])
        self.assertEqual(row["target_kind"], "other", "no base root covers a foreign target")
        # A link that someone moved to a tree the records do not name.
        third = self._provider("elsewhere", "x\n")
        os.unlink(self.live)
        os.symlink(third[0], self.live)
        (row,) = self.rows()
        self.assertEqual(row["target"], third[0])
        self.assertEqual(row["target_kind"], "other")
        self.assertIs(row["check_findings"], True)

    def test_a_take_over_makes_the_target_a_generation(self):
        self.ok(self.site.run(verify=False, FAKE_EB_PAYLOAD="local build\n"))
        (row,) = self.rows()
        self.assertEqual(row["target"], os.path.join(self.software, "demo", ".1.r1"))
        self.assertEqual(row["target_kind"], "generation")
        self.assertEqual(row["reason"], "adopt the base build")
        self.assertEqual(row["end_condition"], "base 1.1 ships")
        self.assertIs(row["check_findings"], False)
        self.ok(self.forward(self.base, run_id="f2"))
        (row,) = self.rows()
        self.assertEqual(row["target_kind"], "base")

    def test_findings_are_flagged_without_being_printed(self):
        write(self.module, "-- edited\n")
        (row,) = self.rows()
        self.assertIs(row["check_findings"], True)
        done = self.list()
        self.assertEqual(done.returncode, 0)
        self.assertNotIn("differs from the recorded text", done.stdout)
        self.assertIn("findings", done.stdout)

    def test_a_path_that_is_no_link_has_no_target(self):
        os.unlink(self.live)
        os.makedirs(self.live)
        (row,) = self.rows()
        self.assertIsNone(row["target"])
        self.assertEqual(row["target_kind"], "none")
        self.assertIs(row["check_findings"], True)

    def test_the_text_is_a_table_with_a_header(self):
        done = self.list()
        self.assertEqual(done.returncode, 0, done.stderr)
        header, row = done.stdout.splitlines()
        self.assertEqual(
            header.split(), ["MODULE", "TARGET-KIND", "SINCE", "CHECK", "LIVE", "TARGET", "REASON", "END-CONDITION"]
        )
        self.assertTrue(row.startswith("demo/1  "))
        self.assertIn(self.base[0], row)
        self.assertIn("adopt the base build", row)
        self.assertIn("base 1.1 ships", row)
        self.assertEqual(header.index("SINCE"), row.index(re.search(ISO, row).group(0)))

    def test_forwarders_are_listed_by_stable_path(self):
        # A second forwarder on the same state root.
        second = os.path.join(self.software, "other", "2")
        base2 = os.path.join(self.root, "base1", "software", "other", "2")
        write(os.path.join(base2, "PAYLOAD"), "x\n")
        self.assertFalse(os.path.lexists(second))
        modules = os.path.join(self.root, "base1", "modules", "all", "other", "2.lua")
        write(modules, lua(base2, name="other", version="2"))
        write(os.path.join(base2, "lib", "libdemo.so.1"), elf_bytes(soname="libdemo.so.1"))
        done = self.site.cli(
            "forward", "--software", self.software, "--modules", self.modules, "--state-root", self.state,
            "--module", "other/2", "--to", base2, "--module-file", modules, "--reason", "second",
            "--base-root", self.root, "--run-id", "f5",
        )
        self.ok(done)
        rows = self.rows()
        self.assertEqual([r["module"] for r in rows], ["demo/1", "other/2"])
        self.assertEqual(rows[1]["reason"], "second")
        self.assertEqual(rows[1]["end_condition"], "")

    def test_an_empty_state_root_says_so(self):
        empty = os.path.join(self.root, "empty-state")
        os.makedirs(empty)
        done = self.site.cli("forward", "--list", "--state-root", empty)
        self.assertEqual(done.returncode, 0)
        self.assertIn("no forwarder is recorded", done.stdout)
        done = self.site.cli("forward", "--list", "--json", "--state-root", empty)
        self.assertEqual(json.loads(done.stdout)["forwarders"], [])

    def test_list_does_not_write_the_state_root(self):
        before = sorted(os.listdir(os.path.join(self.state, "runs")))
        self.assertEqual(self.list().returncode, 0)
        self.assertEqual(sorted(os.listdir(os.path.join(self.state, "runs"))), before)


if __name__ == "__main__":
    unittest.main()
