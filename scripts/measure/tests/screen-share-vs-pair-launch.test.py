#!/usr/bin/env python3
"""The launcher releases its viewer even when the accepted host cannot reach it."""

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[3]
LAUNCHER = ROOT / "scripts/measure/screen-share-vs-pair-launch.sh"
VIEWER_ID = "1" * 24
HOST_ID = "2" * 24
CMUX_CI = '''
import os
import select
import sys

command, *args = sys.argv[1:]
viewer_ready = os.environ["TEST_VIEWER_FIFO"]
viewer_id, host_id = "1" * 24, "2" * 24

if command == "workers":
    if "--table" in args:
        print(f"{args[1]} state=online paused=- healthy=yes")
    else:
        print("{}")
elif command == "cancel" and args[0] == viewer_id:
    with open(os.environ["TEST_CANCELLED"], "a") as log:
        print(args[0], file=log)
    try:
        fd = os.open(viewer_ready, os.O_WRONLY | os.O_NONBLOCK)
    except OSError:
        sys.exit(1)
    os.write(fd, b"cancel")
    os.close(fd)
elif command == "run" and "--arg=role=viewer" in args:
    fd = os.open(viewer_ready, os.O_RDWR)
    print(f"cmux-ci: step {viewer_id} queued", flush=True)
    if not select.select([fd], [], [], 5)[0]:
        print("viewer timed out waiting for peer or cancellation", flush=True)
        sys.exit(88)
    os.close(fd)
elif command == "run":
    print(f"cmux-ci: step {host_id} failed")
    sys.exit(3)
'''


class PairLaunchTests(unittest.TestCase):
    def test_accepted_host_failure_cancels_viewer_without_waiting(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fifo = root / "viewer.fifo"
            os.mkfifo(fifo)
            stub = root / "cmux-ci"
            stub.write_text(f"#!{sys.executable}\n{CMUX_CI}")
            stub.chmod(0o755)
            cancelled = root / "cancelled"
            out = root / "out"
            env = dict(os.environ, PATH=f"{tmp}:{os.environ['PATH']}", OUT=str(out),
                       TEST_VIEWER_FIFO=str(fifo), TEST_CANCELLED=str(cancelled))
            launch = subprocess.run(
                ["bash", str(LAUNCHER), "host", "viewer", "--ref", "test", "--viewer-ip", "127.0.0.1"],
                cwd=ROOT, env=env, capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(launch.returncode, 3, launch.stderr)
            self.assertNotIn("viewer timed out", (out / "viewer.log").read_text())
            self.assertEqual(cancelled.read_text().splitlines(), [VIEWER_ID])
            self.assertIn(f"cmux-ci: step {HOST_ID} failed", launch.stdout)


if __name__ == "__main__":
    unittest.main()
