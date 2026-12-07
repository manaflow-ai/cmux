#!/usr/bin/env python3
"""Large-session stress check: one build, a small session and a large one on the same Mac, compared.

Aziz, 2026-12-06: a hand-run session of 1,449 workspaces, about 250 Codex chats and 2,953 browser tabs showed costs no
check had caught: one new tab re-ran work for every sidebar row, a new workspace took longer the more there were, the
first window frame took 4.4 s with 1,484 workspaces against 2.4 s with 33, and the daemon wrote megabytes a second while
nothing happened. This is that session, shorter, with no model: every agent is `cmux-mock-codex` (the product's own
stand-in, run by acpmux through its Codex bridge; `cmux dev stress-mock`).

Two arms, the same app and the same Mac, small first (the control), then large:
  small  --small-workspaces (30) workspaces, --small-agents (4) of them mock Codex chats
  large  --large-workspaces (1500) workspaces, --large-agents (100) of them mock Codex chats
The other workspaces are agent chats on fixture lanes (scale-fixture-bench.py's seed: `debug.scale_fixture`, 5 Chiefs).

Per arm, in order:
  launch   a fresh tagged bench app (bench_launch.py); a 400 ms `debug.stall` proves the watchdog sees a block
  seed     the mock chats (`cmux dev stress-mock seed`) and the lane chats (`agent.openSessionWorkspace`), timed
  idle     --idle-seconds with no input: the app's and the daemon's CPU, bytes written, stalls (`cmux app perf doctor`)
  actions  each scripted action --rounds times, alone: new workspace, close workspace, new tab, close tab, split,
           close pane, switch workspace, rename, one agent event. Per action: the sidebar's work counters
           (`debug.sidebar_perf`), the main-thread task runs by owner (`perf.record`), the longest main-thread gap
           (`debug.hangs`) and the call's wall time
  churn    --churn-seconds while the mock chats take turns (`stress-mock run`), lanes flip and the sidebar scrolls:
           stall ms per minute and stalls over 250 ms (`app.hangs`), frames, the processes' CPU and bytes written
  agents   the mock chats' processes by PID after the seed and after each phase: one that is gone died mid-run
  relaunch quit keeping the layout, launch again on the saved session: the first window frame and the restored count
           (`launch-times.jsonl`), then the mock chats are cleared and the app quits

The verdict compares the arms. Counts do not depend on the Mac, so they decide it: an action's count in the large arm
may be at most COUNT_FACTOR x the small arm's + COUNT_SLACK (an action must cost what it changes, not what the session
holds). Timed rows are reported as large / small and never decide the verdict. `blind`: the watchdog missed the probe,
the large arm did not reach half its workspaces, or more than half the mock chats died (the load was not there).
`skipped` (fail open): no GUI session, or the app did not come up for a reason of the host's.

It never blocks anything: exit 0 whatever the verdict, unless --gate (then `fail` and `crashed` exit 1, `blind` 2).
Only on a fleet GUI Mac that nobody uses, never on a person's Mac (it opens over a thousand workspaces):
  cmux-ci run --class exclusive --measurement --label measure --display --script scripts/measure/split-spring.sh \\
    --ref SHA --artifact artifacts/split-spring/report.json --arg=--config=bench --arg=--suite=large-session
It ends only the processes it started, by their PIDs; it never ends a process found by a name.
"""

from __future__ import annotations

import argparse, importlib.util, json, os, shutil, subprocess, sys, threading, time, uuid

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, HERE)

PROBE_MS = 400
# An action's count in the large arm may be this many times the small arm's, plus this many: the proposed bound.
COUNT_FACTOR, COUNT_SLACK = 2.0, 16.0
# The sidebar counters that count rows or passes (never time): what "work per action" is read from.
COUNTERS = ("rebuilds", "section_sets", "list_reloads", "row_patches", "row_configures", "row_maps", "rows_made",
            "rows_walked", "layout_rows", "row_cache_rows", "row_frames", "row_invalidations", "ffi_calls", "row_batch_runs")
ACTIONS = ("new_workspace", "close_workspace", "new_tab", "close_tab", "new_page_tab", "close_page_tab", "new_chat_tab",
           "close_chat_tab", "split",
           "close_pane", "switch", "rename", "agent_event", "sidebar_scroll")
MOCK_NAME = "cmux-mock-codex"
# Main-task owners the 2026-12-06 session named: their runs are reported per action beside the total.
WATCHED_OWNERS = ("AgentPaneLinkPlaces", "Control.frames", "SidebarSectionsPass", "daemon.store.drain")


