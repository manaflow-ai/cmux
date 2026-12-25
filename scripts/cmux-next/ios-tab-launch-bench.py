#!/usr/bin/env python3
"""New-tab launch speed on a real iPhone paired with a Mac: each kind's launch, step by step.

Runs the tagged DEBUG/Demo app's new-tab probe (`CMUX_MOBILE_NEWTAB_PROBE`, in
`WorkspaceTabsSource+NewTabNow.swift`) on a connected iPhone that `review.sh --tag TAG` left signed in
and paired with the same-tag Mac. The probe picks each kind as the New Tab menu does, sends a chat
its first message `--typing-ms` after the pick, and the app logs each step of each launch as a
`launch-trace <launch> <kind> <step> +<ms>` line (`TabLaunchTrace.swift`). This reads those lines
from the app's console, records the phone's screen meanwhile, and checks each kind against
`ios-tab-launch-budgets.json`.

  scripts/cmux-next/ios-tab-launch-bench.py --tag TAG [--device UDID]... [--kinds agent,terminal,browser]
      [--typing-ms 1500] [--repeat 3] [--out DIR] [--no-video] [--budgets FILE] [--no-budget]

Exit 0: every kind within budget (or --no-budget). Exit 1: a kind over budget, a launch that never
ended, a requested kind with fewer launches than --repeat, or a probe that never logged its end line
(timed out). Exit 2: no phone, or the app did not start.

`--parse LOG` reads a saved console log instead of a phone (no device needed; the tests use it).
"""

from __future__ import annotations

import argparse
import json
import os
import re
import signal
import statistics
import subprocess
import sys
import threading
import time
from queue import Empty, Queue
from pathlib import Path

HERE = Path(__file__).resolve().parent
DEFAULT_BUDGETS = HERE / "ios-tab-launch-budgets.json"
DEVELOPER_DIR = "/Applications/Xcode.app/Contents/Developer"
DEFAULT_KINDS = "agent,terminal,browser:https://example.com/"

TRACE = re.compile(r"launch-trace (?P<launch>\S+) (?P<kind>\S+) (?P<step>[a-z_]+) \+(?P<ms>-?\d+)(?: (?P<detail>.*))?$")
END = "newtab-probe end"


def parse(lines) -> dict[str, dict]:
    """The launches the console lines name: id -> {kind, steps: {step: ms}, details: {step: str}}."""
    launches: dict[str, dict] = {}
    for line in lines:
        match = TRACE.search(line.rstrip("\n"))
        if not match:
            continue
        launch = launches.setdefault(match["launch"], {"kind": match["kind"], "steps": {}, "details": {}})
        launch["steps"].setdefault(match["step"], int(match["ms"]))
        if match["detail"]:
            launch["details"].setdefault(match["step"], match["detail"])
    return launches


def derived(launch: dict) -> dict[str, int]:
    """The spans a person waits through, from a launch's steps (absent when a step is missing)."""
    steps = launch["steps"]
    spans: dict[str, int] = {}
    for name, step in (("visible", "visible"), ("bound", "bound"), ("mac_listed", "mac_listed"),
                       ("terminal_output", "terminal_output"), ("agent_read", "agent_read"),
                       ("mac_recorded", "mac_recorded")):
        if step in steps:
            spans[f"pick_to_{name}"] = steps[step]
    if "send" in steps:
        for name in ("prompt_written", "mac_recorded", "turn_started", "agent_read"):
            if name in steps:
                spans[f"send_to_{name}"] = steps[name] - steps["send"]
    return spans


def summarize(launches: dict[str, dict]) -> dict[str, dict]:
    """Per kind: each span's runs, median and max."""
    kinds: dict[str, dict] = {}
    for launch in launches.values():
        kind = kinds.setdefault(launch["kind"], {"runs": 0, "spans": {}})
        kind["runs"] += 1
        for name, ms in derived(launch).items():
            kind["spans"].setdefault(name, []).append(ms)
    for kind in kinds.values():
        kind["spans"] = {
            name: {"runs": values, "median": int(statistics.median(values)), "max": max(values)}
            for name, values in kind["spans"].items()
        }
    return kinds


def missing_launches(summary: dict[str, dict], kinds: list[str], repeat: int) -> list[str]:
    """Each requested kind with fewer launches than asked: a kind that never launched (the probe opened
    no tab, or the run timed out before it) would otherwise pass on the other kinds alone."""
    failures = []
    for kind in kinds:
        got = summary.get(kind, {}).get("runs", 0)
        if got < repeat:
            failures.append(f"{kind}: {got} of {repeat} launches ran")
    return failures


