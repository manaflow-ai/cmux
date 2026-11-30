#!/usr/bin/env python3
"""scripts/ci/cmux_machine_channel_twin.py: a push takes an earlier same-tree-key push's build (TWIN_BUILD)."""

from __future__ import annotations

import importlib.util
import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("twin", ROOT / "scripts/ci/cmux_machine_channel_twin.py")
twin = importlib.util.module_from_spec(spec)
sys.modules["twin"] = twin
spec.loader.exec_module(twin)

X86, ARM = "x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl"
PREFIX = "machine-channel-"
SHA, P1, P2, P3 = "s" * 40, "a" * 40, "b" * 40, "c" * 40
PARENTS = {SHA: [P1, P2, P3]}


def job(target, status="completed", conclusion="success", lane=True):
    lane_part = " x86_64 lane 2" if lane else ""
    return {"name": f"build-machine-channel{lane_part} / build {target}", "status": status, "conclusion": conclusion}


class Fake:
    def __init__(self, runs=(), jobs=None, artifacts=None):
        self.runs, self.jobs, self.artifacts = list(runs), jobs or {}, artifacts or {}
        self.calls = []

    def __call__(self, path):
        self.calls.append(path)
        if path.startswith("actions/workflows/"):
            assert "branch=feat-cmux-next" in path and "event=push" in path, path
            return {"workflow_runs": self.runs}
        run = int(path.split("/")[2])
        if path.startswith(f"actions/runs/{run}/artifacts"):
            a = self.artifacts.get(run, [])
            a = a(len(self.calls)) if callable(a) else a
            return {"artifacts": [{"name": n} for n in a]}
        return {"jobs": self.jobs.get(run, [])}


def find(api, keys):
    return twin.find(api, SHA, key=lambda r: keys.get(r, ""), parents=lambda r: PARENTS.get(r, []))


class Find(unittest.TestCase):
    def test_takes_the_newest_same_key_ancestors_live_build(self):
        api = Fake(runs=[{"id": 10, "head_sha": P2}, {"id": 11, "head_sha": P1}],
                   jobs={11: [job(X86, status="in_progress", conclusion=None)], 10: [job(X86)]})
        self.assertEqual(find(api, {SHA: "k", P1: "k", P2: "k", P3: "k"}), 11)

    def test_passes_over_a_run_that_built_nothing(self):
        # P1's run took a twin or a PR head (no build job): P2's build is the one.
        api = Fake(runs=[{"id": 10, "head_sha": P2}, {"id": 11, "head_sha": P1}],
                   jobs={11: [{"name": "plan", "status": "completed", "conclusion": "success"}],
                         10: [job(X86, lane=False)]})
        self.assertEqual(find(api, {SHA: "k", P1: "k", P2: "k"}), 10)

    def test_a_failed_or_cancelled_build_is_not_taken(self):
        api = Fake(runs=[{"id": 11, "head_sha": P1}], jobs={11: [job(X86, conclusion="failure")]})
        self.assertIsNone(find(api, {SHA: "k", P1: "k"}))
        api = Fake(runs=[{"id": 11, "head_sha": P1}], jobs={11: [job(X86, conclusion="cancelled")]})
        self.assertIsNone(find(api, {SHA: "k", P1: "k"}))

    def test_stops_at_the_first_other_key(self):
        # P2 has another key: P3's build (same key as SHA again) is not this tree's.
        api = Fake(runs=[{"id": 13, "head_sha": P3}], jobs={13: [job(X86)]})
        self.assertIsNone(find(api, {SHA: "k", P1: "k", P2: "other", P3: "k"}))

    def test_a_merge_that_moved_an_input_builds_with_no_api_call(self):
        api = Fake()
        self.assertIsNone(find(api, {SHA: "k", P1: "other"}))
        self.assertEqual(api.calls, [])
        self.assertIsNone(find(api, {P1: "k"}))  # no key for SHA
        self.assertEqual(api.calls, [])

    def test_job_reads_are_bounded(self):
        runs = [{"id": i, "head_sha": P1} for i in range(20)]
        api = Fake(runs=runs, jobs={i: [] for i in range(20)})
        self.assertIsNone(find(api, {SHA: "k", P1: "k"}))
        self.assertEqual(sum("/jobs" in c for c in api.calls), twin.MAX_JOB_READS)

    def test_the_build_job_names(self):
        self.assertTrue(twin.build_job(X86).match(f"build-machine-channel x86_64 lane 3 / build {X86}"))
        self.assertTrue(twin.build_job(X86).match(f"build-machine-channel / build {X86}"))
        self.assertFalse(twin.build_job(X86).match(f"build-machine-channel / build {ARM}"))
        self.assertFalse(twin.build_job(X86).match(f"build-linux / build {X86}"))


