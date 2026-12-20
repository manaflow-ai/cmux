#!/usr/bin/env python3
"""A light Nightly job never waits in an xl label's queue.

On 2026-12-10, a run's supersede and source jobs sat 7-10 min on cmux-need-xl
(p90 wait 11 min, the owned Linux pool serving past its bound) before the build
could start. That queue alone used a third of NIGHTLY's 30 min landing-to-publish
target. A secret-free job bounded at 20 min or less does light work (a gh call, a
verdict); it runs on the Nightly's own control runner (*nightly-control-runner:
vars.CI_NIGHTLY_ONLY_RUNNER, glaeda-nightly-only-m4pro, owned and nightly-only, never
Blacksmith: tests/test_nightly_never_blacksmith.py), never on a label sized and queued
for builds. A light job that holds a secret (an R2 key) keeps the Nightly's reserved
Linux label, the one secret jobs may take (tests/test_nightly_trusted_routing.py
HOSTED_SECRET_JOBS); moving it would widen where that secret runs.
"""
import re
import unittest
from pathlib import Path

from functools import lru_cache

import yaml

ROOT = Path(__file__).resolve().parents[1]
_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
_YAML_DUMPER = getattr(yaml, "CDumper", yaml.Dumper)
NIGHTLY = ROOT / ".github" / "workflows" / "nightly.yml"


@lru_cache(maxsize=1)
def _nightly_jobs() -> dict:
    return yaml.load(NIGHTLY.read_text(), Loader=_YAML_SAFE_LOADER)["jobs"]


LIGHT_MINUTES = 20
XL = re.compile(r"(need-xl|-xl\b|-xl-|32vcpu)")


def minutes(job):
    raw = str(job.get("timeout-minutes", ""))
    digits = re.findall(r"\d+", raw)
    return int(digits[0]) if len(digits) == 1 else None


def light_jobs():
    jobs = _nightly_jobs()
    for name, job in jobs.items():
        if "uses" in job or "secrets." in yaml.dump(job, Dumper=_YAML_DUMPER):
            continue
        m = minutes(job)
        if m is not None and m <= LIGHT_MINUTES:
            yield name, str(job.get("runs-on", ""))


class LightNightlyJobsAreNotXl(unittest.TestCase):
    def test_some_light_jobs_exist(self):
        self.assertTrue(list(light_jobs()))

    def test_no_light_job_runs_on_an_xl_label(self):
        bad = [(n, r) for n, r in light_jobs() if XL.search(r)]
        self.assertEqual(bad, [], "light Nightly jobs on an xl label; give them *nightly-control-runner")

    def test_the_named_light_jobs_take_the_light_label(self):
        jobs = _nightly_jobs()
        for name in (
            "supersede-queued-nightly-next",
            "macos-matrix-due",
            "macos-matrix-retry-route",
            "macos-matrix-nightly",
        ):
            self.assertIn("CI_NIGHTLY_ONLY_RUNNER", str(jobs[name]["runs-on"]), name)


if __name__ == "__main__":
    unittest.main()
