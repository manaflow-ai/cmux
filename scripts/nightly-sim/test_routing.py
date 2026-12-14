#!/usr/bin/env python3
"""Focused routing checks for nightly-sim's controller host capability model."""
from __future__ import annotations

import json
import sys
import unittest
from datetime import datetime
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import sim  # noqa: E402


class Routing(unittest.TestCase):
    def test_workflow_and_job_expressions_and_host_capabilities(self):
        scenario_path = HERE / "scenarios" / "routing-capabilities.json"
        scenario = sim.load_scenario(scenario_path)
        workflow = sim.load_yaml(HERE / "scenarios" / scenario["workflow"])
        runner = sim.Sim(workflow, scenario, HERE.parents[1])
        runner.simulate()
        report = runner.report()
        jobs = report["runs"][0]["jobs"]

        self.assertEqual(jobs["workflow-expression"]["state"], "success")
        self.assertEqual(jobs["controller-key-fallback"]["state"], "success")
        self.assertEqual(jobs["too-small-vcpu"]["state"], "waiting")
        self.assertIn("vCPU", jobs["too-small-vcpu"]["why"])
        self.assertEqual(jobs["missing-served-label"]["state"], "waiting")
        self.assertIn("served", jobs["missing-served-label"]["why"])

    def test_work_advances_directly_to_eligible_runner_readiness(self):
        workflow = {"jobs": {"compile": {"runs-on": "mac-build-8vcpu"}}}
        scenario = {
            "runs": [{"id": "rc", "event": "push", "sha": "a" * 40}],
            "runners": {"hosts": [
                {"served_labels": ["wrong-label"], "vcpu": 16, "available_at": 2},
                {"served_labels": ["mac-build-8vcpu"], "vcpu": 4, "available_at": 3},
                {"served_labels": ["mac-build-8vcpu"], "vcpu": 8, "available_at": 25},
            ]},
            "durations": {"compile": 4},
        }
        runner = sim.Sim(workflow, scenario, HERE.parents[1])
        runner.simulate()
        job = runner.runs[0].jobs["compile"]
        self.assertEqual((job.start, job.end, job.result), (25, 29, "success"))
        self.assertEqual(runner.end_time, 29)

    def test_idle_small_slots_cannot_take_memory_heavy_jobs(self):
        workflow = {"jobs": {"light": {"runs-on": "linux-4vcpu"}, "typecheck": {"runs-on": "linux-4vcpu"}}}
        scenario = {
            "runs": [{"id": "pr", "event": "push", "sha": "a" * 40}],
            "runners": {"ram_gib_by_job": {"typecheck": 16}, "hosts": [
                {"served_labels": ["linux-4vcpu"], "vcpu": 4, "ram_gib": 8},
                {"served_labels": ["linux-4vcpu"], "vcpu": 4},  # Capacity is unverified.
                {"served_labels": ["linux-4vcpu"], "vcpu": 4, "ram_gib": 16, "available_at": 25},
            ]},
        }
        for hosts, expected in ((scenario["runners"]["hosts"], 25), (scenario["runners"]["hosts"][:-1], None)):
            with self.subTest(start=expected):
                runners = {**scenario["runners"], "hosts": hosts}
                replay = sim.Sim(workflow, {**scenario, "runners": runners}, HERE.parents[1])
                replay.simulate()
                jobs = replay.runs[0].jobs
                self.assertEqual(jobs["light"].start, 0)
                self.assertEqual(jobs["typecheck"].start, expected)
                if expected is None:
                    self.assertIn("known RAM >= 16 GiB", jobs["typecheck"].why)

    def test_two_jobs_cannot_book_the_same_runner_slot(self):
        workflow = {"jobs": {"a": {"runs-on": "linux"}, "b": {"runs-on": "linux"}}}
        scenario = {
            "runs": [{"id": "pr", "event": "push", "sha": "a" * 40}],
            "runners": {"hosts": [
                {"served_labels": ["wrong"], "slots": 9},
                {"served_labels": ["linux"], "slots": 1, "ram_gib": 4},
            ], "ram_gib_by_job": {"a": 2, "b": 2}},
            "durations": {"a": 5, "b": 3},
        }
        replay = sim.Sim(workflow, scenario, HERE.parents[1])
        replay.simulate()
        jobs = replay.runs[0].jobs
        self.assertEqual([(jobs[k].start, jobs[k].end) for k in ("a", "b")], [(0, 5), (5, 8)])

    def test_cancelling_a_running_job_returns_its_slot(self):
        workflow = {"concurrency": {"group": "pr", "cancel-in-progress": True},
                    "jobs": {"compile": {"runs-on": "linux"}}}
        scenario = {
            "runs": [{"id": "old", "event": "push", "sha": "a" * 40},
                     {"id": "new", "at": 2, "event": "push", "sha": "b" * 40}],
            "runners": {"hosts": [{"served_labels": ["linux"], "slots": 1}]},
            "durations": {"compile": 10},
        }
        replay = sim.Sim(workflow, scenario, HERE.parents[1])
        replay.simulate()
        old, new = [r.jobs["compile"] for r in replay.runs]
        self.assertEqual((old.result, old.end, new.start, new.end), ("cancelled", 2, 2, 12))

    def test_ram_expectations_fail_fast_on_typos_or_invalid_capacity(self):
        workflow = {"jobs": {"typecheck": {"runs-on": "linux"}}}
        for runners in (
            {"hosts": [], "ram_gib_by_job": {"typo": 16}},
            {"hosts": [], "ram_gib_by_job": {"typecheck": -1}},
            {"hosts": [{"ram_gib": "inf"}]},
            {"ram_gib_by_job": {"typecheck": 16}},
        ):
            with self.subTest(runners=runners), self.assertRaisesRegex(ValueError, "ram_gib"):
                sim.Sim(workflow, {"runs": [], "runners": runners}, HERE.parents[1])

    def test_superseded_job_does_not_start_when_runner_appears(self):
        workflow = {"concurrency": {"group": "rc", "cancel-in-progress": True},
                    "jobs": {"compile": {"runs-on": "mac-build"}}}
        scenario = {
            "runs": [{"id": "old", "event": "push", "sha": "a" * 40},
                     {"id": "new", "at": 2, "event": "push", "sha": "b" * 40}],
            "runners": {"hosts": [{"served_labels": ["mac-build"], "available_at": 25}]},
        }
        runner = sim.Sim(workflow, scenario, HERE.parents[1])
        runner.simulate()
        old, new = [run.jobs["compile"] for run in runner.runs]
        self.assertEqual((old.result, old.start), ("cancelled", None))
        self.assertEqual((new.result, new.start), ("success", 25))


    def test_replay_recorded_docs_fallback_waits(self):
        record = json.loads((HERE / "fixtures" / "docs-fallback-48832967069.json").read_text())
        rows = record["jobs"]
        def at(text):
            return datetime.fromisoformat(text).timestamp()

        epoch = at(rows[0]["created_at"])
        def minute(text):
            return (at(text) - epoch) / 60

        workflow = {"jobs": {}}
        scenario = {"runs": [{"id": "recorded", "event": record["event"], "sha": record["head_sha"]}],
                    "runners": {"hosts": []}, "durations": {}}
        for row in rows:
            job = row["job"]
            # This extra label is a replay-only admission key, not a fleet label.
            # Different jobs sharing the live pool can have different observed start times.
            labels = row["labels"] + [f"recorded-admission-{job}"]
            workflow["jobs"][job] = {"needs": row["needs"], "runs-on": labels}
            scenario["runners"]["hosts"].append({"served_labels": labels, "available_at": minute(row["started_at"])})
            scenario["durations"][job] = minute(row["completed_at"]) - minute(row["started_at"])
        runner = sim.Sim(workflow, scenario, HERE.parents[1])
        runner.simulate()
        jobs = runner.runs[0].jobs
        for row in rows:
            job = jobs[row["job"]]
            self.assertEqual(job.result, "success")
            self.assertAlmostEqual(job.start, minute(row["started_at"]))
            self.assertAlmostEqual(job.end, minute(row["completed_at"]))
        # The two waits are serial; neither eligible job should be skipped.
        wait = jobs["overlay"].start + jobs["gate"].start - jobs["overlay"].end
        execution = sum(job.end - job.start for job in jobs.values())
        self.assertAlmostEqual(wait * 60, 502)
        self.assertAlmostEqual(execution * 60, 31)


if __name__ == "__main__":
    unittest.main()
