#!/usr/bin/env python3
"""Exercise the workflow growth advisory against committed UTF-8 blobs."""
import importlib.util
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/workflow_growth_warn.py"
spec = importlib.util.spec_from_file_location("git_fixture_env", ROOT / "tests/git_fixture_env.py")
fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixture)


class WorkflowRoom(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = fixture.init_repo(temp.name)
        self.directory = self.root / ".github/workflows"
        self.directory.mkdir(parents=True)

    def commit(self, files):
        for name, size in files.items():
            (self.directory / name).write_bytes(b"#" * (size - 2) + "é".encode())
        for args in (["add", "."], ["commit", "-qm", "fixture"]):
            subprocess.run(["git", "-c", "user.name=Test", "-c", "user.email=test@example.org",
                            "-c", "commit.gpgsign=false", *args], cwd=self.root, check=True)
        return subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=self.root, text=True).strip()

    def warnings(self, base):
        run = subprocess.run([sys.executable, str(SCRIPT), base, "--root", str(self.root), "--pr", "42"],
                             check=True, capture_output=True, text=True, stdin=subprocess.DEVNULL)
        return [line for line in run.stdout.splitlines() if line.startswith("::warning")]

    def test_small_growth_and_crossing_name_the_change_and_exact_room(self):
        base = self.commit({"cmux-next.yml": 477294, "nightly.yml": 477181})
        self.commit({"cmux-next.yml": 477295, "nightly.yml": 480001})
        warnings = self.warnings(base)
        self.assertEqual(len(warnings), 2)
        self.assertIn("cmux-next.yml grew 1 byte in #42", warnings[0])
        self.assertIn("2,705 bytes left", warnings[0])
        self.assertIn("nightly.yml grew 2,820 bytes in #42", warnings[1])
        self.assertIn("1 byte over", warnings[1])

    def test_boundary_shrink_unchanged_and_uncommitted_edits(self):
        base = self.commit({"a.yml": 476999, "b.yml": 479999, "c.yml": 478000, "d.yaml": 477000})
        self.commit({"a.yml": 477000, "b.yml": 479998, "d.yaml": 477001})
        (self.directory / "c.yml").write_bytes(b"x" * 478123)
        (self.directory / "d.yaml").write_bytes(b"x")
        warnings = self.warnings(base)
        self.assertEqual(len(warnings), 1)
        self.assertIn("d.yaml", warnings[0])
        self.assertIn("2,999 bytes left", warnings[0])

    def test_single_annotation_when_both_rules_match_and_exact_limit_is_allowed(self):
        base = self.commit({"high.yml": 470000, "small.yml": 1000})
        self.commit({"high.yml": 480000, "small.yml": 6001})
        warnings = self.warnings(base)
        self.assertEqual(len(warnings), 2)
        self.assertIn("0 bytes left", warnings[0])
        self.assertIn("small.yml grew 5,001 bytes", warnings[1])
        self.assertEqual(self.warnings("0" * 40), [])

    def test_one_annotation_for_an_unusual_workflow_name(self):
        name = "a,%\n::error::b.yml"
        base = self.commit({name: 477294})
        self.commit({name: 477295})
        warnings = self.warnings(base)
        self.assertEqual(len(warnings), 1)
        self.assertIn("a%2C%25%0A%3A%3Aerror%3A%3Ab.yml", warnings[0])
        self.assertIn("2,705 bytes left", warnings[0])


if __name__ == "__main__":
    unittest.main()
