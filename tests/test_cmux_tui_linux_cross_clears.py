#!/usr/bin/env python3
"""A rerun whose Linux cross build passed clears the stale `cmux-tui/linux-cross` red.

darwin-fallback-plan posts `cmux-tui/linux-cross` = failure when the Linux cross build of the macOS targets fails.
Nothing posted anything else on that context, so after `gh run rerun --failed` built the targets on Linux (the
plan is then skipped) the head kept the red beside its green checks: PR 76504's aarch64-apple-darwin leg failed on
a full runner disk, attempt 2 built it, and the red stayed.

This runs clear-linux-cross's step with a fake `gh` (the commit status read comes from a fixture, its --jq filter
runs through jq, and every call is logged), and checks the job runs only after a green build of a later attempt.
"""

from __future__ import annotations

import json
import os
import shutil
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)


ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "cmux-tui-artifacts.yml"
REPO = "manaflow-ai/cmux"
SHA = "c" * 40
CONTEXT = "cmux-tui/linux-cross"

# gh api [--method M] PATH [-f k=v ...] [--jq EXPR]: GETs answer from FAKE_GH_STATUS (the commit's statuses, newest first) with
# --jq applied by jq, as gh does; a POST answers {}. Every call's arguments go to FAKE_GH_LOG, one JSON list a line.
FAKE_GH = r'''#!/usr/bin/env python3
import json, os, subprocess, sys
args = sys.argv[1:]
with open(os.environ["FAKE_GH_LOG"], "a") as log:
    log.write(json.dumps(args) + "\n")
if not args or args[0] != "api":
    sys.exit(2)
if "--method" in args and args[args.index("--method") + 1] != "GET":
    print("{}")
    sys.exit(0)
body = os.environ["FAKE_GH_STATUS"]
if body == "fail":
    print("gh: HTTP 502", file=sys.stderr)
    sys.exit(1)
jq = args[args.index("--jq") + 1] if "--jq" in args else None
if jq is None:
    print(body)
    sys.exit(0)
done = subprocess.run(["jq", "-r", jq], input=body, text=True, capture_output=True)
sys.stdout.write(done.stdout)
sys.stderr.write(done.stderr)
sys.exit(done.returncode)
'''


def job() -> dict:
    return _safe_load_yaml(WORKFLOW.read_text(encoding="utf-8"))["jobs"]["clear-linux-cross"]


RUN = f"https://github.com/{REPO}/actions/runs/100"
OTHER_RUN = f"https://github.com/{REPO}/actions/runs/99"


def status(*rows: tuple) -> str:
    """The commit's statuses, newest first: (context, state[, target_url]); the url defaults to this run's job page."""
    return json.dumps([{"context": r[0], "state": r[1], "target_url": r[2] if len(r) > 2 else f"{RUN}/job/7"}
                       for r in rows])


