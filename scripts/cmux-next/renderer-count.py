#!/usr/bin/env python3
"""renderer-count (split-spring-terminal.py --suite=renderer-count): do Chromium renderer PROCESSES outlive their
browser tabs, and how many stay alive while tabs are only parked.

It counts processes, not the app's own report: `cmux app renderers` names a renderer's pages from a frame id, and a
misread there labels a renderer that hosts a page as holding none. A process of the app's bundle whose command has
`--type=renderer` (bench_memory.owned kind `cef-renderer`) is counted whatever the app says about it.

One launch per size in --sizes (default 20,200), with the app's default settings (nothing forces hibernation, so
the parked number is what a person gets):

  empty    the launched app, settled: the renderers it keeps with no tab (cmux's own pages, a spare, extensions)
  peak     N Chromium tabs, --per-workspace to a workspace, each its own site (sN.localhost, so each has its own
           renderer process); the count is read after every workspace and the largest is kept
  parked   a fresh empty workspace in front, so every tab's workspace is parked, then --park-s seconds; the count
           with the app's parked-workspace and page counts (debug.surfaces) beside it
  closed   every tab closed (tab.close), then every workspace that held them (closeWorkspace), then --wait-s
           seconds with a read every --every seconds; the last read is `after`

--wait-s defaults to 150 s: the spare page and window are released 60 s after the last web page closes and the
page collector's quiet check runs 60 s after the newest close, so nothing the app frees by timer is still pending.

A size passes when `after` is at most `empty` + --slack (default 2: a spare can come or go). Survivors (renderers
at `after` whose pid was not there at `empty`) are listed with their resident size, footprint, command flags and
the live pages the app still lists (renderers.list, raw: its page-to-renderer match is not relied on).

report.json: `runs` (one per size: the counts, the timeline after the close, the survivors, the app's own page and
spare reports at parked and after), `rows` (memory.renderer_count.*, report only) and `verdict`.
Exit 0 when every size passes, 1 when a size leaves renderers behind, 3 when a size opened under 90 % of its tabs.
macOS only, a fleet Mac, a DEV or bench build (it reads debug.surfaces).
"""
from __future__ import annotations

import argparse
import json
import os
import shutil
import signal
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
FLAG_KEYS = ("renderer-client-id", "extension-process", "process-per-site", "site-per-process")


def renderer_rows(processes: list[dict], commands: dict[int, str]) -> list[dict]:
    """One row per renderer process of a sample (pure): pid, resident MB, footprint MB, and the flags of its
    command that tell renderers apart (`--renderer-client-id`, `--extension-process`)."""
    rows = []
    for proc in processes:
        if proc.get("kind") != "cef-renderer":
            continue
        cmd = commands.get(proc["pid"]) or proc.get("command") or ""
        flags = [a for a in cmd.split() if a.startswith("--") and any(k in a for k in FLAG_KEYS)]
        rows.append({"pid": proc["pid"], "rss_mb": proc.get("rss_mb"), "footprint_mb": proc.get("footprint_mb"),
                     "extension": any("extension-process" in f for f in flags), "flags": flags})
    return sorted(rows, key=lambda r: -(r["rss_mb"] or 0))


def survivors(after: list[dict], empty: list[dict]) -> list[dict]:
    """The renderers at `after` whose pid was not a renderer at `empty` (pure): started for a tab, or since."""
    before = {r["pid"] for r in empty}
    return [r for r in after if r["pid"] not in before]


def total_mb(rows: list[dict], key: str = "rss_mb") -> float:
    return round(sum(r.get(key) or 0 for r in rows), 1)


def judge(run: dict, slack: int) -> dict:
    """A size's verdict (pure). `leaked` is the renderer count after the close and the wait, over the empty app's;
    it passes at `slack` or under. `opened_enough` is false when under 90 % of the tabs asked for opened: the size
    then measured something else."""
    counts = run["counts"]
    leaked = counts["after"] - counts["empty"]
    opened_enough = run["opened"] >= 0.9 * run["asked"]
    return {"leaked": leaked, "slack": slack, "passed": leaked <= slack and opened_enough, "opened_enough": opened_enough}


