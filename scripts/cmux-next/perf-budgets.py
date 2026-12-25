#!/usr/bin/env python3
"""cmux-next perf budgets: one suite, one table, one gate (Lawrence 2026-10-21: "a ton of performance
issues ... introduced recently. how do we fix from first principles").

Budgets (scripts/cmux-next/perf-budgets.json): every hot interaction has a written latency or frame
budget. This script runs the existing benches against ONE built tagged app, one after the other (each
bench launches and quits the app itself), and maps their reports to budget rows with p50 and p95:

  bench                          rows
  instant-new-surfaces-bench.py  Cmd-N, Cmd-T, Ctrl-`, Cmd-D, Cmd-Shift-D: key to visible, idle and under load
  pane-perf-terminal.py          split / close / New Column / zoom: frame intervals during the motion (4x2 terminals)
  tab-switch-matrix.py           tab switch: input to committed frame (terminal and Chromium, 10 tabs)
  palette-open-stages.py         Cmd-Shift-P / Cmd-P: key-down to committed frame (p90 as its p95: the bench keeps p90)
  sidebar-stress-bench.py        400 workspaces, 15 ticking: scroll, ticks (frames, CPU, main ms/s), row drag, and the
                                 workspace switch matrix (click, Cmd-1..4, Ctrl-Cmd-]/[ x terminal, Chromium)
  home-perf.py                   Home: typing key dispatch, chat scroll frames
  agent-engine-bench.py          ACP chat composer: keydown to next frame (the page's typingStats), and its stages:
                                 to_listener (the key reaches the page) and to_work (its edit and render done),
                                 stored for the breakdown, never judged (STAGE_ROW_RE)
  bench_idle.py                  idle CPU of the app with terminals open
  tab-churn-bench.py             terminal_burst: 30 Ctrl-` terminals in a row (first and last ten, growth), closing them,
                                 and Cmd-T / Cmd-W in a pane of 1 tab and of 31 (ask-8a0837950b)
  bench_power.py many-chats      many_chats (opt-in): Leo's ~200 agent chat tabs, 4 streaming, 13 Chromium tabs, the New
                                 Tab page shown: the app's main-thread busy % (CPU) and its stalls over 100 / 250 ms

  Tabs and terminals as they grow (Leo 2026-11-10: "opening up a lot of terminals isn't super fast? opening/closing
  tabs was p important to lawrence ... we defo need to encode and warn sometimes if those get slow"); each row's cost
  must stay what it is with one tab or workspace:
  tab_scale       tab-switch-matrix.py   terminal tab switch with 2 and 30 tabs in the pane (10 is tab_switch's)
  tab_close       burst-bench.py         20 Cmd-W at 40 ms on terminal tabs and on chat tabs: key to the next commit
  surfaces_scale  instant-new-surfaces   Cmd-T and Ctrl-` with 10 and 30 workspaces open (one is new_surfaces')

  A bench that fails to run (older build without its debug method, no display) leaves its rows "n/a"; the
  suite goes on, but the gate reports an incomplete result when an expected row is absent. Output: --json
  (rows, raw report paths, host), a Markdown table in the log.

Gate (--gate): runs on any fleet Mac; no chip or model is required, and numbers only ever compare
within one host class (<chip>-macos<major>). A row regresses when its p95 is more than 10 % over this
class's baseline and more than the row's
noise floor (1 ms; 0.3 points of CPU). Exit 1 on any regression. Rows over their absolute budget are
listed ("over budget") but do not fail the gate: the gate stops new regressions, the budgets are the
target the fixes work toward. --write-baseline FILE writes this run's p95s as a baseline.
The class baseline is the stored file (scripts/cmux-next/perf-budgets-baseline/<class>.json) when there
is one, else the newest --reference report of the same class: a perf-budgets --json report of an
earlier run (the newest perf cron or nightly measurement), newest value per row. A class with neither
fails the gate as incomplete; a reference of another class is never used.

Fleet (any measurement Mac with a console; the step builds the app):
  cmux-ci run --class exclusive --measurement --label measure --script scripts/measure/split-spring.sh \\
    --ref SHA --artifact artifacts/split-spring/report.json --arg=--suite=budgets [--arg=--gate] [--arg=--only=a,b]
Local, on a built app (never on a laptop that is in use):
  perf-budgets.py --tag T --app "<...>/cmux DEV T.app" --out DIR --json DIR/report.json
"""
import argparse, importlib.util, json, math, os, platform, re, statistics, subprocess, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from state_wait import wait_until  # noqa: E402
BUDGETS_FILE = os.path.join(HERE, "perf-budgets.json")
BASELINE_DIR = os.path.join(HERE, "perf-budgets-baseline")
REGRESSION = 0.10
_DEFAULT_SUBPROCESS_RUN = subprocess.run


def _linux_pids_have_cpu(pids, proc="/proc"):
    if not pids:
        return True
    for pid in pids:
        try:
            with open(os.path.join(proc, str(int(pid)), "stat"), "rb") as fh:
                raw = fh.read(512)
        except OSError:
            return False
        rparen = raw.rfind(b")")
        if rparen < 0:
            return False
        parts = raw[rparen + 1:].split()
        if len(parts) < 13:
            return False
        try:
            if int(parts[11]) + int(parts[12]) <= 0:
                return False
        except ValueError:
            return False
    return True

