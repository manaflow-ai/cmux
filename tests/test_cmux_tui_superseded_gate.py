#!/usr/bin/env python3
"""A superseded lane-branch push of cmux-tui artifacts never waits for a Blacksmith runner.

Leo, 2026-11-18: "why does cmux-tui artifacts keep sitting pending?"

At 06:35Z 418 cmux-tui artifacts runs sat queued, the oldest since 11-17 22:00Z, each
waiting for a Blacksmith Linux runner for tree-preflight. 164 of them (39%) were already
superseded (a moved or deleted branch, or a head no open pull request had), which
tree-preflight's stale step finds only once it has that runner.

1. push-gate runs the same superseded check (scripts/ci/cmux_tui_superseded_push.py,
   the same command and environment as tree-preflight's stale step) on the one-minute
   control pool (RUNNER_POOLS.linux_2), holding no secret, and never fails the run.
2. It runs only for lane-branch pushes: trunk and integration refs, which the check
   never supersedes, skip it; feat-cmux-next-* heads take it for the branch-inputs step.
3. UNASKED_PUSH_NO_RUNNER (2026-12-04): an ordinary branch push with no Cmux-Daemon-Tests trailer, on its
   first attempt, skips the CI overlay fetch, push-gate and tree-preflight from the push event alone.
4. tree-preflight needs push-gate, still runs when the gate is skipped or failed
   (!cancelled()), and stops only on the gate's stale=true. Every other job hangs off
   tree-preflight, so a superseded push takes no Blacksmith runner at all.

Run: python3 tests/test_cmux_tui_superseded_gate.py
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "cmux-tui-artifacts.yml"
SCRIPT = "scripts/ci/cmux_tui_superseded_push.py"
# Refs the superseded check never supersedes: they skip the gate.
TRUNK = ("refs/heads/main", "refs/heads/feat-cmux-next", "refs/heads/nightly-next",
         "refs/heads/release-next",
         "refs/heads/next-batch/42", "refs/heads/rc/0.70", "refs/heads/cmux-tui-pin-abc")
# feat-cmux-next-* takes the gate for its branch-inputs step (the superseded check still never supersedes it):
# most such heads are pull request branches that change no tree-key input (2026-11-27).
LANES = ("refs/heads/lane/fix-thing", "refs/heads/scratch/probe", "refs/heads/perf/x", "refs/heads/leo/y",
         "refs/heads/feat-cmux-next-cloud-dev-stack")


def jobs() -> dict:
    return yaml.load(WORKFLOW.read_text(encoding="utf-8"), Loader=yaml.BaseLoader)["jobs"]


def step(job: dict, step_id: str) -> dict:
    found = [s for s in job["steps"] if s.get("id") == step_id]
    assert len(found) == 1, step_id
    return found[0]


NAMES = re.compile(r"\b(?:github|vars|needs|inputs)\.[\w.-]+")


def evaluate(condition: str, values: dict) -> bool:
    """Evaluate a job's `if:` (==, !=, &&, ||, !, parentheses, startsWith, contains, format, cancelled) over VALUES.

    Missing values read as '' (an unset repository variable, a skipped job's output)."""
    body = condition.strip()
    body = body[3:-2].strip() if body.startswith("${{") else body
    unknown = sorted(n for n in set(NAMES.findall(body)) if n not in values and n.startswith("github."))
    assert not unknown, f"an `if:` reads a github value this test does not set: {unknown}"
    literals: list[str] = []

    def keep(m: re.Match) -> str:
        literals.append(m.group(1))
        return f"_lit[{len(literals) - 1}]"

    py = re.sub(r"'([^']*)'", keep, body)
    py = NAMES.sub(lambda m: f"_val[{m.group(0)!r}]", py)
    py = re.sub(r"\bstartsWith\(", "_starts(", py)
    py = re.sub(r"\bcontains\(", "_contains(", py)
    py = re.sub(r"\bformat\(", "_format(", py)
    py = py.replace("cancelled()", "False").replace("&&", " and ").replace("||", " or ")
    py = re.sub(r"!(?!=)", " not ", py)
    scope = {
        "_lit": literals,
        "_val": {n: values.get(n, "") for n in NAMES.findall(body)},
        "_starts": lambda a, b: str(a).lower().startswith(str(b).lower()),
        "_contains": lambda a, b: str(b).lower() in str(a).lower(),
        # format('{0}', vars.NAME) is how a switch reads unset as unset: a bare vars.NAME == '0' is true when NAME is
        # unset on GitHub (null coerces to 0), which this evaluator's '' does not show (test_ci_ios_fast_verdict.py
        # test_no_new_switch_reads_unset_as_zero refuses the bare form).
        "_format": lambda fmt, *args: re.sub(r"\{(\d+)\}", lambda m: str(args[int(m.group(1))]), fmt),
    }
    # GitHub compares a number with a string as numbers: github.run_attempt != 1.
    py = re.sub(r"(_val\['github\.run_attempt'\]) (==|!=) (\d+)", r"int(\1) \2 \3", py)
    scope["int"] = int
    return bool(eval(py, {"__builtins__": {}}, scope))  # noqa: S307 (the workflow's own `if:`)


def context(event: str, ref: str, repository: str = "manaflow-ai/cmux", attempt: int = 1,
            message: str = "fix: a thing", **extra: str) -> dict:
    return {"github.event_name": event, "github.ref": ref, "github.repository": repository,
            "github.run_attempt": attempt, "github.event.head_commit.message": message, **extra}


def gate_runs(condition: str, event: str, ref: str, repository: str = "manaflow-ai/cmux", **kw) -> bool:
    return evaluate(condition, context(event, ref, repository, **kw))


class SupersededGateTest(unittest.TestCase):
    def test_the_gate_runs_the_preflight_check_on_the_control_pool_without_secrets(self) -> None:
        all_jobs = jobs()
        gate, preflight = all_jobs["push-gate"], all_jobs["tree-preflight"]
        # The one Linux label (scripts/ci/one_linux_label.py), never GitHub-hosted for an own-branch push (its
        # queue waited hours on 2026-11-18).
        self.assertEqual(gate["runs-on"],
                         "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
                         "(github.event_name == 'workflow_dispatch' || github.ref == 'refs/heads/nightly-next' || "
                         "github.ref == 'refs/heads/feat-cmux-next' || github.ref == 'refs/heads/release-next' || startsWith(github.ref, 'refs/heads/rc/')) && 'cmux-need-xl' || github.event_name == "
                         "'pull_request' && github.event.pull_request.head.repo.full_name != github.repository && "
                         "'ubuntu-24.04' || vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}")
        self.assertNotIn("environment", gate, "the gate must hold no secret")
        self.assertEqual(gate.get("continue-on-error"), "true", "a failed gate must not fail the run")
        mine, theirs = step(gate, "stale"), step(preflight, "stale")
        self.assertIn(SCRIPT, mine["run"])
        # tree-preflight asks the gate's question (run to completion dropped its coalescing-window arguments).
        self.assertTrue(theirs["run"].startswith(mine["run"]), (mine["run"], theirs["run"]))
        # Same inputs, but tree-preflight's REST reads go out on a CI pool token first (the gate holds no secret).
        token_keys = {"GH_TOKEN", "GH_TOKEN_SPARES"}
        self.assertEqual({k: v for k, v in theirs["env"].items() if k in mine["env"] and k not in token_keys},
                         {k: v for k, v in mine["env"].items() if k not in token_keys})
        self.assertEqual(mine["env"]["GH_TOKEN"], "${{ github.token }}")
        self.assertEqual(theirs["env"]["GH_TOKEN"], "${{ env.CI_POOL_GH_TOKEN || github.token }}")
        self.assertTrue(theirs["env"]["GH_TOKEN_SPARES"].endswith("${{ github.token }}"))
        self.assertTrue(all("secrets." not in str(v) for v in mine["env"].values()))
        # The github.com checkout (a host-mirror serve may run first: .github/actions/mirror-checkout).
        checkout = next(s for s in gate["steps"] if str(s.get("uses", "")).startswith("actions/checkout@"))["with"]
        self.assertIn(SCRIPT, checkout["sparse-checkout"])
        self.assertEqual(gate["outputs"]["stale"], "${{ steps.stale.outputs.stale }}")

    def test_only_lane_branch_pushes_take_the_gate(self) -> None:
        condition = jobs()["push-gate"]["if"]
        for ref in TRUNK:
            with self.subTest(ref=ref):
                self.assertFalse(gate_runs(condition, "push", ref))
        for ref in LANES:
            with self.subTest(ref=ref):
                self.assertTrue(gate_runs(condition, "push", ref, message="x\n\nCmux-Daemon-Tests: run"))
                self.assertTrue(gate_runs(condition, "push", ref, attempt=2))
                self.assertFalse(gate_runs(condition, "workflow_dispatch", ref))
                self.assertFalse(gate_runs(condition, "push", ref, "someone-else/cmux"))

    def test_preflight_waits_for_the_gate_and_stops_only_on_stale(self) -> None:
        preflight = jobs()["tree-preflight"]
        needs = preflight["needs"]
        self.assertIn("push-gate", [needs] if isinstance(needs, str) else needs)
        condition = preflight["if"]
        self.assertIn("!cancelled()", condition, "a skipped gate (trunk, dispatch) must not skip preflight")
        self.assertIn("needs.push-gate.outputs.stale != 'true'", condition)
        self.assertNotIn("needs.push-gate.result", condition, "a failed gate must not skip preflight")

    def test_an_unasked_branch_push_takes_no_runner(self) -> None:
        all_jobs = jobs()
        gate, preflight = all_jobs["push-gate"]["if"], all_jobs["tree-preflight"]["if"]
        # The overlay job, while the workflow has one; a job that lays ci-stable itself takes no extra runner.
        overlay = all_jobs["ci-infra-overlay"]["with"]["enabled"] if "ci-infra-overlay" in all_jobs else None
        conditions = tuple(c for c in (overlay, gate, preflight) if c is not None)
        for ref in ("refs/heads/lane/fix-thing", "refs/heads/ios/x", "refs/heads/scratch/probe", "refs/heads/leo/y"):
            with self.subTest(ref=ref):
                for condition in conditions:
                    self.assertFalse(evaluate(condition, context("push", ref)))
                    # A deleted branch's push has no head commit.
                    self.assertFalse(evaluate(condition, context("push", ref, message="")))
                    for kw in ({"message": "x\n\nCmux-Daemon-Tests: run"}, {"attempt": 2},
                               {"vars.CMUX_TUI_BRANCH_ON_REQUEST": "0"}, {"vars.CMUX_TUI_UNASKED_PUSH_NO_RUNNER": "0"}):
                        with self.subTest(kw=kw):
                            self.assertTrue(evaluate(condition, context("push", ref, **kw)))
        # Integration heads keep the gate (branch inputs); trunk refs and dispatches keep the preflight.
        self.assertTrue(gate_runs(gate, "push", "refs/heads/feat-cmux-next-cloud-dev-stack"))
        for ref in ("refs/heads/main", "refs/heads/feat-cmux-next", "refs/heads/nightly-next",
                    "refs/heads/release-next", "refs/heads/next-batch/42", "refs/heads/rc/0.70",
                    "refs/heads/feat-cmux-next-cloud-dev-stack"):
            with self.subTest(ref=ref):
                if overlay is not None:
                    self.assertTrue(evaluate(overlay, context("push", ref)))
                self.assertTrue(evaluate(preflight, context("push", ref)))
        if overlay is not None:
            self.assertFalse(evaluate(overlay, context("push", "refs/heads/cmux-tui-pin-abc", attempt=2)))
            self.assertTrue(evaluate(overlay, context("workflow_dispatch", "refs/heads/lane/fix-thing")))
        self.assertTrue(evaluate(preflight, context("workflow_dispatch", "refs/heads/lane/fix-thing")))
        # A stale answer from the gate still stops the preflight.
        self.assertFalse(evaluate(preflight, context("push", "refs/heads/lane/x", attempt=2,
                                                     **{"needs.push-gate.outputs.stale": "true"})))

    def test_the_disabled_overlay_skips_both_fetch_jobs(self) -> None:
        overlay_yaml = WORKFLOW.with_name("ci-infra-overlay.yml").read_text(encoding="utf-8")
        fetch_jobs = yaml.load(overlay_yaml, Loader=yaml.BaseLoader)["jobs"]
        for name, event in (("fetch", "push"), ("fetch-public", "pull_request")):
            with self.subTest(name=name):
                condition = fetch_jobs[name]["if"]
                self.assertFalse(evaluate(condition, {"github.event_name": event, "inputs.enabled": False}))
                self.assertTrue(evaluate(condition, {"github.event_name": event, "inputs.enabled": True}))

    def test_no_other_job_starts_before_preflight(self) -> None:
        for name, job in jobs().items():
            # The overlay must be ready for the gate. keep-feat-channel can advance the channel to an
            # earlier run's tested tree while this run's publisher builds.
            if name in ("ci-infra-overlay", "push-gate", "tree-preflight", "reject-untrusted-pin-ref",
                        "keep-feat-channel"):
                continue
            with self.subTest(job=name):
                self.assertIn("needs", job, f"{name} would start beside the gate and take a runner")


if __name__ == "__main__":
    unittest.main()
