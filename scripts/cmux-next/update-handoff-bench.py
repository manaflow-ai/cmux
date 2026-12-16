#!/usr/bin/env python3
"""Restart to Update, measured from the window list: how long the screen holds no cmux window, and how long until the
relaunched app's first window is on screen (RFD 0082 path 1, the make-before-break hand-off, against the plain quit and
relaunch).

Each round launches a tagged DEV app fresh (BenchApp), lets its launch window settle, then runs the update relaunch
(`debug.updater simulateRelaunch`: UpdaterService.simulateUpdateRelaunch, the path Restart to Update and
`cmux app relaunch` take into an installed build) while window-sampler.swift reads the on-screen window list about
every 16 ms. `--arm plain` launches with CMUX_NEXT_UPDATE_HANDOFF=0 (today's quit then relaunch), `--arm handoff`
without it, `--arm handoff-early` with CMUX_NEXT_UPDATE_HANDOFF_PICTURES=0 (the hand-off opening the installed build
before the pages' pictures are saved, as it did first).

  python3 scripts/cmux-next/update-handoff-bench.py --app "cmux DEV <tag>.app" --arm handoff [--rounds 5] [--out DIR] [--shots]

Per round, from the relaunch request (t0):
  first_new_window_ms  the relaunched app's first window on screen
  no_window_ms         total time no window of the app (either copy) is on screen, up to 2 s after the new one's first
  longest_gap_ms       the longest such interval
  old_exit_ms          the old copy's exit
  blank_pane_ms        (`--shots`) how long the window's page area shows an empty pane: one even color over the page
                       area right of the sidebar, below the tab strip (``blank_pane``), from the round's video
Writes DIR/report.json and prints UPDATE-HANDOFF {json} (the medians, and per arm the rounds with a blank pane).
`--shots` records every round as a video into DIR/shots-<arm>-<n>/ through CuaDriver: a fleet step's own
screencapture holds no Screen Recording grant, so its pictures show only the desktop (tab_switch_capture.py). A Mac
where CuaDriver cannot record prints `SHOTS-CANNOT reason` and the round still measures; one without ffprobe reads
the luma from AVFoundation (blank-frames.swift) instead. Every round first brings its scene to the front, odd rounds
a workspace with a page tab (a browser pane; a profile with none gets one first: seed_browser), even rounds Home, records it as `scene`, and the medians count blank
rounds per scene (`browser_*`, `home_*`). Each round also keeps
the relaunched copy's launch marks (`debug.timings`), so a blank pane names what drew late.
"""
import argparse, json, os, signal, statistics, subprocess, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from bench_launch import BenchApp, bundle_executable  # noqa: E402  the one launch path

KEYS = ["first_new_window_ms", "no_window_ms", "longest_gap_ms", "old_exit_ms", "blank_pane_ms"]
# The page area of a 1024x768 bench display's one window, as fractions of the frame: right of the sidebar, below the tab
# strip and the notification banners' row, above the window's bottom edge.
PAGE_AREA = (0.235, 0.195, 0.975, 0.9)
# An empty pane is one even color there: the darkest and lightest pixels within this much (a page, a desktop, a
# composer each span over 100).
BLANK_SPREAD = 40
# The new copy's launch marks for each hand-off event the summary counts by round (UpdateHandoffArrival,
# BrowserHandoffStill): shown at the wait's cap, a still of the wrong size or scale, no saved still, the still's backstop.
HANDOFF_EVENT_MARKS = {"shown_timeout": "handoff.shown_timeout", "still_mismatch": "handoff.still_mismatch",
                       "no_still": "handoff.no_still", "still_backstop": "handoff.still_backstop"}
FFPROBE = next((p for p in ("/opt/homebrew/bin/ffprobe", "/usr/local/bin/ffprobe", "/usr/bin/ffprobe") if os.path.exists(p)), None)


