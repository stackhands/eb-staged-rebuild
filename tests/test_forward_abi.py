"""forward and run: the interface check, the take over record, the give back guard, the library check."""

import hashlib
import json
import os
import sys
import unittest

from tests.fake_eb import elf_bytes, elf_library
from tests.support import lua, write
from tests.test_forward import FAKE_EB_STACK, ForwardCase

SONAME = "libdemo.so.1"

OLD = [
    ("keep", "func", 0),
    ("gone", "func", 0),
    ("table", "object", 8),
    ("slot", "tls", 4),
    ("sized", "func", 10),
]
OLD_VERSIONS = ["V_1", "V_2"]


def _digest(path):
    with open(path, "rb") as handle:
        return hashlib.sha256(handle.read()).hexdigest()


class AbiCase(ForwardCase):
    """A forwarder at demo/1 that leads to a provider with a known interface."""

    def library(self, symbols, versions=(), soname=SONAME):
        return elf_bytes(soname=soname, symbols=symbols, versions=versions)

    def abi_provider(self, name, symbols, versions=(), data=None):
        """A tree of another stack with one library of the given interface. Returns (tree, module file)."""
        tree = os.path.join(self.root, name, "software", "demo", "1")
        write(os.path.join(tree, "PAYLOAD"), name + "\n")
        write(os.path.join(tree, "lib", SONAME + ".0"), data if data is not None else self.library(symbols, versions))
        os.symlink(SONAME + ".0", os.path.join(tree, "lib", SONAME))
        module_file = os.path.join(self.root, name, "modules", "all", "demo", "1.lua")
        write(module_file, lua(tree) + "-- from the base stack\n")
        return tree, module_file

    def runs(self):
        return sorted(os.listdir(os.path.join(self.state, "runs")))

    def dry(self, provider, *extra):
        return json.loads(self.ok(self.forward(provider, "--dry-run", "--json", *extra)).stdout)


