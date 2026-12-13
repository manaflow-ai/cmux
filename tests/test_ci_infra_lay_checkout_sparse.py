"""(The sparse-list rule below moved to test_ci_local_action_on_disk.py, which holds it for every local action.)

A job that runs the ci-infra lay action (`uses: ./.github/actions/ci-infra-lay`, RFD 0284) checks the action out
first, in every sparse checkout before it: the host-mirror one (`./.github/actions/mirror-checkout` with `sparse`)
as well as the actions/checkout fallback (`sparse-checkout`). Only the fallback listed it after cmux#82176, so on a
host whose mirror served the checkout the lay step failed "Can't find 'action.yml' ... under
.github/actions/ci-infra-lay" (feat-cmux-next cmux-tui artifacts run 49098525601: tree-owner-wait,
adopt-commit-manifest, verify-cdn-publication)."""

from __future__ import annotations

import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
LAY = ".github/actions/ci-infra-lay"


def ungated_lays(workflows: dict[str, dict]) -> list[str]:
    """LAY_NEEDS_A_CHECKOUT (2026-12-13): a lay step after checkouts that are ALL gated runs with no action on disk
    when none of them ran, unless it carries the gate too. cmux-tui-artifacts' tree-owner-wait checked out only for an
    owner (owner_run_id != ''), laid always, and failed "Can't find 'action.yml'" with no owner (run 49117885839)."""
    bad = []
    for wf, doc in sorted(workflows.items()):
        for name, job in ((doc or {}).get("jobs") or {}).items():
            steps = [s for s in (job or {}).get("steps") or [] if isinstance(s, dict)]
            checkouts = []
            for step in steps:
                uses = str(step.get("uses", ""))
                if uses == "./" + LAY:
                    gates = [str(c.get("if") or "") for c in checkouts]
                    if checkouts and all(gates):
                        shared = [g for g in _conjuncts(gates[0]) if all(g in _conjuncts(o) for o in gates[1:])]
                        own = _conjuncts(str(step.get("if") or ""))
                        if shared and not any(g in own for g in shared):
                            bad.append(f"{wf}: {name}: step {step.get('name') or uses}")
                    break
                if uses == "./.github/actions/mirror-checkout" or uses.startswith("actions/checkout@"):
                    checkouts.append(step)
    return bad


def _conjuncts(expr: str) -> list[str]:
    """The top-level terms of an `a && (b)` gate: `!(a && b)` stays one term, so complementary gates share none."""
    expr = expr.strip()
    if expr.startswith("${{") and expr.endswith("}}"):
        expr = expr[3:-2].strip()
    terms, depth, cur = [], 0, ""
    i = 0
    while i < len(expr):
        c = expr[i]
        depth += (c == "(") - (c == ")")
        if depth == 0 and expr.startswith("&&", i):
            terms.append(cur)
            cur, i = "", i + 2
            continue
        cur += c
        i += 1
    terms.append(cur)
    out = []
    for t in (t.strip() for t in terms):
        while t.startswith("(") and t.endswith(")") and _wraps(t):
            t = t[1:-1].strip()
        if t:
            out.append(t)
    return out


def _wraps(t: str) -> bool:
    """Whether the first ( of t closes at its last character."""
    depth = 0
    for i, c in enumerate(t):
        depth += (c == "(") - (c == ")")
        if depth == 0:
            return i == len(t) - 1
    return False


class CiInfraLayCheckoutSparse(unittest.TestCase):
    def test_a_lay_after_gated_checkouts_carries_their_gate(self) -> None:
        workflows = {p.name: yaml.load(p.read_text(), Loader=yaml.BaseLoader)
                     for p in sorted((ROOT / ".github/workflows").glob("*.yml"))}
        self.assertEqual(ungated_lays(workflows), [])
        gate = "needs.p.outputs.owner_run_id != ''"
        job = {"steps": [
            {"uses": "./.github/actions/mirror-checkout", "if": f"steps.m.outputs.ready == 'true' && ({gate})"},
            {"uses": "actions/checkout@abc", "if": f"steps.m.outputs.served != 'true' && ({gate})"},
            {"uses": "./" + LAY},
        ]}
        self.assertEqual(len(ungated_lays({"w.yml": {"jobs": {"j": job}}})), 1)
        job["steps"][2]["if"] = gate
        self.assertEqual(ungated_lays({"w.yml": {"jobs": {"j": job}}}), [])
        cond = "vars.X != 0 && (startsWith(runner.name, b) || runner.environment == h)"
        pair = {"steps": [{"uses": "actions/checkout@abc", "if": cond},
                          {"uses": "actions/checkout@abc", "if": f"!({cond})"}, {"uses": "./" + LAY}]}
        self.assertEqual(ungated_lays({"w.yml": {"jobs": {"j": pair}}}), [])  # complementary gates: one always runs
        del job["steps"][1]["if"]  # an ungated fallback checkout always runs
        del job["steps"][2]["if"]
        self.assertEqual(ungated_lays({"w.yml": {"jobs": {"j": job}}}), [])


if __name__ == "__main__":
    unittest.main()
