#!/usr/bin/env python3
"""Machine churn bench: the app's main thread while hundreds of remote machines' links drop and come back.

Leo, 2026-11-29: "cmux is chugging rn and has been for the past few hours why man we need to get a handle on this and
fix this in the app". His NIGHTLY listed 649 machines whose links restarted a few times a minute, and the main thread
spent most of its time in the sidebar rows pass (SidebarSameTurn -> SidebarBridge.passSections), whose cost grew with
the machine count.

One tagged bench app (bench_launch.py) gets --machines fixture SSH machines (`debug.cloud_machine_fixture {churn: {machines}}`: one
workspace each, connected, no link ever started), then two phases, each --seconds long:
  idle   nothing changes,
  churn  --flips-per-second links flip in turn (connected -> failed -> connected), each one change of one machine's
         store, as a link restart is.
Per phase: the rows passes and their main-thread ms (`sidebar.pass` spans), the app's CPU (ps), the longest main-thread
gap (`debug.hangs`), and, with --sample, the share of main-thread samples in the rows pass (`sample`).

Fail open (exit 0, `verdict: "skipped"`): no GUI session, or the app did not come up for a reason of the host's.
Exit 1 only when the app crashed or the fixture did not take (`machines` short of --machines). It reports; it gates
nothing: compare two refs' reports.

Run on a fleet GUI Mac (it builds the app at the ref; never on a person's Mac):
  cmux-ci run --class exclusive --measurement --label measure --script scripts/measure/split-spring.sh \\
    --ref SHA --artifact artifacts/split-spring/report.json --arg=--suite=machine-churn
"""

from __future__ import annotations

import argparse, json, os, re, subprocess, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)


def cpu_seconds(pid: int) -> float | None:
    """The process's user + system CPU so far (`ps -o time`: [[dd-]hh:]mm:ss.cc)."""
    try:
        text = subprocess.run(["/bin/ps", "-o", "time=", "-p", str(pid)], capture_output=True, text=True,
                              timeout=10).stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        return None
    if not text:
        return None
    days, _, rest = text.rpartition("-")
    total = 0.0
    for part in rest.split(":"):
        total = total * 60 + float(part)
    return total + (int(days) * 86400 if days else 0)


def rows_pass_share(path: str) -> dict:
    """Of a `sample` file's main-thread samples: how many, and how many under the sidebar rows pass."""
    try:
        lines = open(path, errors="replace").read().split("\n")
    except OSError:
        return {}
    start = next((i for i, l in enumerate(lines) if "com.apple.main-thread" in l), None)
    if start is None:
        return {}
    total = int(re.search(r"^\s*(\d+)", lines[start]).group(1)) if re.search(r"^\s*(\d+)", lines[start]) else 0
    in_pass, depth = 0, None
    for line in lines[start + 1:]:
        if not line.startswith("    +") and not line.startswith("    |"):
            break
        m = re.match(r"^(\s*[+!:| ]*)(\d+) (.*)$", line)
        if not m:
            continue
        level = len(m.group(1))
        if depth is not None and level <= depth:
            depth = None
        if depth is None and "SidebarSameTurn" in m.group(3):
            in_pass += int(m.group(2))
            depth = level
    return {"main_samples": total, "rows_pass_samples": in_pass,
            "rows_pass_share": round(in_pass / total, 3) if total else None}