def blank_pane(video):
    """Milliseconds of `video` whose page area is one even color (``PAGE_AREA``, ``BLANK_SPREAD``), and the spans; None
    without ffprobe or a readable video. The recording keeps a frame only when the screen changed, so each frame counts
    until the next one."""
    if not os.path.exists(video):
        return None
    x, y, x2, y2 = PAGE_AREA
    if FFPROBE:
        crop = f"crop=iw*{x2 - x}:ih*{y2 - y}:iw*{x}:ih*{y}"
        out = subprocess.run([FFPROBE, "-v", "error", "-f", "lavfi", f"movie={video},{crop},signalstats", "-show_entries",
                              "frame=pts_time:frame_tags=lavfi.signalstats.YMIN,lavfi.signalstats.YMAX", "-of", "csv=p=0"],
                             capture_output=True, text=True)
    else:  # a fleet Mac has no ffprobe: the same numbers from AVFoundation (blank-frames.swift)
        out = subprocess.run([blank_frames(), video, *map(str, PAGE_AREA)], capture_output=True, text=True)
    frames = []
    for line in out.stdout.splitlines():
        parts = line.split(",")
        if len(parts) == 3:
            frames.append((float(parts[0]), int(parts[2]) - int(parts[1]) < BLANK_SPREAD))
    if out.returncode != 0 or not frames:
        return None
    spans, start = [], None
    for (t, blank), (t_next, _) in zip(frames, frames[1:] + [(frames[-1][0], False)]):
        if blank and start is None:
            start = t
        if start is not None and not blank:
            spans.append((start, t))
            start = None
    if start is not None:
        spans.append((start, frames[-1][0]))
    return {"ms": round(sum(b - a for a, b in spans) * 1000), "spans_s": [[round(a, 3), round(b, 3)] for a, b in spans]}


def blank_frames():
    """blank-frames.swift built once next to this script's run (its luma per frame, for blank_pane)."""
    binary = os.path.join(os.environ.get("TMPDIR", "/tmp"), "update-handoff-blank-frames")
    if not os.path.exists(binary):
        subprocess.run(["swiftc", "-O", "-o", binary, os.path.join(HERE, "blank-frames.swift")], check=True)
    return binary


def show_scene(bench, want):
    """A fresh profile opens on Home or on workspace-1 (its New Tab, a Chromium page) by chance: each round brings
    the scene it measures to the front, `browser` (workspace-1's New Tab) or `home` (Home's Chief page). The scene
    the round had, from `debug.focus`."""
    # The app socket has no `workspace.list`: `snapshot.get` publishes the window's workspaces (ControlTopology+JSON:
    # `id` the public id action targets take, `key` the durable key debug.focus reports, screens, panes, tabs).
    # Its answer nests them under topology (drag-lag.py reads it the same way).
    def read_rows():
        snap = bench.rpc("snapshot.get", timeout=10) or {}
        return [w for w in ((snap.get("topology") or snap).get("workspaces") or []) if isinstance(w, dict)]
    rows = read_rows()
    def tabs(w):
        return [t for s in w.get("screens") or [] for p in s.get("panes") or [] for t in p.get("tabs") or [] if isinstance(t, dict)]
    def label(w):
        return str(w.get("title") or w.get("name") or "")
    # Home draws as its page, never as panes; a browser scene is a workspace with a non-terminal tab (New Tab's page).
    is_home = lambda w: w.get("kind") == "home" or label(w).lower() in ("home", "chief") or not tabs(w)
    is_browser = lambda w: not is_home(w) and any(t.get("kind") != "terminal" for t in tabs(w))
    target = next((w for w in rows if (is_home(w) if want == "home" else is_browser(w))), None)
    seeded = None
    if want == "browser" and not target:
        seeded = seed_browser(bench)
        deadline = time.time() + 15
        while not target and time.time() < deadline:
            time.sleep(0.5)
            rows = read_rows()
            target = next((w for w in rows if is_browser(w)), None)
    candidates = [{"id": w.get("id"), "key": w.get("key"), "label": label(w), "tabs": [t.get("kind") for t in tabs(w)]} for w in rows]
    if want == "home":
        # Home is the sidebar's Home item (`home.show`), as a person reaches it: `workspace.select` on its row leaves
        # the restored workspace (a browser round's workspace-1) in front.
        try:
            bench.rpc("action.run", {"action": "home.show", "origin": "script", "focus": True, "args": {}}, timeout=30)
        except Exception as error:  # noqa: BLE001 - the round still records what was in front
            print(f"SCENE-HOME-SHOW-FAILED {error}", flush=True)
    elif target and target.get("id"):
        bench.rpc("action.run", {"action": "workspace.select", "origin": "script", "focus": True,
                                 "target": f"workspace:{target['id']}", "args": {}}, timeout=30)
    # The browser scene's page tab in front: workspace-1 also holds a terminal tab, whose bare prompt reads as blank.
    page_tab = next((t for t in tabs(target) if t.get("kind") != "terminal"), None) if target and want == "browser" else None
    if page_tab and page_tab.get("id"):
        bench.rpc("action.run", {"action": "tab.focus", "origin": "script", "focus": True,
                                 "target": f"tab:{page_tab['id']}", "args": {}}, timeout=30)
    deadline = time.time() + 10
    while True:
        windows = (bench.rpc("debug.focus", timeout=10) or {}).get("windows") or []
        front = next((w.get("workspace") for w in windows if w.get("is_key")), None) or (windows[0].get("workspace") if windows else None)
        if not target or front in (target.get("id"), target.get("key")) or time.time() > deadline:
            break
        time.sleep(0.2)
    time.sleep(1.5)  # the page paints and its picture saver has a frame
    # The tab in front, as the topology reports focus, so a round can be read against what it showed.
    snap = bench.rpc("snapshot.get", timeout=10) or {}
    focus_tab = ((snap.get("topology") or snap).get("focus") or {}).get("tab")
    front_tab = next(({"id": t.get("id"), "kind": t.get("kind")} for w in read_rows() for t in tabs(w) if t.get("id") == focus_tab), focus_tab)
    shown = bool(target) and front in (target.get("id"), target.get("key"))
    if want == "browser" and isinstance(front_tab, dict) and front_tab.get("kind") == "terminal":
        shown = False  # the page tab never came to the front: not a browser round
    return {"want": want, "workspace": front, "shown": shown, "browser": shown and want == "browser",
            "title": label(target) if target else None, "seeded": seeded, "front_tab": front_tab, "candidates": candidates[:8]}


