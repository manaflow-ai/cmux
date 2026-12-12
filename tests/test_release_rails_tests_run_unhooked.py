#!/usr/bin/env python3
"""The release rails tests run in a runtime with nothing preloaded.

scripts/cmux-next/release/guards.ts runtimeInjection makes a production apply or adopt refuse a runtime started
with --preload/--require (BUN_OPTIONS, NODE_OPTIONS, execArgv). The CI API call log (scripts/ci/api_call_log/env.sh,
laid over the checkout by the ci-infra overlay) exports BUN_OPTIONS=--preload=.../fetch_hook.cjs in every bash
step, so `bun test` itself started hooked and every production case of db-release.test.ts and strict.test.ts
read "production refuses code injected into the runtime" (base run 48983774119, 7 failures). The step clears
both variables for the test runner only; the guard and its tests stay as they are.

This runs the step's own script with a fake bun and git on PATH and BUN_OPTIONS/NODE_OPTIONS set, as the overlay
sets them, and reads what bun saw.
"""
from __future__ import annotations

import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
WORKFLOW = ROOT / ".github/workflows/release-rails.yml"
STEP = "- name: Rails tests ("


def step_script() -> str:
    lines = WORKFLOW.read_text().splitlines()
    start = next(i for i, line in enumerate(lines) if line.strip().startswith(STEP))
    step_indent = len(lines[start]) - len(lines[start].lstrip())
    i = start + 1
    while i < len(lines):
        line = lines[i]
        indent = len(line) - len(line.lstrip())
        if line.strip() and indent <= step_indent:
            raise AssertionError("the Rails tests step has no `run: |` block")
        if re.match(r"\s*run:\s*\|\s*$", line):
            run_indent = indent
            break
        i += 1
    body: list[str] = []
    for line in lines[i + 1:]:
        if line.strip() and len(line) - len(line.lstrip()) <= run_indent:
            break
        body.append(line.strip())
    return "\n".join(body) + "\n"


class ReleaseRailsTestsRunUnhooked(unittest.TestCase):
    def test_bun_test_starts_without_a_preload(self) -> None:
        script = step_script()
        self.assertIn("bun test", script)
        with tempfile.TemporaryDirectory() as tmp:
            bin_dir = Path(tmp) / "bin"
            bin_dir.mkdir()
            seen = Path(tmp) / "seen"
            (bin_dir / "bun").write_text(
                "#!/bin/sh\n"
                f"printf 'args=%s\\nBUN_OPTIONS=%s\\nNODE_OPTIONS=%s\\n' \"$*\" \"${{BUN_OPTIONS-<unset>}}\" \"${{NODE_OPTIONS-<unset>}}\" >> '{seen}'\n"
            )
            (bin_dir / "git").write_text("#!/bin/sh\nexit 0\n")
            for tool in ("bun", "git"):
                (bin_dir / tool).chmod(0o755)
            env = {
                "PATH": f"{bin_dir}:/usr/bin:/bin",
                "HOME": tmp,
                "BUN_OPTIONS": f"--preload={tmp}/api-call-log/js/fetch_hook.cjs",
                "NODE_OPTIONS": f"--require={tmp}/api-call-log/js/fetch_hook.cjs",
            }
            proc = subprocess.run(["bash", "-eo", "pipefail", "-c", script], env=env, cwd=tmp,
                                  capture_output=True, text=True, timeout=60)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            out = seen.read_text()
        self.assertIn("args=test", out)
        self.assertIn("BUN_OPTIONS=<unset>", out, "bun test started with the API call log's preload: " + out)
        self.assertIn("NODE_OPTIONS=<unset>", out, "bun test started with the API call log's require: " + out)


if __name__ == "__main__":
    unittest.main()
