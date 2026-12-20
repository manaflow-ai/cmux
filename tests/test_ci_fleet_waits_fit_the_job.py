#!/usr/bin/env python3
"""Detector: a workflow step that waits on a fleet step never waits past its own job's timeout-minutes.

`ci-client.py run --timeout T --queue-timeout Q` waits up to Q in the queue and then T for the run. When
T + Q is longer than the job, the runner kills the step mid-wait: the job reads "cancelled", every verdict
and log the step would have printed is lost, and what came after it (a summary, a handoff) never runs.
2026-11-29: swift-linux-packages' listed group sent 36 suites, eight at a time, each with 2400 + 2400 s,
inside a 45 min job; run 46240468346 was cut at 45 min with no verdict, 18 runner-hours a day of such cuts.

The rule, for every `ci-client.py run` in a job with timeout-minutes (the largest number in an expression):
- literal waits fit: T + Q <= timeout-minutes * 60; or
- the step budgets from the job's clock: it names JOB_STARTED_AT or JOB_END_EPOCH, and the JOB_MINUTES it
  states equals the job's timeout-minutes.
KNOWN_DEBT lists steps not converted yet; it may only shrink. The second class here is the FFI seed's Mac
build: a fresh-workspace Mac compiled every crate cold and was cut at 45 min (job 141272505230), so the seed
builds in a warm host slot (scripts/ci/ios_ffi_cache.py build) with room for one cold build.
Run: python3 tests/test_ci_fleet_waits_fit_the_job.py
"""
from __future__ import annotations

import functools
import re
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github/workflows"
CALL = re.compile(r"ci-client\.py\"? run(?:[^\n]*\\\n)*[^\n]*")
TIMEOUT = re.compile(r"--timeout[ =]+(\d+)\b")
QUEUE = re.compile(r"--queue-timeout[ =]+(\d+)\b")
CLOCK = re.compile(r"JOB_STARTED_AT|JOB_END_EPOCH")
KNOWN_DEBT: dict[str, str] = {}


def job_minutes(job: dict) -> int | None:
    t = job.get("timeout-minutes")
    if isinstance(t, int):
        return t
    nums = [int(n) for n in re.findall(r"\b(\d+)\b", str(t or ""))]
    return max(nums) if nums else None


def violations(workflow: dict) -> list[str]:
    bad = []
    for name, job in (workflow.get("jobs") or {}).items():
        minutes = job_minutes(job)
        if minutes is None:
            continue
        for step in job.get("steps") or []:
            run = step.get("run") or ""
            calls = CALL.findall(run)
            if not calls:
                continue
            where = f"{name}: {step.get('name') or step.get('id')}"
            if CLOCK.search(run):
                stated = (step.get("env") or {}).get("JOB_MINUTES")
                if stated is not None and int(stated) != minutes:
                    bad.append(f"{where}: JOB_MINUTES {stated} != timeout-minutes {minutes}")
                continue
            for call in calls:
                t, q = TIMEOUT.search(call), QUEUE.search(call)
                total = (int(t.group(1)) if t else 0) + (int(q.group(1)) if q else 0)
                if total > minutes * 60:
                    bad.append(f"{where}: waits up to {total} s in a {minutes} min job")
    return bad


_YAML_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


@functools.lru_cache(maxsize=1)
def _scan_cached() -> tuple[tuple[str, tuple[str, ...]], ...]:
    found: list[tuple[str, tuple[str, ...]]] = []
    for wf in sorted(WORKFLOWS.glob("*.yml")):
        raw = wf.read_text(encoding="utf-8")
        if "\\" not in raw and "ci-client.py" not in raw:
            continue
        bad = violations(yaml.load(raw, Loader=_YAML_LOADER) or {})
        if bad:
            found.append((wf.name, tuple(bad)))
    return tuple(found)


def scan() -> dict[str, list[str]]:
    return {name: list(bad) for name, bad in _scan_cached()}


