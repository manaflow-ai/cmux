#!/usr/bin/env python3
"""Restart to Update, measured from the window list: how long the screen holds no cmux window, and how long until the
relaunched app's first window is on screen (RFD 0082 path 1, the make-before-break hand-off, against the plain quit and
relaunch).

Each round launches a tagged DEV app fresh (BenchApp), lets its launch window settle, then runs the update relaunch
(`debug.updater simulateRelaunch`: UpdaterService.simulateUpdateRelaunch, the path Restart to Update and
`cmux app relaunch` take into an installed build) while window-sampler.swift reads the on-screen window list about
every 16 ms. `--arm plain` launches with CMUX_NEXT_UPDATE_HANDOFF=0 (today's quit then relaunch), `--arm handoff`
without it.

  python3 scripts/cmux-next/update-handoff-bench.py --app "cmux DEV <tag>.app" --arm handoff [--rounds 5] [--out DIR] [--shots]

Per round, from the relaunch request (t0):
  first_new_window_ms  the relaunched app's first window on screen
  no_window_ms         total time no window of the app (either copy) is on screen, up to 2 s after the new one's first
  longest_gap_ms       the longest such interval
  old_exit_ms          the old copy's exit
Writes DIR/report.json and prints UPDATE-HANDOFF {json} (the medians). `--shots` also records each arm's first
relaunch as a video into DIR/shots-<arm>-1/ through CuaDriver: a fleet step's own screencapture holds no Screen
Recording grant, so its pictures show only the desktop (tab_switch_capture.py). A Mac where CuaDriver cannot record
prints `SHOTS-CANNOT reason` and the round still measures.
"""
import argparse, json, os, signal, statistics, subprocess, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from bench_launch import BenchApp, bundle_executable  # noqa: E402  the one launch path

KEYS = ["first_new_window_ms", "no_window_ms", "longest_gap_ms", "old_exit_ms"]


def build_sampler(out):
    binary = os.path.join(out, "window-sampler")
    subprocess.run(["swiftc", "-O", "-o", binary, os.path.join(HERE, "window-sampler.swift")], check=True)
    return binary


def app_pids(executable):
    out = subprocess.run(["ps", "-axo", "pid=,command="], capture_output=True, text=True).stdout
    pids = []
    for line in out.splitlines():
        pid, _, command = line.strip().partition(" ")
        if pid.isdigit() and command.startswith(executable):
            pids.append(int(pid))
    return pids


def end_all(executable):
    for sig in (signal.SIGTERM, signal.SIGKILL):
        for pid in app_pids(executable):
            try:
                os.kill(pid, sig)
            except ProcessLookupError:
                pass
        deadline = time.time() + 10
        while app_pids(executable) and time.time() < deadline:
            time.sleep(0.2)


def measure(samples, t0, old_pid, old_exit):
    """The round's numbers from the sampler's change lines."""
    new_first = None
    for s in samples:
        if s["t"] >= t0 and any(int(p) != old_pid and n > 0 for p, n in s["pids"].items()):
            new_first = s["t"]
            break
    horizon = (new_first + 2.0) if new_first else (samples[-1]["t"] if samples else t0)
    gaps, current, start = [], None, None
    # The state in force at t0 is the last line before it.
    timeline = [s for s in samples if s["t"] < t0][-1:] + [s for s in samples if t0 <= s["t"] <= horizon]
    for s in timeline:
        t = max(s["t"], t0)
        empty = sum(s["pids"].values()) == 0
        if empty and start is None:
            start = t
        elif not empty and start is not None:
            gaps.append(t - start)
            start = None
    if start is not None:
        gaps.append(horizon - start)
    ms = lambda v: round(v * 1000) if v is not None else None  # noqa: E731
    return {"first_new_window_ms": ms(new_first - t0) if new_first else None, "no_window_ms": ms(sum(gaps)),
            "longest_gap_ms": ms(max(gaps) if gaps else 0), "old_exit_ms": ms(old_exit - t0) if old_exit else None,
            "gaps": len(gaps)}


