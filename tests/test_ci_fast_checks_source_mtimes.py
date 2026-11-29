#!/usr/bin/env python3
"""Fast checks keep a warm cargo target/ on a sticky disk, but checkout rewrote every source.

The warm-checkout step rebuilds the index from the prior run's tree with no stat data, so
actions/checkout's `git reset --hard HEAD` rewrote all 79k files: every source got a new mtime and
cargo rebuilt the whole workspace each run (job 141207253298: 102 cmux-tui crates, 03:00:16 ->
03:05:11, for one acpmux unit test; 8 of 14 runs sampled 2026-11-29). Leo: "de facto, im asking for
99% fewer minutes of ci time, period."

The workflow now records each source's blob id and mtime into target/ after the command and, on the
next run, puts back the mtime of every file whose content still matches. This holds the workflow to
that order, to taking the tool from its own commit, and runs the tool through the same reset.
"""

from __future__ import annotations

import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "fast-checks.yml"
TOOL = ROOT / "scripts" / "blacksmith-testbox-source-mtimes.py"


def checks_steps() -> list[tuple[str, str]]:
    text = WORKFLOW.read_text(encoding="utf-8")
    job = re.search(r"^  checks:\n(.*?)(?=^  [a-z][a-z-]*:\n|\Z)", text, re.S | re.M).group(1)
    parts = re.split(r"^      - ", job, flags=re.M)[1:]
    steps = []
    for part in parts:
        name = re.match(r"(?:name: (.*)|uses: (.*))", part)
        steps.append(((name.group(1) or name.group(2) or "").strip(), part))
    return steps


def step(name: str) -> tuple[int, str]:
    for index, (title, body) in enumerate(checks_steps()):
        if title == name:
            return index, body
    raise AssertionError(f"no step named {name!r} in the checks job")


class FastChecksSourceMtimesWorkflow(unittest.TestCase):
    def test_the_tool_comes_from_the_workflow_commit(self) -> None:
        _, body = step("Check out the source mtime tool")
        self.assertIn("ref: ${{ github.sha }}", body)
        self.assertIn("path: .fast-checks-mtime-tools", body)
        self.assertIn("sparse-checkout: scripts/blacksmith-testbox-source-mtimes.py", body)
        for name in ("Restore source mtimes for the warm cargo target", "Record source mtimes for the next run"):
            _, run = step(name)
            self.assertIn('"$GITHUB_WORKSPACE/.fast-checks-mtime-tools/scripts/blacksmith-testbox-source-mtimes.py"', run)
            self.assertIn('"$CARGO_TARGET_DIR/cmux-source-mtimes"', run)
            self.assertIn("continue-on-error: true", run)

    def test_restore_runs_after_every_source_lands_and_before_the_command(self) -> None:
        restore, _ = step("Restore source mtimes for the warm cargo target")
        record, record_body = step("Record source mtimes for the next run")
        run, _ = step("Run fast checks")
        cache, _ = step("Mount package and compilation caches")
        submodules, _ = step("Initialize Rust native dependencies")
        self.assertLess(cache, restore)
        self.assertLess(submodules, restore)
        self.assertLess(restore, run)
        self.assertLess(run, record)
        self.assertIn("if: always() &&", record_body)


class SourceMtimesSurviveTheCheckoutReset(unittest.TestCase):
    def git(self, repo: Path, *args: str) -> str:
        env = dict(os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@t", GIT_COMMITTER_NAME="t",
                   GIT_COMMITTER_EMAIL="t@t")
        return subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True, text=True,
                              env=env).stdout.strip()

    def tool(self, *args: str) -> None:
        subprocess.run([sys.executable, "-I", str(TOOL), *args], check=True, capture_output=True, text=True)

    def test_unchanged_sources_get_their_mtime_back_and_a_changed_one_stays_fresh(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            repo, target = Path(temp, "checkout"), Path(temp, "target")
            target.mkdir()
            (repo / "src").mkdir(parents=True)
            self.git(repo, "init", "-q")
            for name in ("same.rs", "edited.rs"):
                (repo / "src" / name).write_text(name, encoding="utf-8")
            self.git(repo, "add", ".")
            self.git(repo, "commit", "-qm", "prior")
            prior = self.git(repo, "rev-parse", "HEAD")
            old = 1_700_000_000_000_000_000
            for name in ("same.rs", "edited.rs"):
                os.utime(repo / "src" / name, ns=(old, old))
            manifest = str(target / "cmux-source-mtimes")
            self.tool("record", str(repo), manifest)

            (repo / "src" / "edited.rs").write_text("edited again", encoding="utf-8")
            self.git(repo, "commit", "-qam", "next")
            # The warm-checkout step: an index from the prior tree with no stat data, then checkout's reset.
            os.unlink(repo / ".git" / "index")
            self.git(repo, "read-tree", prior)
            self.git(repo, "reset", "-q", "--hard", "HEAD")
            self.assertGreater((repo / "src" / "same.rs").stat().st_mtime_ns, old, "the reset no longer rewrites")

            self.tool("restore", str(repo), manifest)
            self.assertEqual((repo / "src" / "same.rs").stat().st_mtime_ns, old)
            self.assertGreater((repo / "src" / "edited.rs").stat().st_mtime_ns, old)


if __name__ == "__main__":
    unittest.main()
