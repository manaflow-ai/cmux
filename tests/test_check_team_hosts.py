#!/usr/bin/env python3
"""scripts/ci/check_team_hosts.py: a new team host in cmux-tui or OptChat product code fails,
the known ones (the baseline) pass, and tests, fixtures and docs are exempt."""
import hashlib
import importlib.util
import subprocess
import sys
import tempfile
import unittest
import unittest.mock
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


class TeamHosts(unittest.TestCase):
    def test_a_new_team_host_in_product_code_fails_and_known_ones_pass(self):
        root = repo({
            "Native/OptChat/x/src/gate.rs": 'const URL: &str = "http://cmux-lawrences-mac-mini:31415";\n',
            "cmux-tui/crates/y/src/ip.rs": 'let a = "100.64.0.246"; let b = "x.tail1234.ts.net";\n',
            "cmux-tui/crates/y/tests/z.rs": 'let a = "100.64.0.246";\n',
            "cmux-tui/crates/y/src/z_tests.rs": 'let a = "cmux-lawrences-mac-mini";\n',
            "Native/OptChat/x/README.md": "the team account gateway at cmux-lawrences-mac-mini\n",
            "Native/OptChat/x/measure/m.py": 'URL = "http://100.64.0.246:31415"\n',
            "other/src/a.rs": 'const U: &str = "cmux-lawrences-mac-mini";\n',
        })
        # The real team hosts are hashes in the checker and not in this public repository (cmux#85273): the
        # fixture's tailnet address and label are placeholders, checked as team hosts by their own hashes here.
        # The real set still finds the machine name.
        self.assertEqual(check.counts(root), {"Native/OptChat/x/src/gate.rs": 1})
        hashes = check.TEAM_HOST_SHA256 | {hashlib.sha256(w.encode()).hexdigest() for w in ("100.64.0.246", "tail1234")}
        real = check.matches
        with unittest.mock.patch.object(check, "matches", lambda text: real(text, hashes)):
            found = check.counts(root)
        self.assertEqual(found, {"Native/OptChat/x/src/gate.rs": 1, "cmux-tui/crates/y/src/ip.rs": 2})
        self.assertEqual(len(check.problems(found, {})), 2)
        self.assertEqual(check.problems(found, dict(found)), [])
        self.assertEqual(len(check.problems(found, {"cmux-tui/crates/y/src/ip.rs": 1})), 2)

    def test_the_repository_has_no_new_team_host(self):
        self.assertEqual(subprocess.run([sys.executable, str(ROOT / "scripts/ci/check_team_hosts.py")]).returncode, 0)


if __name__ == "__main__":
    unittest.main()
