#!/usr/bin/env python3
"""Regression tests for symmetric 600s host peer-wait bound and sibling fail-fast cancellation."""
from __future__ import annotations

import os
import stat
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
SH = ROOT / "scripts/measure/screen-share-vs-pair.sh"
LAUNCH = ROOT / "scripts/measure/screen-share-vs-pair-launch.sh"
WF = ROOT / ".github/workflows/screen-share-ultra-presented.yml"


class ScreenSharePeerWaitTests(unittest.TestCase):
    def test_host_peer_wait_defaults_to_600s_with_wall_clock_deadline(self) -> None:
        text = SH.read_text(encoding="utf-8")
        self.assertIn('peer_wait_s="${CMUX_SSVP_PEER_WAIT_S:-600}"', text)
        self.assertIn("peer_deadline=$((SECONDS + peer_wait_s))", text)
        self.assertIn("(( SECONDS >= peer_deadline )) && break", text)
        self.assertNotIn("for _ in $(seq 1 360)", text)

    def test_ultra_presented_workflow_cancels_sibling_on_viewer_failure(self) -> None:
        text = WF.read_text(encoding="utf-8")
        self.assertIn("cancel_half()", text)
        self.assertIn('cancel_half host "viewer exit $vstatus"', text)
        self.assertIn('cancel_half viewer "host finished"', text)

    def test_launcher_cancels_host_immediately_when_viewer_exits_nonzero(self) -> None:
        with tempfile.TemporaryDirectory(prefix="ssvp-launch-test-") as td:
            root = Path(td)
            bindir = root / "bin"
            bindir.mkdir()
            calls_log = root / "cmux-ci.calls"
            fake_ci = bindir / "cmux-ci"
            fake_ci.write_text(
                f"""#!/usr/bin/env bash
printf "%s\\n" "$*" >> "{calls_log}"
case "$1" in
  workers)
    if [[ "$*" == *"--json"* ]]; then
      printf '%s\\n' '[{{"name":"test-host-1","state":"online"}},{{"name":"test-viewer-1","state":"online"}}]'
    else
      printf '%s\\n' "test-host-1  state=online  healthy=true  paused=-  "
      printf '%s\\n' "test-viewer-1  state=online  healthy=true  paused=-  "
    fi
    exit 0
    ;;
  leases)
    exit 0
    ;;
  run)
    if [[ "$*" == *"role=viewer"* ]]; then
      echo "cmux-ci: step aaaaaaaaaaaaaaaaaaaaaaaa queued"
      sleep 1
      exit 3
    else
      echo "cmux-ci: step bbbbbbbbbbbbbbbbbbbbbbbb queued"
      sleep 30
      exit 0
    fi
    ;;
  cancel)
    exit 0
    ;;
esac
""",
                encoding="utf-8",
            )
            fake_ci.chmod(fake_ci.stat().st_mode | stat.S_IXUSR)

            out_dir = root / "out"
            env = dict(os.environ)
            env["PATH"] = f"{bindir}:{env['PATH']}"
            env["OUT"] = str(out_dir)

            t0 = time.monotonic()
            proc = subprocess.run(
                [
                    "bash", str(LAUNCH), "test-host-1", "test-viewer-1",
                    "--ref", "0" * 40,
                    "--viewer-ip", "192.0.2.10",
                ],
                cwd=ROOT,
                env=env,
                capture_output=True,
                text=True,
                timeout=15,
                check=False,
            )
            elapsed = time.monotonic() - t0
            self.assertEqual(proc.returncode, 3, f"stderr={proc.stderr} stdout={proc.stdout}")
            self.assertLess(elapsed, 8.0, f"launcher waited too long ({elapsed:.2f}s) instead of cancelling host")
            calls = calls_log.read_text(encoding="utf-8")
            self.assertIn("cancel bbbbbbbbbbbbbbbbbbbbbbbb", calls)


if __name__ == "__main__":
    unittest.main()
