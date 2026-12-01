#!/usr/bin/env python3
"""Ephemeral session churn against a tagged cmux NEXT app: how often the sidebar redraws, and its frames.

Leo, 2026-11-30: "the sidebar keeps redrawing adjusting things keep moving and getting added". One-shot
(`acpmux run --ephemeral`) chats start and end all day; each one must not move the sidebar. This launches the app
(BenchApp, its own acpmux home whose only harness is the test fake agent, `tests/fake_agent.py`), turns the Priority
view on, then starts `--rate` ephemeral sessions a minute for `--seconds`, each running ("until-cancel") for
`--hold` seconds before its CLI is killed (the daemon purges an ephemeral session when its connection ends).

Read around the churn: `debug.sidebar_perf` (reset first) and `debug.frames` (start, stop). Prints one
`EPHEMERAL-CHURN {json}` line and writes `ephemeral-churn.json` in `--out`:
  redraws_per_s  sidebar structural updates a second: `rebuilds` + `priority_shows` (a counter the build lacks is 0,
                 and is listed under `missing_counters`)
  counters_per_s every `debug.sidebar_perf` counter a second
  frames         `debug.frames` p50/p95/p99/max ms, missed, frames
  sessions       started, seen running at the peak (`_acpmux/status`), failed starts

Fleet: cmux-ci run --class exclusive --measurement --label measure --ref SHA --artifact OUT
       --build-first --script scripts/measure/split-spring.sh --arg=--suite=ephemeral-churn
"""
import argparse
import json
import os
import signal
import socket
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from bench_launch import BenchApp, LaunchError  # noqa: E402

FAKE = os.path.normpath(os.path.join(HERE, "../../cmux-tui/crates/acpmux/tests/fake_agent.py"))
REDRAW_COUNTERS = ("rebuilds", "priority_shows")
# The fleet step's --artifact folder (cmux-ci run ... --artifact artifacts/ephemeral-churn), relative to the checkout.
DEFAULT_OUT = os.path.normpath(os.path.join(HERE, "../../artifacts/ephemeral-churn"))


class NoSessionsReachedApp(RuntimeError):
    """The churn ran but the app never saw a session: a 0 redraw count that measures nothing."""


def acp(sock, method, params=None, timeout=10):
    """One JSON-RPC request on the acpmux socket (newline-delimited)."""
    try:
        conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        conn.settimeout(timeout)
        conn.connect(sock)
        conn.sendall((json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params or {}}) + "\n").encode())
        buf = b""
        while b"\n" not in buf:
            chunk = conn.recv(1 << 22)
            if not chunk:
                break
            buf += chunk
        conn.close()
        return json.loads(buf.split(b"\n")[0])
    except (OSError, ValueError) as error:
        return {"error": str(error)}


def census(sock):
    """What the daemon at `sock` holds now: listed sessions, those running, and its live agents.

    `_acpmux/status` gives `sessions` and `liveAgents` as counts; `session/list` gives each chat's
    `_meta.acpmux.status` ("idle" until its first turn starts, then "running")."""
    status = acp(sock, "_acpmux/status").get("result") or {}
    listed = (acp(sock, "session/list").get("result") or {}).get("sessions")
    listed = listed if isinstance(listed, list) else []
    states = [((s or {}).get("_meta") or {}).get("acpmux", {}).get("status") for s in listed]
    return {"listed": len(listed), "running": sum(1 for s in states if s == "running"),
            "live_agents": status.get("liveAgents") if isinstance(status.get("liveAgents"), int) else None,
            "answered": bool(status)}


def tail(path, limit=4000):
    try:
        with open(path, "rb") as f:
            f.seek(0, os.SEEK_END)
            f.seek(max(0, f.tell() - limit))
            return f.read().decode(errors="replace")
    except OSError:
        return None


