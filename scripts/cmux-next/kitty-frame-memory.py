#!/usr/bin/env python3
"""Kitty graphics frames in a cmux NEXT terminal: memory per process over the frames, and frames/s.

Leo, 2026-12-15: "ok well we're not paused anymore! let's go!" (after the Doom bench, cmux#83876, whose terminal row
drew 29-39 frames/s and whose step was killed at 15.0 GB). A game or a video drawn through Kitty graphics must hold
flat memory: one image id replaced each frame (or new ids with the old ones deleted) never grows past the terminal's
image quota.

The tagged app (--app) launches once (bench_launch.BenchApp). Per MODE (kitty-frame-writer.py: same, new, nodelete) a
new focused terminal tab runs the writer for --frames frames of --size; a thread samples every process of the bundle
(bench_memory.owned / usage: phys_footprint) every --interval s, summed per kind (app, tui-daemon, terminal-host, ...).
After the writer ends: a sample 3 s later, then the tab closes and another sample 3 s after that.

Rows (report.json `rows`, reporting only):
  kitty.frames.MODE.fps                 frames the terminal took per second
  kitty.frames.MODE.growth_mb           peak total footprint during the frames minus the total before the tab opened
  kitty.frames.MODE.after_close_mb      total after the tab closed minus the total before it opened
  kitty.frames.MODE.mb_per_kframe       least-squares slope of the total footprint over frames, per 1000 frames, from
                                        the sample at 10% of the frames on: flat memory reads about 0 here
Prints KITTY-FRAMES MODE {...} per mode.

  cmux-ci run --class exclusive --measurement --label measure --script scripts/measure/kitty-frame-memory.sh \
    --ref <sha> --artifact artifacts/split-spring/report.json [--arg=--frames=3000]
"""
import argparse, json, os, shlex, sys, tempfile, threading, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
MB = 1024 * 1024


class Sampler:
    def __init__(self, app_pid, bundle, interval, progress):
        import bench_memory as bm
        self.bm, self.app_pid, self.bundle, self.interval, self.progress = bm, app_pid, bundle, interval, progress
        self.samples, self.stop, self.start = [], threading.Event(), time.monotonic()
        self.thread = threading.Thread(target=self.run, daemon=True)

    def frames_done(self):
        try:
            with open(self.progress) as f:
                lines = f.read().split("\n")
            last = [l for l in lines if l.strip()]
            return int(last[-1].split()[0]) if last else 0
        except (OSError, ValueError):
            return 0

    def once(self, label=None):
        kinds = {}
        for pid, (kind, _cmd) in self.bm.owned(self.app_pid, self.bundle).items():
            got = self.bm.usage(pid)
            if got is not None:
                kinds[kind] = round(kinds.get(kind, 0) + got[1] / MB, 1)
        s = {"t": round(time.monotonic() - self.start, 2), "frames": self.frames_done(), "kinds": kinds,
             "total_mb": round(sum(kinds.values()), 1)}
        if label:
            s["label"] = label
        return s

    def run(self):
        while not self.stop.is_set():
            self.samples.append(self.once())
            self.stop.wait(self.interval)

    def __enter__(self):
        self.thread.start()
        return self

    def __exit__(self, *_):
        self.stop.set()
        self.thread.join(10)


def run_mode(opts, app, writer, scratch, mode):
    result, progress = os.path.join(scratch, f"{mode}.json"), os.path.join(scratch, f"{mode}.progress")
    pid = app.process.pid
    probe = Sampler(pid, app.app, opts.interval, progress)
    before = probe.once("before")
    cmd = " ".join(shlex.quote(a) for a in ["/usr/bin/python3", "-I", writer, mode, str(opts.frames), opts.size,
                                            result, progress])
    out = {"mode": mode, "before": before}
    reply = app.rpc("action.run", {"action": "newTab", "args": {"name": f"kitty-{mode}", "focus": True,
                                                                 "command": cmd}})
    if isinstance(reply, dict) and reply.get("error"):
        out["error"] = f"newTab: {reply['error']}"
        return out
    out["new_tab_reply"] = reply
    with Sampler(pid, app.app, opts.interval, progress) as sampler:
        deadline = time.monotonic() + opts.timeout
        while time.monotonic() < deadline and not os.path.exists(result) and app.process.poll() is None:
            time.sleep(0.25)  # bench: the writer's result file is its only signal
    out["samples"] = sampler.samples
    if os.path.exists(result):
        with open(result) as f:
            out["writer"] = json.load(f)
    else:
        out["error"] = "the writer gave no result (timeout or the app ended)"
    time.sleep(3)  # bench: the app settles after the last frame before the after sample
    out["after"] = probe.once("after")
    out["close_reply"] = app.rpc("action.run", {"action": "tab.close", "args": {}})
    time.sleep(3)  # bench: the closed tab's memory is returned before the closed sample
    out["closed"] = probe.once("closed")
    totals = [s["total_mb"] for s in out["samples"]] or [before["total_mb"]]
    peaks = {}
    for s in out["samples"]:
        for kind, mb in s["kinds"].items():
            peaks[kind] = max(peaks.get(kind, 0), mb)
    out["peak_total_mb"] = max(totals)
    out["peak_by_kind_mb"] = peaks
    out["growth_mb"] = round(max(totals) - before["total_mb"], 1)
    out["growth_by_kind_mb"] = {k: round(v - before["kinds"].get(k, 0), 1) for k, v in peaks.items()}
    out["after_close_mb"] = round(out["closed"]["total_mb"] - before["total_mb"], 1)
    out["mb_per_kframe"] = slope_per_kframe(out["samples"], opts.frames)
    return out


