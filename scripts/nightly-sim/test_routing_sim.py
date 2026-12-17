#!/usr/bin/env python3
"""Tests for routing_sim.py: the routing and capacity replay a workflow change is judged by.

The regression case is the one that built a four-figure queue: a shared reusable workflow every pull request workflow
calls first had its runs-on pinned to a label few runners carry, while many runners with other labels sat idle.
"""
from __future__ import annotations

import json
import re
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import routing_sim  # noqa: E402

CALLER = """\
name: {name}
on:
  pull_request:
    types: [opened, synchronize]
jobs:
  overlay:
    uses: ./.github/workflows/shared-fetch.yml
    with:
      name: {name}
  work:
    needs: overlay
    runs-on: ${{{{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}}}
    steps:
      - run: true
"""

SHARED = """\
name: shared fetch
on:
  workflow_call:
    inputs:
      name:
        type: string
jobs:
  fetch:
    runs-on: {runs_on}
    steps:
      - run: true
"""

BROAD = "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}"
NARROW = "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'few-runners' }}"
VENDOR = "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || vars.CI_GATE_LINUX }}"


def tree(root: Path, shared_runs_on: str, callers: int = 30, extra: dict[str, str] | None = None) -> Path:
    wf = root / ".github" / "workflows"
    wf.mkdir(parents=True)
    (wf / "shared-fetch.yml").write_text(SHARED.format(runs_on=shared_runs_on))
    for i in range(callers):
        (wf / f"w{i:02d}.yml").write_text(CALLER.format(name=f"w{i:02d}"))
    for name, text in (extra or {}).items():
        (wf / name).write_text(textwrap.dedent(text))
    return root


def census(path: Path, broad: int = 200, few: int = 4) -> Path:
    runners = [{"id": i, "name": f"b{i}", "status": "online", "busy": False,
                "labels": [{"name": "self-hosted"}, {"name": "cmux-linux"}]} for i in range(broad)]
    runners += [{"id": 1000 + i, "name": f"f{i}", "status": "online", "busy": False,
                 "labels": [{"name": "self-hosted"}, {"name": "few-runners"}]} for i in range(few)]
    path.write_text(json.dumps({"runners": runners}))
    return path


class PublicationOracleInterleavings(unittest.TestCase):
    def test_unlocked_publishers_race_in_workflow_replay(self):
        import sim

        workflow = {"jobs": {"nightly-next-one-publish": {"runs-on": "cmux-linux"}}}
        scenario = {"name": "unlocked-publishers", "commits": ["a" * 40, "b" * 40],
                    "runs": [
                        {"id": "first", "event": "push", "sha": "a" * 40, "at": 0},
                        {"id": "second", "event": "push", "sha": "b" * 40, "at": 1}],
                    "jobs": {"nightly-next-one-publish": {"result": "success", "duration": 3,
                                                           "outputs": {"feed_written": "true"}}}}
        replay = sim.Sim(workflow, scenario, HERE.parents[1])
        replay.simulate()
        report = replay.report()
        self.assertEqual(len(report["publishes"]), 2, report)
        self.assertEqual([p["group"] for p in report["publishes"]], ["", ""])
        self.assertEqual([v["rule"] for v in report["violations"]], ["racing-publish"])

    def test_publication_protection_and_overlap_matrix(self):
        from itertools import product
        import sim

        replay = sim.Sim({"jobs": {}}, {"runs": []}, HERE.parents[1])
        groups = ("", "signer-a", "signer-b")
        protected = {("signer-a", "signer-a"), ("signer-b", "signer-b")}
        for a, b, la, lb, offset in product(groups, groups, (False, True),
                                               (False, True), (1, 3, 4)):
            with self.subTest(group=(a, b), lease=(la, lb), offset=offset):
                publishes = [
                    {"run": "first", "sha": "a" * 40, "start": 0, "end": 3,
                     "group": a, "lease": la, "feed_before": ""},
                    {"run": "second", "sha": "b" * 40, "start": offset, "end": offset + 3,
                     "group": b, "lease": lb, "feed_before": ""}]
                expected = (["racing-publish"]
                            if offset == 1 and (a, b) not in protected
                            and (la, lb) != (True, True) else [])
                result = sim.invariants({"runs": [], "publishes": publishes}, replay)
                self.assertEqual([v["rule"] for v in result], expected)


