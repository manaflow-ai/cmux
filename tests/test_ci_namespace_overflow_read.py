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

These small gate and routing jobs are the only exception to owned-first. Leo, 2026-12-06: "DO NOT FUCKING PUT
NAMESPACE ABOVE OUR OWN DEDICATED SERVERS EVERY TIME" and "IF SMALL GATE JOBS HAVE BEEN RUNNING FINE ON NAMESPACE
AND/OR WOULD BE FINE ON BLACKSMITH THEN KEEP THEM THERE". Every other Linux job takes our own pool first and reaches a
vendor only through the overflow switch (RFD 0105's owned-first ladder; RFD 0106: GitHub dispatches, we schedule), so a
runs-on that names a Namespace label outright (nscloud-..., namespace-profile-...) fails here, as does a Namespace
macOS label anywhere ("NOT FOR ITS FUCKING MAC").
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"

# A Namespace runner label written into a runs-on: it would put the vendor ahead of our own pool.
NS_LITERAL = re.compile(r"(?<![\w-])(?:nscloud-[\w.-]+|namespace-profile-[\w.-]+)")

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

    def test_no_runs_on_names_a_namespace_label(self) -> None:
        for path in sorted(WORKFLOWS.glob("*.y*ml")):
            lines = path.read_text(encoding="utf-8").splitlines()
            for number, line in enumerate(lines, 1):
                if not re.match(r"^\s*runs-on:", line):
                    continue
                # A block-list runs-on continues on deeper-indented `- label` lines.
                block = [line.split(" #", 1)[0]]
                indent = len(line) - len(line.lstrip())
                for nxt in lines[number:]:
                    if nxt.strip() and len(nxt) - len(nxt.lstrip()) <= indent:
                        break
                    block.append(nxt.split(" #", 1)[0])
                hit = NS_LITERAL.search(" ".join(block))
                with self.subTest(workflow=path.name, line=number):
                    self.assertIsNone(hit, f"{path.name}:{number} names the Namespace label "
                                      f"{hit.group(0) if hit else ''} in runs-on: our own pool comes first; reach "
                                      "Namespace only through the overflow switch (vars.CI_OVERFLOW_LINUX_NS, gate "
                                      "and routing jobs in NS_JOBS)")

    def test_the_rule_sees_what_it_claims(self) -> None:
        self.assertIsNotNone(NS_LITERAL.search("runs-on: nscloud-ubuntu-24.04-amd64-4x8"))
        self.assertIsNotNone(NS_LITERAL.search("runs-on: ${{ 'namespace-profile-mac' || 'cmux-linux' }}"))
        self.assertIsNotNone(NS_LITERAL.search("runs-on: nscloud-macos-sequoia-arm64-6x14"))
        self.assertIsNone(NS_LITERAL.search("runs-on: ${{ vars.CI_OVERFLOW_LINUX_NS || 'cmux-linux' }}"))
        fork = "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
        self.assertRegex(fork + "vars.CI_OVERFLOW_LINUX_NS || vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}", NS_SWITCH)
        self.assertNotRegex(fork + "vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}", NS_SWITCH)
        self.assertNotRegex(fork + "vars.CI_OVERFLOW_LINUX_NS || 'cmux-linux' }}", NS_SWITCH)


if __name__ == "__main__":
    unittest.main()
