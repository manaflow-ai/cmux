#!/usr/bin/env python3
"""The Linux gate and routing jobs every pull request waits on read the Namespace overflow switch first.

Leo, 2026-12-06: "we should use more of these linux things we're sponsored now AND by blacksmith so we need to use
more of them if possible". On 2026-12-06 about 520 queued jobs asked for `cmux-linux`, the oldest ~45 min, and most of
the queue was small routing jobs (the docs-only gate, CI's `changes`, cmux-next path routing, the fast gates' compile
route and static checks, rust workspaces' plan, private-names, the superseded-run cancel) that need nothing an owned
host has: each checks out with actions/checkout off a cmux-runner-pool VM and needs no netem, KVM or host cache.

Each of them ends its runs-on on

    ... || vars.CI_OVERFLOW_LINUX_NS || vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}

so the repository variable CI_OVERFLOW_LINUX_NS (a Namespace label such as nscloud-ubuntu-24.04-amd64-4x8) moves them
to Namespace, CI_OVERFLOW_LINUX (Blacksmith) moves them when it alone is set, and with both unset they run on
`cmux-linux` as before. tests/test_ci_linux_runs_on_no_variable.py allows exactly this tail and no other variable.

A job dropped from the switch, or a tail rewritten without the Namespace clause, fails here.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"

NS_SWITCH = re.compile(r"\|\|\s*vars\.CI_OVERFLOW_LINUX_NS\s*\|\|\s*vars\.CI_OVERFLOW_LINUX\s*\|\|\s*'cmux-linux'\s*}}\s*$")

# workflow -> jobs that read the Namespace switch.
NS_JOBS: dict[str, tuple[str, ...]] = {
    "ci-pr-superseded-cancel.yml": ("cancel",),
    "ci.yml": ("changes",),
    "cmux-next-fast-gates.yml": ("compile-route", "static-checks"),
    "cmux-next.yml": ("path_route",),
    "docs-only-fallback.yml": ("gate",),
    "ios-link-ffi-cache-seed.yml": ("key",),
    "private-names.yml": ("check",),
    "rust-workspaces.yml": ("plan",),
}


def job_runs_on(text: str, job: str) -> str | None:
    body = re.search(rf"^  {re.escape(job)}:\n(.*?)(?=^  [\w-]+:\n|\Z)", text, re.S | re.M)
    if body is None:
        return None
    runs_on = re.search(r"^    runs-on: (.*)$", body.group(1), re.M)
    return runs_on.group(1).split(" #", 1)[0].strip() if runs_on else None


class LinuxOverflowNamespaceRead(unittest.TestCase):
    def test_listed_jobs_read_the_namespace_switch(self) -> None:
        for name, jobs in NS_JOBS.items():
            text = (WORKFLOWS / name).read_text(encoding="utf-8")
            for job in jobs:
                with self.subTest(workflow=name, job=job):
                    runs_on = job_runs_on(text, job)
                    self.assertIsNotNone(runs_on, f"{name}: job {job} or its runs-on is gone; update NS_JOBS")
                    self.assertRegex(runs_on, NS_SWITCH, f"{name}: job {job} must end its runs-on on "
                                     "`|| vars.CI_OVERFLOW_LINUX_NS || vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}`")

    def test_namespace_switch_is_read_only_where_listed(self) -> None:
        listed = {(name, job) for name, jobs in NS_JOBS.items() for job in jobs}
        for path in sorted(WORKFLOWS.glob("*.y*ml")):
            text = path.read_text(encoding="utf-8")
            if "CI_OVERFLOW_LINUX_NS" not in text:
                continue
            for job in re.findall(r"^  ([\w-]+):\n", text, re.M):
                runs_on = job_runs_on(text, job) or ""
                if "CI_OVERFLOW_LINUX_NS" in runs_on:
                    with self.subTest(workflow=path.name, job=job):
                        self.assertIn((path.name, job), listed, "a new job reads CI_OVERFLOW_LINUX_NS: read it for "
                                      "owned-host needs (netem, KVM, /var/lib/cmux-git with no fallback, host cache) "
                                      "and add it to NS_JOBS")

    def test_the_rule_sees_what_it_claims(self) -> None:
        fork = "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
        self.assertRegex(fork + "vars.CI_OVERFLOW_LINUX_NS || vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}", NS_SWITCH)
        self.assertNotRegex(fork + "vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}", NS_SWITCH)
        self.assertNotRegex(fork + "vars.CI_OVERFLOW_LINUX_NS || 'cmux-linux' }}", NS_SWITCH)


if __name__ == "__main__":
    unittest.main()