def over_budget(summary: dict[str, dict], budgets: dict) -> list[str]:
    """Each kind's span whose median is over its budget, or a budgeted span no launch reached."""
    failures = []
    for kind, spans in budgets.get("kinds", {}).items():
        measured = summary.get(kind)
        if measured is None:
            continue
        for span, budget in spans.items():
            got = measured["spans"].get(span)
            if got is None:
                failures.append(f"{kind} {span}: never reached (budget {budget} ms)")
            elif len(got["runs"]) < measured["runs"]:
                # A median over the launches that got there hides one that never did.
                missing = measured["runs"] - len(got["runs"])
                failures.append(f"{kind} {span}: {missing} of {measured['runs']} launches never reached it (budget {budget} ms)")
            elif got["median"] > budget:
                failures.append(f"{kind} {span}: median {got['median']} ms over budget {budget} ms (runs {got['runs']})")
    return failures


def devicectl(*args: str) -> list[str]:
    return ["xcrun", "devicectl", *args]


def connected_devices() -> list[str]:
    out = subprocess.run(devicectl("list", "devices", "--json-output", "-"), capture_output=True, text=True,
                         env={**os.environ, "DEVELOPER_DIR": DEVELOPER_DIR})
    try:
        devices = json.loads(out.stdout)["result"]["devices"]
    except (ValueError, KeyError):
        return []
    found = []
    for device in devices:
        props = device.get("connectionProperties", {})
        hardware = device.get("hardwareProperties", {})
        if hardware.get("reality") == "physical" and props.get("tunnelState") in ("connected", "connecting"):
            found.append(hardware.get("udid") or device.get("identifier"))
    return [d for d in found if d]


