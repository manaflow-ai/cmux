#!/usr/bin/env python3
"""The Linux gate and routing jobs every pull request waits on read the Namespace overflow switch first.

Leo, 2026-12-06: "we should use more of these linux things we're sponsored now AND by blacksmith so we need to use
more of them if possible". On 2026-12-06 about 520 queued jobs asked for `cmux-linux`, the oldest ~45 min, and most of
the queue was small routing jobs (the docs-only gate, CI's `changes`, cmux-next path routing, the fast gates' compile
route and static checks, rust workspaces' plan, private-names, the superseded-run cancel) that need nothing an owned
host has: each checks out with actions/checkout off a cmux-runner-pool VM and needs no netem, KVM or host cache.

Each of them ends its runs-on on

    ... || vars.CI_GATE_LINUX || vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}

so the repository variable CI_GATE_LINUX (a Namespace label such as nscloud-ubuntu-24.04-amd64-4x8) moves them
to Namespace, CI_OVERFLOW_LINUX (Blacksmith) moves them when it alone is set, and with both unset they run on
`cmux-linux` as before. tests/test_ci_linux_runs_on_no_variable.py allows exactly this tail and no other variable.

A job dropped from the switch, or a tail rewritten without the Namespace clause, fails here.

These small gate and routing jobs are the only exception to owned-first. Leo, 2026-12-06: never put Namespace above
our own dedicated servers, and "IF SMALL GATE JOBS HAVE BEEN RUNNING FINE ON NAMESPACE AND/OR WOULD BE FINE ON
BLACKSMITH THEN KEEP THEM THERE". Every other Linux job takes our own pool first and reaches a vendor only through the
overflow switch (RFD 0105's owned-first ladder; RFD 0106: GitHub dispatches, we schedule), so a runs-on that names a
Namespace label outright (nscloud-..., namespace-profile-...) fails here, as does a Namespace macOS label anywhere
(Namespace is for Linux only).

Leo's order is conditional, and a gate holding an App key or a pool token is not "fine" on a third-party runner. The CI
owner decided (2026-12-07) that every secret-free small gate stays on the switch, and that a secret holder (CI's
`changes`, cmux-next `path_route`, private-names `check`, the superseded-run cancel) runs on our own `cmux-linux`
only. Owned pr-control p90 wait was 33 s, so the cost is low. tests/test_ci_overflow_holds_no_secret.py enforces
this for both switches.
"""

from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
# A re-run's Namespace label behind owned_linux_spill.rung() (`github.run_attempt == 1 && 'OWNED' || 'nscloud-...'`)
# keeps our own pool first: attempt 1 always asks for the owned label, and only a re-run of a job stalled there (the
# backlog rescue) reaches Namespace. Leo, 2026-12-08: "ok and why aren't they just falling back to
# namespace/blacksmith?" and, on the secret ones, "yes, pls do so for blacksmith/namespace". This guard reads the
# runs-on as attempt 1 sees it (unrung); tests/test_ci_owned_linux_spill.py judges the re-run label.
from owned_linux_spill import unrung  # noqa: E402
WORKFLOWS = ROOT / ".github" / "workflows"

# A Namespace runner label written into a runs-on: it would put the vendor ahead of our own pool.
NS_LITERAL = re.compile(r"(?<![\w-])(?:nscloud-[\w.-]+|namespace-profile-[\w.-]+)")

# A job on the busiest labels may read its own CI_LINUX_SPLIT slot between the gate switch and the overflow switch (#79936).
NS_SWITCH = re.compile(r"\|\|\s*vars\.CI_GATE_LINUX\s*\|\|\s*(?:fromJSON\(vars\.CI_LINUX_SPLIT \|\| '\{\}'\)\['[\w/-]+'\]\s*\|\|\s*)?"
                       r"vars\.CI_OVERFLOW_LINUX\s*\|\|\s*'cmux-linux'\s*}}\s*$")

# workflow -> jobs that read the Namespace switch.
NS_JOBS: dict[str, tuple[str, ...]] = {
    "cmux-next-fast-gates.yml": ("compile-route", "static-checks", "settings-schema"),
    "docs-only-fallback.yml": ("gate",),
    "ios-link-ffi-cache-seed.yml": ("key",),
    "rust-workspaces.yml": ("plan",),
}

# Gate and status jobs that hold a CI secret (the App key, pool tokens, a statuses write) read the same switch, with the
# gate label as the fleet's last resort on attempt 1 and Namespace on a re-run. Leo, 2026-12-08: "I think it's fine to
# go to blacksmith or namespace at the least" (tests/test_ci_overflow_holds_no_secret.py keeps other vendors out).
NS_GATE_SWITCH = re.compile(r"\|\|\s*vars\.CI_GATE_LINUX\s*\|\|\s*vars\.CI_OVERFLOW_LINUX\s*\|\|\s*github\.run_attempt == 1 "
                            r"&& 'cmux-need-gate' \|\| 'nscloud-ubuntu-24\.04-amd64-\d+x\d+'\s*}}\s*$")