class VirtualTimeBoundaries(unittest.TestCase):
    def test_horizon_never_claims_to_reach_an_unprocessed_event(self):
        from itertools import product
        import sim

        workflow = {"jobs": {"nightly-next-one-publish": {"runs-on": "cmux-linux"}}}
        for arrival, duration, horizon in product(
                (0, 3, 10), (0, 1, 5, 20), (0, 1, 5, 10, 20)):
            with self.subTest(arrival=arrival, duration=duration, horizon=horizon):
                scenario = {
                    "name": "virtual-boundary",
                    "runs": [{"id": "release", "event": "push",
                              "sha": "a" * 40, "at": arrival}],
                    "jobs": {"nightly-next-one-publish": {
                        "result": "success", "duration": duration,
                        "outputs": {"feed_written": "true"}}},
                }
                replay = sim.Sim(workflow, scenario, HERE.parents[1], horizon=horizon)
                replay.simulate()
                report = replay.report()
                completed = arrival + duration <= horizon
                self.assertEqual(report["end_time"], min(horizon, arrival + duration))
                self.assertEqual(report["stop_reason"],
                                 "quiescent" if completed else "horizon")
                self.assertEqual(len(report["publishes"]), int(completed))
                self.assertEqual(report["runs"][0]["conclusion"],
                                 "success" if completed else "in_progress")

    def test_tick_budget_exhaustion_is_explicit(self):
        from unittest.mock import patch
        import sim

        replay = sim.Sim({"jobs": {}}, {"name": "loop", "runs": []}, HERE.parents[1])
        for cap in (1, 2, 5, 100):
            with self.subTest(cap=cap), patch.object(replay, "_tick", return_value=True) as tick:
                with self.assertRaisesRegex(RuntimeError, "tick budget"):
                    replay.simulate(max_ticks=cap)
                self.assertEqual(tick.call_count, cap)
                self.assertEqual(replay.stop_reason, "tick_budget")

    def test_malformed_time_inputs_are_rejected(self):
        import sim

        for horizon in (-1, float("nan"), float("inf")):
            replay = sim.Sim({"jobs": {}}, {"runs": []}, HERE.parents[1], horizon=horizon)
            with self.subTest(horizon=horizon), self.assertRaisesRegex(ValueError, "horizon"):
                replay.simulate()
        for duration in (-1, float("nan"), float("inf")):
            replay = sim.Sim(
                {"jobs": {"build": {"runs-on": "cmux-linux"}}},
                {"runs": [{"id": "build", "event": "push", "sha": "a" * 40}],
                 "jobs": {"build": {"result": "success", "duration": duration}}},
                HERE.parents[1])
            with self.subTest(duration=duration), self.assertRaisesRegex(ValueError, "duration"):
                replay.simulate()
        for budget in (0, -1, False, 1.5):
            replay = sim.Sim({"jobs": {}}, {"runs": []}, HERE.parents[1])
            with self.subTest(budget=budget), self.assertRaisesRegex(ValueError, "budget"):
                replay.simulate(max_ticks=budget)


