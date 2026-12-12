"""A tree request for a commit with no cmux-tui artifacts run of its own takes a same-key neighbour's run.

Run 46310051590 (2026-11-29 21:04Z) asked for d0a8b3a81e80 on feat-cmux-next. GitHub had started no cmux-tui
artifacts run for that push, so the request failed ("it was never a pushed branch head") with the tree key
49d5100cfb29 unpublished, while the commit's parent 904f0b478 (run 46307867043) and its next three children each had
a run and the same key. Any of those runs publishes that key, so the request now re-runs the nearest one.

The step's own shell (run_of and same_key_neighbour_run, cut from the workflow) runs here against a real git
history, with `gh` and the key script replaced: a commit's key is the content of its KEY file.

Run: python3 tests/test_cmux_tui_tree_request_same_key_neighbour.py
"""
from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-tui-tree-request.yml"
KEY_A, KEY_B = "a" * 40, "b" * 40

GH_STUB = """#!/usr/bin/env bash
# gh api repos/R/actions/workflows/cmux-tui-artifacts.yml/runs?head_sha=SHA&per_page=50 --jq ...
sha="${2#*head_sha=}"; sha="${sha%%&*}"
echo "$sha" >> "$GH_CALLS"
[ -n "${GH_FAIL:-}" ] && exit 1
awk -F'\\t' -v s="$sha" '$1 == s { sub(/^[^\\t]*\\t/, ""); print }' "$RUNS"
"""
KEY_STUB = """import subprocess, sys
print(subprocess.run(["git", "show", sys.argv[-1] + ":KEY"], capture_output=True, text=True, check=True).stdout.strip())
"""


def step_script() -> str:
    job = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]["request"]
    return next(str(s["run"]) for s in job["steps"] if s.get("id") == "request")


def functions() -> str:
    script = step_script()
    return script[script.index("run_of() {"):script.index("# same-key-neighbour:end")]


class SameKeyNeighbour(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.dir = Path(self.tmp.name)
        self.repo = self.dir / "repo"
        (self.repo / "scripts/ci").mkdir(parents=True)
        (self.repo / "scripts/ci/cmux_tui_tree_key.py").write_text(KEY_STUB, encoding="utf-8")
        self.git("init", "-q", "-b", "feat-cmux-next")
        bin_dir = self.dir / "bin"
        bin_dir.mkdir()
        (bin_dir / "gh").write_text(GH_STUB, encoding="utf-8")
        (bin_dir / "gh").chmod(0o755)
        self.runs = self.dir / "runs.tsv"
        self.runs.write_text("", encoding="utf-8")
        self.calls = self.dir / "calls"
        self.calls.write_text("", encoding="utf-8")
        self.commits: list[str] = []

    def git(self, *args: str) -> str:
        env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com",
               "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.com"}
        return subprocess.run(["git", "-C", str(self.repo), *args], check=True, capture_output=True, text=True,
                              env=env).stdout.strip()

    def history(self, keys: str) -> None:
        """One commit per letter, oldest first: its key is KEY_A for "a", KEY_B for "b"."""
        for n, letter in enumerate(keys):
            (self.repo / "KEY").write_text({"a": KEY_A, "b": KEY_B}[letter] + "\n", encoding="utf-8")
            (self.repo / "n").write_text(f"{n}\n", encoding="utf-8")
            self.git("add", "-A")
            self.git("commit", "-q", "-m", f"c{n}")
            self.commits.append(self.git("rev-parse", "HEAD"))

    def run_at(self, index: int, run: str = "7\tcompleted\thttps://x/7\t1\tsuccess") -> None:
        with self.runs.open("a", encoding="utf-8") as out:
            out.write(f"{self.commits[index]}\t{run}\n")

    def neighbour(self, index: int, **env: str) -> subprocess.CompletedProcess[str]:
        script = ("set -euo pipefail\nprefetch_key_inputs() { :; }\n" + functions()
                  + '\nneighbour="$(same_key_neighbour_run)"\nprintf "%s" "$neighbour"\n')
        return subprocess.run(
            ["bash", "-c", script], cwd=self.repo, capture_output=True, text=True,
            env={**os.environ, "PATH": f"{self.dir / 'bin'}:{os.environ['PATH']}", "REPOSITORY": "o/r",
                 "COMMIT": self.commits[index], "TIP": self.commits[-1], "key": KEY_A, "RUNS": str(self.runs),
                 "GH_CALLS": str(self.calls), **env}, stdin=subprocess.DEVNULL)

    def looked_up(self) -> list[int]:
        return [self.commits.index(sha) for sha in self.calls.read_text(encoding="utf-8").split()]

    def test_the_parent_with_the_same_key_gives_its_run(self) -> None:
        self.history("baaa")
        self.run_at(1)
        result = self.neighbour(2)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, f"{self.commits[1]}\t7\tcompleted\thttps://x/7\t1\tsuccess")
        self.assertEqual(self.looked_up(), [1])

    def test_a_child_with_the_same_key_gives_its_run_when_the_parent_has_none(self) -> None:
        self.history("baaaa")
        self.run_at(4, "9\tcompleted\thttps://x/9\t2\tcancelled")
        result = self.neighbour(2)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, f"{self.commits[4]}\t9\tcompleted\thttps://x/9\t2\tcancelled")
        self.assertEqual(self.looked_up(), [1, 3, 4])

    def test_a_neighbour_with_another_key_is_never_taken_and_ends_its_side(self) -> None:
        # Commit 0 has a run and the key again, but commit 1 between them changed the tree: not beside the commit.
        self.history("abaab")
        self.run_at(0)
        self.run_at(1)
        self.run_at(4)
        result = self.neighbour(2)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "")
        self.assertEqual(self.looked_up(), [3])

    def test_the_run_listings_are_capped(self) -> None:
        self.history("a" * 12)
        result = self.neighbour(6, SAME_KEY_LOOKUPS="3")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "")
        self.assertEqual(self.looked_up(), [5, 7, 4])

    def test_a_failed_listing_fails_the_step_rather_than_reporting_no_run(self) -> None:
        self.history("aaa")
        result = self.neighbour(1, GH_FAIL="1")
        self.assertNotEqual(result.returncode, 0)


