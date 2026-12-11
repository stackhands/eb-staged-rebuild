"""abi: the interface of two provider trees or two shared libraries, with no forwarder or state root."""

import json
import os
import tempfile
import unittest

from tests.fake_eb import elf_bytes
from tests.support import remove_tree, run_cli, write

SONAME = "libdemo.so.1"

OLD = [
    ("keep", "func", 0),
    ("gone", "func", 0),
    ("table", "object", 8),
    ("slot", "tls", 4),
    ("sized", "func", 10),
]
OLD_VERSIONS = ["V_1", "V_2"]


class AbiCommandCase(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp(prefix="abi-")
        self.addCleanup(remove_tree, self.root)

    def library(self, symbols, versions=(), soname=SONAME):
        return elf_bytes(soname=soname, symbols=symbols, versions=versions)

    def tree(self, name, symbols, versions=(), extra=()):
        """A provider tree with libdemo.so.1 behind the usual link, and the other (soname, symbols) libraries."""
        tree = os.path.join(self.root, name)
        write(os.path.join(tree, "lib", SONAME + ".0"), self.library(symbols, versions))
        os.symlink(SONAME + ".0", os.path.join(tree, "lib", SONAME))
        for soname, other in extra:
            write(os.path.join(tree, "lib64", soname), self.library(other, soname=soname))
        return tree

    def file(self, name, data):
        path = os.path.join(self.root, name)
        write(path, data)
        return path

    def abi(self, old, new, *extra):
        return run_cli("abi", old, new, *extra, cwd=self.root, env={"HOME": os.path.join(self.root, "home")})

    def document(self, old, new, *extra, code=None):
        done = self.abi(old, new, "--json", *extra)
        if code is not None:
            self.assertEqual(done.returncode, code, done.stdout + done.stderr)
        return json.loads(done.stdout)

    def without(self, *names, replace=None):
        replace = replace or {}
        return [(n, k, replace.get(n, s)) for n, k, s in OLD if n not in names]


class TreeTests(AbiCommandCase):
    def test_a_tree_against_itself_is_compatible(self):
        old = self.tree("old", OLD, OLD_VERSIONS)
        done = self.abi(old, old)
        self.assertEqual(done.returncode, 0, done.stderr)
        lines = done.stdout.splitlines()
        self.assertEqual(len(lines), 1, done.stdout)
        self.assertIn("can stand in for", lines[0])
        self.assertIn("1 library compared, 0 findings", lines[0])

    def test_added_symbols_are_accepted(self):
        old = self.tree("old", OLD, OLD_VERSIONS)
        new = self.tree("new", OLD + [("extra", "func", 0)], OLD_VERSIONS + ["V_3"])
        self.assertEqual(self.abi(old, new).returncode, 0)

    def test_a_missing_symbol_makes_it_incompatible_with_exit_1(self):
        old = self.tree("old", OLD, OLD_VERSIONS)
        new = self.tree("new", self.without("gone"), OLD_VERSIONS)
        done = self.abi(old, new)
        self.assertEqual(done.returncode, 1, done.stderr)
        self.assertIn("lacks 1 exported symbol(s)", done.stdout)
        self.assertIn("gone", done.stdout)
        self.assertIn("cannot stand in for", done.stdout.splitlines()[-1])
        self.assertIn("1 finding", done.stdout.splitlines()[-1])

    def test_each_kind_of_difference_has_a_line_and_the_json_names_it(self):
        old = self.tree("old", OLD, OLD_VERSIONS)
        new = self.tree("new", self.without("gone", replace={"table": 16, "slot": 8}), ["V_1"])
        done = self.abi(old, new)
        self.assertEqual(done.returncode, 1)
        self.assertEqual(len(done.stdout.splitlines()), 4, done.stdout)
        self.assertIn("table (8 to 16 bytes)", done.stdout)
        self.assertIn("slot (4 to 8 bytes)", done.stdout)
        self.assertIn("V_2", done.stdout)
        document = self.document(old, new, code=1)
        self.assertEqual(
            set(document), {"old", "new", "compatible", "missing_libraries", "abi", "notes"}
        )
        self.assertIs(document["compatible"], False)
        self.assertEqual(document["old"], old)
        self.assertEqual(document["new"], new)
        self.assertEqual(document["missing_libraries"], [])
        self.assertEqual(document["notes"], [])
        self.assertEqual(
            document["abi"],
            {
                SONAME: {
                    "missing_symbols": ["gone"],
                    "resized_objects": [
                        {"name": "slot", "old": 4, "new": 8},
                        {"name": "table", "old": 8, "new": 16},
                    ],
                    "missing_versions": ["V_2"],
                }
            },
        )

    def test_a_clean_comparison_has_a_json_document_with_empty_lists(self):
        old = self.tree("old", OLD, OLD_VERSIONS)
        document = self.document(old, old, code=0)
        self.assertIs(document["compatible"], True)
        self.assertEqual(
            document["abi"], {SONAME: {"missing_symbols": [], "resized_objects": [], "missing_versions": []}}
        )

    def test_a_soname_only_the_old_tree_has_is_a_missing_library(self):
        old = self.tree("old", OLD, extra=[("libextra.so.2", [("e", "func", 0)])])
        new = self.tree("new", OLD)
        done = self.abi(old, new)
        self.assertEqual(done.returncode, 1)
        self.assertIn("lacks the shared library libextra.so.2", done.stdout)
        document = self.document(old, new, code=1)
        self.assertEqual(document["missing_libraries"], ["libextra.so.2"])
        self.assertEqual(list(document["abi"]), [SONAME])

    def test_a_soname_only_the_new_tree_has_is_not_a_finding(self):
        old = self.tree("old", OLD)
        new = self.tree("new", OLD, extra=[("libextra.so.2", [("e", "func", 0)])])
        self.assertEqual(self.abi(old, new).returncode, 0)

    def test_lib64_is_read_too(self):
        old = self.tree("old", OLD, extra=[("libwide.so.3", [("w", "func", 0), ("v", "func", 0)])])
        new = self.tree("new", OLD, extra=[("libwide.so.3", [("w", "func", 0)])])
        document = self.document(old, new, code=1)
        self.assertEqual(document["abi"]["libwide.so.3"]["missing_symbols"], ["v"])

    def test_a_damaged_library_is_a_note_and_not_a_finding(self):
        old = self.tree("old", OLD, OLD_VERSIONS)
        new = self.tree("new", OLD, OLD_VERSIONS)
        with open(os.path.join(new, "lib", SONAME + ".0"), "r+b") as handle:
            handle.truncate(len(self.library(OLD, OLD_VERSIONS)) - 40)
        done = self.abi(old, new)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("note: ", done.stdout)
        self.assertIn("not compared", done.stdout)
        document = self.document(old, new, code=0)
        self.assertEqual(document["abi"], {})
        self.assertEqual(len(document["notes"]), 1)

    def test_a_tree_without_libraries_says_nothing_was_compared(self):
        old = os.path.join(self.root, "bare")
        os.makedirs(old)
        document = self.document(old, old, code=0)
        self.assertIs(document["compatible"], True)
        self.assertIn("nothing was compared", document["notes"][0])

    def test_the_command_reads_no_state_root_and_writes_nothing(self):
        old = self.tree("old", OLD, OLD_VERSIONS)
        new = self.tree("new", self.without("gone"), OLD_VERSIONS)
        before = sorted(os.listdir(self.root))
        env = {key: "" for key in ("EB_STAGED_REBUILD_STATE_ROOT", "EASYBUILD_INSTALLPATH_SOFTWARE", "EASYBUILD_INSTALLPATH_MODULES")}
        done = run_cli("abi", old, new, cwd=self.root, env=env)
        self.assertEqual(done.returncode, 1, done.stderr)
        self.assertEqual(sorted(os.listdir(self.root)), before)

    def test_a_link_to_a_tree_stands_for_the_tree(self):
        old = self.tree("old", OLD, OLD_VERSIONS)
        link = os.path.join(self.root, "live")
        os.symlink(old, link)
        self.assertEqual(self.abi(link, old).returncode, 0)


class FileTests(AbiCommandCase):
    def test_two_library_files_are_compared_under_the_soname_of_the_old_one(self):
        old = self.file("a/libdemo.so.1.0", self.library(OLD, OLD_VERSIONS))
        new = self.file("b/libdemo.so.1.1", self.library(self.without("gone"), OLD_VERSIONS))
        done = self.abi(old, new)
        self.assertEqual(done.returncode, 1, done.stderr)
        self.assertIn("lacks 1 exported symbol(s)", done.stdout)
        document = self.document(old, new, code=1)
        self.assertEqual(list(document["abi"]), [SONAME])
        self.assertEqual(document["missing_libraries"], [])

    def test_a_file_without_a_soname_is_named_by_its_file_name(self):
        data = elf_bytes(symbols=OLD)
        old = self.file("a/libplain.so", data)
        new = self.file("b/libplain.so", data)
        document = self.document(old, new, code=0)
        self.assertEqual(list(document["abi"]), ["libplain.so"])

    def test_a_file_and_a_tree_are_refused(self):
        old = self.tree("old", OLD)
        new = self.file("lib.so", self.library(OLD))
        done = self.abi(old, new)
        self.assertEqual(done.returncode, 2)
        self.assertIn("both be directories or both be regular files", done.stderr)

    def test_a_file_that_is_not_a_library_is_refused(self):
        good = self.file("good.so", self.library(OLD))
        text = self.file("text.so", "not a library\n")
        done = self.abi(good, text)
        self.assertEqual(done.returncode, 2)
        self.assertIn("cannot read the interface of NEW", done.stderr)
        self.assertIn("not an ELF object", done.stderr)
        self.assertEqual(self.abi(text, good).returncode, 2)

    def test_a_truncated_library_is_refused(self):
        data = self.library(OLD, OLD_VERSIONS)
        good = self.file("good.so", data)
        cut = self.file("cut.so", data[: len(data) - 40])
        done = self.abi(good, cut)
        self.assertEqual(done.returncode, 2)
        self.assertIn("cannot read the interface", done.stderr)


class UsageTests(AbiCommandCase):
    def test_a_missing_path_is_refused_with_status_2(self):
        old = self.tree("old", OLD)
        done = self.abi(old, os.path.join(self.root, "absent"))
        self.assertEqual(done.returncode, 2)
        self.assertIn("cannot read NEW", done.stderr)
        done = self.abi(os.path.join(self.root, "absent"), old)
        self.assertEqual(done.returncode, 2)
        self.assertIn("cannot read OLD", done.stderr)

    def test_the_positionals_are_required_and_the_help_names_them(self):
        done = run_cli("abi", cwd=self.root)
        self.assertEqual(done.returncode, 2)
        self.assertIn("OLD", done.stderr)
        helped = run_cli("abi", "--help", cwd=self.root)
        self.assertEqual(helped.returncode, 0)
        for word in ("OLD", "NEW", "--consumer FILE", "--json"):
            self.assertIn(word, helped.stdout)

    def test_the_command_is_listed(self):
        top = run_cli("--help", cwd=self.root)
        self.assertIn("abi", top.stdout)


class ConsumerTests(AbiCommandCase):
    """A consumer narrows the findings to what it uses."""

    def setUp(self):
        super().setUp()
        self.old = self.tree("old", OLD, OLD_VERSIONS)

    def consumer(self, name, symbols, relocs=(), **kw):
        return self.file(name, elf_bytes(symbols=symbols, relocs=relocs, **kw))

    def undefined(self, *names):
        return [{"name": n, "type": "func", "size": 0, "defined": False} for n in names]

    def test_a_symbol_the_consumer_does_not_import_is_not_a_finding(self):
        new = self.tree("new", self.without("gone"), OLD_VERSIONS)
        app = self.consumer("app", self.undefined("keep"))
        document = self.document(self.old, new, "--consumer", app, code=0)
        self.assertIs(document["compatible"], True)
        found = document["abi"][SONAME]
        self.assertEqual(found["missing_symbols"], [])
        done = self.abi(self.old, new, "--consumer", app)
        self.assertIn("for 1 consumer: 1 library compared, 0 findings", done.stdout)

    def test_a_symbol_the_consumer_imports_is_a_finding(self):
        new = self.tree("new", self.without("gone"), OLD_VERSIONS)
        app = self.consumer("app", self.undefined("keep", "gone"))
        document = self.document(self.old, new, "--consumer", app, code=1)
        self.assertIs(document["compatible"], False)
        self.assertEqual(document["abi"][SONAME]["missing_symbols"], ["gone"])

    def test_a_resized_object_with_a_copy_relocation_breaks_the_consumer(self):
        new = self.tree("new", self.without(replace={"table": 16}), OLD_VERSIONS)
        app = self.consumer(
            "app",
            [{"name": "table", "type": "object", "size": 8}] + self.undefined("keep"),
            relocs=[("table", "copy")],
        )
        document = self.document(self.old, new, "--consumer", app, code=1)
        found = document["abi"][SONAME]
        self.assertEqual(found["resized_objects"], [{"name": "table", "old": 8, "new": 16}])
        self.assertEqual(found["resized_unreferenced"], [])
        done = self.abi(self.old, new, "--consumer", app)
        self.assertEqual(done.returncode, 1)
        self.assertIn("table (8 to 16 bytes)", done.stdout)

    def test_a_resized_object_without_a_copy_relocation_is_reported_and_does_not_count(self):
        new = self.tree("new", self.without(replace={"table": 16}), OLD_VERSIONS)
        # The consumer reaches table through the global offset table: it imports it and holds no copy.
        app = self.consumer("app", [{"name": "table", "type": "object", "size": 0, "defined": False}])
        document = self.document(self.old, new, "--consumer", app, code=0)
        self.assertIs(document["compatible"], True)
        found = document["abi"][SONAME]
        self.assertEqual(found["resized_objects"], [])
        self.assertEqual(found["resized_unreferenced"], [{"name": "table", "old": 8, "new": 16}])
        done = self.abi(self.old, new, "--consumer", app)
        self.assertEqual(done.returncode, 0)
        self.assertIn("that no consumer copies: table (8 to 16 bytes); not counted", done.stdout)
        self.assertIn("0 findings", done.stdout.splitlines()[-1])

    def test_a_resized_object_a_consumer_ignores_is_unreferenced(self):
        new = self.tree("new", self.without(replace={"table": 16}), OLD_VERSIONS)
        app = self.consumer("app", self.undefined("keep"))
        document = self.document(self.old, new, "--consumer", app, code=0)
        self.assertEqual(document["abi"][SONAME]["resized_unreferenced"], [{"name": "table", "old": 8, "new": 16}])

    def test_without_a_consumer_the_json_has_no_unreferenced_key(self):
        document = self.document(self.old, self.old, code=0)
        self.assertEqual(set(document["abi"][SONAME]), {"missing_symbols", "resized_objects", "missing_versions"})

    def test_copy_relocations_of_an_aarch64_consumer_are_read(self):
        new = self.tree("new", self.without(replace={"table": 16}), OLD_VERSIONS)
        app = self.consumer(
            "app", [{"name": "table", "type": "object", "size": 8}], relocs=[("table", "copy")], machine=183
        )
        document = self.document(self.old, new, "--consumer", app, code=1)
        self.assertEqual(document["abi"][SONAME]["resized_objects"], [{"name": "table", "old": 8, "new": 16}])

    def test_a_relocation_of_another_kind_is_not_a_copy(self):
        new = self.tree("new", self.without(replace={"table": 16}), OLD_VERSIONS)
        app = self.consumer(
            "app", [{"name": "table", "type": "object", "size": 8}], relocs=[("table", "jump_slot")]
        )
        document = self.document(self.old, new, "--consumer", app, code=0)
        self.assertEqual(document["abi"][SONAME]["resized_objects"], [])

    def test_consumers_add_up(self):
        new = self.tree("new", self.without("gone", replace={"table": 16}), OLD_VERSIONS)
        first = self.consumer("first", self.undefined("keep"))
        second = self.consumer("second", self.undefined("gone"))
        third = self.consumer("third", [{"name": "table", "type": "object", "size": 8}], relocs=[("table", "copy")])
        document = self.document(self.old, new, "--consumer", first, "--consumer", second, "--consumer", third, code=1)
        found = document["abi"][SONAME]
        self.assertEqual(found["missing_symbols"], ["gone"])
        self.assertEqual([r["name"] for r in found["resized_objects"]], ["table"])
        done = self.abi(self.old, new, "--consumer", first, "--consumer", second)
        self.assertIn("for 2 consumers", done.stdout)

    def test_a_missing_version_still_counts_with_a_consumer(self):
        new = self.tree("new", OLD, ["V_1"])
        app = self.consumer("app", self.undefined("keep"))
        document = self.document(self.old, new, "--consumer", app, code=1)
        self.assertEqual(document["abi"][SONAME]["missing_versions"], ["V_2"])

    def test_a_consumer_can_be_a_library(self):
        new = self.tree("new", self.without("gone"), OLD_VERSIONS)
        lib = self.file("libuser.so.1", elf_bytes(soname="libuser.so.1", symbols=self.undefined("gone")))
        self.document(self.old, new, "--consumer", lib, code=1)

    def test_a_consumer_that_is_not_an_elf_file_is_refused(self):
        text = self.file("script", "#!/bin/sh\n")
        done = self.abi(self.old, self.old, "--consumer", text)
        self.assertEqual(done.returncode, 2)
        self.assertIn("cannot read the consumer", done.stderr)
        self.assertIn("not an ELF object", done.stderr)

    def test_a_missing_consumer_is_refused(self):
        done = self.abi(self.old, self.old, "--consumer", os.path.join(self.root, "absent"))
        self.assertEqual(done.returncode, 2)
        self.assertIn("cannot read the consumer", done.stderr)

    def test_a_truncated_consumer_is_refused(self):
        data = elf_bytes(
            symbols=[{"name": "table", "type": "object", "size": 8}] + self.undefined("keep"), relocs=[("table", "copy")]
        )
        for cut in (10, 70, len(data) - 30):
            path = self.file(f"cut{cut}", data[:cut])
            done = self.abi(self.old, self.old, "--consumer", path)
            self.assertEqual(done.returncode, 2, done.stderr)

    def test_a_consumer_of_an_unknown_machine_is_refused(self):
        app = self.consumer("app", self.undefined("keep"), machine=8)
        done = self.abi(self.old, self.old, "--consumer", app)
        self.assertEqual(done.returncode, 2)
        self.assertIn("copy relocation type", done.stderr)

    def test_an_arm_consumer_is_read_and_its_copy_relocation_breaks_it(self):
        new = self.tree("new", self.without(replace={"table": 16}), OLD_VERSIONS)
        app = self.consumer(
            "app",
            [{"name": "table", "type": "object", "size": 8}] + self.undefined("keep"),
            relocs=[("table", 20)],
            machine=40,
        )
        document = self.document(self.old, new, "--consumer", app, code=1)
        found = document["abi"][SONAME]
        self.assertEqual(found["resized_objects"], [{"name": "table", "old": 8, "new": 16}])
        self.assertEqual(found["resized_unreferenced"], [])

    def test_the_findings_of_two_files_narrow_the_same_way(self):
        old = self.file("a/libdemo.so.1.0", self.library(OLD, OLD_VERSIONS))
        new = self.file("b/libdemo.so.1.1", self.library(self.without("gone"), OLD_VERSIONS))
        quiet = self.consumer("app", self.undefined("keep"))
        self.assertEqual(self.abi(old, new, "--consumer", quiet).returncode, 0)
        loud = self.consumer("app2", self.undefined("gone"))
        self.assertEqual(self.abi(old, new, "--consumer", loud).returncode, 1)


if __name__ == "__main__":
    unittest.main()