class JobPreemptionInterleavings(unittest.TestCase):
    def test_job_cancel_in_progress_preempts_even_when_runner_is_occupied(self):
        from itertools import product
        import sim

        # A publishing job shares a concurrency group across two distinct
        # workflow runs. It must cancel only the incumbent job, not the
        # workflow or the next publication, even on a one-slot runner.
        for cancel, slots, arrival, duration in product(
                (False, True), (1, 2, 4), (1, 3, 5, 10), (5, 10, 30)):
            with self.subTest(cancel=cancel, slots=slots, arrival=arrival, duration=duration):
                workflow = {
                    "jobs": {
                        "nightly-next-one-publish": {
                            "runs-on": "mac-sign",
                            "concurrency": {
                                "group": "release",
                                "cancel-in-progress": "${{ vars.PREEMPT == 'on' }}",
                            },
                        },
                    },
                }
                scenario = {
                    "name": "job-preemption",
                    "commits": ["a" * 40, "b" * 40],
                    "vars": {"PREEMPT": "on" if cancel else "off"},
                    "runs": [
                        {"id": "old", "event": "push", "sha": "a" * 40},
                        {"id": "new", "event": "push", "sha": "b" * 40, "at": arrival,
                         "jobs": {"nightly-next-one-publish": {"duration": 2}}},
                    ],
                    "jobs": {"nightly-next-one-publish": {"result": "success",
                             "duration": duration, "outputs": {"feed_written": "true"}}},
                    "runners": {"hosts": [{"served_labels": ["mac-sign"], "slots": slots}]},
                }
                replay = sim.Sim(workflow, scenario, HERE.parents[1])
                replay.simulate()
                old, new = [r.jobs["nightly-next-one-publish"] for r in replay.runs]
                preempted = cancel and arrival < duration
                self.assertEqual(old.result, "cancelled" if preempted else "success")
                self.assertEqual(old.end, arrival if preempted else duration)
                self.assertEqual(new.start, arrival if preempted else max(arrival, duration))
                self.assertEqual(new.result, "success")
                self.assertFalse(replay.runs[0].cancelled, "job cancellation is scoped")
                if preempted:
                    self.assertEqual(old.outputs, {})
                self.assertEqual([p["sha"] for p in replay.report()["publishes"]],
                                 ["b" * 40] if preempted else ["a" * 40, "b" * 40])
                self.assertFalse(replay.runner_claims)
                self.assertEqual(replay.runner_hosts[0]["occupied"], 0)
                self.assertIsNone(replay.groups["release"]["holder"])

    def test_cancelled_job_exposes_only_cancelled_result_to_downstream(self):
        import sim

        workflow = {"jobs": {
            "build": {"runs-on": "build", "concurrency": {"group": "compile",
                                                        "cancel-in-progress": True}},
            "publish": {"needs": "build", "runs-on": "publish",
                        "if": "${{ needs.build.outputs.digest != '' }}"},
            "cleanup": {"needs": "build", "runs-on": "cleanup",
                        "if": "${{ always() && needs.build.result == 'cancelled' }}"},
        }}
        scenario = {
            "name": "downstream",
            "runs": [
                {"id": "old", "event": "push", "sha": "a" * 40},
                {"id": "new", "event": "push", "sha": "b" * 40, "at": 1},
            ],
            "jobs": {"build": {"result": "success", "duration": 10,
                               "outputs": {"digest": "artifact"}}},
            "runners": {"hosts": [
                {"served_labels": ["build"], "slots": 1},
                {"served_labels": ["publish"], "slots": 1},
                {"served_labels": ["cleanup"], "slots": 1},
            ]},
        }
        replay = sim.Sim(workflow, scenario, HERE.parents[1])
        replay.simulate()
        old, new = replay.runs
        self.assertEqual(old.jobs["build"].result, "cancelled")
        self.assertEqual(old.jobs["publish"].result, "skipped")
        self.assertEqual(old.jobs["cleanup"].result, "success")
        self.assertEqual(new.jobs["build"].start, 1)
        self.assertEqual(new.jobs["publish"].result, "success")
        self.assertEqual(new.jobs["cleanup"].result, "skipped")