class RetargetInterfaceTests(AbiCase):
    def setUp(self):
        super().setUp()
        self.remove_live()
        self.old = self.abi_provider("abi-old", OLD, OLD_VERSIONS)
        self.ok(self.forward(self.old, run_id="f1"))

    def without(self, *names, replace=None):
        replace = replace or {}
        out = []
        for name, kind, size in OLD:
            if name in names:
                continue
            out.append((name, kind, replace.get(name, size)))
        return out

    def test_a_missing_symbol_is_refused_before_any_change(self):
        new = self.abi_provider("abi-new", self.without("gone"), OLD_VERSIONS)
        done = self.forward(new)
        self.refused(done, "lacks 1 exported symbol(s)")
        self.assertIn("gone", done.stderr)
        self.assertIn("--allow-abi-change", done.stderr)
        self.assertEqual(os.readlink(self.live), self.old[0])
        self.assertEqual(self.runs(), ["f1"])

    def test_the_message_lists_ten_names_and_counts_the_rest(self):
        many = [(f"s{n:02d}", "func", 0) for n in range(12)]
        old = self.abi_provider("abi-many", many)
        self.ok(self.forward(old, "--allow-abi-change", run_id="f2"))
        new = self.abi_provider("abi-few", [("other", "func", 0)])
        done = self.forward(new)
        self.refused(done, "lacks 12 exported symbol(s)")
        self.assertIn("s00, s01, s02, s03, s04, s05, s06, s07, s08, s09, and 2 more", done.stderr)
        self.assertNotIn("s10,", done.stderr)

    def test_a_resized_object_is_refused_with_the_reason(self):
        new = self.abi_provider("abi-new", self.without(replace={"table": 16}), OLD_VERSIONS)
        done = self.forward(new)
        self.refused(done, "changes the size of 1 data symbol(s)")
        self.assertIn("table (8 to 16 bytes)", done.stderr)
        self.assertIn("copy relocation", done.stderr)
        self.assertEqual(os.readlink(self.live), self.old[0])

    def test_a_resized_thread_local_symbol_is_refused(self):
        new = self.abi_provider("abi-new", self.without(replace={"slot": 8}), OLD_VERSIONS)
        done = self.forward(new)
        self.refused(done, "changes the size of 1 data symbol(s)")
        self.assertIn("slot (4 to 8 bytes)", done.stderr)

    def test_the_size_of_a_function_is_not_compared(self):
        new = self.abi_provider("abi-new", self.without(replace={"sized": 99}), OLD_VERSIONS)
        self.ok(self.forward(new))
        self.assertEqual(os.readlink(self.live), new[0])

    def test_a_missing_version_definition_is_refused(self):
        new = self.abi_provider("abi-new", OLD, ["V_1"])
        done = self.forward(new)
        self.refused(done, "lacks 1 symbol version definition(s)")
        self.assertIn("V_2", done.stderr)

    def test_the_flag_for_a_give_back_is_named_on_another_action(self):
        new = self.abi_provider("abi-new", OLD, OLD_VERSIONS)
        done = self.ok(self.forward(new, "--expect-lib-change"))
        self.assertIn("applies to a give back", done.stdout)
        self.assertEqual(os.readlink(self.live), new[0])

    def test_added_symbols_and_versions_are_accepted(self):
        new = self.abi_provider("abi-new", OLD + [("extra", "func", 0)], OLD_VERSIONS + ["V_3"])
        self.ok(self.forward(new))
        self.assertEqual(os.readlink(self.live), new[0])

    def test_symbols_that_are_not_exported_are_not_compared(self):
        old = self.abi_provider(
            "abi-hidden",
            [("keep", "func", 0), {"name": "internal", "type": "func", "size": 0, "visibility": "hidden"}, {"name": "local", "type": "func", "size": 0, "bind": "local"}],
        )
        self.ok(self.forward(old, "--allow-abi-change", run_id="f2"))
        new = self.abi_provider("abi-bare", [("keep", "func", 0)])
        self.ok(self.forward(new))

    def test_the_override_turns_each_refusal_into_a_warning_and_records_it(self):
        new = self.abi_provider("abi-new", self.without("gone", replace={"table": 16}), ["V_1"])
        done = self.ok(self.forward(new, "--allow-abi-change", run_id="f2"))
        self.assertIn("warning: ", done.stdout)
        self.assertIn("gone", done.stdout)
        self.assertIn("table (8 to 16 bytes)", done.stdout)
        self.assertIn("V_2", done.stdout)
        self.assertEqual(os.readlink(self.live), new[0])
        journal = self.journal("f2")
        self.assertIs(journal["abi_override"], True)
        found = journal["abi_findings"][SONAME]
        self.assertEqual(found["missing_symbols"], ["gone"])
        self.assertEqual(found["resized_objects"], [{"name": "table", "old": 8, "new": 16}])
        self.assertEqual(found["missing_versions"], ["V_2"])

    def test_an_override_without_a_difference_records_nothing(self):
        new = self.abi_provider("abi-new", OLD + [("extra", "func", 0)], OLD_VERSIONS)
        self.ok(self.forward(new, "--allow-abi-change", run_id="f2"))
        self.assertNotIn("abi_override", self.journal("f2"))

    def test_dry_run_prints_the_findings_and_refuses_nothing(self):
        new = self.abi_provider("abi-new", self.without("gone"), OLD_VERSIONS)
        done = self.ok(self.forward(new, "--dry-run"))
        self.assertIn("would refuse: ", done.stdout)
        self.assertIn("gone", done.stdout)
        self.assertEqual(os.readlink(self.live), self.old[0])
        self.assertEqual(self.runs(), ["f1"])

    def test_json_carries_the_abi_object_per_soname(self):
        new = self.abi_provider("abi-new", self.without("gone", replace={"table": 16}), ["V_1"])
        document = self.dry(new)
        self.assertEqual(
            document["abi"],
            {
                SONAME: {
                    "missing_symbols": ["gone"],
                    "resized_objects": [{"name": "table", "old": 8, "new": 16}],
                    "missing_versions": ["V_2"],
                }
            },
        )
        self.assertEqual(document["abi_notes"], [])
        self.assertIsNone(document["base_libs_changed"])

    def test_json_of_a_finished_forward_has_empty_lists_when_the_interface_holds(self):
        new = self.abi_provider("abi-new", OLD, OLD_VERSIONS)
        document = json.loads(self.ok(self.forward(new, "--json")).stdout)
        self.assertEqual(
            document["abi"], {SONAME: {"missing_symbols": [], "resized_objects": [], "missing_versions": []}}
        )

    def test_a_damaged_library_is_skipped_with_a_note(self):
        good = self.library(OLD, OLD_VERSIONS)
        new = self.abi_provider("abi-new", (), data=good[:-40])
        document = self.dry(new)
        self.assertEqual(document["abi"], {})
        self.assertEqual(len(document["abi_notes"]), 1)
        self.assertIn("not compared", document["abi_notes"][0])
        self.ok(self.forward(new))
        self.assertEqual(os.readlink(self.live), new[0])

    def read_and_compared(self, **kind):
        """A replacement with the interface of the old library, in a form the old reader skipped."""
        new = self.abi_provider("abi-new", (), data=elf_library(OLD, OLD_VERSIONS, soname=SONAME, **kind))
        document = self.dry(new)
        self.assertEqual(
            document["abi"], {SONAME: {"missing_symbols": [], "resized_objects": [], "missing_versions": []}}
        )
        self.assertEqual(document["abi_notes"], [])
        self.ok(self.forward(new))
        self.assertEqual(os.readlink(self.live), new[0])

    def refused_without_a_symbol(self, **kind):
        data = elf_library(self.without("gone"), OLD_VERSIONS, soname=SONAME, **kind)
        new = self.abi_provider("abi-new", (), data=data)
        self.assertEqual(self.dry(new)["abi"][SONAME]["missing_symbols"], ["gone"])
        self.refused(self.forward(new), "lacks 1 exported symbol(s)")
        self.assertEqual(os.readlink(self.live), self.old[0])

    def test_a_library_without_section_headers_is_read_through_its_dynamic_section_and_compared(self):
        self.read_and_compared(sections=False)

    def test_a_library_without_section_headers_that_lacks_a_symbol_is_refused(self):
        self.refused_without_a_symbol(sections=False)

    def test_an_elf32_library_is_read_and_compared(self):
        self.read_and_compared(wide=False, machine=3)

    def test_an_elf32_library_that_lacks_a_symbol_is_refused(self):
        self.refused_without_a_symbol(wide=False, machine=3)

    def test_a_big_endian_library_is_read_and_compared(self):
        self.read_and_compared(little=False, machine=21)

    def test_a_big_endian_library_that_lacks_a_symbol_is_refused(self):
        self.refused_without_a_symbol(little=False, machine=21)

    def test_a_soname_in_one_tree_only_is_left_to_the_soname_check(self):
        new = self.abi_provider("abi-new", OLD, OLD_VERSIONS)
        write(os.path.join(new[0], "lib", "libextra.so.2.0"), elf_bytes(soname="libextra.so.2", symbols=[("x", "func", 0)]))
        document = self.dry(new)
        self.assertEqual(list(document["abi"]), [SONAME])