def follows(run: dict) -> str:
    """What the parked renderer count tracks (pure): `tabs` when at least 80 % of the opened tabs still have a
    renderer of their own over the empty app's, `bounded` when at most 20 % do, else `between`."""
    extra = run["counts"]["parked"] - run["counts"]["empty"]
    opened = max(1, run["opened"])
    return "tabs" if extra >= 0.8 * opened else "bounded" if extra <= 0.2 * opened else "between"


def rows_from(runs: list[dict]) -> list[dict]:
    """Report-only rows (pure), one set per size."""
    rows = []
    for run in runs:
        n = run["asked"]
        for name, value, unit in (
                ("renderers_empty", run["counts"]["empty"], "processes"),
                ("renderers_peak", run["counts"]["peak"], "processes"),
                ("renderers_parked", run["counts"]["parked"], "processes"),
                ("renderers_after_close", run["counts"]["after"], "processes"),
                ("renderers_leaked", run["verdict"]["leaked"], "processes"),
                ("parked_renderer_rss_mb", run["rss_mb"]["parked"], "MB"),
                ("survivor_rss_mb", run["rss_mb"]["survivors"], "MB")):
            rows.append({"name": f"memory.renderer_count.n{n}.{name}", "p50": value, "p95": value, "unit": unit})
    return rows


# ---- on the Mac -------------------------------------------------------------------------------------------------

