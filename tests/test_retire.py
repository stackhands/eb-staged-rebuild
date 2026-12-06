"""retire through the binary: usage-log guard, ledger publication, and a non-UTF-8 module path."""

import json
import os
import sys
import tempfile
import unittest

from tests.support import classic_install, golden, run_cli, scrub, write

FAKE_EB_STACK = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fake_eb_stack.py")


def _tree(root):
    software = os.path.join(root, "software")
    modules = os.path.join(root, "modules")
    state = os.path.join(root, "state")
    os.makedirs(software)
    os.makedirs(modules)
    install, module, text = classic_install(software, modules, "demo/1", "v0\n", "all/demo/1.lua")
    return state, install, module, text


def _read(path):
    with open(path, encoding="utf-8") as handle:
        return handle.read()


def _keep_logs_stub(root):
    script = os.path.join(root, "eb-keep-logs")
    write(
        script,
        "#!/bin/sh\n"
        f'exec "{sys.executable}" "{os.path.join(os.path.dirname(os.path.abspath(__file__)), "fake_eb_keep_logs.py")}" "$@"\n',
        0o755,
    )
    return script


class RetireTests(unittest.TestCase):
    def test_usage_log_allows_retire_when_prefix_is_clear(self):
        with tempfile.TemporaryDirectory() as root:
            state, install, module, text = _tree(root)
            keep_logs = _keep_logs_stub(root)
            usage = os.path.join(root, "usage.log")
            write(usage, "{}\n")
            done = run_cli(
                "retire",
                "--state-root",
                state,
                "--module-file",
                module,
                "--usage-log",
                usage,
                "--eb-keep-logs",
                keep_logs,
                env={"FAKE_KEEP_LOGS_MODE": "clear"},
            )
            self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
            self.assertFalse(os.path.lexists(module))
            self.assertEqual(_read(os.path.join(install, "PAYLOAD")), "v0\n")
            moved = [
                os.path.join(directory, name)
                for directory, _dirs, names in os.walk(os.path.join(state, "retired"))
                for name in names
            ]
            self.assertEqual(len(moved), 1, moved)
            self.assertTrue(moved[0].endswith(module.lstrip(os.sep)), moved[0])
            self.assertEqual(_read(moved[0]), text)

    def _ledger_fixture(self, root, required=True):
        eb_stack = os.path.join(root, "eb-stack")
        write(
            eb_stack,
            f'#!/bin/sh\nexec "{sys.executable}" "{FAKE_EB_STACK}" "$@"\n',
            0o755,
        )
        log = os.path.join(root, "stack.jsonl")
        head = os.path.join(root, "head.json")
        config = {
            "eb_stack": eb_stack,
            "log": log,
            "key": os.path.join(root, "unused.pem"),
            "head": head,
            "public_key": os.path.join(root, "unused.pub"),
            "actor": "retire-test",
            "stack": "2026.06",
            "target": "x86_64/generic",
            "action": "rebuild-inplace",
            "required": required,
            "timeout": 30,
        }
        config_path = os.path.join(root, "ledger.json")
        write(config_path, json.dumps(config))
        return config_path, log, head

    def test_retire_and_rollback_publish_retire_and_unretire_records(self):
        with tempfile.TemporaryDirectory() as root:
            state, install, module, text = _tree(root)
            config_path, log, _head = self._ledger_fixture(root, required=True)
            moved_to = "a" * 64
            done = run_cli(
                "retire",
                "--state-root",
                state,
                "--module-file",
                module,
                "--reason",
                "moved to software.example.org",
                "--ledger-config",
                config_path,
                "--moved-to",
                moved_to,
            )
            self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
            self.assertFalse(os.path.lexists(module))
            entries = [json.loads(line) for line in _read(log).splitlines() if line.strip()]
            self.assertEqual([e["action"] for e in entries], ["retire", "retire"])
            self.assertEqual([e["stage"] for e in entries], ["started", "finished"])
            for e in entries:
                self.assertEqual(e["module"], "demo/1")
                self.assertEqual(e["location"], install)
                self.assertEqual(e["moved_to"], moved_to)
                self.assertEqual(e["reason"], "moved to software.example.org")
                self.assertEqual(e["modulefile"]["path"], module)
            finished_id = entries[1]["id"]

            runs = sorted(os.listdir(os.path.join(state, "runs")))
            self.assertEqual(len(runs), 1, runs)
            run_id = runs[0]

            rb = run_cli("rollback", "--state-root", state, run_id)
            self.assertEqual(rb.returncode, 0, rb.stdout + rb.stderr)
            self.assertTrue(os.path.isfile(module))
            self.assertEqual(_read(module), text)

            entries = [json.loads(line) for line in _read(log).splitlines() if line.strip()]
            self.assertEqual(
                [(e["action"], e["stage"]) for e in entries],
                [
                    ("retire", "started"),
                    ("retire", "finished"),
                    ("unretire", "started"),
                    ("unretire", "finished"),
                ],
            )
            for e in entries[2:]:
                self.assertEqual(e["corrects"], finished_id)
                self.assertEqual(e["moved_to"], moved_to)

            # Second rollback is idempotent on both filesystem and ledger.
            rb2 = run_cli("rollback", "--state-root", state, run_id)
            self.assertEqual(rb2.returncode, 0, rb2.stdout + rb2.stderr)
            entries2 = [json.loads(line) for line in _read(log).splitlines() if line.strip()]
            self.assertEqual(len(entries2), 4)

    def test_retire_refuses_moved_to_without_ledger_or_bad_hex(self):
        with tempfile.TemporaryDirectory() as root:
            state, _install, module, _text = _tree(root)
            config_path, _log, _head = self._ledger_fixture(root, required=True)
            no_cfg = run_cli(
                "retire",
                "--state-root",
                state,
                "--module-file",
                module,
                "--moved-to",
                "b" * 64,
            )
            self.assertEqual(no_cfg.returncode, 2, no_cfg.stdout + no_cfg.stderr)
            self.assertIn("--moved-to needs --ledger-config", no_cfg.stderr)
            self.assertTrue(os.path.isfile(module))

            bad_hex = run_cli(
                "retire",
                "--state-root",
                state,
                "--module-file",
                module,
                "--ledger-config",
                config_path,
                "--moved-to",
                "not-hex",
            )
            self.assertEqual(bad_hex.returncode, 2, bad_hex.stdout + bad_hex.stderr)
            self.assertIn("64-character lowercase hex", bad_hex.stderr)
            self.assertTrue(os.path.isfile(module))

    def test_retire_keeps_module_when_required_started_append_fails(self):
        with tempfile.TemporaryDirectory() as root:
            state, _install, module, _text = _tree(root)
            config_path, _log, _head = self._ledger_fixture(root, required=True)
            plan = os.path.join(root, "plan")
            write(plan, "fail-before\n")
            done = run_cli(
                "retire",
                "--state-root",
                state,
                "--module-file",
                module,
                "--ledger-config",
                config_path,
                env={"FAKE_LEDGER_PLAN": plan},
            )
            self.assertEqual(done.returncode, 75, done.stdout + done.stderr)
            self.assertTrue(os.path.isfile(module))


class RetireCliParityTests(unittest.TestCase):
    def test_retire_refuses_non_utf8_module_path(self):
        with tempfile.TemporaryDirectory() as root:
            state = os.path.join(root, "state")
            os.makedirs(state, exist_ok=True)
            module = os.path.join(root, (b"nonutf-\xff.lua").decode("utf-8", "surrogateescape"))
            with open(module, "w", encoding="utf-8") as handle:
                handle.write('local root = "/x"\n')

            done = run_cli("retire", "--state-root", state, "--module-file", module)
            self.assertEqual(done.returncode, 2, done.stdout + done.stderr)
            self.assertEqual(done.stdout, "")
            self.assertIn("module path is not UTF-8 text", done.stderr)
            golden(self, "stderr", scrub(done.stderr, ROOT=root))


if __name__ == "__main__":
    unittest.main()
