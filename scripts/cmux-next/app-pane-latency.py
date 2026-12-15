#!/usr/bin/env python3
"""App pane latency: how long a frame and a key take to reach the glass in a cmux app pane, per presenter.

Leo, 2026-12-15: "i think we should still pursue this. just because. i was saying [since] it doesnt hit users, we can
just zoom on the r&d :)". The app pane shows another app's window live in a cmux pane; three tracks try to make it as
fast as the app's own window (option 1: present on the display link, input straight to the app; option 2:
CALayerHost; option 3: a GPU surface handed to the app). This is the one harness all three measure with.

Parts (--parts, both by default):
  present   The pane's viewer alone, no Screen Recording needed: a 120 fps test movie replayed through a Screen
            Sharing pane's decoder and presenter (`mac_screen.replay`, its `presenter` argument), each presenter
            in turn, read back from `mac_screen.state`: `glass_ms` (decoded to on the glass, the drawable's own
            presented time), `present_ms`, `frame_interval_ms` and frames macOS never showed. Rows:
            app_pane.present.<presenter>.glass_ms (p50, p95).
  keypress  Key press to a changed pixel, end to end, with Doom as the app (doom-timedemo/build.sh's Doom.app run
            with -latencyprobe: every key flips its window black/white from the key event itself, so Doom's 35 Hz
            tics are not in the number). keyprobe.swift captures a window at the display's rate, posts a key, and
            times each press to the first composited frame whose changed region crossed halfway (frame display
            time minus post time, one mach clock). Surfaces:
              bare        Doom's own window, the key posted to Doom: the floor (capture and compositor included).
              pane        cmux's window with an app pane on Doom, the key posted at the HID level to cmux (front),
                          which forwards it to Doom: what a person feels.
              pane_direct cmux's window, the key posted straight to Doom's pid: the frame path alone, so
                          pane - pane_direct is the input path's share.
            Each presenter runs in its own app launch (CMUX_APP_PANE_PRESENTER). Rows:
            app_pane.keypress.<surface>[.<presenter>]_ms (p50, p95). It needs Screen Recording and Accessibility
            (or Post Event) for this process and the app; where they are missing the part reports `missing` with
            the reason instead of a number.
  --record films each pane run at 120 Hz: the app's own recorder (`debug.motion`, no Screen Recording) for
  `present` and for the pane's `keypress` run.

  app-pane-latency.py --app "<cmux DEV tag.app>" --out DIR [--json FILE] [--parts present,keypress]
      [--presenters metal,displayLinked] [--runs 3] [--presses 60] [--record] [--marker]

On a CI-fleet Mac with a 120 Hz virtual display (scripts/measure/app-pane-latency.sh):
  cmux-ci run --class exclusive --measurement --label measure --script scripts/measure/app-pane-latency.sh \\
    --ref SHA --artifact artifacts/split-spring/report.json
"""

import argparse
import json
import os
import platform
import statistics
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

PROBE_SRC = os.path.join(HERE, "app-pane-latency", "keyprobe.swift")
MOVIE_SRC = os.path.join(HERE, "..", "measure", "screen-share-test-movie.swift")
DOOM_BUILD = os.path.join(HERE, "doom-timedemo", "build.sh")
PRESENTERS = ("metal", "displayLinked")
MOVIE = {"width": 1920, "height": 1080, "fps": 120, "seconds": 6}


def log(text):
    print(f"APP-PANE-LATENCY {text}", flush=True)


def merge_runs(runs, key):
    """The runs' `key` summaries ({count, p50, p95, max} from mac_screen.state) as one: the median p50 and p95 of
    the runs that gave one (pure)."""
    got = [r[key] for r in runs if isinstance(r.get(key), dict) and r[key].get("p50") is not None]
    if not got:
        return None
    return {"runs": len(got), "p50": round(statistics.median(g["p50"] for g in got), 2),
            "p95": round(statistics.median(g["p95"] for g in got), 2),
            "count": sum(int(g.get("count") or 0) for g in got)}