def phase(app, bench, name: str, seconds: float, flips_per_second: float, sample: bool, out: str) -> dict:
    app.call("debug.hangs", {"clear": True}, timeout=30)
    app.call("debug.cloud_machine_fixture", {"churn": {"spans": True}})
    pid = bench.process.pid
    cpu0, t0 = cpu_seconds(pid), time.monotonic()
    sampler = None
    if sample:
        path = os.path.join(out, f"sample-{name}.txt")
        sampler = subprocess.Popen(["/usr/bin/sample", str(pid), str(max(1, int(seconds) - 1)), "-file", path],
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    step, owed, flips = 0.1, 0.0, 0
    while time.monotonic() - t0 < seconds:
        owed += flips_per_second * step
        count = int(owed)
        owed -= count
        if count:
            app.call("debug.cloud_machine_fixture", {"churn": {"flip": count, "from": phase.next}})
            phase.next += count
            flips += count
        time.sleep(step)
    spans = app.call("debug.cloud_machine_fixture", {"churn": {"spans": True}})
    elapsed = time.monotonic() - t0
    cpu1 = cpu_seconds(pid)
    watchdog = app.call("debug.hangs", {"limit": 3}, timeout=30)
    result = {
        "seconds": round(elapsed, 2), "flips": flips,
        "passes": spans.get("passes"), "pass_ms": round(spans.get("pass_ms") or 0, 1),
        "passes_per_s": round((spans.get("passes") or 0) / elapsed, 2),
        "pass_ms_per_s": round((spans.get("pass_ms") or 0) / elapsed, 1),
        "cpu_percent": round(100 * (cpu1 - cpu0) / elapsed, 1) if cpu0 is not None and cpu1 is not None else None,
        "max_gap_ms": watchdog.get("max_gap_ms"),
    }
    if sampler:
        try:
            sampler.wait(timeout=90)
            result.update(rows_pass_share(os.path.join(out, f"sample-{name}.txt")))
        except subprocess.TimeoutExpired:
            sampler.kill()
    print(f"machine-churn: {name}: " + json.dumps(result), flush=True)
    return result


phase.next = 0  # the next fixture machine to flip, across phases


def seed(app, machines: int, deadline: float, batch: int = 50) -> dict:
    """Seeds `machines` fixture machines, `batch` per call, until `deadline`. A seeding app is the slow thing measured:
    a call its 2 s control queue never started (`timeout` with `not_run`, or `busy`) or a reply slower than the socket's
    wait is asked again, and the count comes from the app (each call answers the machines it holds), so a retry seeds
    nothing twice. The first runs (2026-11-30, cmux25 and cmux29) stopped at the first such call with no number."""
    def ask(params: dict) -> dict | None:
        try:
            reply = app.call("debug.cloud_machine_fixture", {"churn": params},
                             timeout=max(5.0, min(300.0, deadline - time.monotonic())))
        except (TimeoutError, OSError) as error:
            print(f"machine-churn: seeding: {error!r}; asking again", flush=True)
            return None
        error = reply.get("error")
        if error and (error.get("code") in ("timeout", "busy") or (error.get("data") or {}).get("not_run")):
            return None
        return reply

    seeded: dict = {"machines": 0}
    while time.monotonic() < deadline:
        held = seeded.get("machines") or 0
        if held >= machines:
            break
        reply = ask({"machines": min(batch, machines - held)})
        while reply is None and time.monotonic() < deadline:
            time.sleep(1)
            reply = ask({})  # how many it holds now: a call that timed out may still have seeded
        if reply is None or reply.get("error"):
            return reply or seeded
        seeded = reply
    return seeded


def run(opts) -> dict:
    from bench_launch import BenchApp, LaunchError, gui_session
    sfb = __import__("scale-fixture-bench")  # its socket client (the module name has a dash)

    report: dict = {"machines_wanted": opts.machines, "flips_per_second": opts.flips_per_second}
    session = gui_session()
    if not session.get("ok"):
        report["skipped"] = f"no GUI session on this Mac ({session.get('reason') or session})"
        return report
    bench = BenchApp(opts.app, out=opts.out, log_name="app-machine-churn.log")
    try:
        bench.launch(timeout=180)
    except LaunchError as error:
        if error.reason == "crashed":
            report["crashed"] = f"app crashed at launch: {error.report.get('detail', '')}"
        else:
            report["skipped"] = f"app did not launch: {error.reason}"
        return report
    try:
        app = sfb.App(bench.socket)
        seeded = seed(app, opts.machines, deadline=time.monotonic() + opts.seed_timeout)
        report["seed"] = seeded
        if (seeded.get("machines") or 0) < opts.machines:
            report["fixture_short"] = f"{seeded.get('machines')} of {opts.machines} machines seeded: {seeded}"
            return report
        time.sleep(opts.settle)
        report["phases"] = {
            "idle": phase(app, bench, "idle", opts.seconds, 0, opts.sample, opts.out),
            "churn": phase(app, bench, "churn", opts.seconds, opts.flips_per_second, opts.sample, opts.out),
        }
        return report
    finally:
        bench.stop()


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--app", required=True)
    ap.add_argument("--tag")
    ap.add_argument("--out", required=True)
    ap.add_argument("--json", required=True)
    ap.add_argument("--machines", type=int, default=650)
    ap.add_argument("--flips-per-second", type=float, default=5)
    ap.add_argument("--seconds", type=float, default=20)
    ap.add_argument("--settle", type=float, default=5)
    ap.add_argument("--seed-timeout", type=float, default=900, help="seconds the seeding may take in all")
    ap.add_argument("--sample", action="store_true", default=True)
    opts, _ = ap.parse_known_args(argv)
    os.makedirs(opts.out, exist_ok=True)
    report = run(opts)
    code = 1 if report.get("crashed") or report.get("fixture_short") else 0
    report["verdict"] = "skipped" if report.get("skipped") else "crashed" if report.get("crashed") else \
        "blind" if report.get("fixture_short") else "measured"
    with open(opts.json, "w") as f:
        json.dump(report, f, indent=1)
    print("MACHINE-CHURN " + json.dumps(report), flush=True)
    return code


if __name__ == "__main__":
    sys.exit(main())
