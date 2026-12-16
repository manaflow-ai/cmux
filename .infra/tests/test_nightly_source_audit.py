#!/usr/bin/env python3
"""Real Git pack audit cases, including incomplete but valid packs."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/ci/nightly-source-audit.py"


class AuditTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.repo = self.root / "repo"
        self.repo.mkdir()
        self.git("init", "-q", "--object-format=sha1")
        self.git("config", "user.name", "Fixture")
        self.git("config", "user.email", "fixture@example.invalid")
        self.git("config", "commit.gpgsign", "false")
        (self.repo / ".github").mkdir()
        (self.repo / "excluded").mkdir()
        (self.repo / ".github/checkout-lean.json").write_text('{"sparse_checkout":["/*","!/excluded/"]}\n')
        (self.repo / "keep name\n雪.txt").write_text("required bytes\n")
        (self.repo / "excluded/large").write_text("excluded bytes\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "fixture")
        self.sha = self.git("rev-parse", "HEAD").decode().strip()
        self.store = self.root / "store"
        self.generation = self.store / "v1" / self.sha
        self.generation.mkdir(parents=True)
        self.pack = self.generation / "source.pack"
        (self.generation / "sha").write_text(self.sha + "\n")
        (self.generation / "sparse-checkout").write_bytes(b"/*\n!/excluded/\n")
        self.required = {self.sha.encode(), self.git("rev-parse", "HEAD^{tree}").strip()}
        for entry in self.git("ls-tree", "-r", "-t", "-z", "HEAD").split(b"\0"):
            if entry:
                meta, name = entry.split(b"\t", 1)
                _, kind, oid = meta.split()
                if not (kind == b"blob" and name.startswith(b"excluded/")):
                    self.required.add(oid)
        self.make_pack(self.required)

    def git(self, *args, data=None):
        return subprocess.run(["git", "-C", str(self.repo), *args], input=data,
                              check=True, capture_output=True, timeout=20).stdout

    def make_pack(self, objects):
        self.pack.write_bytes(self.git("pack-objects", "--window=0", "--stdout",
                                       data=b"\n".join(sorted(objects)) + b"\n"))

    def run_audit(self, expected):
        before = {p.name: (p.stat().st_ino, p.stat().st_mtime_ns, p.read_bytes())
                  for p in self.generation.iterdir()}
        result = subprocess.run([sys.executable, str(SCRIPT), self.sha, str(self.store)],
                                capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, expected, result.stdout + result.stderr)
        after = {p.name: (p.stat().st_ino, p.stat().st_mtime_ns, p.read_bytes())
                 for p in self.generation.iterdir()}
        self.assertEqual(before, after)
        return json.loads(result.stdout)

    def test_valid_sparse_pack(self):
        row = self.run_audit(0)
        self.assertEqual(row["status"], "verified")
        self.assertEqual(row["commit"], self.sha)
        self.assertEqual(row["required_objects"], len(self.required))
        self.assertEqual(row["pack_bytes"], self.pack.stat().st_size)

    def test_valid_pack_missing_required_blob(self):
        missing = self.git("rev-parse", "HEAD:keep name\n雪.txt").strip()
        self.make_pack(self.required - {missing})
        self.assertIn("required object", self.run_audit(2)["reason"])

    def test_corrupted_pack(self):
        data = bytearray(self.pack.read_bytes())
        data[-1] ^= 1
        self.pack.write_bytes(data)
        self.assertEqual(self.run_audit(2)["status"], "unproven")

    def test_policy_mismatch(self):
        (self.generation / "sparse-checkout").write_bytes(b"/*\n")
        self.assertIn("sparse policy mismatch", self.run_audit(2)["reason"])

    def test_missing_commit_even_with_valid_pack_and_marker(self):
        self.make_pack(self.required - {self.sha.encode()})
        self.assertEqual(self.run_audit(2)["status"], "unproven")

    def test_wrong_marker(self):
        (self.generation / "sha").write_text("0" * 40 + "\n")
        self.assertIn("commit marker mismatch", self.run_audit(2)["reason"])


if __name__ == "__main__":
    unittest.main()
