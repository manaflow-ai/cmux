#!/usr/bin/env python3
"""idle-renderer-born: which Chromium renderer the untouched idle NEXT starts, and why.

ram-baseline (cmuxterm-hq goals/ram-baseline.md, 2026-11-28 rivals step 26aa99a2): in a 300 s idle soak of the
published NIGHTLY, two renderers were born at 162 s (90 MB and 25 MB) and one went, +25 MB/min with nobody
touching the app. rivals.py names a process only by kind. This launches the same NIGHTLY the same way (scratch
HOME, mock keychain, updates off), polls the app's process tree every POLL s for SOAK s, and for each process
born or gone prints its full command line, its RSS and the app process tree's log lines within WINDOW s of the event,
so the spawner is named, not guessed. The log query is process-scoped so another cmux app on the same host cannot
contaminate the result.

Every FOOTPRINT_EVERY s it also reads each process's physical footprint (top's MEM, what Activity Monitor and
NOW's app_empty_footprint_mb count), and the summary prints the curve of the processes that grew most. RSS alone
cannot split a leak (footprint climbs in a line) from V8 or PartitionAlloc touching pages it already holds
(2026-12-01 step b7aa6cbe: renderer client-id 6 rss 251.6 -> 421.4 MB in 300 s, nothing born after 5.2 s).

Usage: idle-renderer-born.py --app PATH.app [--soak 300] [--poll 2] [--window 6] [--footprint-every 30] [--out DIR]
"""
from __future__ import annotations

import argparse, json, math, os, re, shutil, subprocess, sys, tempfile, time
from datetime import datetime, timezone
sys.path.append(os.path.join(os.path.dirname(os.path.abspath(__file__)), '../cmux-next'))
try:
    from safe_log import safe_print  # noqa: E402  (a line in a cleanup path never skips the kill)
except ImportError:  # a copy of this script outside scripts/: the same helper (scripts/cmux-next/safe_log.py)
    def safe_print(*args, **kwargs):
        try:
            print(*args, **kwargs)
        except (BrokenPipeError, OSError, ValueError):
            pass


def update_policy() -> dict:
    """Disable update checks and install-on-quit for this disposable measurement copy."""
    return {"updates": {"automatic": "off", "installOnQuit": False}}


def launch_environment(home: str, tmp: str, config: str, user: str | None = None) -> dict:
    """Environment for the isolated app launch, including the hard update opt-out."""
    return {"HOME": home, "CFFIXED_USER_HOME": home, "TMPDIR": tmp + "/", "USER": user or os.environ.get("USER", ""),
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "CMUX_NEXT_CONFIG_FILE": config, "CMUX_MOCK_KEYCHAIN": "1",
            "CMUX_NEXT_NO_ACTIVATE": "1", "CMUX_DISABLE_AUTO_UPDATE": "1"}


def log_start_arg(when: datetime) -> str:
    """Format a timezone-explicit UTC start for `log show --start`.

    A bare UTC wall-clock string is interpreted in the host's local timezone. The explicit offset keeps the query
    anchored to the launch even on a fleet host outside UTC.
    """
    return when.astimezone(timezone.utc).strftime("%Y-%m-%d %H:%M:%S%z")


def log_process_predicate(pids) -> str:
    """Restrict unified-log reads to this app tree, avoiding another cmux app's subsystem records."""
    ids = sorted({int(pid) for pid in pids})
    # PID 0 is the kernel on macOS, so use an impossible negative PID for an empty tree.
    return " OR ".join(f"processID == {pid}" for pid in ids) or "processID == -1"


def tree(root: int) -> dict:
    out = subprocess.run(["ps", "-axo", "pid=,ppid=,rss=,command="], capture_output=True, text=True).stdout
    rows = {}
    for line in out.splitlines():
        parts = line.split(None, 3)
        if len(parts) == 4:
            rows[int(parts[0])] = (int(parts[1]), int(parts[2]), parts[3])
    keep, frontier = {}, [root]
    while frontier:
        pid = frontier.pop()
        if pid in rows and pid not in keep:
            keep[pid] = rows[pid]
            frontier += [p for p, r in rows.items() if r[0] == pid]
    return keep


