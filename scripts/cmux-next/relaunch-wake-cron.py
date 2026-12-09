#!/usr/bin/env python3
"""The perf cron's relaunch and wake parts (split-spring-terminal.py --suite=relaunch, --suite=wake): the app after a
quit and reopen, and after a wake, as perf-cron rows.

Leo, 2026-11-19: "a lot of this is just applying things properly and having those measurements in so that we're aware
of things. I wonder if there's any other like incomplete or uninvestigated or underinvestigated areas as well." The
cron had no row for either.

--suite=relaunch runs two existing benches on the cron's app and writes report.json `rows` (perf-cron.py's budgets
kind):
- bench_relaunch_reconnect.py, modes warm (Quit and Keep Sessions, then reopen, the daemon kept) and update (the bundle
  swapped in place first, as an update does, so the daemon is handed off): local chats on the test agent, the shown one
  streaming. Per mode, ms since the reopened app's process started:
    launch.relaunch.<mode>.first_window_frame_ms  budget 1000 (LAUNCH_BUDGETS first_window_frame_committed, the launch rows);
    launch.relaunch.<mode>.chat_painted_ms        the shown chat drawn, budget 600;
    launch.relaunch.<mode>.chat_live_ms           the shown chat's first live event, budget 600 (cmuxterm-hq goal
                                           restart-to-chat: "the open chat is drawn live within 600 ms");
    launch.relaunch.<mode>.chat_missing_runs      relaunches whose chat never went live, budget 0;
    launch.relaunch.<mode>.chat_seen_ms           the shown chat's transcript on screen (its saved picture or its rows),
                                           from the window's first frame, budget 50: "the first frame is the final
                                           frame" (Leo, 2026-11-04, relaunch-shift-bench.py). A pane that opens blank
                                           waits for the page to paint (Leo, 2026-11-24: "the agent pane blanked").
  The update mode quits through the updater's relaunch path (`debug.updater relaunch`), as Restart to Update does.
- relaunch-terminal-bench.py, warm (Quit and Keep Sessions, then reopen): the shown workspace's terminal runs a counter
  through the quit. Ms since the reopened app's process started:
    launch.relaunch.session.terminal_frame_ms    the launch mark first_terminal_frame, budget 1000;
    launch.relaunch.session.terminal_restored_ms the terminal's screen drawn again, budget 1000;
    launch.relaunch.session.terminal_live_ms     the running program's new output drawn (the view attached live
                                                 again), budget 1000;
    launch.relaunch.session.terminal_missing_runs relaunches whose terminal never went live, budget 0.
  The 1000 ms is LAUNCH_BUDGETS' first window frame: the restored terminal is what that window shows. Before this the
  part had no terminal row: quit-launch-bound.py's seeding launch waited for a terminal frame at a fresh launch, which
  shows Home and draws none (step ab0db3de, 2026-11-19: "the seeding launch never drew a terminal").

--suite=wake runs wake-proxy-bench.py (every process of the app stopped --sleep seconds, then resumed: why a proxy and
what it leaves out is in that file):
    launch.wake_proxy.app_answer_ms        resume to the main thread answering, budget 1000;
    launch.wake_proxy.terminal_echo_ms     resume to a typed command's output drawn, budget 1000 (plans/cmux-next/
                                           transport.md: "Wake from sleep: <= 1 s to first byte");
    launch.wake_proxy.awake_echo_ms        the same echo with nothing frozen (reporting only: the floor under it);
    launch.wake_proxy.missed_rounds        rounds whose echo never came, budget 0.
A row missing from a bench that ran marks the report incomplete (perf-cron.py: no done part).
Both parts' rows sit under launch.: perf-cron.py judges that family by each row's own budget (target_of), so these
rows need no change to the cron's judging.
"""
from __future__ import annotations

import argparse
import collections
import json
import os
import statistics
import subprocess
import sys
import threading

HERE = os.path.dirname(os.path.abspath(__file__))
MS_FLOOR = 20.0
WINDOW_BUDGET_MS = 1000
CHAT_BUDGET_MS = 600
CHAT_SEEN_BUDGET_MS = 50
WAKE_BUDGET_MS = 1000
RECONNECT_MODES = ("warm", "update")


def pct(values: list[float], share: float) -> float:
    ordered = sorted(values)
    return ordered[min(len(ordered) - 1, max(0, int(round(share * (len(ordered) - 1)))))]


