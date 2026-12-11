#!/usr/bin/env python3
"""Regression tests for the RC dry-run Git ref move."""

from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "ci" / "rc_intel_dry_ref.sh"
WORKFLOW = ROOT / ".github" / "workflows" / "rc-intel-dry-run.yml"


class RcIntelDryRefTests(unittest.TestCase):
    def test_workflow_checks_out_and_invokes_the_ref_move_helper(self) -> None:
        workflow = WORKFLOW.read_text(encoding="utf-8")
        self.assertIn("scripts/ci/rc_intel_dry_ref.sh", workflow)
        self.assertIn(
            'bash .gh-budget-tooling/scripts/ci/rc_intel_dry_ref.sh "$GITHUB_REPOSITORY" "$BRANCH" "$sha"',
            workflow,
        )

    def run_move(self, gh_body: str) -> subprocess.CompletedProcess[str]:
        with tempfile.TemporaryDirectory() as temp:
            temp_path = Path(temp)
            gh = temp_path / "gh"
            state = temp_path / "state"
            calls = temp_path / "calls"
            gh.write_text(
                "#!/bin/bash\n"
                "set -eu\n"
                f"state={state!s}\n"
                f"calls={calls!s}\n"
                "printf '%s\\n' \"$*\" >> \"$calls\"\n"
                + gh_body,
                encoding="utf-8",
            )
            gh.chmod(0o755)
            env = os.environ.copy()
            env["PATH"] = f"{temp}:{env['PATH']}"
            return subprocess.run(
                [str(SCRIPT), "manaflow-ai/cmux", "rc-dry/intel-check", "a" * 40],
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )

    def test_create_server_error_is_reconciled_with_patch(self) -> None:
        result = self.run_move(
            "args=\"$*\"\n"
            "case \"$args\" in\n"
            "  *'git/ref/heads/rc-dry/intel-check'*)\n"
            "    if [ -e \"$state\" ]; then exit 0; else exit 1; fi ;;\n"
            "  *'git/refs'*)\n"
            "    : > \"$state\"\n"
            "    echo 'HTTP 500: Failed to create ref' >&2\n"
            "    exit 1 ;;\n"
            "  *'-X PATCH'*) exit 0 ;;\n"
            "  *) echo \"unexpected gh call: $args\" >&2; exit 1 ;;\n"
            "esac\n"
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_existing_ref_is_updated(self) -> None:
        result = self.run_move(
            "case \"$*\" in\n"
            "  *'git/ref/heads/rc-dry/intel-check'*) exit 0 ;;\n"
            "  *'-X PATCH'*) exit 0 ;;\n"
            "  *) echo \"unexpected gh call: $*\" >&2; exit 1 ;;\n"
            "esac\n"
        )
        self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == "__main__":
    unittest.main()
