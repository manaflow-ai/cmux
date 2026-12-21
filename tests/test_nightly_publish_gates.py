#!/usr/bin/env python3
"""A new nightly publish gate lands advisory; it blocks publishing only with a record of 10 green real nightly runs.

On 2026-12-03 the macOS VM matrix gate (a1418, Chief's subagent) went from added to blocking in one day; its VM host
was short of disk, and no cmux NEXT nightly published for 7 h (runs 47187656696..47231628853). Every step of the
publishing jobs that can stop a publication is listed in .github/nightly-publish-gates.json; this test fails when
nightly.yml gains one that is not listed, or a listed gate blocks without its record.
"""
from __future__ import annotations

import json
import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
REGISTRY = ROOT / ".github/nightly-publish-gates.json"
NIGHTLY = ROOT / ".github/workflows/nightly.yml"
SUMMARY_SCRIPT = ROOT / "scripts/ci/nightly-steps/shipping-summary.sh"
PUBLISHING_JOBS = ("nightly-next-one", "publish-nightly")
# A step that can stop a publication and is not plumbing: a gate, a verdict, a smoke, a check that fails the job.
GATE_NAME = re.compile(r"\bgate\b|verdict|smoke|Finish the .*checks|did not check|syspolicy", re.I)
GATE_RUN = re.compile(r"await-job|_gate\.py|gate\.sh|check_app_ffi_ops|nightly-app-ffi-tip-pin")


def gate_steps(workflow: dict) -> set[tuple[str, str]]:
    found = set()
    for job in PUBLISHING_JOBS:
        for step in workflow["jobs"][job]["steps"]:
            name = step.get("name") or ""
            if (GATE_NAME.search(name) or GATE_RUN.search(str(step.get("run", "")))) and not step.get("continue-on-error"):
                found.add((job, name))
    return found


def problems(workflow: dict, registry: dict) -> list[str]:
    out = []
    gates = {(g["job"], g["step"]): g for g in registry["gates"]}
    for job, name in sorted(gate_steps(workflow)):
        if (job, name) not in gates:
            out.append(f"{job} / {name}: a publish gate not in {REGISTRY.name}; add it as advisory "
                       f"(continue-on-error, or an `if` behind a switch variable) until 10 green nightly runs")
    for (job, name), gate in gates.items():
        steps = {s.get("name"): s for s in workflow["jobs"].get(job, {}).get("steps", [])}
        if name not in steps:
            out.append(f"{gate['id']}: {job} / {name} is not in nightly.yml")
            continue
        step, mode = steps[name], gate["mode"]
        if mode == "advisory":
            switch = gate.get("switch", "")
            if not (step.get("continue-on-error") or (switch and switch in str(step.get("if", "")))):
                out.append(f"{gate['id']}: advisory, but {job} / {name} blocks (no continue-on-error, no `{switch}` in its if)")
        elif mode == "blocking":
            runs = gate.get("green_runs") or []
            if len(set(runs)) < registry["min_green_runs"] and not gate.get("override", {}).get("by"):
                out.append(f"{gate['id']}: blocking with {len(set(runs))} green nightly runs on record; "
                           f"{registry['min_green_runs']} or an override naming who decided are needed")
        elif mode != "grandfathered":
            out.append(f"{gate['id']}: unknown mode {mode!r}")
    return out


class PublishGatesTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.workflow = yaml.safe_load(NIGHTLY.read_text(encoding="utf-8"))
        cls.registry = json.loads(REGISTRY.read_text(encoding="utf-8"))

    def test_every_publish_gate_is_registered_and_kept_to_its_mode(self) -> None:
        self.assertEqual(problems(self.workflow, self.registry), [])

    def test_a_new_blocking_gate_without_a_record_is_refused(self) -> None:
        workflow = json.loads(json.dumps(self.workflow))
        workflow["jobs"]["nightly-next-one"]["steps"].append({"name": "Wait for the new VM gate's verdict", "run": "x"})
        self.assertTrue(any("not in" in p for p in problems(workflow, self.registry)))
        registry = json.loads(json.dumps(self.registry))
        registry["gates"].append({"id": "new", "job": "nightly-next-one", "step": "Wait for the new VM gate's verdict",
                                  "mode": "blocking", "green_runs": [1, 2, 3]})
        self.assertTrue(any("3 green nightly runs" in p for p in problems(workflow, registry)))
        registry["gates"][-1]["mode"] = "advisory"
        registry["gates"][-1]["switch"] = "vars.NEW_GATE_BLOCKS"
        self.assertTrue(any("advisory, but" in p for p in problems(workflow, registry)))
        workflow["jobs"]["nightly-next-one"]["steps"][-1]["if"] = "vars.NEW_GATE_BLOCKS"
        self.assertEqual(problems(workflow, registry), [])

    def test_an_advisory_gate_that_blocks_is_refused(self) -> None:
        workflow = json.loads(json.dumps(self.workflow))
        step = next(s for s in workflow["jobs"]["nightly-next-one"]["steps"]
                    if s.get("name") == "Wait for the macOS matrix job's verdict")
        step["if"] = "needs.decide.outputs.should_publish == 'true' && !env.LEFT_SLOT"  # before #73956
        self.assertTrue(any(p.startswith("macos-matrix: advisory, but") for p in problems(workflow, self.registry)))


