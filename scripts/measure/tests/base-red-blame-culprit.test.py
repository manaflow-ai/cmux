#!/usr/bin/env python3
"""base_red_blame_culprit blames a fix's changed lines to the commit that wrote them, in a throwaway repo."""
from __future__ import annotations

import importlib.util
import subprocess
import tempfile
import unittest
from pathlib import Path
# tests/git_fixture_env.py, loaded by path (`python3 -I` puts no script folder on sys.path): it drops inherited
# GIT_DIR / GIT_INDEX_FILE / GIT_CONFIG redirects and turns off git's background maintenance in temp repos.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), '..', '..', '..', 'tests', "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[3]
spec = importlib.util.spec_from_file_location("brbc", ROOT / "scripts/measure/base_red_blame_culprit.py")
brbc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(brbc)


def commit(repo: Path, path: str, text: str, msg: str) -> str:
    (repo / path).write_text(text)
    subprocess.run(["git", "-C", str(repo), "add", path], check=True)
    subprocess.run(["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", msg],
                   check=True)
    return subprocess.run(["git", "-C", str(repo), "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()


class Blame(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.repo = Path(self.tmp.name)
        subprocess.run(["git", "init", "-q", str(self.repo)], check=True)
        commit(self.repo, "a.py", "one\ntwo\nthree\n", "base")
        self.culprit = commit(self.repo, "a.py", "one\nTWO broken\nthree\n", "culprit (#2)")
        commit(self.repo, "b.py", "other\n", "unrelated (#3)")
        self.fix = commit(self.repo, "a.py", "one\ntwo fixed\nthree\n", "base red fix (#4)")

    def tearDown(self):
        self.tmp.cleanup()

    def test_blames_the_line_the_fix_changed(self):
        self.assertEqual(brbc.blame_culprit(self.repo, self.fix[:12]), (self.culprit[:12], "blame"))

    def test_missing_commit(self):
        self.assertEqual(brbc.blame_culprit(self.repo, "0" * 12), (None, "no_commit"))

    def test_hunks_skip_pure_additions(self):
        diff = "--- a/x\n+++ b/x\n@@ -3,0 +4,2 @@\n+n\n--- a/y\n+++ b/y\n@@ -5,2 +5,2 @@\n-o\n+n\n"
        self.assertEqual(brbc.hunks(diff), ([("y", 5, 2)], ["x", "y"]))

    def test_report_counts_agreement_and_empty_rows(self):
        rows = [{"sha": "f1", "date": "2026-12-01", "checks": [], "cause": "unknown", "why": "the fix names no culprit"},
                {"sha": "f2", "date": "2026-11-20", "checks": [], "cause": "pr", "why": "old"},
                {"sha": "f3", "date": "2026-12-01", "checks": ["x"], "cause": "pr", "culprit": "c3", "why": ""},
                {"sha": "f4", "date": "2026-12-01", "checks": ["x"], "cause": "pr", "culprit": "c4", "why": ""}]
        got = brbc.report(rows, "2026-11-30", 5, lambda s: {"f3": ("c3", "blame"), "f4": ("zz", "blame")}.get(s, (None, "none")))
        self.assertEqual(got["empty_rows"], 1)
        self.assertEqual(got["agreement"], {"agree": 1, "of": 2})
        self.assertEqual(got["empty_blame_how"], {"none": 1})


if __name__ == "__main__":
    unittest.main()
