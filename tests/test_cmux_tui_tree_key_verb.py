#!/usr/bin/env python3
"""scripts/ci/cmux_tui_tree_key.py takes the `key` verb its callers pass (cmux-machine-channel.yml's plan,
cmux_machine_channel_pr_head.py): `key --version v2 REV` prints the same key as `--version v2 REV`.

Before, `key` was a usage error, every caller read an empty key, and the pull request head plan built the
machine channel on every land-tier head whatever it changed."""

from __future__ import annotations

import importlib.util
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/cmux_tui_tree_key.py"


def run(*args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run([sys.executable, str(SCRIPT), *args], cwd=ROOT, capture_output=True, text=True, timeout=120)


def read(stdout: str) -> subprocess.CompletedProcess:
    """A git read run_bounded answered with STDOUT."""
    return subprocess.CompletedProcess([], 0, stdout, None)


class TreeKeyVerb(unittest.TestCase):
    def test_key_verb_matches_bare_form(self):
        bare = run("--version", "v2", "HEAD")
        verb = run("key", "--version", "v2", "HEAD")
        self.assertEqual(bare.returncode, 0, bare.stderr)
        self.assertEqual(verb.returncode, 0, verb.stderr)
        self.assertRegex(verb.stdout.strip(), r"^[0-9a-f]{40}$")
        self.assertEqual(verb.stdout, bare.stdout)

    def test_key_verb_without_version(self):
        self.assertEqual(run("key", "HEAD").stdout, run("HEAD").stdout)

    def test_every_caller_form_is_accepted(self):
        # The argument shapes the callers use, read from their source, so a new caller shape is checked too.
        callers = [ROOT / ".github/workflows/cmux-machine-channel.yml", ROOT / "scripts/ci/cmux_machine_channel_pr_head.py"]
        for path in callers:
            text = path.read_text(encoding="utf-8")
            self.assertTrue(re.search(r'--version[\"\', ]+v2', text), f"{path} no longer passes `--version v2`")
        for prefix in ((), ("key",)):
            self.assertEqual(run(*prefix, "--version", "v2", "HEAD^{commit}").returncode, 0)

    def test_extra_arguments_still_refused(self):
        self.assertEqual(run("key", "HEAD", "HEAD").returncode, 2)


class TreeKeyInputList(unittest.TestCase):
    def setUp(self):
        spec = importlib.util.spec_from_file_location("tree_key_under_test", SCRIPT)
        self.module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.module)
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        root = Path(directory.name)
        inputs = root / self.module.INPUTS_PATH
        inputs.parent.mkdir(parents=True)
        inputs.write_text("tree checkout-only\n", encoding="utf-8")
        for name, value in (("ROOT", root), ("INPUTS", inputs)):
            patcher = mock.patch.object(self.module, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)

    def test_revision_own_list(self):
        with mock.patch.object(self.module, "run_bounded", return_value=read("tree revision-only\n")):
            self.assertEqual(self.module.inputs_text("old"), "tree revision-only\n")

    def test_confirmed_legacy_absence_uses_checkout_list(self):
        missing = subprocess.CalledProcessError(128, ["git", "show"])
        with mock.patch.object(self.module, "run_bounded", side_effect=[missing, read("")]):
            self.assertEqual(self.module.inputs_text("old"), "tree checkout-only\n")

    def test_unreadable_tree_cannot_use_checkout_list(self):
        for failure in (
            subprocess.CalledProcessError(128, ["git", "ls-tree"]),
            subprocess.TimeoutExpired(["git", "ls-tree"], 60),
        ):
            with self.subTest(failure=failure), mock.patch.object(
                self.module, "run_bounded",
                side_effect=[subprocess.CalledProcessError(128, ["git", "show"]), failure],
            ):
                with self.assertRaisesRegex(RuntimeError, "cannot determine whether"):
                    self.module.inputs_text("old")

    def test_non_blob_input_list_is_rejected(self):
        listing = f"040000 tree {'a' * 40}\t{self.module.INPUTS_PATH}"
        with mock.patch.object(
            self.module, "run_bounded",
            side_effect=[subprocess.CalledProcessError(128, ["git", "show"]), read(listing)],
        ):
            with self.assertRaisesRegex(RuntimeError, "is not a blob"):
                self.module.inputs_text("old")


if __name__ == "__main__":
    unittest.main()
