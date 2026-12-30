#!/usr/bin/env python3
"""An RC Intel dry run publishes nothing, and an rc_dry=intel build never moves a production channel.

rc-intel-dry-run.yml dispatches cmux-tui-artifacts.yml on feat-cmux-next with rc_dry=intel and only
chains the nightly RC compile when that run concludes success. The channel jobs run on any
feat-cmux-next dispatch and share a concurrency group with push runs, so a dry run that reached them
both repointed the live channel and got cancelled, and the cancelled run never chained the compile.

rc_dry=intel alone still publishes the commit's universal client: a release prepare fetches it from there. The daily
dry run adds no_publish=true. Until 2026-12-25 it did not: run 51724684039 wrote x86_64 files and
manifest-universal.json beside two real publishers of the same commit. PublishesNothing evaluates every job's `if:`
for a dry run and names each job that can run and holds a key or a permission that is not known to be harmless, so a
publishing job added later fails here until it carries the condition.
"""
from __future__ import annotations

import json
import re
import sys
import unittest
from pathlib import Path

import yaml

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_nightly_rc_dry_publishes_nothing import Evaluator, STATUS_FN, U, strip_expr, truthy  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-tui-artifacts.yml"
DRY = "inputs.rc_dry != 'intel'"

CHANNEL_JOBS = (
    "request-team-signed-tree",
    "keep-feat-channel",
    "point-feat-channel",
    "point-windows-channel",
    "point-mac-live-channel",
)
CHANNEL_STEPS = {
    "publish-tree-tested": (
        "Point the feat-cmux-next channel at this tree",
        "OpenSSL with ML-DSA-87 (signed update envelopes)",
    ),
}


class TestRcIntelDryRunTouchesNoChannel(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.jobs = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]

    def test_channel_jobs_skip_the_dry_run(self) -> None:
        for name in CHANNEL_JOBS:
            with self.subTest(job=name):
                self.assertIn(DRY, self.jobs[name]["if"])

    def test_channel_steps_skip_the_dry_run(self) -> None:
        for job, steps in CHANNEL_STEPS.items():
            by_name = {s.get("name"): s for s in self.jobs[job]["steps"]}
            for step in steps:
                with self.subTest(job=job, step=step):
                    self.assertIn(DRY, by_name[step]["if"])

    def test_every_job_that_points_a_feat_channel_on_dispatch_skips_the_dry_run(self) -> None:
        # A new channel job added later must also stay out of the dry run.
        for name, job in self.jobs.items():
            cond = str(job.get("if", ""))
            if "concurrency" not in job or "cmux-tui-point" not in str(job["concurrency"]) and "cmux-tui-keep" not in str(job["concurrency"]):
                continue
            if "github.event_name == 'push' &&" in cond and "workflow_dispatch" not in cond:
                continue  # push-only: a dispatch never reaches it
            with self.subTest(job=name):
                self.assertIn(DRY, cond)


# Keys that read, route or cache. Every other secret counts as a publishing key until it is named here.
HARMLESS_SECRETS = re.compile(r"(CI_POOL_TOKEN_\d+|CI_READ_POOL_TOKEN_\d+|CMUX_CI_POOL_KEYS|GLAEDA_ROUTE_APP_KEY|"
                              r"CI_CACHE_R2_(ACCESS_KEY_ID|ACCOUNT_ID|SECRET_ACCESS_KEY)|CMUX_BOT_APP_KEY|GITHUB_TOKEN)")
HARMLESS_ENVIRONMENTS = ("", "ci-routing-agent", "next-cache-writer")
# actions: write starts or re-runs other runs, and some of those publish.
WRITING_PERMISSIONS = ("actions", "contents", "deployments", "packages", "pages")
OWN_RUN_ONLY = ("drop-build-artifacts",)  # deletes this run's own artifacts


def publishing_reasons(job: dict) -> list[str]:
    """Why JOB could publish: its secrets, environment, and write permissions (the job token's and a minted token's)."""
    text = json.dumps(job, default=str)
    why = [f"secrets.{s}" for s in sorted(set(re.findall(r"secrets(?:\.|\[')([A-Za-z0-9_]+)", text)))
           if not HARMLESS_SECRETS.fullmatch(s)]
    if job.get("secrets") == "inherit":
        why.append("secrets: inherit")
    env = job.get("environment") or ""
    env = env.get("name", "") if isinstance(env, dict) else env
    names = re.findall(r"&& '([^']*)'|\|\| '([^']*)'", env) if "${{" in env else [(env, "")]
    why += [f"environment {a or b}" for a, b in names if (a or b) not in HARMLESS_ENVIRONMENTS]
    perms = job.get("permissions") or {}
    if isinstance(perms, str):
        why += [f"permissions: {perms}"] if "write" in perms else []
    else:
        why += [f"{p}: write" for p in WRITING_PERMISSIONS if perms.get(p) == "write"]
    for step in job.get("steps") or []:
        why += [f"{k}: write" for k, v in (step.get("with") or {}).items() if k.startswith("permission-") and v == "write"]
    return why


