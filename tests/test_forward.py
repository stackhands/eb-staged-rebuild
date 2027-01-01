"""forward through the binary: adopt, give back, retarget, rollback, refusals, ledger, take over."""

import json
import os
import re
import sys
import tempfile
import unittest

from tests.fake_eb import elf_bytes
from tests.support import lua, site, write

FAKE_EB_STACK = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fake_eb_stack.py")


def _read(path):
    with open(path, encoding="utf-8") as handle:
        return handle.read()


class ForwardCase(unittest.TestCase):
    def setUp(self):
        self.site = site(self, "forward-")
        self.root = self.site.root
        self.software = self.site.software
        self.modules = self.site.modules
        self.state = self.site.state
        self.live = os.path.join(self.software, "demo", "1")
        self.module = os.path.join(self.modules, "all", "demo", "1.lua")
        self.base = self._provider("base1", "from base 1\n")

    def _provider(self, name, payload, sonames=("libdemo.so.1",)):
        """A tree of another stack, and its module file. Returns (tree, module file)."""
        tree = os.path.join(self.root, name, "software", "demo", "1")
        write(os.path.join(tree, "PAYLOAD"), payload)
        for soname in sonames:
            write(os.path.join(tree, "lib", soname + ".0"), elf_bytes(soname=soname))
            os.symlink(soname + ".0", os.path.join(tree, "lib", soname))
        module_file = os.path.join(self.root, name, "modules", "all", "demo", "1.lua")
        write(module_file, lua(tree) + "-- from the base stack\n")
        return tree, module_file

    def forwarded(self):
        """The module file a forward writes for the base1 provider."""
        return lua(self.live) + "-- from the base stack\n"

    def forward(self, provider, *extra, reason="test", run_id=None, trusted=True):
        tree, module_file = provider
        args = [
            "forward", "--software", self.software, "--modules", self.modules, "--state-root", self.state,
            "--module", "demo/1", "--to", tree, "--module-file", module_file, "--reason", reason,
        ]
        if trusted:
            args += ["--base-root", self.root]
        if run_id:
            args += ["--run-id", run_id]
        return self.site.cli(*args, *extra)

    def rollback(self, run_id):
        return self.site.cli("rollback", "--state-root", self.state, run_id)

    def journal(self, run_id):
        with open(os.path.join(self.state, "runs", run_id, "journal.json"), encoding="utf-8") as handle:
            return json.load(handle)

    def ok(self, done):
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        return done

    def refused(self, done, text):
        self.assertEqual(done.returncode, 2, done.stdout + done.stderr)
        self.assertIn(text, done.stderr)

    def remove_live(self):
        """Take the site's real demo/1 and its module file away, as for an adopt."""
        import shutil

        shutil.rmtree(self.live)
        os.unlink(self.module)