def rows_for(report):
    """report.json `rows` (pure): one row per measured number, reporting only (no budget)."""
    rows = []
    for presenter, part in sorted((report.get("present") or {}).get("presenters", {}).items()):
        glass = part.get("glass_ms")
        if glass:
            rows.append({"name": f"app_pane.present.{presenter}.glass_ms", "p50": glass["p50"], "p95": glass["p95"],
                         "unit": "ms", "budget": None, "samples": glass["count"]})
    for name, res in sorted((report.get("keypress") or {}).get("surfaces", {}).items()):
        if isinstance(res, dict) and res.get("p50_ms") is not None:
            rows.append({"name": f"app_pane.keypress.{name}_ms", "p50": res["p50_ms"], "p95": res["p95_ms"],
                         "unit": "ms", "budget": None, "samples": res.get("count")})
    return rows


def state_row(state, tab):
    """The `mac_screen.state` row of `tab` (its key or store id), or None (pure)."""
    for row in (state or {}).get("tabs") or []:
        if isinstance(row, dict) and tab in (row.get("tab"), row.get("store_tab")):
            return row
    return None


def compile_swift(src, out):
    done = subprocess.run(["xcrun", "swiftc", "-O", src, "-o", out], capture_output=True, text=True, timeout=600)
    if done.returncode != 0:
        raise RuntimeError(f"swiftc {os.path.basename(src)}: {(done.stderr or done.stdout)[-600:]}")
    return out


def make_movie(scratch):
    tool = compile_swift(MOVIE_SRC, os.path.join(scratch, "screen-share-test-movie"))
    out = os.path.join(scratch, "app-pane-120fps.mp4")
    m = MOVIE
    subprocess.run([tool, out, str(m["width"]), str(m["height"]), str(m["fps"]), str(m["seconds"])], check=True,
                   capture_output=True, timeout=300)
    return out


def cli(app, *argv, timeout=60):
    return subprocess.run([app.cli, "--app-socket", app.socket, *argv], capture_output=True, text=True,
                          timeout=timeout)


def new_mac_screen_tab(app):
    done = cli(app, "tab", "new-mac-screen", "--json")
    try:
        tab = json.loads(done.stdout or "{}").get("tab")
    except ValueError:
        tab = None
    return str(tab) if tab else None


def film_start(app, path, seconds):
    started = app.rpc("debug.motion", {"action": "record_start", "path": path, "seconds": seconds, "mbps": 24})
    return isinstance(started, dict) and not started.get("error")


def film_stop(app):
    app.rpc("debug.motion", {"action": "record_stop"})
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        if (app.rpc("debug.motion", {"action": "record_read"}) or {}).get("written"):
            return True
        time.sleep(0.2)  # the recorder's `written` flag is its only signal
    return False


