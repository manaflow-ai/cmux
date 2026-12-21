"""A job step that runs a local action (`uses: ./.github/actions/NAME`) finds the action's files on disk under the
workspace: some step before it put them there, on every route the job can take. Otherwise the runner stops the job
with "Can't find 'action.yml' ... under .github/actions/NAME. Did you forget to run actions/checkout before running
your local action?".

That happened three ways (feat-cmux-next, 2026-12-13):
- a sparse checkout before the use lists other paths but not the action: the host-mirror route
  (`./.github/actions/mirror-checkout` with `sparse`) of cmux-tui-team-signed's publish-helper listed only scripts/ci
  while its actions/checkout fallback listed the action too (push runs 49163901893 and the one before it, after
  cmux#82191 moved the lay onto the action);
- every checkout before the use writes under another `path:` (the plan job checks its tools out under tools/ and
  source/, then runs ./.github/actions/ci-infra-lay from the workspace root);
- no checkout at all before the use.
A use that may fail is exempt: continue-on-error with a later step that reads its outcome (a fallback).
test_ci_infra_lay_checkout_sparse.py holds the first rule for the ci-infra lay alone; this holds all three for every
local action.

A provider is a step before the use that writes the action's tree: actions/checkout or mirror-checkout whose `path`
(default the workspace root) holds the action (`./tools/.github/actions/X` needs `path: tools`), or a run step that
names the action or its top directory (the "Bring the mirror-checkout action" bootstrap, a fleet-client fetch), or a
run step at the root whose name says it checks out (`env.SPARSE` is its sparse list). A provider with a sparse list must list
the action (or a parent of it), unless a later ungated provider that does is still before the use.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
CHECKOUT_NAME = re.compile(r"(?<![-\w])check ?out", re.I)


def _norm(p: str) -> str:
    p = str(p).strip()
    while p.startswith("./"):
        p = p[2:]
    return p.strip("/")


def _covers(spec: str, action: str) -> bool:  # action: relative to the checkout
    for line in str(spec).splitlines():
        p = _norm(line.strip().lstrip("/"))
        if not p or p.startswith("!") or p.startswith("#"):
            continue
        if p in ("*", "**") or p == action or action.startswith(p + "/") or p in (action + "/action.yml",
                                                                                  action + "/action.yaml"):
            return True
    return False


def _dest(given: dict) -> str:
    d = _norm(given.get("path") or ".")
    return "" if d in (".", "${{ github.workspace }}") else d


def _other_repo(given: dict) -> bool:
    repo = str(given.get("repository") or "").strip()
    return bool(repo) and repo not in ("${{ github.repository }}", "manaflow-ai/cmux")


def _under(action: str, dest: str) -> str | None:
    """The action's path inside a checkout written at dest, or None when the checkout does not hold it."""
    if not dest:
        return action
    return action[len(dest) + 1:] if action.startswith(dest + "/") else None


def _provider(step: dict, action: str) -> tuple[str | None] | None:
    """None when the step does not write the action's tree; else (its sparse list, or None for a whole tree),
    with the list relative to where the step writes."""
    uses = str(step.get("uses") or "")
    given = step.get("with") or {}
    if uses.startswith("actions/checkout@") or _norm(uses) == ".github/actions/mirror-checkout":
        if _other_repo(given):
            return None
        rel = _under(action, _dest(given))
        if rel is None:
            return None
        spec = given.get("sparse-checkout") if uses.startswith("actions/checkout@") else given.get("sparse")
        return ((spec, rel) if spec else None,)
    run = step.get("run")
    if run is None:
        return None
    run = str(run)
    top = action.split("/", 1)[0]
    if action in run or (top != ".github" and top in run):
        return (None,)
    if top == ".github" and CHECKOUT_NAME.search(str(step.get("name") or "")):
        spec = (step.get("env") or {}).get("SPARSE")
        return ((spec, action) if spec else None,)
    return None


def _has_fallback(step: dict, after: list[dict]) -> bool:
    """A continue-on-error use whose outcome a later step reads (`steps.ID.` in its `if`): a missing action only
    fails that step, and the later step does its work (nightly's publish-release-notes mirror-2 and its
    actions/checkout fallback)."""
    sid = str(step.get("id") or "")
    if not sid or str(step.get("continue-on-error") or "").strip().lower() != "true":
        return False
    return any(f"steps.{sid}." in str(s.get("if") or "") for s in after)