class AdoptTests(ForwardCase):
    def setUp(self):
        super().setUp()
        self.remove_live()

    def test_adopt_links_the_path_and_writes_the_module_file(self):
        self.ok(self.forward(self.base, run_id="f1"))
        self.assertTrue(os.path.islink(self.live))
        self.assertEqual(os.readlink(self.live), self.base[0])
        self.assertEqual(_read(os.path.join(self.live, "PAYLOAD")), "from base 1\n")
        self.assertEqual(_read(self.module), self.forwarded())
        journal = self.journal("f1")
        self.assertEqual(journal["kind"], "forward")
        self.assertEqual(journal["state"], "complete")
        self.assertEqual(journal["old_kind"], "missing")
        self.assertEqual(journal["new_target"], self.base[0])
        self.assertEqual(journal["reason"], "test")

    def test_rollback_removes_the_link_and_the_module_file(self):
        self.ok(self.forward(self.base, run_id="f1"))
        self.ok(self.rollback("f1"))
        self.assertFalse(os.path.lexists(self.live))
        self.assertFalse(os.path.lexists(self.module))
        self.assertEqual(self.journal("f1")["state"], "rolled_back")
        again = self.ok(self.rollback("f1"))
        self.assertIn("already rolled back", again.stdout)

    def test_an_unfinished_forward_whose_journal_others_may_write_is_not_continued(self):
        self.ok(self.forward(self.base, run_id="f1"))
        path = os.path.join(self.state, "runs", "f1", "journal.json")
        journal = self.journal("f1")
        journal["state"] = "publishing"
        write(path, json.dumps(journal, indent=2, sort_keys=True) + "\n")
        os.chmod(path, 0o664)
        self.refused(
            self.forward(self.base),
            f"journal {path} has mode 0664, which lets group or others write it; it is not read",
        )
        os.chmod(path, 0o644)
        run_dir = os.path.dirname(path)
        os.chmod(run_dir, 0o775)
        self.refused(
            self.forward(self.base),
            f"run directory {run_dir} has mode 0775, which lets group or others write it; it is not read",
        )
        os.chmod(run_dir, 0o700)
        self.assertEqual(self.journal("f1")["state"], "publishing")

    def test_same_target_says_so_and_changes_nothing(self):
        self.ok(self.forward(self.base, run_id="f1"))
        before = sorted(os.listdir(os.path.join(self.state, "runs")))
        done = self.ok(self.forward(self.base))
        self.assertIn("already links to", done.stdout)
        self.assertEqual(sorted(os.listdir(os.path.join(self.state, "runs"))), before)

    def test_dry_run_changes_nothing_and_json_names_the_action(self):
        done = self.ok(self.forward(self.base, "--dry-run", "--json"))
        document = json.loads(done.stdout)
        self.assertEqual(document["action"], "adopt")
        self.assertTrue(document["dry_run"])
        self.assertEqual(document["old_kind"], "missing")
        self.assertEqual(document["new_target"], self.base[0])
        self.assertFalse(os.path.lexists(self.live))
        self.assertFalse(os.path.lexists(self.module))
        self.assertFalse(os.path.lexists(self.state))

    def test_json_result_names_the_run(self):
        done = self.ok(self.forward(self.base, "--json", run_id="f1"))
        document = json.loads(done.stdout)
        self.assertEqual(document["run_id"], "f1")
        self.assertEqual(document["state"], "complete")
        self.assertEqual(document["live_path"], self.live)

    def test_status_shows_the_forward(self):
        self.ok(self.forward(self.base, run_id="f1", reason="fix the thing"))
        text = self.ok(self.site.cli("status", "--state-root", self.state)).stdout
        self.assertIn("f1  complete  forward  demo/1", text)
        self.assertIn("reason: fix the thing", text)
        rows = json.loads(self.ok(self.site.cli("status", "--state-root", self.state, "--json")).stdout)["runs"]
        self.assertEqual(rows[0]["kind"], "forward")
        self.assertEqual(rows[0]["new_target"], self.base[0])
        self.assertEqual(rows[0]["old_kind"], "missing")

    def test_refusals_come_before_any_change(self):
        tree, module_file = self.base
        gone = os.path.join(self.root, "nowhere", "demo", "1")
        done = self.site.cli(
            "forward", "--software", self.software, "--modules", self.modules, "--state-root", self.state,
            "--module", "demo/1", "--to", gone, "--module-file", module_file, "--reason", "x",
        )
        self.refused(done, "does not exist")
        write(os.path.join(self.root, "file", "demo", "1"), "x")
        done = self.site.cli(
            "forward", "--software", self.software, "--modules", self.modules, "--state-root", self.state,
            "--module", "demo/1", "--to", os.path.join(self.root, "file", "demo", "1"),
            "--module-file", module_file, "--reason", "x",
        )
        self.refused(done, "is not a directory")
        other = os.path.join(self.root, "other", "demo", "2")
        os.makedirs(other)
        done = self.site.cli(
            "forward", "--software", self.software, "--modules", self.modules, "--state-root", self.state,
            "--module", "demo/1", "--to", other, "--module-file", module_file, "--reason", "x",
        )
        self.refused(done, "does not end in demo/1")
        bare = os.path.join(self.root, "bare.lua")
        write(bare, 'local root = "/elsewhere/demo/1"\n')
        done = self.site.cli(
            "forward", "--software", self.software, "--modules", self.modules, "--state-root", self.state,
            "--module", "demo/1", "--to", tree, "--module-file", bare, "--reason", "x",
        )
        self.refused(done, "does not contain")
        for path in (self.live, self.module, self.state):
            self.assertFalse(os.path.lexists(path), path)

    def test_a_module_name_without_a_version_is_refused(self):
        done = self.site.cli(
            "forward", "--software", self.software, "--modules", self.modules, "--state-root", self.state,
            "--module", "demo", "--to", self.base[0], "--module-file", self.base[1], "--reason", "x",
        )
        self.refused(done, "NAME/VERSION")

    def test_state_root_on_another_file_system_is_refused(self):
        shm = "/dev/shm"
        if not os.path.isdir(shm) or os.stat(shm).st_dev == os.stat(self.software).st_dev:
            self.skipTest("no second file system is mounted at /dev/shm")
        state = tempfile.mkdtemp(prefix="forward-state-", dir=shm)
        self.addCleanup(lambda: __import__("shutil").rmtree(state, ignore_errors=True))
        done = self.site.cli(
            "forward", "--software", self.software, "--modules", self.modules, "--state-root", state,
            "--module", "demo/1", "--to", self.base[0], "--module-file", self.base[1], "--reason", "x",
        )
        self.refused(done, "different filesystems")
        self.assertFalse(os.path.lexists(self.live))


