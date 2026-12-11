from __future__ import annotations

import importlib.util
import json
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/ci/relocation_preflight.py"
spec = importlib.util.spec_from_file_location("relocation_preflight", SCRIPT)
audit = importlib.util.module_from_spec(spec)
spec.loader.exec_module(audit)


class RelocationPreflightTests(unittest.TestCase):
    old = "cmux-tui/crates/acpmux/src/old.rs"
    new = "cmux-tui/crates/acpmux-base/src/new.rs"
    state_row = {"count": 1, "classification": "move", "reason": "existing root"}
    timeout_row = {"count": 1, "reason": "existing deadline"}

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.repo = Path(temp.name)
        self.git("init", "-q")
        self.git("config", "user.name", "Fixture")
        self.git("config", "user.email", "fixture@example.invalid")
        self.write(self.old, 'fn probe() { let path = ".acpmux"; }\n')
        self.rows(self.old)
        self.commit("base")
        self.base = self.git("rev-parse", "HEAD").strip()

    def git(self, *args):
        return subprocess.run(["git", *args], cwd=self.repo, capture_output=True,
                              check=True, text=True).stdout

    def write(self, path, content):
        file = self.repo / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(content)

    def rows(self, path, count=1):
        self.write(audit.STATE, f"{path}\t{count}\tmove\texisting root\n")
        self.write(audit.TIMEOUT, json.dumps({"allow": {f"{path}:rust-duration": self.timeout_row}}))

    def commit(self, name):
        self.git("add", "-A")
        self.git("commit", "-qm", name)

    def move(self):
        self.write(self.new, (self.repo / self.old).read_text())
        (self.repo / self.old).unlink()

    def findings(self):
        result = audit.audit(self.repo, self.base, "HEAD")
        self.assertEqual(self.git("status", "--porcelain"), "")
        return result["findings"]

    def test_exact_move_preserves_rows_and_identifies_stale_keys(self):
        self.move()
        self.commit("move source")
        findings = self.findings()
        self.assertEqual(len(findings), 2)
        for row in findings:
            self.assertEqual((row["old"], row["new"], row["status"]), (self.old, self.new, "stale_path"))
            self.assertEqual(row["old_row_at_head"], row["original"])
            self.assertIsNone(row["new_row_at_head"])

    def test_completed_move_and_changed_allowance(self):
        self.move()
        self.rows(self.new)
        self.commit("move rows too")
        self.assertEqual([r["status"] for r in self.findings()], ["row_transferred"] * 2)
        self.rows(self.new, count=2)
        self.commit("widen state row")
        self.assertEqual({r["baseline"]: r["status"] for r in self.findings()},
                         {audit.STATE: "review_rows", audit.TIMEOUT: "row_transferred"})

    def test_edited_file_is_unresolved(self):
        self.move()
        self.write(self.new, "fn different() {}\n")
        self.commit("move with edits")
        self.assertTrue(all(r["status"] == "review_unresolved" and r["candidates"] == [] for r in self.findings()))

    def test_duplicate_blob_destination_is_ambiguous(self):
        self.move()
        copy = self.new.replace("new.rs", "second.rs")
        self.write(copy, (self.repo / self.new).read_text())
        self.commit("two candidates")
        self.assertTrue(all(r["status"] == "review_unresolved" and r["candidates"] == sorted([copy, self.new])
                            for r in self.findings()))

    def test_copy_without_deletion_is_not_a_move(self):
        self.write(self.new, (self.repo / self.old).read_text())
        self.commit("copy")
        self.assertEqual(self.findings(), [])

    def test_invalid_revision_fails(self):
        with self.assertRaises(subprocess.CalledProcessError):
            audit.audit(self.repo, "missing-revision", "HEAD")


if __name__ == "__main__":
    unittest.main()
