"""A job that puts gh_budget_wait.sh on PATH caps its rate-limit wait inside the job's own timeout.

Unset, gh_budget_wait.sh waits up to 3600 s for a spent API hour. In a job with a shorter timeout-minutes,
one rate-limited gh call sleeps until GitHub kills the job, and the job reads as a cancelled red instead of a
bounded failure or a pass. On 2026-11-29 the gallery advisory comment job (timeout 10 min) was cancelled twice
on cmux#39287 that way: "Post the baseline check" printed its verdict, then its status POST slept in the shim
until the job bound (runs 46225855444, jobs 141231665975 and 141244168216). Earlier fixes capped one step at a
time (cmux#66160, the hot-verify look dispatch); this checks every workflow, so a new short job cannot regress.

In a job shorter than an hour, every run step after the install must see GH_BUDGET_WAIT_MAX_SECONDS (its own env,
the job's or the workflow's) below the job's timeout, so a spent hour ends the call, not the job.
"""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

import yaml

sys.path.insert(0, str(Path(__file__).resolve().parent))
import workflow_jobs  # noqa: E402

WORKFLOWS = Path(__file__).resolve().parents[1] / ".github/workflows"
DEFAULT_WAIT_S = 3600


def installs_shim(job: dict) -> bool:
    return any(
        "gh_budget_wait.sh" in str(step.get("run", "")) and "--install" in str(step.get("run", ""))
        for step in job.get("steps") or []
        if isinstance(step, dict)
    )


def steps_after_install(job: dict) -> list[dict]:
    steps = [step for step in job.get("steps") or [] if isinstance(step, dict)]
    first = next(i for i, step in enumerate(steps)
                 if "gh_budget_wait.sh" in str(step.get("run", "")) and "--install" in str(step.get("run", "")))
    return [step for step in steps[first + 1:] if "run" in step]


_YAML_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def offenders() -> list[str]:
    found = []
    for path in sorted(WORKFLOWS.glob("*.y*ml")):
        raw = path.read_text(encoding="utf-8")
        if "\\" not in raw and "gh_budget_wait.sh" not in raw:
            continue
        doc = yaml.load(raw, Loader=_YAML_LOADER) or {}
        for name, job in (doc.get("jobs") or {}).items():
            if not isinstance(job, dict) or not installs_shim(job):
                continue
            minutes = job.get("timeout-minutes")
            if not isinstance(minutes, int) or minutes * 60 >= DEFAULT_WAIT_S:
                continue  # an expression, or an hour-long publish job that waits out a whole reset on purpose
            env = workflow_jobs.effective_env(doc, job)
            for step in steps_after_install(job):
                raw = {**env, **(step.get("env") or {})}.get("GH_BUDGET_WAIT_MAX_SECONDS")
                cap = int(raw) if str(raw).isdigit() else DEFAULT_WAIT_S
                if cap >= minutes * 60:
                    found.append(f"{path.name}:{name}:{step.get('name')}: timeout {minutes} min, "
                                 f"wait cap {raw or 'unset (3600 s)'}")
    return found


class WaitFitsTheJob(unittest.TestCase):
    def test_every_short_job_that_installs_the_shim_caps_its_wait(self) -> None:
        self.assertEqual(offenders(), [])

    def test_the_gallery_comment_job_is_covered(self) -> None:
        doc = yaml.load((WORKFLOWS / "gallery-advisory.yml").read_text(encoding="utf-8"), Loader=_YAML_LOADER)
        job = doc["jobs"]["comment"]
        self.assertTrue(installs_shim(job))
        self.assertLess(int(workflow_jobs.effective_env(doc, job)["GH_BUDGET_WAIT_MAX_SECONDS"]), job["timeout-minutes"] * 60)


if __name__ == "__main__":
    unittest.main()