class NewestSameKey(SameKeyNeighbour):
    """ci250k (2026-11-30): a request re-runs the newest same-key commit's run, so requests for several commits of
    one coalesced tree start one build, not one each."""

    def newest(self, index: int, **env: str) -> subprocess.CompletedProcess[str]:
        script = ("set -euo pipefail\nprefetch_key_inputs() { :; }\n" + functions()
                  + '\nnewest="$(newest_same_key_run)"\nprintf "%s" "$newest"\n')
        return subprocess.run(
            ["bash", "-c", script], cwd=self.repo, capture_output=True, text=True,
            env={**os.environ, "PATH": f"{self.dir / 'bin'}:{os.environ['PATH']}", "REPOSITORY": "o/r",
                 "COMMIT": self.commits[index], "TIP": self.commits[-1], "key": KEY_A, "RUNS": str(self.runs),
                 "GH_CALLS": str(self.calls), **env}, stdin=subprocess.DEVNULL)

    def test_the_newest_same_key_commit_with_a_run_serves_the_request(self) -> None:
        self.history("baaaab")
        for i in (1, 2, 3):
            self.run_at(i)
        result = self.newest(1)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(result.stdout.startswith(self.commits[3] + "\t"), result.stdout)
        self.assertEqual(self.looked_up(), [4, 3])

    def test_a_key_change_ends_the_walk(self) -> None:
        self.history("aabaa")
        self.run_at(3)
        result = self.newest(0)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "")
        self.assertEqual(self.looked_up(), [1])

    def test_the_tip_itself_has_no_newer_producer(self) -> None:
        self.history("aaa")
        self.run_at(2)
        result = self.newest(2)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "")
        self.assertEqual(self.looked_up(), [])

    def test_a_failed_listing_fails_the_step(self) -> None:
        self.history("aaa")
        result = self.newest(0, GH_FAIL="1")
        self.assertNotEqual(result.returncode, 0)


class TheStepUsesIt(unittest.TestCase):
    def setUp(self) -> None:
        self.job = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]["request"]
        self.step = next(s for s in self.job["steps"] if s.get("id") == "request")
        self.script = str(self.step["run"])

    def test_the_neighbour_is_asked_only_when_the_commit_has_no_run_and_before_the_refusal(self) -> None:
        own = self.script.index('latest="$(run_of "$COMMIT")"')
        ask = self.script.index('neighbour="$(same_key_neighbour_run)"')
        refuse = self.script.index("report unpublishable")
        self.assertLess(own, ask)
        self.assertLess(ask, refuse)
        between = self.script[own:ask]
        self.assertIn('if [[ -z "$latest" ]]; then', between)

    def test_the_newest_same_key_run_is_asked_before_the_commit_own_run(self) -> None:
        newest = self.script.index('newest="$(newest_same_key_run)"')
        own = self.script.index('latest="$(run_of "$COMMIT")"')
        self.assertLess(newest, own)

    def test_a_rerun_refused_because_another_request_started_it_reports_publishing(self) -> None:
        helper = self.script[self.script.index("rerun_or_report() {"):]
        self.assertIn("already re-running", helper)
        self.assertIn("report publishing", helper.split("exit 0")[0])

    def test_the_step_knows_the_branch_tip_the_newer_side_walks_to(self) -> None:
        self.assertEqual(self.step["env"]["TIP"], "${{ github.sha }}")

    def test_the_request_still_refuses_and_fails_when_no_neighbour_has_a_run(self) -> None:
        refusal = self.script[self.script.index("report unpublishable"):]
        self.assertTrue(refusal.split("\n")[1].strip() == "exit 1", refusal[:80])


if __name__ == "__main__":
    unittest.main()
