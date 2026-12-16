#!/usr/bin/env python3
"""A pull request that changes only the CEF shim compiles it on a Mac (cmux-next-cef-shim-compile.yml).

#66874 added Packages/macOS/CmuxNext/CEFShim/src/shim_history_actor.mm calling fork_api() outside namespace
cmux_shim. It merged green: cmux-next/compile is a Linux SwiftPM build that never runs the Embed CEF phase, and
release-compile is skipped once that passes. The nightly signer then failed in build-cef-shim.sh. Leo: "making sure
that like these asynchronous things, like they don't randomly wait each other forever and deadlock ... compile
breaks and like things not publishing in time". This proves:
  - the router starts the shim compile for a CEFShim-only change, the shim header, build-cef-shim.sh and the step;
  - it does not start it for an unrelated Swift change;
  - pr-router.yml calls the workflow, whose fleet job runs the step with bounded waits and fails on a red exit;
  - a base push touching the same inputs compiles the pushed commit;
  - the step propagates build-cef-shim.sh's compile failure, and answers 69 (not judged) with no engine.
"""
from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
import workflow_jobs  # noqa: E402
sys.path.insert(0, str(ROOT / "scripts/ci"))
import pr_router  # noqa: E402

CALLEE = "cmux-next-cef-shim-compile.yml"
WORKFLOW = ROOT / ".github/workflows" / CALLEE
STEP = ROOT / "scripts/cmux-next/cef-shim-compile-step.sh"
CONFIG = json.loads((ROOT / "scripts/ci/pr_router.json").read_text())["callees"][CALLEE]


def routed(files: list[str]) -> bool:
    return pr_router.matches_filter(CONFIG, files) and pr_router.affects(CONFIG, files)


class RouteTest(unittest.TestCase):
    def test_cefshim_only_change_routes(self) -> None:
        self.assertTrue(routed(["Packages/macOS/CmuxNext/CEFShim/src/shim_history_actor.mm"]))

    def test_header_and_build_script_route(self) -> None:
        for path in ("Packages/macOS/CmuxNext/Sources/CmuxNextBrowser/CEF/Shim/cmux_cef_shim.h",
                     "scripts/cmux-next/build-cef-shim.sh", "scripts/cmux-next/cef-shim-compile-step.sh",
                     ".github/workflows/" + CALLEE):
            with self.subTest(path=path):
                self.assertTrue(routed([path]))

    def test_unrelated_change_does_not_route(self) -> None:
        self.assertFalse(routed(["Packages/macOS/CmuxNext/Sources/CmuxNextApp/Home/HomeHostView.swift"]))

    def test_landing_head_on_the_affected_tier_starts_it(self) -> None:
        # cmux#73917: a CEFShim-only pull request handed to land runs the affected tier, and land-judge waits for
        # `cef shim compile` at that head; the router must start the shim compile there, or nothing ever posts it.
        repo = {"full_name": "manaflow-ai/cmux"}
        files = ["Packages/macOS/CmuxNext/CEFShim/src/frame_identifier.h",
                 "Packages/macOS/CmuxNext/CEFShim/src/shim_browser.mm"]
        affected = ("cheap", pr_router.head_tier.LAND_AFFECTED_REASON + ": the full tier runs once an hour")
        for action, added in (("synchronize", ""), ("labeled", "ready-to-land")):
            event = {"action": action, "pull_request": {
                "draft": False, "user": {"login": "cmux-agent[bot]", "type": "Bot"},
                "labels": [{"name": "ready-to-land"}], "head": {"ref": "lane/x", "repo": repo},
                "base": {"ref": "feat-cmux-next", "repo": repo}}}
            if added:
                event["label"] = {"name": added}
            with self.subTest(action=action):
                start, why = pr_router.route(event, pr_router.load_manifest(), files, decided=affected)
                self.assertIn(CALLEE, start, why.get(CALLEE))
                start, why = pr_router.route(event, pr_router.load_manifest(),
                                             ["Packages/macOS/CmuxNext/Sources/CmuxNextApp/Home/HomeHostView.swift"],
                                             decided=affected)
                self.assertNotIn(CALLEE, start, why.get(CALLEE))

    def test_router_calls_the_workflow(self) -> None:
        jobs = pr_router.caller_jobs((ROOT / ".github/workflows/pr-router.yml").read_text())
        self.assertEqual(jobs.get(CALLEE), "cmux-next-cef-shim-compile")

    def test_base_push_compiles_the_pushed_commit(self) -> None:
        workflow = pr_router.filters.load_yaml(WORKFLOW)
        push = pr_router.filters.triggers(workflow)["push"]
        self.assertEqual(push["branches"], ["feat-cmux-next"])
        self.assertCountEqual(push["paths"], CONFIG["paths"])
        job = workflow["jobs"]["shim-compile-fleet"]
        self.assertIn("github.event_name == 'push'", job["if"])
        self.assertIn("github.event_name == 'push' && github.sha", workflow_jobs.effective_env(workflow, job)["SHA"])

    def test_workflow_runs_the_step_bounded_and_fails_red(self) -> None:
        text = WORKFLOW.read_text()
        self.assertIn("--class isolated --script scripts/cmux-next/cef-shim-compile-step.sh", text)
        self.assertIn("--timeout 1800 --queue-timeout 1200", text)
        self.assertIn("--report-check", text)
        self.assertRegex(text, r'\*\) echo "::error[^\n]*exit "\$status"')
        self.assertIn("workflow_call:", text)