class JobDeadlineInterleavings(unittest.TestCase):
    def test_execution_deadline_does_not_include_queue_wait(self):
        from itertools import product
        import sim

        for ready, duration, limit, use_expression in product(
                (0, 5, 30), (1, 3, 5, 12), (2, 5, 10), (False, True)):
            with self.subTest(ready=ready, duration=duration, limit=limit,
                              expression=use_expression):
                workflow = {
                    "jobs": {"nightly-next-one-publish": {
                        "runs-on": "mac-sign",
                        "timeout-minutes": "${{ fromJSON(vars.LIMIT) }}" if use_expression else limit,
                    }},
                }
                scenario = {
                    "name": "job-deadline",
                    "commits": ["a" * 40, "b" * 40],
                    "vars": {"LIMIT": str(limit)},
                    "runs": [
                        {"id": "old", "event": "push", "sha": "a" * 40},
                        {"id": "new", "event": "push", "sha": "b" * 40,
                         "at": ready + 1, "jobs": {"nightly-next-one-publish": {"duration": 1}}},
                    ],
                    "jobs": {"nightly-next-one-publish": {"result": "success",
                             "duration": duration, "outputs": {"feed_written": "true"}}},
                    "runners": {"hosts": [
                        {"served_labels": ["mac-sign"], "slots": 1, "available_at": ready},
                    ]},
                }
                replay = sim.Sim(workflow, scenario, HERE.parents[1])
                replay.simulate()
                old, new = [r.jobs["nightly-next-one-publish"] for r in replay.runs]
                finish = ready + min(duration, limit)
                timed_out = duration > limit
                self.assertEqual((old.start, old.end), (ready, finish))
                self.assertEqual(old.result, "failure" if timed_out else "success")
                if timed_out:
                    self.assertIn("timeout-minutes", old.why)
                    self.assertEqual(old.outputs, {})
                self.assertEqual((new.start, new.end), (finish, finish + 1))
                self.assertEqual(new.result, "success")
                report = replay.report()
                self.assertEqual([p["sha"] for p in report["publishes"]],
                                 ["b" * 40] if timed_out else ["a" * 40, "b" * 40])
                self.assertEqual(report["runs"][0]["conclusion"],
                                 "failure" if timed_out else "success")
                self.assertFalse(replay.runner_claims)
                self.assertEqual(replay.runner_hosts[0]["occupied"], 0)

    def test_timeout_drives_failure_cleanup_and_discards_unfinished_outputs(self):
        import sim

        workflow = {"jobs": {
            "build": {"runs-on": "linux", "timeout-minutes": 3},
            "publish": {"needs": "build", "runs-on": "linux",
                        "if": "${{ always() && needs.build.outputs.digest != '' }}"},
            "cleanup": {"needs": "build", "runs-on": "linux", "if": "${{ failure() }}"},
        }}
        scenario = {
            "name": "timeout-cleanup",
            "runs": [{"id": "run", "event": "push", "sha": "a" * 40}],
            "jobs": {"build": {"result": "success", "duration": 10,
                               "outputs": {"digest": "unfinished"}}},
            "runners": {"hosts": [{"served_labels": ["linux"], "slots": 1}]},
        }
        replay = sim.Sim(workflow, scenario, HERE.parents[1])
        replay.simulate()
        jobs = replay.runs[0].jobs
        self.assertEqual(jobs["build"].result, "failure")
        self.assertEqual(jobs["build"].outputs, {})
        self.assertEqual(jobs["publish"].result, "skipped")
        self.assertEqual((jobs["cleanup"].start, jobs["cleanup"].result), (3, "success"))

    def test_invalid_timeout_is_not_a_successful_replay(self):
        import sim

        for limit in (0, -1, False, float("inf"), float("nan"), "invalid"):
            with self.subTest(limit=limit):
                replay = sim.Sim(
                    {"jobs": {"build": {"runs-on": "linux", "timeout-minutes": limit}}},
                    {"runs": [{"id": "run", "event": "push", "sha": "a" * 40}]},
                    HERE.parents[1])
                with self.assertRaisesRegex(ValueError, "invalid timeout-minutes"):
                    replay.simulate()


class RoutingSimTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        self.census = census(self.dir / "census.json")
        self.vars = self.dir / "vars.json"
        self.vars.write_text(json.dumps({"CI_GATE_LINUX": "blacksmith-4vcpu-ubuntu-2404"}))

    def tearDown(self):
        self.tmp.cleanup()

    def run_compare(self, base: Path, head: Path, *extra: str) -> tuple[int, str]:
        import contextlib
        import io
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            rc = routing_sim.main(["compare", "--base", str(base), "--head", str(head), "--census", str(self.census),
                                   "--vars", str(self.vars), "--expr-dir", str(HERE), "--hours", "2", *extra])
        return rc, out.getvalue()

    def test_narrow_label_on_shared_first_job_fails(self):
        base = tree(self.dir / "base", BROAD)
        head = tree(self.dir / "head", NARROW)
        rc, out = self.run_compare(base, head)
        self.assertEqual(rc, 1, out)
        self.assertIn("queue: [few-runners]", out)
        self.assertIn("new-literal-label", out)

    def test_same_tree_passes(self):
        base = tree(self.dir / "base", BROAD)
        rc, out = self.run_compare(base, base)
        self.assertEqual(rc, 0, out)

    def test_moving_back_to_broad_label_passes(self):
        rc, out = self.run_compare(tree(self.dir / "base", NARROW), tree(self.dir / "head", BROAD))
        self.assertEqual(rc, 0, out)

    def test_vendor_pool_is_elastic(self):
        rc, out = self.run_compare(tree(self.dir / "base", BROAD), tree(self.dir / "head", VENDOR))
        self.assertEqual(rc, 0, out)

    def test_label_no_runner_carries_is_stranded(self):
        head_runs_on = "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || vars.NOBODY || 'ghost' }}"
        rc, out = self.run_compare(tree(self.dir / "base", BROAD), tree(self.dir / "head", head_runs_on))
        self.assertEqual(rc, 1, out)
        self.assertIn("stranded", out)

    def test_fan_out_fails(self):
        base = tree(self.dir / "base", BROAD, callers=30)
        head = tree(self.dir / "head", BROAD, callers=60)
        rc, out = self.run_compare(base, head)
        self.assertEqual(rc, 1, out)
        self.assertIn("fan-out", out)

    def test_fork_only_literal_is_allowed(self):
        self.assertEqual(routing_sim._literals(BROAD), ("cmux-linux",))
        self.assertEqual(routing_sim._literals(NARROW), ("few-runners",))
        self.assertEqual(routing_sim._literals("${{ inputs.kind == 'heavy' && vars.X || vars.Y }}"), ())

    def test_label_a_variable_names_is_not_new(self):
        self.vars.write_text(json.dumps({"RUNNER_POOLS": json.dumps({"linux": "few-runners"})}))
        base = tree(self.dir / "base", BROAD)
        head = tree(self.dir / "head", NARROW)
        rc, out = self.run_compare(base, head)
        self.assertNotIn("new-literal-label", out)
        self.assertIn("queue: [few-runners]", out)  # the capacity finding still holds

    def test_label_the_base_lists_as_live_is_not_new(self):
        # A job moved onto a label the base's .github/live-runner-labels.txt lists adds no label (2026-12-14,
        # cmux#82883: the lane-host jobs moving from their old alias to cmux-agent-host-linux).
        base = tree(self.dir / "base", BROAD)
        head = tree(self.dir / "head", NARROW)
        rc, out = self.run_compare(base, head)
        self.assertIn("new-literal-label", out)
        narrow = "few-runners"  # NARROW's label
        (base / ".github" / "live-runner-labels.txt").write_text(f"# live\n{narrow}\n", encoding="utf-8")
        rc, out = self.run_compare(base, head)
        self.assertNotIn("new-literal-label", out)

    def test_head_listing_a_label_does_not_bless_it(self):
        base = tree(self.dir / "base", BROAD)
        head = tree(self.dir / "head", NARROW)
        narrow = "few-runners"  # NARROW's label
        (head / ".github" / "live-runner-labels.txt").write_text(f"{narrow}\n", encoding="utf-8")
        rc, out = self.run_compare(base, head)
        self.assertIn("new-literal-label", out)

    def test_no_census_runs_structural_checks(self):
        import contextlib
        import io
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            rc = routing_sim.main(["compare", "--base", str(tree(self.dir / "base", BROAD)),
                                   "--head", str(tree(self.dir / "head", NARROW)), "--expr-dir", str(HERE)])
        self.assertEqual(rc, 1, out.getvalue())
        self.assertIn("new-literal-label", out.getvalue())
        self.assertIn("no census", out.getvalue())

    def test_paths_filter_and_types_weight(self):
        doc = {"on": {"pull_request": {"paths": ["x/**"]}}}
        self.assertEqual(routing_sim._pr_weight(doc), routing_sim.PATHS_WEIGHT)
        self.assertEqual(routing_sim._pr_weight({"on": {"pull_request": {"types": ["closed"]}}}), 0.0)
        self.assertEqual(routing_sim._pr_weight({"on": "push"}), 0.0)

    def test_dropping_an_elastic_job_replays_listed_queues_unchanged(self):
        # cmux#79390 (2026-12-12): its only routing change dropped elastic nscloud jobs (40.2 -> 34.4 a push), yet with
        # one shared random stream every later job drew different arrivals, and the unchanged cmux-mac jobs read p95
        # 1439 s -> 3213 s. Each job draws from its own stream now, so a job the head drops moves no other job.
        runners = routing_sim.load_census(str(census(self.dir / "tight.json", broad=3, few=1)))
        listed = [routing_sim.Job("w.yml", f"j{i}", ("cmux-linux",), 0.6) for i in range(20)]
        vendor = ("nscloud-ubuntu-24.04-amd64-4x8",)
        base = [routing_sim.Job("v.yml", "vendor", vendor, 0.5), *listed]
        head = listed
        for seed in range(5):
            b = routing_sim.replay(base, runners, {}, 40.0, 2.0, seed=seed)["cmux-linux"]
            h = routing_sim.replay(head, runners, {}, 40.0, 2.0, seed=seed)["cmux-linux"]
            self.assertGreater(b["max_depth"], 0, "the replay must queue for this to test anything")
            self.assertEqual(b, h, f"seed {seed}")

    def test_owned_jit_label_is_elastic(self):
        # OWNED_JIT_ELASTIC (2026-12-13): cmux-need-secret-deploy, served one JIT runner per job, read as one server
        # (p95 25594 s) while its real jobs started within a minute
        def runner(name, status, labels):
            return {"name": name, "status": status, "busy": False, "labels": [{"name": l} for l in labels]}
        path = self.dir / "jit.json"
        path.write_text(json.dumps({"runners": [
            runner("host-4-el-43d7d2a2", "online", ["cmux-need-secret-deploy"]),
            runner("host-3-el-03de1d20", "offline", ["cmux-need-secret-deploy"]),
            runner("cmux-mini-glaeda-2", "online", ["mac-nightly"])]}))
        runners = routing_sim.load_census(str(path))
        jobs = [routing_sim.Job("d.yml", f"deploy{i}", ("cmux-need-secret-deploy",), 1.0) for i in range(5)]
        jobs += [routing_sim.Job("n.yml", f"nightly{i}", ("mac-nightly",), 1.0) for i in range(5)]
        out = routing_sim.replay(jobs, runners, {}, 20.0, 2.0)
        self.assertEqual(out["cmux-need-secret-deploy"]["p95_wait_s"], routing_sim.OWNED_JIT_START_S)
        self.assertEqual(out["cmux-need-secret-deploy"]["backlog_end"], 0)
        self.assertGreater(out["mac-nightly"]["p95_wait_s"], routing_sim.OWNED_JIT_START_S,
                           "a fixed runner, not a JIT one, still queues")

    def test_cmux78472_lane_host_lhr_jit_label_is_elastic(self):
        # LHR_JIT_ELASTIC: cmux#78472's land-judge replay (2026-12-14 00:12Z) read cmux-lane-host-linux, served by
        # lane-host-runners' per-job JIT runners (HOST-lhr-<8 hex>), as a fixed pool: p95 wait 12449 s, 222 jobs
        # backlog, while the live queue held 1 job with p90 wait 2 s
        def runner(name, status, busy=False):
            return {"name": name, "status": status, "busy": busy, "labels": [{"name": "cmux-lane-host-linux"}]}
        path = self.dir / "lhr.json"
        path.write_text(json.dumps({"runners": [
            runner("host-1-lhr-54967527", "online", busy=True),
            runner("host-2-lhr-0670352e", "online"),
            runner("host-2-lhr-85712932", "offline"),
            {"name": "cmux-mini-glaeda-2", "status": "online", "busy": False, "labels": [{"name": "mac-nightly"}]}]}))
        runners = routing_sim.load_census(str(path))
        jobs = [routing_sim.Job("ci-guards.yml", f"guard-status{i}", ("cmux-lane-host-linux",), 1.0) for i in range(5)]
        jobs += [routing_sim.Job("n.yml", f"nightly{i}", ("mac-nightly",), 1.0) for i in range(5)]
        out = routing_sim.replay(jobs, runners, {}, 40.0, 4.0)
        self.assertEqual(out["cmux-lane-host-linux"]["p95_wait_s"], routing_sim.OWNED_JIT_START_S)
        self.assertEqual(out["cmux-lane-host-linux"]["backlog_end"], 0)
        self.assertGreater(out["mac-nightly"]["p95_wait_s"], routing_sim.OWNED_JIT_START_S,
                           "a fixed runner, not a JIT one, still queues")

    def saturated_census(self) -> None:
        # shaped like the 2026-12-14 02:42Z census: cmux-linux served by owned one-job containers (HOST-oc-<8 hex>,
        # re-registered after each job, so a fixed pool), about 4 in 10 busy at census time, plus offline leftovers
        runners = [{"name": f"box-{i % 6}-oc-{i:08x}", "status": "online", "busy": i % 5 < 2,
                    "labels": [{"name": "self-hosted"}, {"name": "cmux-linux"}]} for i in range(165)]
        runners += [{"name": f"box-{i % 6}-oc-{0xff00 + i:08x}", "status": "offline", "busy": False,
                     "labels": [{"name": "self-hosted"}, {"name": "cmux-linux"}]} for i in range(60)]
        self.census.write_text(json.dumps({"runners": runners}))

    @staticmethod
    def jobs_workflow(prefix: str, n: int) -> str:
        jobs = "".join(f"  {prefix}{i}:\n    runs-on: {BROAD}\n    steps:\n      - run: true\n" for i in range(n))
        return f"name: {prefix}\non:\n  pull_request:\n    types: [opened, synchronize]\njobs:\n" + jobs

    def test_cmux78472_one_short_job_on_a_queue_the_base_cannot_drain_passes(self):
        # SATURATED_BASE: the base asks cmux-linux for about 3.7x its runners (220 jobs a push at 40 pushes an hour
        # on 165 runners); a head that adds one planning job read as backlog +125 and was refused
        self.saturated_census()
        busy = {"busy.yml": self.jobs_workflow("work", 160)}
        base = tree(self.dir / "base", BROAD, extra=busy)
        head = tree(self.dir / "head", BROAD, extra=dict(busy, **{"verdict.yml": self.jobs_workflow("plan", 1)}))
        rc, out = self.run_compare(base, head)
        self.assertEqual(rc, 0, out)

    def test_a_real_share_of_new_work_on_a_queue_the_base_cannot_drain_fails(self):
        self.saturated_census()
        busy = {"busy.yml": self.jobs_workflow("work", 160)}
        base = tree(self.dir / "base", BROAD, extra=busy)
        head = tree(self.dir / "head", BROAD, extra=dict(busy, **{"more.yml": self.jobs_workflow("extra", 9)}))
        rc, out = self.run_compare(base, head)
        self.assertEqual(rc, 1, out)
        self.assertIn("load: [cmux-linux]", out)

    def test_replay_is_fast(self):
        import time
        base = tree(self.dir / "base", BROAD, callers=80)
        head = tree(self.dir / "head", NARROW, callers=80)
        t = time.monotonic()
        self.run_compare(base, head, "--hours", "4")
        self.assertLess(time.monotonic() - t, 30)


