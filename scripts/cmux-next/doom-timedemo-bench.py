#!/usr/bin/env python3
"""Doom timedemo: one recorded demo played as fast as each surface draws it, frames/s per surface.

Leo, 2026-12-14: "what ab doom in cmux/minecraft in cmux", and earlier "faster-than-real-time ci stuff e.g. for benches
and simulations". Doom's `-timedemo` plays a recorded demo with no frame cap and the game itself is deterministic, so
the number it prints (gametics in realtics) is a stable frames/s for whatever draws the frames. Engine: doomgeneric
(GPL-2), IWAD: Freedoom (BSD); both pinned by sha256 in doom-timedemo/build.sh, never id's commercial WADs.

Surfaces (each its own row, unit frames/s, fps = gametics * 35 / realtics, median of --runs):
  headless   doom-null: the engine with a no-op draw; the engine's own ceiling on this Mac (no cmux).
  terminal   doom-kitty in a new focused cmux NEXT terminal tab, every frame a kitty graphics image (Ghostty's kitty
             graphics protocol; libghostty has no sixel), so the row is the terminal's image path end to end.
  browser    the WASM build (emscripten) in a cmux NEXT Chromium (CEF) tab, ?timedemo=DEMO; the page reports
             window.__timedemo, read back with browser.page.eval.
  ghostty    doom-kitty in the pinned standalone Ghostty (--ghostty-app), the terminal row's reference (optional).

With --doctor S each app surface's run is measured by the RFD 0109 profiler too (`cmux app perf doctor --seconds S
--json`, docs/cmux-next/perf-loop.md): the report keeps its frames section (frame time vs the 8.33 ms 120 Hz budget)
beside the Doom number, so a slower row says whether the app's frames or the surface's path paid.

Rows (report.json `rows`; reporting only, no budget): doom.timedemo.<surface>_fps.
Prints DOOM-TIMEDEMO {"surface",...} per run and DOOM-TIMEDEMO-SUMMARY once.

  doom-timedemo-bench.py (--app "<cmux DEV tag.app>" | --installed APP | --no-app) --out DIR [--json FILE]
      [--demo demo1] [--runs 3] [--surfaces headless,terminal,browser] [--doctor 0] [--build-dir DIR]

Run on an idle CI-fleet Mac with a 120 Hz virtual display (scripts/measure/doom-timedemo.sh):
  cmux-ci run --class exclusive --measurement --label measure --script scripts/measure/doom-timedemo.sh --ref SHA \\
    --artifact artifacts/split-spring/report.json
"""

import argparse
import json
import os
import platform
import re
import shlex
import statistics
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

BUILD = os.path.join(HERE, "doom-timedemo", "build.sh")
# Doom's own end-of-timedemo line (g_game.c G_CheckDemoStatus): "timed 7117 gametics in 254 realtics (...)".
TIMED = re.compile(r"timed (\d+) gametics in (\d+) realtics")
TICRATE = 35
SURFACES = ("headless", "terminal", "browser", "ghostty")


def parse_timed(text):
    """{"gametics", "realtics", "fps"} from Doom's timedemo line in `text`, or None (pure)."""
    m = TIMED.search(text or "")
    if not m:
        return None
    gametics, realtics = int(m.group(1)), int(m.group(2))
    if realtics <= 0:
        return None
    return {"gametics": gametics, "realtics": realtics, "fps": round(gametics * TICRATE / realtics, 1)}


def median_fps(runs):
    got = [r["fps"] for r in runs if isinstance(r.get("fps"), (int, float))]
    return round(statistics.median(got), 1) if got else None


def rows_for(report):
    """The report's rows (pure): one frames/s row per surface that gave a number."""
    rows = []
    for surface in SURFACES:
        fps = (report.get(surface) or {}).get("median_fps")
        if fps is not None:
            rows.append({"name": f"doom.timedemo.{surface}_fps", "p50": fps, "p95": fps, "unit": "frames/s",
                         "budget": None, "samples": len(report[surface]["runs"])})
    return rows


def build(build_dir):
    """doom-null, doom-kitty and site/ in build_dir (doom-timedemo/build.sh; cached by its recipe hash)."""
    subprocess.run(["/bin/bash", BUILD, build_dir], check=True)
    root = os.path.realpath(os.path.join(build_dir, "current"))
    return {"root": root, "null": os.path.join(root, "bin", "doom-null"),
            "kitty": os.path.join(root, "bin", "doom-kitty"),
            "iwad": os.path.join(root, "wad", "freedoom1.wad"),
            "site": os.path.join(root, "site")}


