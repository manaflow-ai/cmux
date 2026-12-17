"""The hosted Windows job executes the complete non-interactive Computer Use backend suite."""
from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-tui.yml"
STEP_NAME = "Windows Computer Use native unit tests"
COMMAND = (
    "../scripts/ci/cargo-test-selected.sh -p cmux-computer-use --lib --locked "
    "--target x86_64-pc-windows-gnu platform::windows:: -- --test-threads=1"
)
JOB_CONDITION = "    if: inputs.mode == 'full' || inputs.test_filter == 'windows'"


def validate_native_step(workflow: str) -> None:
    jobs = list(re.finditer(r"^  test-windows:$", workflow, re.M))
    if len(jobs) != 1:
        raise AssertionError("expected one test-windows job")
    job = re.split(r"^  [\w-]+:$", workflow[jobs[0].end():], maxsplit=1, flags=re.M)[0]
    if JOB_CONDITION not in job.splitlines():
        raise AssertionError("native tests must run in full and focused Windows modes")
    steps = list(re.finditer(rf"^      - name: {re.escape(STEP_NAME)}$", job, re.M))
    if len(steps) != 1:
        raise AssertionError("expected one native Windows Computer Use step")
    body = re.split(r"^      (?:- |#)", job[steps[0].end():], maxsplit=1, flags=re.M)[0]
    lines = [line for line in body.splitlines() if line.strip()]
    expected = [
        "        working-directory: cmux-tui",
        "        shell: bash",
        "        run: |",
        "          " + COMMAND,
    ]
    if lines != expected:
        raise AssertionError("native step must execute the full backend via the zero-test guard")


class WindowsComputerUseNative(unittest.TestCase):
    def test_hosted_workflow_runs_native_backend(self):
        validate_native_step(WORKFLOW.read_text(encoding="utf-8"))

    def test_guard_rejects_incomplete_execution(self):
        fixture = "\n".join([
            "jobs:", "  test-windows:", JOB_CONDITION, "    steps:",
            f"      - name: {STEP_NAME}", "        working-directory: cmux-tui",
            "        shell: bash", "        run: |", "          " + COMMAND,
            "      - name: Other tests", "        run: echo ok", "  other:",
        ])
        validate_native_step(fixture)
        mutations = {
            "wrong job": fixture.replace("test-windows:", "test-linux:"),
            "missing step": fixture.replace(STEP_NAME, "Other name"),
            "narrow selector": fixture.replace("platform::windows::", "platform::windows::pure::"),
            "include ignored": fixture.replace("--test-threads=1", "--test-threads=1 --include-ignored"),
            "conditional skip": fixture.replace("        shell: bash", "        if: false\n        shell: bash"),
            "masked failure": fixture.replace(COMMAND, COMMAND + " || true"),
            "continue on error": fixture.replace("        shell: bash", "        continue-on-error: true\n        shell: bash"),
            "commented command": fixture.replace(COMMAND, "# " + COMMAND),
            "bare cargo": fixture.replace("../scripts/ci/cargo-test-selected.sh", "cargo test"),
            "wrong mode": fixture.replace(JOB_CONDITION, "    if: inputs.mode == 'full'"),
        }
        for name, invalid in mutations.items():
            with self.subTest(name=name), self.assertRaises(AssertionError):
                validate_native_step(invalid)


if __name__ == "__main__":
    unittest.main()