class TakeOverInterfaceTests(AbiCase):
    """run on a forwarder: the generation against the provider it replaces."""

    def setUp(self):
        super().setUp()
        self.old = self.abi_provider("abi-old", OLD, OLD_VERSIONS)
        self.ok(self.forward(self.old, "--convert-directory", run_id="f1"))
        self.assertTrue(os.path.islink(self.live))

    def built(self, symbols, versions=()):
        return {
            "elf": {"lib/" + SONAME + ".0": {"soname": SONAME, "symbols": symbols, "versions": list(versions)}},
            "links": {"lib/" + SONAME: SONAME + ".0"},
        }

    def test_a_generation_that_lacks_a_symbol_is_refused_and_nothing_moves(self):
        extra = self.built([s for s in OLD if s[0] != "gone"], OLD_VERSIONS)
        done = self.site.run(verify=False, extra=extra)
        self.refused(done, "lacks 1 exported symbol(s)")
        self.assertIn("--allow-abi-change", done.stderr)
        self.assertEqual(os.readlink(self.live), self.old[0])
        self.assertFalse(os.path.lexists(os.path.join(self.software, "demo", ".1.r1")))

    def test_a_resized_object_refuses_the_take_over(self):
        resized = [(n, k, 16 if n == "table" else size) for n, k, size in OLD]
        self.refused(self.site.run(verify=False, extra=self.built(resized, OLD_VERSIONS)), "table (8 to 16 bytes)")
        self.assertEqual(os.readlink(self.live), self.old[0])

    def test_a_missing_version_refuses_the_take_over(self):
        self.refused(self.site.run(verify=False, extra=self.built(OLD, ["V_1"])), "V_2")
        self.assertEqual(os.readlink(self.live), self.old[0])

    def test_the_override_takes_over_and_the_journal_keeps_the_findings(self):
        extra = self.built([s for s in OLD if s[0] != "gone"], OLD_VERSIONS)
        done = self.ok(self.site.run("--allow-abi-change", verify=False, extra=extra))
        self.assertIn("warning: ", done.stdout)
        generation = os.path.join(self.software, "demo", ".1.r1")
        self.assertEqual(os.readlink(self.live), generation)
        entry = self.site.journal()["modules_plan"][0]
        self.assertIs(entry["abi_override"], True)
        self.assertEqual(entry["abi_findings"][SONAME]["missing_symbols"], ["gone"])

    def test_a_generation_that_keeps_the_interface_takes_over_without_an_override(self):
        self.ok(self.site.run(verify=False, extra=self.built(OLD + [("extra", "func", 0)], OLD_VERSIONS)))
        entry = self.site.journal()["modules_plan"][0]
        self.assertNotIn("abi_override", entry)

    def test_the_take_over_records_both_targets_and_the_digests_of_both(self):
        extra = self.built(OLD, OLD_VERSIONS)
        self.ok(self.site.run(verify=False, extra=extra))
        generation = os.path.join(self.software, "demo", ".1.r1")
        entry = self.site.journal()["modules_plan"][0]
        self.assertEqual(entry["old_target"], self.old[0])
        self.assertEqual(entry["new_target"], generation)
        base_lib = os.path.join(self.old[0], "lib", SONAME + ".0")
        new_lib = os.path.join(generation, "lib", SONAME + ".0")
        self.assertEqual(entry["old_libs"], {"lib/" + SONAME: _digest(base_lib), "lib/" + SONAME + ".0": _digest(base_lib)})
        self.assertEqual(entry["new_libs"], {"lib/" + SONAME: _digest(new_lib), "lib/" + SONAME + ".0": _digest(new_lib)})

    def test_the_ledger_record_carries_the_keys_a_forward_uses(self):
        stack = os.path.join(self.root, "eb-stack")
        write(stack, f'#!/bin/sh\nexec "{sys.executable}" "{FAKE_EB_STACK}" "$@"\n', 0o755)
        log = os.path.join(self.root, "stack.jsonl")
        config = os.path.join(self.root, "ledger.json")
        write(
            config,
            json.dumps(
                {
                    "eb_stack": stack,
                    "log": log,
                    "key": os.path.join(self.root, "unused.pem"),
                    "head": os.path.join(self.root, "head.json"),
                    "public_key": os.path.join(self.root, "unused.pub"),
                    "actor": "take-over-test",
                    "stack": "2026.06",
                    "target": "x86_64/generic",
                    "action": "rebuild-inplace",
                    "required": True,
                    "timeout": 30,
                }
            ),
        )
        self.ok(self.site.run("--ledger-config", config, "--end-condition", "base 1.1 ships", verify=False, extra=self.built(OLD, OLD_VERSIONS)))
        with open(log, encoding="utf-8") as handle:
            entries = [json.loads(line) for line in handle if line.strip()]
        finished = [e for e in entries if e["stage"] == "finished"][-1]["build"]
        generation = os.path.join(self.software, "demo", ".1.r1")
        self.assertEqual(finished["old_target"], self.old[0])
        self.assertEqual(finished["new_target"], generation)
        self.assertIn("lib/" + SONAME + ".0", finished["old_libs"])
        self.assertIn("lib/" + SONAME + ".0", finished["new_libs"])
        self.assertEqual(finished["end_condition"], "base 1.1 ships")
        self.assertNotIn("abi_override", finished)