def run_present(opts, app, scratch):
    """Each presenter's replay runs: the movie through a new Screen Sharing tab, read once 100+ frames are on glass."""
    out = {"movie": dict(MOVIE), "presenters": {}}
    movie = make_movie(scratch)
    for presenter in opts.presenters:
        runs = []
        for i in range(opts.runs):
            tab = new_mac_screen_tab(app)
            film = os.path.join(opts.out, "films", f"present-{presenter}-{i}.mov") if opts.record and i == 0 else None
            if film:
                os.makedirs(os.path.dirname(film), exist_ok=True)
                film = film if film_start(app, film, MOVIE["seconds"] + 20) else None
            answer = app.rpc("mac_screen.replay", {"path": movie, "presenter": presenter, "loops": 1,
                                                   **({"tab": tab} if tab else {})}, timeout=120)
            if not isinstance(answer, dict) or answer.get("error"):
                runs.append({"error": f"mac_screen.replay: {answer}"})
                continue
            key = answer.get("tab")
            row, deadline = None, time.monotonic() + MOVIE["seconds"] + 30
            while time.monotonic() < deadline:
                row = state_row(app.rpc("mac_screen.state", {}), key)
                glass = (row or {}).get("glass_ms") or {}
                if (glass.get("count") or 0) >= 100 and (row.get("frames_decoded") or 0) >= MOVIE["fps"] * MOVIE["seconds"] - 5:
                    break
                time.sleep(0.25)  # mac_screen.state is the pane's only report
            if film:
                film_stop(app)
            got = {k: (row or {}).get(k) for k in ("glass_ms", "present_ms", "frame_interval_ms", "decode_present_ms",
                                                    "unpresented_frames", "misordered_frames", "frames_decoded", "fps")}
            got.update({"run": i, "presenter_answered": answer.get("presenter"), "film": film})
            log(f"present {presenter} run {i}: " + json.dumps(got))
            runs.append(got)
        out["presenters"][presenter] = {"runs": runs, "glass_ms": merge_runs(runs, "glass_ms"),
                                        "present_ms": merge_runs(runs, "present_ms"),
                                        "frame_interval_ms": merge_runs(runs, "frame_interval_ms")}
    return out


def build_doom(build_dir):
    subprocess.run(["/bin/bash", DOOM_BUILD, build_dir], check=True, capture_output=True, timeout=1800)
    root = os.path.realpath(os.path.join(build_dir, "current"))
    return {"app": os.path.join(root, "Doom.app"), "iwad": os.path.join(root, "wad", "freedoom1.wad")}