NS_GATE_JOBS: dict[str, tuple[str, ...]] = {
    "cmux-next-fast-gates.yml": ("resolve",),
    "pr-router.yml": ("route",),
}

# Secret-holding gate and status jobs that cmux#79871 moved to owned runners only (tests/test_secret_jobs_owned_only_overflow.py):
# attempt 1 asks the gate label, every attempt ends on our own cmux-linux; no switch variable and no vendor label.
OWNED_GATE_TAIL = re.compile(r"\|\|\s*(?:github\.run_attempt == 1 && 'cmux-need-gate' \|\|\s*)?'cmux-linux'\s*}}\s*$")
OWNED_GATE_JOBS: dict[str, tuple[str, ...]] = {
    "cmux-next-fast-gates.yml": ("post",),
    "pr-router.yml": ("land-tier-status", "ios-fast-status", "ui-proof-status"),
}


# Credential-free lane-host jobs re-run on the vendor gate (cmux#78052): attempt 1 asks the owned lane hosts, a later
# attempt reads the gate switch, else the 4-core overflow pool. Same switch, read only where listed.
NS_RERUN_SWITCH = re.compile(r"\|\|\s*github\.run_attempt\s*>\s*1\s*&&\s*\(vars\.CI_GATE_LINUX\s*\|\|\s*"
                             r"fromJSON\(vars\.RUNNER_POOLS\)\.linux_\d+\)\s*\|\|\s*'cmux-linux'\s*}}\s*$")
NS_RERUN_JOBS: dict[str, tuple[str, ...]] = {
    "ci-guards.yml": ("workflow-guard-submodule-forward-only", "workflow-guard-history", "workflow-guard-source-lints", "guard-status"),
    "ci-web.yml": ("web-subarea-scope", "react-apps-check", "webviews-test-durations", "web-status"),
    "cmux-next-guards.yml": ("fast-check-route",),
    "cmux-next-hot-verify.yml": ("rust", "request"),
}

# The overlay's public scripts fetch (every PR check waits on it, about 35 a minute): while the gate switch names a
# Blacksmith label it takes the 2 vCPU pool, else the gate/overflow route. Never the owned lane hosts: they serve about
# 6 jobs a minute, and cmux#79859 sending every first attempt there queued 2,052 of these on 2026-12-12.
NS_SMALL_SWITCH = re.compile(r"\|\|\s*startsWith\(vars\.CI_GATE_LINUX, 'blacksmith-'\)\s*&&\s*"
                             r"fromJSON\(vars\.RUNNER_POOLS \|\| '\{\}'\)\.linux_owned_small\s*\|\|\s*vars\.CI_GATE_LINUX\s*\|\|\s*"
                             r"vars\.CI_OVERFLOW_LINUX\s*\|\|\s*'cmux-linux'\s*}}\s*$")
