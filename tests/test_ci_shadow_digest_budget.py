#!/usr/bin/env python3
"""decide's "Shadow the app-input digest" step stays short and bounded, and fetches the CI blobs it reads in one go.

Run 48389567317 (2026-12-09) spent the step's whole 5 min in scripts/ci/nightly-steps/decide-shadow-app-input-digest.sh
and decide took 8 min against 2. decide's checkout is sparse and blobless, so app_input_digest.py's
`git cat-file --batch` fetched every CI blob it read on demand, one round trip each, for two commits; the bounds
(60 + 120 + 120 s) summed to the step timeout, so nothing cut it short. The script now shares one budget well under
the step timeout and fetches the missing CI blobs of both commits in one batched fetch first.

Checks:
- the script's default budget plus a margin fits inside the step's timeout-minutes;
- every network or digest call in it goes through `bounded` (the shared budget);
- a stalled git and python end inside the budget with would_reuse=unknown and exit 0;
- in a blobless clone the script fetches the CI blobs of both commits and leaves the other blobs missing.
"""
from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/nightly-steps/decide-shadow-app-input-digest.sh"
TIMEOUT_SH = ROOT / "scripts/ci/timeout.sh"
WORKFLOW = ROOT / ".github/workflows/nightly.yml"
MARGIN_S = 20


def default_budget() -> int:
    m = re.search(r'budget="\$\{SHADOW_DIGEST_BUDGET_S:-(\d+)\}"', SCRIPT.read_text())
    assert m, "the shadow script has no SHADOW_DIGEST_BUDGET_S default"
    return int(m.group(1))


def step_timeout_minutes() -> int:
    text = WORKFLOW.read_text()
    start = text.index("- name: Shadow the app-input digest")
    block = text[start:text.index("\n      - ", start + 1)]
    m = re.search(r"timeout-minutes:\s*(\d+)", block)
    assert m, "the shadow step has no timeout-minutes"
    return int(m.group(1))


def git_env() -> dict[str, str]:
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    env.update(GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1", GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@t",
               GIT_COMMITTER_NAME="t", GIT_COMMITTER_EMAIL="t@t", GIT_TERMINAL_PROMPT="0")
    return env


def git(*args: str, cwd: Path) -> str:
    return subprocess.run(["git", *args], cwd=cwd, env=git_env(), check=True, capture_output=True,
                          text=True).stdout.strip()


def stage_script(into: Path) -> None:
    for src in (SCRIPT, TIMEOUT_SH):
        target = into / src.relative_to(ROOT)
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(src, target)


