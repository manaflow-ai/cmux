#!/usr/bin/env python3
"""scripts/ci/check_team_hosts.py: a new team host in cmux-tui or OptChat product code fails,
the known ones (the baseline) pass, and private tailnet names fail even in examples."""
import hashlib
import importlib.util
import re
import subprocess
import sys
import tempfile
import unittest
from functools import partial
from pathlib import Path
from unittest.mock import patch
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
    git_fixture_env.init_repo(root)
    for rel, text in files.items():
        (root / rel).parent.mkdir(parents=True, exist_ok=True)
        (root / rel).write_text(text)
    subprocess.run(["git", "-C", str(root), "add", "-A"], check=True)
    return root


def private_tailnet_files(root: Path, hashes: frozenset[str]) -> list[str]:
    # Check the tracked source even when CI has overlaid its own copies of test files.
    result = subprocess.run(
        ["git", "-C", str(root), "grep", "--cached", "-I", "-i", "-z", "-F", ".ts.net"],
        capture_output=True, text=True, errors="replace", check=False,
    )
    if result.returncode not in (0, 1):
        result.check_returncode()
    files = set()
    for match in result.stdout.splitlines():
        path, _, line = match.partition("\0")
        labels = re.findall(r"[a-z0-9-]{1,63}\.ts\.net", line.lower())
        if any(check.matches(label, hashes) for label in labels):
            files.add(path)
    return sorted(files)


class TeamHosts(unittest.TestCase):
    def test_only_the_configured_tailnet_label_matches(self):
        hashes = frozenset({hashlib.sha256(b"example").hexdigest()})
        root = repo({
            "docs/guide.md": "https://x.EXAMPLE.ts.net:8443/",
            "tests/fixtures/demo.log": "x.example.ts.net y.example.ts.net",
            "other/config": "y.other.ts.net z.example-tailnet.ts.net",
        })
        self.assertEqual(private_tailnet_files(root, hashes), ["docs/guide.md", "tests/fixtures/demo.log"])

    def test_private_tailnet_names_are_absent_even_in_docs_and_fixtures(self):
        self.assertEqual(private_tailnet_files(ROOT, check.TEAM_HOST_SHA256), [])

    def test_a_new_team_host_in_product_code_fails_and_known_ones_pass(self):
        hashes = frozenset(hashlib.sha256(word).hexdigest() for word in (b"example-gateway", b"100.64.0.1"))
        root = repo({
            "Native/OptChat/x/src/gate.rs": 'const URL: &str = "http://example-gateway:31415";\n',
            "cmux-tui/crates/y/src/ip.rs": 'let a = "100.64.0.1"; let b = "http://100.64.0.1:31415";\n',
            "cmux-tui/crates/y/tests/z.rs": 'let a = "100.64.0.1";\n',
            "cmux-tui/crates/y/src/z_tests.rs": 'let a = "example-gateway";\n',
            "Native/OptChat/x/README.md": "the team account gateway at example-gateway\n",
            "Native/OptChat/x/measure/m.py": 'URL = "http://100.64.0.1:31415"\n',
            "other/src/a.rs": 'const U: &str = "example-gateway";\n',
        })
        with patch.object(check, "matches", partial(check.matches, hashes=hashes)):
            found = check.counts(root)
        self.assertEqual(found, {"Native/OptChat/x/src/gate.rs": 1, "cmux-tui/crates/y/src/ip.rs": 2})
        self.assertEqual(len(check.problems(found, {})), 2)
        self.assertEqual(check.problems(found, dict(found)), [])
        self.assertEqual(len(check.problems(found, {"cmux-tui/crates/y/src/ip.rs": 1})), 2)

    def test_the_repository_has_no_new_team_host(self):
        self.assertEqual(subprocess.run([sys.executable, str(ROOT / "scripts/ci/check_team_hosts.py")]).returncode, 0)


if __name__ == "__main__":
    unittest.main()