def run_wait(api, targets, wait_s=1500):
    clock = [0.0]
    return twin.wait(api, 7, targets, PREFIX, wait_s, sleep=lambda s: clock.__setitem__(0, clock[0] + s),
                     now=lambda: clock[0])


class FindBeforeItsBuild(unittest.TestCase):
    """TWIN_BEFORE_ITS_BUILD: an ancestor's build counts before its build job is listed."""

    def clock(self):
        t = [0.0]
        return t, (lambda s: t.__setitem__(0, t[0] + s)), (lambda: t[0])

    def test_a_queued_lane_before_its_build_job_is_taken(self):
        api = Fake(runs=[{"id": 11, "head_sha": P1}],
                   jobs={11: [{"name": "does the machine channel need this commit", "status": "completed",
                               "conclusion": "success"},
                              {"name": "build-machine-channel x86_64 lane 1 / select binary targets",
                               "status": "queued", "conclusion": None}]})
        self.assertEqual(find(api, {SHA: "k", P1: "k"}), 11)

    def test_a_cancelled_lane_is_not_taken(self):
        api = Fake(runs=[{"id": 11, "head_sha": P1}],
                   jobs={11: [{"name": "build-machine-channel x86_64 lane 1 / select binary targets",
                               "status": "completed", "conclusion": "cancelled"}]})
        self.assertIsNone(find(api, {SHA: "k", P1: "k"}))

    def test_an_aarch64_lane_alone_is_not_an_x86_64_build(self):
        api = Fake(runs=[{"id": 11, "head_sha": P1}],
                   jobs={11: [{"name": "build-machine-channel aarch64 lane 0 / select binary targets",
                               "status": "queued", "conclusion": None}]})
        self.assertIsNone(find(api, {SHA: "k", P1: "k"}))

    def test_a_planning_ancestor_is_read_again_until_its_lane_shows(self):
        plan = {"name": "does the machine channel need this commit", "status": "in_progress", "conclusion": None}
        lane = {"name": "build-machine-channel x86_64 lane 0 / select binary targets", "status": "queued",
                "conclusion": None}
        reads = []

        class Api(Fake):
            def __call__(self, path):
                r = super().__call__(path)
                if "/jobs" in path:
                    reads.append(path)
                    return {"jobs": [plan] if len(reads) < 3 else [dict(plan, status="completed"), lane]}
                return r

        t, sleep, now = self.clock()
        api = Api(runs=[{"id": 11, "head_sha": P1}])
        got = twin.find(api, SHA, key=lambda r: {SHA: "k", P1: "k"}.get(r, ""),
                        parents=lambda r: PARENTS.get(r, []), sleep=sleep, now=now)
        self.assertEqual(got, 11)
        self.assertEqual(len(reads), 3)

    def test_a_planning_ancestor_is_waited_for_a_bounded_time(self):
        plan = {"name": "does the machine channel need this commit", "status": "in_progress", "conclusion": None}
        t, sleep, now = self.clock()
        api = Fake(runs=[{"id": 11, "head_sha": P1}], jobs={11: [plan]})
        got = twin.find(api, SHA, key=lambda r: {SHA: "k", P1: "k"}.get(r, ""),
                        parents=lambda r: PARENTS.get(r, []), sleep=sleep, now=now)
        self.assertIsNone(got)
        self.assertLessEqual(t[0], twin.PLAN_WAIT_S + twin.PLAN_POLL_S)
        self.assertLess(twin.PLAN_WAIT_S + 30, 120)  # inside the plan step's 120 s bound

    def test_the_plan_job_name_matches_the_workflow(self):
        wf = yaml.safe_load((ROOT / ".github/workflows/cmux-machine-channel.yml").read_text())
        self.assertEqual(wf["jobs"]["plan"]["name"], twin.PLAN_JOB)


