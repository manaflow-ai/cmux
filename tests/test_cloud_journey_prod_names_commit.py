#!/usr/bin/env python3
"""cloud-journey-prod.yml: each production journey says what it proved: its verdict and the commits that served it.

cmuxterm-hq's NOW (now_cloud_deploy_gate.py) counts a deploy as proven only by a "Cloud journey verdict" beside a "Cloud
journey live commit" annotation. These journeys ran every 15 minutes and wrote neither, so the platform's deploys stood
unproven while journeys on them passed. This runs the workflow's own step with a stand-in curl and bun.
"""

from __future__ import annotations

import os
import re
import subprocess
import tempfile
import textwrap
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "cloud-journey-prod.yml"
A, B, V = "a" * 40, "b" * 40, "c" * 40


def script() -> str:
    job = WORKFLOW.read_text().split("\n  journey:\n", 1)[1].split("\n  preclaim:\n", 1)[0]
    step = next(b for b in re.split(r"\n(?=      - )", job) if "id: journey\n" in b)
    return textwrap.dedent(step.split("        run: |\n", 1)[1])


def run(journey_exit: int = 0, capacity_only: bool = False, after: str | None = A) -> tuple[int, list[str]]:
    """(exit, annotations). AFTER: the platform commit once the journey ran (None: health does not answer)."""
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        (root / "bin").mkdir()

        def stub(name: str, body: str) -> None:
            path = root / "bin" / name
            path.write_text("#!/bin/bash\n" + body)
            path.chmod(0o755)

        stub("curl", f'case "$*" in *vm.cmux.dev*) c={V};; *) if [ -e "{root}/ran" ]; then c={after or ""}; else c={A}; fi;; esac\n'
                     '[ -n "$c" ] || exit 28\nprintf "HTTP/2 200\\r\\nX-Cmux-Commit: %s\\r\\n\\r\\n" "$c"\n')
        stub("bun", f'case "$*" in *--capacity-only*) exit {0 if capacity_only else 1};; esac\ntouch "{root}/ran"; exit {journey_exit}\n')
        env = {"PATH": f"{root}/bin:{os.environ['PATH']}", "HOME": directory, "RUNNER_TEMP": directory,
               "GITHUB_STEP_SUMMARY": f"{root}/summary", "AGENT": "codex", "MODEL": "stub", "TUI_SOURCE": "", "TUI_COMMIT": "",
               "CMUX_TUI": "/bin/true", "MAC_BACK": "0", "IDLE_PAUSE": "", "STANDBY_SIZE": "default"}
        done = subprocess.run(["bash", "-c", script()], env=env, cwd=directory, capture_output=True, text=True, timeout=60)
        return done.returncode, [line for line in done.stdout.splitlines() if line.startswith("::notice title=Cloud journey")]


def notes(result: str, commit: str) -> list[str]:
    return [f"::notice title=Cloud journey verdict::target=prod result={result}",
            f"::notice title=Cloud journey live commit::target=prod commit={commit} vm_commit={V}"]


class NamesCommitTests(unittest.TestCase):
    def test_a_pass_names_the_commits_that_served_it(self):
        self.assertEqual(run(), (0, notes("pass", A)))

    def test_a_deploy_during_the_journey_proves_no_commit(self):
        self.assertEqual(run(after=B), (0, notes("pass", "unknown")))
        self.assertEqual(run(after=None), (0, notes("pass", "unknown")))

    def test_a_red_keeps_its_exit_and_a_full_team_is_not_run(self):
        self.assertEqual(run(journey_exit=1), (1, notes("red", A)))
        self.assertEqual(run(journey_exit=1, capacity_only=True), (1, notes("not-run", A)))


if __name__ == "__main__":
    unittest.main()
