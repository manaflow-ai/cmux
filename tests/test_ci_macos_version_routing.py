#!/usr/bin/env python3
"""A job bound to one macOS version lands only where that version is declared.

The red this guards (main, 2026-11-29 to 2026-12-09): plain-paste-worker.yml's paste-worker-macos-15
asserts `sw_vers` major 15 and relay-tls.yml's system-keychain ran `sudo xcode-select -s
/Applications/Xcode_16.2.app`, and both took `vars.MACOS_RUNNER_15`. scripts/ci/cloud_overflow_switch.py
moves that variable (STD_VARIABLES) to the owned std pool, which runs macOS 27 with Xcode 27.2, so a variable
named for macOS 15 named a macOS 27 pool and both jobs failed on every pull request that touched them.

A variable, a picker's output, an input or a matrix value can name any pool, so none of them says which macOS
a job boots. A job that depends on one macOS version therefore reads only sources that pin it:
- a literal label naming the version (`blacksmith-6vcpu-macos-15`);
- a RUNNER_POOLS read of a pool whose every member in .github/runners.json names the version
  (`fromJSON(vars.RUNNER_POOLS || '{}')['cmux-need-mac15-6c']`).
Fork branches (`github.repository_owner != 'manaflow-ai' && '<label>'`) never run in manaflow-ai and are set
aside, as in test_ci_runner_set.py.

A job depends on one macOS version when it:
- asserts the major (`test "$(sw_vers -productVersion | cut -d. -f1)" = 15`), or
- names an Xcode install path (`/Applications/Xcode_16.2.app`): only a fixed image guarantees it.
A job that needs no particular Xcode names none: scripts/select-ci-xcode.sh takes the one
scripts/ci/xcode-pins.txt names for the macOS the runner booted.

`sudo xcode-select -s` is refused everywhere: it changes the machine's default for every later job on a
persistent runner and needs root an owned Mac's runner user lacks. Set DEVELOPER_DIR instead.
"""
from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
RUNNERS = ROOT / ".github" / "runners.json"

OS_ASSERT = re.compile(r"sw_vers -productVersion \| cut -d\. -f1\)\"?\s*(?:=|==|-eq)\s*\"?(\d+)\b")
XCODE_PATH = re.compile(r"/Applications/Xcode_(\d+)\.\d+(?:\.\d+)?\.app")
XCODE_SELECT = re.compile(r"\bxcode-select\s+(?:-s|--switch)\b")
# The branches a fork takes: they never evaluate in manaflow-ai.
FORK_BRANCH = re.compile(
    r"github\.repository_owner != 'manaflow-ai' && '[A-Za-z0-9._-]+'\s*\|\|"
)
POOL_READ = re.compile(
    r"fromJSON\(\s*vars\.RUNNER_POOLS\s*(?:\|\|\s*'\{\}'\s*)?\)(?:\.([A-Za-z0-9][A-Za-z0-9_]*)|\['([A-Za-z0-9_-]+)'\])"
)
# A source that can name any pool: a variable other than RUNNER_POOLS read as a value (not compared), a picker
# output, an input or a matrix value.
MOVABLE = re.compile(r"\b(?:vars\.(?!RUNNER_POOLS\b)[A-Za-z0-9_]+\b(?!\s*(?:==|!=))|needs\.[A-Za-z0-9_-]+\.outputs|inputs\.[A-Za-z0-9_-]+|matrix\.[A-Za-z0-9_-]+)")
LITERAL = re.compile(r"'([A-Za-z0-9._-]+)'")
MACOS_MAJOR = re.compile(r"macos-(\d+)\b")

# (workflow, job) -> why it may depend on one macOS version while a source of its runs-on can name another.
# A stale entry fails the test.
KNOWN: dict[tuple[str, str], str] = {}


def pool_majors() -> dict[str, set[str]]:
    pools = json.loads(RUNNERS.read_text(encoding="utf-8"))["pools"]
    majors: dict[str, set[str]] = {}
    for name, pool in pools.items():
        if name.startswith("$") or not isinstance(pool, dict):
            continue
        found = set()
        for member in pool.get("members", []):
            match = MACOS_MAJOR.search(member)
            found.add(match.group(1) if match else "?")
        majors[name] = found
    return majors


def jobs():
    for path in sorted(WORKFLOWS.glob("*.y*ml")):
        data = yaml.safe_load(path.read_text(encoding="utf-8")) or {}
        for name, job in (data.get("jobs") or {}).items():
            if isinstance(job, dict) and "runs-on" in job:
                yield path.name, name, job


def bound_majors(job: dict) -> dict[str, str]:
    """{major: why} for every macOS version the job depends on."""
    body = yaml.safe_dump({k: v for k, v in job.items() if k != "runs-on"}, width=10**9)
    found: dict[str, str] = {}
    for match in OS_ASSERT.finditer(body):
        found.setdefault(match.group(1), f"asserts sw_vers major {match.group(1)}")
    for match in XCODE_PATH.finditer(body):
        # An Xcode path is bound to whatever image carries it: the runs-on must name one version.
        found.setdefault("xcode", f"names {match.group(0)}")
    return found


