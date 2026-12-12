"""A workflow that lays the ci-stable scripts/ci overlay (RFD 0284) runs a script cmux's tree does not carry with
`bash`, never by its path: the overlay comes through actions/upload-artifact, whose zip drops the mode bits, so a
script only the overlay brings lands 0644 and a direct call exits 126 "Permission denied" (intro-walk-check, job
150121771287, cmux#77389). A script cmux tracks 100755 keeps its mode, since the download writes over it.
"""

from __future__ import annotations

import re
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
OVERLAY = re.compile(r"pattern:\s*ci-infra-overlay-")
# A command position (line start, after a shell operator, `if`/`then`/`!`) running a scripts/ci/*.sh by its path.
DIRECT = re.compile(
    r"""(?:^|[;&|(]|\bif\b|\bthen\b|\bdo\b|!|run:)\s*"?(?:\$\(git rev-parse --show-toplevel\)/|\./|\$\{?GITHUB_WORKSPACE\}?/)?"""
    r"""(scripts/ci/[A-Za-z0-9_./-]+\.sh)\b"""
)


def tracked_executable() -> set[str]:
    out = subprocess.run(
        ["git", "ls-files", "-s", "--", "scripts/ci"], cwd=ROOT, capture_output=True, text=True, check=True
    ).stdout
    return {line.split("\t", 1)[1] for line in out.splitlines() if line.startswith("100755 ")}


class OverlayScriptsRunWithBash(unittest.TestCase):
    def test_overlay_only_scripts_are_not_executed_by_path(self) -> None:
        executable = tracked_executable()
        bad: list[str] = []
        for wf in sorted(WORKFLOWS.glob("*.yml")):
            text = wf.read_text(encoding="utf-8")
            if not OVERLAY.search(text):
                continue
            for n, line in enumerate(text.splitlines(), 1):
                if line.lstrip().startswith("#"):
                    continue
                for m in DIRECT.finditer(line):
                    if m.group(1) not in executable:
                        bad.append(f"{wf.relative_to(ROOT)}:{n}: {m.group(1)}")
        self.assertEqual(bad, [], "run these with `bash PATH` (the overlay artifact drops mode bits):\n" + "\n".join(bad))

    def test_detector_flags_the_77389_shape(self) -> None:
        line = '          "$(git rev-parse --show-toplevel)/scripts/ci/playwright-install.sh" chromium'
        self.assertEqual([m.group(1) for m in DIRECT.finditer(line)], ["scripts/ci/playwright-install.sh"])
        self.assertEqual(list(DIRECT.finditer(line.replace('"$(git', 'bash "$(git'))), [])


if __name__ == "__main__":
    unittest.main()