def load(name: str):
    """A sibling script as a module (its file name has hyphens)."""
    spec = importlib.util.spec_from_file_location(name.replace("-", "_"), os.path.join(HERE, name + ".py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def number(value):
    return float(value) if isinstance(value, (int, float)) and not isinstance(value, bool) else None


def per_action(counters: dict, rounds: int) -> dict:
    """The counted work of one action: each counter over the rounds it ran (pure)."""
    rounds = max(1, rounds)
    return {key: round(number(counters.get(key)) / rounds, 2) for key in COUNTERS if number(counters.get(key)) is not None}


def main_task_runs(record: dict) -> dict:
    """{"total": runs, "owners": {owner: runs}} of `perf.record`'s `stall.main_task` spans (pure)."""
    owners: dict = {}
    for span in (record or {}).get("spans") or []:
        if isinstance(span, dict) and span.get("name") == "stall.main_task":
            owner = str(span.get("detail") or "?").replace("owner=", "", 1)
            owners[owner] = owners.get(owner, 0) + int(span.get("count") or 0)
    top = dict(sorted(owners.items(), key=lambda item: -item[1])[:40])
    return {"total": sum(owners.values()), "owners": top}


def watched_runs(owners: dict, rounds: int) -> dict:
    """Per action, the runs of each of WATCHED_OWNERS among `owners` (pure)."""
    return {name: round(sum(n for owner, n in owners.items() if name in owner) / max(1, rounds), 2) for name in WATCHED_OWNERS}


def ratio(large, small):
    """large / small to 2 decimals, None when either is missing or small is 0 (pure)."""
    large, small = number(large), number(small)
    return round(large / small, 2) if large is not None and small else None


def count_rows(small: dict, large: dict) -> list:
    """One row per (action, counter) both arms measured: small, large, the allowed bound, and whether it holds (pure)."""
    rows = []
    for action in ACTIONS:
        a, b = (small.get(action) or {}), (large.get(action) or {})
        if a.get("error") or b.get("error") or not a or not b:
            continue
        pairs = [(key, (a.get("counts") or {}).get(key), (b.get("counts") or {}).get(key)) for key in COUNTERS]
        pairs.append(("main_task_runs", a.get("main_task_runs"), b.get("main_task_runs")))
        for key, low, high in pairs:
            low, high = number(low), number(high)
            if low is None or high is None:
                continue
            allowed = round(low * COUNT_FACTOR + COUNT_SLACK, 2)
            rows.append({"action": action, "counter": key, "small": low, "large": high, "allowed": allowed,
                         "ok": high <= allowed})
    return rows


def died(before: dict, after: dict) -> list:
    """PIDs in `before` that `after` no longer has: processes that ended in between (pure)."""
    return sorted(pid for pid in before if pid not in after)


def verdict(report: dict) -> tuple[str, int, list[str]]:
    """(verdict, exit code under --gate, reasons) of a report (pure)."""
    if report.get("crashed"):
        return "crashed", 1, [report["crashed"]]
    if report.get("skipped"):
        return "skipped", 0, [report["skipped"]]
    arms = report.get("arms") or {}
    small, large = arms.get("small") or {}, arms.get("large") or {}
    blind = []
    for name, arm in (("small", small), ("large", large)):
        if not arm:
            blind.append(f"the {name} arm did not run")
            continue
        if arm.get("error"):
            blind.append(f"{name}: {arm['error']}")
        seen = ((arm.get("probe") or {}).get("seen_ms")) or 0
        if seen < PROBE_MS * 0.75:
            blind.append(f"{name}: the watchdog missed the {PROBE_MS} ms probe stall (saw {seen:.0f} ms)")
        wanted, have = arm.get("workspaces_wanted") or 0, (arm.get("seed") or {}).get("workspaces") or 0
        if have < wanted / 2:
            blind.append(f"{name}: only {have} of {wanted} workspaces were opened")
        agents = arm.get("agents") or {}
        if (agents.get("wanted") or 0) > 0 and (agents.get("chats") or 0) < agents["wanted"] / 2:
            blind.append(f"{name}: only {agents.get('chats') or 0} of {agents['wanted']} mock Codex chats were made")
        if agents.get("wanted") and agents.get("seen_max", 0) and len(agents.get("died") or []) > agents["seen_max"] / 2:
            blind.append(f"{name}: {len(agents['died'])} of {agents['seen_max']} mock agent processes died mid-run")
    if blind:
        return "blind", 2, blind
    rows = count_rows(small.get("actions") or {}, large.get("actions") or {})
    report["count_rows"] = rows
    if not rows:
        return "blind", 2, ["no action was counted in both arms"]
    bad = sorted((r for r in rows if not r["ok"]), key=lambda r: -(r["large"] - r["allowed"]))
    reasons = [f"{r['action']}: {r['counter']} {r['large']:g} per action in the large session, {r['small']:g} in the "
               f"small one (allowed {r['allowed']:g})" for r in bad[:12]]
    return ("fail", 1, reasons) if bad else ("pass", 0, [])


def ratios(small: dict, large: dict) -> dict:
    """The timed rows as large / small (reported, never the verdict) (pure)."""
    def at(arm, *path):
        for key in path:
            arm = arm.get(key) if isinstance(arm, dict) else None
        return arm
    paths = {"launch_first_window_frame_ms": ("relaunch", "first_window_frame_ms"),
             "launch_main_to_first_frame_ms": ("relaunch", "main_ms"), "launch_model_loaded_s": ("relaunch", "model_loaded_s"),
             "launch_ready_s": ("relaunch", "ready_s"), "seed_s_per_workspace": ("seed", "s_per_workspace"),
             "idle_app_cpu_pct": ("idle", "app_cpu_pct"), "idle_daemon_cpu_pct": ("idle", "daemon_cpu_pct"),
             "idle_disk_write_bytes_per_s": ("idle", "disk_write_bytes_per_s"),
             "idle_stall_ms_per_min": ("idle", "stall_ms_per_min"),
             "idle_daemon_disk_write_bytes_per_min": ("idle", "daemon_disk_write_bytes_per_min"),
             "scroll_frame_p95_ms": ("scroll", "frame_p95_ms"), "scroll_frames_missed": ("scroll", "frames_missed"),
             "churn_stall_ms_per_min": ("churn", "stall_ms_per_min"), "churn_stalls_over_250ms": ("churn", "over_250ms"),
             "churn_frame_p95_ms": ("churn", "frame_p95_ms"), "churn_app_cpu_pct": ("churn", "app_cpu_pct"),
             "churn_disk_write_bytes_per_s": ("churn", "disk_write_bytes_per_s")}
    out = {name: {"small": at(small, *path), "large": at(large, *path), "ratio": ratio(at(large, *path), at(small, *path))}
           for name, path in paths.items()}
    for burst in ("keys", "resize", "sidebar", "mixed"):
        for key in ("steps_per_s", "stall_ms_per_min", "over_250ms", "frame_p95_ms", "max_gap_ms"):
            a, b = at(small, "bursts", burst, key), at(large, "bursts", burst, key)
            out[f"burst_{burst}.{key}"] = {"small": a, "large": b, "ratio": ratio(b, a)}
        a, b = at(small, "bursts", burst, "call_ms", "p95"), at(large, "bursts", burst, "call_ms", "p95")
        out[f"burst_{burst}.call_ms_p95"] = {"small": a, "large": b, "ratio": ratio(b, a)}
    for action in ACTIONS:
        for key in ("call_ms_p95", "max_gap_ms"):
            a, b = at(small, "actions", action, key), at(large, "actions", action, key)
            out[f"{action}.{key}"] = {"small": a, "large": b, "ratio": ratio(b, a)}
    return out


def perfect(report: dict) -> list:
    """The lines that say whether the run was perfect: [{"name", "pass": True | False | None, "detail"}]; None is "not
    measured", never a pass (pure). Lanes (`large_session_lane_*.py`) supply the two rows only they can measure: a lane
    result may carry `chrome_next_frame` (bool) and `content_ready` ([{"kind", "cmux_ms", "competitor_ms"}])."""
    arms = report.get("arms") or {}
    lines = []

    def line(name, ok, detail):
        lines.append({"name": name, "pass": ok, "detail": detail})

    rows = list(report.get("count_rows") or []) + list(report.get("count_rows_huge") or [])
    sizes = [str((arms.get(a) or {}).get("workspaces_wanted")) for a in ("small", "large", "huge") if arms.get(a)]
    over = [r for r in rows if not r.get("ok")]
    line("counted work flat across sizes", None if not rows else not over,
         f"sizes {', '.join(sizes) or 'none'}: {len(over)} of {len(rows)} counts over the bound"
         + ("" if "huge" in arms else "; the huge arm did not run"))
    lanes = [lane for arm in arms.values() for lane in (arm.get("competitors") or {}).values() if isinstance(lane, dict)]
    chrome = [lane["chrome_next_frame"] for lane in lanes if isinstance(lane.get("chrome_next_frame"), bool)]
    line("action chrome in the next frame", all(chrome) if chrome else None,
         f"{sum(chrome)} of {len(chrome)} lane results" if chrome else "no lane measured it")
    bursts = [(arm, name, b) for arm, a in arms.items() for name, b in (a.get("bursts") or {}).items()]
    stalls = sum(int(b.get("over_100ms") or 0) for _, _, b in bursts)
    line("zero stalls over 100 ms during bursts", None if not bursts else stalls == 0,
         f"{stalls} stalls over 100 ms in {len(bursts)} bursts" if bursts else "no burst ran")
    ready = [row for lane in lanes for row in lane.get("content_ready") or []
             if number(row.get("cmux_ms")) is not None and number(row.get("competitor_ms")) is not None]
    slow = [row for row in ready if row["cmux_ms"] > row["competitor_ms"] * 1.1]
    line("content ready within 10% of the competitor under the same pressure", None if not ready else not slow,
         f"{len(slow)} of {len(ready)} kinds slower than 1.1x" if ready else "no lane measured it")
    wanted = sum(int((a.get("agents") or {}).get("wanted") or 0) for a in arms.values())
    dead = sum(len((a.get("agents") or {}).get("died") or []) for a in arms.values())
    line("no agent died", None if not wanted else dead == 0, f"{dead} mock agent processes died" if wanted else "no mock agent ran")
    wrong = [f"{arm}/{name}" for arm, name, b in bursts if b.get("correct") is False]
    line("state correct after bursts", None if not bursts else not wrong, ", ".join(wrong) or f"{len(bursts)} bursts checked")
    return lines


def pct(values, q):
    values = sorted(v for v in values if number(v) is not None)
    return round(values[min(len(values) - 1, int(round(q * (len(values) - 1))))], 2) if values else None


# ---------------------------------------------------------------- the mock agent

def find_cargo():
    import pwd
    home = pwd.getpwuid(os.getuid()).pw_dir
    for path in (shutil.which("cargo"), os.path.join(home, ".cargo/bin/cargo"), "/opt/homebrew/bin/cargo"):
        if path and os.path.isfile(path):
            return path
    return None


def build_mock(out: str, given: str | None) -> tuple[str | None, dict]:
    """The mock Codex binary: --mock, else beside the app's CLI, else a cargo build of the crate at this checkout (its
    only dependency is serde_json), kept in the worker's shared cache when there is one. (path or None, what happened)."""
    if given:
        return (given, {"source": "--mock"}) if os.path.isfile(given) else (None, {"error": f"--mock {given} is no file"})
    cargo = find_cargo()
    if not cargo:
        return None, {"error": "no cargo on this host to build cmux-mock-codex"}
    cache = os.environ.get("CI_SHARED_CACHE_DIR")
    target = os.path.join(cache, "large-session-mock-target") if cache else os.path.join(out, "mock-target")
    env = dict(os.environ, CARGO_TARGET_DIR=target,
               PATH=os.path.dirname(cargo) + ":" + os.environ.get("PATH", "/usr/bin:/bin"))
    started = time.monotonic()
    log = os.path.join(out, "mock-build.log")
    with open(log, "w") as handle:
        try:
            done = subprocess.run([cargo, "build", "--release", "--locked", "-p", MOCK_NAME],
                                  cwd=os.path.join(ROOT, "cmux-tui"), env=env, stdout=handle, stderr=subprocess.STDOUT,
                                  timeout=1500, check=False)
            code = done.returncode
        except (OSError, subprocess.TimeoutExpired) as error:
            code = str(error)[:200]
    seconds = round(time.monotonic() - started, 1)
    binary = os.path.join(target, "release", MOCK_NAME)
    if code == 0 and os.path.isfile(binary):
        return binary, {"source": "cargo build", "seconds": seconds}
    tail = ""
    try:
        with open(log) as handle:
            tail = "".join(handle.readlines()[-8:])[-600:]
    except OSError:
        pass
    return None, {"error": f"cargo build -p {MOCK_NAME} failed ({code}) in {seconds} s", "log_tail": tail}


class LocalPages:
    """Distinct small pages on 127.0.0.1 for the browser tabs: no page of the run needs the internet."""

    def __init__(self):
        import http.server

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):  # noqa: N802
                body = (f"<!doctype html><title>bench {self.path}</title><h1>bench page {self.path}</h1>"
                        + "".join(f"<p>row {i} of {self.path}</p>" for i in range(200))).encode()
                self.send_response(200)
                self.send_header("Content-Type", "text/html")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *_):
                pass

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.count = 0
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def url(self):
        self.count += 1
        return f"http://127.0.0.1:{self.server.server_address[1]}/page/{self.count}"

    def close(self):
        self.server.shutdown()