class ConvertTests(ForwardCase):
    """The live path holds a real directory: refused unless --convert-directory."""

    def forward(self, provider, *extra, **kw):
        return super().forward(provider, "--convert-directory", *extra, **kw)

    def test_a_directory_is_refused_without_the_flag(self):
        done = ForwardCase.forward(self, self.base, run_id="f1")
        self.refused(done, "--convert-directory")
        self.assertFalse(os.path.islink(self.live))
        self.assertFalse(os.path.lexists(self.state))

    def test_convert_exchanges_the_directory_for_the_link(self):
        self.ok(self.forward(self.base, run_id="f1"))
        self.assertTrue(os.path.islink(self.live))
        kept = os.path.join(self.software, "demo", ".1.f1")
        self.assertEqual(_read(os.path.join(kept, "PAYLOAD")), "old\n")
        self.assertEqual(_read(self.module), self.forwarded())
        journal = self.journal("f1")
        self.assertEqual(journal["old_kind"], "directory")
        self.assertEqual(journal["modules_plan"][0]["retired"], kept)

    def test_convert_rollback_restores_the_directory_and_the_module_file(self):
        original = _read(self.module)
        self.ok(self.forward(self.base, run_id="f1"))
        self.ok(self.rollback("f1"))
        self.assertFalse(os.path.islink(self.live))
        self.assertEqual(_read(os.path.join(self.live, "PAYLOAD")), "old\n")
        self.assertEqual(_read(self.module), original)
        self.assertFalse(os.path.lexists(os.path.join(self.software, "demo", ".1.f1")))

    def test_a_refused_dry_run_does_not_say_it_would_undo(self):
        self.ok(self.forward(self.base, run_id="f1"))
        os.unlink(self.live)
        os.makedirs(self.live)
        dry = self.site.cli("rollback", "--state-root", self.state, "--dry-run", "f1")
        real = self.rollback("f1")
        self.assertEqual(dry.returncode, 2, dry.stdout + dry.stderr)
        self.assertEqual(real.returncode, 2, real.stdout + real.stderr)
        self.assertNotIn("would undo run f1", dry.stdout + dry.stderr)
        self.assertEqual(dry.stderr, real.stderr)
        self.assertTrue(os.path.isdir(self.live))
        self.assertFalse(os.path.islink(self.live))

    def test_gc_collects_the_directory_after_the_grace_period(self):
        self.ok(self.forward(self.base, run_id="f1"))
        kept = os.path.join(self.software, "demo", ".1.f1")
        self.assertTrue(os.path.isdir(kept))
        self.ok(self.site.cli("gc", "--state-root", self.state, "--grace-hours", "1000"))
        self.assertTrue(os.path.isdir(kept))
        self.ok(self.site.cli("gc", "--state-root", self.state, "--grace-hours", "0"))
        self.assertFalse(os.path.lexists(kept))
        self.assertTrue(os.path.islink(self.live))

    def test_a_missing_soname_is_refused_and_can_be_allowed(self):
        write(os.path.join(self.live, "lib", "libold.so.3"), elf_bytes(soname="libold.so.3"))
        write(os.path.join(self.live, "lib64", "libnew.so.2"), elf_bytes(soname="libnew.so.2"))
        done = self.forward(self.base)
        self.refused(done, "libnew.so.2, libold.so.3")
        self.assertFalse(os.path.islink(self.live))
        done = self.forward(self.base, "--allow-missing-soname", "libold.so.3")
        self.refused(done, "libnew.so.2")
        self.assertNotIn("libold.so.3", done.stderr.split("provides:")[1])
        self.ok(self.forward(self.base, "--allow-missing-soname", "libold.so.3", "--allow-missing-soname", "libnew.so.2"))
        self.assertTrue(os.path.islink(self.live))

    def test_dry_run_of_a_give_back_names_the_kept_directory(self):
        done = self.ok(self.forward(self.base, "--dry-run", "--json"))
        document = json.loads(done.stdout)
        self.assertEqual(document["action"], "convert")
        self.assertEqual(document["old_kind"], "directory")
        self.assertFalse(os.path.islink(self.live))

    def test_a_tree_inside_the_live_path_is_refused(self):
        done = self.forward((self.live, self.module))
        self.refused(done, "is the live path")