def start_doom(doom, marker=False):
    exe = os.path.join(doom["app"], "Contents", "MacOS", "doom-window")
    # --marker: the game keeps drawing and F13 flips #84516's 32x32 marker; else -latencyprobe flips the window.
    probe = [] if marker else ["-latencyprobe"]
    proc = subprocess.Popen([exe, "-iwad", doom["iwad"], *probe, "-nosound", "-nomusic", "-scale", "2"],
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    time.sleep(2.0)  # sleep-ok: the window's first composite; keyprobe waits for its first frame anyway
    return proc


def keyprobe(probe, argv, timeout=300):
    done = subprocess.run([probe, *argv], capture_output=True, text=True, timeout=timeout)
    try:
        return json.loads(done.stdout.strip().splitlines()[-1])
    except (ValueError, IndexError):
        return {"error": "keyprobe", "detail": (done.stderr or done.stdout)[-400:], "exit": done.returncode}


def activate(app):
    """Brings the app front (LaunchServices; no Automation grant), so HID-level keys reach it."""
    subprocess.run(["open", "-a", app.app], capture_output=True, timeout=20)


def run_keypress(opts, scratch, launch_app):
    out = {"surfaces": {}, "presenters": list(opts.presenters)}
    probe = compile_swift(PROBE_SRC, os.path.join(scratch, "keyprobe"))
    doom = build_doom(opts.build_dir)
    doom_proc = start_doom(doom, marker=opts.marker)
    mark = ["--marker"] if opts.marker else []
    try:
        films = os.path.join(opts.out, "films")
        os.makedirs(films, exist_ok=True)
        bare = keyprobe(probe, ["--capture-pid", str(doom_proc.pid), "--post-pid", str(doom_proc.pid),
                                "--count", str(opts.presses), *mark])
        log("keypress bare: " + json.dumps(bare))
        out["surfaces"]["bare"] = bare
        if bare.get("error") in ("screen_recording", "post_event"):
            out["error"] = f"{bare['error']}: {bare.get('detail')}"
            return out
        for presenter in opts.presenters:
            app = launch_app({"CMUX_APP_PANE_PRESENTER": presenter})
            try:
                opened = app.rpc("action.run", {"action": "appPane.open", "args": {"app": "Doom"}, "focus": True},
                                 timeout=60)
                log(f"appPane.open ({presenter}): {opened}")
                time.sleep(3.0)  # sleep-ok: the loopback session's connect and first frame; keyprobe calibrates after
                pid = app.process.pid
                activate(app)
                # The film is the app's own recorder, as for `present`: keyprobe's SCRecordingOutput shows a
                # menu bar item from a ScreenCaptureKit queue, and AppKit raises there (macOS 27.2).
                film = os.path.join(films, f"keypress-pane-{presenter}.mov") if opts.record else None
                film = film if film and film_start(app, film, opts.presses + 30) else None
                pane = keyprobe(probe, ["--capture-pid", str(pid), "--post-hid", "--click-center",
                                        "--count", str(opts.presses), *mark])
                if film:
                    film_stop(app)
                pane["film"] = film
                log(f"keypress pane {presenter}: " + json.dumps(pane))
                out["surfaces"][f"pane.{presenter}"] = pane
                direct = keyprobe(probe, ["--capture-pid", str(pid), "--post-pid", str(doom_proc.pid),
                                          "--count", str(opts.presses), *mark])
                log(f"keypress pane_direct {presenter}: " + json.dumps(direct))
                out["surfaces"][f"pane_direct.{presenter}"] = direct
            finally:
                app.stop()
    finally:
        doom_proc.terminate()
    return out


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--app", required=True, help="a tagged `cmux DEV <tag>.app` build (split-spring.sh)")
    parser.add_argument("--out", required=True)
    parser.add_argument("--json")
    parser.add_argument("--tag")  # split-spring-terminal.py passes it
    parser.add_argument("--parts", default="present,keypress")
    parser.add_argument("--presenters", default=",".join(PRESENTERS))
    parser.add_argument("--runs", type=int, default=3)
    parser.add_argument("--presses", type=int, default=60)
    parser.add_argument("--record", action="store_true", help="film each pane run at 120 Hz")
    parser.add_argument("--marker", action="store_true",
                        help="time F13 flipping the 32x32 marker of #84516's Doom probe, with the game still drawing")
    parser.add_argument("--build-dir", default=os.path.join(os.environ.get("CI_SHARED_CACHE_DIR")
                                                            or os.path.expanduser("~/.cache"), "doom-timedemo"))
    opts = parser.parse_args(argv)
    opts.presenters = [p for p in opts.presenters.split(",") if p]
    parts = [p for p in opts.parts.split(",") if p]
    os.makedirs(opts.out, exist_ok=True)
    scratch = tempfile.mkdtemp(prefix="app-pane-latency.", dir="/private/tmp" if os.path.isdir("/private/tmp") else None)
    report = {"suite": "app-pane-latency", "host": platform.node(), "app": opts.app, "parts": parts,
              "presenters": opts.presenters}
    from bench_launch import BenchApp

    def launch_app(env=None):
        app = BenchApp(opts.app, out=os.path.join(opts.out, "next"), env=env or {})
        app.launch()
        return app

    if "present" in parts:
        app = launch_app()
        try:
            report["present"] = run_present(opts, app, scratch)
        except Exception as error:  # the part's own failure is its row's reason, the other part still runs
            report["present"] = {"error": f"{type(error).__name__}: {error}"}
        finally:
            app.stop()
    if "keypress" in parts:
        try:
            report["keypress"] = run_keypress(opts, scratch, launch_app)
        except Exception as error:
            report["keypress"] = {"error": f"{type(error).__name__}: {error}"}
    report["rows"] = rows_for(report)
    missing = []
    for part in parts:
        if (report.get(part) or {}).get("error"):
            missing.append({"name": f"app_pane.{part}", "reason": report[part]["error"]})
    if missing:
        report["missing"] = missing
    log("SUMMARY " + json.dumps({"host": report["host"], "rows": report["rows"], "missing": missing}))
    with open(opts.json or os.path.join(opts.out, "report.json"), "w") as f:
        json.dump(report, f, indent=1)
    return 0 if report["rows"] else 1


if __name__ == "__main__":
    sys.exit(main())