def routing_problems(runs_on: str, majors: dict[str, set[str]]) -> tuple[set[str], list[str]]:
    """(the macOS majors the job's manaflow-ai sources name, the sources that name no fixed version)."""
    text = FORK_BRANCH.sub("", runs_on)
    named: set[str] = set()
    problems: list[str] = []
    for match in POOL_READ.finditer(text):
        pool = match.group(1) or match.group(2)
        found = majors.get(pool)
        if not found:
            problems.append(f"RUNNER_POOLS read of unknown pool {pool}")
        elif "?" in found or len(found) != 1:
            problems.append(f"pool {pool} spans macOS {sorted(found)}")
        else:
            named |= found
    rest = POOL_READ.sub("", text)
    for match in MOVABLE.finditer(rest):
        problems.append(f"{match.group(0)} can name a pool on any macOS")
    for match in LITERAL.finditer(rest):
        label = match.group(1)
        version = MACOS_MAJOR.search(label)
        if version:
            named.add(version.group(1))
        elif label not in {"1", "0", "{}", "on", "off", "pull_request", "true", "false"} and not label.isdigit():
            problems.append(f"literal {label!r} names no macOS version")
    return named, problems


def violations() -> dict[tuple[str, str], list[str]]:
    majors = pool_majors()
    found: dict[tuple[str, str], list[str]] = {}
    for workflow, name, job in jobs():
        bound = bound_majors(job)
        if not bound:
            continue
        named, problems = routing_problems(str(job["runs-on"]), majors)
        wanted = {major for major in bound if major != "xcode"}
        if len(named) > 1:
            problems.append(f"routes to macOS {sorted(named)}")
        for major in wanted - named:
            if named:
                problems.append(f"{bound[major]} but routes to macOS {sorted(named)}")
        if problems:
            found[(workflow, name)] = [f"{'; '.join(bound.values())}: {problem}" for problem in problems]
    return found


class MacosVersionRouting(unittest.TestCase):
    def test_version_bound_jobs_route_to_that_version(self) -> None:
        found = violations()
        unexplained = {key: value for key, value in found.items() if key not in KNOWN}
        self.assertEqual(unexplained, {}, "a job bound to one macOS version reads a runner source that can name "
                         "another; route it through a RUNNER_POOLS cmux-need-macN-* pool or a literal macos-N label, "
                         "or let select-ci-xcode.sh pick by the booted macOS")

    def test_known_entries_are_not_stale(self) -> None:
        found = violations()
        self.assertEqual(sorted(key for key in KNOWN if key not in found), [])

    def test_no_xcode_select(self) -> None:
        hits = []
        for workflow, name, job in jobs():
            body = yaml.safe_dump(job.get("steps") or [], width=10**9)
            if XCODE_SELECT.search(body):
                hits.append(f"{workflow}:{name}")
        self.assertEqual(hits, [], "set DEVELOPER_DIR=/Applications/Xcode_X.Y.app/Contents/Developer instead")

    def test_detector_catches_the_original_red(self) -> None:
        majors = pool_majors()
        red = ("${{ github.repository_owner != 'manaflow-ai' && 'macos-15' || (github.event_name == 'pull_request' "
               "&& github.event.pull_request.head.repo.full_name != github.repository && 'blacksmith-6vcpu-macos-15' "
               "|| vars.CI_PAID_MACOS_OVERFLOW == '1' && vars.MACOS_RUNNER_15 || 'blacksmith-6vcpu-macos-15') }}")
        _, problems = routing_problems(red, majors)
        self.assertTrue(any("vars.MACOS_RUNNER_15" in problem for problem in problems), problems)
        self.assertFalse(any("CI_PAID_MACOS_OVERFLOW" in problem for problem in problems), problems)
        fixed = ("${{ github.repository_owner != 'manaflow-ai' && 'macos-15' || "
                 "fromJSON(vars.RUNNER_POOLS || '{}')['cmux-need-mac15-6c'] || 'blacksmith-6vcpu-macos-15' }}")
        named, problems = routing_problems(fixed, majors)
        self.assertEqual((named, problems), ({"15"}, []))
        # A pool that falls back to another macOS is not a fixed version.
        _, problems = routing_problems("${{ fromJSON(vars.RUNNER_POOLS).macos_15 }}", majors)
        self.assertTrue(any("spans" in problem for problem in problems), problems)
        job = {"steps": [{"run": 'test "$(sw_vers -productVersion | cut -d. -f1)" = 15'}]}
        self.assertEqual(set(bound_majors(job)), {"15"})


if __name__ == "__main__":
    unittest.main()