def running_jobs(jobs: dict, ref: str, event: str, inputs: dict) -> list[str]:
    """The jobs that can run: every value not given here is unknown, and an unknown `if:` counts as running."""
    off: set[str] = set()

    def lookup(path: str):
        parts = path.split(".")
        if parts[0] == "github":
            return {"ref": ref, "ref_name": ref[len("refs/heads/"):], "event_name": event,
                    "repository": "manaflow-ai/cmux", "repository_owner": "manaflow-ai"}.get(".".join(parts[1:]), U)
        if parts[0] == "inputs":
            return "" if event != "workflow_dispatch" else inputs.get(parts[1], U)
        if parts[0] == "needs" and parts[1] in off:
            return "skipped" if parts[2] == "result" else ""
        return U

    while True:
        found = set()
        for name, job in jobs.items():
            cond = job.get("if")
            needs = [job["needs"]] if isinstance(job.get("needs"), str) else job.get("needs") or []
            value = True if cond is None else Evaluator(lookup).evaluate(strip_expr(cond))
            if truthy(value) is False or not STATUS_FN.search(str(cond)) and any(n in off for n in needs):
                found.add(name)
        if found == off:
            return [name for name in jobs if name not in off]
        off = found


class PublishesNothing(unittest.TestCase):
    RUNS = (
        ("the daily dry run", "refs/heads/feat-cmux-next", "workflow_dispatch", {"rc_dry": "intel", "no_publish": True}),
        ("no_publish alone", "refs/heads/feat-cmux-next", "workflow_dispatch", {"rc_dry": "", "no_publish": True}),
        ("no_publish on main", "refs/heads/main", "workflow_dispatch", {"rc_dry": "", "no_publish": True}),
        ("an rc-dry/ dispatch", "refs/heads/rc-dry/intel-check", "workflow_dispatch", {"rc_dry": "", "no_publish": False}),
        ("an rc-dry/ push", "refs/heads/rc-dry/intel-check", "push", {}),
    )

    @classmethod
    def setUpClass(cls) -> None:
        cls.jobs = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]

    def leaks(self, jobs: dict, ref: str, event: str, inputs: dict) -> dict[str, list[str]]:
        found = {name: publishing_reasons(jobs[name]) for name in running_jobs(jobs, ref, event, inputs)
                 if name not in OWN_RUN_ONLY}
        return {name: why for name, why in found.items() if why}

    def test_no_job_with_a_publishing_key_can_run(self) -> None:
        for what, ref, event, inputs in self.RUNS:
            with self.subTest(run=what):
                self.assertEqual(self.leaks(self.jobs, ref, event, inputs), {},
                                 "these jobs can run in a dry run and publish; add `!inputs.no_publish && "
                                 "!startsWith(github.ref, 'refs/heads/rc-dry/')` to their if")

    def test_a_publishing_job_added_without_the_condition_is_named(self) -> None:
        new = {"steps": [{"run": "upload", "env": {"KEY": "${{ secrets.SOME_NEW_KEY }}"}}]}
        _, ref, event, inputs = self.RUNS[0]
        self.assertEqual(self.leaks({**self.jobs, "later": new}, ref, event, inputs), {"later": ["secrets.SOME_NEW_KEY"]})

    def test_the_dry_run_still_builds_both_mac_slices(self) -> None:
        _, ref, event, inputs = self.RUNS[0]
        self.assertLessEqual({"tree-preflight", "build", "build-linux"}, set(running_jobs(self.jobs, ref, event, inputs)))

    def test_the_dry_nightly_asks_nobody_to_publish(self) -> None:
        # nightly.yml's prefetch and bundle steps otherwise dispatch a publishing rc_dry=intel run themselves.
        jobs = yaml.safe_load((ROOT / ".github/workflows/nightly.yml").read_text(encoding="utf-8"))["jobs"]
        value = strip_expr(jobs["build-nightly-app"]["env"]["CMUX_TUI_TREE_NO_REQUEST"])
        for dry in ("true", "false"):  # request-tree-publish.sh stops at "true"
            self.assertEqual(Evaluator({"needs.decide.outputs.rc_dry_run": dry}.__getitem__).evaluate(value), dry)

    def test_a_release_prepare_still_publishes(self) -> None:
        # request-tree-publish.sh and cmux_release.py dispatch rc_dry=intel for the client a release bundles.
        running = running_jobs(self.jobs, "refs/heads/feat-cmux-next", "workflow_dispatch",
                               {"rc_dry": "intel", "no_publish": False})
        self.assertLessEqual({"publish", "publish-tree"}, set(running))


if __name__ == "__main__":
    unittest.main()