def serve(directory):
    """A loopback HTTP server for site/ (the page fetches doom.wasm and the wad beside it; file:// fetches are
    refused), on a free port, in a thread: (server, base URL)."""
    import functools
    import http.server
    import threading
    handler = functools.partial(http.server.SimpleHTTPRequestHandler, directory=directory)
    handler.log_message = lambda *a: None
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server, f"http://127.0.0.1:{server.server_address[1]}/index.html"


def emit(surface, i, res):
    print("DOOM-TIMEDEMO " + json.dumps({"surface": surface, "run": i, **(res or {"error": "no result"})}), flush=True)


def run_headless(opts, bins):
    out = {"runs": []}
    for i in range(opts.runs):
        p = subprocess.run([bins["null"], "-iwad", bins["iwad"], "-timedemo", opts.demo, "-nosound", "-nomusic"],
                           capture_output=True, text=True, timeout=opts.timeout)
        res = parse_timed(p.stdout + p.stderr)
        emit("headless", i, res)
        if res:
            out["runs"].append(res)
    return out


def wait_file(path, timeout, alive=lambda: True):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline and alive():
        if os.path.exists(path):
            return True
        time.sleep(0.2)  # the doom tab's done-marker file is its only signal
    return os.path.exists(path)


def doctor_start(opts, app):
    """The RFD 0109 profiler over this run, or None (--doctor 0)."""
    if not opts.doctor:
        return None
    return subprocess.Popen([app.cli, "--app-socket", app.socket, "app", "perf", "doctor", "--seconds",
                             str(opts.doctor), "--json"], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)


def doctor_finish(proc):
    if proc is None:
        return None
    try:
        out, err = proc.communicate(timeout=180)
    except subprocess.TimeoutExpired:
        proc.kill()
        return {"error": "doctor timed out"}
    try:
        report = json.loads(out)
    except ValueError:
        return {"error": (err or out or "no output")[-300:]}
    return {"frames": report.get("frames"), "stalls": report.get("stalls"), "schema": report.get("schema")}


def kitty_command(bins, demo, scratch, tag):
    """The shell line a terminal runs: Doom draws into the tab; its timedemo line goes to a file, then a marker."""
    err, done = os.path.join(scratch, f"{tag}.err"), os.path.join(scratch, f"{tag}.done")
    doom = " ".join(shlex.quote(a) for a in [bins["kitty"], "-iwad", bins["iwad"], "-timedemo", demo, "-nosound",
                                              "-nomusic"])
    return f"{doom} 2>{shlex.quote(err)}; touch {shlex.quote(done)}", err, done


def run_terminal(opts, bins, app, scratch):
    out = {"runs": [], "doctor": []}
    for i in ["warmup"] + list(range(opts.runs)):
        cmd, err, done = kitty_command(bins, opts.demo, scratch, f"terminal-{i}")
        doctor = doctor_start(opts, app) if i != "warmup" else None
        reply = app.rpc("action.run", {"action": "newTab", "args": {"name": f"doom-{i}", "focus": True,
                                                                     "command": f"/bin/sh -c {shlex.quote(cmd)}"}})
        if isinstance(reply, dict) and reply.get("error"):
            out["error"] = f"newTab: {reply['error']}"
            break
        ok = wait_file(done, opts.timeout, alive=lambda: app.process.poll() is None)
        res = parse_timed(open(err).read()) if ok and os.path.exists(err) else None
        if i == "warmup":
            continue
        if doctor is not None:
            out["doctor"].append(doctor_finish(doctor))
        emit("terminal", i, res)
        if res:
            out["runs"].append(res)
    return out


def run_browser(opts, bins, app):
    out = {"runs": [], "doctor": []}
    if not os.path.isfile(os.path.join(bins["site"], "index.html")):
        out["error"] = "no site/ (no emscripten on this Mac; build.sh EMSDK_INSTALL=1 fetches it)"
        return out
    server, url = serve(bins["site"])
    url += f"?timedemo={opts.demo}"
    for i in ["warmup"] + list(range(opts.runs)):
        doctor = doctor_start(opts, app) if i != "warmup" else None
        app.rpc("action.run", {"action": "openBrowser.chromium", "args": {"url": f"{url}&run={i}"}, "focus": True},
                timeout=120)
        res, deadline = None, time.monotonic() + opts.timeout
        while time.monotonic() < deadline and app.process.poll() is None:
            reply = app.rpc("browser.page.eval", {"script": "JSON.stringify(window.__timedemo || null)"}, timeout=20)
            value = reply.get("value") if isinstance(reply, dict) else None
            if isinstance(value, str) and value != "null":
                got = json.loads(value)
                if got.get("realtics"):
                    res = {"gametics": got["gametics"], "realtics": got["realtics"],
                           "fps": round(got["gametics"] * TICRATE / got["realtics"], 1)}
                    break
            time.sleep(0.5)  # the page's window.__timedemo is its only signal
        if i == "warmup":
            continue
        if doctor is not None:
            out["doctor"].append(doctor_finish(doctor))
        emit("browser", i, res)
        if res:
            out["runs"].append(res)
    server.shutdown()
    return out


