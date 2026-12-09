#!/usr/bin/env python3
"""No workflow step a fleet Mac can run calls `brew install`.

Fleet Mac jobs run as their own users (RFD 0106: separate GUI users, packed by cores and RAM), and the
shared /opt/homebrew belongs to another user, so `brew install` fails on them: run 48220008091 (the
PagedList stress dispatch on a cv2 runner) died in "Install xcodegen" with "/opt/homebrew/Cellar is not
writable" and a permission denied on a Homebrew lock. A tool a job needs comes from a pinned,
checksum-verified fetch into the job (XcodeGen: scripts/ci/ensure-xcodegen.sh) or the host's own install.

A job counts as fleet-reachable unless every label its runs-on resolves to is a GitHub-hosted or
Blacksmith image and nothing in it is unresolved (a `vars.X` or `needs.x.outputs.y` may name a fleet
Mac), so a new route fails closed. Comment lines are not commands.

ALLOWED is a ratchet of the installs that predate this guard, each with why it has not moved yet. It
only shrinks: an entry whose install is gone fails, so fixing one means deleting its line.
"""
from __future__ import annotations

import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
TESTS = ROOT / "tests"
WORKFLOWS = ROOT / ".github/workflows"
ACTIONS = ROOT / ".github/actions"
ENSURE = ROOT / "scripts/ci/ensure-xcodegen.sh"
SIM_DRIVER = ROOT / "scripts/ci/cmux-next-ios-sim.sh"

sys.path.insert(0, str(TESTS))
import workflow_jobs  # noqa: E402

BREW_INSTALL = re.compile(r"\bbrew\s+install\b((?:\s+-{1,2}[A-Za-z0-9-]+)*)\s+([^\s;|&)]+)")
# GitHub-hosted and Blacksmith images: a job routed only to these never reaches a fleet Mac.
EPHEMERAL = re.compile(r"^(?:macos|ubuntu|windows)-[A-Za-z0-9._-]+$|^blacksmith-[A-Za-z0-9._-]+$")

# (workflow, job, formula) -> why it is still a brew install. Shrink only; never add one.
ALLOWED: dict[tuple[str, str, str], str] = {
    ("ci-macos.yml", "cli-product-tests", "bash"):
        "skipped when `brew list bash` finds the host's install; a fleet Mac without it fails. Follow-up: "
        "a pinned bash in the job or the fleet tools",
    ("ci-macos.yml", "cli-product-tests", "fish"):
        "skipped when fish is on PATH. Follow-up: fish in the fleet tools",
    ("cloud-chat-proof.yml", "proof-staging", "ffmpeg"):
        "optional: a failed install warns and the proof records no video. Follow-up: ffmpeg in the fleet tools",
    ("ios-appstore-upload.yml", "upload", "asc"):
        "skipped when `brew list asc` finds it. Follow-up: a pinned asc fetch",
    ("ios-beta-testflight.yml", "upload", "asc"):
        "skipped when `brew list asc` finds it. Follow-up: a pinned asc fetch",
    ("ios-cmux-testflight.yml", "upload", "asc"):
        "skipped when `brew list asc` finds it. Follow-up: a pinned asc fetch",
    ("ios-internal-nightly.yml", "upload", "asc"):
        "skipped when `brew list asc` finds it. Follow-up: a pinned asc fetch",
    ("ios-screenshots.yml", "screenshots", "fastlane"):
        "only when fastlane is missing. Follow-up: a bundled fastlane",
    ("ios-screenshots.yml", "screenshots", "imagemagick"):
        "only when magick is missing. Follow-up: imagemagick in the fleet tools",
    ("ios-streamed-validate.yml", "validate", "postgresql@16"):
        "`|| true`: a failed install falls through to the step's own check",
    ("ios-streamed-validate.yml", "validate", "facebook/fb/idb-companion"):
        "`|| true`: a failed install falls through to the step's own check",
    ("ios-streamed-validate.yml", "validate", "python@3.15"):
        "`|| true`: a failed install falls through to the step's own check",
}


def commands(text: str) -> list[str]:
    """The lines of a run script that are not comments."""
    return [line for line in text.splitlines() if line.strip() and not line.lstrip().startswith("#")]


def formulas(text: str) -> list[str]:
    """Each formula a `brew install` in the script's commands names."""
    return [match.group(2) for line in commands(text) for match in BREW_INSTALL.finditer(line)]


def fleet_reachable(job, workflow: str | None = None, workflows=None) -> bool:
    """Whether a fleet Mac can run the job: any resolved label that is not an ephemeral image, or any part of its
    runs-on nothing resolves. A reusable-workflow call has no runs-on; its callee's jobs are read in their file."""
    if "uses" in job and "steps" not in job:
        return False
    values, unresolved = workflow_jobs.runs_on_values(job, workflow, workflows)
    return bool(unresolved) or any(not EPHEMERAL.match(value) for value in values)


def violations(documents: dict[str, dict]) -> list[tuple[str, str, str]]:
    """(workflow, job, formula) for each `brew install` in a step of a fleet-reachable job."""
    found: list[tuple[str, str, str]] = []
    for name, document in sorted(documents.items()):
        for job_name, job in workflow_jobs.jobs(document).items():
            steps = job.get("steps") or []
            hits = [f for step in steps if isinstance(step, dict) and isinstance(step.get("run"), str)
                    for f in formulas(step["run"])]
            if hits and fleet_reachable(job, name, None):
                found.extend((name, job_name, formula) for formula in hits)
    return found