@unittest.skipIf(shutil.which("jq") is None, "jq runs the step's --jq filter (GitHub's runners have it)")
class LinuxCrossClears(unittest.TestCase):
    def run_step(self, body: str) -> tuple[subprocess.CompletedProcess, list[list[str]]]:
        (step,) = job()["steps"]
        with tempfile.TemporaryDirectory() as temp:
            temp_path = Path(temp)
            bin_dir = temp_path / "bin"
            bin_dir.mkdir()
            gh = bin_dir / "gh"
            gh.write_text(FAKE_GH, encoding="utf-8")
            gh.chmod(gh.stat().st_mode | stat.S_IEXEC)
            log = temp_path / "gh.log"
            log.touch()
            env = {
                "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}",
                "HOME": temp,
                "FAKE_GH_STATUS": body,
                "FAKE_GH_LOG": str(log),
                "GH_BUDGET_WAIT_MAX_SECONDS": "0",
                "GH_TOKEN": "x",
                "REPOSITORY": REPO,
                "RUN_ID": "100",
                "RUN_ATTEMPT": "2",
                "HEAD_SHA": SHA,
                "RUN_URL": f"https://github.com/{REPO}/actions/runs/100/attempts/2",
                "CONTEXT": CONTEXT,
            }
            # The step posts on its literal CONTEXT env (base_red_excuse reads it there): it must be this context.
            self.assertEqual(step["env"]["CONTEXT"], CONTEXT)
            for name in step["env"]:
                self.assertIn(name, env, f"the test sets the step's env {name}")
            result = subprocess.run(["bash", "-c", step["run"]], env=env, capture_output=True, text=True, timeout=60)
            calls = [json.loads(line) for line in log.read_text().splitlines()]
            return result, calls

    def posts(self, calls: list[list[str]]) -> list[list[str]]:
        return [c for c in calls if "--method" in c and c[c.index("--method") + 1] == "POST"]

    def test_a_stale_failure_is_cleared_with_success(self) -> None:
        result, calls = self.run_step(status(("cmux-tui/other", "success"), (CONTEXT, "failure")))
        self.assertEqual(result.returncode, 0, result.stderr)
        (post,) = self.posts(calls)
        self.assertIn(f"repos/{REPO}/statuses/{SHA}", post)
        self.assertIn("state=success", post)
        self.assertIn(f"context={CONTEXT}", post)
        self.assertIn(f"target_url=https://github.com/{REPO}/actions/runs/100/attempts/2", post)
        description = next(a for a in post if a.startswith("description="))
        self.assertLessEqual(len(description) - len("description="), 140)
        # base_red_excuse.py excuses only the failure text; a success needs no excuse and must not match it.
        self.assertNotRegex(description, r"covered by macOS fallback")

    def test_a_red_naming_this_run_itself_is_cleared(self) -> None:
        # No failed job was found: the red names the run (RUN_URL).
        result, calls = self.run_step(status((CONTEXT, "failure", RUN)))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(self.posts(calls)), 1)

    def test_a_red_of_another_run_stays(self) -> None:
        # A main push at the same commit failed its x86_64 link: this run never built that target.
        for url in (f"{OTHER_RUN}/job/7", OTHER_RUN, f"{RUN}0/job/7", ""):
            result, calls = self.run_step(status((CONTEXT, "failure", url)))
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(self.posts(calls), [], url)
            self.assertIn("left as it is", result.stdout)

    def test_only_the_newest_state_counts(self) -> None:
        # Already cleared (newest first): no second post.
        result, calls = self.run_step(status((CONTEXT, "success"), (CONTEXT, "failure")))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.posts(calls), [])

    def test_an_error_state_is_cleared_too(self) -> None:
        result, calls = self.run_step(status((CONTEXT, "error")))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(self.posts(calls)), 1)

    def test_no_red_posts_nothing(self) -> None:
        for body in (status(), status((CONTEXT, "success")), status(("cmux-tui/other", "failure"))):
            result, calls = self.run_step(body)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(self.posts(calls), [], body)
            self.assertEqual(len(calls), 1, "one read, no more")

    def test_a_failed_read_posts_nothing_and_blocks_nothing(self) -> None:
        result, calls = self.run_step("fail")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.posts(calls), [])
        (step,) = job()["steps"]
        self.assertTrue(step.get("continue-on-error"), "a status that blocks nothing never fails the run")

    def test_the_job_runs_only_after_a_green_build_of_a_later_attempt(self) -> None:
        spec = job()
        condition = " ".join(spec["if"].split())
        for part in ("!cancelled()", "needs.build.result == 'success'",
                     "needs.tree-preflight.outputs.darwin_builder == 'linux'", "github.run_attempt != '1'"):
            self.assertIn(part, condition)
        self.assertIn("build", spec["needs"])
        self.assertEqual(spec["permissions"], {"statuses": "write"})
        self.assertLessEqual(int(spec["timeout-minutes"]), 5)

    def test_it_writes_the_context_the_plan_reddens(self) -> None:
        jobs = _safe_load_yaml(WORKFLOW.read_text(encoding="utf-8"))["jobs"]
        red = [s["run"] for s in jobs["darwin-fallback-plan"]["steps"] if "state=failure" in s.get("run", "")]
        self.assertEqual(len(red), 1)
        self.assertIn(f"context={CONTEXT}", red[0])
        (step,) = job()["steps"]
        self.assertEqual(step["env"]["CONTEXT"], CONTEXT)
        self.assertIn('context="$CONTEXT"', step["run"])
        self.assertIn("state=success", step["run"])

    def test_it_clears_the_commit_the_plan_reddens(self) -> None:
        jobs = _safe_load_yaml(WORKFLOW.read_text(encoding="utf-8"))["jobs"]
        (red,) = [s for s in jobs["darwin-fallback-plan"]["steps"] if "state=failure" in s.get("run", "")]
        (step,) = job()["steps"]
        self.assertEqual(step["env"]["HEAD_SHA"], red["env"]["HEAD_SHA"])
        self.assertEqual(step["env"]["RUN_ID"], red["env"]["RUN_ID"])


if __name__ == "__main__":
    unittest.main()
