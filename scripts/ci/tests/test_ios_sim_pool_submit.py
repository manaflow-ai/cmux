#!/usr/bin/env python3
"""scripts/ci/ios-sim-pool.sh submit runs its client in the background, and collect stops waiting for a gone one.

2026-12-16, cmux run 49876601405 (job 153703519395): submit started the client with nohup. On a fleet Mac's
runner, which has no console session, macOS nohup exits 127 with "can't detach from console" and never runs the
command, so no pool step reached the controller and collect waited its full 25 minutes for an exit file nothing
would write before the Mac ran the simulator tests itself. submit now ignores SIGHUP in a subshell and execs the
client (no nohup), and collect ends its wait when the submitter's pid is gone without an exit file.

Run: python3 scripts/ci/tests/test_ios_sim_pool_submit.py
"""
import os
import re
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
SCRIPT = HERE.parent / "ios-sim-pool.sh"

STUB = """import sys
print("stub run", " ".join(sys.argv[1:]), flush=True)
sys.exit(3)
"""


def env_for(tmp, **extra):
    env = {k: v for k, v in os.environ.items() if not k.startswith("CMUX_IOS_SIM_POOL")}
    env.update(CMUX_IOS_SIM_POOL_DIR=str(tmp / "pool"), RUNNER_TEMP=str(tmp), **extra)
    return env


class SubmitTest(unittest.TestCase):
    def test_submit_runs_the_client_and_records_its_exit_and_pid(self):
        with tempfile.TemporaryDirectory() as d:
            tmp = Path(d)
            pool = tmp / "pool"
            pool.mkdir()
            (pool / "route").write_text("public\n")
            stub = tmp / "stub_public.py"
            stub.write_text(STUB)
            env = env_for(tmp, SIM_PUBLIC=str(stub), HEAD_SHA="0" * 40, PRODUCTS="sha256:" + "0" * 64)
            out = subprocess.run(["bash", str(SCRIPT), "submit"], cwd=tmp, env=env, capture_output=True, text=True,
                                 timeout=60)
            self.assertEqual(out.returncode, 0, out.stderr)
            self.assertTrue((pool / "pid").read_text().strip().isdigit())
            deadline = time.time() + 30
            while not (pool / "exit").exists() and time.time() < deadline:
                time.sleep(0.2)
            self.assertEqual((pool / "exit").read_text().strip(), "3", (pool / "step.log").read_text())
            self.assertIn("stub run", (pool / "step.log").read_text())

    def test_collect_stops_waiting_when_the_submitter_is_gone(self):
        with tempfile.TemporaryDirectory() as d:
            tmp = Path(d)
            pool = tmp / "pool"
            pool.mkdir()
            gone = subprocess.Popen(["true"])
            gone.wait()
            (pool / "submitted").touch()
            (pool / "started").write_text(str(int(time.time())))
            (pool / "pid").write_text(f"{gone.pid}\n")
            (pool / "step.log").write_text("nohup: can't detach from console: Inappropriate ioctl for device\n")
            started = time.time()
            out = subprocess.run(["bash", str(SCRIPT), "collect"], cwd=tmp, env=env_for(tmp, CMUX_IOS_SIM_POOL_WAIT="300"),
                                 capture_output=True, text=True, timeout=120)
            self.assertLess(time.time() - started, 30, "collect waited for a submitter that is gone")
            self.assertTrue(out.stdout.startswith("none "), out.stdout + out.stderr)
            self.assertIn("gone", out.stdout)

    def test_no_nohup_starts_the_pool_client(self):
        # Comments may name nohup; no command line may run it.
        for number, line in enumerate(SCRIPT.read_text().splitlines(), 1):
            code = line.split("#", 1)[0]
            self.assertIsNone(re.search(r"\bnohup\b", code), f"{SCRIPT.name}:{number}: {line.strip()}")


if __name__ == "__main__":
    unittest.main()
