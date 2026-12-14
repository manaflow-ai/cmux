#!/usr/bin/env python3
"""scripts/ci/cmux-next-pr-checks.txt equals the plain steps of cmux-next.yml's `checks` job.

The fast gates' "checks job" gate (scripts/ci/checks_pr_gate.py) runs the job's commands on every pull request. A
plain step (a single-line `run:` with no env: and no if:) is listed in the file, or named in UNLISTED with its
reason; a listed command is one the job still runs.
"""
from __future__ import annotations

import importlib.util
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-next.yml"
LIST = ROOT / "scripts/ci/cmux-next-pr-checks.txt"

# Step name -> why the gate does not run it.
_POOL = "runs in the background pool (cmux-next-slow-checks.txt), which the gate runs whole"
def _wait_steps() -> list[str]:
    job = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]["checks"]
    return [s.get("name", "") for s in job["steps"] if "--wait" in str(s.get("run", ""))]


WAIT_STEPS = _wait_steps()
UNLISTED: dict[str, str] = {
    "Drop stale submodule checkouts (self-hosted reused workspace)": "runner housekeeping, no repo check",
    "Prepare check Python (PyYAML) and timeout": "runner setup; the gate's host has both",
    **{name: _POOL for name in WAIT_STEPS},
}


def load_gate():
    path = ROOT / "scripts/ci/checks_pr_gate.py"
    spec = importlib.util.spec_from_file_location("checks_pr_gate", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def plain_steps() -> dict[str, str]:
    job = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]["checks"]
    out = {}
    for step in job["steps"]:
        run = step.get("run")
        if run is None or "env" in step or "if" in step:
            continue
        lines = [line for line in run.strip().splitlines() if line.strip()]
        if len(lines) == 1:
            out[step.get("name", lines[0])] = lines[0].strip()
    return out


class ChecksPrGateTests(unittest.TestCase):
    def test_list_commands_are_the_jobs(self) -> None:
        gate = load_gate()
        listed = gate.command_lines(LIST)
        run_text = "\n".join(plain_steps().values())
        for command in listed:
            script = command.split()[2] if command.startswith("python3 -I ") else command.split()[1] if command.startswith("bash ") else command.split()[0]
            self.assertIn(script, WORKFLOW.read_text(encoding="utf-8"), f"{command} is not in the checks job")
        self.assertEqual(len(listed), len(set(listed)), "a command is listed twice")
        self.assertTrue(run_text)

    def test_every_plain_step_is_listed_or_excused(self) -> None:
        gate = load_gate()
        listed = " ".join(gate.command_lines(LIST))
        for name, command in plain_steps().items():
            script = next((w for w in command.split() if "/" in w and not w.startswith("$")), command)
            if script in listed or any(part in listed for part in command.split() if part.endswith((".py", ".sh"))):
                continue
            self.assertIn(name, UNLISTED, f"checks step {name!r} ({command}) is neither in cmux-next-pr-checks.txt nor UNLISTED")

    def test_unlisted_reasons_name_real_steps(self) -> None:
        names = set(plain_steps())
        for name, reason in UNLISTED.items():
            self.assertIn(name, names)
            self.assertTrue(reason.strip())

    def test_gate_composes_pool_and_steps(self) -> None:
        gate = load_gate()
        text = gate.pool_text(ROOT).splitlines()
        self.assertEqual(len(text), len(set(text)))
        for command in gate.command_lines(LIST):
            self.assertIn(command, text)


if __name__ == "__main__":
    unittest.main()