def process_rows():
    out = subprocess.run(["/bin/ps", "-axo", "pid=,rss=,command="], capture_output=True, text=True, check=False).stdout
    rows = []
    for line in out.splitlines():
        parts = line.split(None, 2)
        if len(parts) == 3 and parts[0].isdigit() and parts[1].isdigit():
            rows.append((int(parts[0]), int(parts[1]), parts[2]))
    return rows


def agent_processes(mock: str | None, app: str) -> dict:
    """{pid: {"kind", "rss_kb"}} of this run's agent processes: the mock (by its own path) and the bundle's acpmux agent
    hosts. Read only: nothing here signals a process."""
    found = {}
    for pid, rss, command in process_rows():
        if mock and command.startswith(mock):
            found[pid] = {"kind": "mock_codex", "rss_kb": rss}
        elif app in command and "__agent-host" in command:
            found[pid] = {"kind": "agent_host", "rss_kb": rss}
    return found


# ---------------------------------------------------------------- one arm

class Arm:
    def __init__(self, name, opts, fixture, mock, workspaces, agents):
        self.name, self.opts, self.fixture, self.mock = name, opts, fixture, mock
        self.workspaces, self.agents = workspaces, agents if mock else 0
        self.out = os.path.join(opts.out, name)
        os.makedirs(self.out, exist_ok=True)
        self.report: dict = {"workspaces_wanted": workspaces, "agents": {"wanted": self.agents}}
        self.seen: dict = {}  # every agent process seen so far in this arm
        self.app = self.bench = self.mux_socket = None

    def say(self, text):
        print(f"large-session: {self.name}: {text}", flush=True)

    # ----- the app

    def call(self, method, params=None, timeout=120) -> dict:
        try:
            reply = self.app.call(method, params, timeout=timeout)
        except (OSError, ValueError) as error:
            return {"error": f"{method}: {error}"}
        return reply if isinstance(reply, dict) else {"error": f"{method}: no reply"}

    def act(self, action, target=None, focus=True, **args) -> dict:
        params = {"action": action, "args": args, "wait": True, "origin": "script",
                  "idempotency_key": f"mutation_{uuid.uuid4().hex}"}
        if focus:
            params["focus"] = True
        if target:
            params["target"] = target
        return self.call("action.run", params, timeout=120)

    def cli(self, *args, timeout=300):
        """The bundle's own `cmux` on this app. HOME is the account's: `stress-mock` derives every path from it."""
        import bench_launch
        env = {k: v for k, v in os.environ.items() if not k.startswith(("CMUX_", "ACPMUX_"))}
        env["HOME"] = bench_launch.account_home()
        try:
            done = subprocess.run([self.bench.cli, *args], capture_output=True, text=True, timeout=timeout, env=env, check=False)
        except (OSError, subprocess.TimeoutExpired) as error:
            return {"error": f"cmux {' '.join(args[:4])}: {str(error)[:200]}"}
        for line in reversed(done.stdout.splitlines()):
            try:
                value = json.loads(line)
                if isinstance(value, dict):
                    return value
            except ValueError:
                continue
        try:
            value = json.loads(done.stdout)
            if isinstance(value, dict):
                return value
        except ValueError:
            pass
        return {"error": f"cmux {' '.join(args[:4])}: exit {done.returncode}: {(done.stderr or done.stdout).strip()[-400:]}"}

    def daemon_socket(self):
        """The app daemon's own socket, from the daemon the app names (`debug.daemon`): its `--socket` argument."""
        import re
        pid = self.call("debug.daemon", timeout=20).get("pid")
        if not pid:
            return None
        line = subprocess.run(["/bin/ps", "-o", "args=", "-p", str(int(pid))], capture_output=True, text=True, check=False).stdout
        found = re.search(r"--socket[ =](\S+)", line)
        return found.group(1) if found else None

    def new_chat_tab(self, workspace, index, tabs):
        """A new agent chat on the mock Codex as a tab of `workspace`, which is not on screen, with a first prompt:
        `cmux agents chat new --workspace`, the path a person's script or another agent takes."""
        folder = os.path.join(self.out, "chat-cwd")
        os.makedirs(folder, exist_ok=True)
        args = ["--app-socket", self.bench.socket]
        if self.mux_socket:
            args += ["--socket", self.mux_socket]
        reply = self.cli(*args, "--json", "agents", "chat", "new", "--workspace", workspace, "--harness", "codex",
                         "--policy", "ask", "--cwd", folder, "--name", f"bench chat {index}", "--", "Say what this folder holds.",
                         timeout=120)
        result = reply.get("result") if isinstance(reply.get("result"), dict) else reply
        if result.get("tab"):
            tabs.append(str(result["tab"]))
        if not result.get("chat") or result.get("opened") is not True:
            return {"error": str(reply.get("error") or result.get("open_error") or reply)[:240]}
        return result

    def launch(self, fresh=True):
        from bench_launch import BenchApp
        # Real acpmux agents (the mock is the only Codex this build can start: `stress-mock seed` checks it), the
        # watchdog from 100 ms, Chromium on its mock key store (no keychain dialog over the window).
        env = {"CMUX_NEXT_AGENT_PANE_MOCK": None, "ACPMUX_AGENT_LAUNCH": None, "CMUX_NEXT_HANG_THRESHOLD_MS": "100",
               "CMUX_MOCK_KEYCHAIN": "1"}
        if self.mock:
            # acpmux reads a DEV build's own harness folder only when its home is under $HOME/.acpmux, and a fleet
            # step's HOME is a scratch folder: with it the mock's profile was never loaded ("unknown harness codex").
            import bench_launch
            env["HOME"] = bench_launch.account_home()
        else:
            env = {"CMUX_NEXT_HANG_THRESHOLD_MS": "100", "CMUX_MOCK_KEYCHAIN": "1"}
        self.bench = BenchApp(self.opts.app, out=self.out, config=self.fixture.big_config(self.opts.config_bytes),
                              log_name=f"app-{'fresh' if fresh else 'relaunch'}.log", env=env, fresh_state=fresh)
        self.bench.launch(timeout=300)
        self.app = self.fixture.App(self.bench.socket)

    def note_agents(self, phase):
        now = agent_processes(self.mock, self.bench.app)
        gone_all = died(self.seen, now)
        # Only a mock chat's own process is the load: the bundle's other agent hosts (titles, the Chief) come and go.
        gone = [pid for pid in gone_all if self.seen[pid]["kind"] == "mock_codex"]
        self.seen.update(now)
        agents = self.report["agents"]
        agents.setdefault("phases", {})[phase] = {
            "mock_codex": sum(1 for p in now.values() if p["kind"] == "mock_codex"),
            "agent_host": sum(1 for p in now.values() if p["kind"] == "agent_host"),
            "rss_mb": round(sum(p["rss_kb"] for p in now.values()) / 1024, 1), "gone_since_last": len(gone)}
        agents["died"] = sorted(set(agents.get("died") or []) | set(gone))
        agents["seen_max"] = sum(1 for p in self.seen.values() if p["kind"] == "mock_codex")
        agents["hosts_ended"] = agents.get("hosts_ended", 0) + len(gone_all) - len(gone)
        if gone:
            self.say(f"AGENTS DIED: {len(gone)} mock agent processes ended before {phase} was read (pids {gone[:10]})")
        return now

    # ----- phases

    def seed(self):
        seed: dict = {}
        started = time.monotonic()
        if self.agents:
            reply = self.cli("dev", "stress-mock", "seed", "--tag", self.bench.tag, "--count", str(self.agents),
                             "--groups", "8", "--terminals", str(min(200, max(2, self.agents // 3))), "--mock", self.mock, "--json",
                             timeout=self.opts.seed_timeout)
            seed["mock"] = {k: reply.get(k) for k in ("ok", "chats", "terminals", "made", "failed", "firstFailure", "error")}
            seed["mock"]["seconds"] = round(time.monotonic() - started, 1)
            self.say(f"mock chats: {json.dumps(seed['mock'])}")
        mock_chats = int((seed.get("mock") or {}).get("chats") or 0)
        self.report["agents"]["chats"] = mock_chats
        lanes = max(0, self.workspaces - mock_chats - int((seed.get("mock") or {}).get("terminals") or 0) - 1)
        sessions = [str(uuid.uuid4()) for _ in range(lanes)]
        self.sessions = sessions
        self.pages = LocalPages()
        seed["lanes"] = self.call("debug.scale_fixture", {"chiefs": self.opts.chiefs, "sessions": sessions})
        began = time.monotonic()
        created, errors = self.fixture.open_workspaces(self.app, sessions, began + self.opts.seed_timeout, threads=8)
        self.created = created
        self.call("debug.scale_fixture", {"chiefs": self.opts.chiefs, "sessions": sessions})
        seed["lane_workspaces"] = {"created": len(created), "seconds": round(time.monotonic() - began, 1), "errors": errors}
        seed["workspaces"] = len(created) + mock_chats + int((seed.get("mock") or {}).get("terminals") or 0) + 1
        seed["seconds"] = round(time.monotonic() - started, 1)
        seed["s_per_workspace"] = round(seed["seconds"] / max(1, seed["workspaces"] - 1), 4)
        self.report["seed"] = seed
        self.say(f"seeded {seed['workspaces']} of {self.workspaces} workspaces in {seed['seconds']} s")
        time.sleep(15)  # the seed's own flushes and writes land before the idle window
        self.note_agents("seed")

    def doctor(self, seconds, name):
        """`cmux app perf doctor` over `seconds`: the numbers of one window, and the raw report in --out."""
        hangs_before = self.call("app.hangs", {"limit": 1}, timeout=30)
        reply = self.cli("--app-socket", self.bench.socket, "app", "perf", "doctor", "--record", f"{int(seconds)}s",
                         "--top", "30", "--json", timeout=seconds + 120)
        hangs_after = self.call("app.hangs", {"limit": 1}, timeout=30)
        with open(os.path.join(self.out, f"doctor-{name}.json"), "w") as handle:
            json.dump(reply, handle, indent=1)
        out: dict = {"seconds": seconds}
        if reply.get("error"):
            out["doctor_error"] = str(reply["error"])[:300]
        rows = ((reply.get("processes") or {}).get("rows")) or []
        role = lambda r: sum(number(x.get("cpu_pct")) or 0 for x in rows if x.get("role") == r)  # noqa: E731
        if rows:
            out["app_cpu_pct"], out["daemon_cpu_pct"] = round(role("app"), 1), round(role("daemon"), 1)
            out["child_cpu_pct"] = round(role("child"), 1)
            out["disk_write_bytes_per_s"] = round(sum(number(x.get("disk_write_bytes_per_s")) or 0 for x in rows))
            out["daemon_disk_write_bytes_per_s"] = round(sum(number(x.get("disk_write_bytes_per_s")) or 0
                                                             for x in rows if x.get("role") == "daemon"))
            out["daemon_disk_write_bytes_per_min"] = out["daemon_disk_write_bytes_per_s"] * 60
            out["processes"] = len(rows)
            out["memory_mb"] = round(sum(number(x.get("memory_bytes")) or 0 for x in rows) / 1e6, 1)
        frames = reply.get("frames") or {}
        out.update({f"frame_{k}": frames.get(k) for k in ("p95_ms", "p99_ms") if k in frames})
        out["frames"], out["frames_missed"] = frames.get("frames"), frames.get("missed")
        out["main_task"] = main_task_runs(reply.get("passes") or {})
        delta = lambda key: (number(hangs_after.get(key)) or 0) - (number(hangs_before.get(key)) or 0)  # noqa: E731
        if "error" not in hangs_before and "error" not in hangs_after:
            out["stalls"], out["over_250ms"] = int(delta("count")), int(delta("over_250ms"))
            out["stall_ms"] = round(delta("total_ms"), 1)
            out["stall_ms_per_min"] = round(delta("total_ms") * 60 / max(1, seconds), 1)
            out["main_thread_busy_share"] = hangs_after.get("main_thread_busy_share")
        return out

    def one_action(self, name, body, rounds):
        """`body(i)` `rounds` times alone: the counters, the main-task runs, the longest gap, the calls' wall time."""
        self.call("debug.sidebar_perf", {"reset": True})
        self.call("perf.record", {"action": "start"})
        self.call("debug.hangs", {"clear": True, "limit": 0})
        times, errors = [], []
        for index in range(rounds):
            began = time.monotonic()
            try:
                reply = body(index) or {}
            except Exception as error:  # noqa: BLE001  one action's failure must not lose the others' numbers
                reply = {"error": f"{type(error).__name__}: {error}"}
            times.append(round((time.monotonic() - began) * 1000, 2))
            if isinstance(reply, dict) and reply.get("error"):
                errors.append(str(reply["error"])[:200])
            time.sleep(0.5)  # the action's follow-up work lands inside its own window
        time.sleep(1.0)
        hangs = self.call("debug.hangs", {"limit": 0}, timeout=60)
        record = self.call("perf.record", {"action": "stop"}, timeout=60)
        counters = self.call("debug.sidebar_perf", {"reset": False})
        runs = main_task_runs(record)
        row = {"rounds": rounds, "counts": per_action(counters, rounds), "main_task_runs": round(runs["total"] / rounds, 2),
               "main_task_owners": runs["owners"], "watched_owner_runs": watched_runs(runs["owners"], rounds),
               "stall_ms": round(number(hangs.get("total_ms")) or 0, 1), "call_ms_p50": pct(times, .5), "call_ms_p95": pct(times, .95),
               "max_gap_ms": max(number(hangs.get("max_gap_ms")) or 0, number(hangs.get("max_ms")) or 0),
               "stalls": hangs.get("count")}
        if "error" in counters:
            row["counts_error"] = str(counters["error"])[:200]
        if len(errors) > rounds / 2:
            row["error"] = errors[0]
        elif errors:
            row["refusals"] = errors[:3]
        self.say(f"{name}: rows_made {row['counts'].get('rows_made')}, rows_walked {row['counts'].get('rows_walked')}, "
                 f"main tasks {row['main_task_runs']}, call p95 {row['call_ms_p95']} ms, gap {row['max_gap_ms']:.0f} ms"
                 + (f" ERROR {row['error']}" if row.get("error") else ""))
        return row

    def actions(self):
        rounds = self.opts.rounds
        self.call("perf.probes.enable", {"on": True, "ttl_s": 3600})
        made = self.act("workspace.newAtBottom")
        bench = next((str(r) for r in made.get("created") or [] if str(r).startswith("ws_")), None)
        if not bench:
            self.report["actions"] = {}
            self.report["actions_error"] = f"no bench workspace: {str(made)[:200]}"
            return
        go = lambda ref: self.act("goToWorkspace", workspace=ref)  # noqa: E731
        go(bench)
        time.sleep(2)
        far = self.created[len(self.created) // 2] if self.created else bench
        self.bench_ws, self.far_ws = bench, far
        new: list = []

        def new_workspace(_):
            reply = self.act("workspace.newAtBottom")
            new.extend(str(r) for r in reply.get("created") or [] if str(r).startswith("ws_"))
            return reply

        def close_workspace(index):
            if index >= len(new):
                return {"error": "no workspace to close"}
            go(new[index])
            return self.act("closeWorkspace", confirm=True)

        rows = self.report["actions"] = {}
        rows["new_workspace"] = self.one_action("new_workspace", new_workspace, rounds)
        rows["close_workspace"] = self.one_action("close_workspace", close_workspace, rounds)
        go(bench)
        time.sleep(1)
        rows["new_tab"] = self.one_action("new_tab", lambda _: self.act("newSurface"), rounds)
        rows["close_tab"] = self.one_action("close_tab", lambda _: self.act("closeTab"), rounds)
        rows["new_page_tab"] = self.one_action("new_page_tab", lambda _: self.act("newTab.page"), rounds)
        rows["close_page_tab"] = self.one_action("close_page_tab", lambda _: self.act("closeTab"), rounds)
        if self.report["agents"].get("chats") and far != bench:
            self.mux_socket, chat_tabs = self.daemon_socket(), []
            rows["new_chat_tab"] = self.one_action("new_chat_tab", lambda i: self.new_chat_tab(far, i, chat_tabs), rounds)
            self.note_agents("new_chat_tab")
            rows["close_chat_tab"] = self.one_action(
                "close_chat_tab", lambda i: self.act("closeTab", target=chat_tabs[i] if chat_tabs[i].startswith("tab") else f"tab:{chat_tabs[i]}",
                                                     focus=False) if i < len(chat_tabs) else {"error": "no chat tab to close"}, rounds)
        rows["split"] = self.one_action("split", lambda _: self.act("splitRight"), rounds)
        rows["close_pane"] = self.one_action("close_pane", lambda _: self.act("closePane"), rounds)
        rows["switch"] = self.one_action("switch", lambda i: go(far if i % 2 == 0 else bench), rounds * 2)
        go(bench)
        rows["rename"] = self.one_action("rename", lambda i: self.act("renameWorkspace", name=f"bench {i}"), rounds)
        rows["agent_event"] = self.one_action("agent_event", lambda _: self.call("debug.scale_fixture", {"tick": 1}), rounds * 2)

        def scroll(_):
            for dy in (-40, 40):
                for _step in range(15):
                    self.call("debug.sidebar_wheel", {"x": 120, "y": 400, "dy": dy, "count": 3})
                    time.sleep(0.05)
            return {}

        # The sidebar scrolled down and back, with the display's frames over the scroll (`debug.frames`).
        self.call("debug.frames", {"action": "start"})
        rows["sidebar_scroll"] = self.one_action("sidebar_scroll", scroll, 2)
        frames = self.call("debug.frames", {"action": "stop"})
        rows["sidebar_scroll"]["frames"] = {k: frames.get(k) for k in ("frames", "refresh_ms", "p50_ms", "p95_ms", "p99_ms",
                                                                    "max_ms", "missed", "main_p95_ms", "main_total_ms") if k in frames}
        self.report["scroll"] = {"frames": frames.get("frames"), "frames_missed": frames.get("missed"),
                                 "frame_p95_ms": frames.get("p95_ms"), "main_p95_ms": frames.get("main_p95_ms")}
        self.note_agents("actions")

    def start_turns(self, seconds, name):
        """`stress-mock run` for `seconds`: the mock chats take turns. (the process this script started, its log) or
        (None, None) with no mock chat."""
        if not self.report["agents"].get("chats"):
            return None, None
        import bench_launch
        env = {k: v for k, v in os.environ.items() if not k.startswith(("CMUX_", "ACPMUX_"))}
        env["HOME"] = bench_launch.account_home()
        log = open(os.path.join(self.out, f"stress-mock-run-{name}.log"), "w")
        driver = subprocess.Popen([self.bench.cli, "dev", "stress-mock", "run", "--tag", self.bench.tag, "--rate",
                                   str(self.opts.rate), "--active", str(max(1, self.report["agents"]["chats"] * 4 // 5)),
                                   "--seconds", str(int(seconds)), "--json"], stdout=log, stderr=subprocess.STDOUT, env=env)
        return driver, log

    def end_turns(self, driver, log, wait=60):
        """Ends the driver this script started (its own PID) and reads its summary line."""
        if not driver:
            return None
        try:
            driver.wait(wait)
        except subprocess.TimeoutExpired:
            driver.terminate()  # the PID this script started
            try:
                driver.wait(20)
            except subprocess.TimeoutExpired:
                driver.kill()
        log.close()
        try:
            with open(log.name) as handle:
                lines = handle.read().splitlines()
            done = next((json.loads(l) for l in reversed(lines) if l.startswith("{")), {})
            return dict({k: done.get(k) for k in ("turns", "failed", "cut", "reconnects", "error")}, exit=driver.returncode)
        except (OSError, ValueError):
            return {"exit": driver.returncode}

    def kinds(self):
        """Every kind of tab and surface the app itself lists (`action.list`: each `new.<kind>.tab`, and a kind's other
        places), created, switched to and closed in the bench workspace: a row per kind, and the kinds not made, with why."""
        listed = self.call("action.list", timeout=60)
        entries = listed.get("actions") or listed.get("result") or []
        ids = sorted({str(e.get("id") if isinstance(e, dict) else e) for e in entries} - {"None"})
        out = self.report["kinds"] = {"actions_listed": len(ids), "rows": {}, "not_created": {}}
        if not ids:
            out["error"] = f"action.list named no action: {str(listed)[:200]}"
            return
        self.act("goToWorkspace", workspace=self.bench_ws)
        time.sleep(1)
        rounds = max(2, self.opts.rounds // 2)
        made = {i.split(".")[1]: {"create": i} for i in ids if i.startswith("new.") and i.endswith(".tab") and i.count(".") == 2}
        for name, action in (("browser.chromium", "openBrowser.chromium"), ("browser.webkit", "openBrowser.webkit")):
            if action in ids:
                made[name] = {"create": action, "url": True}
        out["tab_kinds"] = sorted(made)
        for kind, how in sorted(made.items()):
            if kind == "agentChat" and not self.report["agents"].get("chats"):
                out["not_created"][kind] = "no mock agent in this run: a real agent chat would need an account"
                continue
            create = lambda _i, how=how: self.act(how["create"], **({"url": self.pages.url()} if how.get("url") else {}))  # noqa: E731
            row = {"create": self.one_action(f"kind {kind} create", create, rounds)}
            if row["create"].get("error"):
                out["not_created"][kind] = row["create"]["error"]
                continue
            row["switch"] = self.one_action(f"kind {kind} switch", lambda i: self.act("nextSurface"), rounds * 2)
            row["close"] = self.one_action(f"kind {kind} close", lambda i: self.act("closeTab"), rounds)
            out["rows"][kind] = row
        # Places and structures: one of each the app lists, made and taken away again.
        structures = (("split_right", "new.terminal.right", "closePane"), ("split_down", "new.terminal.down", "closePane"),
                      ("column", "newColumn", "closePane"), ("row", "newRow", "closePane"),
                      ("floating_pane", "newFloatingPane", "closePane"), ("window", "new.terminal.window", "closeWindow"),
                      ("workspace", "new.terminal.workspace", None))
        for name, create, close in structures:
            if create not in ids:
                out["not_created"][name] = f"{create} is not in action.list"
                continue
            before = self.shape()
            made_ws: list = []

            def make(_i, create=create):
                reply = self.act(create)
                made_ws.extend(str(r) for r in reply.get("created") or [] if str(r).startswith("ws_"))
                return reply
            row = {"create": self.one_action(f"structure {name} create", make, rounds)}
            if close:
                row["close"] = self.one_action(f"structure {name} close", lambda i, close=close: self.act(close), rounds)
            for ref in made_ws:
                self.act("goToWorkspace", workspace=ref)
                self.act("closeWorkspace", confirm=True)
            self.act("goToWorkspace", workspace=self.bench_ws)
            time.sleep(1)
            row["correct"] = self.shape() == before
            if row["create"].get("error"):
                out["not_created"][name] = row["create"]["error"]
            else:
                out["rows"][name] = row
        # Named here so the report says what this run did not make, never silently.
        for name, why in (("settings, markdown, diff, file viewer pages", "no `new.<kind>.tab` action lists them; each needs its own open action and a file or repo"),
                          ("extension panes", "need an installed extension"), ("cloud and remote machine tabs", "need a signed-in account"),
                          ("tab groups, pinned tabs, pinned and archived workspaces, zoomed panes, docked columns, a second screen",
                           "not driven yet: the seed makes sidebar groups only")):
            out["not_created"][name] = why
        self.note_agents("kinds")

    def lanes(self):
        """Competitor lanes: every `large_session_lane_<name>.py` beside this file runs here, while this arm's session
        and its mock agents are up, and its result is `competitors.<name>` of the arm. A lane is `run(arm) -> dict`; it
        may use `arm.bench` (the BenchApp: `.app`, `.socket`, `.cli`, `.process`), `arm.call`, `arm.act`, `arm.cli`,
        `arm.one_action`, `arm.start_turns` / `arm.end_turns` (the mock chats' turns), `arm.pages.url()` (a local page),
        `arm.out`, `arm.opts`, `arm.say`, `arm.bench_ws` and `arm.far_ws`. It starts and ends its own processes by
        their PIDs, takes no system-wide input, and returns numbers only. `chrome_next_frame` (bool) and
        `content_ready` ([{"kind", "cmux_ms", "competitor_ms"}]) feed the report's `perfect` lines."""
        import glob
        out = self.report["competitors"] = {}
        for path in sorted(glob.glob(os.path.join(HERE, "large_session_lane_*.py"))):
            name = os.path.basename(path)[len("large_session_lane_"):-3]
            if self.opts.lanes not in ("all", "") and name not in self.opts.lanes.split(","):
                continue
            began = time.monotonic()
            try:
                spec = importlib.util.spec_from_file_location(f"large_session_lane_{name}", path)
                module = importlib.util.module_from_spec(spec)
                spec.loader.exec_module(module)
                result = module.run(self)
                out[name] = result if isinstance(result, dict) else {"error": f"the lane returned {type(result).__name__}, not a dict"}
            except Exception as error:  # noqa: BLE001  a lane's failure must not lose the arm
                out[name] = {"error": f"{type(error).__name__}: {error}"}
            out[name]["seconds"] = round(time.monotonic() - began, 1)
            self.say(f"lane {name}: {json.dumps(out[name])[:300]}")
        if out:
            self.note_agents("lanes")

    def lanes_after_launch(self, began):
        """A lane that also has `after_launch(arm, began) -> dict` runs it right after the relaunch (`began`:
        time.monotonic() when the relaunch started), while the saved session comes back and the mock chats take turns
        again: what a person's first two minutes after a launch cost. The result is `competitors.<name>.after_launch`."""
        import glob
        out = self.report.setdefault("competitors", {})
        driver = log = None
        for path in sorted(glob.glob(os.path.join(HERE, "large_session_lane_*.py"))):
            name = os.path.basename(path)[len("large_session_lane_"):-3]
            if self.opts.lanes not in ("all", "") and name not in self.opts.lanes.split(","):
                continue
            try:
                spec = importlib.util.spec_from_file_location(f"large_session_lane_{name}", path)
                module = importlib.util.module_from_spec(spec)
                spec.loader.exec_module(module)
                if not hasattr(module, "after_launch"):
                    continue
                if driver is None:
                    driver, log = self.start_turns(240, "after-launch")
                result = module.after_launch(self, began)
            except Exception as error:  # noqa: BLE001  a lane's failure must not lose the arm
                result = {"error": f"{type(error).__name__}: {error}"}
            out.setdefault(name, {})["after_launch"] = result
            self.say(f"lane {name} after launch: {json.dumps(result)[:300]}")
        if driver:
            self.report["after_launch_turns"] = self.end_turns(driver, log, wait=5)

    # ----- bursts: a power user's actions back to back, no waits

    def shape(self):
        """What must be the same after a burst as before it: the workspaces, and the bench workspace's panes and tabs."""
        snap = self.call("snapshot.get", timeout=180)
        workspaces = ((snap.get("topology") or snap).get("workspaces")) or []
        bench = next((w for w in workspaces if w.get("id") == self.bench_ws), {})
        panes = [p for screen in bench.get("screens") or [bench] for p in screen.get("panes") or []]
        return {"workspaces": len(workspaces), "bench_panes": len(panes), "bench_tabs": sum(len(p.get("tabs") or []) for p in panes)}

    def combos(self):
        """Each combo is a list of steps that leaves the session as it found it; a step is (name, call)."""
        go = lambda ref: self.act("goToWorkspace", workspace=ref)  # noqa: E731
        bench, far = self.bench_ws, self.far_ws
        made: list = []

        def new_ws():
            reply = self.act("workspace.newAtBottom")
            made[:] = [str(r) for r in reply.get("created") or [] if str(r).startswith("ws_")][:1]
            return reply

        def close_ws():
            if not made:
                return {"error": "no workspace was made"}
            go(made[0])
            return self.act("closeWorkspace", confirm=True)

        keys = {
            "split_right": [("split_right", lambda: self.act("splitRight")), ("close_pane", lambda: self.act("closePane"))],
            "split_down": [("split_down", lambda: self.act("splitDown")), ("close_pane", lambda: self.act("closePane"))],
            "tab": [("new_tab", lambda: self.act("newSurface")), ("close_tab", lambda: self.act("closeTab"))],
            "tabs": [("new_tab", lambda: self.act("newSurface")), ("new_tab", lambda: self.act("newSurface")),
                     ("tab_switch", lambda: self.act("nextSurface")), ("tab_switch", lambda: self.act("selectSurfaceByNumber", index=1)),
                     ("close_tab", lambda: self.act("closeTab")), ("tab_switch", lambda: self.act("nextSurface")),
                     ("close_tab", lambda: self.act("closeTab"))],
            "workspace_switch": [("workspace_switch", lambda: go(far)), ("workspace_switch", lambda: go(bench))],
            "workspace_next": [("workspace_switch", lambda: self.act("nextSidebarTab")), ("workspace_switch", lambda: go(bench))],
            "workspace_number": [("workspace_switch", lambda: self.act("selectWorkspaceByNumber", index=3)),
                                 ("workspace_switch", lambda: go(bench))],
            "rename": [("rename", lambda: self.act("renameWorkspace", name=f"bench {uuid.uuid4().hex[:6]}"))],
            "workspace": [("new_workspace", new_ws), ("close_workspace", close_ws), ("workspace_switch", lambda: go(bench))],
        }
        if self.report["agents"].get("chats") and far != bench:
            tabs: list = []

            def close_chat():
                if not tabs:
                    return {"error": "no chat tab to close"}
                tab = tabs.pop()
                return self.act("closeTab", target=tab if tab.startswith("tab") else f"tab:{tab}", focus=False)
            keys["chat_tab"] = [("new_chat_tab", lambda: self.new_chat_tab(far, 0, tabs)), ("close_chat_tab", close_chat)]

        def wheel(dy, count):
            return lambda: self.call("debug.sidebar_wheel", {"x": 120, "y": 400, "dy": dy, "count": count})
        sidebar = {"fling_down": [("sidebar_fling", wheel(-400, 12))] * 6, "fling_up": [("sidebar_fling", wheel(400, 12))] * 6,
                   "jump": [("sidebar_jump", wheel(-4000, 40)), ("sidebar_jump", wheel(4000, 40))],
                   "scroll": [("sidebar_scroll", wheel(-40, 3))] * 8 + [("sidebar_scroll", wheel(40, 3))] * 8}
        return keys, sidebar

    def resize_combo(self):
        """A divider dragged out and back in many small steps (`debug.mouse`: events in the app, no system input),
        then Equalize Splits. The split it drags is made before the burst and closed after it."""
        def drag():
            layers = self.call("debug.layers")
            window = (layers.get("windows") or [{}])[0]
            height = (window.get("frame") or [0, 0, 0, 900])[3]
            areas = sorted((x + w / 2, height - (y + h / 2)) for x, y, w, h in window.get("divider_areas_in_window") or [] if h > w)
            if not areas:
                return {"error": "no vertical divider to drag"}
            x, y = areas[0]
            self.call("debug.mouse", {"action": "down", "x": x, "y": y})
            for delta in [3.0] * 40 + [-3.0] * 40:
                self.call("debug.mouse", {"action": "drag", "x": x, "y": y, "to_x": x + delta, "to_y": y, "steps": 1,
                                          "press": False, "release": False})
                x += delta
            return self.call("debug.mouse", {"action": "up", "x": x, "y": y})
        return {"drag": [("divider_drag", drag)], "equalize": [("equalize", lambda: self.act("equalizeSplits"))],
                "key_resize": [("key_resize", lambda: self.act("resizePaneRight"))] * 4 + [("key_resize", lambda: self.act("resizePaneLeft"))] * 4}

    def burst(self, name, combos, seconds, rng=None):
        """The combos back to back for `seconds`, each step sent the moment the one before it answered: steps per
        second, each step's wall time, the frames, the stalls, the counted work, and the session's shape after."""
        before = self.shape()
        order = list(combos)
        self.call("debug.sidebar_perf", {"reset": True})
        self.call("perf.record", {"action": "start"})
        public = self.call("app.hangs", {"limit": 1}, timeout=30)
        self.call("debug.hangs", {"clear": True, "limit": 0})
        self.call("debug.frames", {"action": "start"})
        times: dict = {}
        errors: list = []
        began, steps, rounds = time.monotonic(), 0, 0
        while time.monotonic() - began < seconds:
            combo = combos[rng.choice(order) if rng else order[rounds % len(order)]]
            rounds += 1
            for step, call in combo:  # a combo always runs to its end: it leaves the session as it found it
                at = time.monotonic()
                try:
                    reply = call() or {}
                except Exception as error:  # noqa: BLE001
                    reply = {"error": f"{type(error).__name__}: {error}"}
                times.setdefault(step, []).append(round((time.monotonic() - at) * 1000, 2))
                steps += 1
                if isinstance(reply, dict) and reply.get("error") and len(errors) < 8:
                    errors.append(f"{step}: {str(reply['error'])[:160]}")
        elapsed = time.monotonic() - began
        frames = self.call("debug.frames", {"action": "stop"})
        hangs = self.call("debug.hangs", {"limit": 0}, timeout=120)
        public_after = self.call("app.hangs", {"limit": 1}, timeout=30)
        record = self.call("perf.record", {"action": "stop"}, timeout=120)
        counters = self.call("debug.sidebar_perf", {"reset": False})
        time.sleep(2)  # the last step's follow-up work lands before the shape is read
        after = self.shape()
        runs = main_task_runs(record)
        every = [t for values in times.values() for t in values]
        refresh = number(frames.get("refresh_ms")) or 0
        delta = lambda key: int((number(public_after.get(key)) or 0) - (number(public.get(key)) or 0))  # noqa: E731
        row = {"seconds": round(elapsed, 1), "steps": steps, "steps_per_s": round(steps / max(0.1, elapsed), 2),
               "call_ms": {"p50": pct(every, .5), "p95": pct(every, .95), "max": pct(every, 1)},
               "by_step": {k: {"n": len(v), "p50": pct(v, .5), "p95": pct(v, .95), "max": pct(v, 1)} for k, v in times.items()},
               "frames": frames.get("frames"), "frames_expected": round(elapsed * 1000 / refresh) if refresh else None,
               "frames_missed": frames.get("missed"), "frame_p95_ms": frames.get("p95_ms"), "frame_max_ms": frames.get("max_ms"),
               "main_p95_ms": frames.get("main_p95_ms"),
               "stalls": hangs.get("count"), "stall_ms": round(number(hangs.get("total_ms")) or 0, 1),
               "stall_ms_per_min": round((number(hangs.get("total_ms")) or 0) * 60 / max(0.1, elapsed), 1),
               "max_gap_ms": max(number(hangs.get("max_gap_ms")) or 0, number(hangs.get("max_ms")) or 0),
               "over_100ms": delta("over_100ms"), "over_250ms": delta("over_250ms"),
               "counts": per_action(counters, steps), "main_task_runs": round(runs["total"] / max(1, steps), 2),
               "watched_owner_runs": watched_runs(runs["owners"], steps), "main_task_owners": dict(list(runs["owners"].items())[:12]),
               "shape_before": before, "shape_after": after, "correct": before == after, "errors": errors}
        self.say(f"burst {name}: {row['steps_per_s']} steps/s, call p95 {row['call_ms']['p95']} ms max {row['call_ms']['max']} ms, "
                 f"frames {row['frames']}/{row['frames_expected']}, stall {row['stall_ms_per_min']} ms/min "
                 f"(>100 ms {row['over_100ms']}, >250 ms {row['over_250ms']}, gap {row['max_gap_ms']:.0f} ms), "
                 f"rows_walked/step {row['counts'].get('rows_walked')}, correct {row['correct']}"
                 + (f" {before} -> {after}" if not row["correct"] else "") + (f" errors {errors[:2]}" if errors else ""))
        return row

    def bursts(self):
        import random
        seconds = self.opts.burst_seconds
        if seconds <= 0 or not getattr(self, "bench_ws", None):
            return
        go = lambda ref: self.act("goToWorkspace", workspace=ref)  # noqa: E731
        go(self.bench_ws)
        time.sleep(1)
        keys, sidebar = self.combos()
        rows = self.report["bursts"] = {}
        driver, log = self.start_turns(seconds * 4 + 120, "bursts")  # the mock chats stream through every pattern
        try:
            rows["keys"] = self.burst("keys", keys, seconds)
            self.act("splitRight")  # the divider the resize pattern drags
            time.sleep(1)
            rows["resize"] = self.burst("resize", self.resize_combo(), seconds)
            self.act("closePane")
            time.sleep(1)
            rows["sidebar"] = self.burst("sidebar", sidebar, seconds)
            go(self.bench_ws)
            self.act("splitRight")
            time.sleep(1)
            mixed = dict(keys, **sidebar, **self.resize_combo())
            rows["mixed"] = self.burst("mixed", mixed, seconds, rng=random.Random(self.opts.seed))
            self.act("closePane")
        finally:
            self.report["burst_turns"] = self.end_turns(driver, log, wait=5)
        self.note_agents("bursts")

    def churn(self):
        seconds = self.opts.churn_seconds
        stop = threading.Event()
        driver, log = self.start_turns(seconds + 20, "churn")

        def background():
            while not stop.is_set():
                self.call("debug.scale_fixture", {"tick": self.opts.tick_lanes})
                for dy in (-40, 40):
                    for _ in range(6):
                        self.call("debug.sidebar_wheel", {"x": 120, "y": 400, "dy": dy, "count": 3})
                        stop.wait(0.05)
                stop.wait(0.25)

        worker = threading.Thread(target=background, daemon=True)
        worker.start()
        time.sleep(3)  # the first turns have started
        try:
            out = self.doctor(seconds, "churn")
        finally:
            stop.set()
            worker.join(15)
        out["turns"] = self.end_turns(driver, log)
        self.report["churn"] = out
        self.say(f"churn: {json.dumps({k: out.get(k) for k in ('stall_ms_per_min', 'over_250ms', 'frame_p95_ms', 'app_cpu_pct', 'daemon_cpu_pct', 'disk_write_bytes_per_s', 'turns')})}")
        self.note_agents("churn")

    def relaunch(self):
        """Quit keeping the layout, then launch on the saved session: what a person's next morning costs."""
        import bench_launch
        self.bench.stop(quit_timeout=120)
        self.bench = None
        path = os.path.join(bench_launch.account_home(), "Library/Application Support",
                            bench_launch.bundle_id(self.opts.app) or "", "launch-times.jsonl")
        out: dict = {}
        began = time.monotonic()
        self.launch(fresh=False)
        out["ready_s"] = self.bench.ready_seconds
        want = max(1, (self.report.get("seed") or {}).get("workspaces", 1) // 2)
        while time.monotonic() - began < 240:
            snap = self.call("snapshot.get", timeout=120)
            have = len(((snap.get("topology") or snap).get("workspaces")) or [])
            if have >= want:
                out["model_loaded_s"], out["workspaces_shown"] = round(time.monotonic() - began, 2), have
                break
            time.sleep(0.5)
        time.sleep(3)  # the launch's record is written off the main thread
        try:
            with open(path) as handle:
                last = json.loads(handle.read().splitlines()[-1])
            for key in ("first_window_frame_ms", "window_usable_ms", "main_ms", "pre_main_ms", "workspaces", "launch_kind"):
                out[key] = last.get(key)
        except (OSError, ValueError, IndexError) as error:
            out["launch_times_error"] = str(error)[:200]
        self.report["relaunch"] = out
        self.say(f"relaunch: {json.dumps(out)}")

    def run(self):
        from bench_launch import LaunchError
        try:
            self.launch()
        except LaunchError as error:
            kind = "crashed" if error.reason == "crashed" else "skipped"
            self.report[kind] = f"{self.name}: app did not launch: {error.reason} {str(error.report.get('detail', ''))[:200]}"
            return self.report
        try:
            self.report["launch_ready_s"] = self.bench.ready_seconds
            self.fixture.hangs(self.app, clear=True)
            self.call("debug.stall", {"ms": PROBE_MS}, timeout=30)
            time.sleep(0.5)
            seen = self.fixture.hangs(self.app)
            self.report["probe"] = {"stall_ms": PROBE_MS, "seen_ms": max(seen.get("max_gap_ms") or 0, seen.get("max_ms") or 0)}
            self.seed()
            self.report["idle"] = self.doctor(self.opts.idle_seconds, "idle")
            self.say(f"idle: {json.dumps({k: self.report['idle'].get(k) for k in ('app_cpu_pct', 'daemon_cpu_pct', 'disk_write_bytes_per_s', 'stall_ms_per_min', 'processes')})}")
            self.note_agents("idle")
            self.actions()
            if not self.opts.only_lanes:
                if getattr(self, "bench_ws", None):
                    self.kinds()
                self.bursts()
            if self.opts.lanes != "none":
                self.lanes()
            if not self.opts.only_lanes:
                self.churn()
            if not self.opts.no_relaunch:
                began = time.monotonic()
                self.relaunch()
                if self.opts.lanes != "none":
                    self.lanes_after_launch(began)
        except Exception as error:  # noqa: BLE001  the arm's numbers so far are still the report
            self.report["error"] = f"{type(error).__name__}: {error}"
            self.say(f"ERROR {self.report['error']}")
        finally:
            self.end()
        return self.report

    def end(self):
        """The mock chats cleared (the build's Codex profile is its own again), then the app and its daemons end
        (bench_launch's teardown: exact PIDs of this bundle)."""
        if getattr(self, "pages", None):
            self.pages.close()
        if self.bench is None:
            return
        try:
            if self.report["agents"].get("chats"):
                cleared = self.cli("dev", "stress-mock", "clear", "--tag", self.bench.tag, "--json", timeout=600)
                self.report["agents"]["cleared"] = {k: cleared.get(k) for k in ("closed", "ended", "error")}
        finally:
            self.bench.stop(quit_timeout=120)


def run(opts) -> dict:
    from bench_launch import gui_session

    fixture = load("scale-fixture-bench")
    report: dict = {"host": os.uname().nodename, "arms": {}, "bound": {"factor": COUNT_FACTOR, "slack": COUNT_SLACK},
                    "contention": fixture.contention_factor([fixture.spin_ratio() for _ in range(9)])}
    session = gui_session()
    if not session.get("ok"):
        report["skipped"] = f"no GUI session on this Mac ({session.get('reason') or session})"
        return report
    mock, built = build_mock(opts.out, opts.mock)
    report["mock"] = built
    print(f"large-session: mock agent: {json.dumps(built)}", flush=True)
    sizes = {"small": (opts.small_workspaces, opts.small_agents), "large": (opts.large_workspaces, opts.large_agents),
             "huge": (opts.huge_workspaces, opts.large_agents)}
    for name in [a for a in opts.arms.split(",") if a in sizes]:
        began = time.monotonic()
        arm = Arm(name, opts, fixture, mock, *sizes[name]).run()
        arm["seconds"] = round(time.monotonic() - began, 1)
        report["arms"][name] = arm
        for key in ("crashed", "skipped"):
            if arm.get(key):
                report[key] = arm[key]
                return report
    return report


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--app", required=True)
    ap.add_argument("--tag")
    ap.add_argument("--out", required=True)
    ap.add_argument("--json", required=True)
    ap.add_argument("--arms", default="small,large")
    ap.add_argument("--small-workspaces", type=int, default=30)
    ap.add_argument("--small-agents", type=int, default=4)
    ap.add_argument("--large-workspaces", type=int, default=1500)
    ap.add_argument("--large-agents", type=int, default=100)
    ap.add_argument("--huge-workspaces", type=int, default=15000, help="the `huge` arm (--arms small,large,huge): seeded live, "
                    "so it takes as long as --seed-timeout allows; the report says how many it reached")
    ap.add_argument("--chiefs", type=int, default=5)
    ap.add_argument("--config-bytes", type=int, default=160_000)
    ap.add_argument("--seed-timeout", type=float, default=1500)
    ap.add_argument("--idle-seconds", type=int, default=30)
    ap.add_argument("--churn-seconds", type=int, default=60)
    ap.add_argument("--rounds", type=int, default=5)
    ap.add_argument("--burst-seconds", type=float, default=60, help="seconds per burst pattern (keys, resize, sidebar, mixed); 0: none")
    ap.add_argument("--seed", type=int, default=1, help="the mixed burst's fixed seed")
    ap.add_argument("--only-lanes", action="store_true", help="a lane's own run: no kinds, bursts or churn (the seed, the idle "
                    "window, the actions, the lanes, and the relaunch with the lanes' after_launch)")
    ap.add_argument("--lanes", default="all", help="competitor lanes to run (large_session_lane_<name>.py): all, none, or names")
    ap.add_argument("--rate", type=float, default=2.0)
    ap.add_argument("--tick-lanes", type=int, default=20)
    ap.add_argument("--mock", help=f"a built {MOCK_NAME} (default: cargo build of the crate at this checkout)")
    ap.add_argument("--no-relaunch", action="store_true")
    ap.add_argument("--gate", action="store_true", help="exit 1 on fail or crashed, 2 on blind (default: always 0)")
    opts, _ = ap.parse_known_args(argv)
    os.makedirs(opts.out, exist_ok=True)
    began = time.monotonic()
    report = run(opts)
    report["seconds"] = round(time.monotonic() - began, 1)
    name, code, reasons = verdict(report)
    report["verdict"], report["reasons"] = name, reasons
    arms = report.get("arms") or {}
    if arms.get("small") and arms.get("large"):
        report["ratios"] = ratios(arms["small"], arms["large"])
    if arms.get("large") and arms.get("huge"):
        # The third point of the curve: what grows from the large session to the huge one grows with the session.
        report["ratios_huge"] = ratios(arms["large"], arms["huge"])
        report["count_rows_huge"] = count_rows(arms["large"].get("actions") or {}, arms["huge"].get("actions") or {})
    report["sizes"] = {name: {"wanted": a.get("workspaces_wanted"), "reached": (a.get("seed") or {}).get("workspaces"),
                              "seed_s": (a.get("seed") or {}).get("seconds"), "memory_mb_idle": (a.get("idle") or {}).get("memory_mb"),
                              "processes_idle": (a.get("idle") or {}).get("processes")} for name, a in arms.items()}
    report["warnings"] = [f"{arm}: {len(a['agents']['died'])} mock agent processes died mid-run"
                          for arm, a in arms.items() if (a.get("agents") or {}).get("died")]
    report["warnings"] += [f"{arm}: the session was not as before after the {name} burst: {b.get('shape_before')} -> {b.get('shape_after')}"
                           for arm, a in arms.items() for name, b in (a.get("bursts") or {}).items() if b.get("correct") is False]
    report["competitors"] = {arm: a.get("competitors") for arm, a in arms.items() if a.get("competitors")}
    report["perfect"] = perfect(report)
    for row in report["perfect"]:
        word = "NOT MEASURED" if row["pass"] is None else "PASS" if row["pass"] else "FAIL"
        print(f"large-session: perfect? {row['name']}: {word} ({row['detail']})", flush=True)
    if name == "skipped":
        report["warning"] = f"large-session measured nothing (fail open): {reasons[0]}"
    with open(opts.json, "w") as handle:
        json.dump(report, handle, indent=1)
    print(f"large-session: {name.upper()} in {report['seconds']} s" + (": " + "; ".join(reasons) if reasons else ""), flush=True)
    for line in report["warnings"]:
        print(f"large-session: WARNING {line}", flush=True)
    print("LARGE-SESSION " + json.dumps({"verdict": name, "reasons": reasons[:6], "seconds": report["seconds"],
                                          "ratios": {k: v.get("ratio") for k, v in (report.get("ratios") or {}).items()}}), flush=True)
    return code if opts.gate else 0


if __name__ == "__main__":
    sys.exit(main())