def run_ghostty(opts, bins, scratch):
    out = {"runs": []}
    for i in range(opts.runs):
        cmd, err, done = kitty_command(bins, opts.demo, scratch, f"ghostty-{i}")
        p = subprocess.Popen(["open", "-n", "-W", opts.ghostty_app, "--args", "--config-default-files=false",
                              "--quit-after-last-window-closed=true", "-e", "/bin/sh", "-c", cmd])
        ok = wait_file(done, opts.timeout)
        res = parse_timed(open(err).read()) if ok and os.path.exists(err) else None
        p.wait(timeout=30)
        emit("ghostty", i, res)
        if res:
            out["runs"].append(res)
    return out


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    which = parser.add_mutually_exclusive_group(required=True)
    which.add_argument("--app", help="a tagged `cmux DEV <tag>.app` build (split-spring.sh)")
    which.add_argument("--installed", metavar="APP", help="an installed app (the NIGHTLY), run as its side copy")
    which.add_argument("--no-app", action="store_true", help="headless (and ghostty) only")
    parser.add_argument("--out", required=True)
    parser.add_argument("--json")
    parser.add_argument("--tag")  # split-spring-terminal.py passes it
    parser.add_argument("--demo", default="demo1")
    parser.add_argument("--runs", type=int, default=3)
    parser.add_argument("--timeout", type=float, default=300)
    parser.add_argument("--surfaces", default="headless,terminal,browser")
    parser.add_argument("--doctor", type=int, default=0, metavar="S",
                        help="run `cmux app perf doctor --seconds S` over each app surface's run (RFD 0109)")
    parser.add_argument("--ghostty-app", help="a standalone Ghostty.app: adds the ghostty surface")
    parser.add_argument("--build-dir", default=os.path.join(os.environ.get("CI_SHARED_CACHE_DIR")
                                                            or os.path.expanduser("~/.cache"), "doom-timedemo"))
    opts = parser.parse_args(argv)
    surfaces = [s for s in opts.surfaces.split(",") if s]
    if opts.ghostty_app and "ghostty" not in surfaces:
        surfaces.append("ghostty")
    if opts.no_app:
        surfaces = [s for s in surfaces if s in ("headless", "ghostty")]
    os.makedirs(opts.out, exist_ok=True)
    bins = build(opts.build_dir)
    report = {"suite": "doom-timedemo", "demo": opts.demo, "runs_per_surface": opts.runs, "host": platform.node(),
              "app": opts.installed or opts.app, "surfaces": surfaces}
    scratch = tempfile.mkdtemp(prefix="doom.", dir="/private/tmp" if os.path.isdir("/private/tmp") else None)
    if "headless" in surfaces:
        report["headless"] = run_headless(opts, bins)
    app = None
    try:
        if any(s in surfaces for s in ("terminal", "browser")):
            if opts.installed:
                from bench_launch import SideApp
                app = SideApp(opts.installed)
            else:
                from bench_launch import BenchApp
                app = BenchApp(opts.app, out=os.path.join(opts.out, "next"))
            app.launch()
            if "terminal" in surfaces:
                report["terminal"] = run_terminal(opts, bins, app, scratch)
            if "browser" in surfaces:
                report["browser"] = run_browser(opts, bins, app)
    finally:
        if app is not None:
            app.stop()
    if "ghostty" in surfaces:
        report["ghostty"] = run_ghostty(opts, bins, scratch)
    for s in surfaces:
        if s in report:
            report[s]["median_fps"] = median_fps(report[s]["runs"])
    report["rows"] = rows_for(report)
    missing = [s for s in surfaces if (report.get(s) or {}).get("median_fps") is None]
    if missing:
        report["missing"] = [{"name": f"doom.timedemo.{s}_fps", "reason": (report.get(s) or {}).get("error")
                              or "no timedemo result"} for s in missing]
    print("DOOM-TIMEDEMO-SUMMARY " + json.dumps({"host": report["host"], "demo": opts.demo,
                                                  "fps": {s: (report.get(s) or {}).get("median_fps")
                                                          for s in surfaces}}), flush=True)
    path = opts.json or os.path.join(opts.out, "report.json")
    with open(path, "w") as f:
        json.dump(report, f, indent=1)
    return 0 if not missing else 1


if __name__ == "__main__":
    sys.exit(main())
