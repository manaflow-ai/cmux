"""The cmux-tui tree loop waits out the installation's API limit and stops spending it while it waits.

Runs 48713573284 and 48714873631 (2026-12-11 04:39Z and 04:46Z) failed their only job, `pass`, on
HTTP 403 "API rate limit exceeded for installation" from a gh call in "Build the newest tip's tree unless
it is published". The same step read the dispatched run's status with github.token every 20 s for up
to 80 min (about 240 calls a pass, one pass per feat-cmux-next push), so the loop itself spent the
budget its own dispatch, and every other workflow, needed. Every gh call now goes through
scripts/ci/gh_budget_wait.sh, and the status read runs at most once every STATUS_EVERY_S seconds; the
free CDN read stays every 20 s.
"""
from __future__ import annotations

from pathlib import Path
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-tui-tree-loop.yml"


class TreeLoopWaitsOutTheLimit(unittest.TestCase):
    def setUp(self) -> None:
        self.job = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]["pass"]
        self.steps = self.job["steps"]

    def test_gh_budget_wait_is_installed_before_the_first_gh_call(self) -> None:
        runs = [str(s.get("run", "")) for s in self.steps]
        installs = [i for i, r in enumerate(runs) if "gh_budget_wait.sh --install" in r]
        callers = [i for i, r in enumerate(runs) if "gh api" in r or "gh workflow" in r]
        self.assertTrue(installs, "no step installs gh_budget_wait.sh")
        self.assertTrue(callers)
        self.assertLess(installs[0], callers[0])
        self.assertIn(f"--job-minutes {self.job['timeout-minutes']}", runs[installs[0]])

    def test_the_checkout_holds_the_wrapper(self) -> None:
        checkout = next(s for s in self.steps if str(s.get("uses", "")).startswith("actions/checkout@"))
        self.assertIn("scripts/ci", str(checkout["with"].get("sparse-checkout", "")).split())
        self.assertTrue((ROOT / "scripts/ci/gh_budget_wait.sh").is_file())

    def test_the_run_status_is_read_at_most_every_five_minutes(self) -> None:
        build = next(s for s in self.steps if "gh workflow run" in str(s.get("run", "")))
        every = int((build.get("env") or {}).get("STATUS_EVERY_S", 0))
        self.assertGreaterEqual(every, 300)
        script = str(build["run"])
        self.assertIn("STATUS_EVERY_S", script)
        status_line = next(l for l in script.splitlines() if 'gh api "repos/$REPO/actions/runs/$run"' in l)
        self.assertIn("last_status", status_line)


    def test_a_refused_dispatch_moves_to_a_pool_token(self) -> None:
        build = next(s for s in self.steps if "gh workflow run" in str(s.get("run", "")))
        env = build.get("env") or {}
        self.assertNotIn("github.token", str(env.get("GH_TOKEN", "")) + str(env.get("GH_TOKEN_SPARES", "")))
        self.assertIn("CI_POOL_GH_TOKEN", str(env.get("GH_TOKEN", "")))
        self.assertIn('GH_TOKEN="$DISPATCH_TOKEN"', str(build["run"]))
        self.assertTrue(any("ci_pool_tokens.py" in str(s.get("run", "")) for s in self.steps))
        self.assertNotIn('"github-actions[bot]"', str(build["run"]))


    def test_the_dispatch_passes_only_inputs_the_artifacts_workflow_declares(self) -> None:
        import re
        build = next(s for s in self.steps if "gh workflow run" in str(s.get("run", "")))
        artifacts = yaml.safe_load((ROOT / ".github/workflows/cmux-tui-artifacts.yml").read_text(encoding="utf-8"))
        on = artifacts.get("on", artifacts.get(True))
        declared = set((on["workflow_dispatch"] or {}).get("inputs", {}))
        passed = set(re.findall(r"-f ([a-z_]+)=", str(build["run"])))
        self.assertTrue(passed)
        self.assertLessEqual(passed, declared, "run 48730951515: HTTP 422 Unexpected inputs provided")


if __name__ == "__main__":
    unittest.main()
