#!/usr/bin/env python3
"""Exercise the portable contracts of the per-run iOS E2E helpers."""

from __future__ import annotations

import concurrent.futures
import os
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
BACKEND_ENV = ROOT / "scripts/e2e/backend-env.sh"
BACKEND_UP = ROOT / "scripts/e2e/backend-up.sh"
IOS_E2E_RUN = ROOT / "scripts/e2e/ios-e2e-run.sh"

_STRIP_ENV = (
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
)


def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


def _write_exec(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")
    path.chmod(0o755)


class BackendScriptContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        # Pre-create all static executable stubs and copied scripts on the main thread before
        # ThreadPoolExecutor so worker threads never open executables for writing (ETXTBSY-safe).
        cls._base_tmp = Path(tempfile.mkdtemp(prefix="e2e-backend-scripts-"))
        cls._shared_bins = cls._base_tmp / "bins"
        cls._bin_curl = cls._shared_bins / "curl"
        cls._bin_sudo = cls._shared_bins / "sudo"
        cls._bin_docker_sudo = cls._shared_bins / "docker_sudo"
        cls._bin_driver_fail = cls._shared_bins / "driver_fail"
        cls._bin_preflight = cls._shared_bins / "preflight"

        _write_exec(cls._bin_curl / "curl", "#!/bin/sh\nexit 0\n")
        _write_exec(cls._bin_sudo / "sudo", "#!/bin/sh\nexit 0\n")
        for command in ("docker", "sudo"):
            _write_exec(cls._bin_docker_sudo / command, "#!/bin/sh\nexit 0\n")

        swiftc_body = (
            "#!/bin/sh\nout=\"\"; for arg do out=\"$arg\"; done; "
            "printf '#!/bin/sh\\n' > \"$out\"; chmod +x \"$out\"\n"
        )
        _write_exec(cls._bin_driver_fail / "swiftc", swiftc_body)
        _write_exec(
            cls._bin_driver_fail / "xcrun",
            "#!/bin/sh\nif [ \"$1 $2\" = \"simctl list\" ]; then echo 'SIM-UDID (Booted)'; fi\nexit 0\n",
        )
        _write_exec(cls._bin_driver_fail / "axe", "#!/bin/sh\nexit 0\n")

        _write_exec(cls._bin_preflight / "swiftc", swiftc_body)
        _write_exec(
            cls._bin_preflight / "xcrun",
            "#!/bin/sh\n"
            "case \"$1 $2\" in\n"
            "  'simctl list') echo 'SIM-UDID (Booted)' ;;\n"
            "  'simctl listapps') echo 'dev.cmux.ios.preflight' ;;\n"
            "esac\nexit 0\n",
        )
        _write_exec(
            cls._bin_preflight / "axe",
            "#!/bin/sh\n"
            "echo \"$*\" >> \"$FAKE_AXE_CALLS\"\n"
            "if [ \"$1\" = describe-ui ]; then\n"
            "  n=$(cat \"$FAKE_AXE_COUNTER\" 2>/dev/null || echo 0)\n"
            "  [ -f \"$FAKE_AXE_SCREENS\"/$n ] || n=\"$FAKE_AXE_LAST\"\n"
            "  cat \"$FAKE_AXE_SCREENS\"/$n; echo $((n + 1)) > \"$FAKE_AXE_COUNTER\"\n"
            "  exit 0\nfi\n"
            "case \"$*\" in 'tap --id MobileWorkspaceRow-'*) exit 3 ;; esac\n"
            "exit 0\n",
        )

        # Pre-create copied script fixtures on the main thread
        cls._up_fixture = cls._base_tmp / "backend_up_fixture" / "repo"
        up_script = cls._up_fixture / "scripts/e2e/backend-up.sh"
        up_script.parent.mkdir(parents=True)
        (cls._up_fixture / "workers/iroh-v2").mkdir(parents=True)
        (cls._up_fixture / "workers/presence").mkdir(parents=True)
        shutil.copy2(BACKEND_UP, up_script)
        up_script.chmod(0o755)

        cls._ios_fixtures: dict[str, Path] = {}
        for key, copy_ocr in (("driver_fail", True), ("preflight_allow", False), ("preflight_empty", False)):
            fixture = cls._base_tmp / f"ios_{key}" / "repo"
            e2e_dir = fixture / "scripts/e2e"
            e2e_dir.mkdir(parents=True)
            shutil.copy2(IOS_E2E_RUN, e2e_dir / IOS_E2E_RUN.name)
            if copy_ocr:
                shutil.copy2(ROOT / "scripts/e2e/ocr.swift", e2e_dir / "ocr.swift")
            _write_exec(fixture / "scripts/cmux-debug-cli.sh", "#!/bin/sh\nexit 0\n")
            cls._ios_fixtures[key] = fixture

        scenarios = (
            "env_origins",
            "env_wait",
            "env_requires_name",
            "env_cleanup",
            "up_missing_config",
            "up_hold_timeout_complete",
            "up_hold_empty_state",
            "up_unknown_cmd",
            "up_cleanup",
            "ios_driver_fail",
            "ios_preflight_allow",
            "ios_preflight_empty",
        )
        workers = min(_usable_cpus(), len(scenarios), 8)
        if workers >= 2:
            with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
                cls._results = dict(pool.map(cls._run_scenario, scenarios))
        else:
            cls._results = dict(cls._run_scenario(name) for name in scenarios)

    @classmethod
    def tearDownClass(cls) -> None:
        shutil.rmtree(cls._base_tmp, ignore_errors=True)

    @classmethod
    def _run_script(cls, script: Path, *args: str, env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
        child_env = os.environ.copy()
        for name in _STRIP_ENV:
            child_env.pop(name, None)
        child_env.update(env or {})
        return subprocess.run(
            ["bash", str(script), *args],
            cwd=ROOT,
            env=child_env,
            text=True,
            capture_output=True,
            check=False,
            timeout=60,
        )

    @classmethod
    def _run_preflight(cls, key: str, screens: list[str], env_extra: dict[str, str]):
        work = cls._base_tmp / f"work_{key}"
        work.mkdir(parents=True, exist_ok=True)
        fixture = cls._ios_fixtures[key]
        screens_dir = work / "screens"
        screens_dir.mkdir()
        for index, screen in enumerate(screens):
            (screens_dir / str(index)).write_text(screen, encoding="utf-8")
        calls = work / "axe-calls"
        tag = f"preflight-{os.getpid()}-{key}"
        sock_path = f"/tmp/cmux-debug-{tag}.sock"
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.bind(sock_path)
        try:
            env = os.environ.copy()
            env["PATH"] = f"{cls._bin_preflight}:{env['PATH']}"
            env["FAKE_AXE_CALLS"] = str(calls)
            env["FAKE_AXE_SCREENS"] = str(screens_dir)
            env["FAKE_AXE_LAST"] = str(len(screens) - 1)
            env["FAKE_AXE_COUNTER"] = str(work / "n")
            env.update(env_extra)
            result = subprocess.run(
                ["bash", str(fixture / "scripts/e2e" / IOS_E2E_RUN.name), "--tag", tag, "--sim-udid", "SIM-UDID",
                 "--evidence-dir", str(work / "evidence"), "--step-timeout", "2"],
                cwd=fixture, env=env, text=True, capture_output=True, check=False, timeout=120,
            )
        finally:
            sock.close()
            os.unlink(sock_path)
        calls_text = calls.read_text(encoding="utf-8") if calls.exists() else ""
        ui_dump_path = work / "evidence/no-workspace-row-ui.txt"
        ui_dump = ui_dump_path.read_text(encoding="utf-8") if ui_dump_path.exists() else ""
        return result, calls_text, ui_dump

    @classmethod
    def _run_scenario(cls, name: str):
        if name == "env_origins":
            return name, cls._run_script(BACKEND_ENV, "env", "--simctl", env={
                "CMUX_E2E_BACKEND_NAME": "cmux-e2e-backend.example.ts.net",
            })
        if name == "env_wait":
            return name, cls._run_script(
                BACKEND_ENV, "wait", "1",
                env={
                    "CMUX_E2E_BACKEND_NAME": "cmux-e2e-backend.example.ts.net",
                    "PATH": f"{cls._bin_curl}:{os.environ['PATH']}",
                },
            )
        if name == "env_requires_name":
            return name, cls._run_script(BACKEND_ENV, "env")
        if name == "env_cleanup":
            return name, cls._run_script(BACKEND_ENV, "unhosts", env={
                "PATH": f"{cls._bin_sudo}:{os.environ['PATH']}",
            })
        if name == "up_missing_config":
            with tempfile.TemporaryDirectory() as directory:
                secret = "server-key-must-not-appear-in-errors"
                r = cls._run_script(
                    BACKEND_UP, "up",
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
                return name, (r, secret)
        if name == "up_hold_timeout_complete":
            with tempfile.TemporaryDirectory() as directory:
                done_file = Path(directory) / "done"
                base_env = {
                    "CMUX_E2E_BACKEND_NAME": "cmux-e2e-backend.example.ts.net",
                    "CMUX_E2E_BACKEND_STATE_DIR": directory,
                    "CMUX_E2E_BACKEND_DONE_FILE": str(done_file),
                    "CMUX_E2E_WAIT_TIMEOUT_SECONDS": "0",
                }
                timed_out = cls._run_script(BACKEND_UP, "hold", env=base_env)
                done_file.touch()
                completed = cls._run_script(BACKEND_UP, "hold", env=base_env)
                return name, (timed_out, completed)
        if name == "up_hold_empty_state":
            with tempfile.TemporaryDirectory() as directory:
                return name, cls._run_script(
                    BACKEND_UP, "hold",
                    env={
                        "CMUX_E2E_BACKEND_NAME": "cmux-e2e-backend.example.ts.net",
                        "CMUX_E2E_BACKEND_STATE_DIR": directory,
                        "CMUX_E2E_BACKEND_DONE_FILE": str(Path(directory) / "done"),
                        "CMUX_E2E_WAIT_TIMEOUT_SECONDS": "1",
                    },
                )
        if name == "up_unknown_cmd":
            return name, cls._run_script(BACKEND_UP, "unknown", env={
                "CMUX_E2E_BACKEND_NAME": "cmux-e2e-backend.example.ts.net",
            })
        if name == "up_cleanup":
            with tempfile.TemporaryDirectory() as directory:
                env = os.environ.copy()
                env.update({
                    "CMUX_E2E_BACKEND_STATE_DIR": str(Path(directory) / "state"),
                    "PATH": f"{cls._bin_docker_sudo}:{env['PATH']}",
                })
                return name, subprocess.run(
                    ["bash", str(cls._up_fixture / "scripts/e2e/backend-up.sh"), "down"],
                    cwd=cls._up_fixture, env=env, text=True, capture_output=True, check=False, timeout=60,
                )
        if name == "ios_driver_fail":
            with tempfile.TemporaryDirectory() as directory:
                fixture = cls._ios_fixtures["driver_fail"]
                env = os.environ.copy()
                env["PATH"] = f"{cls._bin_driver_fail}:{env['PATH']}"
                return name, subprocess.run(
                    [
                        "bash", str(fixture / "scripts/e2e" / IOS_E2E_RUN.name),
                        "--tag", "driver-contract", "--sim-udid", "SIM-UDID",
                        "--evidence-dir", str(Path(directory) / "evidence"),
                    ],
                    cwd=fixture, env=env, text=True, capture_output=True, check=False, timeout=60,
                )
        if name == "ios_preflight_allow":
            alert = 'SpringBoard "cmux DEV ci-main" Would Like to Send You Notifications Allow'
            empty = '{"AXLabel":"Home"}'
            row = '{"AXUniqueId":"MobileWorkspaceRow-mac\u001fws-1"}'
            return name, cls._run_preflight("preflight_allow", [alert, empty, empty, row],
                                            {"CMUX_E2E_ROW_WAIT_SECONDS": "30"})
        if name == "ios_preflight_empty":
            return name, cls._run_preflight("preflight_empty", ['{"AXLabel":"Home"}'],
                                            {"CMUX_E2E_ROW_WAIT_SECONDS": "2"})
        raise AssertionError(f"unknown scenario: {name}")

    def test_backend_env_emits_the_four_origins_and_simulator_copies(self) -> None:
        result = self._results["env_origins"]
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
        result = self._results["env_wait"]
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("https://cmux-e2e-backend.example.ts.net:8443/v2/health", result.stdout)
        self.assertIn("https://cmux-e2e-backend.example.ts.net:8444/healthz", result.stdout)

    def test_backend_env_requires_the_fixed_certificate_name(self) -> None:
        result = self._results["env_requires_name"]
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("CMUX_E2E_BACKEND_NAME is required", result.stderr)

    def test_backend_env_cleanup_does_not_require_the_backend_name(self) -> None:
        result = self._results["env_cleanup"]
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_backend_up_reports_missing_config_without_echoing_secret_values(self) -> None:
        result, secret = self._results["up_missing_config"]
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("CMUX_E2E_TLS_KEY", result.stderr)
        self.assertNotIn(secret, result.stdout + result.stderr)

    def test_backend_up_hold_times_out_cleanly_and_accepts_completion(self) -> None:
        timed_out, completed = self._results["up_hold_timeout_complete"]
        self.assertEqual(timed_out.returncode, 0, timed_out.stderr)
        self.assertIn("wait-timeout", timed_out.stdout)
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertIn("completion signal received", completed.stdout)

    def test_backend_up_hold_empty_state_dir_has_no_crash_noise(self) -> None:
        result = self._results["up_hold_empty_state"]
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("cat:", result.stderr)
        self.assertNotIn("backend crash: *", result.stderr)

    def test_backend_up_rejects_unknown_commands(self) -> None:
        result = self._results["up_unknown_cmd"]
        self.assertEqual(result.returncode, 2)
        self.assertRegex(result.stderr, r"usage: .*backend-up\.sh up\|hold\|down")

    def test_backend_up_cleanup_does_not_require_the_backend_name(self) -> None:
        result = self._results["up_cleanup"]
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("stopped processes", result.stdout)

    def test_ios_driver_failure_uses_the_documented_machine_marker(self) -> None:
        result = self._results["ios_driver_fail"]
        self.assertNotEqual(result.returncode, 0)
        stderr_lines = result.stderr.rstrip().splitlines()
        self.assertTrue(stderr_lines, result.stdout)
        self.assertTrue(stderr_lines[-1].startswith("E2E FAIL step="), result.stderr)

    def test_ios_driver_preflight_allows_notifications_and_waits_for_the_first_row(self) -> None:
        # Run 48049421757: the notification permission alert was up and Home had no rows yet, and
        # preflight read the list once and failed.
        result, calls, _ = self._results["ios_preflight_allow"]
        self.assertIn("tap --label Allow --udid SIM-UDID", calls, result.stderr)
        self.assertIn("tap --id MobileWorkspaceRow-mac\u001fws-1 ", calls, result.stderr)
        self.assertIn("opening workspace row: MobileWorkspaceRow-mac\u001fws-1", result.stdout)

    def test_ios_driver_preflight_names_a_list_that_never_fills(self) -> None:
        result, calls, ui_dump = self._results["ios_preflight_empty"]
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no MobileWorkspaceRow within 2s of preflight", result.stderr)
        self.assertIn("Home", ui_dump)
        self.assertNotIn("tap --id MobileWorkspaceRow-", calls)


if __name__ == "__main__":
    unittest.main()
