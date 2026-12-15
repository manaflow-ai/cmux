"""A job that runs ci-infra-lay or ci-infra-stable (RFD 0284) checks the action out
first, in every sparse checkout of the workspace: the host-mirror one (`./.github/actions/mirror-checkout` with `sparse`)
as well as the actions/checkout fallback (`sparse-checkout`). Only the fallback listed it after cmux#82176, so on a
host whose mirror served the checkout the lay step failed "Can't find 'action.yml' ... under
.github/actions/ci-infra-lay" (feat-cmux-next cmux-tui artifacts run 49098525601: tree-owner-wait,
adopt-commit-manifest, verify-cdn-publication)."""

from __future__ import annotations

import posixpath
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
LAY = ".github/actions/ci-infra-lay"
STABLE = ".github/actions/ci-infra-stable"


def workspace_checkout(step: dict) -> bool:
    uses = str(step.get("uses", ""))
    path = str((step.get("with") or {}).get("path") or ".")
    return (uses == "./.github/actions/mirror-checkout" or uses.startswith("actions/checkout@")) and (
        posixpath.normpath(path) == "." or "${{" in path
    )


def _covers(spec: str, action: str) -> bool:
    for line in spec.splitlines():
        p = line.strip().lstrip("/").rstrip("/")
        if not p or p.startswith("!"):
            continue
        if p in ("*", "**") or p == action or action.startswith(p + "/"):
            return True
    return False


def missing_lay_paths(workflows: dict[str, dict], action: str) -> list[str]:
    bad = []
    for wf, doc in sorted(workflows.items()):
        for name, job in ((doc or {}).get("jobs") or {}).items():
            steps = [s for s in (job or {}).get("steps") or [] if isinstance(s, dict)]
            if not any(s.get("uses") == "./" + action for s in steps):
                continue
            for i, step in enumerate(steps):
                uses, given = step.get("uses", ""), step.get("with") or {}
                if uses == "./" + action:
                    break
                if not workspace_checkout(step):
                    continue
                if str(given.get("path") or ".").strip("./"):
                    continue
                spec = None
                if uses == "./.github/actions/mirror-checkout":
                    spec = given.get("sparse")
                elif uses.startswith("actions/checkout@"):
                    spec = given.get("sparse-checkout")
                if spec and not _covers(spec, action):
                    bad.append(f"{wf}: {name}: step {step.get('name') or step.get('id') or i} ({uses.split('@')[0]})")
    return bad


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
                        on_disk = any(g.startswith("hashFiles(") and g.endswith("!= ''") for g in own)
                        if shared and not on_disk and not any(g in own for g in shared):
                            bad.append(f"{wf}: {name}: step {step.get('name') or uses}")
                    break
                if _is_checkout(step):
                    checkouts.append(step)
    return bad


def _is_checkout(step: dict) -> bool:
    """A checkout action, or a pool VM's run step that checks out from the host git mirror."""
    uses = str(step.get("uses", ""))
    if uses == "./.github/actions/mirror-checkout" or uses.startswith("actions/checkout@"):
        path = str((step.get("with") or {}).get("path") or ".")
        return posixpath.normpath(path) == "." or "${{" in path
    return str(step.get("name") or "").startswith("Pool mirror:") and "/var/lib/cmux-git/" in str(step.get("run") or "")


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
            inner = _conjuncts(t) if "&&" in t and t != expr else [t]
            out.extend(inner if len(inner) > 1 else [t])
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
        job["steps"].insert(2, {"uses": "actions/checkout@abc", "with": {"path": "built"}})
        self.assertEqual(len(ungated_lays({"w.yml": {"jobs": {"j": job}}})), 1)
        job["steps"].pop(2)
        job["steps"][2]["if"] = gate
        self.assertEqual(ungated_lays({"w.yml": {"jobs": {"j": job}}}), [])
        cond = "vars.X != 0 && (startsWith(runner.name, b) || runner.environment == h)"
        pair = {"steps": [{"uses": "actions/checkout@abc", "if": cond},
                          {"uses": "actions/checkout@abc", "if": f"!({cond})"}, {"uses": "./" + LAY}]}
        self.assertEqual(ungated_lays({"w.yml": {"jobs": {"j": pair}}}), [])  # complementary gates: one always runs
        mirror = {"steps": [
            {"uses": "actions/checkout@abc", "if": "!startsWith(runner.name, 'pool-')"},
            {"name": "Pool mirror: checkout", "run": "git -C /var/lib/cmux-git/cmux.git ...",
             "if": "startsWith(runner.name, 'pool-')"},
            {"uses": "./" + LAY}]}
        self.assertEqual(ungated_lays({"w.yml": {"jobs": {"j": mirror}}}), [])
        mirror["steps"][1]["name"] = "checkout"
        self.assertEqual(len(ungated_lays({"w.yml": {"jobs": {"j": mirror}}})), 1)
        nested = {"steps": [{"uses": "actions/checkout@abc", "if": "a"},
                            {"uses": "./" + LAY, "if": "(a && b) && c"}]}
        self.assertEqual(ungated_lays({"w.yml": {"jobs": {"j": nested}}}), [])
        nested["steps"][1]["if"] = "(z && b) && c"
        self.assertEqual(len(ungated_lays({"w.yml": {"jobs": {"j": nested}}})), 1)
        nested["steps"][1]["if"] = "hashFiles('scripts/ci/x.sh') != ''"
        self.assertEqual(ungated_lays({"w.yml": {"jobs": {"j": nested}}}), [])
        del job["steps"][1]["if"]  # an ungated fallback checkout always runs
        del job["steps"][2]["if"]
        self.assertEqual(ungated_lays({"w.yml": {"jobs": {"j": job}}}), [])


    def test_every_sparse_checkout_before_the_lay_carries_the_action(self) -> None:
        workflows = {p.name: yaml.load(p.read_text(), Loader=yaml.BaseLoader)
                     for p in sorted((ROOT / ".github/workflows").glob("*.yml"))}
        for action in (LAY, STABLE):
            with self.subTest(action=action):
                self.assertEqual(missing_lay_paths(workflows, action), [])

    def test_a_mirror_sparse_set_without_the_action_is_caught(self) -> None:
        for action in (LAY, STABLE):
            with self.subTest(action=action):
                job = {"steps": [
                    {"uses": "./.github/actions/mirror-checkout", "with": {"sparse": "scripts/ci/x.py\n"}},
                    {"uses": "actions/checkout@abc", "with": {"sparse-checkout": "scripts/ci/x.py\n" + action + "\n"}},
                    {"uses": "./" + action},
                ]}
                workflows = {"w.yml": {"jobs": {"j": job}}}
                self.assertEqual(len(missing_lay_paths(workflows, action)), 1)
                job["steps"][0]["with"]["sparse"] += action + "\n"
                self.assertEqual(missing_lay_paths(workflows, action), [])
                job["steps"][0]["with"]["sparse"] = ".github/actions/\n"
                self.assertEqual(missing_lay_paths(workflows, action), [])
                job["steps"].insert(2, {"uses": "actions/checkout@abc",
                                        "with": {"path": "built", "sparse-checkout": "project.yml"}})
                self.assertEqual(missing_lay_paths(workflows, action), [])


if __name__ == "__main__":
    unittest.main()
