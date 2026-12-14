"""Nightly loads the overlay helper at the workflow SHA in staged checkouts."""
from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WF = ROOT / ".github/workflows/nightly.yml"
HELPER = ".github/scripts/nightly/ci-infra-overlay.sh"
WORKFLOW_SHA = "a" * 40


class NightlyScripts(unittest.TestCase):
    def test_a_staged_checkout_uses_the_workflow_helper_and_caches_it(self) -> None:
        jobs = yaml.safe_load(WF.read_text(encoding="utf-8"))["jobs"]
        step = next(
            step for job in jobs.values() for step in job.get("steps", [])
            if step.get("name", "").startswith("Run cmux-infra's CI scripts at ci-stable (")
        )
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            workspace = root / "workspace"
            (workspace / ".publish-tooling/scripts/ci").mkdir(parents=True)
            # A worktree file at this path could be from the build SHA.
            (workspace / HELPER).parent.mkdir(parents=True)
            (workspace / HELPER).write_text("exit 99\n")
            curl = root / "curl"
            curl.write_text(
                '#!/bin/bash\n'
                'set -eu\n'
                '[ "$1" = -q ] && [ "$4" = 15 ] && [ "$5" = -o ]\n'
                '[ "$7" = "$EXPECTED_URL" ]\n'
                'printf \'echo overlay-from-workflow-sha\\n\' > "$6"\n'
                'echo called >> "$RUNNER_TEMP/fetches"\n'
            )
            curl.chmod(0o755)
            env = {
                **os.environ,
                "PATH": f"{root}:{os.environ['PATH']}",
                "GITHUB_WORKSPACE": str(workspace),
                "GITHUB_REPOSITORY": "manaflow-ai/cmux",
                "GITHUB_WORKFLOW_SHA": WORKFLOW_SHA,
                "GLAEDA_GIT_MIRROR_DIR": str(root / "no-mirror"),
                "RUNNER_TEMP": tmp,
                "EXPECTED_URL": f"https://raw.githubusercontent.com/manaflow-ai/cmux/{WORKFLOW_SHA}/{HELPER}",
            }
            for _ in range(2):
                result = subprocess.run(["bash", "-c", step["run"]], cwd=workspace, env=env,
                                        capture_output=True, text=True, timeout=15)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("overlay-from-workflow-sha", result.stdout)
            self.assertEqual((root / "fetches").read_text().splitlines(), ["called"])


if __name__ == "__main__":
    unittest.main()
