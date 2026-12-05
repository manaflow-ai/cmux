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
   first attempt, skips push-gate and tree-preflight from the push event alone, so the run takes no runner.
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


NAMES = re.compile(r"\b(?:github|vars|needs)\.[\w.-]+")


def actions_equal(a: object, b: object) -> bool:
    """Actions' ==: two strings compare case-insensitively; values of two types compare as numbers."""
    if isinstance(a, str) and isinstance(b, str):
        return a.lower() == b.lower()

    def number(v: object) -> float:
        if v is None:
            return 0.0
        if isinstance(v, (int, float)):
            return float(v)
        try:
            return float(v.strip() or 0)
        except ValueError:
            return float("nan")

    return number(a) == number(b)


def evaluate(condition: str, values: dict) -> bool:
    """Evaluate a job's `if:` (==, !=, &&, ||, !, parentheses, startsWith, contains, format, cancelled) over VALUES.

    A needs name VALUES does not hold reads as '' (a skipped job's output). A vars name it does not hold reads as
    null, as Actions reads an unset repository variable, and == / != compare as Actions does: values of two types
    compare as numbers (null, '' and '0' are all 0), so a bare `vars.X == '0'` holds while X is unset
    (tests/test_ci_repo_variable_defaults.py rule 3)."""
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
        "_val": {n: values.get(n, None if n.startswith("vars.") else "") for n in NAMES.findall(body)},
        "_starts": lambda a, b: str("" if a is None else a).lower().startswith(str("" if b is None else b).lower()),
        "_contains": lambda a, b: str("" if b is None else b).lower() in str("" if a is None else a).lower(),
        "_format": lambda template, *args: template.format(*("" if a is None else a for a in args)),
        "_eq": actions_equal,
    }
    # GitHub compares a number with a string as numbers: github.run_attempt != 1.
    py = re.sub(r"(_val\['github\.run_attempt'\]) (==|!=) (\d+)", r"int(\1) \2 \3", py)
    scope["int"] = int
    operand = r"(_val\[[^\]]+\]|_lit\[\d+\]|_format\([^()]*\))"
    py = re.sub(operand + r"\s*==\s*" + operand, r"_eq(\1, \2)", py)
    py = re.sub(operand + r"\s*!=\s*" + operand, r"(not _eq(\1, \2))", py)
    # Every other ==/!= would compare with Python's rules, not Actions': fail loudly on a form this does not model.
    leftover = re.sub(r"int\(_val\['github\.run_attempt'\]\) (?:==|!=) \d+", "", py)
    assert not re.search(r"[=!]=", leftover), f"an `if:` compares a form this evaluator does not model: {body}"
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
                         "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || github.run_attempt == 1 && "
                         "(github.event_name == 'workflow_dispatch' || github.ref == 'refs/heads/nightly-next' || "
                         "github.ref == 'refs/heads/feat-cmux-next') && 'cmux-gcp-nightly-x64' || github.event_name == "
                         "'pull_request' && github.event.pull_request.head.repo.full_name != github.repository && "
                         "'ubuntu-24.04' || 'cmux-linux' }}")
        self.assertNotIn("environment", gate, "the gate must hold no secret")
        self.assertEqual(gate.get("continue-on-error"), "true", "a failed gate must not fail the run")
        mine, theirs = step(gate, "stale"), step(preflight, "stale")
        self.assertIn(SCRIPT, mine["run"])
        # tree-preflight's step adds the coalescing-window arguments (#51879); the gate asks the same question.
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
        """UNASKED_PUSH_NO_RUNNER: the gate's own on-request rule, read from the push event, skips both jobs."""
        all_jobs = jobs()
        gate, preflight = all_jobs["push-gate"]["if"], all_jobs["tree-preflight"]["if"]
        for ref in ("refs/heads/lane/fix-thing", "refs/heads/ios/x", "refs/heads/scratch/probe", "refs/heads/leo/y"):
            with self.subTest(ref=ref):
                self.assertFalse(gate_runs(gate, "push", ref))
                self.assertFalse(evaluate(preflight, context("push", ref)))
                # A deleted branch's push has no head commit.
                self.assertFalse(evaluate(preflight, context("push", ref, message="")))
                for kw in ({"message": "x\n\nCmux-Daemon-Tests: run"}, {"attempt": 2},
                           {"vars.CMUX_TUI_BRANCH_ON_REQUEST": "0"}, {"vars.CMUX_TUI_UNASKED_PUSH_NO_RUNNER": "0"}):
                    with self.subTest(kw=kw):
                        self.assertTrue(evaluate(gate, context("push", ref, **kw)))
                        self.assertTrue(evaluate(preflight, context("push", ref, **kw)))
        # Integration heads keep the gate (branch inputs); trunk refs and dispatches keep the preflight.
        self.assertTrue(gate_runs(gate, "push", "refs/heads/feat-cmux-next-cloud-dev-stack"))
        for ref in ("refs/heads/main", "refs/heads/feat-cmux-next", "refs/heads/nightly-next",
                    "refs/heads/release-next", "refs/heads/next-batch/42", "refs/heads/rc/0.70",
                    "refs/heads/feat-cmux-next-cloud-dev-stack"):
            with self.subTest(ref=ref):
                self.assertTrue(evaluate(preflight, context("push", ref)))
        self.assertTrue(evaluate(preflight, context("workflow_dispatch", "refs/heads/lane/fix-thing")))
        # A stale answer from the gate still stops the preflight.
        self.assertFalse(evaluate(preflight, context("push", "refs/heads/lane/x", attempt=2,
                                                     **{"needs.push-gate.outputs.stale": "true"})))

    def test_no_other_job_starts_before_preflight(self) -> None:
        for name, job in jobs().items():
            # supersede-feat-runs is a gate of the same kind for feat-cmux-next pushes: it runs beside the
            # preflight on the one-minute control pool and only cancels older never-started runs
            # (tests/test_cmux_tui_feat_latest_wins.py). coalesce (base-coalesce.yml) is the other upfront gate.
            # keep-feat-channel (#62425) is independent of coalesce on purpose: it advances the feat-cmux-next channel to
            # an earlier run's tested tree while this window's publisher still builds; its concurrency group keeps
            # one job running and one pending.
            if name in ("push-gate", "coalesce", "tree-preflight", "reject-untrusted-pin-ref", "supersede-feat-runs",
                        "keep-feat-channel"):
                continue
            with self.subTest(job=name):
                self.assertIn("needs", job, f"{name} would start beside the gate and take a runner")


if __name__ == "__main__":
    unittest.main()
