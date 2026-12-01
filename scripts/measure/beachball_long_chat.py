#!/usr/bin/env python3
"""One arm of scripts/measure/beachball-long-chat.sh: a cmux NEXT app from a fresh home whose acpmux store holds one
very long generated chat (coord-sim gen), that chat shown and streaming live, keys typed into its composer.

  beachball_long_chat.py HERE OUT WORK KEYLAT GEN_SESSIONS LABEL DMG|APP KEYS GAP_MS RATE CHUNK QUIET_S \
      [ARM_ENV|- [SMALL_SESSIONS|-]]

ARM_ENV (K=V+K=V) reaches the app's environment through fresh_home_launch_smoke.arm_env, which lets only its
allowlisted names through. SMALL_SESSIONS, a second generated sessions folder holding one small chat, is staged
beside the long one; the small chat opens as a second tab (moved to a split beside the long one when the app allows)
and the keys go into its composer while the long chat streams, so the numbers are a small chat's next to a long one.

The fresh home gets a clone of GEN_SESSIONS (the generated sessions folder, APFS clones: no copy of the bytes) as its
~/.acpmux/sessions before the app starts. Once Home has rendered, the app gets a stand-in agent
(scripts/cmux-next/idle_cost_agent.py, `stream: SECONDS RATE CHUNK` prompts) under the generated chat's harness id,
the chat opens as a tab, and a prompt starts a reply that streams RATE chunks a second while it is measured:
- QUIET_S seconds streaming with no keys, then KEYS 'm' + Delete pairs GAP_MS apart (composer-key-latency.swift,
  watching only the composer strip at the window's bottom, so the streaming transcript is not taken for the glyph);
- over the whole window: the main thread's CPU share and its stalls past the watchdog's 50 ms (`app.hangs`, every build;
  `debug.hangs` where an older build lacks it), the
  page's long frames (diagnostics/agent-page-flicker.ndjson `long-frame`) per minute, the app's and the daemon's CPU
  and RSS once a second (ps), and each Chromium renderer helper's CPU (`--type=renderer` under the copy's bundle).
Prints BEACHBALL <label> <metric> <value> lines and writes OUT/<label>.json.
"""
from __future__ import annotations

import glob
import json
import os
import shlex
import shutil
import socket
import statistics
import subprocess
import sys
import threading
import time
from pathlib import Path

HERE, OUT, WORK, KEYLAT, GEN_SESSIONS, LABEL, SOURCE, KEYS, GAP_MS, RATE, CHUNK, QUIET_S = sys.argv[1:13]
ARM_ENV = sys.argv[13] if len(sys.argv) > 13 and sys.argv[13] != "-" else ""
SMALL_SESSIONS = sys.argv[14] if len(sys.argv) > 14 and sys.argv[14] != "-" else ""
OUT_DIR = Path(OUT)
sys.path.insert(0, os.path.join(HERE, "scripts", "ci"))
import fresh_home_launch_smoke as smoke  # noqa: E402

smoke.arm_env(ARM_ENV)  # refuse a name off the allowlist before any launch
os.environ[smoke.ARM_ENV_VARIABLE] = ARM_ENV

SIM_HARNESS = "beachball-sim"
COMPOSER_STRIP_PT = "140"
result: dict = {"label": LABEL, "source": SOURCE, "keys": int(KEYS), "gap_ms": int(GAP_MS), "rate": float(RATE),
                "chunk": int(CHUNK), "quiet_s": float(QUIET_S), "arm_env": ARM_ENV, "small_chat": bool(SMALL_SESSIONS)}


def say(line: str) -> None:
    print(line, flush=True)


def metric(name: str, value) -> None:
    result.setdefault("metrics", {})[name] = value
    say(f"BEACHBALL {LABEL} {name} {value}")


def rpc(sock_path, method, params=None, timeout=30.0):
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
            conn.settimeout(timeout)
            conn.connect(str(sock_path))
            conn.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
            buf = b""
            while b"\n" not in buf:
                chunk = conn.recv(1 << 22)
                if not chunk:
                    break
                buf += chunk
        reply = json.loads(buf.split(b"\n", 1)[0])
        return reply.get("result") if reply.get("ok") else {"error": reply.get("error")}
    except (OSError, ValueError) as error:
        return {"error": str(error)}


def session_ids(folder: str = GEN_SESSIONS) -> list:
    return sorted(p.name for p in Path(folder).iterdir() if (p / "session.json").exists()) if folder else []