class EndConditionTests(ForwardCase):
    def test_a_run_over_a_forwarder_stores_the_end_condition_and_a_give_back_prints_it(self):
        self.ok(self.forward(self.base, "--convert-directory", run_id="f1"))
        self.ok(self.site.run("--end-condition", "base 1.1 ships", verify=False, FAKE_EB_PAYLOAD="local build\n"))
        self.assertEqual(self.journal("r1")["end_condition"], "base 1.1 ships")
        done = self.ok(self.forward(self.base, run_id="f2"))
        self.assertIn("end condition recorded for this take over: base 1.1 ships", done.stdout)

    def test_a_run_over_a_directory_refuses_the_end_condition(self):
        done = self.site.run("--end-condition", "base 1.1 ships", verify=False)
        self.refused(done, "--end-condition is for a take over of a forwarder")
        self.assertFalse(os.path.lexists(self.site.journal_path()))
        self.assertFalse(os.path.islink(self.live))


class CheckLibsTests(AbiCase):
    def setUp(self):
        super().setUp()
        self.old = self.abi_provider("abi-old", OLD, OLD_VERSIONS)
        self.ok(self.forward(self.old, "--convert-directory", run_id="f1"))

    def check(self):
        done = self.site.cli(
            "forward", "--check", "--json", "--software", self.software, "--modules", self.modules, "--state-root", self.state
        )
        return done, {f["finding"] for f in json.loads(done.stdout)["findings"]}

    def test_a_clean_state_has_no_library_finding(self):
        done, found = self.check()
        self.assertEqual(done.returncode, 0, done.stdout)
        self.assertEqual(found, set())

    def test_a_republished_base_library_is_reported(self):
        write(os.path.join(self.old[0], "lib", SONAME + ".0"), self.library(OLD + [("extra", "func", 0)], OLD_VERSIONS))
        done, found = self.check()
        self.assertEqual(done.returncode, 1)
        self.assertEqual(found, {"base-libs-changed"})

    def test_a_base_library_that_is_gone_is_reported(self):
        os.unlink(os.path.join(self.old[0], "lib", SONAME))
        os.unlink(os.path.join(self.old[0], "lib", SONAME + ".0"))
        done, found = self.check()
        self.assertEqual(found, {"base-libs-changed"})

    def test_a_changed_generation_library_is_reported_and_the_base_is_not(self):
        extra = {
            "elf": {"lib/" + SONAME + ".0": {"soname": SONAME, "symbols": OLD, "versions": OLD_VERSIONS}},
            "links": {"lib/" + SONAME: SONAME + ".0"},
        }
        self.ok(self.site.run(verify=False, extra=extra))
        done, found = self.check()
        self.assertEqual(done.returncode, 0, done.stdout)
        generation = os.path.join(self.software, "demo", ".1.r1")
        lib = os.path.join(generation, "lib", SONAME + ".0")
        os.chmod(os.path.dirname(lib), 0o755)
        os.chmod(lib, 0o644)
        with open(lib, "ab") as handle:
            handle.write(b"\x00")
        done, found = self.check()
        self.assertEqual(done.returncode, 1)
        self.assertEqual(found, {"generation-libs-changed"})
        findings = json.loads(done.stdout)["findings"]
        self.assertIn(SONAME + ".0", findings[0]["detail"])

    def test_a_changed_base_library_is_not_a_finding_while_a_generation_is_live(self):
        self.ok(self.site.run(verify=False, FAKE_EB_PAYLOAD="local build\n"))
        write(os.path.join(self.old[0], "lib", SONAME + ".0"), self.library([("other", "func", 0)]))
        done, found = self.check()
        self.assertEqual(done.returncode, 0, done.stdout)


