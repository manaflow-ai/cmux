#!/usr/bin/env python3
"""The pre-push gate refuses an edit to cmux's copy of manaflow-ai/cmux-infra's CI files before the push, the way
tests/test_scripts_ci_moved_to_cmux_infra.py would at land (cmux#77535, cmux#77192: bots edited the copy)."""
from __future__ import annotations

import os
import sys
import importlib.util
import subprocess
import tempfile
import unittest
from pathlib import Path

GATE = Path(__file__).resolve().parents[1] / "scripts" / "cmux-next" / "prepush-gate.py"
gate = sys.modules.get('prepush_gate')  # one module object per file, whichever test loads it first (tests/test_script_module_loads.py)
if gate is None:
    spec = importlib.util.spec_from_file_location('prepush_gate', GATE)
    gate = importlib.util.module_from_spec(spec)
    sys.modules['prepush_gate'] = gate
    spec.loader.exec_module(gate)


def git(repo, *args):
    subprocess.run(["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t", *args],
                   check=True, capture_output=True)


class InfraCopyDrift(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.repo = Path(self.tmp.name)
        git(self.repo, "init", "-q")
        (self.repo / ".github").mkdir()
        (self.repo / "scripts" / "ci").mkdir(parents=True)
        (self.repo / ".github" / "ci-infra.manifest").write_text("abc  scripts/ci/listed.sh\n")
        (self.repo / "scripts" / "ci" / "listed.sh").write_text("a\n")
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-qm", "base")

    def tearDown(self):
        self.tmp.cleanup()

    def commit(self, *edits):
        for path, text in edits:
            (self.repo / path).write_text(text)
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-qm", "change")

    def drift(self):
        return gate.infra_copy_drift(self.repo, "HEAD~1", "HEAD")

    def test_an_edit_to_a_listed_file_is_refused_and_names_the_infra_path(self):
        self.commit(("scripts/ci/listed.sh", "b\n"))
        found = self.drift()
        self.assertEqual(len(found), 1)
        self.assertIn("cmux/scripts/ci/listed.sh in manaflow-ai/cmux-infra", found[0])

    def test_a_new_file_under_scripts_ci_is_refused(self):
        self.commit(("scripts/ci/new.sh", "x\n"))
        self.assertEqual(len(self.drift()), 1)

    def test_the_sync_itself_passes(self):
        # cmux-infra's sync rewrites the copy and its manifest together (RFD 0284: no pin file).
        self.commit(("scripts/ci/listed.sh", "b\n"), (".github/ci-infra.manifest", "def  scripts/ci/listed.sh\n"))
        self.assertEqual(self.drift(), [])

    def test_an_unrelated_change_passes(self):
        self.commit((".github/other.txt", "x\n"))
        self.assertEqual(self.drift(), [])


    def test_putting_a_listed_file_back_to_its_manifest_bytes_passes(self):
        # cmux#77506: a branch edited a listed file by hand, then put the pinned bytes back; the revert is no edit.
        import hashlib
        pinned = "a\n"
        (self.repo / ".github" / "ci-infra.manifest").write_text(
            hashlib.sha256(pinned.encode()).hexdigest() + "  scripts/ci/listed.sh\n")
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-qm", "manifest names the pinned bytes")
        self.commit(("scripts/ci/listed.sh", "hand edit\n"))
        self.assertEqual(len(self.drift()), 1)
        self.commit(("scripts/ci/listed.sh", pinned))
        self.assertEqual(self.drift(), [])

    def test_putting_a_listed_file_back_to_feat_cmux_next_copy_passes(self):
        # feat-cmux-next's copy differs from the manifest (its own drift); the branch's revert to it is not this push's.
        git(self.repo, "update-ref", "refs/remotes/origin/feat-cmux-next", "HEAD")
        self.commit(("scripts/ci/listed.sh", "hand edit\n"))
        self.assertEqual(len(self.drift()), 1)
        self.commit(("scripts/ci/listed.sh", "a\n"))
        self.assertEqual(self.drift(), [])

if __name__ == "__main__":
    unittest.main()