def missing_local_actions(workflows: dict[str, dict]) -> list[str]:
    bad = []
    for wf, doc in sorted(workflows.items()):
        for name, job in ((doc or {}).get("jobs") or {}).items():
            if not isinstance(job, dict):
                continue
            steps = [s for s in job.get("steps") or [] if isinstance(s, dict)]
            for i, step in enumerate(steps):
                uses = str(step.get("uses") or "")
                if not uses.startswith("./"):
                    continue
                action = _norm(uses)
                if _has_fallback(step, steps[i + 1:]):
                    continue
                label = f"{wf}: {name}: step {step.get('name') or step.get('id') or i} ({uses})"
                providers = []
                for before in steps[:i]:
                    got = _provider(before, action)
                    if got:
                        providers.append((before, got[0]))
                if not providers:
                    bad.append(f"{label}: no step before it puts {action} on disk")
                    continue
                ok = lambda sparse: sparse is None or _covers(*sparse)  # noqa: E731
                for j, (prov, sparse) in enumerate(providers):
                    if ok(sparse):
                        continue
                    # mirror-checkout's sparse mode only extracts its list: an earlier copy of the action stays.
                    # actions/checkout empties a directory that is not its repository, so a copy before it is gone.
                    if _norm(str(prov.get("uses") or "")) == ".github/actions/mirror-checkout" and any(
                            ok(s) for _, s in providers[:j]):
                        continue
                    later = [p for p, s in providers[j + 1:] if not p.get("if") and ok(s)]
                    if not later:
                        who = prov.get("name") or prov.get("id") or prov.get("uses")
                        bad.append(f"{label}: the sparse checkout '{who}' before it leaves {action} out")
    return bad


def _workflows() -> dict[str, dict]:
    return {p.name: yaml.load(p.read_text(), Loader=getattr(yaml, "CBaseLoader", yaml.BaseLoader))
            for p in sorted((ROOT / ".github/workflows").glob("*.y*ml"))}


class LocalActionOnDisk(unittest.TestCase):
    def test_every_local_action_is_on_disk_before_its_use(self) -> None:
        self.assertEqual(missing_local_actions(_workflows()), [])

    def test_a_mirror_sparse_set_without_the_action_is_caught(self) -> None:
        lay = ".github/actions/ci-infra-lay"
        job = {"steps": [
            {"name": "bring", "run": "git archive x -- .github/actions/mirror-checkout/action.yml | tar -x"},
            {"uses": "./.github/actions/mirror-checkout", "if": "a", "with": {"sparse": "scripts/ci\n"}},
            {"uses": "actions/checkout@abc", "if": "b", "with": {"sparse-checkout": "scripts/ci\n" + lay}},
            {"uses": "./" + lay},
        ]}
        self.assertEqual(len(missing_local_actions({"w.yml": {"jobs": {"j": job}}})), 1)
        job["steps"][1]["with"]["sparse"] += lay + "\n"
        self.assertEqual(missing_local_actions({"w.yml": {"jobs": {"j": job}}}), [])
        job["steps"][1]["with"]["sparse"] = ".github/actions/\n"
        self.assertEqual(missing_local_actions({"w.yml": {"jobs": {"j": job}}}), [])

    def test_a_checkout_under_another_path_is_caught(self) -> None:
        job = {"steps": [
            {"uses": "actions/checkout@abc", "with": {"path": "tools"}},
            {"uses": "./.github/actions/ci-infra-lay"},
        ]}
        self.assertEqual(len(missing_local_actions({"w.yml": {"jobs": {"j": job}}})), 1)
        job["steps"][1]["uses"] = "./tools/.github/actions/ci-infra-lay"
        self.assertEqual(missing_local_actions({"w.yml": {"jobs": {"j": job}}}), [])

    def test_no_checkout_is_caught_and_a_later_full_checkout_heals_a_sparse_one(self) -> None:
        use = {"uses": "./.github/actions/setup"}
        self.assertEqual(len(missing_local_actions({"w.yml": {"jobs": {"j": {"steps": [use]}}}})), 1)
        job = {"steps": [{"uses": "actions/checkout@abc", "with": {"sparse-checkout": "scripts"}},
                         {"uses": "actions/checkout@abc"}, use]}
        self.assertEqual(missing_local_actions({"w.yml": {"jobs": {"j": job}}}), [])

    def test_a_continue_on_error_use_with_a_read_fallback_passes(self) -> None:
        use = {"id": "m", "uses": "./.github/actions/mirror-checkout", "continue-on-error": "true"}
        fallback = {"if": "steps.m.outputs.served != 'true'", "uses": "actions/checkout@abc"}
        self.assertEqual(missing_local_actions({"w.yml": {"jobs": {"j": {"steps": [use, fallback]}}}}), [])
        self.assertEqual(len(missing_local_actions({"w.yml": {"jobs": {"j": {"steps": [use]}}}})), 1)
        use["continue-on-error"] = "false"
        self.assertEqual(len(missing_local_actions({"w.yml": {"jobs": {"j": {"steps": [use, fallback]}}}})), 1)

    def test_a_pool_mirror_run_checkout_counts_with_its_sparse_list(self) -> None:
        use = {"uses": "./.github/actions/ci-infra-lay"}
        pool = {"name": "Pool mirror: checkout the merge ref", "run": "git checkout x", "env": {"SPARSE": "scripts"}}
        self.assertEqual(len(missing_local_actions({"w.yml": {"jobs": {"j": {"steps": [pool, use]}}}})), 1)
        pool["env"]["SPARSE"] += "\n.github/actions/ci-infra-lay"
        self.assertEqual(missing_local_actions({"w.yml": {"jobs": {"j": {"steps": [pool, use]}}}}), [])


if __name__ == "__main__":
    unittest.main()