class ShippingSummaryTest(unittest.TestCase):
    def test_summary_requires_this_attempts_publisher(self) -> None:
        job = yaml.safe_load(NIGHTLY.read_text(encoding="utf-8"))["jobs"]["nightly-shipping-summary"]
        step = next(s for s in job["steps"] if s.get("name") == "Summarize this attempt's shipping result")
        self.assertEqual(step["run"], "bash .publish-tooling/scripts/ci/nightly-steps/shipping-summary.sh")
        self.assertIn("publish-nightly", job["needs"])
        self.assertEqual(step["env"]["PUBLISH_RESULT"], "${{ needs.publish-nightly.result }}")
        self.assertEqual(step["env"]["PUBLISH_ATTEMPT"], "${{ needs.publish-nightly.outputs.attempt }}")
        cases = (
            ({"PUBLISH_RESULT": "success", "PUBLISH_ATTEMPT": "2"}, "Green for shipping", True),
            ({"PUBLISH_RESULT": "success", "PUBLISH_ATTEMPT": "2", "TAG_STATUS": ""}, "marker is unconfirmed", False),
            ({"PUBLISH_RESULT": "success", "PUBLISH_ATTEMPT": "1"}, "different or unknown attempt", False),
            ({"PUBLISH_RESULT": "success"}, "different or unknown attempt", False),
            ({"PUBLISH_RESULT": "success", "PUBLISH_ATTEMPT": "2", "PUBLISH_REFUSED": "true"}, "Publication was refused", False),
            ({"PUBLISH_RESULT": "success", "PUBLISH_ATTEMPT": "2", "ALREADY_PUBLISHED": "true"}, "already published", False),
            ({"PUBLISH_RESULT": "success", "PUBLISH_ATTEMPT": "2", "SHOULD_PUBLISH": "false"}, "Build only", False),
            ({"PUBLISH_RESULT": "success", "PUBLISH_ATTEMPT": "2", "TRACK": "nightly-next"}, "unconfirmed", False),
            ({"PUBLISH_RESULT": "success", "PUBLISH_ATTEMPT": "2", "TRACK": "nightly-next", "FEED_WRITTEN": "true", "FEED_CHECK": "failure"}, "unconfirmed", False),
            ({"PUBLISH_RESULT": "success", "PUBLISH_ATTEMPT": "2", "TRACK": "nightly-next", "FEED_WRITTEN": "true", "FEED_CHECK": "success"}, "Green for shipping", True),
            ({"DECISION_REASON": "Scheduled cache warmup"}, "Scheduled cache warmup", False),
            ({"PROMOTION": "true", "DECIDE_RESULT": "skipped"}, "Promotion moves the ref", False),
            ({"DECIDE_RESULT": "skipped"}, "Shipping check incomplete", False),
            ({"BUILD_SUCCEEDED": "true", "PREREQUISITE_FAILED": "true"}, "Shipping check incomplete", False),
            ({"BUILD_SUCCEEDED": "true"}, "Build succeeded", False),
            ({"BUILD_SUCCEEDED": "true", "ONE_JOB_FEED_WRITTEN": "true"},
             "Shipping check incomplete (attempt 2)\n\n`publish-nightly` was skipped.\n\n"
             "`nightly-next-one` reports a feed write", False),
            ({"PUBLISH_RESULT": "failure"}, "Shipping check failed", False),
        )
        with tempfile.TemporaryDirectory() as directory:
            for overrides, expected, green in cases:
                with self.subTest(overrides=overrides):
                    summary = Path(directory) / "summary.md"
                    summary.write_text("")
                    env = {**os.environ, **dict.fromkeys(step["env"], ""),
                           "GITHUB_RUN_ATTEMPT": "2", "GITHUB_STEP_SUMMARY": str(summary),
                           "PUBLISH_RESULT": "skipped", "PREREQUISITE_FAILED": "false", "DECIDE_RESULT": "success",
                           "SHOULD_PUBLISH": "true", "TAG_STATUS": "updated",
                           **overrides}
                    subprocess.run(["bash", str(SUMMARY_SCRIPT)], env=env, check=True)
                    report = summary.read_text()
                    self.assertIn(expected, report)
                    self.assertEqual("Green for shipping" in report, green)


if __name__ == "__main__":
    unittest.main()
