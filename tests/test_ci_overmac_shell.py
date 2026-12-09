#!/usr/bin/env python3
import importlib.util
import io
import os
import re
import unittest
from pathlib import Path
from unittest import mock


ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("overmac_shell", ROOT / "scripts/ci/overmac-shell.py")
assert SPEC and SPEC.loader
overmac_shell = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(overmac_shell)


class OvermacShell(unittest.TestCase):
    def test_without_overmac_exec_runs_the_step_directly(self):
        with mock.patch.dict(os.environ, {"CMUX_OVERMAC_EXEC": ""}), \
                mock.patch.object(overmac_shell.subprocess, "run", return_value=mock.Mock(returncode=7)) as run:
            self.assertEqual(overmac_shell.main(["step.sh"]), 7)
        run.assert_called_once_with(["/bin/bash", os.path.abspath("step.sh")], check=False)

    def test_overmac_exec_streams_output_and_releases_lease(self):
        calls = []

        def fake_call(method, path, body=None):
            calls.append((method, path, body))
            if method == "POST" and path == "/leases":
                return {"id": "om1"}
            if method == "POST" and path == "/leases/om1/exec":
                return {"id": "ex1"}
            if method == "GET":
                return {"done": True, "exit_code": 4, "offset": 3, "output": "ok\n"}
            return {}

        with mock.patch.dict(os.environ, {"CMUX_OVERMAC_EXEC": "1", "GITHUB_RUN_ID": "9", "GITHUB_JOB": "swift"}), \
                mock.patch.object(overmac_shell, "call", side_effect=fake_call), \
                mock.patch.object(overmac_shell.os, "getpid", return_value=42), \
                mock.patch.object(overmac_shell.os, "getcwd", return_value="/workspace"), \
                mock.patch("sys.stdout", new_callable=io.StringIO) as stdout:
            result = overmac_shell.main(["step.sh"])

        self.assertEqual(result, 4)
        self.assertEqual(stdout.getvalue(), "ok\n")
        self.assertEqual([method for method, _, _ in calls], ["POST", "POST", "GET", "DELETE"])
        self.assertEqual(calls[0][2]["holder_pid"], 42)
        self.assertEqual(calls[1][1], "/leases/om1/exec")
        self.assertEqual(calls[-1][1], "/leases/om1")

    def test_workflow_routes_each_gui_job_before_side_fallback(self):
        workflow = (ROOT / ".github/workflows/cmux-next.yml").read_text()
        for job in ("swift-test", "daemon-test", "generated-files"):
            start = workflow.index(f"  {job}:\n")
            after_header = start + len(f"  {job}:\n")
            next_match = re.search(r"\n  [A-Za-z0-9][A-Za-z0-9_-]*:\n", workflow[after_header:])
            next_job = after_header + next_match.start() if next_match else len(workflow)
            block = workflow[start:next_job]
            runs_on = next(line for line in block.splitlines() if "runs-on:" in line)
            self.assertIn("contains(needs.macos-placement.outputs.overmac_jobs", runs_on)
            self.assertLess(
                runs_on.index("overmac_jobs"),
                runs_on.index("vars.CI_SIDE_LANE_RUNNER || fromJSON(vars.RUNNER_POOLS).macos_26"),
            )
            # The job's own path, not the step's working directory: a step under `working-directory:
            # Packages/macOS/CmuxNext` looked for Packages/macOS/CmuxNext/scripts/ci/overmac-shell.py and
            # exited 2 (feat-cmux-next run 48395332285, cmux-next daemon tests).
            self.assertIn('shell: python3 "${{ github.workspace }}/scripts/ci/overmac-shell.py" {0}', block)
            self.assertNotIn("shell: python3 scripts/ci/overmac-shell.py", block)
            self.assertIn(f"contains(needs.macos-placement.outputs.overmac_jobs, ' {job} ')", block)


if __name__ == "__main__":
    unittest.main()