class Recorder:
    """One CuaDriver display recording around a relaunch; start() answers None when this Mac cannot record."""

    def __init__(self, folder):
        self.folder, self.session = folder, None

    def start(self):
        from tab_switch_capture import CaptureError, CuaSession  # only a --shots round needs CuaDriver
        try:
            self.session = CuaSession()
            self.session.open()
            self.session.start(self.folder)
            return self
        except (CaptureError, OSError) as error:
            print(f"SHOTS-CANNOT {error}", flush=True)
            self.close()
            return None

    def stop(self):
        from tab_switch_capture import CaptureError
        try:
            print(f"SHOTS-VIDEO {self.session.stop(self.folder)}", flush=True)
        except CaptureError as error:
            print(f"SHOTS-CANNOT {error}", flush=True)
        self.close()

    def close(self):
        if self.session is not None:
            self.session.close()
            self.session = None


def one_round(app, arm, n, out, sampler, shots, seconds):
    executable = bundle_executable(app)
    end_all(executable)
    env = {"CMUX_NEXT_UPDATE_HANDOFF": "0"} if arm == "plain" else {}
    bench = BenchApp(app, out=os.path.join(out, f"{arm}-{n}"), env=env, launch="launchservices", teardown=False)
    bench.launch()
    time.sleep(3)  # the launch settles: restore, pages
    identity = bench.rpc("system.identify", timeout=10)
    old_pid = int(identity["pid"]) if isinstance(identity, dict) and identity.get("pid") else bench.process.pid
    proc = subprocess.Popen([sampler, executable, str(seconds)], stdout=subprocess.PIPE, text=True)
    time.sleep(0.5)
    recorder = Recorder(os.path.join(out, f"shots-{arm}-{n}")).start() if shots else None
    if recorder:
        time.sleep(0.5)  # the stream runs before the relaunch
    t0 = time.time()
    if recorder:
        print(f"SHOTS-T0 {arm} {n} epoch_ms={int(t0 * 1000)}", flush=True)
    answer = bench.rpc("debug.updater", {"action": "simulateRelaunch"}, timeout=30)
    old_exit = None
    while time.time() - t0 < seconds - 1:
        try:
            os.kill(old_pid, 0)
        except ProcessLookupError:
            old_exit = old_exit or time.time()
        time.sleep(0.01)
    if recorder:
        recorder.stop()
    samples = [json.loads(line) for line in proc.communicate()[0].splitlines() if line.strip()]
    result = measure(samples, t0, old_pid, old_exit)
    result.update({"round": n, "arm": arm, "answer": answer, "samples": samples, "t0": t0, "old_pid": old_pid})
    print(f"round {n} {arm}: " + " ".join(f"{k}={result[k]}" for k in KEYS), flush=True)
    end_all(executable)
    return result


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--app", required=True)
    parser.add_argument("--arm", choices=["plain", "handoff"], action="append")
    parser.add_argument("--rounds", type=int, default=5)
    parser.add_argument("--seconds", type=float, default=14)
    parser.add_argument("--out", default="artifacts/update-handoff")
    parser.add_argument("--shots", action="store_true")
    args = parser.parse_args()
    os.makedirs(args.out, exist_ok=True)
    sampler = build_sampler(args.out)
    arms = args.arm or ["plain", "handoff"]
    rounds = []
    for n in range(1, args.rounds + 1):
        for arm in arms:  # interleaved, so drift hits both arms alike
            rounds.append(one_round(args.app, arm, n, args.out, sampler, args.shots and n == 1, args.seconds))
    medians = {}
    for arm in arms:
        mine = [r for r in rounds if r["arm"] == arm]
        medians[arm] = {k: (statistics.median(v) if (v := [r[k] for r in mine if r[k] is not None]) else None) for k in KEYS}
        medians[arm]["rounds"] = len(mine)
        medians[arm]["rounds_with_gap"] = sum(1 for r in mine if (r["no_window_ms"] or 0) > 0)
    with open(os.path.join(args.out, "report.json"), "w") as f:
        json.dump({"medians": medians, "rounds": rounds}, f, indent=1)
    print("UPDATE-HANDOFF " + json.dumps(medians), flush=True)


if __name__ == "__main__":
    main()
