#!/usr/bin/env python3
"""No workflow step runs `brew install` for a runner user that does not own Homebrew, and the pinned XcodeGen is one pin.

Fleet Macs run CI as separate users, and only one user
owns /opt/homebrew. A bare `brew install` on any other user fails the step: cmux-next-ios-pagedlist-stress.yml's
"Install xcodegen" went red that way twice on 2026-12-08/09 (runs 48258240194, 48220008091: "Permission denied ...
homebrew/locks"). The workflows already say so in their comments and cite this file; this file is the check.

Checked, for every step `run:` in .github/workflows/*.yml (comments skipped):
- each command line with `brew install` runs it only behind `brew_own &&`, and the same script defines `brew_own` as
  the write test on Homebrew's Cellar (`[ -w "$(brew --prefix ...)/Cellar" ]`), so a user that does not own Homebrew
  skips it and falls through to a named error or the step's own fallback. A tool every job needs comes pinned
  instead: scripts/ci/fetch-xcodegen.sh (XcodeGen), or another sha256-checked download into the runner user's cache.
- each step that runs scripts/ci/fetch-xcodegen.sh pins XCODEGEN_VERSION and XCODEGEN_SHA256 in its env, equal to
  scripts/ci/cmux-next-ios-sim.sh's xcodegen_version and xcodegen_sha256: one XcodeGen across the iOS jobs.
"""

from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
SIM_SCRIPT = ROOT / "scripts" / "ci" / "cmux-next-ios-sim.sh"

BREW_INSTALL = re.compile(r"\bbrew\s+install\b")
GUARDED = re.compile(r"\bbrew_own\s*&&\s*(?:[A-Z_][A-Z0-9_]*=\S*\s+)*brew\s+install\b")
BREW_OWN_DEF = re.compile(r"\bbrew_own\s*\(\)\s*\{[^}]*-w\s+\"\$\(brew --prefix[^\"]*\)/Cellar\"")
FIX = ("fleet Macs run CI as separate users and this one may not own /opt/homebrew: take a pinned tool "
       "(scripts/ci/fetch-xcodegen.sh for XcodeGen, or a sha256-checked download into the runner user's cache), "
       "or guard it as `brew_own && brew install ...` with "
       "`brew_own() { [ -w \"$(brew --prefix 2>/dev/null)/Cellar\" ]; }` and a fallback")


def code_lines(script: str) -> list[str]:
    """The script's lines with full-line comments dropped (a `#` inside a command line stays: it may be quoted)."""
    return [line for line in script.splitlines() if not line.lstrip().startswith("#")]


def brew_problems(script: str) -> list[str]:
    """Each `brew install` line in a step script that a user without Homebrew would run, with why."""
    problems = []
    lines = code_lines(script)
    defines_own = bool(BREW_OWN_DEF.search("\n".join(lines)))
    for line in lines:
        if not BREW_INSTALL.search(line):
            continue
        if not GUARDED.search(line):
            problems.append(f"unguarded: {line.strip()}")
        elif not defines_own:
            problems.append(f"brew_own is not the Cellar write test in this step: {line.strip()}")
    return problems


def steps(workflow: dict):
    """(job id, step name, step) for every step of every job."""
    for job_id, job in (workflow.get("jobs") or {}).items():
        for index, step in enumerate((job or {}).get("steps") or []):
            if isinstance(step, dict):
                yield job_id, step.get("name") or f"step {index + 1}", step


def sim_pin() -> tuple[str, str]:
    text = SIM_SCRIPT.read_text()
    version = re.search(r"^xcodegen_version=(\S+)$", text, re.M)
    sha = re.search(r"^xcodegen_sha256=([0-9a-f]{64})$", text, re.M)
    assert version and sha, f"{SIM_SCRIPT.relative_to(ROOT)} lost its xcodegen_version / xcodegen_sha256 lines"
    return version.group(1), sha.group(1)


def load(path: Path) -> dict:
    return _safe_load_yaml(path.read_text()) or {}


class FleetMacBrewTest(unittest.TestCase):
    def test_no_step_runs_brew_install_for_a_user_without_homebrew(self) -> None:
        found = []
        for path in sorted(WORKFLOWS.glob("*.y*ml")):
            for job_id, name, step in steps(load(path)):
                run = step.get("run")
                if isinstance(run, str):
                    found += [f"{path.name} {job_id} / {name}: {p}" for p in brew_problems(run)]
        self.assertEqual(found, [], f"{FIX}:\n" + "\n".join(found))

    def test_every_xcodegen_fetch_uses_the_ios_sim_pin(self) -> None:
        version, sha = sim_pin()
        found, fetches = [], 0
        for path in sorted(WORKFLOWS.glob("*.y*ml")):
            for job_id, name, step in steps(load(path)):
                run = step.get("run")
                if not (isinstance(run, str) and "fetch-xcodegen.sh" in "\n".join(code_lines(run))):
                    continue
                fetches += 1
                env = step.get("env") or {}
                got = (str(env.get("XCODEGEN_VERSION")), str(env.get("XCODEGEN_SHA256")))
                if got != (version, sha):
                    found.append(f"{path.name} {job_id} / {name}: XCODEGEN_VERSION/XCODEGEN_SHA256 {got}")
        self.assertGreater(fetches, 0, "no workflow step runs scripts/ci/fetch-xcodegen.sh: this check reads nothing")
        self.assertEqual(found, [], f"want {SIM_SCRIPT.relative_to(ROOT)}'s pin ({version}, {sha}); "
                                    "bump the version and the zip's sha256 together everywhere:\n" + "\n".join(found))

    def test_the_check_refuses_a_bare_brew_install(self) -> None:
        self.assertTrue(brew_problems("command -v xcodegen >/dev/null || brew install xcodegen"))
        self.assertTrue(brew_problems("brew_own && brew install fastlane"))  # brew_own not defined here
        self.assertTrue(brew_problems("brew_own() { true; }\nbrew_own && brew install fastlane"))
        own = 'brew_own() { [ -w "$(brew --prefix 2>/dev/null)/Cellar" ]; }\n'
        self.assertEqual(brew_problems(own + "brew_own && brew install fastlane || need fastlane"), [])
        self.assertEqual(brew_problems(own + "{ brew_own && HOMEBREW_NO_AUTO_UPDATE=1 brew install ffmpeg; } || true"), [])
        self.assertEqual(brew_problems("# never `brew install` here\necho ok"), [])


if __name__ == "__main__":
    sys.exit(0 if unittest.main(exit=False).result.wasSuccessful() else 1)
