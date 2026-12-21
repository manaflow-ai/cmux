#!/usr/bin/env python3
"""Does showing a workspace change the size of the terminals in it? On an isolated, tagged cmux (never the
person's own app), this script makes --workspaces workspaces, each running `reveal-winsize-probe.py` (a full-screen
program that logs every size its tty has, read every 0.5 ms, and every SIGWINCH), then shows them in turn --cycles
times without changing the window, and reads the logs back. A reveal must leave every terminal's size alone: any
size other than the one it started at, however short, fails the run (feedback reveal-resize-bounce: 54x208 ->
53x205 -> 54x208, held 5-60 ms, on every show of a workspace).

It also reads each terminal's screen at the end: the probe draws its status row on its last row only, so a status
row on any other row is the stale-row corruption the bounce leaves in a program that did not repaint.

  reveal-winsize.py --cli PATH_TO_TAGGED_CMUX --session cmux-app-TAG [--cli-arg=--app-socket --cli-arg=SOCK] --out DIR
      [--workspaces 4] [--cycles 6] [--dwell-ms 400] [--split]

`--cli` is the tagged app's own `cmux` (its Contents/Resources/bin/cmux); `--session` is that instance's own daemon
session, checked before anything is made (without it the CLI reaches the default session, the person's own app);
`--cli-arg` options go before every command (the tagged instance's app socket). --split splits every other workspace right, so a reveal sizes two panes.
Writes DIR/report.json (`{"ok": bool, "workspaces": [{"sizes": [...], "changes": [...], "status_rows": [...]}]}`)
and exits 1 when a terminal's size changed or its screen shows a stale status row. `--analyze DIR` reads a run's
logs again with no app.
"""

import argparse, json, os, subprocess, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
PROBE = os.path.join(HERE, "reveal-winsize-probe.py")
STATUS_MARK = "status: auto mode on"


def read_log(path):
    """The events of one probe log, in order (a torn last line is skipped)."""
    events = []
    try:
        with open(path) as f:
            for line in f:
                try:
                    events.append(json.loads(line))
                except ValueError:
                    pass
    except FileNotFoundError:
        pass
    return events


def size_changes(events, since=None):
    """The sizes a terminal had after `since` (monotonic s; None: from its start) that differ from the size it had
    then, as [{"t", "rows", "cols", "ev", "held_ms"}]: `held_ms` is how long until the next sampled size."""
    sized = [e for e in events if e.get("ev") in ("start", "winsize")]
    if not sized:
        return []
    base = sized[0]
    if since is not None:
        before = [e for e in sized if e["t"] <= since]
        base = before[-1] if before else sized[0]
    changes, later = [], [e for e in sized if e["t"] > (since if since is not None else base["t"])]
    for index, event in enumerate(later):
        if (event["rows"], event["cols"]) == (base["rows"], base["cols"]):
            continue
        following = later[index + 1] if index + 1 < len(later) else None
        held = round((following["t"] - event["t"]) * 1000, 1) if following else None
        changes.append({"t": event["t"], "rows": event["rows"], "cols": event["cols"], "ev": event["ev"], "held_ms": held})
    return changes


def stale_status_rows(screen_text):
    """The 1-based rows other than the last non-empty one that show the probe's status row."""
    rows = screen_text.rstrip("\n").split("\n")
    marked = [index + 1 for index, row in enumerate(rows) if STATUS_MARK in row]
    return [row for row in marked if row != len(rows)]


