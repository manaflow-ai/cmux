#!/usr/bin/env python3
"""A patched function runs in the live app, seen from outside it (scripts/measure/swift-rebuild-delta.sh).
Launches the live code build APP with a live folder, reads `debug.live_probe` (liveCodeProbe() in
LiveCodeProbe.swift, "built"), patches that function to answer something else with scripts/live-code/patch.py,
and waits for the app's own answer to change. Exit 0 when it does, 1 when it does not. Prints one line:
  live_probe before=... after=... patch_s=... answer_s=...
  scripts/measure/live-probe.py --app APP --log XCODEBUILD.LOG --out OUT"""
import argparse
import os
import subprocess
import sys
import tempfile
import time

ROOT = os.path.realpath(os.path.join(os.path.dirname(__file__), "..", ".."))
sys.path.insert(0, os.path.join(ROOT, "scripts", "cmux-next"))
from bench_launch import BenchApp  # noqa: E402

FILE = os.path.join(ROOT, "Packages/macOS/CmuxNext/Sources/CmuxNextControl/Routing/LiveCodeProbe.swift")
ORIGINAL = 'func liveCodeProbe() -> String { "built" }'


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--app", required=True)
    parser.add_argument("--log", required=True)
    parser.add_argument("--out", required=True)
    parser.add_argument("--seconds", type=float, default=30)
    opts = parser.parse_args()
    live = tempfile.mkdtemp(prefix="cmux-live-probe.")
    source = open(FILE).read()
    if ORIGINAL not in source:
        sys.exit("live-probe: LiveCodeProbe.swift no longer has liveCodeProbe(): update scripts/measure/live-probe.py")
    token = f"patched-{os.getpid()}-{int(time.time())}"
    app = BenchApp(opts.app, out=opts.out, env={"CMUX_LIVE_CODE_DIR": live})
    status = 1
    try:
        app.launch()
        before = app.rpc("debug.live_probe", {}, timeout=30)
        with open(FILE, "w") as f:
            f.write(source.replace(ORIGINAL, f'func liveCodeProbe() -> String {{ "{token}" }}'))
        start = time.time()
        run = subprocess.run([sys.executable, os.path.join(ROOT, "scripts/live-code/patch.py"), "--log", opts.log,
                              "--module", "CmuxNextControl", "--live", live, FILE], capture_output=True, text=True)
        patch_s = time.time() - start
        print(run.stdout + run.stderr, end="")
        if run.returncode != 0:
            print(f"patch.py: exit {run.returncode}")
        after, deadline = before, time.time() + opts.seconds
        while run.returncode == 0 and after != token and time.time() < deadline:
            time.sleep(0.1)
            after = app.rpc("debug.live_probe", {}, timeout=10)
        status = 0 if after == token and before != token else 1
        print(f"live_probe before={before} after={after} expected={token} patch_s={patch_s:.2f} "
              f"answer_s={time.time() - start:.2f} {'ok' if status == 0 else 'FAILED'}")
    finally:
        with open(FILE, "w") as f:
            f.write(source)
        log = os.path.join(live, "live-code.log")
        if os.path.exists(log):
            subprocess.run(["cp", log, os.path.join(opts.out, "live-probe-live-code.log")])
        app.stop()
    sys.exit(status)


if __name__ == "__main__":
    main()