class TrustTests(ForwardCase):
    def setUp(self):
        super().setUp()
        self.remove_live()

    def test_a_target_under_no_trusted_root_is_refused(self):
        outside = tempfile.mkdtemp(prefix="forward-foreign-")
        self.addCleanup(lambda: __import__("shutil").rmtree(outside, ignore_errors=True))
        tree = os.path.join(outside, "software", "demo", "1")
        write(os.path.join(tree, "PAYLOAD"), "foreign\n")
        module_file = os.path.join(outside, "demo", "1.lua")
        write(module_file, lua(tree))
        self.refused(self.forward((tree, module_file), trusted=False), "under no trusted root")
        self.refused(self.forward((tree, module_file), "--base-root", self.root, trusted=False), "under no trusted root")
        self.assertFalse(os.path.lexists(self.live))
        self.ok(self.forward((tree, module_file), "--allow-foreign-target", trusted=False))
        self.assertEqual(os.readlink(self.live), tree)

    def test_a_target_under_a_given_base_root_is_accepted(self):
        self.ok(self.forward(self.base, "--base-root", os.path.join(self.root, "base1"), trusted=False))
        self.assertTrue(os.path.islink(self.live))


class CheckTests(ForwardCase):
    def setUp(self):
        super().setUp()
        self.remove_live()
        self.ok(self.forward(self.base, "--end-condition", "base 1.1 ships", run_id="f1"))

    def check(self, *extra):
        return self.site.cli(
            "forward", "--check", "--software", self.software, "--modules", self.modules,
            "--state-root", self.state, *extra,
        )

    def findings(self, done):
        return {f["finding"] for f in json.loads(done.stdout)["findings"]}

    def test_a_clean_state_has_no_finding(self):
        done = self.ok(self.check("--json"))
        self.assertEqual(json.loads(done.stdout)["forwarders"], 1)
        self.assertEqual(self.findings(done), set())

    def test_a_module_file_that_changed_is_reported(self):
        write(self.module, "-- edited\n")
        done = self.check("--json")
        self.assertEqual(done.returncode, 1)
        self.assertEqual(self.findings(done), {"module-file-changed"})

    def test_a_republished_base_module_file_is_reported(self):
        write(self.base[1], lua(self.base[0]) + "-- republished\n")
        done = self.check("--json")
        self.assertEqual(done.returncode, 1)
        self.assertEqual(self.findings(done), {"base-module-changed"})

    def test_a_retargeted_link_and_a_directory_are_reported(self):
        other = self._provider("base2", "from base 2\n")
        os.unlink(self.live)
        os.symlink(other[0], self.live)
        self.assertEqual(self.findings(self.check("--json")), {"target-changed"})
        os.unlink(self.live)
        os.makedirs(self.live)
        done = self.check("--json")
        self.assertEqual(done.returncode, 1)
        self.assertEqual(self.findings(done), {"not-a-link"})

    def test_a_missing_target_is_reported(self):
        import shutil

        shutil.rmtree(self.base[0])
        self.assertIn("target-missing", self.findings(self.check("--json")))

    def test_the_rpath_filter_lists_the_defaults_and_the_base_root(self):
        done = self.ok(self.site.cli(
            "forward", "--print-rpath-filter", "--software", self.software, "--modules", self.modules,
            "--state-root", self.state,
        ))
        parts = done.stdout.strip().split(",")
        self.assertEqual(parts[:2], ["/lib.*", "/usr.*"])
        self.assertEqual(len(parts), 3)
        tree = os.path.realpath(self.base[0])
        self.assertEqual(parts[2], re.escape(tree).replace("\\-", "-").replace("\\/", "/") + "/.*")
        self.assertIsNotNone(re.fullmatch(parts[2], os.path.join(tree, "lib", "libdemo.so.1.0")))
        self.assertIsNone(re.fullmatch(parts[2], os.path.join(self.root, "base1", "software", "other", "1.0", "lib")))

    def test_the_journal_records_digests_and_the_end_condition(self):
        journal = self.journal("f1")
        self.assertEqual(journal["end_condition"], "base 1.1 ships")
        self.assertEqual(len(journal["base_module_sha256"]), 64)
        self.assertIn("lib/libdemo.so.1.0", journal["new_libs"])