def run_device(udid: str, bundle: str, env: dict[str, str], out: Path, video: bool, timeout: float,
               usb_python: str | None = None) -> tuple[list[str], Path | None]:
    """Launches the probe on `udid`, returns its console lines and the screen recording."""
    environ = {**os.environ, "DEVELOPER_DIR": DEVELOPER_DIR}
    recorder = None
    clip = out / f"{udid}.mp4" if video else None
    if clip and usb_python:
        # A phone devicectl can't record: its screen over USB, as QuickTime records it.
        clip = out / f"{udid}.mov"
        recorder = subprocess.Popen([usb_python, "-I", str(HERE / "iphone-screen-record.py"), str(clip)],
                                    stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
        # The launch waits for the recorder's "recording" line, so the clip has the launch's start.
        assert recorder.stderr is not None
        for line in recorder.stderr:
            if line.startswith("recording"):
                # The clip's first frame, on the console's clock: per-launch clips cut from it.
                (out / f"{udid}.video-start").write_text(f"{time.time():.3f}\n")
                break
            print(f"[{udid[:8]}] recorder: {line.rstrip()}", flush=True)
        rec_log = (out / f"{udid}.recorder.log").open("w")

        def drain(stream=recorder.stderr, sink=rec_log) -> None:
            for rest in stream:
                sink.write(rest)
                sink.flush()

        threading.Thread(target=drain, daemon=True).start()
    elif clip:
        recorder = subprocess.Popen(devicectl("device", "capture", "screen-record", "--device", udid,
                                              "--destination", str(clip)),
                                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=environ)
    log_path = out / f"{udid}.console.log"
    lines: list[str] = []
    launch = subprocess.Popen(
        devicectl("device", "process", "launch", "--device", udid, "--terminate-existing", "--console",
                  "--environment-variables", json.dumps(env),
                  # `--`: devicectl reads a dash argument after the bundle as its own flag.
                  # Setup done (UserDefaults' argument domain): a fresh tag's install opens on
                  # setup's intro, where the probe's workspace never opens.
                  "--", bundle, "-cmux-strip-probe", "-cmuxMobile.setupComplete", "YES"),
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, env=environ)
    # The console is read on a thread so the deadline holds while the app prints nothing.
    queue: Queue = Queue()

    def pump() -> None:
        assert launch.stdout is not None
        for line in launch.stdout:
            queue.put(line)
        queue.put(None)

    threading.Thread(target=pump, daemon=True).start()
    deadline = time.monotonic() + timeout
    with log_path.open("w") as log:
        while (left := deadline - time.monotonic()) > 0:
            try:
                line = queue.get(timeout=left)
            except Empty:
                break
            if line is None:
                break
            log.write(line)
            log.flush()
            lines.append(line)
            if "launch-trace" in line or "newtab-probe done" in line:
                print(f"[{udid[:8]}] {line.rstrip()}", flush=True)
            if END in line:
                break
        else:
            print(f"[{udid[:8]}] timed out after {timeout:.0f} s", file=sys.stderr)
    launch.send_signal(signal.SIGINT)
    try:
        launch.wait(timeout=10)
    except subprocess.TimeoutExpired:
        launch.kill()
    if recorder:
        recorder.send_signal(signal.SIGINT)
        try:
            recorder.wait(timeout=600)  # joining segments re-encodes them
        except subprocess.TimeoutExpired:
            recorder.kill()
    return lines, clip if clip and clip.exists() else None


def report(summary: dict[str, dict]) -> str:
    rows = []
    for kind, data in sorted(summary.items()):
        for span, got in sorted(data["spans"].items()):
            rows.append(f"  {kind:<9} {span:<24} median {got['median']:>6} ms  max {got['max']:>6} ms  runs {got['runs']}")
    return "\n".join(rows)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--tag", help="the review.sh tag: the app is dev.cmux.mobile.TAG")
    parser.add_argument("--device", action="append", default=[], help="an iPhone's UDID (default: every connected one)")
    parser.add_argument("--kinds", help="the kinds to launch, each checked for --repeat launches "
                        f"(default {DEFAULT_KINDS}; with --parse, only when given)")
    parser.add_argument("--typing-ms", type=int, default=1500)
    parser.add_argument("--repeat", type=int, default=3)
    parser.add_argument("--prompt", default="Reply with only the word OK.")
    parser.add_argument("--out", type=Path, default=Path("artifacts/ios-tab-launch"))
    parser.add_argument("--no-video", action="store_true")
    parser.add_argument("--usb-video-python", help="a Python with PyObjC: record the screen over USB "
                        "(iphone-screen-record.py) for a phone devicectl can't record")
    parser.add_argument("--timeout", type=float, default=600)
    parser.add_argument("--budgets", type=Path, default=DEFAULT_BUDGETS)
    parser.add_argument("--no-budget", action="store_true")
    parser.add_argument("--parse", type=Path, help="a saved console log to read instead of a phone")
    args = parser.parse_args()

    if args.parse:
        consoles = {args.parse.stem: args.parse.read_text().splitlines()}
    else:
        if not args.tag:
            parser.error("--tag is required with a phone")
        devices = args.device or connected_devices()
        if not devices:
            print("no connected iPhone", file=sys.stderr)
            return 2
        args.out.mkdir(parents=True, exist_ok=True)
        env = {
            "CMUX_MOBILE_NEWTAB_PROBE": args.kinds or DEFAULT_KINDS,
            "CMUX_MOBILE_NEWTAB_TYPE_MS": str(args.typing_ms),
            "CMUX_MOBILE_NEWTAB_REPEAT": str(args.repeat),
            "CMUX_MOBILE_NEWTAB_PROMPT": args.prompt,
            # The console is a pipe: stdout unbuffered, and os_log lines copied to it as Xcode's
            # console shows them, so each trace line arrives as it happens.
            "NSUnbufferedIO": "YES",
            "OS_ACTIVITY_DT_MODE": "1",
        }
        consoles = {}
        for udid in devices:
            lines, clip = run_device(udid, f"dev.cmux.mobile.{args.tag}", env, args.out, not args.no_video, args.timeout,
                                     args.usb_video_python)
            consoles[udid] = lines
            print(f"[{udid[:8]}] video: {clip or 'none'}")

    results = {}
    failures = []
    # The kinds asked for, as the probe names them (`browser:URL` is a browser).
    requested = None if args.parse and not args.kinds else \
        [k.split(":", 1)[0] for k in (args.kinds or DEFAULT_KINDS).split(",") if k]
    budgets = json.loads(args.budgets.read_text()) if args.budgets.exists() else {}
    for name, lines in consoles.items():
        launches = parse(lines)
        if not launches:
            # One phone without traces does not hide the others' timings; none with any is no data.
            print(f"[{name}] no launch-trace lines: did the app start with the probe?", file=sys.stderr)
            continue
        summary = summarize(launches)
        results[name] = {"launches": launches, "summary": summary}
        print(f"{name}:\n{report(summary)}")
        if not any(END in line for line in lines):
            failures.append(f"{name}: the probe never logged its end (timed out or stopped early)")
        if requested:
            failures += [f"{name}: {f}" for f in missing_launches(summary, requested, args.repeat)]
        if not args.no_budget:
            failures += [f"{name}: {f}" for f in over_budget(summary, budgets)]
    if not args.parse:
        (args.out / "results.json").write_text(json.dumps(results, indent=2))
        print(f"results: {args.out / 'results.json'}")
    for failure in failures:
        print(f"OVER BUDGET {failure}", file=sys.stderr)
    if not results:
        return 2
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
