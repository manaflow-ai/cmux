#!/usr/bin/env python3
"""scripts/ci/check_team_hosts.py: a new team host in cmux-tui or OptChat product code fails,
the known ones (the baseline) pass, and tests, fixtures and docs are exempt."""
import importlib.util
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("check_team_hosts", ROOT / "scripts/ci/check_team_hosts.py")
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)


def repo(files: dict[str, str]) -> Path:
    root = Path(tempfile.mkdtemp())
    subprocess.run(["git", "init", "-q", str(root)], check=True)
    for rel, text in files.items():
        (root / rel).parent.mkdir(parents=True, exist_ok=True)
        (root / rel).write_text(text)
    subprocess.run(["git", "-C", str(root), "add", "-A"], check=True)
    return root


FAKE = frozenset(check.hashlib.sha256(w.encode()).hexdigest() for w in ("gate-mini", "tail9", "100.64.0.9"))


class TeamHosts(unittest.TestCase):
    def setUp(self):
        self.real = check.TEAM_HOST_SHA256
        check.TEAM_HOST_SHA256 = FAKE
        check.matches.__defaults__ = (FAKE,)

    def tearDown(self):
        check.TEAM_HOST_SHA256 = self.real
        check.matches.__defaults__ = (self.real,)

    def test_a_new_team_host_in_product_code_fails_and_known_ones_pass(self):
        root = repo({
            "Native/OptChat/x/src/gate.rs": 'const URL: &str = "http://gate-mini:31415";\n',
            "cmux-tui/crates/y/src/ip.rs": 'let a = "100.64.0.9"; let b = "x.tail9.ts.net";\n',
            "cmux-tui/crates/y/tests/z.rs": 'let a = "100.64.0.9";\n',
            "cmux-tui/crates/y/src/z_tests.rs": 'let a = "gate-mini";\n',
            "Native/OptChat/x/README.md": "the team account gateway at gate-mini\n",
            "Native/OptChat/x/measure/m.py": 'URL = "http://100.64.0.9:31415"\n',
            "other/src/a.rs": 'const U: &str = "gate-mini";\n',
        })
        found = check.counts(root)
        self.assertEqual(found, {"Native/OptChat/x/src/gate.rs": 1, "cmux-tui/crates/y/src/ip.rs": 2})
        self.assertEqual(len(check.problems(found, {})), 2)
        self.assertEqual(check.problems(found, dict(found)), [])
        self.assertEqual(len(check.problems(found, {"cmux-tui/crates/y/src/ip.rs": 1})), 2)

    def test_a_longer_word_is_not_the_name(self):
        self.assertEqual(check.matches("gate-mini-2 gate-minis 100.64.0.91 gate-mini:31415"), 1)

    def test_the_real_list_holds_hashes_only(self):
        self.assertEqual(len(self.real), 3)
        self.assertTrue(all(len(h) == 64 for h in self.real))

    def test_the_repository_has_no_new_team_host(self):
        self.assertEqual(subprocess.run([sys.executable, str(ROOT / "scripts/ci/check_team_hosts.py")]).returncode, 0)


if __name__ == "__main__":
    unittest.main()