def acpmux_homes(env: dict) -> list:
    """The acpmux homes the app may read: `~/.acpmux` (NIGHTLY's), and a DEV build's own `~/.acpmux/builds/<key>`
    (a head= arm, scripts/cmux-next/build_names.py)."""
    homes = [Path(env["HOME"]) / ".acpmux"]
    if not SOURCE.endswith(".dmg"):
        sys.path.insert(0, os.path.join(HERE, "scripts", "cmux-next"))
        import build_names
        try:
            homes.append(Path(build_names.of_app(SOURCE, env["HOME"])["acpmux_home"]))
        except ValueError:
            pass  # not a DEV build: the shared home
    return homes


def clone(source: str, target: Path) -> None:
    # cp -c: APFS clones, so a multi-GB chat costs no disk and no copy time per arm.
    done = subprocess.run(["cp", "-c", "-R", source, str(target)], capture_output=True, text=True)
    if done.returncode != 0:
        say(f"BEACHBALL-LOG clone failed ({done.stderr.strip()[:300]}); copying")
        shutil.copytree(source, target)


def prepare(env: dict) -> None:
    """The generated chat(s) in the fresh home's acpmux store, under the stand-in agent's harness id."""
    started = time.monotonic()
    small_ids = session_ids(SMALL_SESSIONS)
    if set(small_ids) & set(session_ids()):
        raise SystemExit("BEACHBALL the small chat has the long chat's id")
    for store in acpmux_homes(env):
        store.mkdir(mode=0o700, parents=True, exist_ok=True)
        os.chmod(store, 0o700)
        clone(GEN_SESSIONS, store / "sessions")
        for sid in small_ids:
            clone(os.path.join(SMALL_SESSIONS, sid), store / "sessions" / sid)
        for sid in session_ids() + small_ids:
            meta_path = store / "sessions" / sid / "session.json"
            meta = json.loads(meta_path.read_text())
            meta.update({"harness": SIM_HARNESS, "harnessArgv": [], "status": "idle"})
            meta_path.unlink()  # a clone shares no blocks once rewritten; unlink first so the source is never touched
            meta_path.write_text(json.dumps(meta, indent=2))
        say(f"BEACHBALL-LOG staged {session_ids()} small {small_ids} into {store}/sessions")
    say(f"BEACHBALL-LOG staging took {time.monotonic() - started:.1f} s")


def read_hangs(socket_path: str, method: str | None = None) -> tuple:
    """The watchdog's stall counters and newest records: `app.hangs` (every build), else a DEV build's `debug.hangs`."""
    for name in ([method] if method else ["app.hangs", "debug.hangs"]):
        reply = rpc(socket_path, name, {"limit": 4096}, timeout=60)
        if isinstance(reply, dict) and "error" not in reply:
            return reply, name
        say(f"BEACHBALL-LOG {name}: {json.dumps(reply)[:200]}")
    return {}, method or "none"


def daemon_pids(app: str) -> list:
    """The acpmux daemon(s) this app copy started: their command line names the copy's own bundle."""
    rows = subprocess.run(["ps", "-axo", "pid=,command="], capture_output=True, text=True).stdout.splitlines()
    bundle = str(Path(app).resolve())
    pids = []
    for row in rows:
        pid, _, command = row.strip().partition(" ")
        if "acpmux" in command and " daemon" in command and (bundle in command or str(app) in command):
            pids.append(int(pid))
    return pids


def renderer_rows(app: str) -> list:
    """(pid, %cpu, rss KB) of each Chromium renderer helper of this app copy: `--type=renderer` under its bundle."""
    bundle = str(Path(app).resolve())
    rows = []
    for row in subprocess.run(["ps", "-axo", "pid=,%cpu=,rss=,command="], capture_output=True,
                              text=True).stdout.splitlines():
        parts = row.split(None, 3)
        if len(parts) == 4 and "--type=renderer" in parts[3] and (bundle in parts[3] or app in parts[3]):
            rows.append((int(parts[0]), float(parts[1]), int(parts[2])))
    return rows


