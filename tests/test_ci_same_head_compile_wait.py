#!/usr/bin/env python3
"""compile (changed cmux-tui crates) waits for an older run's compile of the same head, then reuses its result.

#70747 compiled its head twice (push, then ready-to-land), and the landing tier waited behind the second compile.
same_head_compile_wait.py finds the same job of an OLDER in-progress pull_request run on the head and waits for it,
bounded; the workflow runs it before the job's result lookup, on a pull request only.
"""
from __future__ import annotations

import importlib.util
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
try:
    import yaml
except ImportError:  # the repository's vendored copy
    sys.path.insert(0, str(ROOT / "scripts/ci/_vendor"))
    import yaml

spec = importlib.util.spec_from_file_location("same_head_compile_wait", ROOT / "scripts/ci/same_head_compile_wait.py")
wait_mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(wait_mod)

JOB = "cmux-next fast gates / compile (changed cmux-tui crates)"
WAIT_STEP = "Wait for an older run's compile of this head"


def api(runs, jobs, job_states=None):
    calls = []

    def get(path):
        calls.append(path)
        if "/actions/runs?" in path:
            return {"workflow_runs": runs}
        if path.endswith("/jobs?filter=latest&per_page=100"):
            return {"jobs": jobs.get(int(path.split("/runs/")[1].split("/")[0]), [])}
        if "/actions/jobs/" in path:
            states = job_states[int(path.rsplit("/", 1)[1])]
            state = states.pop(0) if len(states) > 1 else states[0]
            return state if isinstance(state, dict) else {"status": state, "conclusion": "success"}
        return None
    return get, calls


def running_job(job_id, *steps):
    return {"id": job_id, "name": JOB, "status": "in_progress", "steps": list(steps)}


def completed_step(name, conclusion):
    return {"name": name, "status": "completed", "conclusion": conclusion}


class InFlightTest(unittest.TestCase):
    def test_only_an_older_pull_request_runs_running_compile_counts(self):
        runs = [{"id": 10, "event": "pull_request"}, {"id": 30, "event": "pull_request"},
                {"id": 11, "event": "push"}, {"id": 12, "event": "pull_request"}]
        jobs = {10: [{"id": 100, "name": JOB, "status": "in_progress"},
                     {"id": 101, "name": "cmux-next fast gates / compile route", "status": "in_progress"}],
                12: [{"id": 120, "name": JOB, "status": "completed"}],
                30: [{"id": 300, "name": JOB, "status": "in_progress"}]}
        get, _calls = api(runs, jobs)
        found = wait_mod.in_flight("o/r", "a" * 40, 20, wait_mod.JOB, get)
        self.assertEqual([j["id"] for j in found], [100])

    def test_an_unread_answer_is_no_wait(self):
        self.assertEqual(wait_mod.in_flight("o/r", "a" * 40, 20, wait_mod.JOB, lambda _p: None), [])

    def test_it_waits_only_on_jobs_that_can_still_publish(self):
        runs = [{"id": run, "event": "pull_request"} for run in range(10, 14)]
        primary = completed_step("Compile the changed cmux-tui crates and their dependents", "success")
        jobs = {
            10: [running_job(100, primary)],
            11: [running_job(110, {"name": WAIT_STEP, "status": "in_progress"})],
            12: [running_job(120, primary, completed_step("Finish the compile at -j1 after a memory kill", "failure"))],
            13: [running_job(130, primary, completed_step(wait_mod.LAST_RECEIPT_STEP, "success"))],
        }
        get, _ = api(runs, jobs)
        # An in-progress wait step can still be inspecting peers before compiling.
        self.assertEqual([job["id"] for job in wait_mod.in_flight("o/r", "a" * 40, 20, wait_mod.JOB, get)], [100, 110])


class WaitTest(unittest.TestCase):
    def test_it_waits_until_the_older_compile_completes(self):
        get, _ = api([], {}, {100: ["in_progress", "in_progress", "completed"]})
        slept = []
        said = wait_mod.wait("o/r", [{"id": 100, "run": 10}], 900, 45, get, slept.append, clock=lambda: 0.0)
        self.assertEqual(said, "finished")
        self.assertEqual(slept, [45, 45])

    def test_it_stops_before_job_cleanup_when_the_receipt_cannot_change(self):
        compile_name = "Compile the changed cmux-tui crates and their dependents"
        for last_step in (completed_step(compile_name, "failure"),
                          completed_step(wait_mod.LAST_RECEIPT_STEP, "success"),
                          completed_step(wait_mod.LAST_RECEIPT_STEP, "skipped")):
            with self.subTest(step=last_step):
                get, _ = api([], {}, {100: [running_job(100), running_job(100, last_step)]})
                slept = []
                said = wait_mod.wait("o/r", [{"id": 100, "run": 10}], 900, 45, get, slept.append, clock=lambda: 0.0)
                self.assertEqual(said, "finished")
                self.assertEqual(slept, [45])

    def test_it_stops_at_the_bound(self):
        get, _ = api([], {}, {100: ["in_progress"]})
        t = [0.0]

        def sleep(s):
            t[0] += s
        said = wait_mod.wait("o/r", [{"id": 100, "run": 10}], 100, 45, get, sleep, clock=lambda: t[0])
        self.assertEqual(said, "timed out")
        self.assertLessEqual(t[0], 100)


class WorkflowTest(unittest.TestCase):
    def test_the_wait_runs_before_the_lookup_on_a_pull_request_only(self):
        doc = yaml.safe_load((ROOT / ".github/workflows/cmux-next-fast-gates.yml").read_text(encoding="utf-8"))
        job = doc["jobs"]["compile-rust"]
        steps = job["steps"]
        names = [s.get("name") for s in steps]
        at = names.index(WAIT_STEP)
        self.assertLess(at, names.index("Reuse a green compile of this merged tree"))
        compile_names = {s["name"] for s in steps if s.get("id") in {"compile", "compile-serial"}}
        self.assertEqual(compile_names, wait_mod.COMPILE_STEPS)
        last_receipt = next(s for s in steps if s.get("with", {}).get("mode") == "save"
                            and s["with"].get("job") == "compile-rust-inputs")
        self.assertEqual(last_receipt["name"], wait_mod.LAST_RECEIPT_STEP)
        step = steps[at]
        self.assertIn("github.event_name == 'pull_request'", step["if"])
        self.assertTrue(step["continue-on-error"])
        self.assertIn("--max-wait 900", step["run"])
        # The wait fits its step bound, and the job keeps room for a full compile after it.
        self.assertGreater(int(step["timeout-minutes"]) * 60, 900)


if __name__ == "__main__":
    unittest.main()
