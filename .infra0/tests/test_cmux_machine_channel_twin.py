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



def overlay_lay(step: dict) -> bool:
    """Recognize the inline scripts action (the ci-infra-overlay artifact form is retired, cmux#82568)."""
    inputs = step.get("with") or {}
    return (step.get("uses") == "./.github/actions/ci-infra-lay" and inputs.get("what", "scripts") == "scripts"
            and inputs.get("path") == "scripts/ci")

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

    def test_a_lane_still_pending_for_its_group_is_taken(self):
        # PENDING_LANE: run 46564034373's lane 1 listed only its caller while it waited, no build TARGET job.
        for name in ("build-machine-channel x86_64 lane 1", "build-machine-channel x86_64 lane 1 / select binary targets"):
            api = Fake(runs=[{"id": 11, "head_sha": P1}], jobs={11: [{"name": name, "status": "pending", "conclusion": None}]})
            self.assertEqual(find(api, {SHA: "k", P1: "k"}), 11, name)

    def test_an_ended_lane_with_no_build_or_an_aarch64_lane_is_not_taken(self):
        for j in ({"name": "build-machine-channel x86_64 lane 1 / select binary targets", "status": "completed",
                   "conclusion": "skipped"},
                  {"name": "build-machine-channel x86_64 lane 1", "status": "completed", "conclusion": "cancelled"},
                  {"name": "build-machine-channel aarch64 lane 1", "status": "queued", "conclusion": None}):
            api = Fake(runs=[{"id": 11, "head_sha": P1}], jobs={11: [j]})
            self.assertIsNone(find(api, {SHA: "k", P1: "k"}), j)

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


class OneLook(unittest.TestCase):
    """TWIN_NO_WAITER: the plan's `wait --wait 0` is one look, never a sleep."""

    def test_a_running_build_is_one_look_and_nothing(self):
        slept = []
        api = Fake(jobs={7: [job(X86, "in_progress", None)]}, artifacts={7: []})
        self.assertIsNone(twin.wait(api, 7, [X86], PREFIX, 0, sleep=slept.append, now=lambda: 0.0))
        self.assertEqual(slept, [])
        self.assertEqual(sum("/artifacts" in c for c in api.calls), 1)

    def test_a_done_build_is_taken_at_once(self):
        api = Fake(artifacts={7: [f"{PREFIX}cmux-tui-{X86}"]})
        self.assertEqual(twin.wait(api, 7, [X86], PREFIX, 0, sleep=lambda s: self.fail("slept"), now=lambda: 0.0), 7)


class NewestSameKey(unittest.TestCase):
    # tip first: t3 t2 t1 a p (a is the build's commit)
    LINE = ["t3", "t2", "t1", "a", "p"]

    def head(self, keys, sha="a", tip="t3"):
        line = self.LINE[self.LINE.index(tip):]
        return twin.newest_same_key(sha, tip, keys.get, lambda rev: line[line.index(rev) + 1:])

    def test_points_the_newest_twin(self):
        self.assertEqual(self.head({"t3": "k", "t2": "k", "t1": "k", "a": "k", "p": "j"}), "t3")

    def test_stops_at_the_first_commit_that_moved_an_input(self):
        self.assertEqual(self.head({"t3": "k", "t2": "m", "t1": "k", "a": "k", "p": "j"}), "t1")
        self.assertEqual(self.head({"t3": "k", "t2": "k", "t1": "m", "a": "k"}), "a")

    def test_the_tip_itself(self):
        self.assertEqual(self.head({"a": "k"}, tip="a"), "a")

    def test_a_commit_off_the_line_points_itself(self):
        self.assertEqual(self.head({"t3": "k", "x": "k"}, sha="x"), "x")

    def test_an_unreadable_key_points_itself(self):
        self.assertEqual(self.head({"t3": "", "t2": "", "t1": "", "a": ""}), "a")


class Workflow(unittest.TestCase):
    def test_a_twin_holds_no_runner_waiting(self):
        text = (ROOT / ".github/workflows/cmux-machine-channel.yml").read_text()
        jobs = yaml.safe_load(text)["jobs"]
        out = jobs["plan"]["outputs"]
        for k in ("twin_run", "twin_x86_64_from", "twin_linux_from"):
            self.assertIn(k, out)
        self.assertIn("cmux_machine_channel_twin.py find", text)
        self.assertIn('cmux_machine_channel_twin.py wait "$twin_run" "${targets[@]}" --wait 0', text)
        # No job waits for another run's build (TWIN_NO_WAITER): every step that calls `wait` is the plan's.
        for name, j in jobs.items():
            if name != "plan":
                self.assertNotIn("cmux_machine_channel_twin.py wait", str(j.get("steps", "")), name)
        for out_key, point in (("twin_x86_64_from", "point-x86_64"), ("twin_linux_from", "point-linux")):
            p = jobs[point]
            self.assertFalse([n for n in p["needs"] if n.startswith("twin")])
            self.assertIn(f"needs.plan.outputs.{out_key} != ''", p["if"])
            dl = [s for s in p["steps"] if "download-artifact" in str(s.get("uses", "")) and not overlay_lay(s)]
            self.assertTrue(dl and all(f"needs.plan.outputs.{out_key}" in str(s["with"]["run-id"]) for s in dl))
            step = [s for s in p["steps"] if s.get("id") == "point"]
            self.assertEqual(len(step), 1)
            run = step[0]["run"]
            # The ancestor points the newest twin, and every point script reads that commit as GITHUB_SHA.
            self.assertIn('cmux_machine_channel_twin.py head "$GITHUB_SHA" --tip FETCH_HEAD', run)
            self.assertIn("--no-recurse-submodules", run)
            self.assertLess(run.index('export GITHUB_SHA="$commit"'), run.index("cmux-machine-linux-bytes.sh early"))
            self.assertIn('--format=%ct "$GITHUB_SHA"', run)
        for point in ("point-x86_64", "point-linux"):
            self.assertEqual(jobs[point]["outputs"]["commit"], "${{ steps.point.outputs.commit }}")
        roll = jobs["request-image-roll"]["steps"][-1]
        self.assertEqual(roll["env"]["COMMIT"], "${{ needs.point-x86_64.outputs.commit || github.sha }}")
        self.assertIn('-f commit="$COMMIT"', roll["run"])
        self.assertIn("needs.plan.outputs.twin_run != ''", jobs["machine-channel-journey-baseline"]["if"])

    def test_point_x86_64_needs_its_own_build_not_a_waiter(self):
        jobs = yaml.safe_load((ROOT / ".github/workflows/cmux-machine-channel.yml").read_text())["jobs"]
        p = jobs["point-x86_64"]
        # NO_SELF_WAITER: no runner polls for this run's own upload through the build.
        self.assertNotIn("self-x86_64", jobs)
        self.assertIn("build-x86_64", p["needs"])
        self.assertIn("needs.build-x86_64.result == 'success'", p["if"])
        dl = [s for s in p["steps"] if "download-artifact" in str(s.get("uses", "")) and not overlay_lay(s)]
        self.assertTrue(dl and all(str(s["with"]["run-id"]).endswith("|| github.run_id }}") for s in dl))


if __name__ == "__main__":
    unittest.main()