class CancellationInterleavings(unittest.TestCase):
    """Explore a cross-ref shared job queue while PR workflows supersede each other."""

    def test_workflow_cancellation_preserves_only_completed_outputs(self):
        from itertools import product
        import sim

        for arrival, setup_duration, build_duration, slots in product(
                (2, 4, 6), (0, 1), (8, 16), (1, 2, 4)):
            with self.subTest(arrival=arrival, setup_duration=setup_duration,
                              build_duration=build_duration, slots=slots):
                workflow = {
                    "concurrency": {"group": "revision", "cancel-in-progress": True},
                    "jobs": {
                        "setup": {"runs-on": "linux"},
                        "build": {"needs": "setup", "runs-on": "linux"},
                        "consume": {"needs": "build", "runs-on": "linux",
                                    "if": "${{ always() && needs.build.outputs.digest != '' }}"},
                        "recover": {
                            "needs": ["setup", "build"], "runs-on": "linux",
                            "if": ("${{ always() && needs.build.result == 'cancelled' "
                                   "&& needs.setup.outputs.receipt == 'ready' "
                                   "&& needs.build.outputs.digest == '' }}"),
                        },
                    },
                }
                scenario = {
                    "name": "cancelled-output-receipts",
                    "runs": [
                        {"id": "old", "event": "push", "sha": "a" * 40},
                        {"id": "new", "event": "push", "sha": "b" * 40, "at": arrival},
                    ],
                    "jobs": {
                        "setup": {"result": "success", "duration": setup_duration,
                                  "outputs": {"receipt": "ready"}},
                        "build": {"result": "success", "duration": build_duration,
                                  "outputs": {"digest": "modeled-unfinished-artifact"}},
                    },
                    "runners": {"hosts": [{"served_labels": ["linux"], "slots": slots}]},
                }
                replay = sim.Sim(workflow, scenario, HERE.parents[1])
                replay.simulate()
                old, new = replay.runs
                self.assertEqual(old.jobs["setup"].outputs, {"receipt": "ready"})
                self.assertEqual(old.jobs["build"].result, "cancelled")
                self.assertEqual(old.jobs["build"].end, arrival)
                self.assertEqual(old.jobs["build"].outputs, {})
                self.assertEqual(old.jobs["consume"].result, "skipped")
                self.assertEqual(old.jobs["recover"].result, "success")
                self.assertEqual(new.jobs["build"].result, "success")
                self.assertEqual(new.jobs["consume"].result, "success")
                self.assertEqual(new.jobs["recover"].result, "skipped")
                self.assertFalse(replay.runner_claims)

    def test_superseded_waiters_never_run_or_occupy_a_queue_slot(self):
        from itertools import product
        import sim

        # 72 deterministic schedules, using the actual simulator's event loop,
        # expressions, runner capacity and concurrency bookkeeping. No sleep,
        # subprocess or production services. The first run holds the signer
        # group, while two older revisions of another ref are superseded.
        for queue_max, slots, duration, ready in product(
                (False, True), (1, 2, 4), (4, 9, 30), (0, 0.5, 2, 5)):
            with self.subTest(queue_max=queue_max, slots=slots, duration=duration, ready=ready):
                group = {"group": "shared-signer"}
                if queue_max:
                    group["queue"] = "max"
                workflow = {
                    "concurrency": {"group": "${{ github.ref }}", "cancel-in-progress": True},
                    "jobs": {"sign": {"runs-on": "mac-sign", "concurrency": group}},
                }
                scenario = {
                    "name": "cancelled-waiter",
                    "runs": [
                        {"id": "blocker", "event": "push", "ref": "refs/heads/other", "sha": "a" * 40},
                        *[{"id": f"rev-{i}", "event": "push", "ref": "refs/heads/pr", "sha": str(i) * 40,
                           "at": i, "jobs": {"sign": {"duration": 1}}} for i in (1, 2, 3)],
                    ],
                    "runners": {"hosts": [{"served_labels": ["mac-sign"], "slots": slots,
                                           "available_at": ready}]},
                    "durations": {"sign": duration},
                }
                replay = sim.Sim(workflow, scenario, HERE.parents[1])
                replay.simulate()
                blocker, old, middle, newest = [r.jobs["sign"] for r in replay.runs]
                self.assertEqual((blocker.start, blocker.end, blocker.result),
                                 (ready, ready + duration, "success"))
                for obsolete in (old, middle):
                    self.assertEqual((obsolete.start, obsolete.result), (None, "cancelled"))
                self.assertEqual((newest.start, newest.end, newest.result),
                                 (ready + duration, ready + duration + 1, "success"))
                self.assertEqual(replay.end_time, ready + duration + 1)
                self.assertFalse(replay.runner_claims)
                self.assertEqual(replay.runner_hosts[0]["occupied"], 0)
                for state in replay.groups.values():
                    self.assertIsNone(state["holder"])
                    self.assertFalse(state["pending"])


if __name__ == "__main__":
    unittest.main()
