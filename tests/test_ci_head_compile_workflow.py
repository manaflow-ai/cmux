#!/usr/bin/env python3
"""cmux-next head compile report: a no-verdict run is cancelled even when github.token's hour is spent.

Run 48337126543 (2026-12-09) compiled its head green with no verdict; the report job's cancel used only
github.token, read "API rate limit exceeded for installation", and the job went red on a head that compiles.
The cancel now tries the CI pool's App tokens (each its own hour) before github.token, and still fails rather
than ending green when every token refuses, so an unverified head is never the next run's verified base.
"""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
try:
    import yaml
except ImportError:  # the repository's vendored copy
    sys.path.insert(0, str(ROOT / "scripts/ci/_vendor"))
    import yaml

WORKFLOW = ROOT / ".github/workflows/cmux-next-head-compile.yml"
NO_VERDICT_IF = (
    "${{ needs.compile-fleet.outputs.verdict != 'pass' && needs.compile-fleet.outputs.verdict != 'fail' }}"
)


def report_steps():
    doc = yaml.safe_load(WORKFLOW.read_text())
    return doc["jobs"]["report"]["steps"]


def step_named(steps, prefix):
    for index, step in enumerate(steps):
        if step.get("name", "").startswith(prefix):
            return index, step
    raise AssertionError(f"no report step named {prefix!r}")


def no_verdict_branch(script: str) -> str:
    start = script.index("No verdict ($VERDICT)")
    end = script.index(";;", start)
    return script[start:end]


class HeadCompileNoVerdictCancel(unittest.TestCase):
    def test_pool_tokens_are_minted_before_the_report_step(self):
        steps = report_steps()
        checkout_at, checkout = step_named(steps, "Check out the CI pool token helper")
        lay_at, lay = step_named(steps, "Lay ci-stable scripts/ci")
        mint_at, mint = step_named(steps, "Mint the CI pool's tokens")
        report_at, report = step_named(steps, "Open, update or close the head's compile issue")
        self.assertLess(checkout_at, lay_at)
        self.assertLess(lay_at, mint_at)
        self.assertLess(mint_at, report_at)
        for step in (checkout, lay):
            self.assertEqual(step.get("if"), NO_VERDICT_IF)
        for step in (checkout, lay, mint):
            # A mint that cannot run must not turn the report red by itself.
            self.assertIs(step.get("continue-on-error"), True)
        self.assertEqual(lay["id"], "ci_scripts")
        self.assertEqual(
            mint.get("if"),
            NO_VERDICT_IF[:-3] + " && steps.ci_scripts.outcome == 'success' }}",
        )
        # A missing overlay skips the optional helper, preserving the native token fallback.
        self.assertNotIn("if", report)
        self.assertIn("/scripts/ci/ci_pool_tokens.py", checkout["with"]["sparse-checkout"])
        self.assertIn("scripts/ci/ci_pool_tokens.py", mint["run"])
        self.assertEqual(mint["env"]["CI_POOL_PERMISSIONS"], '{"actions":"write"}')

    def test_cancel_tries_pool_tokens_before_github_token(self):
        _, report = step_named(report_steps(), "Open, update or close the head's compile issue")
        branch = no_verdict_branch(report["run"])
        loop = branch[branch.index("for t in"):]
        pool = loop.index("CI_POOL_GH_TOKEN:-")
        spares = loop.index("CI_POOL_GH_TOKEN_SPARES")
        fallback = loop.index('"$GH_TOKEN"')
        self.assertLess(pool, spares)
        self.assertLess(spares, fallback)
        self.assertIn('GH_TOKEN="$t" gh run cancel "$GITHUB_RUN_ID" && exit 0', loop)

    def test_every_token_refused_is_red_never_green(self):
        _, report = step_named(report_steps(), "Open, update or close the head's compile issue")
        branch = no_verdict_branch(report["run"])
        tail = branch[branch.index("done"):]
        self.assertIn("::error", tail)
        self.assertIn("exit 1", tail)


if __name__ == "__main__":
    unittest.main()