NS_SMALL_JOBS: dict[str, tuple[str, ...]] = {
    "ci-infra-overlay.yml": ("fetch-public",),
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
                                     "`|| vars.CI_GATE_LINUX || vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}`")

    def test_listed_rerun_jobs_read_the_rerun_rung(self) -> None:
        for name, jobs in NS_RERUN_JOBS.items():
            text = (WORKFLOWS / name).read_text(encoding="utf-8")
            for job in jobs:
                with self.subTest(workflow=name, job=job):
                    runs_on = job_runs_on(text, job)
                    self.assertIsNotNone(runs_on, f"{name}: job {job} or its runs-on is gone; update NS_RERUN_JOBS")
                    self.assertRegex(runs_on, NS_RERUN_SWITCH, f"{name}: job {job} must end its runs-on on the "
                                     "re-run rung (cmux#78052)")

    def test_overlay_public_fetch_takes_the_small_size_not_the_lane_hosts(self) -> None:
        for name, jobs in NS_SMALL_JOBS.items():
            text = (WORKFLOWS / name).read_text(encoding="utf-8")
            for job in jobs:
                with self.subTest(workflow=name, job=job):
                    runs_on = job_runs_on(text, job)
                    self.assertIsNotNone(runs_on, f"{name}: job {job} or its runs-on is gone; update NS_SMALL_JOBS")
                    self.assertNotIn("cmux-lane-host-linux", runs_on, f"{name}: job {job} runs about 35 times a "
                                     "minute; the lane hosts serve about 6 (2,052 queued on 2026-12-12)")
                    self.assertRegex(runs_on, NS_SMALL_SWITCH, f"{name}: job {job} must end its runs-on on the "
                                     "Blacksmith-small / gate / overflow tail")

    def test_listed_gate_jobs_read_the_gate_switch(self) -> None:
        for name, jobs in NS_GATE_JOBS.items():
            text = (WORKFLOWS / name).read_text(encoding="utf-8")
            for job in jobs:
                with self.subTest(workflow=name, job=job):
                    runs_on = job_runs_on(text, job)
                    self.assertIsNotNone(runs_on, f"{name}: job {job} or its runs-on is gone; update NS_GATE_JOBS")
                    self.assertRegex(runs_on, NS_GATE_SWITCH, f"{name}: job {job} must end its runs-on on the "
                                     "gate switch tail")

    def test_owned_only_gate_jobs_end_on_an_owned_label(self) -> None:
        for name, jobs in OWNED_GATE_JOBS.items():
            text = (WORKFLOWS / name).read_text(encoding="utf-8")
            for job in jobs:
                with self.subTest(workflow=name, job=job):
                    runs_on = job_runs_on(text, job)
                    self.assertIsNotNone(runs_on, f"{name}: job {job} or its runs-on is gone; update OWNED_GATE_JOBS")
                    self.assertRegex(runs_on, OWNED_GATE_TAIL, f"{name}: job {job} must end on owned cmux-linux")
                    self.assertNotIn("CI_GATE_LINUX", runs_on)
                    self.assertNotIn("CI_OVERFLOW_LINUX", runs_on)
                    self.assertIsNone(NS_LITERAL.search(runs_on))

    def test_namespace_switch_is_read_only_where_listed(self) -> None:
        listed = {(name, job) for table in (NS_JOBS, NS_GATE_JOBS, NS_RERUN_JOBS, OWNED_GATE_JOBS, NS_SMALL_JOBS) for name, jobs in table.items() for job in jobs}
        for path in sorted(WORKFLOWS.glob("*.y*ml")):
            text = path.read_text(encoding="utf-8")
            if "CI_GATE_LINUX" not in text:
                continue
            for job in re.findall(r"^  ([\w-]+):\n", text, re.M):
                runs_on = job_runs_on(text, job) or ""
                if "CI_GATE_LINUX" in runs_on:
                    with self.subTest(workflow=path.name, job=job):
                        self.assertIn((path.name, job), listed, "a new job reads CI_GATE_LINUX: read it for "
                                      "owned-host needs (netem, KVM, /var/lib/cmux-git with no fallback, host cache) "
                                      "and add it to NS_JOBS")

    def test_no_runs_on_names_a_namespace_label(self) -> None:
        for path in sorted(WORKFLOWS.glob("*.y*ml")):
            lines = path.read_text(encoding="utf-8").splitlines()
            for number, line in enumerate(lines, 1):
                if not re.match(r"^\s*runs-on:", line):
                    continue
                # A credentialed job frozen to one label, or a root/secret job that needs a fresh one-job VM, said on
                # the line (the same marks scripts/ci/check_runs_on_pools.py EPHEMERAL_MARK reads; #81086, RFD 0185).
                if re.search(r"#\s*(?:frozen-label|ephemeral-required):", line):
                    continue
                # A block-list runs-on continues on deeper-indented `- label` lines.
                block = [line.split(" #", 1)[0]]
                indent = len(line) - len(line.lstrip())
                for nxt in lines[number:]:
                    if nxt.strip() and len(nxt) - len(nxt.lstrip()) <= indent:
                        break
                    block.append(nxt.split(" #", 1)[0])
                hit = NS_LITERAL.search(unrung(" ".join(block)))
                with self.subTest(workflow=path.name, line=number):
                    self.assertIsNone(hit, f"{path.name}:{number} names the Namespace label "
                                      f"{hit.group(0) if hit else ''} in runs-on: our own pool comes first; reach "
                                      "Namespace only through the overflow switch (vars.CI_GATE_LINUX, gate "
                                      "and routing jobs in NS_JOBS)")

    def test_a_re_run_rung_keeps_the_owned_label_first(self) -> None:
        rung = "runs-on: ${{ github.run_attempt == 1 && 'cmux-need-gate' || 'nscloud-ubuntu-24.04-amd64-2x4' }}"
        self.assertIsNone(NS_LITERAL.search(unrung(rung)))
        self.assertIsNotNone(NS_LITERAL.search(unrung("runs-on: ${{ 'nscloud-ubuntu-24.04-amd64-2x4' || 'x' }}")))

    def test_the_rule_sees_what_it_claims(self) -> None:
        self.assertIsNotNone(NS_LITERAL.search("runs-on: nscloud-ubuntu-24.04-amd64-4x8"))
        self.assertIsNotNone(NS_LITERAL.search("runs-on: ${{ 'namespace-profile-mac' || 'cmux-linux' }}"))
        self.assertIsNotNone(NS_LITERAL.search("runs-on: nscloud-macos-sequoia-arm64-6x14"))
        self.assertIsNone(NS_LITERAL.search("runs-on: ${{ vars.CI_GATE_LINUX || 'cmux-linux' }}"))
        fork = "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
        self.assertRegex(fork + "vars.CI_GATE_LINUX || vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}", NS_SWITCH)
        self.assertNotRegex(fork + "vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}", NS_SWITCH)
        self.assertNotRegex(fork + "vars.CI_GATE_LINUX || 'cmux-linux' }}", NS_SWITCH)


if __name__ == "__main__":
    unittest.main()