class RetargetTests(ForwardCase):
    def setUp(self):
        super().setUp()
        self.other = self._provider("base2", "from base 2\n")
        self.remove_live()
        self.ok(self.forward(self.base, run_id="f1"))

    def test_retarget_renames_a_new_link_over_the_old_one(self):
        self.ok(self.forward(self.other, run_id="f2"))
        self.assertEqual(os.readlink(self.live), self.other[0])
        journal = self.journal("f2")
        self.assertEqual(journal["old_kind"], "link")
        self.assertEqual(journal["old_target"], self.base[0])
        self.assertEqual(journal["new_target"], self.other[0])
        self.assertEqual(os.listdir(os.path.join(self.software, "demo")), ["1"])

    def test_rollback_restores_the_previous_target(self):
        self.ok(self.forward(self.other, run_id="f2"))
        self.ok(self.rollback("f2"))
        self.assertEqual(os.readlink(self.live), self.base[0])
        self.assertEqual(_read(self.module), self.forwarded())

    def test_a_target_without_the_sonames_of_the_current_one_is_refused(self):
        bare = self._provider("base3", "from base 3\n", sonames=())
        self.refused(self.forward(bare), "libdemo.so.1")
        self.assertEqual(os.readlink(self.live), self.base[0])


class LedgerTests(ForwardCase):
    def setUp(self):
        super().setUp()
        self.remove_live()
        stack = os.path.join(self.root, "eb-stack")
        write(stack, f'#!/bin/sh\nexec "{sys.executable}" "{FAKE_EB_STACK}" "$@"\n', 0o755)
        self.log = os.path.join(self.root, "stack.jsonl")
        config = {
            "eb_stack": stack,
            "log": self.log,
            "key": os.path.join(self.root, "unused.pem"),
            "head": os.path.join(self.root, "head.json"),
            "public_key": os.path.join(self.root, "unused.pub"),
            "actor": "forward-test",
            "stack": "2026.06",
            "target": "x86_64/generic",
            "action": "rebuild-inplace",
            "required": True,
            "timeout": 30,
        }
        self.config = os.path.join(self.root, "ledger.json")
        write(self.config, json.dumps(config))

    def entries(self):
        return [json.loads(line) for line in _read(self.log).splitlines() if line.strip()]

    def test_forward_and_rollback_publish_records(self):
        self.ok(self.forward(self.base, "--ledger-config", self.config, run_id="f1", reason="local fix"))
        entries = self.entries()
        self.assertEqual([(e["action"], e["stage"]) for e in entries], [("forward", "started"), ("forward", "finished")])
        for entry in entries:
            self.assertEqual(entry["module"], "demo/1")
            self.assertEqual(entry["location"], self.live)
            self.assertEqual(entry["reason"], "local fix")
            self.assertEqual(entry["modulefile"]["path"], self.module)
            self.assertEqual(entry["build"]["old_kind"], "missing")
            self.assertEqual(entry["build"]["new_target"], self.base[0])
        self.ok(self.rollback("f1"))
        entries = self.entries()
        self.assertEqual(
            [(e["action"], e["stage"]) for e in entries[2:]],
            [("unforward", "started"), ("unforward", "finished")],
        )
        self.assertEqual(entries[2]["corrects"], entries[1]["id"])


