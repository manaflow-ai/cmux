#!/usr/bin/env python3
"""No Linux `runs-on` reads a repository variable (goal linux-pickers-gone).

A variable in `runs-on` lets one edit move every job that reads it, credentialed ones included, onto
a pool the PR never named. The goal's counter is cmuxterm-hq
tools/fleet-reconcilers/now_linux_pickers.py (NOW's linux_pickers); this mirrors its rules so a PR
sees the count before NOW does:

- the fork branch (`github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' ||`) is set aside;
- the overflow switch tail `|| vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}` is the one sanctioned
  variable (docs/design/ci-v2.md "Blacksmith is a switch, not a route");
- `fromJSON(inputs.X)` reads a workflow input, not a variable;
- a value naming only macOS labels is not Linux.

REMAINING lists the files that still have such lines on main and how many. It only shrinks: a new
line fails, and a count that drops must drop here too. On 2026-11-29 a squash from a stale base
(#66565) put four repair-job variables back and nothing failed; this test fails on that.
"""

from __future__ import annotations

import re
import unittest
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"

MAC = re.compile(r"macos|mini|xcode|ios|glaeda-nightly|windows|cmux-mac", re.I)
LINUX = re.compile(r"linux|ubuntu|cmux-gcp|blacksmith-\d+vcpu-ubuntu", re.I)
VAR = re.compile(r"vars\.|fromjson\((?!\s*inputs\.)", re.I)
OVERFLOW_SWITCH = re.compile(r"\|\|\s*vars\.CI_OVERFLOW_LINUX\s*\|\|\s*'cmux-linux'\s*}}\s*$")
FORK_GUARD = re.compile(r"github\.repository_owner\s*!=\s*'manaflow-ai'\s*&&\s*'([^']*)'\s*\|\|")
RUNS_ON = re.compile(r"^(\s*)runs-on:\s*(.*)$")

# file -> Linux runs-on values that still read a variable on main. Only shrinks.
REMAINING: dict[str, int] = {
    "ci-queue-janitor-watchdog.yml": 1,  # CI_QUEUE_JANITOR_ON_FLEET: the sweep's repair lever
    "ci-queue-janitor.yml": 1,
    "cla-policy-guard.yml": 1,  # CI_TRUSTED_RUNNER, pinned by scripts/ci/validate-cla-policy.rb
    "cla.yml": 1,
    "classic-pr-build.yml": 1,  # CI_EVAL_STEP_GATEWAY
    "cmux-tui-build-package.yml": 2,  # inputs.linux_runner ahead of the overflow switch
    "fleet-compile-check.yml": 1,  # CI_COMPILE_CHECK_GATEWAY
    "nightly.yml": 4,  # CI_NIGHTLY_NEXT_BUILD_RUNNER, CI_CLASSIC_NIGHTLY_MINI with RUNNER_POOLS
    "rfd0135-gates.yml": 1,  # RUNNER_POOLS
}


def runs_on_values(text: str):
    """Each `runs-on:` value, a value continued on deeper-indented lines joined into one."""
    lines = text.splitlines()
    for i, line in enumerate(lines):
        match = RUNS_ON.match(line)
        if not match or line.lstrip().startswith("#"):
            continue
        indent, value = len(match.group(1)), match.group(2)
        for nxt in lines[i + 1:]:
            if not nxt.strip() or len(nxt) - len(nxt.lstrip()) <= indent:
                break
            value += " " + nxt.strip()
        yield value.split(" #")[0].strip()


def is_linux(value: str) -> bool:
    rest = FORK_GUARD.sub("", value)
    if LINUX.search(rest):
        return True
    if MAC.search(rest):
        return False
    fork = FORK_GUARD.search(value)
    return not (fork and MAC.search(fork.group(1)) and not LINUX.search(fork.group(1)))


def linux_variable_lines() -> Counter:
    found: Counter = Counter()
    for path in sorted(WORKFLOWS.glob("*.y*ml")):
        for value in runs_on_values(path.read_text(encoding="utf-8")):
            if VAR.search(OVERFLOW_SWITCH.sub("", value)) and is_linux(value):
                found[path.name] += 1
    return found


class LinuxRunsOnReadsNoVariable(unittest.TestCase):
    def test_no_new_linux_runs_on_reads_a_variable(self) -> None:
        grown = {name: count for name, count in linux_variable_lines().items() if count > REMAINING.get(name, 0)}
        self.assertEqual(grown, {}, "these Linux runs-on read a repository variable: name a label, or the "
                         "overflow switch tail `|| vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}` (goal linux-pickers-gone)")

    def test_remaining_only_shrinks(self) -> None:
        found = linux_variable_lines()
        stale = {name: (count, found.get(name, 0)) for name, count in REMAINING.items() if found.get(name, 0) < count}
        self.assertEqual(stale, {}, "these files read fewer variables now: lower REMAINING to match")

    def test_the_rules_see_what_they_claim(self) -> None:
        fork = "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
        self.assertTrue(VAR.search(OVERFLOW_SWITCH.sub("", fork + "vars.LINUX_RUNNER || 'cmux-linux' }}")))
        self.assertFalse(VAR.search(OVERFLOW_SWITCH.sub("", fork + "vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}")))
        self.assertFalse(is_linux(fork + "vars.MACOS_RUNNER_26 || 'cmux-mac' }}"))
        self.assertTrue(is_linux(fork + "vars.CI_TRUSTED_RUNNER || 'blacksmith-4vcpu-ubuntu-2404' }}"))
        self.assertGreater(sum(linux_variable_lines().values()), 0)


if __name__ == "__main__":
    unittest.main()