class Sampler(threading.Thread):
    """ps once a second: %CPU and RSS of the app, of its daemon(s) and of each of its renderer helpers."""

    def __init__(self, app_pid: int, app: str):
        super().__init__(daemon=True)
        self.app_pid, self.app = app_pid, app
        self.rows: list = []
        self.halt = threading.Event()

    def run(self) -> None:
        while not self.halt.wait(1.0):
            daemons = daemon_pids(self.app)
            pids = [self.app_pid] + daemons
            ps = subprocess.run(["ps", "-o", "pid=,%cpu=,rss=", "-p", ",".join(map(str, pids))],
                                capture_output=True, text=True).stdout.split("\n")
            row = {"t": time.time(), "app": None, "daemon_cpu": 0.0, "daemon_rss_kb": 0}
            for line in ps:
                parts = line.split()
                if len(parts) != 3:
                    continue
                pid, cpu, rss = int(parts[0]), float(parts[1]), int(parts[2])
                if pid == self.app_pid:
                    row["app"] = (cpu, rss)
                else:
                    row["daemon_cpu"] += cpu
                    row["daemon_rss_kb"] += rss
            row["daemons"] = daemons
            row["renderers"] = renderer_rows(self.app)
            self.rows.append(row)


def summary(values: list) -> dict:
    values = sorted(v for v in values if v is not None)
    if not values:
        return {"n": 0}
    return {"n": len(values), "median": round(statistics.median(values), 1),
            "p95": round(values[min(len(values) - 1, round(0.95 * (len(values) - 1)))], 1),
            "max": round(values[-1], 1)}


def flicker_file(home: Path) -> Path | None:
    found = glob.glob(str(home / "Library" / "Application Support" / "*" / "diagnostics" / "agent-page-flicker.ndjson"))
    return Path(found[0]) if found else None


def long_frames(home: Path, since: float) -> list:
    path = flicker_file(home)
    if path is None:
        return []
    frames = []
    for line in path.read_text(errors="replace").splitlines():
        if "long-frame" not in line and "long_frame" not in line:
            continue
        try:
            record = json.loads(line)
        except ValueError:
            continue
        at = record.get("t") or record.get("at") or record.get("ts") or record.get("time")
        if isinstance(at, (int, float)) and at > 1e12:
            at = at / 1000.0
        if isinstance(at, (int, float)) and at < since:
            continue
        frames.append(record)
    return frames


def frame_ms(record: dict):
    for key in ("ms", "duration_ms", "durationMs", "frame_ms", "dt", "dur"):
        if isinstance(record.get(key), (int, float)):
            return float(record[key])
    return None


def opened_tab(opened):
    return (opened or {}).get("tab") or ((opened or {}).get("result") or {}).get("tab")