class TakeOverTests(ForwardCase):
    """run on a live path that is a forwarder link."""

    def setUp(self):
        super().setUp()
        self.ok(self.forward(self.base, "--convert-directory", "--end-condition", "base 1.1 ships", run_id="f1"))
        self.assertTrue(os.path.islink(self.live))

    def test_run_points_the_link_at_a_hidden_generation(self):
        done = self.site.run(verify=False, FAKE_EB_PAYLOAD="local build\n")
        self.ok(done)
        generation = os.path.join(self.software, "demo", ".1.r1")
        self.assertTrue(os.path.islink(self.live))
        self.assertEqual(os.readlink(self.live), generation)
        self.assertEqual(_read(os.path.join(self.live, "PAYLOAD")), "local build\n")
        self.assertEqual(_read(os.path.join(self.base[0], "PAYLOAD")), "from base 1\n")
        self.assertEqual(self.journal("r1")["state"], "complete")

    def test_rollback_points_the_link_back_and_restores_the_module_file(self):
        forwarded = _read(self.module)
        self.ok(self.site.run(verify=False, FAKE_EB_PAYLOAD="local build\n"))
        self.assertNotEqual(_read(self.module), forwarded)
        self.ok(self.rollback("r1"))
        self.assertTrue(os.path.islink(self.live))
        self.assertEqual(os.readlink(self.live), self.base[0])
        self.assertEqual(_read(self.module), forwarded)

    def test_give_back_retargets_the_link_and_rollback_undoes_it(self):
        self.ok(self.site.run(verify=False, FAKE_EB_PAYLOAD="local build\n"))
        generation = os.path.join(self.software, "demo", ".1.r1")
        done = self.ok(self.forward(self.base, run_id="f2"))
        self.assertEqual(os.readlink(self.live), self.base[0])
        self.assertTrue(os.path.isdir(generation))
        self.assertIn("base 1.1 ships", done.stdout)
        self.ok(self.rollback("f2"))
        self.assertEqual(os.readlink(self.live), generation)
        self.assertEqual(_read(os.path.join(self.live, "PAYLOAD")), "local build\n")

    def test_gc_keeps_the_live_generation_and_collects_the_one_given_back(self):
        generation = os.path.join(self.software, "demo", ".1.r1")
        self.ok(self.site.run(verify=False, FAKE_EB_PAYLOAD="local build\n"))
        self.ok(self.site.cli("gc", "--state-root", self.state, "--grace-hours", "0"))
        self.assertTrue(os.path.isdir(generation))
        self.ok(self.forward(self.base, run_id="f2"))
        self.ok(self.site.cli("gc", "--state-root", self.state, "--grace-hours", "1000"))
        self.assertTrue(os.path.isdir(generation))
        self.ok(self.site.cli("gc", "--state-root", self.state, "--grace-hours", "0"))
        self.assertFalse(os.path.lexists(generation))
        self.assertEqual(os.readlink(self.live), self.base[0])

    def test_the_bwrap_backend_is_refused_with_the_way_out(self):
        done = self.site.cli(
            "run", "--software", self.software, "--modules", self.modules, "--state-root", self.state,
            "--backend", "bwrap", "--eb", self.site.eb, "--run-id", "r2", "--skip-live-check",
            "--module", "demo/1", "--", "demo-1.eb",
        )
        self.refused(done, "--backend installpath")
        self.assertTrue(os.path.islink(self.live))

    def test_a_link_to_another_place_is_still_refused(self):
        os.unlink(self.live)
        write(os.path.join(self.root, "elsewhere", "PAYLOAD"), "x")
        os.symlink(os.path.join(self.root, "elsewhere"), self.live)
        done = self.site.run(verify=False)
        self.assertNotEqual(done.returncode, 0)
        self.assertIn("is a symlink", done.stderr)

    def test_resume_of_a_forward_names_the_way_to_finish_it(self):
        done = self.site.cli("resume", "--state-root", self.state, "f1")
        self.refused(done, "forward record")

    def test_rollback_latest_skips_forward_records(self):
        self.ok(self.site.run(verify=False, FAKE_EB_PAYLOAD="a\n"))
        self.ok(self.site.cli("rollback", "--state-root", self.state, "--latest"))
        self.assertTrue(os.path.islink(self.live))


if __name__ == "__main__":
    unittest.main()
