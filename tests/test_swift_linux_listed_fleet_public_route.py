#!/usr/bin/env python3
"""Swift packages on Linux (listed) must reach the controller off the tailnet.

The listed group runs on `vars.CI_OVERFLOW_LINUX || 'cmux-linux'`, so on a push it can land on a
runner that is not on the tailnet (a Blacksmith VM). Its fleet client fetch went to the tailnet
controller only, failed there ("has no route to the controller", run 49078061578 job 150969174347),
and the job then ran every listed suite on that plain Linux VM. The Mac-only packages failed there
("no such module 'SwiftUI'"), were handed to the Mac fallback, sat in the Mac queue for the
whole job and went red with exit 124: the feat-cmux-next red from 2026-12-12 on.

The Mac fallback job already fetches through the public route with the run's OIDC token. This
test asserts the listed group's fetch step does the same, and passes the public URL on to the
fleet-suites step.
"""

from __future__ import annotations

import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/swift-linux-packages.yml"


def step(job: dict, name: str) -> dict:
    for s in job.get("steps", []):
        if s.get("name") == name:
            return s
    raise AssertionError(f"no step named {name!r}")


class ListedFleetPublicRoute(unittest.TestCase):
    def setUp(self) -> None:
        self.jobs = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]
        self.linux = next(j for j in self.jobs.values()
                          if any(s.get("id") == "fleet-suites" for s in j.get("steps", [])))

    def test_the_fetch_falls_back_to_the_public_route(self) -> None:
        run = step(self.linux, "Fetch the fleet client from the controller")["run"]
        self.assertIn("PUBLIC_MARK", run)
        self.assertIn("--public", run)
        self.assertIn("--tries", run)

    def test_the_public_route_reaches_the_fleet_suites(self) -> None:
        run = step(self.linux, "Fetch the fleet client from the controller")["run"]
        self.assertIn("public-route", run)
        self.assertIn("CMUX_CI_PUBLIC_URL", run)
        self.assertIn("GITHUB_ENV", run)

    def test_the_job_has_its_oidc_token(self) -> None:
        self.assertEqual(self.linux.get("permissions", {}).get("id-token"), "write")


if __name__ == "__main__":
    unittest.main()