def journey(process, socket_path, env, app, run_out, report):
    home = Path(env["HOME"])
    cli = os.path.join(app, "Contents", "Resources", "bin", "cmux")
    cli_env = dict(env)
    import plistlib
    with open(Path(app) / "Contents" / "Info.plist", "rb") as handle:
        info = plistlib.load(handle)
    result["version"] = f"{info.get('CFBundleShortVersionString')} ({info.get('CFBundleVersion')})"
    say(f"BEACHBALL {LABEL} version {result['version']} {info.get('CFBundleIdentifier')}")
    stores = [str(p) for p in home.glob(".acpmux*/**/sessions") if p.is_dir()][:6]
    say(f"BEACHBALL-LOG session stores under the fresh home: {stores}")
    agent = os.path.join(HERE, "scripts", "cmux-next", "idle_cost_agent.py")
    for _ in range(6):
        added = rpc(socket_path, "action.run", {"action": "agent.harness.add", "args": {
            "id": SIM_HARNESS, "name": "Beachball bench", "command": sys.executable, "args": shlex.quote(agent),
            "protocol": "acp", "replace": "true"}, "origin": "script"}, timeout=60)
        if "timeout" not in json.dumps(added):
            break
        time.sleep(5)  # bench: the app answers "timeout" just after launch while the add goes on; try again
    say(f"BEACHBALL-LOG harness add: {json.dumps(added)[:300]}")
    sid = session_ids()[0]
    listed = subprocess.run([cli, "acp", "ls", "--json"], capture_output=True, text=True, timeout=120, env=cli_env)
    say(f"BEACHBALL-LOG daemon lists the chat: {sid in listed.stdout} (rc {listed.returncode}, "
        f"{(listed.stderr or '').strip()[:200]})")
    opened_at = time.monotonic()
    opened = rpc(socket_path, "action.run", {"action": "agent.openSessionTab", "args": {"session": sid}, "focus": True,
                                             "origin": "script"}, timeout=120)
    metric("open_tab_ms", round((time.monotonic() - opened_at) * 1000))
    say(f"BEACHBALL-LOG open tab: {json.dumps(opened)[:400]}")
    tab = opened_tab(opened)
    if tab:
        rpc(socket_path, "action.run", {"action": "tab.focus", "target": f"tab:{tab}", "focus": True}, timeout=60)
    seconds = int(float(QUIET_S) + int(KEYS) * 2 * int(GAP_MS) / 1000 + 120)
    sent = subprocess.run([cli, "acp", "send", "--no-wait", sid, f"stream: {seconds} {RATE} {CHUNK}"],
                          capture_output=True, text=True, timeout=120, env=cli_env)
    say(f"BEACHBALL-LOG stream prompt rc {sent.returncode}: {(sent.stdout + sent.stderr).strip()[:300]}")
    result["streaming"] = sent.returncode == 0
    if SMALL_SESSIONS:
        small = session_ids(SMALL_SESSIONS)[0]
        opened_at = time.monotonic()
        opened = rpc(socket_path, "action.run", {"action": "agent.openSessionTab", "args": {"session": small},
                                                 "focus": True, "origin": "script"}, timeout=120)
        metric("small_open_tab_ms", round((time.monotonic() - opened_at) * 1000))
        say(f"BEACHBALL-LOG open small tab: {json.dumps(opened)[:400]}")
        small_tab = opened_tab(opened)
        if small_tab:
            # Beside the long chat, so both pages paint while the keys go to the small one; a refusal keeps the
            # long chat a background tab in the same pane (result["small_split"] says which).
            moved = rpc(socket_path, "action.run", {"action": "tab.moveToNewSplit", "target": f"tab:{small_tab}",
                                                    "args": {"direction": "right"}, "origin": "script"}, timeout=60)
            result["small_split"] = json.dumps(moved)[:300]
            say(f"BEACHBALL-LOG small tab to a split: {result['small_split']}")
            rpc(socket_path, "action.run", {"action": "tab.focus", "target": f"tab:{small_tab}", "focus": True},
                timeout=60)
        result["typed_into"] = "small" if small_tab else "long"
    time.sleep(15)  # bench: the reply starts streaming and the opened chat settles before the window
    hangs_before, hangs_method = read_hangs(socket_path)
    say(f"BEACHBALL-LOG hangs before ({hangs_method}): {json.dumps({k: v for k, v in hangs_before.items() if k != 'records'})[:300]}")
    window_start = time.time()
    sampler = Sampler(process.pid, app)
    sampler.start()
    time.sleep(float(QUIET_S))
    keylat_env = dict(os.environ, KEYLAT_BOTTOM_PT=COMPOSER_STRIP_PT)
    keylat_json = OUT_DIR / f"{LABEL}.keylat.json"
    done = subprocess.run([KEYLAT, str(keylat_json), str(OUT_DIR / f"{LABEL}-shots"), "1", KEYS, GAP_MS,
                           f"cmux|{process.pid}|"], capture_output=True, text=True, timeout=3600, env=keylat_env)
    for line in (done.stdout + done.stderr).splitlines():
        say(f"BEACHBALL-LOG keylat: {line}")
        if line.startswith("KEYLAT cmux ") or line.startswith("KEYLAT-DEL cmux "):
            result.setdefault("keylat_lines", []).append(line)
    sampler.halt.set()
    sampler.join(5)
    window_s = time.time() - window_start
    metric("window_s", round(window_s, 1))

    hangs, _ = read_hangs(socket_path, hangs_method)
    result["hangs_method"] = hangs_method
    result["hangs_keys"] = sorted(k for k in hangs if k != "records")
    seen = max([int(r.get("sequence") or -1) for r in hangs_before.get("records") or []] or [-1])
    records = [r for r in hangs.get("records") or [] if int(r.get("sequence") or 0) > seen]
    def delta(key):
        a, b = hangs_before.get(key), hangs.get(key)
        return (float(b) - float(a)) if isinstance(a, (int, float)) and isinstance(b, (int, float)) else None
    stall_count = delta("count")
    stall_ms = delta("total_ms")
    if stall_count is None:
        stall_count, stall_ms = len(records), sum(float(r.get("duration_ms") or 0) for r in records)
    metric("main_stalls", int(stall_count))
    metric("main_stalls_per_min", round(stall_count * 60 / window_s, 1))
    for key in ("over_100ms", "over_250ms"):
        if delta(key) is not None:
            metric(f"main_stalls_{key}", int(delta(key)))
    metric("main_stall_pct", round(100 * (stall_ms or 0) / 1000 / window_s, 1))
    cpu_ms, wall_ms = delta("main_thread_cpu_ms"), delta("since_start_ms")
    if cpu_ms is not None and wall_ms:
        metric("main_busy_pct", round(100 * cpu_ms / wall_ms, 1))  # the main thread's CPU over the window's wall time
    else:
        metric("main_busy_pct", round(100 * (stall_ms or 0) / 1000 / window_s, 1))
    metric("main_stall_max_ms", round(max([float(r.get("duration_ms") or 0) for r in records] or [0])))
    result["top_stalls"] = sorted(({"ms": round(float(r.get("duration_ms") or 0)), "task": r.get("task_owner"),
                                    "kind": r.get("kind"), "frames": [str(f)[:120] for f in (r.get("frames") or [])[:8]]}
                                   for r in records), key=lambda r: -r["ms"])[:10]

    frames = long_frames(home, window_start)
    metric("long_frames_per_min", round(len(frames) * 60 / window_s, 1))
    durations = [d for d in (frame_ms(f) for f in frames) if d is not None]
    if durations:
        metric("long_frame_ms_total", round(sum(durations)))
    if durations:
        metric("long_frame_ms", f"median {summary(durations).get('median')} p95 {summary(durations).get('p95')} "
                                f"max {summary(durations).get('max')} n {len(durations)}")
    # The flicker log names no page today; a record that does (page/session/url) is counted per page.
    pages: dict = {}
    for f in frames:
        page = str(f.get("page") or f.get("session") or f.get("url") or "untagged")[:80]
        pages[page] = pages.get(page, 0) + 1
    result["long_frames_by_page"] = pages
    result["flicker_sample"] = frames[:3]

    app_cpu = [r["app"][0] for r in sampler.rows if r.get("app")]
    app_rss = [r["app"][1] / 1024 for r in sampler.rows if r.get("app")]
    daemon_cpu = [r["daemon_cpu"] for r in sampler.rows if r.get("daemons")]
    daemon_rss = [r["daemon_rss_kb"] / 1024 for r in sampler.rows if r.get("daemons")]
    sampled = [r for r in sampler.rows if "renderers" in r]
    renderer_cpu = [sum(c for _, c, _ in r["renderers"]) for r in sampled]
    renderer_top = [max([c for _, c, _ in r["renderers"]] or [0.0]) for r in sampled]
    renderer_count = [len(r["renderers"]) for r in sampled]
    per_pid: dict = {}
    for r in sampled:
        for pid, cpu, _ in r["renderers"]:
            per_pid.setdefault(pid, []).append(cpu)
    result["renderer_cpu_by_pid"] = {str(pid): summary(v) for pid, v in per_pid.items()}
    for name, values in (("app_cpu_pct", app_cpu), ("app_rss_mb", app_rss), ("daemon_cpu_pct", daemon_cpu),
                         ("daemon_rss_mb", daemon_rss), ("renderer_cpu_pct", renderer_cpu),
                         ("renderer_top_cpu_pct", renderer_top), ("renderer_count", renderer_count)):
        s = summary(values)
        metric(name, f"median {s.get('median')} p95 {s.get('p95')} max {s.get('max')} n {s['n']}")
    try:
        keylat = json.loads(keylat_json.read_text())
        result["keylat"] = keylat
    except (OSError, ValueError):
        pass
    for line in result.get("keylat_lines", []):
        words = line.split()
        name = "input_to_paint_ms" if words[0] == "KEYLAT" else "delete_to_paint_ms"
        metric(name, " ".join(words[2:]))
    if not result.get("keylat_lines"):
        metric("input_to_paint_ms", "blocked: no keylat row (see BEACHBALL-LOG keylat)")
    (OUT_DIR / f"{LABEL}.json").write_text(json.dumps(result, indent=2, default=str))
    return []


smoke.PREPARE_HOME = prepare
smoke.AFTER_RENDER = journey
source = ["--dmg", SOURCE] if SOURCE.endswith(".dmg") else ["--app", SOURCE]
sys.exit(smoke.main([*source, "--out", str(OUT_DIR / f"{LABEL}-smoke"), "--seconds", "5", "--startup-timeout", "300"]))
