"""run publishes over a live module whose root names the stable install path
through a link, and keeps that spelling.

A site may write module roots through a link that resolves per node (Snellius
writes /sw/arch/..., a link to the node's architecture tree) and hand ``run``
the physical tree, which eb-staged-rebuild needs: it refuses a root under a
link. Runs the program TOOL_BIN names.

    TOOL_BIN=zig-out/bin/eb-staged-rebuild python3 -m unittest -v tests.test_run_root_alias
"""

import os
import unittest

from tests.support import site as make_site
from tests.support import write


class RunRootAlias(unittest.TestCase):
    def aliased(self, target):
        site = make_site(self, "run-root-alias-")
        alias = os.path.join(site.root, "arch")
        os.symlink(target(site), alias)
        root = os.path.join(alias, "demo", "1")
        module = os.path.join(site.modules, "all", "demo", "1.lua")
        write(module, f'local root = "{root}"\nsetenv("EBROOTDEMO", root)\n')
        return site, root, module

    def test_a_root_through_a_link_to_the_stable_path_publishes_and_keeps_its_spelling(self):
        site, root, module = self.aliased(lambda s: s.software)
        done = site.run(verify=False, FAKE_EB_PAYLOAD="new\n")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertEqual(site.payload(), "new\n")
        with open(module, encoding="utf-8") as handle:
            self.assertIn(f'local root = "{root}"', handle.read())

    def test_a_root_through_a_link_to_another_tree_is_refused(self):
        def other(s):
            os.makedirs(os.path.join(s.root, "other", "demo", "1"))
            return os.path.join(s.root, "other")

        site, root, _ = self.aliased(other)
        done = site.run(verify=False, FAKE_EB_PAYLOAD="new\n")
        self.assertEqual(done.returncode, 2, done.stdout + done.stderr)
        self.assertIn(f"points at {root}, not its stable install path", done.stdout + done.stderr)
        self.assertEqual(site.payload(), "old\n")


if __name__ == "__main__":
    unittest.main()