class GateProducerRankTest(unittest.TestCase):
    """A check land-judge waits on is submitted as a PR gate, never at the fleet's default agent rank.

    cmux#82247 (00d2abb0aa76, scripts/cmux-next/build-cef-shim.sh) was pinned for landing and refused compile_missing
    for 35+ min: its producer had run and submitted fleet step 1915d68175ce, which sat queued at priority agent -10
    behind older agent steps until an operator promote. Every pr_router.json callee marked gate_producer feeds a
    land-judge refusal, so each fleet submit it makes must carry --priority pr (or base-verdict) and a --deadline.
    """

    def test_every_gate_producer_submits_as_a_pr_gate(self) -> None:
        callees = json.loads((ROOT / "scripts/ci/pr_router.json").read_text())["callees"]
        producers = [name for name, cfg in callees.items() if cfg.get("gate_producer")]
        self.assertIn(CALLEE, producers)
        for name in producers:
            text = (ROOT / ".github/workflows" / name).read_text()
            with self.subTest(callee=name):
                self.assertRegex(text, r"--priority (pr|base-verdict)\b")
                self.assertRegex(text, r"--deadline \S+")

    def test_the_rank_reaches_the_submit(self) -> None:
        # The rank is passed to the submit itself, and an old runner client without --priority still submits (and
        # so still posts the check) instead of exiting 2 on an unknown flag.
        text = WORKFLOW.read_text()
        self.assertIn("grep -q -- '--priority {'", text)
        self.assertIn('rank="--priority pr --deadline 1200s"', text)
        self.assertIn("cef-shim-compile-step.sh $rank \\\n", text)


class StepTest(unittest.TestCase):
    """Runs the step against stub scripts in a scratch tree; the real compile needs a Mac with the engine."""

    def run_step(self, ensure: str, build: str) -> subprocess.CompletedProcess:
        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp)
        bin_dir = tmp / "bin"
        bin_dir.mkdir()
        (bin_dir / "uname").write_text("#!/bin/sh\necho Darwin\n")
        steps = tmp / "repo/scripts/cmux-next"
        steps.mkdir(parents=True)
        shutil.copy(STEP, steps / STEP.name)
        engine = tmp / "engine"
        engine.mkdir()
        (steps / "ensure-cef.sh").write_text("#!/bin/sh\n" + ensure.replace("ENGINE", str(engine)) + "\n")
        (steps / "build-cef-shim.sh").write_text("#!/bin/sh\n" + build + "\n")
        (steps / "cef-cache-root.sh").write_text(f"#!/bin/sh\necho {tmp}/cache\n")
        for f in [*bin_dir.iterdir(), *steps.iterdir()]:
            f.chmod(0o755)
        env = {**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}"}
        return subprocess.run(["bash", str(steps / STEP.name)], env=env, capture_output=True, text=True, timeout=30)

    def test_compile_error_fails_the_step(self) -> None:
        r = self.run_step("echo ENGINE", "echo \"error: use of undeclared identifier 'fork_api'\" >&2; exit 1")
        self.assertEqual(r.returncode, 1, r.stderr)
        self.assertIn("fork_api", r.stderr)

    def test_compile_passes(self) -> None:
        r = self.run_step("echo ENGINE", "echo /out")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("compiled /out", r.stdout)

    def test_no_engine_is_not_judged(self) -> None:
        r = self.run_step("exit 0", "exit 1")
        self.assertEqual(r.returncode, 69, r.stderr)


if __name__ == "__main__":
    unittest.main()
