#!/usr/bin/env python3
"""Every workflow that a push or a pull request starts declares a concurrency group that can hold its runs back.

A push to feat-cmux-next or main lands about once a minute here, and a PR head moves as often as its lane pushes. A workflow with no
`concurrency:` starts one run per push and per PR event and keeps all of them, so its superseded runs sit beside the
newest on one runner pool and one App quota. NOW's ci-parallel detector (leo-workspace tools/ci_trace.py
detect_parallel, more than 4 runs of one workflow live on one branch) paged for this all day on 2026-11-25 (lane
ci-parallel-2200). The usual group is `${{ github.workflow }}-${{ github.event.pull_request.number || github.ref }}`
with `cancel-in-progress: true`: one run per PR or branch, the newest wins. A workflow whose every push must be judged
(a release, a seed) keys its push runs on the sha and does not cancel them; that is a
group too.

Checked: a workflow triggered by `push` to a shared branch (no branch filter, a glob, main or feat-cmux-next),
`pull_request` or `pull_request_target` has a workflow-level `concurrency:`, or one on at least one job. A
group keyed only on `github.run_id` is unique per run and holds nothing, so it does not count. Dispatch-, schedule-,
issue- and workflow_run-only workflows are out of scope: each of their runs is its own target (a dispatch's
run-name names its target: cmux-next-hot-verify.yml's names the PR and head), and the detector reads them that way.

ALLOW lists a workflow that knowingly runs without a group, with why. Keep it empty: add the group instead.
"""

from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

import yaml


_BaseLoader = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


class _Loader(_BaseLoader):
    """Leaves `on`, `yes`, `no` and `off` as the strings Actions reads, not booleans."""


_Loader.yaml_implicit_resolvers = {
    first: [(tag, pat) for tag, pat in resolvers if not (first in "yYnNoO" and tag == "tag:yaml.org,2002:bool")]
    for first, resolvers in _BaseLoader.yaml_implicit_resolvers.items()
}


def load_workflow(path: Path):
    return yaml.load(path.read_text(encoding="utf-8"), Loader=_Loader)

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
TRIGGERS = ("push", "pull_request", "pull_request_target")
RUN_ID_ONLY = re.compile(r"^[^$]*\$\{\{\s*github\.run_id\s*\}\}[^$]*$")
ALLOW: dict[str, str] = {
    # #81972 took its group out on purpose: cancel-in-progress left cancelled check runs on the head that the
    # bot-approve gate and the land queue read as reds, and a group without it still cancels a pending run.
    "private-names.yml": "a cancelled run reads as a red on the head; each event's run is a ~10 s check (#81972)",
}


SHARED = ("main", "feat-cmux-next")


def triggers(doc: dict) -> set[str]:
    """The workflow's events, with a push counted only when it can fire on a shared branch: no branch filter, a glob,
    or main or feat-cmux-next named (a smoke test on its own lane/ branch has one pusher)."""
    on = doc.get("on", doc.get(True))
    if isinstance(on, str):
        return {on}
    if isinstance(on, list):
        return {str(x) for x in on}
    out = {str(k) for k in (on or {})}
    push = (on or {}).get("push")
    branches = push.get("branches") if isinstance(push, dict) else None
    if "push" in out and isinstance(push, dict) and push.get("tags") and branches is None:
        out.discard("push")  # a tag-only push: a release, not a landing
    elif "push" in out and branches is not None and not any(b in SHARED or "*" in str(b) for b in branches):
        out.discard("push")
    return out


def holds(conc: object) -> bool:
    """Whether a concurrency value can hold a run back: any group not keyed only on the run id."""
    group = conc.get("group") if isinstance(conc, dict) else conc
    return bool(group) and not RUN_ID_ONLY.match(str(group).strip())


