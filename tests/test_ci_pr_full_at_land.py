#!/usr/bin/env python3
"""pr-pipeline.yml's heavy jobs and CI_PR_FULL_AT_LAND: the one-shot land rule, read off the workflow's own `if:`.

Leo, 2026-11-29: "minimal wall time + minimal resource usage + maximum signal for ci". With `ready-to-land` on a PR
into feat-cmux-next, every later push (update-branch, a base merge, a mid-lane fix) ran linux, web-browser,
ios-runner, ios and mac again. CI_PR_LINUX_AT_LAND=1 already made linux run only on the `labeled` event that adds the
label; CI_PR_FULL_AT_LAND=1 does it for the whole heavy set. Unset, nothing changes. Land-judge pulses ready-to-land at
the head it lands (leo-workspace tools/land_judge/gh_label.py pulse_label_command), so the land head still runs every
heavy job; forks and other bases keep running on every push.

Since #72470 (2026-12-02), the `ios` job builds the iPhone app and runs its kit tests on a push of feat-cmux-next
or a dispatch. Pull requests skip that job and the legacy `ios-runner` picker wherever it is still defined, except one
that touches an iOS kit input (the router's `kit` verdict, #82366), from this repository.
"""

from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parent.parent
WORKFLOW = ROOT / ".github/workflows/pr-pipeline.yml"
HEAVY = ("linux", "web-browser", "mac")
REPO = "manaflow-ai/cmux"


def evaluate(expr: str, ev: dict, variables: dict[str, str]) -> bool:
    """The pipeline jobs' subset of the GitHub expression language, for a router-called pull_request run."""
    py = expr.strip()
    assert py.startswith("${{") and py.endswith("}}"), py
    py = py[3:-2]
    py = py.replace("!inputs.defer_web_browser", "true")
    py = py.replace("inputs.jobs == ''", "true")
    py = py.replace("inputs.only != ''", repr(bool(ev.get("only"))))
    # The router's kit verdict (#82366): a pull request that touches an iOS kit input runs the kit jobs.
    py = py.replace("inputs.kit", repr(bool(ev.get("kit"))))
    py = re.sub(r"contains\(fromJSON\(inputs\.jobs\), '[^']*'\)", "false", py)
    py = re.sub(r"contains\(github\.event\.pull_request\.labels\.\*\.name, '([^']*)'\)",
                lambda m: repr(m.group(1) in ev["labels"]), py)
    py = re.sub(r"contains\(fromJSON\('([^']*)'\), github\.event\.label\.name\)",
                lambda m: repr(ev.get("label") in json.loads(m.group(1))), py)
    py = re.sub(r"format\('\{0\}', vars\.(\w+)\)", lambda m: repr(variables.get(m.group(1), "")), py)
    py = re.sub(r"vars\.(\w+)", lambda m: repr(variables.get(m.group(1), "")), py)
    fields = {
        "github.event.pull_request.head.repo.full_name": ev.get("head_repo", REPO),
        "github.event.pull_request.base.ref": ev.get("base", "feat-cmux-next"),
        "github.event.pull_request.draft": ev.get("draft", False),
        "github.event.label.name": ev.get("label"),
        "github.event.action": ev.get("action", "synchronize"),
        "github.event_name": "pull_request",
        "github.repository": REPO,
    }
    for name, value in fields.items():
        py = py.replace(name, repr(value))
    py = re.sub(r"\btrue\b", "True", re.sub(r"\bfalse\b", "False", py))
    py = py.replace("&&", " and ").replace("||", " or ").replace("!=", " __NE__ ")
    py = py.replace("!", " not ").replace(" __NE__ ", " != ")
    assert "github." not in py and "vars." not in py and "inputs." not in py, py
    return bool(eval(py, {"__builtins__": {}}, {}))  # noqa: S307 - the input is our own workflow


def push(labels=("ready-to-land",), **kw) -> dict:
    return {"labels": labels, "action": "synchronize", **kw}


def labeled(label="ready-to-land", labels=("ready-to-land",), **kw) -> dict:
    return {"labels": labels, "action": "labeled", "label": label, **kw}


class FullAtLandTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.jobs = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]

    def runs(self, job: str, ev: dict, **variables: str) -> bool:
        return evaluate(self.jobs[job]["if"], ev, variables)

    def test_unset_a_push_with_ready_to_land_still_runs_every_heavy_job(self) -> None:
        for job in HEAVY:
            with self.subTest(job=job):
                self.assertTrue(self.runs(job, push()))
                self.assertTrue(self.runs(job, push(), CI_PR_FULL_AT_LAND="0"))

    def test_on_a_push_with_ready_to_land_runs_no_heavy_job(self) -> None:
        for job in HEAVY:
            with self.subTest(job=job):
                self.assertFalse(self.runs(job, push(), CI_PR_FULL_AT_LAND="1"))

    def test_on_the_label_event_runs_every_heavy_job(self) -> None:
        # land-judge's relabel pulse at the head it lands is this event: the land head keeps every heavy check.
        for job in HEAVY:
            with self.subTest(job=job):
                self.assertTrue(self.runs(job, labeled(), CI_PR_FULL_AT_LAND="1"))

    def test_the_linux_switch_alone_still_gates_only_linux(self) -> None:
        self.assertFalse(self.runs("linux", push(), CI_PR_LINUX_AT_LAND="1"))
        self.assertTrue(self.runs("linux", labeled(), CI_PR_LINUX_AT_LAND="1"))
        for job in HEAVY[1:]:
            with self.subTest(job=job):
                self.assertTrue(self.runs(job, push(), CI_PR_LINUX_AT_LAND="1"))

    def test_forks_and_other_bases_run_on_every_push_either_way(self) -> None:
        for job in HEAVY:
            for ev in (push(head_repo="someone/cmux"), push(base="main"), push(labels=(), base="main"),
                       push(labels=(), head_repo="someone/cmux")):
                for value in ("", "1"):
                    with self.subTest(job=job, ev=ev, value=value):
                        self.assertTrue(self.runs(job, ev, CI_PR_FULL_AT_LAND=value))

    def test_a_ready_head_without_the_label_waits_either_way(self) -> None:
        for job in HEAVY:
            for value in ("", "1"):
                with self.subTest(job=job, value=value):
                    self.assertFalse(self.runs(job, push(labels=()), CI_PR_FULL_AT_LAND=value))

    def test_a_ready_head_runs_the_landing_gates_the_router_names(self) -> None:
        # cmux#78249 (a .github/ change) landed with no ready-to-land pulse; the router named guard-steps-reached as
        # its landing gate, this job skipped it, and the guard red first showed on feat-cmux-next.
        gates = "guard-steps-reached"
        for linux, full in (("", ""), ("1", ""), ("", "1"), ("1", "1")):
            with self.subTest(linux=linux, full=full):
                v = {"CI_PR_LINUX_AT_LAND": linux, "CI_PR_FULL_AT_LAND": full}
                self.assertTrue(self.runs("linux", push(labels=(), action="opened", only=gates), **v))
                self.assertTrue(self.runs("linux", push(labels=(), only=gates), **v))
                self.assertTrue(self.runs("linux", push(only=gates), **v))
                # No gate named: a ready head without the label still waits for land.
                self.assertFalse(self.runs("linux", push(labels=()), **v))
                # Neither a draft nor an unrelated label event runs it for the gates.
                self.assertFalse(self.runs("linux", push(labels=(), draft=True, only=gates), **v))
                self.assertFalse(self.runs("linux", labeled("perf", ("perf",), only=gates), **v))
        # The gates are linux steps: the rest of the heavy set still waits for the label.
        for job in HEAVY[1:]:
            with self.subTest(job=job):
                self.assertFalse(self.runs(job, push(labels=(), only=gates)))

    def test_a_kit_pull_request_of_this_repository_runs_the_kit_jobs(self) -> None:
        self.assertTrue(self.runs("ios", push(labels=(), kit=True)))
        self.assertFalse(self.runs("ios", push(labels=(), kit=True, head_repo="someone/cmux")))

    def test_no_pull_request_builds_the_iphone_app(self) -> None:
        # Unless the router says it touches a kit input (inputs.kit, the case above).
        events = (push(), push(labels=()), labeled(), labeled("full-ci", ("full-ci",)), push(draft=True),
                  push(head_repo="someone/cmux"), push(base="main"), push(labels=(), base="main"))
        jobs = ("ios", "ios-runner") if "ios-runner" in self.jobs else ("ios",)
        for job in jobs:
            for ev in events:
                for value in ("", "1"):
                    with self.subTest(job=job, ev=ev, value=value):
                        self.assertFalse(self.runs(job, ev, CI_PR_FULL_AT_LAND=value, CI_FULL_CI_ONE_SHOT="0",
                                                   CI_DRAFT_CHEAP_TIER="0"))

    def test_full_ci_and_an_unrelated_label_are_unchanged(self) -> None:
        for job in HEAVY:
            for value in ("", "1"):
                with self.subTest(job=job, value=value):
                    self.assertTrue(self.runs(job, labeled("full-ci", ("full-ci",)), CI_PR_FULL_AT_LAND=value))
                    self.assertFalse(self.runs(job, labeled("perf", ("ready-to-land", "perf")),
                                               CI_PR_FULL_AT_LAND=value))


if __name__ == "__main__":
    unittest.main()
