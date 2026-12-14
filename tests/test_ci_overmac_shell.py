#!/usr/bin/env python3
import importlib.util
import io
import os
import re
import unittest
from pathlib import Path
from unittest import mock

import yaml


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
        self.assertEqual(calls[0][2]["home_quota_gb"], 0)
        self.assertEqual(calls[1][1], "/leases/om1/exec")
        self.assertEqual(calls[-1][1], "/leases/om1")

    def test_overmac_falls_back_on_missing_or_refused_socket(self):
        for exc in (FileNotFoundError("missing"), ConnectionRefusedError("refused"), PermissionError("denied")):
            with mock.patch.dict(os.environ, {"CMUX_OVERMAC_EXEC": "1", "CMUX_GUI_BACKEND": "", "CMUX_GUI_BACKEND_FALLBACK": ""}), \
                    mock.patch.object(overmac_shell, "call", side_effect=exc), \
                    mock.patch.object(overmac_shell.subprocess, "run", return_value=mock.Mock(returncode=3)) as run, \
                    mock.patch("sys.stderr", new_callable=io.StringIO):
                self.assertEqual(overmac_shell.main(["step.sh"]), 3)
            run.assert_called_once_with(["/bin/bash", os.path.abspath("step.sh")], check=False)

    def test_overmac_socket_unavailable_can_fallback_to_host_world(self):
        with mock.patch.dict(os.environ, {"CMUX_OVERMAC_EXEC": "1", "CMUX_GUI_BACKEND_FALLBACK": "host-world"}), \
                mock.patch.object(overmac_shell, "call", side_effect=ConnectionRefusedError("refused")), \
                mock.patch.object(overmac_shell, "host_world", return_value=5) as hw, \
                mock.patch("sys.stderr", new_callable=io.StringIO):
            self.assertEqual(overmac_shell.main(["step.sh"]), 5)
        hw.assert_called_once_with(os.path.abspath("step.sh"))

    def test_host_world_backend_isolates_home_and_cleans_up(self):
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            out_file = Path(tmp) / "env.txt"
            script = Path(tmp) / "step.sh"
            script.write_text(f'printf "%s\\n%s\\n%s\\n" "$HOME" "$TMPDIR" "$CMUX_GUI_WORLD_DIR" > "{out_file}"\n')
            rc = overmac_shell.main(["--backend", "host-world", str(script)])
            self.assertEqual(rc, 0)
            home, tmpdir, world = out_file.read_text().splitlines()
            self.assertNotEqual(home, os.environ.get("HOME"))
            self.assertTrue(home.startswith(world + os.sep))
            self.assertTrue(tmpdir.startswith(home + os.sep))
            self.assertFalse(Path(world).exists(), "host-world dir must be removed after step exits")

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
            self.assertIn('shell: python3 "${{ github.workspace }}/scripts/ci/overmac-shell.py" {0}', block)
            self.assertIn(f"contains(needs.macos-placement.outputs.overmac_jobs, ' {job} ')", block)

    def test_default_shell_scripts_are_anchored_when_steps_change_directory(self):
        # A relative script in a job default shell resolves against each step's
        # working-directory, so a step under Packages/... cannot find it.
        offenders = []
        for path in sorted((ROOT / ".github/workflows").glob("*.yml")):
            doc = yaml.safe_load(path.read_text()) or {}
            for name, job in (doc.get("jobs") or {}).items():
                run_defaults = ((job or {}).get("defaults") or {}).get("run") or {}
                shell = str(run_defaults.get("shell") or "")
                # An expression such as ${{ github.workspace }} anchors what follows it.
                anchored = re.sub(r"\$\{\{.*?\}\}", "/", shell)
                relative = [
                    token for token in anchored.split()
                    if re.search(r"\.(py|sh|rb|js)$", token)
                    and not token.startswith(("/", "$", "~", "%"))
                ]
                if not relative:
                    continue
                moved = run_defaults.get("working-directory") or any(
                    step.get("working-directory") and not step.get("shell")
                    for step in job.get("steps") or []
                )
                if moved:
                    offenders.append(f"{path.name}:{name}: {shell}")
        self.assertEqual(offenders, [], "anchor the script, e.g. ${{ github.workspace }}/scripts/...")


if __name__ == "__main__":
    unittest.main()