def slope_per_kframe(samples, frames):
    """MB per 1000 frames: the least-squares slope of total footprint over frames written, from 10% of the frames
    on (the tab's own start is not growth) (pure). None under 3 points."""
    pts = [(s["frames"], s["total_mb"]) for s in samples if s["frames"] >= frames // 10]
    if len(pts) < 3:
        return None
    mx, my = sum(x for x, _ in pts) / len(pts), sum(y for _, y in pts) / len(pts)
    sxx = sum((x - mx) ** 2 for x, _ in pts)
    if not sxx:
        return None
    return round(1000 * sum((x - mx) * (y - my) for x, y in pts) / sxx, 1)


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--app", required=True)
    parser.add_argument("--out", required=True)
    parser.add_argument("--json")
    parser.add_argument("--frames", type=int, default=3000)
    parser.add_argument("--size", default="320x200")
    parser.add_argument("--modes", default="same,new,nodelete")
    parser.add_argument("--interval", type=float, default=0.5)
    parser.add_argument("--timeout", type=float, default=600)
    opts, _unknown = parser.parse_known_args()
    os.makedirs(opts.out, exist_ok=True)
    from bench_launch import BenchApp
    scratch = tempfile.mkdtemp(prefix="kitty-frames-")
    writer = os.path.join(HERE, "kitty-frame-writer.py")
    report = {"host": os.uname().nodename, "frames": opts.frames, "size": opts.size, "modes": {}}
    app = BenchApp(opts.app, out=os.path.join(opts.out, "next"))
    try:
        app.launch()
        time.sleep(3)  # bench: the first window settles before the first tab
        for mode in opts.modes.split(","):
            res = run_mode(opts, app, writer, scratch, mode)
            report["modes"][mode] = res
            summary = {k: res.get(k) for k in ("mb_per_kframe", "growth_mb", "growth_by_kind_mb", "after_close_mb",
                                               "peak_total_mb", "error")}
            summary["fps"] = (res.get("writer") or {}).get("fps")
            print(f"KITTY-FRAMES {mode} {json.dumps(summary)}", flush=True)
    except Exception as e:  # noqa: BLE001 - the modes so far are still written
        report["error"] = f"{type(e).__name__}: {e}"[:400]
        print(f"kitty-frame-memory: {report['error']}", file=sys.stderr, flush=True)
    finally:
        app.stop()
    rows = []
    for mode, res in report["modes"].items():
        fps = (res.get("writer") or {}).get("fps")
        if fps is not None:
            rows.append({"name": f"kitty.frames.{mode}.fps", "value": fps, "unit": "frames/s"})
        if res.get("mb_per_kframe") is not None:
            rows.append({"name": f"kitty.frames.{mode}.mb_per_kframe", "value": res["mb_per_kframe"],
                         "unit": "MB/1000 frames"})
        for key in ("growth_mb", "after_close_mb"):
            if res.get(key) is not None:
                rows.append({"name": f"kitty.frames.{mode}.{key}", "value": res[key], "unit": "MB"})
    report["rows"] = rows
    path = opts.json or os.path.join(opts.out, "report.json")
    with open(path, "w") as f:
        json.dump(report, f, indent=1)
    return 1 if report.get("error") or not rows else 0


if __name__ == "__main__":
    sys.exit(main())