def ms_row(name: str, values: list, budget: float) -> dict | None:
    values = [float(v) for v in values if isinstance(v, (int, float))]
    if not values:
        return None
    return {"name": name, "p50": round(statistics.median(values), 1), "p95": round(pct(values, 0.95), 1), "unit": "ms",
            "budget": budget, "floor": MS_FLOOR, "n": len(values)}


def count_row(name: str, value: int, unit: str) -> dict:
    return {"name": name, "p50": value, "p95": value, "unit": unit, "budget": 0, "floor": 0.5}


def reconnect_rows(report: dict) -> list[dict]:
    """Rows from bench_relaunch_reconnect.py's --out report (pure)."""
    rows = []
    rounds = [r for r in report.get("rounds") or [] if isinstance(r, dict)]
    for mode in RECONNECT_MODES:
        mine = [r.get("phases") or {} for r in rounds if r.get("mode") == mode]
        if not mine:
            continue
        for name, column, budget in (("first_window_frame_ms", "first window frame", WINDOW_BUDGET_MS),
                                     ("chat_painted_ms", "pane painted", CHAT_BUDGET_MS),
                                     ("chat_live_ms", "first live event", CHAT_BUDGET_MS)):
            row = ms_row(f"launch.relaunch.{mode}.{name}", [p.get(column) for p in mine], budget)
            if row:
                rows.append(row)
        seen = ms_row(f"launch.relaunch.{mode}.chat_seen_ms",
                      [(r.get("seen") or {}).get("(c) chat rows") for r in rounds if r.get("mode") == mode], CHAT_SEEN_BUDGET_MS)
        if seen:
            rows.append(seen)
        missing = sum(1 for p in mine if not isinstance(p.get("first live event"), (int, float)))
        rows.append(count_row(f"launch.relaunch.{mode}.chat_missing_runs", missing, "runs"))
    return rows


def wake_rows(report: dict) -> list[dict]:
    """Rows from wake-proxy-bench.py's report (pure)."""
    rounds = [r for r in report.get("rounds") or [] if isinstance(r, dict)]
    if not rounds:
        return []
    rows = []
    for name, budget in (("app_answer_ms", WAKE_BUDGET_MS), ("terminal_echo_ms", WAKE_BUDGET_MS),
                         ("awake_echo_ms", WAKE_BUDGET_MS)):
        row = ms_row(f"launch.wake_proxy.{name}", [r.get(name) for r in rounds], budget)
        if row:
            row["sleep_s"] = report.get("sleep_s")
            rows.append(row)
    missed = sum(1 for r in rounds if not isinstance(r.get("terminal_echo_ms"), (int, float)))
    rows.append(count_row("launch.wake_proxy.missed_rounds", missed, "rounds"))
    return rows


def terminal_rows(report: dict) -> list[dict]:
    """Rows from relaunch-terminal-bench.py's --out report (pure)."""
    rounds = [r for r in report.get("rounds") or [] if isinstance(r, dict)]
    if not rounds:
        return []
    rows = []
    for name in ("terminal_frame_ms", "terminal_restored_ms", "terminal_live_ms"):
        row = ms_row(f"launch.relaunch.session.{name}", [r.get(name) for r in rounds], WINDOW_BUDGET_MS)
        if row:
            rows.append(row)
    missing = sum(1 for r in rounds if not isinstance(r.get("terminal_live_ms"), (int, float)))
    rows.append(count_row("launch.relaunch.session.terminal_missing_runs", missing, "runs"))
    return rows


# The terminal's missing_runs is always there once its bench ran a round: a terminal that never comes back is a value
# (missing runs over its budget of 0), not an incomplete part.
RELAUNCH_EXPECTED = [f"launch.relaunch.{m}.chat_live_ms" for m in RECONNECT_MODES] + [
    "launch.relaunch.session.terminal_missing_runs"]
# The app's answer only: with no working terminal the bench still times it, and its echo rows stay empty
# (missed_rounds counts those rounds against its budget of 0).
WAKE_EXPECTED = ["launch.wake_proxy.app_answer_ms"]


def missing_rows(rows: list[dict], expected: list[str]) -> list[str]:
    have = {r["name"] for r in rows}
    return [f"no {name}" for name in expected if name not in have]