def unwrap(reply):
    """BenchApp.rpc returns the result, or {"error": ..}: a missing method or error is None."""
    if isinstance(reply, dict) and "error" in reply:
        return None
    return reply


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--app", required=True, help="the tagged DEV app bundle")
    parser.add_argument("--rate", type=float, default=50, help="ephemeral sessions started a minute (default 50)")
    parser.add_argument("--seconds", type=float, default=120, help="churn length (default 120)")
    parser.add_argument("--hold", type=float, default=20, help="seconds each session runs before its CLI ends (default 20)")
    parser.add_argument("--warmup", type=float, default=5, help="idle seconds after launch before measuring")
    parser.add_argument("--priority", choices=("on", "off"), default="on", help="the Priority view (default on)")
    parser.add_argument("--out", default=os.environ.get("CMUX_CI_ARTIFACT_DIR") or DEFAULT_OUT)
    parser.add_argument("--json", help="also write the result here (split-spring.sh's report.json)")
    parser.add_argument("--tag", help="the build's tag (split-spring.sh passes it; BenchApp reads the bundle's)")
    opts, _ = parser.parse_known_args()  # split-spring.sh passes its own flags too
    os.makedirs(opts.out, exist_ok=True)
    # split-spring.sh passes --out as its own folder (artifacts/split-spring); the step's
    # `--artifact artifacts/ephemeral-churn` must exist too, or the step fails though the run passed.
    step_out = os.environ.get("CMUX_CI_ARTIFACT_DIR") or DEFAULT_OUT
    os.makedirs(step_out, exist_ok=True)

    bench_config = {"appearance": {"backgroundOpacity": 1}}
    if opts.priority == "on":
        bench_config["sidebar"] = {"priorityView": {"enabled": True, "shown": True}}
    bench = BenchApp(opts.app, out=opts.out, config=bench_config, log_name="app.log")
    acp_home = os.path.join(bench.scratch, "acpmux")
    acp_sock = os.path.join(bench.scratch, "acpmux.sock")
    os.makedirs(acp_home, mode=0o700, exist_ok=True)
    # acpmux refuses a config.json another user may write (a 002 umask) and a group-writable state folder.
    config_fd = os.open(os.path.join(acp_home, "config.json"), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(config_fd, "w") as f:
        json.dump({"harnesses": {"fake": {"argv": ["python3", FAKE]}}, "defaultHarness": "fake",
                   "permissionPolicy": "approve-all"}, f)
    os.chmod(acp_home, 0o700)
    cli_dir = os.path.join(opts.out, "cli")
    os.makedirs(cli_dir, exist_ok=True)
    acp_env = {"ACPMUX_HOME": acp_home, "ACPMUX_SOCKET": acp_sock, "ACPMUX_LOGIN_ENV": "0",
               "ACPMUX_REGISTRY_FETCH": "0", "ACPMUX_HEALTH_FETCH": "0", "ACPMUX_PROBE_HARNESSES": "fake",
               # Run from a checkout, acpmux wraps the prompt in the folder's instructions (<cmux-folder-context>),
               # so the fake agent's exact `text == "until-cancel"` match missed and every turn ended at once:
               # 25 CLIs exited 0 and the sidebar never had a running session (step 0a3900eb). A prompt that
               # contains the marker holds the turn whatever acpmux adds around it (fake_agent.py).
               "FAKE_UNTIL_CANCEL_IN": "until-cancel"}
    # BASE_ENV's ACPMUX_AGENT_LAUNCH=deny refuses every agent (None drops it); the only harness here is the fake one.
    # BASE_ENV's CMUX_NEXT_AGENT_PANE_MOCK=1 gives the app a mock agent host and no acpmux at all
    # (AcpmuxEnvironment.app returns nil): the sidebar then never sees a session and every counter reads 0.
    bench.extra_env.update({**acp_env, "ACPMUX_AGENT_LAUNCH": None, "CMUX_NEXT_AGENT_PANE_MOCK": None})
    acpmux = os.path.join(bench.app, "Contents/Resources/bin/acpmux")
    cli_env = {**os.environ, **acp_env}
    results = {"rate_per_min": opts.rate, "seconds": opts.seconds, "hold_s": opts.hold, "priority": opts.priority,
               "app": bench.app, "load_at_start": os.getloadavg()}
    live = []  # (deadline, Popen, index)
    started = failed = peak = peak_listed = 0
    exits = {}  # each CLI's end: "term" (held, then ended), "exit N" (it ended by itself)
    samples = []  # census every 2 s: [seconds, listed, running, live agents]
    try:
        bench.launch(timeout=180)
        deadline = time.time() + 60
        while time.time() < deadline and "error" in acp(acp_sock, "_acpmux/status"):
            time.sleep(0.5)
        # The app starts the daemon in ACPMUX_HOME: no answer means the app runs no acpmux (a mock host, another home).
        status = acp(acp_sock, "_acpmux/status")
        if "error" in status:
            raise NoSessionsReachedApp(f"the app started no acpmux at {acp_sock} in 60 s: {status['error']}")
        results["daemon"] = {k: (status.get("result") or {}).get(k) for k in ("home", "exe", "build", "agentLaunch")}
        time.sleep(opts.warmup)
        bench.rpc("debug.sidebar_perf", {"reset": True})
        bench.rpc("debug.frames", {"action": "start"})
        t0 = time.monotonic()
        interval = 60.0 / opts.rate
        next_start = t0
        last_peek = 0.0
        while time.monotonic() - t0 < opts.seconds:
            now = time.monotonic()
            if now >= next_start:
                next_start += interval
                try:
                    # Each CLI's output is kept: a run where no session ever runs says why.
                    with open(os.path.join(cli_dir, f"{started:03d}.log"), "wb") as log:
                        proc = subprocess.Popen([acpmux, "run", "--ephemeral", "until-cancel"],
                                                env=cli_env, stdout=log, stderr=subprocess.STDOUT, cwd=bench.scratch,
                                                start_new_session=True)
                    live.append((now + opts.hold, proc, started))
                    started += 1
                except OSError as error:
                    failed += 1
                    exits[f"spawn {error.errno}"] = exits.get(f"spawn {error.errno}", 0) + 1
            for item in [x for x in live if x[0] <= now or x[1].poll() is not None]:
                live.remove(item)
                if item[1].poll() is None:
                    item[1].send_signal(signal.SIGTERM)
                    exits["term"] = exits.get("term", 0) + 1
                else:
                    key = f"exit {item[1].returncode}"
                    exits[key] = exits.get(key, 0) + 1
                    if item[1].returncode not in (0, -signal.SIGTERM):
                        failed += 1
            if now - last_peek >= 2:
                last_peek = now
                seen = census(acp_sock)
                samples.append([round(now - t0, 1), seen["listed"], seen["running"], seen["live_agents"]])
                peak = max(peak, seen["running"], seen["live_agents"] or 0)
                peak_listed = max(peak_listed, seen["listed"])
            time.sleep(min(0.05, max(0.0, next_start - time.monotonic())))
        elapsed = time.monotonic() - t0
        frames = unwrap(bench.rpc("debug.frames", {"action": "stop"})) or {}
        perf = unwrap(bench.rpc("debug.sidebar_perf")) or {}
        numeric = {k: v for k, v in perf.items() if isinstance(v, (int, float))}
        results.update({
            "elapsed_s": round(elapsed, 2),
            "sessions": {"started": started, "failed": failed, "peak_running": peak, "peak_listed": peak_listed,
                         "ends": exits, "census": samples},
            "redraws_per_s": round(sum(numeric.get(k, 0) for k in REDRAW_COUNTERS) / elapsed, 2),
            "missing_counters": [k for k in REDRAW_COUNTERS if k not in numeric],
            "counters_per_s": {k: round(v / elapsed, 2) for k, v in sorted(numeric.items())},
            "frames": {k: frames.get(k) for k in ("p50_ms", "p95_ms", "p99_ms", "max_ms", "missed", "frames", "main_p95_ms")},
        })
        # Sessions started and the sidebar did no work at all: they never reached the app, so the run measured
        # nothing. Fail loudly instead of reporting 0 redraws/s.
        if started > 0 and not any(numeric.values()):
            raise NoSessionsReachedApp(f"{started} sessions started but every debug.sidebar_perf counter is 0")
        # The CLIs started but no session ever ran on the app's daemon: the sidebar had nothing to churn, so the
        # counters (whatever they read) measure an idle sidebar. Fail with the CLIs' and the daemon's own words.
        if started > 0 and peak == 0:
            raise NoSessionsReachedApp(f"{started} `acpmux run --ephemeral` CLIs started but none ran a session on "
                                       f"{acp_sock} (peak listed {peak_listed}, ends {exits})")
    except NoSessionsReachedApp as error:
        results["no_sessions_reached_app"] = str(error)
        results["cli_output"] = {name: tail(os.path.join(cli_dir, name), 600)
                                 for name in sorted(os.listdir(cli_dir))[:3]}
        results["daemon_log_tail"] = tail(os.path.join(acp_home, "daemon.log"), 2500)
        raise
    except LaunchError as error:
        results["launch_failure"] = {"reason": error.reason, "detail": error.report.get("detail")}
        raise
    finally:
        for _, proc, _ in live:
            if proc.poll() is None:
                proc.send_signal(signal.SIGTERM)
        bench.stop()
        line = json.dumps(results, sort_keys=True)
        print("EPHEMERAL-CHURN " + line, flush=True)
        for path in filter(None, (os.path.join(bench.out, "ephemeral-churn.json"),
                                  os.path.join(step_out, "ephemeral-churn.json"), opts.json)):
            with open(path, "w") as f:
                f.write(line + "\n")


if __name__ == "__main__":
    main()