def action_violations() -> list[str]:
    """Each composite action step that brew-installs: an action runs wherever its caller does."""
    found = []
    for path in sorted(ACTIONS.glob("*/action.y*ml")):
        document = workflow_jobs.yaml.safe_load(path.read_text(encoding="utf-8")) or {}
        for step in ((document.get("runs") or {}).get("steps") or []):
            if isinstance(step, dict) and isinstance(step.get("run"), str):
                found.extend(f"{path.relative_to(ROOT)}: brew install {f}" for f in formulas(step["run"]))
    return found


def repo_documents() -> dict[str, dict]:
    return {path.name: workflow_jobs.document(path) for path in sorted(WORKFLOWS.glob("*.yml"))}


class NoBrewInstallOnFleetMacs(unittest.TestCase):
    def test_no_new_brew_install_in_fleet_jobs(self) -> None:
        found = violations(repo_documents())
        new = [hit for hit in found if hit not in ALLOWED]
        self.assertEqual(new, [], "`brew install` in a job a fleet Mac can run: fleet jobs run as their own users "
                         "and cannot write /opt/homebrew (run 48220008091). Fetch a pinned, checksum-verified "
                         "copy instead (XcodeGen: bash scripts/ci/ensure-xcodegen.sh):\n"
                         + "\n".join(f"  {w} job {j}: brew install {f}" for w, j, f in new))
        stale = sorted(set(ALLOWED) - set(found))
        self.assertEqual(stale, [], "ALLOWED entries with no install left: delete them")

    def test_no_brew_install_in_composite_actions(self) -> None:
        self.assertEqual(action_violations(), [])

    def test_no_xcodegen_brew_install_anywhere(self) -> None:
        found = [hit for hit in violations(repo_documents()) if hit[2] == "xcodegen"]
        self.assertEqual(found, [], "XcodeGen comes from scripts/ci/ensure-xcodegen.sh")

    def test_detector(self) -> None:
        workflow = """
jobs:
  fleet:
    runs-on: ${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || fromJSON('["cmux-mac","xcode-27.2"]') }}
    steps:
      - run: |
          # brew install commented-out
          command -v xcodegen >/dev/null || brew install xcodegen
          HOMEBREW_NO_AUTO_UPDATE=1 brew install --quiet fish
  routed:
    runs-on: ${{ vars.SOME_RUNNER || 'macos-26' }}
    steps:
      - run: brew install jq
  hosted:
    runs-on: macos-26
    steps:
      - run: brew install ripgrep
  linux:
    runs-on: ubuntu-24.04
    steps:
      - run: echo brew installs nothing here
"""
        got = violations({"w.yml": workflow_jobs.document(workflow)})
        self.assertEqual(got, [("w.yml", "fleet", "xcodegen"), ("w.yml", "fleet", "fish"), ("w.yml", "routed", "jq")])

    def test_pin_matches_the_simulator_driver(self) -> None:
        ensure = ENSURE.read_text(encoding="utf-8")
        driver = SIM_DRIVER.read_text(encoding="utf-8")
        version = re.search(r"^xcodegen_version=(\S+)$", driver, re.M).group(1)
        sha = re.search(r"^xcodegen_sha256=(\S+)$", driver, re.M).group(1)
        self.assertIn(f'XCODEGEN_VERSION:-{version}}}', ensure)
        self.assertIn(f'XCODEGEN_SHA256:-{sha}}}', ensure)

    def _run_ensure(self, tmp: Path, fleet_version: str) -> tuple[subprocess.CompletedProcess, str]:
        tools = tmp / "tools"
        tree = tools / "xcodegen-2.46.0" / "bin"
        tree.mkdir(parents=True)
        (tree / "xcodegen").write_text(f"#!/bin/sh\necho 'Version: {fleet_version}'\n")
        (tree / "xcodegen").chmod(0o755)
        stubs = tmp / "stubs"
        stubs.mkdir()
        for tool in ("curl", "gh"):  # no network: every download fails, so only the fleet tree can satisfy it
            (stubs / tool).write_text("#!/bin/sh\nexit 1\n")
            (stubs / tool).chmod(0o755)
        github_path = tmp / "github_path"
        github_path.write_text("/opt/homebrew/bin\n")
        runner_temp = tmp / "runner"
        runner_temp.mkdir()
        env = {"PATH": f"{stubs}:/usr/bin:/bin", "HOME": str(tmp), "TMPDIR": str(tmp),
               "RUNNER_TEMP": str(runner_temp), "GITHUB_PATH": str(github_path),
               "CMUX_FLEET_TOOLS": str(tools), "CMUX_CI_CACHE": str(tmp / "cache")}
        result = subprocess.run(["bash", str(ENSURE)], env=env, capture_output=True, text=True, timeout=60)
        return result, github_path.read_text()

    def test_ensure_puts_the_pinned_xcodegen_last_on_path(self) -> None:
        with tempfile.TemporaryDirectory() as raw:
            tmp = Path(raw)
            result, github_path = self._run_ensure(tmp, "2.46.0")
            self.assertEqual(result.returncode, 0, result.stderr)
            binary = Path(result.stdout.strip())
            self.assertEqual(binary, tmp / "runner/cmux-xcodegen-2.46.0/xcodegen/bin/xcodegen")
            self.assertTrue(os.access(binary, os.X_OK))
            self.assertEqual(github_path.splitlines(), ["/opt/homebrew/bin", str(binary.parent)])

    def test_ensure_fails_without_touching_path(self) -> None:
        with tempfile.TemporaryDirectory() as raw:
            result, github_path = self._run_ensure(Path(raw), "2.45.0")  # wrong version, no download
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(github_path, "/opt/homebrew/bin\n")


if __name__ == "__main__":
    unittest.main()