BENCHES = ["new_surfaces", "panes", "tab_switch", "palette", "sidebar", "home", "acp", "idle", "anim"]
# Benches that run only when --only names them: the default (all of BENCHES) is what stable-next's --gate step runs, and
# a bench added here is a perf cron row that warns, never a new gate row (the 2026-10-23 no-new-CI rule, since lifted).
# tab_scale, tab_close and surfaces_scale: the tabs-and-terminals-at-scale groups the perf cron's `tabs` part names.
OPT_IN_BENCHES = ["terminal_burst", "tab_scale", "tab_close", "surfaces_scale", "many_chats"]
PERF_BENCH = os.path.join(HERE, "..", "perf-bench")
# Stage rows: where a judged row's time goes (the chat composer's typing: key to page, key to edit and render done).
# Stored and shown, never gated, budgeted or written to a baseline: measurement only (no new CI gates).
# The page's own frame cadence (acp.<mode>.frame_interval), key to frame counted in those frames
# (typing.to_frame_frames), and the render-rate arms (acp.<mode>-capped / -full, and the chromium-nolimit mode with
# Chromium's frame-rate limit off) are measurement too: they say whether a page draws at the display's refresh.
STAGE_ROW_RE = re.compile(r"^acp\.([^.@]+-(capped|full|nolimit)\.[^@]+"
                          r"|[^.@]+\.(typing\.(to_listener|to_work|to_frame_frames)|frame_interval))(@|$)")
# A page that draws this much slower than the display's refresh measured a slower display than the row says: its key
# to frame rows are refused (incomplete, REFRESH-MISMATCH), never reported as that display's numbers.
REFRESH_MISMATCH = 1.25
FRAME_ROWS = ("to_frame", "to_paint")


# ---------- pure helpers (tests/test_perf_budgets.py) ----------

def pct(values, q):
    vals = sorted(v for v in values if isinstance(v, (int, float)))
    if not vals:
        return None
    k = (len(vals) - 1) * q
    lo, hi = int(k), min(int(k) + 1, len(vals) - 1)
    return vals[lo] + (vals[hi] - vals[lo]) * (k - lo)


def p50_p95(obj):
    """p50/p95 from a bench's stat dict (p50/p95, p50_ms/p95_ms, or p90 when the bench keeps no p95) or a list."""
    if obj is None:
        return None, None
    if isinstance(obj, list):
        return pct(obj, 0.5), pct(obj, 0.95)
    if isinstance(obj, (int, float)):
        return obj, obj
    if not isinstance(obj, dict):
        return None, None
    p50 = next((obj[k] for k in ("p50", "p50_ms", "median") if isinstance(obj.get(k), (int, float))), None)
    p95 = next((obj[k] for k in ("p95", "p95_ms", "p90", "p90_ms") if isinstance(obj.get(k), (int, float))), None)
    return p50, p95


def compare(rows, baseline, regression=REGRESSION):
    """Rows that regressed against baseline {name: p95}: p95 > base * (1 + regression) and p95 - base > floor."""
    out = []
    for r in rows:
        base = baseline.get(r["name"])
        if base is None or r.get("p95") is None:
            continue
        floor = r.get("floor", 1.0)
        if r["p95"] > base * (1 + regression) and r["p95"] - base > floor:
            out.append({"name": r["name"], "p95": r["p95"], "baseline": base,
                        "worse_pct": round(100 * (r["p95"] - base) / base, 1) if base else None})
    return out


def over_budget(rows):
    return [r["name"] for r in rows if r.get("p95") is not None and r.get("budget") is not None and r["p95"] > r["budget"]]


def host_class():
    chip = "unknown"
    try:
        chip = subprocess.run(["sysctl", "-n", "machdep.cpu.brand_string"], capture_output=True, text=True,
                              timeout=5).stdout.strip() or chip
    except Exception:
        pass
    major = (platform.mac_ver()[0] or "0").split(".")[0]
    return re.sub(r"[^a-z0-9]+", "-", chip.lower()).strip("-") + f"-macos{major}"


# ---------- bench runs ----------

def run_bench(name, argv, log_dir, timeout):
    log = os.path.join(log_dir, f"{name}.log")
    print(f"\n=== {name}: {' '.join(os.path.basename(a) if i == 1 else a for i, a in enumerate(argv))}", flush=True)
    start = time.time()
    try:
        with open(log, "w") as fh:
            proc = subprocess.run(argv, stdout=fh, stderr=subprocess.STDOUT, timeout=timeout, cwd=os.path.join(HERE, "../.."))
        code = proc.returncode
    except subprocess.TimeoutExpired:
        code = "timeout"
    took = round(time.time() - start, 1)
    # A bench that failed shows its launch's reason lines first: the app's own log tail, which follows them, is all
    # Chromium crash keys when the app died, and pushed the reason out of both a six and a forty line tail.
    lines = open(log, errors="replace").read().splitlines()
    tail = lines[-6:]
    if code != 0:
        said = [t for t in lines[:-6] if t.startswith("bench-launch: ")][-2:]
        said += [t[:3500] for t in lines[:-6] if t.startswith("BENCH-LAUNCH ")][-1:]  # the report: exit, crash summary
        tail = said + tail
    print(f"--- {name}: exit {code} in {took}s", *("    " + t for t in tail), sep="\n", flush=True)
    run = {"exit": code, "seconds": took, "log": log}
    if code != 0:
        # The log stays on the Mac that ran it; the uploaded JSON is all a reader off that Mac gets. A failed bench
        # carries its reason here: its FAIL rows (tab-switch-matrix, burst-bench) and its last lines.
        failed = [t[:400] for t in lines if t.startswith("FAIL")][-12:]
        run["tail"] = failed + [t[:400] for t in said + lines[-30:] if t not in failed]
    return run


# --load: the same benches under agent-like load (ask c-71825c54b5; Leo, 2026-10-29: "well somehow at "100% cpu" usage
# claude code desktop still seems fast / how does that work? how can cmux next also do that? let's do that"). The mix is
# scripts/measure/qos-load-bench.sh's: CPU spinners past every core, 2 dd writers, 2 find metadata storms, 2 readers.
# `default` runs it at the default priority (a build or tool the person started); `agent` runs it in acpmux's agent tier
# (taskpolicy -c utility -d utility, cmux#27587). Each worker is its own process group, ended after its bench.
LOAD_TIERS = {"default": [], "agent": ["taskpolicy", "-c", "utility", "-d", "utility"]}