def findings(workflows: Path, allow: dict[str, str]) -> list[str]:
    out = []
    for path in sorted([*workflows.glob("*.yml"), *workflows.glob("*.yaml")]):
        doc = load_workflow(path)
        if not isinstance(doc, dict):
            continue
        hit = sorted(triggers(doc) & set(TRIGGERS))
        if not hit or path.name in allow:
            continue
        if holds(doc.get("concurrency")):
            continue
        jobs = [j for j in (doc.get("jobs") or {}).values() if isinstance(j, dict)]
        # cmux's release, repin, autofix and seed flows group their jobs, not the run, on purpose (a publish never
        # cancels; a cheap plan job runs free): a job-level group is a decision, so it counts.
        if any(holds(j.get("concurrency")) for j in jobs):
            continue
        out.append(f"{path.name}: runs on {', '.join(hit)} with no concurrency group: add\n"
                   "  concurrency:\n"
                   "    group: ${{ github.workflow }}-${{ github.event.pull_request.number || github.ref }}\n"
                   "    cancel-in-progress: true")
    names = {p.name for p in workflows.iterdir()}
    out += [f"{name}: listed in ALLOW but no such workflow" for name in allow if name not in names]
    return out


class WorkflowConcurrency(unittest.TestCase):
    def test_only_one_exact_promoted_revision_can_leave_the_shared_export_group(self):
        # A new dispatch replaces the previous pending one even with cancellation
        # disabled. Pin the entire selector so neither run IDs nor arbitrary values
        # can create a new concurrency group per roll.
        workflow = load_workflow(WORKFLOWS / "cloud-vm-image-qcow2.yml")
        concurrency = workflow["concurrency"]
        self.assertEqual(concurrency.get("queue", "single"), "single")
        self.assertIs(concurrency["cancel-in-progress"], False)
        self.assertEqual(" ".join(concurrency["group"].split()), (
            "cloud-vm-image-qcow2-${{ github.event_name }}${{ "
            "github.event_name == 'workflow_dispatch' && github.ref == 'refs/heads/feat-cmux-next' && "
            "vars.CLOUD_VM_QCOW2_RESERVED_REVISION == format('ci-{0}-{1}', inputs.run_id, inputs.run_attempt) "
            "&& '-reserved' || '' }}"
        ))

    def test_every_push_and_pr_workflow_has_a_group(self) -> None:
        self.assertTrue(list(WORKFLOWS.glob("*.yml")), "no workflow files found, so nothing is checked")
        found = findings(WORKFLOWS, ALLOW)
        self.assertEqual(found, [], "\n".join(found))

    def test_the_concurrency_check_loads_each_workflow_once(self) -> None:
        import tempfile
        from unittest.mock import patch

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            workflow = root / "fixture.yml"
            workflow.write_text(
                "on: [push, pull_request]\n"
                "concurrency: &group {group: shared, cancel-in-progress: true}\n"
                "jobs: {verify: {concurrency: *group}}\n",
                encoding="utf-8",
            )
            doc = load_workflow(workflow)
            self.assertEqual(doc["on"], ["push", "pull_request"])
            self.assertIs(doc["concurrency"], doc["jobs"]["verify"]["concurrency"])
            self.assertIs(doc["concurrency"]["cancel-in-progress"], True)
            # ALLOW names the real workflows, which the fixture dir does not hold: judge the fixture alone.
            with patch.object(sys.modules[__name__], "WORKFLOWS", root), patch.object(
                sys.modules[__name__], "ALLOW", {}
            ), patch.object(sys.modules[__name__], "load_workflow", wraps=load_workflow) as load:
                self.test_every_push_and_pr_workflow_has_a_group()
                load.assert_called_once_with(workflow)

    def test_every_allowed_workflow_says_why(self) -> None:
        for name, why in ALLOW.items():
            with self.subTest(workflow=name):
                self.assertGreater(len(why.split()), 5, "an allowed workflow names why it runs without a group")

    def test_the_check_catches_a_missing_and_a_run_id_group(self) -> None:
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            (d / "none.yml").write_text("on:\n  push:\n    branches: [main]\njobs:\n  a:\n    runs-on: x\n")
            (d / "runid.yml").write_text("on: pull_request\nconcurrency:\n  group: x-${{ github.run_id }}\n"
                                         "jobs:\n  a:\n    runs-on: x\n")
            (d / "ok.yml").write_text("on: [push, pull_request]\nconcurrency:\n"
                                      "  group: ${{ github.workflow }}-${{ github.ref }}\n"
                                      "  cancel-in-progress: true\njobs:\n  a:\n    runs-on: x\n")
            (d / "jobs.yml").write_text("on: pull_request_target\njobs:\n  a:\n    runs-on: x\n"
                                        "    concurrency: a-${{ github.ref }}\n")
            (d / "partial.yml").write_text("on: push\njobs:\n  a:\n    runs-on: x\n    concurrency: a\n"
                                           "  b:\n    runs-on: x\n")
            (d / "jobid.yml").write_text("on: push\njobs:\n  a:\n    runs-on: x\n"
                                         "    concurrency: a-${{ github.run_id }}\n")
            (d / "lane.yml").write_text("on:\n  push:\n    branches: [lane/x]\njobs:\n  a:\n    runs-on: x\n")
            (d / "dispatch.yml").write_text("on:\n  workflow_dispatch:\n  issues:\njobs:\n  a:\n    runs-on: x\n")
            found = findings(d, {"gone.yml": "stale entry"})
        self.assertEqual([f.split(":")[0] for f in found], ["jobid.yml", "none.yml", "runid.yml", "gone.yml"], found)