def read_json(path: str) -> dict:
    try:
        with open(path) as handle:
            value = json.load(handle)
        return value if isinstance(value, dict) else {}
    except (OSError, ValueError):
        return {}


def last_words(lines: list[str], limit: int = 200) -> str:
    """A failed bench's own last line that says something, short enough for the cron's issue (pure): the error it
    ended on ("bench-relaunch: no shown chat opened"), not the traceback frames above it."""
    for line in reversed(lines):
        text = " ".join(line.split())
        if text:
            return text[:limit]
    return ""


def run(cmd: list[str], timeout: float) -> tuple[int, str]:
    """The bench's exit code (124 past timeout) and, when it failed, its last line. Its output still streams to
    the step's log line by line."""
    print("relaunch-wake:", " ".join(cmd[1:3]), flush=True)
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace",
                            env={**os.environ, "CMUX_BENCH_LAUNCH": "direct"})
    timed_out = threading.Event()

    def stop() -> None:
        timed_out.set()
        proc.kill()
    timer = threading.Timer(timeout, stop)
    timer.start()
    kept: collections.deque[str] = collections.deque(maxlen=20)
    try:
        for line in proc.stdout or []:
            sys.stdout.write(line)
            sys.stdout.flush()
            kept.append(line)
        code = proc.wait()
    finally:
        timer.cancel()
    if timed_out.is_set():
        return 124, f"no end in {timeout:.0f} s"
    return code, last_words(list(kept)) if code else ""


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--suite", required=True, choices=("relaunch", "wake"))
    parser.add_argument("--app", required=True)
    parser.add_argument("--json", required=True, help="the part's report.json")
    parser.add_argument("--out", default=None, help="split-spring's artifact folder")
    parser.add_argument("--rounds", default="3")
    parser.add_argument("--sleep", default="30", help="wake: seconds the app stays frozen")
    args, _rest = parser.parse_known_args(argv)  # split-spring's own args (--tag) are not this suite's
    out_dir = args.out or os.path.dirname(os.path.abspath(args.json))
    os.makedirs(out_dir, exist_ok=True)
    py = sys.executable
    status, said = {}, {}
    if args.suite == "relaunch":
        raw = os.path.join(out_dir, "relaunch-reconnect.json")
        status["reconnect"], said["reconnect"] = run([py, os.path.join(HERE, "bench_relaunch_reconnect.py"), "--app", args.app,
                                   "--modes", ",".join(RECONNECT_MODES), "--rounds", args.rounds, "--chats", "3",
                                   "--out", raw], 900)
        rows = reconnect_rows(read_json(raw))
        raw = os.path.join(out_dir, "relaunch-terminal.json")
        status["terminal"] = run([py, os.path.join(HERE, "relaunch-terminal-bench.py"), "--app", args.app,
                                  "--rounds", args.rounds, "--out", raw], 300)
        rows += terminal_rows(read_json(raw))
        expected = RELAUNCH_EXPECTED
    else:
        raw = os.path.join(out_dir, "wake-proxy.json")
        status["wake"], said["wake"] = run([py, os.path.join(HERE, "wake-proxy-bench.py"), "--app", args.app, "--rounds", args.rounds,
                              "--sleep", args.sleep, "--out", raw], 600)
        rows = wake_rows(read_json(raw))
        expected = WAKE_EXPECTED
    out = {"rows": rows, "suite": args.suite, "bench_status": status}
    missing = missing_rows(rows, expected)
    if missing:
        # The bench's own error first: the cron's issue shows an incomplete report's first entries (incomplete_why).
        out["incomplete"] = ([f"{name}: {line}" for name, line in said.items() if line] + missing
                             + [f"bench exits {status}"])
    with open(args.json, "w") as handle:
        json.dump(out, handle, indent=1)
    for r in rows:
        print(f"relaunch-wake: {r['name']} = p50 {r['p50']} p95 {r['p95']} {r['unit']} (budget {r['budget']})")
    for line in out.get("incomplete") or []:
        print(f"relaunch-wake: incomplete: {line}")
    # 0 with the report written: the cron reads a step's report only when the step exits 0 (perf-cron.py
    # write_result), and the report's `incomplete` already keeps the part from being done (report_is_incomplete). An
    # exit 1 here left the cron "step exited 1" and nothing else: tips 870585ff290 and cdf458eef3c, 2026-11-28, and
    # the relaunch part has never stored a row.
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
