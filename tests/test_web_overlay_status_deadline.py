#!/usr/bin/env python3
"""`web-overlay.sh status` answers within a deadline and says what it waited on; it never hangs.

On a fleet Mac `status` hung 5 minutes and blocked renders on a slot: it asked the `cmux` on PATH
for `updates.liveWebReload`, and that was a Classic app's CLI whose exec never got past _dyld_start
(the launch check of a quarantined app). A `timeout` around the script killed bash and left the
CLI running, one leaked process per try.

Detector: a CLI that never answers stands in for that exec. Each case fails if `status` waits on it
unbounded, if it does not name what it waited on, or if the stuck process outlives `status`.
"""

import os
import stat
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/cmux-next/web-overlay.sh"


def executable(path: Path, body: str) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(body)
    path.chmod(path.stat().st_mode | stat.S_IEXEC)
    return path


def alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    state = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    return bool(state) and not state.startswith("Z")


class WebOverlayStatusDeadlineTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="web-overlay-deadline-"))
        self.bin = self.tmp / "bin"
        self.app = self.tmp / "cmux NIGHTLY.app"
        (self.tmp / "config").mkdir()
        (self.tmp / "state").mkdir()
        self.bin.mkdir()

    def hanging_cli(self, path: Path) -> Path:
        """A CLI that records its pid and never answers, as the stuck exec did."""
        return executable(path, f"#!/bin/sh\necho $$ > {self.tmp}/hung.pid\nexec sleep 600\n")

    def status(self, **extra: str) -> tuple[subprocess.CompletedProcess, float]:
        env = {
            **os.environ,
            "PATH": f"{self.bin}:{os.environ['PATH']}",
            "HOME": str(self.tmp / "home"),
            "CMUX_NEXT_CONFIG_FILE": str(self.tmp / "config/cmux-next.json"),
            "CMUX_WEB_OVERLAY_DIR": str(self.tmp / "overlay"),
            "CMUX_WEB_SLOT_STATE_DIR": str(self.tmp / "state"),
            "CMUX_WEB_OVERLAY_APP": str(self.app),
            **extra,
        }
        env.pop("CMUX_LIVE_WEB_RELOAD", None)
        started = time.monotonic()
        result = subprocess.run(["bash", str(SCRIPT), "status"], env=env, capture_output=True, text=True,
                                stdin=subprocess.DEVNULL, timeout=60)
        return result, time.monotonic() - started

    def assert_no_leak(self):
        pid = int((self.tmp / "hung.pid").read_text())
        for _ in range(20):
            if not alive(pid):
                return
            time.sleep(0.1)
        os.kill(pid, 9)
        self.fail(f"the stuck CLI (pid {pid}) outlived status")

    def test_a_cli_that_never_answers_is_bounded_and_named(self):
        cli = self.hanging_cli(self.app / "Contents/Resources/bin/cmux")
        result, took = self.status(CMUX_WEB_OVERLAY_SETTING_TIMEOUT_S="1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertLess(took, 15, "status waited on the stuck CLI past its bound")
        self.assertIn("gave up after 1s waiting on", result.stderr)
        self.assertIn(f"{cli} settings get updates.liveWebReload", result.stderr)
        self.assertIn("cmux Live (Settings > General, updates.liveWebReload): unknown", result.stdout)
        self.assert_no_leak()

    def test_the_whole_status_has_a_hard_deadline_that_names_the_step(self):
        # Every bounded call answers; the hang is later (explain's python3), past the per-call bound.
        executable(self.bin / "cmux", "#!/bin/sh\necho true\n")
        self.hanging_cli(self.bin / "python3")
        result, took = self.status(CMUX_WEB_OVERLAY_STATUS_DEADLINE_S="2")
        self.assertEqual(result.returncode, 124, result.stderr)
        self.assertLess(took, 15, "status ran past its deadline")
        self.assertIn("no answer in 2s; it was waiting on: the dev server's answer (explain)", result.stderr)
        self.assert_no_leak()

    def test_the_target_apps_cli_answers_not_the_cmux_on_path(self):
        # The Classic `cmux` on PATH is the one that hung; the NEXT app's own CLI owns the setting.
        self.hanging_cli(self.bin / "cmux")
        executable(self.app / "Contents/Resources/bin/cmux", "#!/bin/sh\necho false\n")
        result, took = self.status()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertLess(took, 15)
        self.assertIn("updates.liveWebReload): off", result.stdout)
        self.assertFalse((self.tmp / "hung.pid").exists(), "status ran the `cmux` on PATH")


if __name__ == "__main__":
    unittest.main()