def run_size(bm, bp, bw, wait_stable, StateWaitTimeout, tabs: int, args) -> dict:
    bundle = os.path.realpath(args.app)
    port = bw.serve(args.heap_mb)
    bp.wipe_state(bundle)
    pid, sock, scratch = bm.launch(bundle, {})
    app = bm.App(bundle, sock)
    tag = f"renderer-count: n={tabs}:"

    def read(label: str) -> dict:
        sample = bm.sample(pid, bundle, label, 0)
        commands = {p: cmd for p, (kind, cmd) in bm.owned(pid, bundle).items() if kind == "cef-renderer"}
        rows = renderer_rows(sample["processes"], commands)
        return {"label": label, "count": len(rows), "rss_mb": total_mb(rows), "footprint_mb": total_mb(rows, "footprint_mb"),
                "total_rss_mb": sample["total_rss_mb"], "renderers": rows}

    def app_state() -> dict:
        status = bw.surfaces(sock)
        sleep = status.get("hibernation") or {}
        listed = app.call("renderers.list", {"interval_ms": 0}, timeout=30) or {}
        cef = app.call("debug.cef", timeout=30) or {}
        pages = [{"url": str(p.get("url") or p.get("origin") or "")[:120], "hidden": bool(p.get("hidden")),
                  "owner": p.get("owner"), "renderer_clients": p.get("renderer_clients")}
                 for p in listed.get("pages") or [] if isinstance(p, dict)]
        return {"parked_workspaces": status.get("parked_workspaces"), "hibernated_workspaces": status.get("hibernated_workspaces"),
                "workspace_pages": status.get("workspace_pages"), "live_terminals": status.get("live_terminals"),
                "frozen_pages": len(sleep.get("frozen") or []), "hibernated_pages": len(sleep.get("hibernated") or []),
                "pressure": sleep.get("pressure"), "live_pages": len(pages),
                "ownerless_pages": sum(1 for p in pages if not p["owner"]), "pages": pages,
                "page_gc": (app.call("debug.cef_pages", timeout=30) or {}).get("page_gc"),
                "spares": {k: cef.get(k) for k in ("spare_window", "spare_page", "spare_release", "page_spare_window", "spare_ready")}}

    def settle(what: str):
        try:
            wait_stable(lambda: sorted(bm.owned(pid, bundle)), f"the app's processes ({what})", timeout=120, interval=0.5, reads=7)
        except StateWaitTimeout as error:
            print(f"{tag} {error}; reading anyway", flush=True)

    run = {"asked": tabs, "opened": 0, "app_pid": pid, "errors": []}
    try:
        settle("empty")
        empty = read("empty")
        print(f"{tag} empty: {empty['count']} renderers, {empty['rss_mb']} MB resident", flush=True)
        made, peak = [], empty
        workspaces = -(-tabs // args.per_workspace)
        for index in range(workspaces):
            created = app.run("workspace.newAtBottom")
            workspace = next((str(i) for i in created.get("created", []) if str(i).startswith("ws_")), None)
            if workspace is None:
                run["errors"].append(f"workspace {index}: {created.get('error') or created}"[:200])
                continue
            app.action("goToWorkspace", workspace=workspace)
            entry = {"workspace": workspace, "tabs": []}
            for n in range(index * args.per_workspace, min(tabs, (index + 1) * args.per_workspace)):
                opened = app.action("openBrowser.chromium", focus=True, url=f"http://s{n}.localhost:{port}/?w={n}")
                tab = bw.created_tab(opened)
                if tab is None:
                    run["errors"].append(f"tab {n}: {opened.get('error') or opened}"[:200])
                    continue
                if bw.evaluate(sock, tab, bw.SET_SCROLL) is None:  # the page answers script once it loaded
                    run["errors"].append(f"tab {n}: page did not answer")
                entry["tabs"].append(tab)
            made.append(entry)
            now = read(f"build-{index + 1}")
            if now["count"] > peak["count"]:
                peak = now
            if (index + 1) % 10 == 0 or index + 1 == workspaces:
                print(f"{tag} built {index + 1}/{workspaces} workspaces, {sum(len(e['tabs']) for e in made)} tabs, "
                      f"{now['count']} renderers", flush=True)
        run["opened"] = sum(len(e["tabs"]) for e in made)
        run["workspaces"] = len(made)

        front = next((str(i) for i in app.run("workspace.newAtBottom").get("created", []) if str(i).startswith("ws_")), None)
        if front:
            app.action("goToWorkspace", workspace=front)
        time.sleep(args.park_s)  # sleep-ok: the --park-s window is the measurement: what stays alive that long after parking
        parked = read("parked")
        parked_state = app_state()
        print(f"{tag} parked {args.park_s:g} s: {parked['count']} renderers, {parked['rss_mb']} MB resident; app: "
              f"parked_workspaces={parked_state['parked_workspaces']} hibernated_workspaces={parked_state['hibernated_workspaces']} "
              f"frozen_pages={parked_state['frozen_pages']} hibernated_pages={parked_state['hibernated_pages']} "
              f"live_pages={parked_state['live_pages']} pressure={parked_state['pressure']}", flush=True)

        refused = 0
        for entry in made:
            for tab in entry["tabs"]:
                reply = app.run("tab.close", target=tab)
                refused += 1 if reply.get("error") else 0
        for entry in made:
            reply = bm.close_workspace(app, entry["workspace"])
            if reply.get("error"):
                run["errors"].append(f"closeWorkspace {entry['workspace']}: {reply['error']}"[:200])
        closed_at = time.monotonic()
        timeline = [{"t": 0.0, **{k: v for k, v in read("closed").items() if k != "renderers"}}]
        print(f"{tag} closed ({refused} tab closes refused): {timeline[0]['count']} renderers at once", flush=True)
        after = None
        while time.monotonic() - closed_at < args.wait_s:
            time.sleep(args.every)  # sleep-ok: the read interval of the --wait-s window after the close
            after = read("after")
            timeline.append({"t": round(time.monotonic() - closed_at, 1), **{k: v for k, v in after.items() if k != "renderers"}})
            print(f"{tag} t={timeline[-1]['t']:6.1f} s after close: {after['count']} renderers, {after['rss_mb']} MB resident", flush=True)
        after = after or read("after")
        after_state = app_state()
        left = survivors(after["renderers"], empty["renderers"])
        run.update({
            "counts": {"empty": empty["count"], "peak": peak["count"], "parked": parked["count"],
                       "closed_at_once": timeline[0]["count"], "after": after["count"]},
            "rss_mb": {"empty": empty["rss_mb"], "peak": peak["rss_mb"], "parked": parked["rss_mb"], "after": after["rss_mb"],
                       "survivors": total_mb(left)},
            "footprint_mb": {"empty": empty["footprint_mb"], "peak": peak["footprint_mb"], "parked": parked["footprint_mb"],
                             "after": after["footprint_mb"], "survivors": total_mb(left, "footprint_mb")},
            "tab_closes_refused": refused, "wait_s": args.wait_s, "park_s": args.park_s, "timeline_after_close": timeline,
            "empty_renderers": empty["renderers"], "after_renderers": after["renderers"], "survivors": left,
            "parked_state": parked_state, "after_state": after_state})
        run["verdict"] = judge(run, args.slack)
        run["parked_follows"] = follows(run)
        for row in left:
            print(f"{tag} survivor pid {row['pid']}: {row['rss_mb']} MB resident, {row['footprint_mb']} MB footprint, "
                  f"{' '.join(row['flags']) or '-'}", flush=True)
        print(f"{tag} after-close app state: live_pages={after_state['live_pages']} ownerless_pages={after_state['ownerless_pages']} "
              f"page_gc={json.dumps(after_state['page_gc'])} spares={json.dumps(after_state['spares'])}", flush=True)
        return run
    finally:
        app.run("quit")
        bm.wait_gone(pid, 20)
        bm.end_bundle(bundle)
        shutil.rmtree(scratch, ignore_errors=True)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--app", required=True)
    parser.add_argument("--json", required=True)
    parser.add_argument("--out", default=None)
    parser.add_argument("--sizes", default="20,200", help="tabs per launch, comma separated")
    parser.add_argument("--per-workspace", type=int, default=5, help="tabs in each workspace")
    parser.add_argument("--heap-mb", type=int, default=1, help="each page's stand-in heap")
    parser.add_argument("--park-s", type=float, default=90, help="seconds parked before the parked count")
    parser.add_argument("--wait-s", type=float, default=150, help="seconds after the close before the last count")
    parser.add_argument("--every", type=float, default=15, help="seconds between reads after the close")
    parser.add_argument("--slack", type=int, default=2, help="renderers over the empty app's that still pass")
    args, _rest = parser.parse_known_args(argv)  # split-spring's own args (--tag) are not this suite's
    if sys.platform != "darwin":
        raise SystemExit("renderer-count: macOS only (a fleet Mac)")
    sys.path.insert(0, HERE)
    import bench_memory as bm  # macOS only (libproc)
    import bench_power as bp
    import bench_workspace_hibernation as bw
    from state_wait import StateWaitTimeout, wait_stable
    signal.signal(signal.SIGTERM, bm.interrupted)
    runs, errors = [], []
    for size in [int(s) for s in args.sizes.split(",") if s.strip()]:
        try:
            runs.append(run_size(bm, bp, bw, wait_stable, StateWaitTimeout, size, args))
        except (SystemExit, Exception) as error:  # one failed size keeps the other
            errors.append(f"n={size}: {error}"[:400])
            print(f"renderer-count: {errors[-1]}", flush=True)
    done = [r for r in runs if "verdict" in r]
    report = {"rows": rows_from(done), "runs": runs, "errors": errors,
              "args": {k: v for k, v in vars(args).items() if k not in ("app", "json", "out")}}
    if not done or errors:
        report["incomplete"] = errors or ["no size ran"]
    report["verdict"] = {"passed": bool(done) and not errors and all(r["verdict"]["passed"] for r in done),
                         "leaked_by_size": {str(r["asked"]): r["verdict"]["leaked"] for r in done},
                         "parked_follows": {str(r["asked"]): r["parked_follows"] for r in done}}
    with open(args.json, "w") as handle:
        json.dump(report, handle, indent=1)
    for r in done:
        c = r["counts"]
        print(f"RENDERER-COUNT n={r['asked']} opened={r['opened']} workspaces={r['workspaces']} empty={c['empty']} peak={c['peak']} "
              f"parked={c['parked']} closed_at_once={c['closed_at_once']} after_{round(r['wait_s'])}s={c['after']} "
              f"leaked={r['verdict']['leaked']} survivor_rss_mb={r['rss_mb']['survivors']} parked_rss_mb={r['rss_mb']['parked']} "
              f"parked_follows={r['parked_follows']} passed={r['verdict']['passed']}", flush=True)
    if not done or errors:
        return 1
    if not all(r["verdict"]["opened_enough"] for r in done):
        return 3
    return 0 if report["verdict"]["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
