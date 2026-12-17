#!/usr/bin/env python3
"""cmux-next-dev-daily.yml's "Sign cmux NEXT DEV" uses a direct runner request.

main's copy of this workflow (the one a dispatch on main runs) signs on Blacksmith Linux and never reaches an owned
Mac. This copy picked a drained owned Mac on the side lane's label (vars.CI_SIDE_LANE_RUNNER) first. Those minis run
pull request jobs as the same macOS user, so DEV signing secrets could reach a mini a pull request had run on, once
main took this copy. The routing picker and its skipped Blacksmith twin are deleted. The sign job requests macos-26
for external runs and cmux-mac for the internal fleet, with no API-backed runner selection in the workflow.
"""
from __future__ import annotations

import random
import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(Path(__file__).resolve().parent))
from fork_runner_routing import parse_expression  # noqa: E402
from test_nightly_trusted_routing import evaluate  # noqa: E402

import yaml  # noqa: E402

WORKFLOW = yaml.safe_load((ROOT / ".github/workflows/cmux-next-dev-daily.yml").read_text(encoding="utf-8"))
JOBS = WORKFLOW["jobs"]
SIGN_LABEL = re.compile(r"blacksmith-\d+vcpu-macos-\d+|cmux-mac")
REF = re.compile(r"\b(?:needs|vars|github|inputs)\.[A-Za-z0-9_.-]+")
SHARED = ("cmux-mac", "")


def sign_route() -> str:
    runs_on = str(JOBS["sign"]["runs-on"])
    runs_on = re.sub(r"github\.repository_owner != 'manaflow-ai' && '[^']*' \|\|", "", runs_on)
    return runs_on.strip().removeprefix("${{").removesuffix("}}").strip()


class DevDailySignIsEphemeral(unittest.TestCase):
    def test_the_picker_and_blacksmith_twin_are_deleted(self) -> None:
        self.assertNotIn("pick-sign-runner", JOBS)
        self.assertNotIn("sign-blacksmith", JOBS)

    def test_sign_reads_no_variable_and_no_owned_pick(self) -> None:
        route = sign_route()
        self.assertNotRegex(route, r"\bvars\.")
        self.assertNotIn("outputs.owned", route)

    def test_sign_resolves_to_a_direct_mac_label(self) -> None:
        route = sign_route()
        expression = parse_expression(route)
        rng = random.Random(20261105)
        for _ in range(500):
            context = {"github.repository_owner": "manaflow-ai", "github.run_attempt": rng.choice((1, 2, 3))}
            for ref in sorted(set(REF.findall(route))):  # sorted: seeded draws, stable across hash salts
                leaf = ref.rsplit(".", 1)[-1]
                context.setdefault(ref, rng.choice(SHARED))
            value = evaluate(expression, context)
            with self.subTest(context=context):
                self.assertIsInstance(value, str)
                self.assertTrue(SIGN_LABEL.fullmatch(value), value)


if __name__ == "__main__":
    unittest.main()
