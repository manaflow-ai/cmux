#!/usr/bin/env python3
"""ci-infra-overlay.yml uploads cmux-infra's scripts/ci at ci-stable only when ci-stable is at or ahead of this
commit's scripts/ci. cmux#78539's first main runs laid feat-cmux-next's older pr_runner_pool.py and
nightly_next_feed_watch.py over main's newer ones (ci-queue-janitor run 48456492241: "cannot import name LANE_LABEL";
nightly-next-feed-watch run 48455939213: "unrecognized arguments: --train off"). This runs the workflow's own
"Keep this commit's scripts/ci" step against local git repositories, and checks that the upload waits on it, so
every scheduled workflow that calls the overlay gets the check (RFD 0284)."""
from __future__ import annotations

import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WF = ROOT / ".github" / "workflows" / "ci-infra-overlay.yml"
STEP = "Keep this commit's scripts/ci when it is ahead of ci-stable"


def step_run() -> str:
    text = WF.read_text()
    i = text.find(f"- name: {STEP}\n")
    if i < 0:
        raise AssertionError(f"{WF.name} has no '{STEP}' step: the overlay lays ci-stable over a newer main")
    m = re.search(r"\n        run: \|\n((?:          .*\n|\n)+)", text[i:])
    assert m, "the step has no run block"
    return "\n".join(l[10:] for l in m.group(1).splitlines()) + "\n"


def git(cwd: Path, *args: str) -> str:
    env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
           "GIT_COMMITTER_EMAIL": "t@t"}
    return subprocess.run(["git", *args], cwd=cwd, env=env, check=True, capture_output=True, text=True).stdout.strip()


def commit(repo: Path, files: dict[str, str]) -> str:
    for rel, body in files.items():
        (repo / rel).parent.mkdir(parents=True, exist_ok=True)
        (repo / rel).write_text(body)
    git(repo, "add", "-A")
    git(repo, "commit", "-qm", "c")
    return git(repo, "rev-parse", "HEAD")


class MainAhead(unittest.TestCase):
    def verdict(self, mine: dict[str, str]) -> tuple[str, str]:
        with tempfile.TemporaryDirectory() as d:
            tmp = Path(d)
            infra = tmp / "infra"; infra.mkdir(); git(infra, "init", "-q")
            commit(infra, {"cmux/scripts/ci/pool.py": "v1\n", "cmux/scripts/ci/janitor.py": "j1\n"})
            commit(infra, {"cmux/scripts/ci/pool.py": "v2\n"})
            runner = tmp / "runner"; (runner).mkdir()
            ci_infra = runner / "ci-infra"
            git(tmp, "clone", "-q", str(infra), str(ci_infra))
            git(ci_infra, "fetch", "-q", "origin", "HEAD")
            cmux = tmp / "cmux"; cmux.mkdir(); git(cmux, "init", "-q")
            git(cmux, "config", "uploadpack.allowAnySHA1InWant", "true")
            sha = commit(cmux, {f"scripts/ci/{k}": v for k, v in mine.items()})
            out = tmp / "out"; out.write_text("")
            env = {**os.environ, "RUNNER_TEMP": str(runner), "GITHUB_OUTPUT": str(out), "GITHUB_SHA": sha,
                   "CMUX_GIT": f"file://{cmux}"}
            r = subprocess.run(["bash", "-eo", "pipefail", "-c", step_run()], env=env, capture_output=True,
                               text=True)
            self.assertEqual(r.returncode, 0, r.stderr)
            return out.read_text(), r.stdout

    def test_main_ahead_skips_the_overlay(self) -> None:
        out, log = self.verdict({"pool.py": "v3 LANE_LABEL\n", "janitor.py": "j1\n"})
        self.assertIn("skip=1", out)
        self.assertIn("pool.py", log)

    def test_ci_stable_ahead_or_equal_overlays(self) -> None:
        for mine in ({"pool.py": "v1\n", "janitor.py": "j1\n"}, {"pool.py": "v2\n", "janitor.py": "j1\n"},
                     {"pool.py": "v2\n", "main_only.py": "new\n"}):
            out, _ = self.verdict(mine)
            self.assertNotIn("skip=1", out, mine)

    def test_upload_waits_on_the_check(self) -> None:
        text = WF.read_text()
        up = text[text.index("- name: Upload it for this run's jobs"):]
        self.assertIn("steps.ahead.outputs.skip != '1'", up.split("\n")[1])


if __name__ == "__main__":
    unittest.main()