# A page with text and color, so its pane is never one even color (blank_pane) once drawn.
SEED_PAGE = """<!doctype html><html><body style="margin:0;font:28px -apple-system;background:#f4f1ea;color:#222">
<div style="background:#2d6cdf;color:#fff;padding:40px">Browser scene</div>
<p style="padding:24px">A New Tab stand-in: text, a colored band and a box, so a drawn page is never one even color.</p>
<div style="margin:24px;height:180px;background:linear-gradient(90deg,#e24,#fc3,#3b8)"></div></body></html>"""


def seed_browser(bench):
    """A profile with no browser workspace (a fresh one often opens on Home with nothing else): New Workspace, then a
    Chromium page in it, so the odd rounds really measure a browser pane. What each step answered."""
    import tempfile
    page = os.path.join(tempfile.gettempdir(), "update-handoff-seed.html")
    with open(page, "w") as f:
        f.write(SEED_PAGE)
    made = bench.rpc("action.run", {"action": "newTab", "origin": "script", "focus": True}, timeout=60)
    time.sleep(1)
    opened = bench.rpc("action.run", {"action": "openBrowser.chromium", "origin": "script", "focus": True,
                                      "args": {"url": "file://" + page}}, timeout=120)
    trim = lambda a: a if not isinstance(a, dict) else {k: a[k] for k in list(a)[:4]}
    return {"newTab": trim(made), "openBrowser": trim(opened)}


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
    env = {"plain": {"CMUX_NEXT_UPDATE_HANDOFF": "0"}, "handoff-early": {"CMUX_NEXT_UPDATE_HANDOFF_PICTURES": "0"}}.get(arm, {})
    bench = BenchApp(app, out=os.path.join(out, f"{arm}-{n}"), env=env, launch="launchservices", teardown=False)
    bench.launch()
    time.sleep(3)  # the launch settles: restore, pages
    scene = show_scene(bench, "browser" if n % 2 else "home")  # odd rounds a browser pane, even rounds Home
    print(f"SCENE {arm} {n} {json.dumps(scene)}", flush=True)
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
    blank = blank_pane(os.path.join(out, f"shots-{arm}-{n}", "recording.mp4")) if recorder else None
    result["blank_pane_ms"] = blank["ms"] if blank else None
    # The relaunched copy owns the tag's socket now: its launch marks, from the relaunch request.
    timings = bench.rpc("debug.timings", timeout=10)
    if isinstance(timings, dict) and isinstance(timings.get("launch_ms_since_process_start"), dict):
        zero = (timings.get("process_start_epoch_ms") or 0) / 1000 - t0
        result["new_copy_marks_ms"] = {k: round(v + zero * 1000) for k, v in timings["launch_ms_since_process_start"].items()}
    result.update({"scene": scene, "round": n, "arm": arm, "answer": answer, "samples": samples, "t0": t0, "old_pid": old_pid, "blank": blank})
    print(f"round {n} {arm}: " + " ".join(f"{k}={result[k]}" for k in KEYS), flush=True)
    end_all(executable)
    return result