def footprints(pids) -> dict:
    """pid -> physical footprint MB, from one `top` sample (its MEM column is phys_footprint)."""
    pids = list(pids)
    if not pids:
        return {}
    argv = ["top", "-l", "1", "-stats", "pid,mem"] + [x for p in pids for x in ("-pid", str(p))]
    try:
        out = subprocess.run(argv, capture_output=True, text=True, timeout=30).stdout
    except (OSError, subprocess.TimeoutExpired):
        return {}
    scale = {"B": 1 / 1048576, "K": 1 / 1024, "M": 1, "G": 1024}
    got = {}
    for line in out.splitlines():
        m = re.match(r"\s*(\d+)\s+([\d.]+)([BKMG])[+-]?\s*$", line)
        if m and int(m.group(1)) in pids:
            got[int(m.group(1))] = round(float(m.group(2)) * scale[m.group(3)], 1)
    return got


def kind(command: str) -> str:
    m = re.search(r"--type=(\S+)", command)
    if not m:
        return os.path.basename(command.split(" --")[0])[:60]
    k = m.group(1)
    for flag in ("--extension-process", "--renderer-client-id=\\S+", "--utility-sub-type=\\S+"):
        f = re.search(flag, command)
        if f:
            k += " " + f.group(0)
    return k


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--app", required=True)
    ap.add_argument("--soak", type=float, default=300)
    ap.add_argument("--poll", type=float, default=2)
    ap.add_argument("--window", type=float, default=6)
    ap.add_argument("--footprint-every", type=float, default=30)
    ap.add_argument("--out", default="artifacts/idle-renderer-born")
    a = ap.parse_args()
    if not math.isfinite(a.soak) or a.soak < 0:
        ap.error("--soak must be finite and nonnegative")
    if not math.isfinite(a.poll) or a.poll <= 0:
        ap.error("--poll must be finite and positive")
    os.makedirs(a.out, exist_ok=True)
    profile = tempfile.mkdtemp(prefix="idle-born-")
    home, tmp = os.path.join(profile, "home"), os.path.join(profile, "tmp")
    os.makedirs(os.path.join(home, "Library"))
    os.makedirs(tmp)
    config = os.path.join(profile, "cmux.json")
    with open(config, "w") as handle:
        json.dump(update_policy(), handle)
    env = launch_environment(home, tmp, config)
    exe_dir = os.path.join(a.app, "Contents", "MacOS", "")
    before = set(tree(1))
    start_wall = datetime.now(timezone.utc)
    argv = ["open", "-n", "-g"] + [x for k, v in env.items() for x in ("--env", f"{k}={v}")] + ["-a", a.app]
    subprocess.run(argv, check=True, timeout=60)
    t0 = time.monotonic()
    app_pid = None
    while time.monotonic() - t0 < 60 and app_pid is None:
        for pid, (_, _, cmd) in tree(1).items():
            if pid not in before and cmd.startswith(exe_dir):
                app_pid = pid
                break
        time.sleep(0.5)
    if app_pid is None:
        safe_print("IDLE-BORN error: app process not found within 60 s")
        return 1
    safe_print(f"IDLE-BORN app pid={app_pid} bundle={a.app} launched={start_wall.isoformat()}")
    seen: dict = {}
    events = []
    samples = []
    next_fp = 0.0
    while True:
        now = time.monotonic() - t0
        cur = tree(app_pid)
        app_gone = app_pid not in cur or not cur[app_pid][2].startswith(exe_dir)
        if app_gone:
            events.append({"t": round(now, 1), "event": "app-gone", "pid": app_pid})
            break
        # Check the app through the last sleep without adding an extra sample to the curve.
        if now >= a.soak:
            break
        for pid, (ppid, rss, cmd) in cur.items():
            if pid not in seen:
                seen[pid] = {"kind": kind(cmd), "command": cmd, "ppid": ppid, "born": round(now, 1), "gone": None,
                             "first_rss_mb": round(rss / 1024, 1)}
                if now > 3 * a.poll:
                    events.append({"t": round(now, 1), "event": "born", "pid": pid, "wall": datetime.now(timezone.utc).isoformat()})
            seen[pid]["last_rss_mb"] = round(rss / 1024, 1)
        for pid, info in seen.items():
            if info["gone"] is None and pid not in cur:
                info["gone"] = round(now, 1)
                events.append({"t": round(now, 1), "event": "gone", "pid": pid, "wall": datetime.now(timezone.utc).isoformat()})
        sample = {"t": round(now, 1), "rss_mb": {p: round(r[1] / 1024, 1) for p, r in cur.items()}}
        if now >= next_fp:
            sample["footprint_mb"] = footprints(cur)
            next_fp = now + a.footprint_every
        samples.append(sample)
        time.sleep(min(a.poll, max(0.0, a.soak - (time.monotonic() - t0))))
    # Preserve the observations even when the app or the subsequent log query fails.
    with open(os.path.join(a.out, "result.json"), "w") as report:
        json.dump({"app_pid": app_pid, "processes": seen, "events": events, "samples": samples}, report, indent=1)
    # the app's own log for the whole run
    log_path = os.path.join(a.out, "app.log")
    start = log_start_arg(start_wall)
    # Query only the app tree. A subsystem-wide predicate also returns records from unrelated cmux processes on the
    # same fleet host, which can make a renderer birth appear to have the wrong cause.
    predicate = log_process_predicate(seen)
    with open(log_path, "w") as log:
        subprocess.run(["log", "show", "--style", "compact", "--info", "--start", start, "--predicate", predicate],
                       stdout=log, stderr=subprocess.DEVNULL, timeout=300)
    with open(log_path, errors="replace") as log:
        lines = log.read().splitlines()

    def near(wall: str) -> list:
        at = datetime.fromisoformat(wall).timestamp()
        hits = []
        for line in lines:
            m = re.match(r"(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d+)", line)
            if not m:
                continue
            ts = datetime.strptime(m.group(1)[:26], "%Y-%m-%d %H:%M:%S.%f").astimezone().timestamp()
            if abs(ts - at) <= a.window:
                hits.append(line[:400])
        return hits

    safe_print("\n## Processes (full tree, born/gone seconds after launch)\n")
    for pid, info in sorted(seen.items(), key=lambda kv: kv[1]["born"]):
        safe_print(f"- pid {pid} {info['kind']} born {info['born']} gone {info['gone']} rss {info['first_rss_mb']} -> {info['last_rss_mb']} MB")
    fp = [s for s in samples if s.get("footprint_mb")]
    if fp:
        first, last = fp[0]["footprint_mb"], fp[-1]["footprint_mb"]
        grew = sorted((p for p in last if p in first), key=lambda p: last[p] - first[p], reverse=True)[:4]
        safe_print("\n## Physical footprint (MB) every few samples, the 4 that grew most\n")
        safe_print("t_s " + " ".join(f"{p}:{seen[p]['kind'][:40]}" for p in grew))
        for s in fp:
            safe_print(f"{s['t']} " + " ".join(str(s["footprint_mb"].get(p, "-")) for p in grew))
        safe_print(f"total footprint {round(sum(first.values()), 1)} -> {round(sum(last.values()), 1)} MB")
    safe_print("\n## Events after launch settled\n")
    for e in events:
        info = seen.get(e["pid"], {})
        safe_print(f"### t={e['t']} s {e['event']} pid {e['pid']} {info.get('kind', '')}")
        safe_print(f"command: {info.get('command', '')[:2000]}")
        for hit in near(e["wall"]) if "wall" in e else []:
            safe_print(f"    {hit}")
        safe_print()
    # The log query can take minutes. Check the bundle again before sending a signal.
    current = None if app_gone else tree(app_pid).get(app_pid)
    if current and current[2].startswith(exe_dir):
        subprocess.run(["kill", "-TERM", str(app_pid)])
        time.sleep(10)
    shutil.rmtree(profile, ignore_errors=True)
    if app_gone or not samples:
        safe_print("IDLE-BORN error:", "app exited during sampling" if app_gone else "no samples collected")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
