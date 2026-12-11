"""scripts/cmux-next/move-inline-tests.py --apply: a tests/egress_seeded.json row whose test moved follows it (cmux#70041).

Run it: python3 tests/test_move_inline_tests.py
"""
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TOOL = ROOT / "scripts/cmux-next/move-inline-tests.py"

SOURCE = """pub fn login() {}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn seeded_secret_rides_only_in_its_header() {
        login();
    }
}
"""


class RepointSeeded(unittest.TestCase):
    def run_tool(self, seeded):
        with tempfile.TemporaryDirectory() as d:
            repo = Path(d)
            (repo / ".git").mkdir()
            src = repo / "crates" / "a" / "src"
            src.mkdir(parents=True)
            (src / "login.rs").write_text(SOURCE)
            (src / "other.rs").write_text("pub fn other() {}\n")
            (repo / "tests").mkdir()
            (repo / "tests" / "egress_seeded.json").write_text(json.dumps(seeded, indent=1) + "\n")
            done = subprocess.run([sys.executable, "-I", str(TOOL), "--apply", str(src / "login.rs")],
                                  capture_output=True, text=True, cwd=repo, env={**os.environ, "PATH": "/nonexistent"})
            self.assertEqual(done.returncode, 0, done.stderr)
            self.assertTrue((src / "login_tests.rs").exists())
            return json.loads((repo / "tests" / "egress_seeded.json").read_text())

    def test_a_moved_test_row_follows_it(self):
        out = self.run_tool({"sites": {"a::login": {"test": "crates/a/src/login.rs::seeded_secret_rides_only_in_its_header"}}})
        self.assertEqual(out["sites"]["a::login"]["test"], "crates/a/src/login_tests.rs::seeded_secret_rides_only_in_its_header")

    def test_rows_of_other_files_and_unmoved_fns_stay(self):
        rows = {"a::other": {"test": "crates/a/src/other.rs::seeded_secret_rides_only_in_its_header"},
                "a::gone": {"test": "crates/a/src/login.rs::no_such_test"}}
        self.assertEqual(self.run_tool({"sites": rows})["sites"], rows)


if __name__ == "__main__":
    unittest.main()