def analyze(out, workspaces, since):
    report = {"ok": True, "workspaces": []}
    for item in workspaces:
        events = read_log(item["log"])
        changes = size_changes(events, since)
        sigwinch = [{"t": e["t"], "rows": e["rows"], "cols": e["cols"]} for e in events if e.get("ev") == "sigwinch" and (since is None or e["t"] > since)]
        stale = stale_status_rows(item.get("screen", ""))
        sizes = sorted({(e["rows"], e["cols"]) for e in events if e.get("ev") in ("start", "winsize")})
        row = dict(item, sizes=[f"{r}x{c}" for r, c in sizes], changes=changes, sigwinch=sigwinch, stale_status_rows=stale)
        row.pop("screen", None)
        if changes or sigwinch or stale:
            report["ok"] = False
        report["workspaces"].append(row)
    with open(os.path.join(out, "report.json"), "w") as f:
        json.dump(report, f, indent=2)
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--cli")
    parser.add_argument("--cli-arg", action="append", default=[])
    parser.add_argument("--session", help="the tagged instance's own daemon session (cmux-app-<tag>); required to run")
    parser.add_argument("--out", required=True)
    parser.add_argument("--workspaces", type=int, default=4)
    parser.add_argument("--cycles", type=int, default=6)
    parser.add_argument("--dwell-ms", type=int, default=400)
    parser.add_argument("--split", action="store_true")
    parser.add_argument("--probe-debounce-ms", type=int, default=80,
                        help="the probe's SIGWINCH debounce: a bounce held for less leaves its screen unrepainted")
    parser.add_argument("--analyze", action="store_true", help="read the logs of an earlier run in --out")
    opts = parser.parse_args()
    os.makedirs(opts.out, exist_ok=True)
    state_path = os.path.join(opts.out, "run.json")
    if opts.analyze:
        with open(state_path) as f:
            state = json.load(f)
        report = analyze(opts.out, state["workspaces"], state["since"])
        print(json.dumps(report, indent=2))
        return 0 if report["ok"] else 1
    if not opts.cli or not opts.session:
        parser.error("--cli and --session are required to run")

    def cli(*args, check=True):
        proc = subprocess.run([opts.cli, *opts.cli_arg, "--session", opts.session, *args], capture_output=True, text=True, timeout=60)
        if check and proc.returncode != 0:
            raise SystemExit(f"cmux {' '.join(args)} failed: {proc.stdout}{proc.stderr}")
        return proc.stdout

    def cli_json(*args):
        return json.loads(cli("--json", *args))

    # Never the person's own session: the CLI falls back to the default session (a NIGHTLY's or stable's) when the
    # tagged one is not named, and this script creates and shows workspaces.
    session = cli_json("session", "show")
    name = session.get("name") or (session.get("value") or {}).get("name")
    if name != opts.session or not name.startswith("cmux-app-") or name in ("cmux-app-nightly", "cmux-app", "cmux-app-stable", "cmux-app-rc"):
        raise SystemExit(f"refusing: the CLI reached session {name!r}, not the tagged instance's {opts.session!r}")
    workspaces = []
    for index in range(opts.workspaces):
        log = os.path.join(opts.out, f"ws{index}.log")
        ready = os.path.join(opts.out, f"ws{index}.ready")
        for path in (log, ready):
            if os.path.exists(path):
                os.remove(path)
        made = cli_json("workspace", "create", "--name", f"reveal-winsize {index}", "--",
                        sys.executable, "-I", PROBE, log, "--ready", ready,
                        "--debounce-ms", str(opts.probe_debounce_ms))
        value = made.get("value") if isinstance(made.get("value"), dict) else made
        workspace = value.get("workspace_id") or value.get("id")
        if not workspace:
            raise SystemExit(f"no workspace id in {made}")
        workspaces.append({"workspace": workspace, "pane": value.get("pane_id"), "terminal": value.get("terminal_id"),
                           "log": log, "ready": ready, "split": False})
    deadline = time.monotonic() + 30
    while not all(os.path.exists(w["ready"]) for w in workspaces):
        if time.monotonic() > deadline:
            raise SystemExit("the probes did not start in 30 s")
        time.sleep(0.05)  # sleep-ok: waiting for the probes' ready files
    if opts.split:
        for item in workspaces[1::2]:
            if item.get("pane"):
                cli("pane", item["pane"], "split", "--right")
                item["split"] = True
    # Every workspace is shown once so its terminal has its laid-out size, then the window is left alone.
    for item in workspaces:
        cli("workspace", item["workspace"], "focus")
        time.sleep(opts.dwell_ms / 1000)  # sleep-ok: the measured dwell between reveals, not a sync
    time.sleep(1.0)  # sleep-ok: the probes' debounced repaints land before the baseline
    since = time.monotonic()
    for _ in range(opts.cycles):
        for item in workspaces:
            cli("workspace", item["workspace"], "focus")
            time.sleep(opts.dwell_ms / 1000)  # sleep-ok: the measured dwell between reveals, not a sync
    time.sleep(0.5)  # sleep-ok: the probes' last ticks land in their logs
    for item in workspaces:
        terminal = item.get("terminal")
        item["screen"] = cli("terminal", terminal, "screen", "read", check=False) if terminal else ""
        with open(os.path.join(opts.out, f"ws{workspaces.index(item)}.screen.txt"), "w") as f:
            f.write(item["screen"])
    with open(state_path, "w") as f:
        json.dump({"since": since, "workspaces": [{k: v for k, v in w.items() if k != "screen"} for w in workspaces]}, f, indent=2)
    report = analyze(opts.out, workspaces, since)
    print(json.dumps(report, indent=2))
    return 0 if report["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