class FleetWaitsFitTheJob(unittest.TestCase):
    def test_no_fleet_wait_outlives_its_job(self):
        new = {f: b for f, b in scan().items() if f not in KNOWN_DEBT}
        self.assertEqual(new, {}, "a fleet wait can outlive its job's timeout-minutes: budget it from the job's "
                         "clock (JOB_STARTED_AT, see swift-linux-packages.yml) or shorten it")

    def test_known_debt_only_shrinks(self):
        found = scan()
        self.assertEqual(sorted(f for f in KNOWN_DEBT if f not in found), [])

    def test_the_detector_sees_an_overlong_wait(self):
        step = {"name": "s", "run": 'python3 "$c/ci-client.py" run --class light \\\n  --timeout 2400 --queue-timeout 2400\n'}
        wf = {"jobs": {"j": {"timeout-minutes": "${{ matrix.x && 45 || 30 }}", "steps": [step]}}}
        self.assertEqual(len(violations(wf)), 1)
        wf["jobs"]["j"]["timeout-minutes"] = 90
        self.assertEqual(violations(wf), [])
        clocked = dict(step, run="deadline=$((JOB_STARTED_AT + JOB_MINUTES * 60))\n" + step["run"], env={"JOB_MINUTES": "45"})
        wf = {"jobs": {"j": {"timeout-minutes": 45, "steps": [clocked]}}}
        self.assertEqual(violations(wf), [])
        wf["jobs"]["j"]["timeout-minutes"] = 30
        self.assertEqual(len(violations(wf)), 1)

    def test_swift_listed_suites_budget_from_the_job_clock(self):
        wf = yaml.load((WORKFLOWS / "swift-linux-packages.yml").read_text(encoding="utf-8"), Loader=_YAML_LOADER)
        # The Mac fallback is "mac-fallback-fleet" once it runs on the gateway (cmux#78568); "mac-fallback" before.
        fallback = next(j for j in ("mac-fallback-fleet", "mac-fallback") if j in wf["jobs"])
        for job, step_id in (("swift-linux-packages", "fleet-suites"), (fallback, None)):
            steps = wf["jobs"][job]["steps"]
            names = [s.get("name") for s in steps]
            clock = names.index("Job clock")
            fleet = next(i for i, s in enumerate(steps) if CALL.search(s.get("run") or ""))
            self.assertLess(clock, fleet, job)
            self.assertIn("JOB_STARTED_AT=$(date +%s)", steps[clock]["run"])
            # The wait is bounded, TERM first: GNU timeout on Linux, scripts/ci/timeout.sh where runs-on can be a Mac (#68328).
            self.assertRegex(steps[fleet]["run"], r"timeout -s TERM|scripts/ci/timeout\.sh --kill-after=", job)
            # A base push asks the fleet's base-verdict class and a pull request keeps pr (cmux#82412, cmux#82517):
            # at pr a base run's rows sat "still queued after 30 min" and ended exit 124 having run nothing.
            # tests/test_swift_linux_packages.py runs both events through a stand-in client.
            self.assertIn("priority=pr", steps[fleet]["run"], job)
            self.assertIn("priority=base-verdict", steps[fleet]["run"], job)
            self.assertIn('--priority "$class"', steps[fleet]["run"], job)
        fallback_run = next(s["run"] for s in wf["jobs"][fallback]["steps"] if CALL.search(s.get("run") or ""))
        # The row's budget is the controller deadline, so a busy Mac queue cannot outlive the job.
        self.assertIn('--deadline "${budget}s"', fallback_run)


class FfiSeedMacBuildsWarm(unittest.TestCase):
    def test_seed_mac_builds_in_a_warm_slot_with_room_for_one_cold_build(self):
        mac = yaml.load((WORKFLOWS / "ios-link-ffi-cache-seed.yml").read_text(encoding="utf-8"), Loader=_YAML_LOADER)["jobs"]["mac"]
        self.assertGreaterEqual(mac["timeout-minutes"], 60)
        build = next(s for s in mac["steps"] if s.get("name") == "Build CmuxMobileLinkFFI.xcframework")
        self.assertIn("scripts/ci/ios_ffi_cache.py build", build["run"])
        self.assertIn("CMUX_CI_CACHE_DIR", build["run"])
        self.assertIn('exit "$code"', build["run"])


if __name__ == "__main__":
    unittest.main()