# backend.yml's promote-gates never waits in the production deploy queue, so a backlog of pushes cannot fill it.
#
# On 2026-12-15 promote-gates jobs 152859156593 and 152859156627 (runs 49618629817 and 49600251021) failed at
# 19:55:04Z with no runner and no step: GitHub cut them at admission. promote-gates shared
# `cmux-next-deploy-production` with promote-production, deploy-production and rollback-production, a `queue: max`
# group, and GitHub keeps at most 100 pending jobs in such a group and fails every one after. 96 feat-cmux-next
# backend runs were waiting on Linux runners then, and each one whose tests finished added a promote-gates job.
#
# promote-gates deploys nothing: it checks G1-G7 and the hold switch, and names a candidate. promote-production's
# "Recheck the hold and the lineage" step re-reads both right before it deploys, in the production group, so the
# gates need not run one at a time with a deploy. They run in their own group, one running and one pending per ref:
# a newer push replaces only the pending gates, and that push's gates pick the newest staging-proven commit. A
# dispatch (target=promote, maybe an exact candidate) keeps a group of its own, so a push never replaces it.
# The production deploy jobs keep their ordered `queue: max` group.
PRODUCTION_GROUP = "cmux-next-deploy-production"
PRODUCTION_JOBS = ("promote-production", "deploy-production", "rollback-production")


def backend_jobs() -> dict:
    return load_workflow(WORKFLOWS / "backend.yml")["jobs"]


class PromoteGatesQueue(unittest.TestCase):
    def test_promote_gates_is_not_in_the_production_queue(self):
        concurrency = backend_jobs()["promote-gates"].get("concurrency")
        self.assertIsInstance(concurrency, dict, "promote-gates keeps a group of its own, one pending job per ref")
        group = str(concurrency.get("group") or "")
        self.assertNotIn(PRODUCTION_GROUP, group,
                         "promote-gates deploys nothing; in the production queue: max group a backlog of pushes fills its "
                         "100 pending slots and GitHub fails every job after (jobs 152859156593, 152859156627)")
        self.assertNotEqual(concurrency.get("queue"), "max",
                            "a queue: max group holds 100 pending jobs and fails the rest at admission")

    def test_a_dispatch_never_shares_the_push_gates_group(self):
        group = str(backend_jobs()["promote-gates"]["concurrency"]["group"])
        self.assertIn("github.ref", group)
        self.assertIn("workflow_dispatch", group)
        self.assertIn("github.run_id", group)

    def test_production_deploy_jobs_keep_their_ordered_queue(self):
        all_jobs = backend_jobs()
        for name in PRODUCTION_JOBS:
            with self.subTest(job=name):
                concurrency = all_jobs[name]["concurrency"]
                self.assertTrue(str(concurrency["group"]).startswith(PRODUCTION_GROUP))
                self.assertEqual(concurrency.get("queue"), "max")
                self.assertIs(concurrency.get("cancel-in-progress"), False)

    def test_promote_production_rechecks_before_it_deploys(self):
        # The reason the gates may run beside a deploy: the deploying job re-reads the hold and lineage itself.
        steps = backend_jobs()["promote-production"]["steps"]
        names = [s.get("name") for s in steps]
        self.assertIn("Recheck the hold and the lineage", names)


if __name__ == "__main__":
    unittest.main(verbosity=2)