class Wait(unittest.TestCase):
    def test_returns_once_every_artifact_is_there(self):
        names = [f"{PREFIX}cmux-tui-{X86}", f"{PREFIX}cmux-tui-{ARM}"]
        api = Fake(jobs={7: [job(X86, "in_progress", None), job(ARM, "in_progress", None)]},
                   artifacts={7: lambda n: names if n > 4 else names[:1]})
        self.assertEqual(run_wait(api, [X86, ARM]), 7)

    def test_x86_64_alone_needs_its_artifact_only(self):
        api = Fake(artifacts={7: [f"{PREFIX}cmux-tui-{X86}"]})
        self.assertEqual(run_wait(api, [X86]), 7)

    def test_a_build_that_ended_without_its_artifact_is_a_miss(self):
        api = Fake(jobs={7: [job(X86, conclusion="failure")]}, artifacts={7: []})
        self.assertIsNone(run_wait(api, [X86]))

    def test_an_artifact_trailing_the_jobs_end_is_taken(self):
        name = f"{PREFIX}cmux-tui-{X86}"
        api = Fake(jobs={7: [job(X86)]}, artifacts={7: lambda n: [name] if n > 1 else []})
        self.assertEqual(run_wait(api, [X86]), 7)

    def test_a_lane_superseded_before_its_build_is_a_miss(self):
        sel = {"name": "build-machine-channel x86_64 lane 0 / select binary targets", "status": "completed",
               "conclusion": "cancelled"}
        api = Fake(jobs={7: [sel]}, artifacts={7: []})
        self.assertIsNone(run_wait(api, [X86]))

    def test_a_lane_between_its_jobs_keeps_waiting(self):
        sel = {"name": "build-machine-channel x86_64 lane 0 / select binary targets", "status": "completed",
               "conclusion": "success"}
        name = f"{PREFIX}cmux-tui-{X86}"
        api = Fake(jobs={7: [sel]}, artifacts={7: lambda n: [name] if n > 4 else []})
        self.assertEqual(run_wait(api, [X86]), 7)

    def test_the_wait_is_bounded(self):
        api = Fake(jobs={7: [job(X86, "queued", None)]}, artifacts={7: []})
        self.assertIsNone(run_wait(api, [X86], wait_s=300))
        self.assertLessEqual(sum("/artifacts" in c for c in api.calls), 7)

    def test_a_refused_read_keeps_waiting(self):
        # WAIT_THROUGH_REFUSALS: run 46156562765's first read met the App's spent quota and its point never ran.
        name = f"{PREFIX}cmux-tui-{X86}"
        inner = Fake(jobs={7: [job(X86, "in_progress", None)]}, artifacts={7: lambda n: [name] if n > 6 else []})

        def api(path):
            if len(inner.calls) < 3:
                inner.calls.append(path)
                raise RuntimeError(f"{path}: HTTP 403: API rate limit exceeded for installation ID 1")
            return inner(path)

        self.assertEqual(run_wait(api, [X86]), 7)

    def test_a_read_refused_throughout_is_still_bounded(self):
        calls = []

        def api(path):
            calls.append(path)
            raise RuntimeError(f"{path}: HTTP 403: API rate limit exceeded")

        self.assertIsNone(run_wait(api, [X86], wait_s=300))
        self.assertLessEqual(len(calls), 7)


class Workflow(unittest.TestCase):
    def test_the_twin_is_wired_to_the_waiters_and_the_points(self):
        text = (ROOT / ".github/workflows/cmux-machine-channel.yml").read_text()
        jobs = yaml.safe_load(text)["jobs"]
        self.assertIn("twin_run", jobs["plan"]["outputs"])
        self.assertIn("cmux_machine_channel_twin.py find", text)
        for waiter, point in (("twin-x86_64", "point-x86_64"), ("twin-linux", "point-linux")):
            w = jobs[waiter]
            self.assertIn("needs.plan.outputs.twin_run != ''", w["if"])
            self.assertIn("needs.plan.outputs.twin_run", w["concurrency"]["group"])
            self.assertFalse(w["concurrency"]["cancel-in-progress"])
            self.assertEqual(w["permissions"], {"contents": "read", "actions": "read"})
            p = jobs[point]
            self.assertIn(waiter, p["needs"])
            self.assertIn(f"needs.{waiter}.outputs.from_run != ''", p["if"])
            dl = [s for s in p["steps"] if "download-artifact" in str(s.get("uses", ""))]
            self.assertTrue(dl and all(f"needs.{waiter}.outputs.from_run" in str(s["with"]["run-id"]) for s in dl))
        self.assertIn("--target aarch64-unknown-linux-musl", str(jobs["twin-linux"]["steps"]))
        self.assertNotIn("aarch64", str(jobs["twin-x86_64"]["steps"]))
        self.assertIn("needs.plan.outputs.twin_run != ''", jobs["machine-channel-journey-baseline"]["if"])

    def test_point_x86_64_needs_its_own_build_not_a_waiter(self):
        jobs = yaml.safe_load((ROOT / ".github/workflows/cmux-machine-channel.yml").read_text())["jobs"]
        p = jobs["point-x86_64"]
        # NO_SELF_WAITER: no runner polls for this run's own upload through the build.
        self.assertNotIn("self-x86_64", jobs)
        self.assertIn("build-x86_64", p["needs"])
        self.assertIn("needs.build-x86_64.result == 'success'", p["if"])
        dl = [s for s in p["steps"] if "download-artifact" in str(s.get("uses", ""))]
        self.assertTrue(dl and all(str(s["with"]["run-id"]).endswith("|| github.run_id }}") for s in dl))


if __name__ == "__main__":
    unittest.main()