def reread_blank(folder):
    """`--blank DIR`: blank_pane for every round video under DIR (a Mac whose run had no ffprobe)."""
    for name in sorted(os.listdir(folder)):
        video = os.path.join(folder, name, "recording.mp4")
        if name.startswith("shots-") and os.path.exists(video):
            print(name, json.dumps(blank_pane(video)), flush=True)


def main():
    if sys.argv[1:2] == ["--blank"]:
        return reread_blank(sys.argv[2])
    parser = argparse.ArgumentParser()
    parser.add_argument("--app", required=True)
    parser.add_argument("--arm", choices=["plain", "handoff", "handoff-early"], action="append")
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
            rounds.append(one_round(args.app, arm, n, args.out, sampler, args.shots, args.seconds))
    medians = {}
    for arm in arms:
        mine = [r for r in rounds if r["arm"] == arm]
        medians[arm] = {k: (statistics.median(v) if (v := [r[k] for r in mine if r[k] is not None]) else None) for k in KEYS}
        medians[arm]["rounds"] = len(mine)
        medians[arm]["rounds_with_gap"] = sum(1 for r in mine if (r["no_window_ms"] or 0) > 0)
        # A round with no reading is unmeasured, never "not blank": null unless every round was read.
        read = [r["blank_pane_ms"] for r in mine if r["blank_pane_ms"] is not None]
        medians[arm]["rounds_blank_measured"] = len(read)
        medians[arm]["rounds_with_blank_pane"] = sum(1 for v in read if v > 0) if len(read) == len(mine) else None
        medians[arm]["blank_pane_ms_median_when_blank"] = statistics.median([v for v in read if v > 0]) if any(v > 0 for v in read) else 0
        # The new copy's hand-off events (UpdateHandoffArrival.onLaunchMark): null unless every round's marks were read.
        marked = [r for r in mine if isinstance(r.get("new_copy_marks_ms"), dict)]
        medians[arm]["rounds_marks_read"] = len(marked)
        for key, mark in HANDOFF_EVENT_MARKS.items():
            hit = [r["round"] for r in marked if mark in r["new_copy_marks_ms"]]
            medians[arm][f"rounds_with_{key}"] = len(hit) if len(marked) == len(mine) else None
            medians[arm][f"rounds_with_{key}_list"] = hit
        medians[arm]["rounds_browser_in_front"] = sum(1 for r in mine if (r.get("scene") or {}).get("browser"))
        # Per scene, counting only the rounds whose scene was in front.
        for want in ("browser", "home"):
            pinned = [r for r in mine if (r.get("scene") or {}).get("want") == want and (r.get("scene") or {}).get("shown")]
            read = [r["blank_pane_ms"] for r in pinned if r["blank_pane_ms"] is not None]
            medians[arm][f"{want}_rounds"] = len(pinned)
            medians[arm][f"{want}_rounds_with_blank_pane"] = sum(1 for v in read if v > 0) if len(read) == len(pinned) else None
            medians[arm][f"{want}_blank_pane_ms_median_when_blank"] = statistics.median([v for v in read if v > 0]) if any(v > 0 for v in read) else 0
    with open(os.path.join(args.out, "report.json"), "w") as f:
        json.dump({"medians": medians, "rounds": rounds}, f, indent=1)
    print("UPDATE-HANDOFF " + json.dumps(medians), flush=True)


if __name__ == "__main__":
    main()
