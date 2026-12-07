#!/usr/bin/env python3
"""A secret-free Docker job (a job container or service containers) falls back to Blacksmith, never to an owned label.

Leo, 2026-12-07, with Docker jobs queued for hours on a label no runner served: "we need to be running
overflows/etc on blacksmith and namespace for these linux things". He also
ruled that Namespace never ranks above our own dedicated servers.

Our dedicated Linux servers stay off the docker group, so a Docker job cannot run there. Its runs-on reads the
overflow switch first (CI_OVERFLOW_LINUX, as before), then CI_DOCKER_LINUX (set it to a Namespace label to move
Docker jobs there when Blacksmith cannot take them), then the ephemeral_only linux_4 pool,
whose live value is Blacksmith 4 vCPU (.github/runners.json; a one-job VM with Docker). The default Linux route is not
touched: only jobs with a container or services change, and Namespace is never a literal default.

Jobs that hold a secret stay owned-only (tests/test_ci_overflow_holds_no_secret.py), and jobs that shape a link
with tc netem keep cmux-has-netem.
"""
from __future__ import annotations

import unittest
from pathlib import Path

import yaml

from test_ci_overflow_holds_no_secret import secret_held

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
DOCKER_TAIL = "vars.CI_OVERFLOW_LINUX || vars.CI_DOCKER_LINUX || fromJSON(vars.RUNNER_POOLS).linux_4 }}"


def docker_jobs() -> list[tuple[str, str, str, str | None]]:
    found = []
    for path in sorted(WORKFLOWS.glob("*.y*ml")):
        workflow = yaml.safe_load(path.read_text(encoding="utf-8")) or {}
        for name, job in (workflow.get("jobs") or {}).items():
            if not isinstance(job, dict) or not ("container" in job or "services" in job):
                continue
            runs_on = job.get("runs-on")
            if isinstance(runs_on, str):
                found.append((path.name, name, runs_on, secret_held(workflow, job)))
    return found


def falls_back_to_owned(runs_on: str) -> bool:
    return "cmux-has-docker" in runs_on or "cmux-has-netem" in runs_on


class DockerJobsOverflowToBlacksmithTests(unittest.TestCase):
    def test_scan_is_not_vacuous(self) -> None:
        moved = [job for job in docker_jobs() if DOCKER_TAIL in job[2]]
        self.assertGreaterEqual(len(moved), 10, moved)

    def test_secret_free_docker_jobs_fall_back_to_blacksmith(self) -> None:
        stuck = [
            f"{wf}:{name}"
            for wf, name, runs_on, held in docker_jobs()
            if held is None and falls_back_to_owned(runs_on)
        ]
        self.assertEqual(stuck, [], "a secret-free Docker job waits on an owned Docker label; end its runs-on with " + DOCKER_TAIL)

    def test_secret_holders_do_not_move(self) -> None:
        moved = [f"{wf}:{name} ({held})" for wf, name, runs_on, held in docker_jobs() if held and DOCKER_TAIL in runs_on]
        self.assertEqual(moved, [])

    def test_namespace_is_never_a_literal_default(self) -> None:
        for wf, name, runs_on, _ in docker_jobs():
            self.assertNotIn("nscloud", runs_on, f"{wf}:{name}")


if __name__ == "__main__":
    unittest.main()