class ShadowDigestBudget(unittest.TestCase):
    def test_input_plan_precedes_publication_and_keeps_the_skip_policy(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            stage_script(work)
            git("init", "-q", cwd=work)
            git("commit", "--allow-empty", "-qm", "first", cwd=work)
            first = git("rev-parse", "HEAD", cwd=work)
            git("commit", "--allow-empty", "-qm", "head", cwd=work)
            head = git("rev-parse", "HEAD", cwd=work)
            stub = work / "scripts/ci/app_input_digest.py"
            stub.write_text("import os, sys\nwith open('calls','a') as f: print(sys.argv[-1],file=f)\n"
                            "if os.environ['FAIL'] == 'yes': sys.exit(1)\n"
                            "print(('a' if sys.argv[-1] == os.environ['HEAD_SHA'] else 'b') * 64)\n")
            for published, fail, event, force, calls, action, skip in [
                (head, "no", "push", "false", 1, "check_published_artifact", True),
                (head, "no", "push", "true", 1, "check_published_artifact", False),
                (head, "no", "workflow_dispatch", "false", 1, "check_published_artifact", False),
                (head, "yes", "push", "false", 1, "resolve_inputs", False),
                (first, "no", "push", "false", 2, "locate_head_artifact", False),
                ("", "no", "push", "false", 1, "locate_head_artifact", False),
            ]:
                with self.subTest(published=published, fail=fail, event=event):
                    (work / "calls").write_text("")
                    env = dict(git_env(), GITHUB_REF="refs/heads/nightly-next", HEAD_SHA=head,
                               PUBLISHED_SHA=published, FAIL=fail, EVENT_NAME=event, SKIP_UNCHANGED_APP="on",
                               GITHUB_OUTPUT=str(work / "output"), GITHUB_STEP_SUMMARY=str(work / "summary"),
                               FORCE=force, RUNNER_TEMP=tmp, GITHUB_RUN_ID="123",
                               CI_INFRA_SHA="c" * 40 if force == "false" else 'bad","skip_unchanged":true',
                               GITHUB_RUN_ATTEMPT="2" if fail == "no" else "02")
                    result = subprocess.run(["bash", str(work / SCRIPT.relative_to(ROOT))], cwd=work, env=env,
                                            capture_output=True, text=True, timeout=15, check=True)
                    record, = [json.loads(line.split(": ", 1)[1]) for line in result.stdout.splitlines()
                               if line.startswith("nightly-input-plan: ")]
                    if force == "false":
                        self.assertEqual(record["ci_infra_sha"], "c" * 40)
                    else:
                        self.assertNotIn("ci_infra_sha", record)
                    self.assertNotIn("ci_infra_sha", (work / "output").read_text())
                    if fail == "no":
                        self.assertEqual((record["run_id"], record["run_attempt"]), ("123", 2))
                    else:
                        self.assertNotIn("run_id", record)
                        self.assertNotIn("run_attempt", record)
                    self.assertEqual(len((work / "calls").read_text().splitlines()), calls)
                    self.assertEqual((record["head"], record["next"], record["skip_unchanged"]), (head, action, skip))
                    self.assertEqual(record["app_input_digest"], None if fail == "yes" else "a" * 64)
                    self.assertEqual(record["published_sha"], published or None)
                    self.assertEqual((work / "output").read_text().splitlines()[-1],
                                     "skip_unchanged=" + str(skip).lower())

    def test_budget_fits_the_step_timeout(self) -> None:
        budget, minutes = default_budget(), step_timeout_minutes()
        self.assertLessEqual(budget + MARGIN_S, minutes * 60,
                             f"the shadow digest's {budget} s budget must end {MARGIN_S} s before the step's "
                             f"{minutes} min timeout, so the script reports instead of being killed")
        self.assertLessEqual(budget, 90, "decide waits on this shadow-only step; keep its budget at 90 s or less")

    def test_every_slow_call_shares_the_budget(self) -> None:
        unbounded = [line.strip() for line in SCRIPT.read_text().splitlines()
                     if re.search(r"\bgit\b.*\bfetch\b|\bapp_input_digest\.py\b", line)
                     and not line.lstrip().startswith("#") and "bounded " not in line]
        self.assertEqual(unbounded, [], "a fetch or digest call outside `bounded` can outlive the step")

    def test_stalled_calls_end_inside_the_budget(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            work, bin_dir = Path(tmp) / "work", Path(tmp) / "bin"
            work.mkdir()
            bin_dir.mkdir()
            stage_script(work)
            for name in ("git", "python3"):
                stub = bin_dir / name
                stub.write_text("#!/bin/sh\ncase \"$*\" in *rev-parse*|*ls-tree*|*rev-list*) exit 0;; *cat-file*) exit 1;; esac\nsleep 600\n")
                stub.chmod(0o755)
            out = Path(tmp) / "out"
            env = {**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}", "SHADOW_DIGEST_BUDGET_S": "6",
                   "HEAD_SHA": "a" * 40, "PUBLISHED_SHA": "b" * 40, "GITHUB_OUTPUT": str(out)}
            began = time.monotonic()
            result = subprocess.run(["bash", str(work / SCRIPT.relative_to(ROOT))], cwd=work, env=env,
                                    capture_output=True, text=True, timeout=60)
            took = time.monotonic() - began
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertLess(took, 20, f"a stalled git/python held the script {took:.0f} s past a 6 s budget")
            self.assertIn("would_reuse=unknown", out.read_text())

    def test_fetches_the_ci_blobs_of_both_commits_in_one_go(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            server, clone = Path(tmp) / "server", Path(tmp) / "clone"
            server.mkdir()
            git("init", "-q", "-b", "main", cwd=server)
            git("config", "uploadpack.allowfilter", "true", cwd=server)
            git("config", "uploadpack.allowanysha1inwant", "true", cwd=server)
            files = {".github/workflows/nightly.yml": "run: scripts/ci/a.sh\n", "scripts/ci/a.sh": "echo a\n",
                     "Sources/App.swift": "app\n"}
            for rel, text in files.items():
                (server / rel).parent.mkdir(parents=True, exist_ok=True)
                (server / rel).write_text(text)
            git("add", "-A", cwd=server)
            git("commit", "-q", "-m", "one", cwd=server)
            published = git("rev-parse", "HEAD", cwd=server)
            (server / "scripts/ci/a.sh").write_text("echo b\n")
            (server / "Sources/App.swift").write_text("app2\n")
            git("commit", "-q", "-am", "two", cwd=server)
            head = git("rev-parse", "HEAD", cwd=server)
            git("clone", "-q", "--no-checkout", "--filter=blob:none", f"file://{server}", str(clone), cwd=Path(tmp))
            stage_script(clone)
            bin_dir = Path(tmp) / "bin"
            bin_dir.mkdir()
            (bin_dir / "python3").write_text("#!/bin/sh\nexit 1\n")  # no digest: only the prefetch may fetch blobs
            (bin_dir / "python3").chmod(0o755)
            env = {**git_env(), "PATH": f"{bin_dir}:{os.environ['PATH']}", "HEAD_SHA": head,
                   "PUBLISHED_SHA": published, "SHADOW_DIGEST_BUDGET_S": "30"}
            result = subprocess.run(["bash", str(clone / SCRIPT.relative_to(ROOT))], cwd=clone, env=env,
                                    capture_output=True, text=True, timeout=60)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("missing CI blobs in one go", result.stderr)
            missing = set(re.findall(r"^\?([0-9a-f]{40})$", git("rev-list", "--objects", "--missing=print", head,
                                                                 published, cwd=clone), re.M))
            for rev in (head, published):
                for path in (".github/workflows/nightly.yml", "scripts/ci/a.sh"):
                    self.assertNotIn(git("rev-parse", f"{rev}:{path}", cwd=clone), missing, f"{rev[:8]}:{path}")
            self.assertIn(git("rev-parse", f"{head}:Sources/App.swift", cwd=clone), missing,
                          "the prefetch must take only CI blobs, not the whole tree")


if __name__ == "__main__":
    unittest.main()