def start_load(tier, scratch):
    """The load workers for `tier`, started and running (CPU spent, the disk writer writing); stop_load ends them."""
    os.makedirs(os.path.join(scratch, "tree"), exist_ok=True)
    tree = os.path.join(scratch, "tree")
    if not os.path.exists(os.path.join(tree, "done")):
        for i in range(500):
            with open(os.path.join(tree, f"f{i}"), "wb") as fh:
                fh.write(os.urandom(65536))
        open(os.path.join(tree, "done"), "w").close()
    prefix = LOAD_TIERS[tier]
    sh = lambda script, *args: prefix + ["/bin/sh", "-c", script, "sh", *args]  # noqa: E731
    argvs = [prefix + ["yes"] for _ in range((os.cpu_count() or 8) * 5 // 4)]
    argvs += [sh('while :; do dd if=/dev/zero of="$1/w$$" bs=1m count=256 2>/dev/null; rm -f "$1/w$$"; done', scratch)
              for _ in range(2)]
    argvs += [sh("while :; do find /System/Library /usr -type f -size +1k >/dev/null 2>&1; done") for _ in range(2)]
    argvs += [sh('while :; do cat "$1"/f* | shasum >/dev/null; done', tree) for _ in range(2)]
    procs = [subprocess.Popen(a, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
             for a in argvs]
    # The load ramped: every worker is alive, each `yes` has been scheduled (CPU time spent), and a dd writer's
    # file exists in scratch.
    spinners = [p.pid for p, a in zip(procs, argvs) if a[-1] == "yes"]

    def ramped():
        dead = [a for p, a in zip(procs, argvs) if p.poll() is not None]
        if dead:
            raise SystemExit(f"a load worker exited at start: {dead[0]}")
        if sys.platform == "linux" and subprocess.run is _DEFAULT_SUBPROCESS_RUN and os.path.isdir("/proc"):
            busy = _linux_pids_have_cpu(spinners)
        else:
            times = subprocess.run(["ps", "-o", "time=", "-p", ",".join(map(str, spinners))],
                                   capture_output=True, text=True, timeout=10).stdout.split()
            busy = len(times) == len(spinners) and all(any(c in t.replace("0", "") for c in "123456789") for t in times)
        return busy and any(name.startswith("w") for name in os.listdir(scratch))
    wait_until(ramped, f"the {tier} load to ramp", timeout=30, interval=0.2)
    return procs


def stop_load(procs, scratch):
    import signal
    for proc in procs:
        try:
            os.killpg(proc.pid, signal.SIGTERM)
        except OSError:
            pass
    for proc in procs:
        try:
            proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            pass
        # Whether or not the leader exited: a child that ignores SIGTERM would outlive it (cmux#41767 review F1).
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except OSError:
            pass
    for name in os.listdir(scratch):
        if name.startswith("w"):
            try:
                os.remove(os.path.join(scratch, name))
            except OSError:
                pass


def load(path):
    try:
        return json.load(open(path))
    except Exception:
        return None


def find_stage(table, stage, kind):
    """A tab-switch table's `stage` for switches that showed `kind`: {kind: {stage: stat}}, or a flat {stage: stat}.
    Only the scenario's own kind counts. `debug.tab_switch` files a switch under the content it showed, so a scenario
    holds other buckets too: `cold` (a tab whose surface was not alive: the pane empties now and the surface comes a
    frame later) or `?` (untagged). Reading the first bucket with the stage read `cold` as the terminal row from
    2026-11-15 (cmux#24569): the time to an empty pane, not to the terminal. A missing bucket is no value, so the
    row is incomplete rather than another bucket's number. Since cmux#71519 a cold switch is timed to the frame its
    content shows and filed under that kind with `cold_ms`, so the row holds warm and cold switches alike, as a person
    feels them (the scenario's `warm` / `cold` sub-lines split them); `cold` is left only for a switch that showed nothing."""
    if not isinstance(table, dict):
        return None
    if stage in table:
        return table[stage]
    own = table.get(kind)
    return own.get(stage) if isinstance(own, dict) else None


def rows_new_surfaces(rep):
    out = {}
    names = {"new_workspace": "cmd_n", "new_tab": "cmd_t", "new_terminal": "ctrl_backtick",
             "split_right": "cmd_d", "split_down": "cmd_shift_d"}
    for key, s in ((rep or {}).get("summary") or {}).items():
        phase, _, cmd = key.partition("/")
        if cmd in names:
            out[f"{names[cmd]}.{phase}.key_to_visible"] = (s.get("visible_p50"), s.get("visible_p95"))
    return out


def rows_surfaces_scale(rep):
    """new_surfaces rows at each grown workspace count only (`idle@10ws` -> cmd_t.idle_10ws.key_to_visible): the
    count without a suffix is new_surfaces' own row, and `@` is the perf cron's host separator."""
    return {name.replace("@", "_"): v for name, v in rows_new_surfaces(rep).items() if "@" in name}


def rows_tab_close(rep):
    """burst-bench.py's light phase: N Cmd-W on N tabs of one kind, each closing press's input to the next commit.
    A row the bench marked invalid (its burst never ran, the stream lost records) is not measured."""
    out = {}
    for row in ((rep or {}).get("phases") or {}).get("light") or []:
        scenario = str(row.get("scenario") or "")
        if not scenario.startswith("cmdw-") or row.get("invalid"):
            continue
        out[f"tab_close.{scenario[len('cmdw-'):]}.burst.input_to_commit"] = p50_p95(row.get("input_to_next_commit_ms"))
    return out


def rows_panes(rep):
    out = {}
    for s in (rep or {}).get("summary") or []:
        out[f"panes.{s.get('action')}.{s.get('layout')}.frame"] = (s.get("frames_p50_ms"), s.get("frames_p95_ms"))
    return out


def rows_tab_switch(rep):
    out = {}
    for sc in (rep or {}).get("scenarios") or []:
        stat = find_stage((sc.get("ctrl_tab") or {}).get("table"), "e2e", sc.get("kind"))
        out[f"tab_switch.{sc.get('kind')}.{sc.get('count')}.e2e"] = p50_p95(stat)
    return out


def rows_palette(rep):
    out = {}
    for name, s in ((rep or {}).get("surfaces") or {}).items():
        slug = re.sub(r"[^a-z0-9]+", "_", name.lower()).strip("_")
        out[f"palette.{slug}.key_to_frame"] = p50_p95((s.get("table") or {}).get("key"))
    return out


def rows_sidebar(rep, size):
    out = {}
    s = ((rep or {}).get("sizes") or {}).get(str(size)) or {}
    out[f"sidebar.{size}.scroll.frame"] = p50_p95((s.get("scroll") or {}).get("frames"))
    out[f"sidebar.{size}.scroll_while_ticking.frame"] = p50_p95((s.get("scroll_while_ticking") or {}).get("frames"))
    out[f"sidebar.{size}.drag.frame"] = p50_p95((s.get("drag") or {}).get("frames"))
    out[f"sidebar.{size}.workspace_switch.click_to_idle"] = p50_p95((s.get("switch") or {}).get("click_to_idle_ms"))
    ticks = s.get("ticks") or {}
    out[f"sidebar.{size}.ticking.frame"] = p50_p95(ticks.get("frames_while_ticking"))
    cpu = (ticks.get("ticking") or {}).get("cpu_pct") if isinstance(ticks.get("ticking"), dict) else None
    if isinstance(cpu, (int, float)):
        out[f"sidebar.{size}.ticking.cpu_pct"] = (cpu, cpu)
    if isinstance(ticks.get("main_ms_per_s"), (int, float)):
        out[f"sidebar.{size}.ticking.main_ms_per_s"] = (ticks["main_ms_per_s"], ticks["main_ms_per_s"])
    maps = (ticks.get("per_tick") or {}).get("row_maps")
    if isinstance(maps, (int, float)):
        out[f"sidebar.{size}.ticking.row_maps_per_tick"] = (maps, maps)
    for key, m in (s.get("switch_matrix") or {}).items():
        if isinstance(m, dict) and "input_to_idle_ms" in m:
            out[f"workspace_switch.{key}.input_to_idle"] = p50_p95(m["input_to_idle_ms"])
            out[f"workspace_switch.{key}.longest_frame"] = p50_p95(m.get("longest_frame_ms"))
            if m.get("input_to_commit_ms"):
                out[f"workspace_switch.{key}.input_to_commit"] = p50_p95(m["input_to_commit_ms"])
    return out


def rows_home(rep):
    rep = rep or {}
    return {"home.typing.key_dispatch": p50_p95((rep.get("typing") or {}).get("key_dispatch_ms")),
            "home.scroll.frame": p50_p95(rep.get("scroll"))}


def rows_acp(rep):
    out = {}
    for mode, r in ((rep or {}).get("modes") or {}).items():
        summ = r.get("summary", r) if isinstance(r, dict) else {}
        out[f"acp.{mode}.typing.to_frame"] = p50_p95(summ.get("typing_to_frame"))
        out[f"acp.{mode}.typing.to_paint"] = p50_p95(summ.get("typing_to_paint"))
        for stage in ("to_listener", "to_work"):
            stats = summ.get(f"typing_{stage}")
            # typingSummary gives zeros for a stage with no samples (a build before the stage marks): no row.
            if isinstance(stats, dict) and stats.get("max_ms") == 0:
                stats = None
            if stats is not None:
                out[f"acp.{mode}.typing.{stage}"] = p50_p95(stats)
        cadence = summ.get("frame_interval")
        if isinstance(cadence, dict) and finite(cadence.get("p50_ms")) and cadence["p50_ms"] > 0:
            out[f"acp.{mode}.frame_interval"] = p50_p95(cadence)
            frame = out[f"acp.{mode}.typing.to_frame"]
            if frame is not None and all(finite(v) for v in frame):
                # Key to frame in frames of the page's own cadence (goal typing-latency: at most 2).
                out[f"acp.{mode}.typing.to_frame_frames"] = tuple(round(v / cadence["p50_ms"], 2) for v in frame)
        for arm, a in (summ.get("rate_arms") or {}).items():
            if not isinstance(a, dict):
                continue
            for stage in ("to_frame", "to_work"):
                if a.get(f"typing_{stage}") is not None:
                    out[f"acp.{mode}-{arm}.typing.{stage}"] = p50_p95(a.get(f"typing_{stage}"))
            if isinstance(a.get("frame_interval"), dict):
                out[f"acp.{mode}-{arm}.frame_interval"] = p50_p95(a["frame_interval"])
    return out


def finite(value):
    return type(value) in (int, float) and math.isfinite(value)


def display_refresh_ms(out_dir):
    """The measure display's refresh, from split-spring.sh's display.txt in the bench's --out (`ready ID MS ...`, the
    virtual display's measured interval); None for the real display or no file."""
    try:
        with open(os.path.join(out_dir, "display.txt")) as f:
            words = f.read().split()
    except OSError:
        return None
    try:
        ms = float(words[2]) if len(words) > 2 and words[0] == "ready" else None
    except ValueError:
        return None
    return ms if ms and math.isfinite(ms) and ms > 0 else None


def refresh_mismatches(values, refresh_ms):
    """The judged acp modes whose page drew slower than REFRESH_MISMATCH x the display's refresh: their key to frame
    and paint rows are refused (goal typing-latency: "fail any run whose page draws slower than the display"). The rows
    that do not depend on the refresh (to_listener, to_work) stay. Returns the incomplete entries; edits `values`."""
    if not refresh_ms:
        return []
    out = []
    for name, stat in sorted(values.items()):
        m = re.fullmatch(r"acp\.([^.@-]+)\.frame_interval(@[^@]*)?", name)
        if not m or not stat or not finite(stat[0]) or stat[0] <= REFRESH_MISMATCH * refresh_ms:
            continue
        mode, suffix = m.group(1), m.group(2) or ""
        for row in FRAME_ROWS + ("to_frame_frames",):
            values.pop(f"acp.{mode}.typing.{row}{suffix}", None)
        why = f"REFRESH-MISMATCH: the {mode} page drew every {stat[0]} ms on a {refresh_ms} ms display"
        out.extend({"name": f"acp.{mode}.typing.{row}{suffix}", "reason": why} for row in FRAME_ROWS)
    return out


def rows_terminal_burst(rep):
    """tab-churn-bench.py summary: open and close key to visible at each tab count, the terminal burst's first and last
    third, closing the burst (key to the pane's new selection), and the burst's growth (last third p50 / first third)."""
    out = {}
    for step, s in ((rep or {}).get("summary") or {}).items():
        if not isinstance(s, dict):
            continue
        if step == "new_terminal":
            for part in ("first", "last"):
                out[f"terminal_burst.new_terminal.{part}.key_to_visible"] = p50_p95(s.get(part))
            if isinstance(s.get("growth"), (int, float)):
                out["terminal_burst.new_terminal.growth"] = (s["growth"], s["growth"])
        elif step == "close_terminal":
            out["terminal_burst.close_terminal.key_to_state"] = p50_p95(s.get("visible_ms"))
        else:
            action, _, count = step.partition("@")
            out[f"terminal_burst.{action}.{count}.key_to_visible"] = p50_p95(s.get("visible_ms"))
    return out


def rows_many_chats(rep):
    """bench_power.py many-chats: the app's main-thread busy % and the window's stalls (one value each: p50 = p95)."""
    out = {}
    for result in (rep or {}).get("results") or []:
        if result.get("label") != "many-chats":
            continue
        rows = result.get("many_chats") or {}
        for key, name in (("main_thread_pct", "main_thread_pct"), ("hangs_over_100ms", "hangs_over_100ms"),
                          ("hangs_over_250ms", "hangs_over_250ms"), ("hang_max_ms", "hang_max_ms"),
                          ("hidden_push_bytes_per_s", "hidden_push_bytes_per_s")):
            if isinstance(rows.get(key), (int, float)):
                out[f"many_chats.{name}"] = (rows[key], rows[key])
    return out


def rows_idle(rep):
    out = {}
    for name, sc in ((rep or {}).get("scenarios") or {}).items():
        app = [p for p in sc.get("processes") or [] if p.get("kind") == "app"]
        if app:
            cpu = app[0].get("cpu_percent")
            out[f"idle.{name}.app_cpu_pct"] = (cpu, cpu)
    return out


def profile_splits(out):
    """Framework vs our main-thread time for each profile the benches left (perf-profile-split.py)."""
    import glob
    spec = importlib.util.spec_from_file_location("perf_profile_split", os.path.join(HERE, "perf-profile-split.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    found = sorted(glob.glob(os.path.join(out, "sidebar", "traces", "*.trace"))) + sorted(glob.glob(os.path.join(out, "panes", "sample-*.txt")))
    result = {}
    for path in found:
        name = os.path.basename(path).rsplit(".", 1)[0]
        try:
            result[name] = mod.split(path)
        except Exception as exc:
            result[name] = {"error": repr(exc)}
        r = result[name]
        print(f"PERF-PROFILE-SPLIT {name} framework {r.get('framework_pct')} % ours {r.get('ours_pct')} % "
              f"{json.dumps(r.get('busy_pct'))}", flush=True)
        for bucket, frames in (r.get("top_frames") or {}).items():
            print(f"PERF-PROFILE-TOP {name} {bucket}: " + "; ".join(f"{n} x{c}" for n, c in frames[:4]), flush=True)
    return result


def animation_budgets():
    """`animations` rows of scripts/perf-bench/budgets.json (budget.py animation_budgets), as
    {row name: spec}; none when the file has no such key."""
    try:
        if PERF_BENCH not in sys.path:  # budget.py imports its siblings (spinners) by name
            sys.path.insert(0, PERF_BENCH)
        spec = importlib.util.spec_from_file_location("perf_bench_budget", os.path.join(PERF_BENCH, "budget.py"))
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        entries = mod.animation_budgets()
    except (OSError, SystemExit, AttributeError, ImportError):
        return {}
    return {f"anim.{e['anim']}.{e['metric']}": {"p95": e["limit"], "unit": "frames" if e["metric"] == "dropped" else "ms",
                                                "floor": 1.0, "what": f"animation {e['anim']}: {e['metric']}",
                                                "enforce": bool(e.get("enforce"))} for e in entries}


def rows_anim(rep):
    """anim-perf-terminal.py summary rows: frame p50/p95 per animation, and each metric its budgets name."""
    out = {}
    for s in (rep or {}).get("summary") or []:
        name = s.get("anim")
        if not name:
            continue
        out[f"anim.{name}.frame"] = (s.get("p50_ms"), s.get("p95_ms"))
        for metric in ("dropped", "main_ms_max", "over_8_33", "main_ms_p95"):
            if isinstance(s.get(metric), (int, float)):
                out[f"anim.{name}.{metric}"] = (s[metric], s[metric])
    return out


def budget_for(name, budgets):
    name = name.split("@", 1)[0]  # a --load phase's row keeps its interaction's budget
    anim = budgets.get("_animations", {}).get(name)
    if anim:
        return anim
    for pattern, spec in budgets["rows"].items():
        if re.fullmatch(pattern, name):
            return spec
    return {}


def incomplete_rows(rows, baseline, manifest, only):
    """Return missing-data reasons for the requested benchmark parts.

    The baseline expands the manifest's patterns into concrete row names. This lets a
    renamed or newly added row fail closed without hard-coding every dynamic sidebar
    size in the runner. The manifest still catches a zero-row or schema-shape failure
    when no previous baseline contains a name to expand.
    """
    selected = [pattern for part in only for pattern in manifest.get(part, [])]
    current = {row.get("name"): row for row in rows if row.get("name")}
    missing = []
    for name in sorted(baseline):
        if selected and not any(re.fullmatch(pattern, name) for pattern in selected):
            continue
        sample = current.get(name)
        if sample is None or sample.get("p95") is None:
            missing.append({"name": name, "reason": "missing current p95"})
    # A baseline with at least one concrete row for a benchmark part is the
    # source of truth for that part's shape. Older baselines can legitimately
    # contain only one family (for example the sidebar switch row); requiring
    # every manifest family in that case would turn an otherwise concrete
    # current-value check into a false incomplete result. A part with no
    # baseline rows still needs its manifest families to prove that the bench
    # produced data at all.
    baseline_parts = {
        part for part in only
        if any(any(re.fullmatch(pattern, name) for pattern in manifest.get(part, []))
               for name in baseline)
    }
    for part in only:
        if part in baseline_parts:
            continue
        for pattern in manifest.get(part, []):
            matched = [name for name in current if re.fullmatch(pattern, name)]
            if not matched or not any(current[name].get("p95") is not None for name in matched):
                # A part with no baseline rows still needs this manifest-level
                # reason so a new baseline cannot be written from a partial run.
                missing.append({"name": pattern, "reason": "manifest row not measured"})
    return missing


def completeness_counts(rows, baseline, manifest, only, incomplete, regressed):
    """Summarize the manifest coverage in the JSON receipt.

    Concrete names in a baseline are the expected rows for that host. When no
    baseline exists, the manifest patterns are the expected entries instead.
    """
    selected = [pattern for part in only for pattern in manifest.get(part, [])]
    measured_names = {row.get("name") for row in rows if row.get("name") and row.get("p95") is not None}
    expected_names = {name for name in baseline
                      if not selected or any(re.fullmatch(pattern, name) for pattern in selected)}
    if expected_names:
        expected = len(expected_names)
        measured = len(expected_names & measured_names)
    else:
        matched = {pattern for pattern in selected
                   if any(re.fullmatch(pattern, name) for name in measured_names)}
        expected = len(selected)
        measured = len(matched)
    incomplete_names = {item["name"] for item in incomplete}
    return {"expected": expected,
            "measured": measured,
            "unsupported": 0,
            "failed": len(regressed),
            "incomplete": len(incomplete_names)}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--tag", required=True)
    ap.add_argument("--app", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--json")
    ap.add_argument("--only", default=",".join(BENCHES))
    ap.add_argument("--sidebar-size", type=int, default=400)
    ap.add_argument("--sidebar-tickers", type=int, default=15, help="ticking (agent-like) workspaces in the sidebar bench")
    ap.add_argument("--sidebar-scenarios", default="ticks,scroll,scroll_ticking,switch,switch_matrix,drag")
    ap.add_argument("--acp-rows", type=int, default=5000, help="seeded rows for native transcript scroll measurements")
    ap.add_argument("--acp-fling-seconds", type=float, default=3, help="duration of the native transcript traversal")
    ap.add_argument("--acp-modes", default="own,chromium", help="agent-engine-bench modes (chromium-nolimit: Chromium with its frame-rate limit off)")
    ap.add_argument("--acp-rate-arms", action="store_true", help="also type at the WebKit page's capped and full render rates")
    ap.add_argument("--scroll-target-hz", type=float, help="target refresh rate for transcript and sidebar dropped slots")
    ap.add_argument("--gate", action="store_true")
    ap.add_argument("--baseline", help="baseline JSON (default: perf-budgets-baseline/<host class>.json)")
    ap.add_argument("--write-baseline")
    ap.add_argument("--reference", action="append", default=[],
                    help="a perf-budgets --json report of an earlier run (repeatable): the baseline of a host class "
                         "with no stored file, from the newest reports of the same class")
    ap.add_argument("--bench-timeout", type=int, default=900)
    ap.add_argument("--raw", default="", help="benches whose whole report goes into the --json result (under raw)")
    ap.add_argument("--palette-rounds", type=int, default=6, help="palette opens per command (6: the budget gate's)")
    ap.add_argument("--load", default="",
                    help="phases to run every bench in: idle, default (agent-like load at the default priority) and "
                         "agent (the same load in acpmux's agent tier); rows get @<phase>. Empty: idle only, no suffix")
    ap.add_argument("--profile", action="store_true",
                    help="also profile the sidebar (Time Profiler: scroll, ticks, switch, row drag) and the panes "
                         "(sample: split, New Column, divider drag) and split main-thread time into framework and our work")
    opts, _ = ap.parse_known_args()
    os.makedirs(opts.out, exist_ok=True)
    budgets = json.load(open(BUDGETS_FILE))
    budgets["_animations"] = animation_budgets()
    only = [b for b in opts.only.split(",") if b]
    py = sys.executable
    S = lambda f: os.path.join(HERE, f)  # noqa: E731
    o = lambda f: os.path.join(opts.out, f)  # noqa: E731
    common = ["--tag", opts.tag, "--app", opts.app]
    plan = {
        "new_surfaces": ([py, S("instant-new-surfaces-bench.py"), *common, "--runs", "10",
                          "--out", o("new_surfaces"), "--json", o("new_surfaces.json")], "new_surfaces.json", rows_new_surfaces),
        "panes": ([py, S("pane-perf-terminal.py"), *common, "--layouts", "4x2", "--rounds", "2",
                   "--actions", "split,close,column,zoom" + (",drag" if opts.profile else ""),
                   *(["--sample", "4x2:split,4x2:column,4x2:drag"] if opts.profile else []),
                   "--out", o("panes"), "--json", o("panes.json")],
                  "panes.json", rows_panes),
        "tab_switch": ([py, S("tab-switch-matrix.py"), *common, "--kinds", "terminal,chromium", "--counts", "10",
                        "--switches", "30", "--out", o("tab_switch"), "--json", o("tab_switch.json")],
                       "tab_switch.json", rows_tab_switch),
        "tab_scale": ([py, S("tab-switch-matrix.py"), *common, "--kinds", "terminal", "--counts", "2,30",
                       "--switches", "30", "--out", o("tab_scale"), "--json", o("tab_scale.json")],
                      "tab_scale.json", rows_tab_switch),
        "tab_close": ([py, S("burst-bench.py"), "--app", opts.app, "--no-stress", "--scenarios", "cmdw-terminal,cmdw-chat",
                       "--presses", "20", "--out", o("tab_close")], os.path.join("tab_close", "report.json"), rows_tab_close),
        "surfaces_scale": ([py, S("instant-new-surfaces-bench.py"), *common, "--commands", "new_tab,new_terminal",
                            "--phases", "idle", "--arms", "warm", "--workspaces", "10,30", "--runs", "10",
                            "--out", o("surfaces_scale"), "--json", o("surfaces_scale.json")],
                           "surfaces_scale.json", rows_surfaces_scale),
        "palette": ([py, S("palette-open-stages.py"), *common, "--rounds", str(opts.palette_rounds), "--no-gate",
                     "--out", o("palette"), "--json", o("palette.json")], "palette.json", rows_palette),
        "sidebar": ([py, S("sidebar-stress-bench.py"), *common, "--sizes", str(opts.sidebar_size), "--stop",
                     "--tickers", str(opts.sidebar_tickers), "--scenarios", opts.sidebar_scenarios,
                     *(["--target-hz", str(opts.scroll_target_hz)] if opts.scroll_target_hz is not None else []),
                     *([] if opts.profile else ["--no-trace"]), "--out", o("sidebar")], os.path.join("sidebar", "results.json"),
                    lambda r: rows_sidebar(r, opts.sidebar_size)),
        "home": ([py, S("home-perf.py"), *common, "--out", o("home.json")], "home.json", rows_home),
        "acp": ([py, S("agent-engine-bench.py"), *common, "--modes", opts.acp_modes,
                 *(["--rate-arms"] if opts.acp_rate_arms else []), "--chats", "2", "--flings", "1",
                 "--rows", str(opts.acp_rows), "--fling-seconds", str(opts.acp_fling_seconds),
                 *(["--target-hz", str(opts.scroll_target_hz)] if opts.scroll_target_hz is not None else []),
                 "--out", o("acp"), "--json", o("acp.json")], "acp.json", rows_acp),
        "anim": ([py, S("anim-perf-terminal.py"), *common, "--rounds", "2", "--out", o("anim"), "--json", o("anim.json")],
                 "anim.json", rows_anim),
        "terminal_burst": ([py, S("tab-churn-bench.py"), *common, "--cycles", "12", "--terminals", "30",
                  "--out", o("terminal_burst"), "--json", o("terminal_burst.json")], "terminal_burst.json",
                           rows_terminal_burst),
        "many_chats": ([py, S("bench_power.py"), "--app", opts.app, "--scenarios", "many-chats",
                        "--out", o("many_chats.json"), "--md", o("many_chats.md")], "many_chats.json", rows_many_chats),
        "idle": ([py, S("bench_idle.py"), *common, "--scenarios", "terminals,chromium-static", "--settle", "15",
                  "--measure", "30", "--no-fail", "--label", "budgets", "--out", o("idle")], None, rows_idle),
    }
    runs, values = {}, {}
    phases = [p for p in opts.load.split(",") if p] or [""]
    if any(p not in ("idle", "", *LOAD_TIERS) for p in phases):
        sys.exit(f"perf-budgets: --load takes idle, default and agent, not {opts.load}")
    base_plan = plan
    for phase in phases:
        if phase:
            # Each phase writes under its own folder, so the reports of one bench never overwrite each other.
            sub = os.path.join(opts.out, phase)
            plan = {k: ([a.replace(opts.out, sub, 1) if a.startswith(opts.out) else a for a in argv], report, mapper)
                    for k, (argv, report, mapper) in base_plan.items()}
        run_phase(phase, only, plan, opts, runs, values)
    finish(opts, budgets, only, runs, values)


def prepare_outputs(argv, report_path):
    """Make the folders a bench writes into: its `--out` folder, or the parent of its `--out` when that is the bench's
    report file (home-perf.py writes one JSON file at --out). Making the report path itself a folder had home-perf.py
    end in IsADirectoryError after measuring, so the home rows were never read (cmux#24569). An empty folder an older
    run left at the report path goes, so the bench can write its file there."""
    for flag, value in zip(argv, argv[1:]):
        if flag != "--out":
            continue
        if report_path and os.path.abspath(value) == os.path.abspath(report_path):
            if os.path.isdir(value) and not os.listdir(value):
                os.rmdir(value)
            os.makedirs(os.path.dirname(os.path.abspath(value)), exist_ok=True)
        else:
            os.makedirs(value, exist_ok=True)


def run_phase(phase, only, plan, opts, runs, values):
    """Run each bench of `only` once in `phase` (idle, or under that tier's load), its rows suffixed `@phase`."""
    out = os.path.join(opts.out, phase) if phase else opts.out
    o = lambda f: os.path.join(out, f)  # noqa: E731
    suffix = f"@{phase}" if phase else ""
    scratch = os.path.join(opts.out, "load-scratch")
    os.makedirs(scratch, exist_ok=True)
    for name in only:
        argv, report, mapper = plan[name]
        # Some benches open files in their --out without making it.
        prepare_outputs(argv, o(report) if report else None)
        if not os.path.exists(argv[1]):  # a bench another lane adds (anim-perf) on a checkout without it
            print(f"\n=== {name}: {os.path.basename(argv[1])} is not in this checkout; its rows stay n/a", flush=True)
            continue
        os.makedirs(out, exist_ok=True)
        procs = start_load(phase, scratch) if phase in LOAD_TIERS else []
        try:
            runs[name + suffix] = run_bench(name + suffix.replace("@", "-"), argv, out, opts.bench_timeout)
        finally:
            stop_load(procs, scratch)
        name = name + suffix
        if report is None:  # bench_idle names its file after the sha and label
            found = sorted(f for f in os.listdir(o("idle")) if f.endswith("-idle-budgets.json")) if os.path.isdir(o("idle")) else []
            report = os.path.join("idle", found[-1]) if found else "idle/missing.json"
        runs[name]["report"] = o(report)
        try:
            values.update({row + suffix: v for row, v in mapper(load(o(report))).items()})
        except Exception as exc:  # a report from an older build with another shape: its rows stay n/a
            runs[name]["map_error"] = repr(exc)


def class_baseline(cls, base_path, references):
    """This host class's baseline p95s and where they came from: the stored file, else the newest values of
    the --reference reports measured on the same class (each row from the newest report that has it). A
    report of another class, or one with no class, is never used: p95s do not compare across chips."""
    stored = (load(base_path) or {}).get("p95") or {}
    if stored:
        return stored, base_path
    same = []
    for path in references or []:
        report = load(path) or {}
        if report.get("host_class") == cls and isinstance(report.get("rows"), list):
            stamp = report.get("measured_at") or ""
            same.append((stamp, os.path.getmtime(path) if os.path.exists(path) else 0, path, report))
    p95, used = {}, []
    for _, _, path, report in sorted(same, reverse=True):
        fresh = {r["name"]: r["p95"] for r in report["rows"]
                 if isinstance(r, dict) and r.get("name") and isinstance(r.get("p95"), (int, float))
                 and not STAGE_ROW_RE.match(r["name"]) and r["name"] not in p95}
        if fresh:
            p95.update(fresh)
            used.append(path)
    return p95, ",".join(used) or base_path


def finish(opts, budgets, only, runs, values):
    profile_split = profile_splits(opts.out) if opts.profile else None

    # A page that drew slower than the display: its key to frame rows are refused before the rows are made.
    mismatched = refresh_mismatches(values, display_refresh_ms(opts.out))
    rows = []
    for name, (p50, p95) in sorted(values.items()):
        spec = {} if STAGE_ROW_RE.match(name) else budget_for(name, budgets)
        rows.append({"name": name, "p50": None if p50 is None else round(p50, 2),
                     "p95": None if p95 is None else round(p95, 2), "budget": spec.get("p95"),
                     "unit": spec.get("unit", "ms"), "floor": spec.get("floor", 1.0), "interaction": spec.get("what")})

    cls = host_class()
    base_path = opts.baseline or os.path.join(BASELINE_DIR, f"{cls}.json")
    baseline, base_source = class_baseline(cls, base_path, getattr(opts, "reference", None))
    regressed = compare([r for r in rows if not STAGE_ROW_RE.match(r["name"])], baseline)
    over = over_budget(rows)
    incomplete = []
    if opts.gate and not baseline:
        incomplete.append({"name": "baseline", "reason": f"no baseline p95 rows for host class {cls}"})
    incomplete.extend(mismatched)
    incomplete.extend(incomplete_rows(rows, baseline, budgets.get("expected", {}), only))
    counts = completeness_counts(rows, baseline, budgets.get("expected", {}), only, incomplete, regressed)

    print(f"\n# cmux-next perf budgets, {cls} ({platform.node()}), tag {opts.tag}\n")
    print("| row | p50 | p95 | budget p95 | baseline p95 | |\n|---|---|---|---|---|---|")
    reg_names = {r["name"] for r in regressed}
    for r in rows:
        f = lambda v: "n/a" if v is None else f"{v}"  # noqa: E731
        mark = "REGRESSED" if r["name"] in reg_names else ("over budget" if r["name"] in over else "")
        print(f"| {r['name']} | {f(r['p50'])} | {f(r['p95'])} | {f(r['budget'])} | {f(baseline.get(r['name']))} | {mark} |")
    print(f"\nPERF-BUDGETS rows={len(rows)} measured={sum(r['p95'] is not None for r in rows)} "
          f"over_budget={len(over)} regressed={len(regressed)} incomplete={len(incomplete)} "
          f"baseline={'yes' if baseline else 'none'} expected={counts['expected']} "
          f"measured={counts['measured']} unsupported={counts['unsupported']} failed={counts['failed']}")
    for r in regressed:
        print(f"PERF-BUDGETS-REGRESSION {r['name']} p95 {r['p95']} vs baseline {r['baseline']} (+{r['worse_pct']} %)")
    for r in incomplete:
        print(f"PERF-BUDGETS-INCOMPLETE {r['name']}: {r['reason']}")

    result = {"tag": opts.tag, "host_class": cls, "host": platform.node(), "baseline_file": base_source if baseline else None,
              "measured_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
              "rows": rows, "regressed": regressed, "over_budget": over, "incomplete": incomplete,
              "counts": counts, "runs": runs,
              "raw": {name: load(run["report"]) for name, run in runs.items()
                      if name.split("@", 1)[0] in opts.raw.split(",") and run.get("report")},
              "profile_split": profile_split}
    if opts.json:
        os.makedirs(os.path.dirname(os.path.abspath(opts.json)), exist_ok=True)
        json.dump(result, open(opts.json, "w"), indent=1)
    if opts.write_baseline and incomplete:
        print("PERF-BUDGETS-BASELINE refused: the run is incomplete; provide measured rows for every expected entry")
    elif opts.write_baseline:
        json.dump({"host_class": cls, "p95": {r["name"]: r["p95"] for r in rows
                                                if r["p95"] is not None and not STAGE_ROW_RE.match(r["name"])}},
                  open(opts.write_baseline, "w"), indent=1, sort_keys=True)
    if opts.gate and not baseline:
        print(f"PERF-BUDGETS-GATE no baseline for host class {cls}: no {base_path} and no --reference report "
              f"of that class: incomplete")
    elif opts.gate:
        print(f"PERF-BUDGETS-GATE host class {cls} compared against {base_source}")
    sys.exit(1 if opts.gate and (regressed or incomplete) else 0)


if __name__ == "__main__":
    main()
