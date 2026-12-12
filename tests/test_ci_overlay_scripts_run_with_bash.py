"""A workflow that lays the ci-stable scripts/ci overlay (RFD 0284) runs a script cmux's tree does not carry with
`bash`, never by its path: the overlay comes through actions/upload-artifact, whose zip drops the mode bits, so a
script only the overlay brings lands 0644 and a direct call exits 126 "Permission denied" (intro-walk-check, job
150121771287, cmux#77389). A script cmux tracks 100755 keeps its mode, since the download writes over it.
Only steps' `run:` text is read: a path in a sparse-checkout or upload list runs nothing.
"""

from __future__ import annotations

import re
import subprocess
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci/_vendor"))
import yaml  # noqa: E402  (scripts/ci/_vendor/yaml)

WORKFLOWS = ROOT / ".github" / "workflows"
OVERLAY = re.compile(r"pattern:\s*ci-infra-overlay-")
# A command position (line start, after a shell operator, `if`/`then`/`do`/`!`) running a scripts/ci/*.sh by its path.
DIRECT = re.compile(
    r"""(?:^|[;&|(]|\bif\b|\bthen\b|\bdo\b|!)\s*"?(?:\$\(git rev-parse --show-toplevel\)/|\./|\$\{?GITHUB_WORKSPACE\}?/)?"""
    r"""(scripts/ci/[A-Za-z0-9_./-]+\.sh)\b"""
)


def tracked_executable() -> set[str]:
    out = subprocess.run(
        ["git", "ls-files", "-s", "--", "scripts/ci"], cwd=ROOT, capture_output=True, text=True, check=True
    ).stdout
    return {line.split("\t", 1)[1] for line in out.splitlines() if line.startswith("100755 ")}


def run_texts(workflow: dict):
    for job_name, job in (workflow.get("jobs") or {}).items():
        for index, step in enumerate((job or {}).get("steps") or []):
            if isinstance(step, dict) and isinstance(step.get("run"), str):
                yield f"{job_name}[{index}]", step["run"]


def direct_calls(run: str) -> list[str]:
    found = []
    continued = False  # the line before ended in a backslash: this one is more words (a `for` list), not a command
    for line in run.splitlines():
        was_continued, continued = continued, line.rstrip().endswith(chr(92))
        if was_continued or line.lstrip().startswith("#"):
            continue
        found += [m.group(1) for m in DIRECT.finditer(line)]
    return found


class OverlayScriptsRunWithBash(unittest.TestCase):
    def test_overlay_only_scripts_are_not_executed_by_path(self) -> None:
        executable = tracked_executable()
        bad: list[str] = []
        for wf in sorted(WORKFLOWS.glob("*.yml")):
            text = wf.read_text(encoding="utf-8")
            if not OVERLAY.search(text):
                continue
            for where, run in run_texts(yaml.safe_load(text) or {}):
                bad += [f"{wf.name} {where}: {path}" for path in direct_calls(run) if path not in executable]
        self.assertEqual(bad, [], "run these with `bash PATH` (the overlay artifact drops mode bits):\n" + "\n".join(bad))

    def test_detector_flags_the_77389_shape(self) -> None:
        run = 'set -euo pipefail\n"$(git rev-parse --show-toplevel)/scripts/ci/playwright-install.sh" chromium\n'
        self.assertEqual(direct_calls(run), ["scripts/ci/playwright-install.sh"])
        self.assertEqual(direct_calls(run.replace('"$(git', 'bash "$(git')), [])
        self.assertEqual(direct_calls("source scripts/ci/lib/x.sh\n# scripts/ci/y.sh\n"), [])
        listed = "for f in " + chr(92) + "\n  scripts/ci/a.py " + chr(92) + "\n  scripts/ci/b.sh\ndo\n  :\ndone\n"
        self.assertEqual(direct_calls(listed), [])


if __name__ == "__main__":
    unittest.main()
