#!/usr/bin/env python3
"""Every runs-on keeps Leo's order: our own servers, then Namespace, then Blacksmith.

Leo: "DO NOT ... PUT NAMESPACE ABOVE OUR OWN DEDICATED SERVERS", and the order he settled is our servers first, then
Namespace, then Blacksmith. A runs-on therefore fails here when it:
- names a Blacksmith label literally (`'blacksmith-...'`): a default route straight to the last rung; or
- reads a Blacksmith Linux pool (`fromJSON(vars.RUNNER_POOLS).linux_N`, whose live values are Blacksmith sizes) with no
  Namespace label ahead of it in the expression: Blacksmith above Namespace.

Blacksmith stays reachable as the last rung through the overflow switch (vars.CI_OVERFLOW_LINUX), an operator's
variable, which this guard does not read. A list of labels a variable may hold (`contains(fromJSON('[...]'),
vars.X)`) is a check of the variable, not a route, and is not read either.

It caught, on 2026-12-08: cmux-tui-artifacts.yml publish and machine-vault-e2e.yml machine_join (Blacksmith literals),
cmux-next.yml same-tree-refill and language-boundaries.yml (a Blacksmith pool or literal with no Namespace ahead), and
cmux#76783's Docker tail `vars.CI_DOCKER_LINUX || fromJSON(vars.RUNNER_POOLS).linux_4` (the cases below).
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"

BLACKSMITH_LITERAL = re.compile(r"'blacksmith-[^']*'")
BLACKSMITH_POOL = re.compile(r"fromJSON\(vars\.RUNNER_POOLS\)\.linux_\d+")
NAMESPACE_LABEL = re.compile(r"'nscloud-[^']*'")
ALLOW_LIST = re.compile(r"contains\(fromJSON\('\[[^\]]*\]'\),\s*vars\.[A-Z0-9_]+\)")
# A re-run (attempt 2 and later) may go to the vendor gate at once (cmux#78052): the first placement stays on our
# servers, and a re-run that waits on a held label costs wall time, which is worth more than the runner it saves.
RERUN_RUNG = re.compile(r"github\.run_attempt\s*>\s*1\s*&&\s*\(vars\.CI_GATE_LINUX\s*\|\|\s*"
                        r"fromJSON\(vars\.RUNNER_POOLS\)\.linux_\d+\)")

# .github/language-boundaries.toml: a PR that changes this workflow fails unless Leo labels it (leo-approved-port), as
# check_no_hosted_runs_on.py and check_runs_on_pools.py say. Its Blacksmith literal moves behind our gate VM and
# Namespace in its own PR, for Leo; that PR drops this entry.
LEOS_TO_CHANGE = {("language-boundaries.yml", "language-boundaries"): "language-boundaries.yml is Leo's to change"}


def runs_on_values() -> list[tuple[str, str, str]]:
    found = []
    for path in sorted(WORKFLOWS.glob("*.y*ml")):
        workflow = yaml.safe_load(path.read_text(encoding="utf-8")) or {}
        for name, job in (workflow.get("jobs") or {}).items():
            if not isinstance(job, dict):
                continue
            runs_on = job.get("runs-on")
            values = runs_on if isinstance(runs_on, list) else [runs_on]
            for value in values:
                if isinstance(value, str):
                    found.append((path.name, name, value))
    return found


def order_breaks(runs_on: str) -> list[str]:
    """What in `runs-on` puts Blacksmith ahead of our servers or Namespace."""
    route = RERUN_RUNG.sub("", ALLOW_LIST.sub("", runs_on))
    broken = [f"Blacksmith literal {m.group(0)}" for m in BLACKSMITH_LITERAL.finditer(route)]
    first_namespace = NAMESPACE_LABEL.search(route)
    for pool in BLACKSMITH_POOL.finditer(route):
        if first_namespace is None or first_namespace.start() > pool.start():
            broken.append(f"Blacksmith pool {pool.group(0)} with no Namespace label ahead of it")
    return broken


class RunsOnRoutingOrderTests(unittest.TestCase):
    def test_scan_is_not_vacuous(self) -> None:
        values = runs_on_values()
        self.assertGreater(len(values), 200)
        self.assertTrue(any(NAMESPACE_LABEL.search(v) for _, _, v in values))

    def test_no_runs_on_puts_blacksmith_ahead(self) -> None:
        broken = [f"{wf}:{job}: {why}" for wf, job, value in runs_on_values() if (wf, job) not in LEOS_TO_CHANGE
                  for why in order_breaks(value)]
        self.assertEqual(broken, [], "Leo's order is our servers, then Namespace, then Blacksmith (Blacksmith only "
                                     "through the CI_OVERFLOW_LINUX switch)")

    def test_the_shapes_it_caught(self) -> None:
        fork = "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
        caught = [
            fork + "'blacksmith-8vcpu-ubuntu-2404' }}",
            fork + "'blacksmith-16vcpu-ubuntu-2404' }}",
            fork + "fromJSON(vars.RUNNER_POOLS).linux_4 }}",
            fork + "vars.CI_OVERFLOW_LINUX || vars.CI_DOCKER_LINUX || fromJSON(vars.RUNNER_POOLS).linux_4 }}",
            fork + "fromJSON(vars.RUNNER_POOLS).linux_8 || 'nscloud-ubuntu-24.04-amd64-8x16' }}",
            fork + "contains(fromJSON('[\"ubuntu-24.04\"]'), vars.CI_TRUSTED_RUNNER) && vars.CI_TRUSTED_RUNNER || "
                   "'blacksmith-4vcpu-ubuntu-2404' }}",
        ]
        for value in caught:
            self.assertTrue(order_breaks(value), value)
        kept = [
            fork + "vars.CI_OVERFLOW_LINUX || github.run_attempt == 1 && fromJSON('[\"cmux-linux\",\"cmux-has-docker\"]')"
                   " || 'nscloud-ubuntu-24.04-amd64-4x16' }}",
            fork + "github.run_attempt == 1 && 'cmux-need-secret' || 'nscloud-ubuntu-24.04-amd64-4x16' }}",
            fork + "contains(fromJSON('[\"ubuntu-24.04\",\"blacksmith-4vcpu-ubuntu-2404\"]'), vars.CI_TRUSTED_RUNNER) && "
                   "vars.CI_TRUSTED_RUNNER || github.run_attempt == 1 && 'cmux-need-gate' || "
                   "'nscloud-ubuntu-24.04-amd64-2x4' }}",
            fork + "'nscloud-ubuntu-24.04-amd64-16x32' || fromJSON(vars.RUNNER_POOLS).linux_16 }}",
            fork + "github.run_attempt > 1 && (vars.CI_GATE_LINUX || fromJSON(vars.RUNNER_POOLS).linux_4) || "
                   "'cmux-lane-host-linux' }}",
        ]
        # The rung is for a re-run only: the same pool read on attempt 1 is Blacksmith ahead of our servers.
        self.assertTrue(order_breaks(fork + "github.run_attempt == 1 && fromJSON(vars.RUNNER_POOLS).linux_4 || "
                                            "'cmux-lane-host-linux' }}"))
        for value in kept:
            self.assertEqual(order_breaks(value), [], value)


if __name__ == "__main__":
    unittest.main()