class GiveBackTests(AbiCase):
    def setUp(self):
        super().setUp()
        self.old = self.abi_provider("abi-old", OLD, OLD_VERSIONS)
        self.ok(self.forward(self.old, "--convert-directory", run_id="f1"))
        self.ok(self.site.run(verify=False, FAKE_EB_PAYLOAD="local build\n"))
        self.generation = os.path.join(self.software, "demo", ".1.r1")

    def republish(self):
        write(os.path.join(self.old[0], "lib", SONAME + ".0"), self.library(OLD + [("extra", "func", 0)], OLD_VERSIONS))

    def test_a_give_back_over_unchanged_base_libraries_warns_and_proceeds(self):
        done = self.ok(self.forward(self.old, run_id="f2"))
        self.assertIn("warning: ", done.stdout)
        self.assertIn("--expect-lib-change", done.stdout)
        self.assertEqual(os.readlink(self.live), self.old[0])

    def test_the_flag_refuses_a_give_back_over_unchanged_base_libraries(self):
        done = self.forward(self.old, "--expect-lib-change", run_id="f2")
        self.refused(done, "does not hold a new library yet")
        self.assertEqual(os.readlink(self.live), self.generation)
        self.assertEqual(self.runs(), ["f1", "r1"])

    def test_the_flag_allows_a_give_back_once_the_base_libraries_changed(self):
        self.republish()
        done = self.ok(self.forward(self.old, "--expect-lib-change", run_id="f2"))
        self.assertNotIn("warning: ", done.stdout)
        self.assertEqual(os.readlink(self.live), self.old[0])

    def test_without_the_flag_changed_base_libraries_give_back_silently(self):
        self.republish()
        done = self.ok(self.forward(self.old, run_id="f2"))
        self.assertNotIn("warning: ", done.stdout)

    def test_json_names_whether_the_base_libraries_changed(self):
        document = self.dry(self.old)
        self.assertIs(document["base_libs_changed"], False)
        self.republish()
        document = self.dry(self.old)
        self.assertIs(document["base_libs_changed"], True)
        result = json.loads(self.ok(self.forward(self.old, "--json", run_id="f2")).stdout)
        self.assertIs(result["base_libs_changed"], True)

    def test_a_dry_run_with_the_flag_says_it_would_refuse(self):
        done = self.ok(self.forward(self.old, "--expect-lib-change", "--dry-run"))
        self.assertIn("would refuse: ", done.stdout)
        self.assertEqual(os.readlink(self.live), self.generation)

    def test_a_give_back_to_another_tree_has_no_baseline(self):
        other = self.abi_provider("abi-other", OLD, OLD_VERSIONS)
        document = self.dry(other, "--expect-lib-change")
        self.assertIsNone(document["base_libs_changed"])
        self.ok(self.forward(other, "--expect-lib-change", run_id="f2"))
        self.assertEqual(os.readlink(self.live), other[0])

    def test_the_give_back_checks_the_interface_as_well(self):
        self.ok(self.rollback("r1"))
        extra = {
            "elf": {"lib/" + SONAME + ".0": {"soname": SONAME, "symbols": OLD + [("fix", "func", 0)], "versions": OLD_VERSIONS}},
            "links": {"lib/" + SONAME: SONAME + ".0"},
        }
        self.ok(self.site.run(verify=False, run_id="r2", extra=extra))
        done = self.forward(self.old, run_id="f2")
        self.refused(done, "lacks 1 exported symbol(s)")
        self.assertIn("fix", done.stderr)


if __name__ == "__main__":
    unittest.main()
