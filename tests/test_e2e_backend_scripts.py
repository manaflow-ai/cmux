#!/usr/bin/env python3
"""Exercise the portable contracts of the per-run iOS E2E helpers."""

from __future__ import annotations

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
BACKEND_ENV = ROOT / "scripts/e2e/backend-env.sh"
BACKEND_UP = ROOT / "scripts/e2e/backend-up.sh"
IOS_E2E_RUN = ROOT / "scripts/e2e/ios-e2e-run.sh"
IOS_E2E_WORKFLOW = ROOT / ".github/workflows/ios-e2e.yml"
REQUIRE_NAME_STEP = "      - name: Require the CMUX_E2E_BACKEND_NAME repository variable"


class BackendScriptContractTests(unittest.TestCase):
    def run_script(self, script: Path, *args: str, env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
        child_env = os.environ.copy()
        for name in (
            "CMUX_E2E_BACKEND_NAME",
            "CMUX_E2E_BACKEND_TAILNET_HOSTNAME",
            "CMUX_E2E_BACKEND_STATE_DIR",
            "CMUX_E2E_BACKEND_DONE_FILE",
            "CMUX_E2E_WAIT_TIMEOUT_SECONDS",
            "CMUX_E2E_STACK_PROJECT_ID",
            "CMUX_E2E_STACK_PUBLISHABLE_KEY",
            "CMUX_E2E_STACK_SERVER_KEY",
            "CMUX_E2E_IROH_RELAY_BIN",
            "CMUX_E2E_TLS_CERT",
            "CMUX_E2E_TLS_KEY",
        ):
            child_env.pop(name, None)
        child_env.update(env or {})
        return subprocess.run(
            ["bash", str(script), *args],
            cwd=ROOT,
            env=child_env,
            text=True,
            capture_output=True,
            check=False,
        )

    def run_backend_up_fixture(self, *args: str) -> subprocess.CompletedProcess[str]:
        with tempfile.TemporaryDirectory() as directory:
            fixture = Path(directory) / "repo"
            script = fixture / "scripts/e2e/backend-up.sh"
            script.parent.mkdir(parents=True)
            (fixture / "workers/iroh-v2").mkdir(parents=True)
            (fixture / "workers/presence").mkdir(parents=True)
            shutil.copy2(BACKEND_UP, script)
            script.chmod(0o755)

            fake_bin = Path(directory) / "bin"
            fake_bin.mkdir()
            for command in ("docker", "sudo"):
                fake = fake_bin / command
                fake.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
                fake.chmod(0o755)

            env = os.environ.copy()
            env.update({
                "CMUX_E2E_BACKEND_STATE_DIR": str(Path(directory) / "state"),
                "PATH": f"{fake_bin}:{env['PATH']}",
            })
            return subprocess.run(
                ["bash", str(script), *args],
                cwd=fixture,
                env=env,
                text=True,
                capture_output=True,
                check=False,
            )

    def test_backend_env_emits_the_four_origins_and_simulator_copies(self) -> None:
        result = self.run_script(BACKEND_ENV, "env", "--simctl", env={
            "CMUX_E2E_BACKEND_NAME": "cmux-e2e-backend.example.ts.net",
        })
        self.assertEqual(result.returncode, 0, result.stderr)
        lines = result.stdout.splitlines()
        self.assertEqual(
            lines,
            [
                "CMUX_IROH_V2_BASE_URL=https://cmux-e2e-backend.example.ts.net:8443",
                "SIMCTL_CHILD_CMUX_IROH_V2_BASE_URL=https://cmux-e2e-backend.example.ts.net:8443",
                "CMUX_IROH_V2_ENVIRONMENT=development",
                "SIMCTL_CHILD_CMUX_IROH_V2_ENVIRONMENT=development",
                "CMUX_IROH_V2_FORCE_RELAY=1",
                "SIMCTL_CHILD_CMUX_IROH_V2_FORCE_RELAY=1",
                "CMUX_PRESENCE_BASE_URL=https://cmux-e2e-backend.example.ts.net:8444",
                "SIMCTL_CHILD_CMUX_PRESENCE_BASE_URL=https://cmux-e2e-backend.example.ts.net:8444",
            ],
        )

    def test_backend_env_wait_uses_bounded_health_probes(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            fake_curl = Path(directory) / "curl"
            fake_curl.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            fake_curl.chmod(0o755)
            result = self.run_script(
                BACKEND_ENV,
                "wait",
                "1",
                env={
                    "CMUX_E2E_BACKEND_NAME": "cmux-e2e-backend.example.ts.net",
                    "PATH": f"{directory}:{os.environ['PATH']}",
                },
            )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("https://cmux-e2e-backend.example.ts.net:8443/v2/health", result.stdout)
        self.assertIn("https://cmux-e2e-backend.example.ts.net:8444/healthz", result.stdout)

    def test_backend_env_requires_the_fixed_certificate_name(self) -> None:
        result = self.run_script(BACKEND_ENV, "env")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("CMUX_E2E_BACKEND_NAME is required", result.stderr)

    def test_backend_env_cleanup_does_not_require_the_backend_name(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            fake_sudo = Path(directory) / "sudo"
            fake_sudo.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            fake_sudo.chmod(0o755)
            result = self.run_script(
                BACKEND_ENV,
                "unhosts",
                env={"PATH": f"{directory}:{os.environ['PATH']}"},
            )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_backend_up_reports_missing_config_without_echoing_secret_values(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            secret = "server-key-must-not-appear-in-errors"
            result = self.run_script(
                BACKEND_UP,
                "up",
                env={
                    "CMUX_E2E_BACKEND_NAME": "cmux-e2e-backend.example.ts.net",
                    "CMUX_E2E_BACKEND_STATE_DIR": directory,
                    "CMUX_E2E_STACK_PROJECT_ID": "project",
                    "CMUX_E2E_STACK_PUBLISHABLE_KEY": "publishable",
                    "CMUX_E2E_STACK_SERVER_KEY": secret,
                    "CMUX_E2E_IROH_RELAY_BIN": "/bin/sh",
                    "CMUX_E2E_TLS_CERT": "certificate",
                },
            )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("CMUX_E2E_TLS_KEY", result.stderr)
        self.assertNotIn(secret, result.stdout + result.stderr)

    def test_backend_up_hold_times_out_cleanly_and_accepts_completion(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            done_file = Path(directory) / "done"
            base_env = {
                "CMUX_E2E_BACKEND_NAME": "cmux-e2e-backend.example.ts.net",
                "CMUX_E2E_BACKEND_STATE_DIR": directory,
                "CMUX_E2E_BACKEND_DONE_FILE": str(done_file),
                "CMUX_E2E_WAIT_TIMEOUT_SECONDS": "0",
            }
            timed_out = self.run_script(BACKEND_UP, "hold", env=base_env)
            done_file.touch()
            completed = self.run_script(BACKEND_UP, "hold", env=base_env)

        self.assertEqual(timed_out.returncode, 0, timed_out.stderr)
        self.assertIn("wait-timeout", timed_out.stdout)
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertIn("completion signal received", completed.stdout)

    def test_backend_up_hold_empty_state_dir_has_no_crash_noise(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            result = self.run_script(
                BACKEND_UP,
                "hold",
                env={
                    "CMUX_E2E_BACKEND_NAME": "cmux-e2e-backend.example.ts.net",
                    "CMUX_E2E_BACKEND_STATE_DIR": directory,
                    "CMUX_E2E_BACKEND_DONE_FILE": str(Path(directory) / "done"),
                    "CMUX_E2E_WAIT_TIMEOUT_SECONDS": "1",
                },
            )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("cat:", result.stderr)
        self.assertNotIn("backend crash: *", result.stderr)

    def require_name_steps(self) -> dict[str, str]:
        """The run script of the step that checks the repository variable, per job that needs the backend name."""
        steps: dict[str, str] = {}
        job = ""
        lines = IOS_E2E_WORKFLOW.read_text().splitlines()
        for i, line in enumerate(lines):
            if line.startswith("  ") and not line.startswith("   ") and line.rstrip().endswith(":"):
                job = line.strip()[:-1]
            if line == REQUIRE_NAME_STEP:
                self.assertEqual(lines[i + 1], "        run: |", job)
                body = []
                for row in lines[i + 2:]:
                    if not row.startswith("          "):
                        break
                    body.append(row[10:])
                steps[job] = "\n".join(body) + "\n"
        return steps

    def test_ios_e2e_fails_loudly_without_the_backend_name_variable(self) -> None:
        steps = self.require_name_steps()
        self.assertEqual(sorted(steps), ["backend", "mac-ios-e2e"])
        for job, script in steps.items():
            env = {k: v for k, v in os.environ.items() if k != "CMUX_E2E_BACKEND_NAME"}
            empty = subprocess.run(["bash", "-c", script], env={**env, "CMUX_E2E_BACKEND_NAME": ""},
                                   capture_output=True, text=True, check=False)
            self.assertNotEqual(empty.returncode, 0, job)
            self.assertIn("::error", empty.stdout, job)
            self.assertIn("repository variable CMUX_E2E_BACKEND_NAME", empty.stdout, job)
            self.assertIn("Settings > Secrets and variables > Actions > Variables", empty.stdout, job)
            unset = subprocess.run(["bash", "-c", script], env=env, capture_output=True, text=True, check=False)
            self.assertNotEqual(unset.returncode, 0, job)
            ok = subprocess.run(["bash", "-c", script], env={**env, "CMUX_E2E_BACKEND_NAME": "e2e.example.com"},
                                capture_output=True, text=True, check=False)
            self.assertEqual(ok.returncode, 0, job)
            self.assertNotIn("::error", ok.stdout, job)

    def test_backend_up_rejects_unknown_commands(self) -> None:
        result = self.run_script(BACKEND_UP, "unknown", env={
            "CMUX_E2E_BACKEND_NAME": "cmux-e2e-backend.example.ts.net",
        })
        self.assertEqual(result.returncode, 2)
        self.assertRegex(result.stderr, r"usage: .*backend-up\.sh up\|hold\|down")

    def test_backend_up_cleanup_does_not_require_the_backend_name(self) -> None:
        result = self.run_backend_up_fixture("down")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("stopped processes", result.stdout)

    def test_ios_driver_failure_uses_the_documented_machine_marker(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            fixture = Path(directory) / "repo"
            e2e_dir = fixture / "scripts/e2e"
            e2e_dir.mkdir(parents=True)
            shutil.copy2(IOS_E2E_RUN, e2e_dir / IOS_E2E_RUN.name)
            shutil.copy2(ROOT / "scripts/e2e/ocr.swift", e2e_dir / "ocr.swift")

            debug_cli = fixture / "scripts/cmux-debug-cli.sh"
            debug_cli.parent.mkdir(parents=True, exist_ok=True)
            debug_cli.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            debug_cli.chmod(0o755)

            fake_bin = Path(directory) / "bin"
            fake_bin.mkdir()
            swiftc = fake_bin / "swiftc"
            swiftc.write_text(
                "#!/bin/sh\nout=\"\"; for arg do out=\"$arg\"; done; "
                "printf '#!/bin/sh\\n' > \"$out\"; chmod +x \"$out\"\n",
                encoding="utf-8",
            )
            swiftc.chmod(0o755)
            xcrun = fake_bin / "xcrun"
            xcrun.write_text(
                "#!/bin/sh\n"
                "if [ \"$1 $2\" = \"simctl list\" ]; then echo 'SIM-UDID (Booted)'; fi\n"
                "exit 0\n",
                encoding="utf-8",
            )
            xcrun.chmod(0o755)
            axe = fake_bin / "axe"
            axe.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            axe.chmod(0o755)

            env = os.environ.copy()
            env["PATH"] = f"{fake_bin}:{env['PATH']}"
            result = subprocess.run(
                [
                    "bash",
                    str(e2e_dir / IOS_E2E_RUN.name),
                    "--tag",
                    "driver-contract",
                    "--sim-udid",
                    "SIM-UDID",
                    "--evidence-dir",
                    str(Path(directory) / "evidence"),
                ],
                cwd=fixture,
                env=env,
                text=True,
                capture_output=True,
                check=False,
            )

        self.assertNotEqual(result.returncode, 0)
        stderr_lines = result.stderr.rstrip().splitlines()
        self.assertTrue(stderr_lines, result.stdout)
        self.assertTrue(stderr_lines[-1].startswith("E2E FAIL step="), result.stderr)

    def run_preflight_fixture(self, directory: str, screens: list[str], env_extra: dict[str, str]) -> tuple[subprocess.CompletedProcess[str], str]:
        """The driver up to the workspace-row tap. The fake axe answers describe-ui with SCREENS in turn
        (the last one repeats) and fails the row tap, so the run stops right after preflight picks a row."""
        import socket

        fixture = Path(directory) / "repo"
        e2e_dir = fixture / "scripts/e2e"
        e2e_dir.mkdir(parents=True)
        shutil.copy2(IOS_E2E_RUN, e2e_dir / IOS_E2E_RUN.name)
        debug_cli = fixture / "scripts/cmux-debug-cli.sh"
        debug_cli.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        debug_cli.chmod(0o755)
        fake_bin = Path(directory) / "bin"
        fake_bin.mkdir()
        (fake_bin / "swiftc").write_text(
            "#!/bin/sh\nout=\"\"; for arg do out=\"$arg\"; done; "
            "printf '#!/bin/sh\\n' > \"$out\"; chmod +x \"$out\"\n",
            encoding="utf-8",
        )
        (fake_bin / "xcrun").write_text(
            "#!/bin/sh\n"
            "case \"$1 $2\" in\n"
            "  'simctl list') echo 'SIM-UDID (Booted)' ;;\n"
            "  'simctl listapps') echo 'dev.cmux.ios.preflight' ;;\n"
            "esac\nexit 0\n",
            encoding="utf-8",
        )
        screens_dir = Path(directory) / "screens"
        screens_dir.mkdir()
        for index, screen in enumerate(screens):
            (screens_dir / str(index)).write_text(screen, encoding="utf-8")
        calls = Path(directory) / "axe-calls"
        (fake_bin / "axe").write_text(
            "#!/bin/sh\n"
            f"echo \"$*\" >> '{calls}'\n"
            "if [ \"$1\" = describe-ui ]; then\n"
            f"  n=$(cat '{directory}/n' 2>/dev/null || echo 0)\n"
            f"  [ -f '{screens_dir}'/$n ] || n={len(screens) - 1}\n"
            f"  cat '{screens_dir}'/$n; echo $((n + 1)) > '{directory}/n'\n"
            "  exit 0\nfi\n"
            "case \"$*\" in 'tap --id MobileWorkspaceRow-'*) exit 3 ;; esac\n"
            "exit 0\n",
            encoding="utf-8",
        )
        for name in ("swiftc", "xcrun", "axe"):
            (fake_bin / name).chmod(0o755)
        tag = f"preflight-{os.getpid()}-{len(screens)}"
        sock_path = f"/tmp/cmux-debug-{tag}.sock"
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.bind(sock_path)
        try:
            env = os.environ.copy()
            env["PATH"] = f"{fake_bin}:{env['PATH']}"
            env.update(env_extra)
            result = subprocess.run(
                ["bash", str(e2e_dir / IOS_E2E_RUN.name), "--tag", tag, "--sim-udid", "SIM-UDID",
                 "--evidence-dir", str(Path(directory) / "evidence"), "--step-timeout", "2"],
                cwd=fixture, env=env, text=True, capture_output=True, check=False, timeout=120,
            )
        finally:
            sock.close()
            os.unlink(sock_path)
        return result, calls.read_text(encoding="utf-8") if calls.exists() else ""

    def test_ios_driver_preflight_allows_notifications_and_waits_for_the_first_row(self) -> None:
        # Run 48049421757: the notification permission alert was up and Home had no rows yet, and
        # preflight read the list once and failed.
        alert = 'SpringBoard "cmux DEV ci-main" Would Like to Send You Notifications Allow'
        empty = '{"AXLabel":"Home"}'
        row = '{"AXUniqueId":"MobileWorkspaceRow-mac\u001fws-1"}'
        with tempfile.TemporaryDirectory() as directory:
            result, calls = self.run_preflight_fixture(directory, [alert, empty, empty, row], {"CMUX_E2E_ROW_WAIT_SECONDS": "30"})
        self.assertIn("tap --label Allow --udid SIM-UDID", calls, result.stderr)
        self.assertIn("tap --id MobileWorkspaceRow-mac\u001fws-1 ", calls, result.stderr)
        self.assertIn("opening workspace row: MobileWorkspaceRow-mac\u001fws-1", result.stdout)

    def test_ios_driver_preflight_names_a_list_that_never_fills(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            result, calls = self.run_preflight_fixture(directory, ['{"AXLabel":"Home"}'], {"CMUX_E2E_ROW_WAIT_SECONDS": "2"})
            ui_dump = (Path(directory) / "evidence/no-workspace-row-ui.txt").read_text(encoding="utf-8")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no MobileWorkspaceRow within 2s of preflight", result.stderr)
        self.assertIn("Home", ui_dump)
        self.assertNotIn("tap --id MobileWorkspaceRow-", calls)


if __name__ == "__main__":
    unittest.main()
