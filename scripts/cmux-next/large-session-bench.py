#!/usr/bin/env python3
"""Large-session stress check: one build, a small session and a large one on the same Mac, compared.

Aziz, 2026-12-06: a hand-run session of 1,449 workspaces, about 250 Codex chats and 2,953 browser tabs showed costs no
check had caught: one new tab re-ran work for every sidebar row, a new workspace took longer the more there were, the
first window frame took 4.4 s with 1,484 workspaces against 2.4 s with 33, and the daemon wrote megabytes a second while
nothing happened. This is that session, shorter, with no model: every agent is `cmux-mock-codex` (the product's own
stand-in, run by acpmux through its Codex bridge; `cmux dev stress-mock`).

Two arms, the same app and the same Mac, small first (the control), then large:
  small  --small-workspaces (30) workspaces, --small-agents (4) of them mock Codex chats
  large  --large-workspaces (1500) workspaces, --large-agents (200) of them mock Codex chats
  huge   --arms small,large,huge: --huge-workspaces (15000), launched on the saved-session fixture
         (scripts/perf-bench/session_fixture.py, cmux#76418); without that file the arm does not run and says so
The other workspaces are agent chats on fixture lanes (scale-fixture-bench.py's seed: `debug.scale_fixture`, 5 Chiefs),
and a share of them get a tab or pane of another kind (large_session_kinds.py's mix).

Per arm, in order:
  launch   a fresh tagged bench app (bench_launch.py); a 400 ms `debug.stall` proves the watchdog sees a block
  seed     the mock chats (`cmux dev stress-mock seed`) and the lane chats (`agent.openSessionWorkspace`), timed; the
           size is what the app's own topology lists afterwards. `seed.work`: the sidebar's list reloads (by caller,
           and by reason when the app counts that), layout rows and rows sent to the layout, in all and per workspace
           the seed made, and what the launch had counted before it; reported, no bound
  idle     --idle-seconds with no input: the app's and the daemon's CPU, bytes written, stalls (`cmux app perf doctor`)
  actions  each scripted action --rounds times, alone: new workspace, close workspace, new tab, close tab, a new agent
           chat tab in a workspace that is not on screen, split, close pane, switch workspace, rename, one agent event.
           Per action: the sidebar's work counters (`debug.sidebar_perf`), the main-thread task runs by owner
           (`perf.record`), the stalls and the longest main-thread gap (`debug.hangs`) and the call's wall time
  load     --load-chat-tabs (5) new agent chat tabs in that off-screen workspace while the mock chats stream turns, a
           few seconds apart, each charged the stalls that began within 1.5 s of its call: the stall of 2026-12-06 as
           keys-test measured it on the person's session (715 to 1,327 ms per tab). `repro.reproduced` says whether
           this build shows it
  kinds    a row per kind of tab, pane and structure the app lists (and large_session_kinds.py's others)
  bursts   a power user's actions back to back for --burst-seconds each: keys, resize, sidebar, mixed
  churn    --churn-seconds while the mock chats take turns (`stress-mock run`), lanes flip and the sidebar scrolls:
           stall ms per minute and stalls over 250 ms (`app.hangs`), frames, the processes' CPU and bytes written
  agents   the mock chats' turns: one that failed or was cut is a dead agent. Their processes are counted too, and one
           that ended is not a death (acpmux stops an idle chat's process and starts it on the next prompt)
  relaunch quit keeping the layout, launch again on the saved session: the first window frame and the restored count
           (`launch-times.jsonl`), then the mock chats are cleared and the app quits

Every action is checked, not trusted: a reply that is a refusal fails its row, and so does a row whose effect is not in
the app's topology afterwards (the tab, pane or workspace count of the workspace it was aimed at). The two workspaces
the phases work on (the bench one on screen, the far one off it) are looked for before each phase; one that is gone is
a failure (`targets_lost`). A focused close is sent only for what was just made. Stalls are read from the watchdog's
journal by sequence number (`debug.hangs` `after`), at the threshold every shipped build has (50 ms): no count is the
difference of two readings, and a journal that could not be read gives "not measured", never zero.

The verdict compares the arms. Counts do not depend on the Mac, so they decide it: an action's count in the large arm
may be at most COUNT_FACTOR x the small arm's + COUNT_SLACK (an action must cost what it changes, not what the session
holds); `count_rows` carries every compared count whatever the verdict. One row of it is not like for like and has
its own rule: `switch` alternates the far workspace and the bench one, which in the small arm are in view together and
in the large arm are many viewports apart, so the large arm's switch must set up the rows at its destination whatever
the app does. For `switch`'s `row_configures` the allowance adds one window of rows W, measured in the large arm from
the app's own `debug.sidebar_rows` (the rows the window's sidebar holds views for at one place: those in view and its
overscan): COUNT_FACTOR x small + COUNT_SLACK + W, with `window_rows` and `window_rows_source` in the row; when W can
not be read the row keeps the plain bound and says why. Large against huge compares two far switches and keeps the
plain bound. A row's `counts` also carries counters no bound judges (`bound.reported` in the report: `layout_seeds`,
`layout_rows_sent`, and every key that starts with `list_reloads@` or `reload_full@`, kept under the app's own name);
the judged names are `bound.judged`. Timed rows are reported as large / small and
never decide the verdict. `blind`: the watchdog missed the probe, the large arm did not reach half its workspaces, no
mock chat finished a turn, or the run did not do what its rows say (`harness_failures`: a refused or effectless action,
a lost target, a refused burst step). `skipped` (fail open): no GUI session, or the app did not come up for a reason of
the host's.

It never blocks anything: exit 0 whatever the verdict, unless --gate (then `fail` and `crashed` exit 1, `blind` 2).
Only on a fleet GUI Mac that nobody uses, never on a person's Mac (it opens over a thousand workspaces):
  cmux-ci run --class exclusive --measurement --label measure --display --script scripts/measure/split-spring.sh \\
    --ref SHA --artifact artifacts/split-spring/report.json --arg=--config=bench --arg=--suite=large-session
It ends only the processes it started, by their PIDs; it never ends a process found by a name.
"""

from __future__ import annotations

import argparse, importlib.util, json, os, shutil, subprocess, sys, threading, time, uuid
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, HERE)

PROBE_MS = 400
# An action's count in the large arm may be this many times the small arm's, plus this many: the proposed bound.
COUNT_FACTOR, COUNT_SLACK = 2.0, 16.0
# The sidebar counters that count rows or passes (never time): what "work per action" is read from, and with
# `main_task_runs` the names the bound judges (count_rows).
COUNTERS = ("rebuilds", "section_sets", "list_reloads", "row_patches", "row_configures", "row_maps", "rows_made",
            "rows_walked", "layout_rows", "row_cache_rows", "row_frames", "row_invalidations", "ffi_calls", "row_batch_runs")
# Counters a row carries beside those, which no bound judges: reported, so a run says what a list reload cost and why.
# A key that starts with one of REPORTED_PREFIXES is kept under its own name (the app counts those by caller or by
# reason: `list_reloads@<file>:<line>`, `reload_full@<reason>`), so the app's next such key needs no change here.
REPORTED_COUNTERS = ("layout_seeds", "layout_rows_sent")
REPORTED_PREFIXES = ("list_reloads@", "reload_full@")
# What the seed reports of the sidebar's work per workspace it made (seed_work), with every REPORTED_PREFIXES key.
SEED_COUNTERS = ("list_reloads", "layout_rows", "layout_rows_sent", "layout_seeds")
ACTIONS = ("new_workspace", "close_workspace", "new_tab", "close_tab", "new_page_tab", "close_page_tab", "new_chat_tab",
           "close_chat_tab", "split",
           "close_pane", "switch", "rename", "agent_event", "sidebar_scroll")
MOCK_NAME = "cmux-mock-codex"
# Main-task owners the 2026-12-06 session named: their runs are reported per action beside the total.
WATCHED_OWNERS = ("AgentPaneLinkPlaces", "Control.frames", "SidebarSectionsPass", "daemon.store.drain")
# The watchdog's threshold in every shipped build (MainThreadWatchdog): the journal the person's session was read from.
HANG_THRESHOLD_MS = 50
# The journal is a ring of this many records (HangLog): a window that may hold more is read while it runs.
HANG_RING = 128
# The stall of 2026-12-06 (keys-test on the 1,451-workspace session): one new agent chat tab in a workspace that is not
# on screen stalled the main thread 715 to 1,327 ms in all, the stalls that began within 1.5 s of the call. A run whose
# large arm stalls at least REPRO_FLOOR_MS per chat tab (the median of its steps) reproduces it; a fixed build does not.
# stalled beyond what the same stretch of streaming stalls with no tab made (the control window)
REPRO_REAL_MS = (715, 1327)
REPRO_FLOOR_MS = 350
STALL_BEFORE_NS, STALL_AFTER_NS = 50e6, 1500e6


def load(name: str):
    """A sibling script as a module (its file name has hyphens)."""
    spec = importlib.util.spec_from_file_location(name.replace("-", "_"), os.path.join(HERE, name + ".py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def number(value):
    return float(value) if isinstance(value, (int, float)) and not isinstance(value, bool) else None


def prefixed(counters) -> list:
    """The keys of `counters` that start with one of REPORTED_PREFIXES, sorted (pure)."""
    return sorted(key for key in (counters if isinstance(counters, dict) else {}) if isinstance(key, str) and key.startswith(REPORTED_PREFIXES))


def per_action(counters: dict, rounds: int) -> dict:
    """The counted work of one action: each kept counter over the rounds it ran (pure). Kept: COUNTERS (the judged
    names), REPORTED_COUNTERS and every key with a REPORTED_PREFIXES prefix (both reported only)."""
    rounds = max(1, rounds)
    keys = COUNTERS + REPORTED_COUNTERS + tuple(prefixed(counters))
    return {key: round(number(counters.get(key)) / rounds, 2) for key in keys if number(counters.get(key)) is not None}


def seed_work(counters, made, launch=None) -> dict:
    """The sidebar's counted work while the session was seeded, as totals and per workspace the seed made (pure):
    SEED_COUNTERS and every REPORTED_PREFIXES key of `counters` (`debug.sidebar_perf`, cleared before the seed and read
    after it and its settle). `launch` is what the counters held when they were cleared: the app's work from its start
    to the seed, as totals. A reply that is a refusal gives `error` and no number. Reported, never judged."""
    if refusal(counters):
        return {"error": f"debug.sidebar_perf: {refusal(counters)}"[:300]}
    made = max(1, int(number(made) or 0))

    def totals(reply) -> dict:
        return {key: number(reply.get(key)) for key in SEED_COUNTERS + tuple(prefixed(reply)) if number(reply.get(key)) is not None}

    work = {"workspaces": made, "totals": totals(counters)}
    work["per_workspace"] = {key: round(value / made, 4) for key, value in work["totals"].items()}
    if isinstance(launch, dict) and not refusal(launch):
        work["launch_totals"] = totals(launch)
    return work


def main_task_runs(record: dict) -> dict:
    """{"total": runs, "owners": {owner: runs}} of `perf.record`'s `stall.main_task` spans (pure)."""
    owners: dict = {}
    for span in (record or {}).get("spans") or []:
        if isinstance(span, dict) and span.get("name") == "stall.main_task":
            owner = str(span.get("detail") or "?").replace("owner=", "", 1)
            owners[owner] = owners.get(owner, 0) + int(span.get("count") or 0)
    top = dict(sorted(owners.items(), key=lambda item: -item[1])[:40])
    return {"total": sum(owners.values()), "owners": top}


def watched_runs(owners: dict, rounds: int) -> dict:
    """Per action, the runs of each of WATCHED_OWNERS among `owners` (pure)."""
    return {name: round(sum(n for owner, n in owners.items() if name in owner) / max(1, rounds), 2) for name in WATCHED_OWNERS}


def ratio(large, small):
    """large / small to 2 decimals, None when either is missing or small is 0 (pure)."""
    large, small = number(large), number(small)
    return round(large / small, 2) if large is not None and small else None


# The counters of `switch` that follow the rows it configures, and how many each adds per configured row: the large
# arm's allowance for them adds that many windows of rows (count_rows). Only what the lane's note names as fixed.
WINDOW_ROW_COUNTERS = {"row_configures": 1}


def window_rows(report) -> dict:
    """W, the rows the first window's sidebar holds views for at one place (those in view and its overscan), from the
    app's `debug.sidebar_rows`: {"window_rows", "window_rows_source"}; `window_rows` is None, with the reason as the
    source, when the reply lists no row or no row with a view (pure)."""
    windows = [w for w in (report.get("windows") or []) if isinstance(w, dict)] if isinstance(report, dict) else []
    rows = [r for r in (windows[0].get("rows") or []) if isinstance(r, dict)] if windows else []
    if not rows:
        return {"window_rows": None, "window_rows_source": f"debug.sidebar_rows listed no rows: {refusal(report) or 'no window with rows'}"[:200]}
    held = sum(1 for r in rows if r.get("view_frame") and r.get("in_list") is not False)
    if not held:
        return {"window_rows": None, "window_rows_source": f"debug.sidebar_rows: none of the window's {len(rows)} rows has a view"}
    return {"window_rows": held, "window_rows_source": f"debug.sidebar_rows after the switch row: {held} of the window's {len(rows)} rows have a view"}


def count_rows(small: dict, large: dict, far_switch: bool = False) -> list:
    """One row per (action, counter) both arms measured: small, large, the allowed bound, and whether it holds (pure).
    `far_switch` (small against large, where only the large arm's switch leaves the view): the allowance of `switch`'s
    WINDOW_ROW_COUNTERS adds the large arm's measured window of rows; without a measured one the plain bound stays and
    the row says why."""
    rows = []
    for action in ACTIONS:
        a, b = (small.get(action) or {}), (large.get(action) or {})
        if a.get("error") or b.get("error") or not a or not b:
            continue
        pairs = [(key, (a.get("counts") or {}).get(key), (b.get("counts") or {}).get(key)) for key in COUNTERS]
        pairs.append(("main_task_runs", a.get("main_task_runs"), b.get("main_task_runs")))
        for key, low, high in pairs:
            low, high = number(low), number(high)
            if low is None or high is None:
                continue
            allowed, window = round(low * COUNT_FACTOR + COUNT_SLACK, 2), None
            if far_switch and action == "switch" and key in WINDOW_ROW_COUNTERS:
                held = number(b.get("window_rows"))
                window = {"window_rows": held, "window_rows_source": b.get("window_rows_source") or "the large arm did not measure it"}
                if held is not None:
                    allowed = round(allowed + held * WINDOW_ROW_COUNTERS[key], 2)
            rows.append({"action": action, "counter": key, "small": low, "large": high, "allowed": allowed,
                         "ok": high <= allowed, **(window or {})})
    return rows


def died(before: dict, after: dict) -> list:
    """PIDs in `before` that `after` no longer has: processes that ended in between (pure)."""
    return sorted(pid for pid in before if pid not in after)


def uptime_ns() -> int:
    """`CLOCK_UPTIME_RAW` now, the clock the watchdog stamps a stall with (`start_uptime_ns`)."""
    clock = getattr(time, "CLOCK_UPTIME_RAW", None)
    return time.clock_gettime_ns(clock) if clock is not None else time.monotonic_ns()


def slim_stall(record: dict) -> dict:
    """What the report keeps of one journal record (pure)."""
    return {"sequence": int(number(record.get("sequence")) or 0), "start_uptime_ns": number(record.get("start_uptime_ns")) or 0,
            "duration_ms": round(number(record.get("duration_ms")) or 0, 1), "cpu_ms": round(number(record.get("cpu_ms")) or 0, 1),
            "owner": str(record.get("task_owner") or "none").split("/")[-1], "verdict": record.get("verdict"),
            "frames": [str(f)[:120] for f in (record.get("frames") or [])[:4]]}


def stall_summary(records: list, after: int, newest: int | None = None) -> dict:
    """The stalls of one window, from the journal's records with a sequence over `after` (pure): how many, their total,
    the longest, how many of at least 100 and 250 ms, the task owners, and `lost`: sequences of the window the ring no
    longer held (the counts are then a floor). A count can never be negative: nothing here subtracts two readings."""
    seen = sorted((r for r in records if int(r.get("sequence") or 0) > after), key=lambda r: r["sequence"])
    stalls = [r for r in seen if (r.get("kind") or "stall") == "stall"]
    lengths = [number(r.get("duration_ms")) or 0 for r in stalls]
    owners: dict = {}
    for record in stalls:
        owner = str(record.get("owner") or record.get("task_owner") or "none").split("/")[-1]
        owners[owner] = round(owners.get(owner, 0) + (number(record.get("duration_ms")) or 0), 1)
    # The stalls no scheduled task owns, by the two innermost frames the watchdog sampled, with their CPU: close to
    # the stall's length is work on the main thread, far under it is a wait.
    unnamed: dict = {}
    for record in stalls:
        if str(record.get("owner") or record.get("task_owner") or "none").split("/")[-1] != "none":
            continue
        key = " < ".join(str(f)[:90] for f in (record.get("frames") or [])[:2]) or "no frames"
        entry = unnamed.setdefault(key, {"stalls": 0, "ms": 0.0, "cpu_ms": 0.0})
        entry["stalls"] += 1
        entry["ms"] = round(entry["ms"] + (number(record.get("duration_ms")) or 0), 1)
        entry["cpu_ms"] = round(entry["cpu_ms"] + (number(record.get("cpu_ms")) or 0), 1)
    newest = max([int(r["sequence"]) for r in seen] + [int(newest or 0), after])
    return {"stalls": len(stalls), "unnamed_by_frames": dict(sorted(unnamed.items(), key=lambda item: -item[1]["ms"])[:12]), "stall_ms": round(sum(lengths), 1), "max_ms": round(max(lengths or [0]), 1),
            "over_100ms": sum(1 for v in lengths if v >= 100), "over_250ms": sum(1 for v in lengths if v >= 250),
            "owners_ms": dict(sorted(owners.items(), key=lambda item: -item[1])[:12]),
            "lost": max(0, newest - after - len(seen))}


def near_stalls(records: list, u0: float, u1: float) -> dict:
    """The stalls an action is charged with, as keys-test charged them on the person's session: those that began from
    50 ms before its call to 1.5 s after its answer (pure)."""
    near = [r for r in records if (r.get("kind") or "stall") == "stall"
            and u0 - STALL_BEFORE_NS <= (number(r.get("start_uptime_ns")) or 0) <= u1 + STALL_AFTER_NS]
    lengths = [number(r.get("duration_ms")) or 0 for r in near]
    return {"stalls": len(near), "stalled_ms": round(sum(lengths), 1), "longest_ms": round(max(lengths or [0]), 1),
            "owners": sorted({str(r.get("owner") or r.get("task_owner") or "none").split("/")[-1] for r in near})}


def effect_error(what: str, expected, before, after):
    """None when an action did what it says, else the sentence the report carries (pure). `expected` is the change of
    the measured count over the action's rounds; None means the action has no count to check."""
    if expected is None:
        return None
    if before is None or after is None:
        return f"{what}: its effect could not be read (before {before}, after {after})"
    if after - before != expected:
        return f"{what}: expected a change of {expected:+d}, saw {after - before:+d} ({before} -> {after})"
    return None


def refusal(reply) -> str:
    """The refusal or failure a reply carries, "" when it has none (pure). An `action.run` that did not run says so in
    `error` (a dict with `code` and `message`) or in `ran: false`."""
    if not isinstance(reply, dict):
        return f"no reply ({type(reply).__name__})"
    error = reply.get("error")
    if error:
        if isinstance(error, dict):
            data = error.get("data") if isinstance(error.get("data"), dict) else {}
            return f"{error.get('code')}: {error.get('message') or data.get('reason') or json.dumps(error)}"[:600]
        return str(error)[:600]
    if reply.get("ran") is False:
        return f"not run: {json.dumps(reply)[:400]}"
    return ""


SEED_GROUPS = 8  # the sidebar groups the mock workspaces are spread over


def seed_outcome(mock: dict, first: dict | None, group_names: list, seconds: float) -> dict:
    """What the seed of the mock workspaces came to (pure): the seeder's answer `mock`, with `ok` false when a step
    failed whatever the seeder said, `seeder_ok` (its own word), `first` (the first call, one chat a group), `groups`
    (the groups the app lists) and `groups_named_twice` (how many of them carry a name another one has)."""
    out = dict(mock)
    failed = int(out.get("failed") or 0) + int((first or {}).get("failed") or 0)
    twice = len(group_names) - len(set(group_names))
    out["seeder_ok"], out["failed"] = out.get("ok"), failed
    out["ok"] = bool(out.get("ok")) and not failed and not out.get("error") and not twice
    out["first"], out["groups"], out["groups_named_twice"], out["seconds"] = first, len(group_names), twice, seconds
    return out


# --app-env: what the suite itself sets on the app it launches (launch) and what the launcher sets for every bench app.
# A side that changed one of these would be timed on another harness, not on another switch of the app.
APP_ENV_OWN = ("HOME", "USER", "TMPDIR", "PATH", "SHELL", "CMUX_DEV_BACKEND_MODE", "CMUX_NEXT_AGENT_PANE_MOCK", "CMUX_NEXT_NO_ACTIVATE",
               "CMUX_NEXT_SOCKET_MODE", "CMUX_NEXT_CHIEF_ISOLATED", "ACPMUX_AGENT_LAUNCH", "CMUX_NEXT_HANG_THRESHOLD_MS",
               "CMUX_MOCK_KEYCHAIN", "CMUX_MOCK_CODEX_POOL", "CMUX_NEXT_CONFIG_FILE", "CMUX_NEXT_GHOSTTY_CONFIG",
               "CMUX_NEXT_CHIEF_HOME", "CMUX_NEXT_TEST_WINDOW_FRAME", "CMUX_NEXT_TEST_WINDOW_SCREEN")


def parse_app_env(pairs) -> dict:
    """`--app-env NAME=VALUE` (repeatable) as one dict (pure). ValueError says what is wrong: no `=`, a name that is no
    environment name, a name given twice with two values, or one the suite sets itself (APP_ENV_OWN)."""
    out: dict = {}
    for pair in pairs or []:
        name, sep, value = str(pair).partition("=")
        if not sep or not name or not (name[0].isalpha() or name[0] == "_") or not all(c.isalnum() or c == "_" for c in name):
            raise ValueError(f"--app-env {pair!r}: wanted NAME=VALUE (an explicit value on each side: 0 and 1, never a missing name)")
        if name in APP_ENV_OWN:
            raise ValueError(f"--app-env {name}: the suite sets this one itself on every app it launches; a side that changes it is "
                             f"another harness, not another switch")
        if out.get(name, value) != value:
            raise ValueError(f"--app-env {name}: given twice, as {out[name]!r} and as {value!r}")
        out[name] = value
    return out


def procargs_env(raw: bytes):
    """The environment in one process's KERN_PROCARGS2 block (pure): argc, the executable's path, argc arguments, then
    NAME=VALUE strings up to the first empty one. None when the block holds no environment (the system keeps a system
    binary's to itself) or cannot be read."""
    if not raw or len(raw) < 5:
        return None
    argc = int.from_bytes(raw[:4], sys.byteorder, signed=True)
    rest = raw[4:]
    end = rest.find(b"\0")
    if end < 0 or argc < 0:
        return None
    rest = rest[end:].lstrip(b"\0")
    parts = rest.split(b"\0")
    if len(parts) < argc:
        return None
    env: dict = {}
    for part in parts[argc:]:
        if not part:
            break
        name, sep, value = part.decode("utf-8", "replace").partition("=")
        if sep:
            env[name] = value
    return env or None


def process_env(pid):
    """The environment a running process of this account was started with (sysctl kern.procargs2), or None when the
    system does not give it. No process is started and nothing is asked of the app."""
    if not pid or sys.platform != "darwin":
        return None
    try:
        import ctypes
        libc = ctypes.CDLL(None, use_errno=True)
        mib = (ctypes.c_int * 3)(1, 49, int(pid))  # CTL_KERN, KERN_PROCARGS2
        size = ctypes.c_size_t(0)
        if libc.sysctl(mib, 3, None, ctypes.byref(size), None, 0) != 0 or not size.value:
            return None
        buf = ctypes.create_string_buffer(size.value)
        if libc.sysctl(mib, 3, buf, ctypes.byref(size), None, 0) != 0:
            return None
        return procargs_env(buf.raw[:size.value])
    except (OSError, ValueError, AttributeError):
        return None


def app_env_seen(asked: dict, seen) -> dict:
    """What a launched app's own environment says about the switches a side asked for (pure). `ok` is None when the
    system did not give the environment (nothing is claimed), False when one switch is not what was asked: the side
    was then timed on another setting than its label says."""
    if seen is None:
        return {"asked": dict(asked), "in_process": None, "ok": None, "wrong": []}
    wrong = [f"{name}: asked {value!r}, the app was started with {seen.get(name)!r}"
             for name, value in sorted(asked.items()) if seen.get(name) != value]
    return {"asked": dict(asked), "in_process": {name: seen.get(name) for name in sorted(asked)}, "ok": not wrong, "wrong": wrong}


STAGE_PHASES = ("quiet", "streaming", "after_relaunch")
# The tab content lane's rows that are measured on the relaunched session; every other row is of its first run.
RESTORE_ROWS = ("browser_restore_after_launch", "browser_restored_tab_first_show")


def stage_row_failure(row: dict) -> str:
    """Why a stage row is not the measurement its name says, "" when it is (pure): it did not run (`error`), its
    setup failed (`setup_error`), rounds were refused, or rounds timed out before a stage was reached."""
    why = []
    if row.get("error"):
        why.append(f"{'did not run' if not row.get('ran') else 'error'}: {str(row['error'])[:200]}")
    if row.get("setup_error"):
        why.append(f"setup failed: {str(row['setup_error'])[:200]}")
    if row.get("refused") and row.get("ran"):
        why.append(f"{row['refused']} of {row.get('rounds')} rounds did not run, first: {str(row.get('first_failure'))[:160]}")
    if row.get("timed_out"):
        why.append(f"{row['timed_out']} of {row.get('ran')} rounds timed out (never reached: {', '.join(row.get('missed') or []) or '?'})")
    return "; ".join(why)


def content_row_failure(row: dict, rounds: list) -> str:
    """Why a tab content row is not the measurement its name says, "" when it is (pure). `row` is the lane's summary
    of it and `rounds` its rounds (`pairs`): an `error`, calls that timed out (`timed_out`), sides whose page never
    sent the row's mark within the wait (`missed`), a page that did not paint in every round, a round with an error."""
    why = []
    if row.get("error"):
        why.append(str(row["error"])[:200])
    if row.get("timed_out"):
        why.append(f"{row['timed_out']} of {row.get('rounds')} rounds timed out")
    for side, missed in sorted((row.get("missed") or {}).items()):
        why.append(f"{side} had no {row.get('mark') or 'mark'} in {missed} of {row.get('rounds')} rounds")
    painted = (row.get("cmux") or {}).get("painted") if isinstance(row.get("cmux"), dict) else None
    if "prepainted" in row and (painted or {}).get("n", 0) < (row.get("rounds") or 0):
        why.append(f"the page painted in {(painted or {}).get('n', 0)} of {row.get('rounds')} rounds")
    errors = [str(side["error"])[:160] for entry in rounds or [] if isinstance(entry, dict)
              for side in entry.values() if isinstance(side, dict) and side.get("error")]
    if errors and not row.get("error"):
        why.append(f"{len(errors)} rounds carried an error, first: {errors[0]}")
    return "; ".join(why)


def lane_failures(arm: str, lanes: dict) -> list:
    """One line per row of the stage lane and of the tab content lane that did not measure what it names (pure): the
    arm, the lane, the phase and the row, then why. A phase or lane that ended early (an `error` beside rows it did
    measure) is a line too. What a lane could not attempt (`not_measured`: an app that is not installed, a build
    without the verb) is no line: nothing claims to have measured it."""
    out = []
    stages = lanes.get("stages") if isinstance(lanes.get("stages"), dict) else {}
    for phase in STAGE_PHASES:
        rows = stages.get(phase)
        if not isinstance(rows, dict):
            continue
        measured = {name: row for name, row in rows.items() if isinstance(row, dict) and "rounds" in row}
        if rows.get("error") and measured:
            out.append(f"{arm}: stages {phase}: ended early: {str(rows['error'])[:200]}")
        for name, row in measured.items():
            why = stage_row_failure(row)
            if why:
                out.append(f"{arm}: stages {phase} {name}: {why}")
    content = lanes.get("tab_content") if isinstance(lanes.get("tab_content"), dict) else {}
    rows = content.get("rows") if isinstance(content.get("rows"), dict) else {}
    pairs = content.get("pairs") if isinstance(content.get("pairs"), dict) else {}
    if content.get("error") and rows:
        out.append(f"{arm}: tab_content run: ended early: {str(content['error'])[:200]}")
    restore = content.get("restore_error") or ((content.get("after_relaunch") or {}).get("error") if isinstance(content.get("after_relaunch"), dict) else None)
    if restore:
        out.append(f"{arm}: tab_content after_relaunch: {str(restore)[:200]}")
    for name, row in rows.items():
        why = content_row_failure(row, pairs.get(name)) if isinstance(row, dict) else ""
        if why:
            out.append(f"{arm}: tab_content {'after_relaunch' if name.split(':')[0] in RESTORE_ROWS else 'run'} {name}: {why}")
    return out


def harness_failures(report: dict) -> list:
    """Every place the run did not do what its rows say (pure): an action that was refused or left no effect, a target
    workspace that was gone, a burst step that was refused, a stage or tab content row that did not run, whose setup
    failed or whose rounds timed out (`lane_failures`). Any of these makes the run `blind`: a row that measured a
    refusal is not a measurement."""
    out = []
    for name, arm in (report.get("arms") or {}).items():
        # A session that is not the one asked for is no side of a comparison: the rows were read on another session.
        mock = (arm.get("seed") or {}).get("mock") or {}
        if mock.get("failed") or mock.get("groups_named_twice"):
            out.append(f"{name}: seed: {mock.get('failed') or 0} fixture steps failed and {mock.get('groups_named_twice') or 0} group names are "
                       f"listed twice: not the session that was asked for"
                       + (f"; first: {str(mock.get('firstFailure'))[:200]}" if mock.get("firstFailure") else ""))
        # A switch the app was not started with: the side is not the one its label names.
        for launch, seen in sorted((arm.get("app_env") or {}).items()):
            if isinstance(seen, dict) and seen.get("ok") is False:
                out.append(f"{name}: app environment ({launch} launch): {'; '.join(seen.get('wrong') or [])[:300]}")
        out += lane_failures(name, arm.get("competitors") if isinstance(arm.get("competitors"), dict) else {})
        for lost in arm.get("targets_lost") or []:
            out.append(f"{name}: {lost}")
        for action, row in (arm.get("actions") or {}).items():
            if isinstance(row, dict) and row.get("error"):
                out.append(f"{name}: {action}: {row['error']}")
        load = arm.get("chat_tab_load") or {}
        if load.get("error"):
            out.append(f"{name}: chat tabs under load: {load['error']}")
        for burst, row in (arm.get("bursts") or {}).items():
            if isinstance(row, dict) and row.get("refusals"):
                out.append(f"{name}: burst {burst}: {row['refusals']} steps refused, first: {(row.get('errors') or ['?'])[0]}")
    return out


def verdict(report: dict) -> tuple[str, int, list[str]]:
    """(verdict, exit code under --gate, reasons) of a report (pure)."""
    if report.get("crashed"):
        return "crashed", 1, [report["crashed"]]
    if report.get("skipped"):
        return "skipped", 0, [report["skipped"]]
    arms = report.get("arms") or {}
    small, large = arms.get("small") or {}, arms.get("large") or {}
    blind = []
    for name, arm in (("small", small), ("large", large)):
        if not arm:
            blind.append(f"the {name} arm did not run")
            continue
        if arm.get("error"):
            blind.append(f"{name}: {arm['error']}")
        seen = ((arm.get("probe") or {}).get("seen_ms")) or 0
        if seen < PROBE_MS * 0.75:
            blind.append(f"{name}: the watchdog missed the {PROBE_MS} ms probe stall (saw {seen:.0f} ms)")
        wanted, have = arm.get("workspaces_wanted") or 0, (arm.get("seed") or {}).get("workspaces") or 0
        if have < wanted / 2:
            blind.append(f"{name}: only {have} of {wanted} workspaces were opened")
        agents = arm.get("agents") or {}
        if (agents.get("wanted") or 0) > 0 and (agents.get("chats") or 0) < agents["wanted"] / 2:
            blind.append(f"{name}: only {agents.get('chats') or 0} of {agents['wanted']} mock Codex chats were made")
        # A mock chat's process that ended is only counted (`agents.processes_ended`): acpmux also stops an idle chat's
        # process, so the load is judged by the turns that ran while it was measured, not by the processes left.
        turns = (arm.get("churn") or {}).get("turns") or {}
        if (agents.get("chats") or 0) > 0 and "turns" in turns and not (turns.get("turns") or 0):
            blind.append(f"{name}: no mock chat finished a turn during the churn ({turns})")
    # The counted rows are the report's whatever the verdict: a blind run still says what it counted.
    rows = count_rows(small.get("actions") or {}, large.get("actions") or {}, far_switch=True)
    report["count_rows"] = rows
    report["harness_failures"] = harness_failures(report)
    blind += report["harness_failures"]
    if blind:
        return "blind", 2, blind
    if not rows:
        return "blind", 2, ["no action was counted in both arms"]
    bad = sorted((r for r in rows if not r["ok"]), key=lambda r: -(r["large"] - r["allowed"]))
    reasons = [f"{r['action']}: {r['counter']} {r['large']:g} per action in the large session, {r['small']:g} in the "
               f"small one (allowed {r['allowed']:g})" for r in bad[:12]]
    return ("fail", 1, reasons) if bad else ("pass", 0, [])


def ratios(small: dict, large: dict) -> dict:
    """The timed rows as large / small (reported, never the verdict) (pure)."""
    def at(arm, *path):
        for key in path:
            arm = arm.get(key) if isinstance(arm, dict) else None
        return arm
    paths = {"launch_first_window_frame_ms": ("relaunch", "first_window_frame_ms"),
             "launch_main_to_first_frame_ms": ("relaunch", "main_ms"), "launch_model_loaded_s": ("relaunch", "model_loaded_s"),
             "launch_ready_s": ("relaunch", "ready_s"), "seed_s_per_workspace": ("seed", "s_per_workspace"),
             "idle_app_cpu_pct": ("idle", "app_cpu_pct"), "idle_daemon_cpu_pct": ("idle", "daemon_cpu_pct"),
             "idle_disk_write_bytes_per_s": ("idle", "disk_write_bytes_per_s"),
             "idle_stall_ms_per_min": ("idle", "stall_ms_per_min"),
             "idle_daemon_disk_write_bytes_per_min": ("idle", "daemon_disk_write_bytes_per_min"),
             "scroll_frame_p95_ms": ("scroll", "frame_p95_ms"), "scroll_frames_missed": ("scroll", "frames_missed"),
             "churn_stall_ms_per_min": ("churn", "stall_ms_per_min"), "churn_stalls_over_250ms": ("churn", "over_250ms"),
             "churn_frame_p95_ms": ("churn", "frame_p95_ms"), "churn_app_cpu_pct": ("churn", "app_cpu_pct"),
             "churn_disk_write_bytes_per_s": ("churn", "disk_write_bytes_per_s")}
    out = {name: {"small": at(small, *path), "large": at(large, *path), "ratio": ratio(at(large, *path), at(small, *path))}
           for name, path in paths.items()}
    for burst in ("keys", "resize", "sidebar", "mixed"):
        for key in ("steps_per_s", "stall_ms_per_min", "over_250ms", "frame_p95_ms", "max_gap_ms"):
            a, b = at(small, "bursts", burst, key), at(large, "bursts", burst, key)
            out[f"burst_{burst}.{key}"] = {"small": a, "large": b, "ratio": ratio(b, a)}
        a, b = at(small, "bursts", burst, "call_ms", "p95"), at(large, "bursts", burst, "call_ms", "p95")
        out[f"burst_{burst}.call_ms_p95"] = {"small": a, "large": b, "ratio": ratio(b, a)}
    for action in ACTIONS:
        for key in ("call_ms_p95", "max_gap_ms"):
            a, b = at(small, "actions", action, key), at(large, "actions", action, key)
            out[f"{action}.{key}"] = {"small": a, "large": b, "ratio": ratio(b, a)}
    return out


def perfect(report: dict) -> list:
    """The lines that say whether the run was perfect: [{"name", "pass": True | False | None, "detail"}]; None is "not
    measured", never a pass (pure). Lanes (`large_session_lane_*.py`) supply the two rows only they can measure: a lane
    result may carry `chrome_next_frame` (bool) and `content_ready` ([{"kind", "cmux_ms", "competitor_ms"}])."""
    arms = {name: arm for name, arm in (report.get("arms") or {}).items() if not arm.get("not_run")}
    lines = []

    def line(name, ok, detail):
        lines.append({"name": name, "pass": ok, "detail": detail})

    rows = list(report.get("count_rows") or []) + list(report.get("count_rows_huge") or [])
    sizes = [str((arms.get(a) or {}).get("workspaces_wanted")) for a in ("small", "large", "huge") if arms.get(a)]
    over = [r for r in rows if not r.get("ok")]
    line("counted work flat across sizes", None if not rows else not over,
         f"sizes {', '.join(sizes) or 'none'}: {len(over)} of {len(rows)} counts over the bound"
         + ("" if "huge" in arms else "; the huge arm did not run"))
    lanes = [lane for arm in arms.values() for lane in (arm.get("competitors") or {}).values() if isinstance(lane, dict)]
    chrome = [lane["chrome_next_frame"] for lane in lanes if isinstance(lane.get("chrome_next_frame"), bool)]
    line("action chrome in the next frame", all(chrome) if chrome else None,
         f"{sum(chrome)} of {len(chrome)} lane results" if chrome else "no lane measured it")
    bursts = [(arm, name, b) for arm, a in arms.items() for name, b in (a.get("bursts") or {}).items()]
    # A window whose stalls could not be read (`over_100ms` None) is not measured: it can not make the line pass.
    windows = [(f"{arm}/{name}", b.get("over_100ms")) for arm, name, b in bursts]
    windows += [(f"{arm}/chat tabs under load", a["chat_tab_load"].get("over_100ms")) for arm, a in arms.items()
                if isinstance(a.get("chat_tab_load"), dict) and not a["chat_tab_load"].get("skipped")]
    unread = [name for name, n in windows if number(n) is None]
    stalls = sum(int(n) for _, n in windows if number(n) is not None)
    line("zero stalls over 100 ms during bursts", None if not windows or unread else stalls == 0,
         (f"{stalls} stalls over 100 ms in {len(windows)} windows (the bursts, and the chat tabs made while chats stream)"
          + (f"; not read: {', '.join(unread)}" if unread else "")) if windows else "no burst ran")
    ready = [row for lane in lanes for row in lane.get("content_ready") or []
             if number(row.get("cmux_ms")) is not None and number(row.get("competitor_ms")) is not None]
    slow = [row for row in ready if row["cmux_ms"] > row["competitor_ms"] * 1.1]
    line("content ready within 10% of the competitor under the same pressure", None if not ready else not slow,
         f"{len(slow)} of {len(ready)} kinds slower than 1.1x" if ready else "no lane measured it")
    # An agent died when a turn it was given did not end (`failed`) or its chat was lost under it (`cut`). A process
    # that ended is not a death: acpmux stops an idle chat's process and starts it again on the next prompt
    # (`agents.processes_ended` keeps that count beside this line).
    runs = [t for a in arms.values() for t in a.get("turn_runs") or [] if isinstance(t, dict) and "turns" in t]
    turns = sum(int(t.get("turns") or 0) for t in runs)
    dead = sum(int(t.get("failed") or 0) + int(t.get("cut") or 0) for t in runs)
    ended = sum(len((a.get("agents") or {}).get("processes_ended") or []) for a in arms.values())
    line("no agent died", None if not turns else dead == 0,
         f"{dead} turns failed or were cut of {turns + dead} given in {len(runs)} runs; {ended} agent processes ended (idle chats are stopped)"
         if turns else "no mock agent finished a turn")
    wrong = [f"{arm}/{name}" for arm, name, b in bursts if b.get("correct") is False or b.get("refusals")]
    wrong += list(report.get("harness_failures") or [])[:6]
    line("state correct after bursts", None if not bursts else not wrong,
         "; ".join(dict.fromkeys(wrong)) or f"{len(bursts)} bursts checked, every step ran, every action left its effect")
    return lines


def pct(values, q):
    values = sorted(v for v in values if number(v) is not None)
    return round(values[min(len(values) - 1, int(round(q * (len(values) - 1))))], 2) if values else None


# ---------------------------------------------------------------- the mock agent

def find_cargo():
    import pwd
    home = pwd.getpwuid(os.getuid()).pw_dir
    for path in (shutil.which("cargo"), os.path.join(home, ".cargo/bin/cargo"), "/opt/homebrew/bin/cargo"):
        if path and os.path.isfile(path):
            return path
    return None


def build_mock(out: str, given: str | None) -> tuple[str | None, dict]:
    """The mock Codex binary: --mock, else beside the app's CLI, else a cargo build of the crate at this checkout (its
    only dependency is serde_json), kept in the worker's shared cache when there is one. (path or None, what happened)."""
    if given:
        return (given, {"source": "--mock"}) if os.path.isfile(given) else (None, {"error": f"--mock {given} is no file"})
    cargo = find_cargo()
    if not cargo:
        return None, {"error": "no cargo on this host to build cmux-mock-codex"}
    cache = os.environ.get("CI_SHARED_CACHE_DIR")
    target = os.path.join(cache, "large-session-mock-target") if cache else os.path.join(out, "mock-target")
    env = dict(os.environ, CARGO_TARGET_DIR=target,
               PATH=os.path.dirname(cargo) + ":" + os.environ.get("PATH", "/usr/bin:/bin"))
    started = time.monotonic()
    log = os.path.join(out, "mock-build.log")
    with open(log, "w") as handle:
        try:
            done = subprocess.run([cargo, "build", "--release", "--locked", "-p", MOCK_NAME],
                                  cwd=os.path.join(ROOT, "cmux-tui"), env=env, stdout=handle, stderr=subprocess.STDOUT,
                                  timeout=1500, check=False)
            code = done.returncode
        except (OSError, subprocess.TimeoutExpired) as error:
            code = str(error)[:200]
    seconds = round(time.monotonic() - started, 1)
    binary = os.path.join(target, "release", MOCK_NAME)
    if code == 0 and os.path.isfile(binary):
        return binary, {"source": "cargo build", "seconds": seconds}
    tail = ""
    try:
        with open(log) as handle:
            tail = "".join(handle.readlines()[-8:])[-600:]
    except OSError:
        pass
    return None, {"error": f"cargo build -p {MOCK_NAME} failed ({code}) in {seconds} s", "log_tail": tail}


def symbolicate(report: dict, folder: str | None) -> dict:
    """Names the frames the app could not name itself (`Image +0x1a557dc`: a bench build's binaries are stripped) with
    the build's dSYMs in `folder` (`<Image>.framework.dSYM`, `<Image>.dSYM`, ...), in place, everywhere in the report.
    {"frames", "named", "images"}; a report with no such folder or no atos keeps its offsets and says so."""
    import re
    pattern = re.compile(r"([A-Za-z0-9_.]+) \+0x([0-9a-f]+)")
    found: dict = {}

    def walk(value, visit):
        if isinstance(value, str):
            return visit(value)
        if isinstance(value, list):
            return [walk(v, visit) for v in value]
        if isinstance(value, dict):
            return {walk(k, visit) if isinstance(k, str) else k: walk(v, visit) for k, v in value.items()}
        return value

    def collect(text):
        for image, offset in pattern.findall(text):
            found.setdefault(image, set()).add(offset)
        return text
    walk(report, collect)
    out = {"folder": folder, "frames": sum(len(v) for v in found.values()), "named": 0, "images": {}}
    if not found or not folder or not os.path.isdir(folder):
        out["note"] = "no frame to name" if not found else "no symbols folder beside this app: frames stay as image offsets"
        return out
    names: dict = {}
    for image, offsets in found.items():
        dwarf = next((p for p in __import__("glob").glob(os.path.join(folder, "*.dSYM", "Contents", "Resources", "DWARF", "*"))
                      if os.path.basename(p) == image), None)
        if not dwarf:
            out["images"][image] = "no dSYM"
            continue
        ordered = sorted(offsets)
        try:
            done = subprocess.run(["/usr/bin/xcrun", "atos", "-o", dwarf, "--offset"] + ["0x" + o for o in ordered],
                                  capture_output=True, text=True, timeout=300, check=False)
        except (OSError, subprocess.TimeoutExpired) as error:
            out["images"][image] = f"atos: {error}"[:200]
            continue
        lines = done.stdout.splitlines()
        named = 0
        for offset, line in zip(ordered, lines):
            line = line.strip()
            if line and not line.startswith("0x"):
                names[(image, offset)] = line[:200]
                named += 1
        out["images"][image] = f"{named} of {len(ordered)} named"
        out["named"] += named
    renamed = walk(report, lambda text: pattern.sub(lambda m: names.get((m.group(1), m.group(2)), m.group(0)), text))
    report.clear()
    report.update(renamed)
    return out


def fixture_module():
    """scripts/perf-bench/session_fixture.py (the cached saved sessions, cmux#76418) as a module, or None when this
    checkout does not have it."""
    folder = os.path.join(ROOT, "scripts", "perf-bench")
    if not os.path.isfile(os.path.join(folder, "session_fixture.py")):
        return None
    if folder not in sys.path:
        sys.path.insert(0, folder)
    import session_fixture
    return session_fixture


class LocalPages:
    """Distinct small pages on 127.0.0.1 for the browser tabs: no page of the run needs the internet."""

    def __init__(self):
        import http.server

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):  # noqa: N802
                body = (f"<!doctype html><title>bench {self.path}</title><h1>bench page {self.path}</h1>"
                        + "".join(f"<p>row {i} of {self.path}</p>" for i in range(200))).encode()
                self.send_response(200)
                self.send_header("Content-Type", "text/html")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *_):
                pass

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.count = 0
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def url(self):
        self.count += 1
        return f"http://127.0.0.1:{self.server.server_address[1]}/page/{self.count}"

    def close(self):
        self.server.shutdown()


def process_rows():
    out = subprocess.run(["/bin/ps", "-axo", "pid=,rss=,command="], capture_output=True, text=True, check=False).stdout
    rows = []
    for line in out.splitlines():
        parts = line.split(None, 2)
        if len(parts) == 3 and parts[0].isdigit() and parts[1].isdigit():
            rows.append((int(parts[0]), int(parts[1]), parts[2]))
    return rows


def agent_processes(mock: str | None, app: str) -> dict:
    """{pid: {"kind", "rss_kb"}} of this run's agent processes: the mock (by its own path) and the bundle's acpmux agent
    hosts. With --mock-pool the chats share mock servers through acpmux's Codex pool: a shared server is the mock with
    `--listen` (`mock_pool_server`), and each chat's process is acpmux's relay to it (`codex_link`, which names the
    mock after `codex-link --`). Read only: nothing here signals a process."""
    found = {}
    for pid, rss, command in process_rows():
        if mock and command.startswith(mock):
            found[pid] = {"kind": "mock_pool_server" if " --listen " in command else "mock_codex", "rss_kb": rss}
        elif mock and f" codex-link -- {mock}" in command:
            found[pid] = {"kind": "codex_link", "rss_kb": rss}
        elif app in command and "__agent-host" in command:
            found[pid] = {"kind": "agent_host", "rss_kb": rss}
    return found


# ---------------------------------------------------------------- one arm

class Arm:
    def __init__(self, name, opts, fixture, mock, workspaces, agents):
        self.name, self.opts, self.fixture, self.mock = name, opts, fixture, mock
        self.workspaces, self.agents = workspaces, agents if mock else 0
        self.out = os.path.join(opts.out, name)
        os.makedirs(self.out, exist_ok=True)
        self.report: dict = {"workspaces_wanted": workspaces, "agents": {"wanted": self.agents}}
        self.seen: dict = {}  # every agent process seen so far in this arm
        self.app = self.bench = self.mux_socket = self.cli_tmp = None
        self.lane_modules: dict = {}
        self.hang_seq = 0  # the newest journal sequence this arm has seen
        self.nonce = uuid.uuid4().hex[:6]  # in every chat name: acpmux refuses a name a chat of an earlier arm or run holds
        self.chat_names: list = []
        self.chat_serial = 0
        self.created: list = []
        self.sessions: list = []
        self.saved = self.fixture_pages = self.fixture_tool = None  # the saved-session fixture, when this arm is on one

    def say(self, text):
        print(f"large-session: {self.name}: {text}", flush=True)

    # ----- the app

    def call(self, method, params=None, timeout=120) -> dict:
        try:
            reply = self.app.call(method, params, timeout=timeout)
        except (OSError, ValueError) as error:
            return {"error": f"{method}: {error}"}
        return reply if isinstance(reply, dict) else {"error": f"{method}: no reply"}

    def act(self, action, target=None, focus=True, **args) -> dict:
        params = {"action": action, "args": args, "wait": True, "origin": "script",
                  "idempotency_key": f"mutation_{uuid.uuid4().hex}"}
        if focus:
            params["focus"] = True
        if target:
            params["target"] = target
        return self.call("action.run", params, timeout=120)

    def cli(self, *args, timeout=300):
        """The bundle's own `cmux` on this app. HOME is the account's: `stress-mock` derives every path from it."""
        env = self.cli_env()
        try:
            done = subprocess.run([self.bench.cli, *args], capture_output=True, text=True, timeout=timeout, env=env, check=False)
        except (OSError, subprocess.TimeoutExpired) as error:
            return {"error": f"cmux {' '.join(args[:4])}: {str(error)[:200]}"}
        for line in reversed(done.stdout.splitlines()):
            try:
                value = json.loads(line)
                if isinstance(value, dict):
                    return value
            except ValueError:
                continue
        try:
            value = json.loads(done.stdout)
            if isinstance(value, dict):
                return value
        except ValueError:
            pass
        return {"error": f"cmux {' '.join(a for a in args if not a.startswith('/'))[:80]}: exit {done.returncode}: "
                         f"{(done.stderr or done.stdout).strip()[-700:]}"}

    def cli_env(self) -> dict:
        """The environment of a `cmux` this script runs: the account's HOME, and the app's own TMPDIR. A fleet step's
        TMPDIR is a scratch folder, and `cmux` derives the app daemon's socket from TMPDIR: with the step's, every
        command that goes to the daemon (`stress-mock seed --terminals`, `workspace create`) found no session."""
        import bench_launch
        env = {k: v for k, v in os.environ.items() if not k.startswith(("CMUX_", "ACPMUX_"))}
        env["HOME"] = bench_launch.account_home()
        if self.cli_tmp:
            env["TMPDIR"] = self.cli_tmp
        return env

    def find_daemon(self):
        """Reads the app daemon's socket once the app is up, and the TMPDIR it implies (`<TMPDIR>/cmux-tui-<uid>/...`)."""
        self.mux_socket = self.daemon_socket()
        folder = os.path.dirname(self.mux_socket or "")
        if os.path.basename(folder).startswith("cmux-tui-"):
            self.cli_tmp = os.path.dirname(folder) + "/"
        self.report["daemon"] = {"socket_found": bool(self.mux_socket), "tmpdir_for_cli": self.cli_tmp}

    def daemon_socket(self):
        """The app daemon's own socket, from the daemon the app names (`debug.daemon`): its `--socket` argument."""
        import re
        pid = self.call("debug.daemon", timeout=20).get("pid")
        if not pid:
            return None
        line = subprocess.run(["/bin/ps", "-o", "args=", "-p", str(int(pid))], capture_output=True, text=True, check=False).stdout
        found = re.search(r"--socket[ =](\S+)", line)
        return found.group(1) if found else None

    def new_chat_tab(self, workspace, index, tabs):
        """A new agent chat on the mock Codex as a tab of `workspace`, which is not on screen, with a first prompt:
        `cmux agents chat new --workspace`, the path a person's script or another agent takes (and keys-test took on the
        person's session). The reply is an error unless the chat exists and the app says its tab is open; the tab is
        then looked for in the workspace by the caller's effect check."""
        folder = os.path.join(self.out, "chat-cwd")
        os.makedirs(folder, exist_ok=True)
        args = ["--app-socket", self.bench.socket]
        if self.mux_socket:
            args += ["--socket", self.mux_socket]
        # A counter that never goes back: a stopped chat still holds its name ("session name ... is taken").
        self.chat_serial += 1
        name = f"bench-{self.name}-{self.nonce}-{self.chat_serial}"
        self.chat_names.append(name)
        reply = self.cli(*args, "--json", "agents", "chat", "new", "--workspace", workspace, "--harness", "codex",
                         "--policy", "ask", "--cwd", folder, "--name", name, "--", "Say what this folder holds.",
                         timeout=180)
        result = reply.get("result") if isinstance(reply.get("result"), dict) else reply
        if result.get("tab"):
            tabs.append(str(result["tab"]))
        if not result.get("chat") or result.get("opened") is not True or not result.get("tab"):
            return {"error": refusal(reply) or f"no chat tab: {json.dumps(result.get('open_error') or reply)[:600]}"}
        if result.get("workspace") and str(result["workspace"]) != str(workspace):
            return {"error": f"the chat tab opened in {result['workspace']}, not in {workspace}"}
        return result

    def agent_census(self) -> dict:
        """The agent processes of this app now, by program name: whether the chats share one Codex server or each has
        its own (read only)."""
        counts: dict = {}
        home = (self.acpmux_home() or "\0")
        for _pid, _rss, command in process_rows():
            if (self.mock and command.startswith(self.mock)) or self.bench.app in command or home in command:
                words = command.split()
                name = os.path.basename(words[0]) + (" " + words[1] if len(words) > 1 and not words[1].startswith(("-", "/")) else "")
                counts[name[:60]] = counts.get(name[:60], 0) + 1
        return dict(sorted(counts.items(), key=lambda item: -item[1])[:12])

    def acpmux_home(self):
        """The folder acpmux keeps for this app (its daemon.log is there), or None."""
        import bench_launch
        ident = bench_launch.bundle_id(self.opts.app)
        path = os.path.join(bench_launch.account_home(), ".acpmux", "builds", ident or "")
        return path if ident and os.path.isdir(path) else None

    def keep_acpmux_logs(self):
        """acpmux's own logs of this arm, copied into --out before the app ends, and their warnings in the report:
        a turn that failed says why there, not in the driver's count."""
        home = self.acpmux_home()
        out = self.report["agents"]["acpmux_log"] = {"home": home}
        if not home:
            return
        for name in ("daemon.log", "agent-host-signals.log"):
            try:
                shutil.copyfile(os.path.join(home, name), os.path.join(self.out, f"acpmux-{name}"))
            except OSError as error:
                out.setdefault("copy_errors", []).append(f"{name}: {error}"[:200])
        import re
        try:
            with open(os.path.join(self.out, "acpmux-daemon.log"), errors="replace") as handle:
                lines = [re.sub(r"\x1b\[[0-9;]*m", "", line).strip() for line in handle]
        except OSError:
            return
        bad = [line for line in lines if " WARN " in line or " ERROR " in line]
        kinds: dict = {}
        for line in bad:
            text = re.sub(r"^\S+\s+(WARN|ERROR)\s+", "", line)
            key = re.sub(r"[0-9a-f]{8}-[0-9a-f-]{27}|\d+", "N", text)[:160]
            kinds[key] = kinds.get(key, 0) + 1
        out.update({"lines": len(lines), "warnings": len(bad), "by_text": dict(sorted(kinds.items(), key=lambda item: -item[1])[:20]),
                    "pooled_lines": [line[:300] for line in lines if "pool" in line.lower()][:12], "first": [line[:300] for line in bad[:12]]})
        self.say(f"acpmux log: {len(bad)} warnings in {len(lines)} lines: {json.dumps(out['by_text'])[:700]}")

    def stop_chats(self):
        """Ends the chats this arm made as tabs (their tabs are closed already): outside every measured window."""
        if not self.chat_names:
            return
        args = ["--app-socket", self.bench.socket] + (["--socket", self.mux_socket] if self.mux_socket else [])
        errors = []
        for name in self.chat_names:
            reply = self.cli(*args, "--json", "acp", "session", "stop", name, timeout=60)
            if reply.get("error") and len(errors) < 3:
                errors.append(str(reply["error"])[:200])
        self.report["agents"]["bench_chats"] = {"made": len(self.chat_names), "stop_errors": errors}
        self.chat_names = []

    def launch(self, fresh=True):
        from bench_launch import BenchApp
        # Real acpmux agents (the mock is the only Codex this build can start: `stress-mock seed` checks it), the
        # watchdog at the shipped threshold, Chromium on its mock key store (no keychain dialog over the window).
        env = {"CMUX_NEXT_AGENT_PANE_MOCK": None, "ACPMUX_AGENT_LAUNCH": None,
               "CMUX_NEXT_HANG_THRESHOLD_MS": str(HANG_THRESHOLD_MS), "CMUX_MOCK_KEYCHAIN": "1"}
        if self.mock:
            # acpmux reads a DEV build's own harness folder only when its home is under $HOME/.acpmux, and a fleet
            # step's HOME is a scratch folder: with it the mock's profile was never loaded ("unknown harness codex").
            import bench_launch
            env["HOME"] = bench_launch.account_home()
            # --mock-pool: acpmux's daemon asks the mock whether it can be shared (`app-server --help`) with its own
            # environment, the app's, so the knob is set here as well as in the profile (`stress-mock seed --pool`).
            # Unset otherwise, whatever this script was started with: the report says which path ran.
            env["CMUX_MOCK_CODEX_POOL"] = "1" if self.opts.mock_pool else None
        else:
            env = {"CMUX_NEXT_HANG_THRESHOLD_MS": str(HANG_THRESHOLD_MS), "CMUX_MOCK_KEYCHAIN": "1"}
        # --app-env: the side's switches, in the app's own environment at launch (a switch read once at process start
        # needs no more), and read back from the running process: a side is what the app was started with.
        asked = dict(getattr(self.opts, "app_env", None) or {})
        env.update(asked)
        self.bench = BenchApp(self.opts.app, out=self.out, config=self.fixture.big_config(self.opts.config_bytes),
                              log_name=f"app-{'fresh' if fresh else 'relaunch'}.log", env=env, fresh_state=fresh)
        self.bench.launch(timeout=300)
        if asked:
            which = "fresh" if fresh else "relaunch"
            seen = app_env_seen(asked, process_env(getattr(self.bench.process, "pid", None)))
            self.report.setdefault("app_env", {})[which] = seen
            print(f"large-session: {self.name}: app environment ({which} launch): {json.dumps(seen)}", flush=True)
        self.app = self.fixture.App(self.bench.socket)
        self.find_daemon()

    def note_agents(self, phase):
        now = agent_processes(self.mock, self.bench.app)
        gone_all = died(self.seen, now)
        # Only a mock chat's own process is the load: the bundle's other agent hosts (titles, the Chief) come and go.
        gone = [pid for pid in gone_all if self.seen[pid]["kind"] == "mock_codex"]
        self.seen.update(now)
        agents = self.report["agents"]
        agents.setdefault("phases", {})[phase] = {
            "mock_codex": sum(1 for p in now.values() if p["kind"] == "mock_codex"),
            "mock_pool_server": sum(1 for p in now.values() if p["kind"] == "mock_pool_server"),
            "codex_link": sum(1 for p in now.values() if p["kind"] == "codex_link"),
            "agent_host": sum(1 for p in now.values() if p["kind"] == "agent_host"),
            "rss_mb": round(sum(p["rss_kb"] for p in now.values()) / 1024, 1), "gone_since_last": len(gone)}
        # Not deaths: acpmux stops an idle chat's process. A death is a turn that failed or was cut (`turn_runs`).
        agents["processes_ended"] = sorted(set(agents.get("processes_ended") or []) | set(gone))
        agents["seen_max"] = sum(1 for p in self.seen.values() if p["kind"] == "mock_codex")
        agents["hosts_ended"] = agents.get("hosts_ended", 0) + len(gone_all) - len(gone)
        return now

    # ----- phases

    def seed_mock(self) -> dict:
        """The mock chats, terminals and pages (`cmux dev stress-mock seed`), every side the same session.

        The seeder opens twelve chats at a time and each names its sidebar group by its label; the app puts a chat in
        the group of that name its sidebar lists and makes one when it lists none. Two first chats of one group that
        arrived together both made it, and every later `workspace group NAME add` was then refused as ambiguous: 0 to
        15 failed steps a side, each leaving a workspace outside its group, and 1,501 to 1,516 workspaces where 1,500
        were asked (six sides of one run on one Mac: 7, 0, 7, 8, 8, 0 failed; 2026-12-07). The seeder is the app's own
        CLI, the commit under test's, so the order is made here: first as many chats as there are groups and nothing
        else (the first SEED_GROUPS seats are one a group, so each makes its own and none shares one), then, once the
        app lists those groups, the whole seed, which finds the first chats made (the seeder keeps its state) and
        adds the rest to groups that exist. The seeder's `ok` is not taken for the outcome: a step that failed makes
        `ok` false here, and the names the app lists twice are counted."""
        started = time.monotonic()
        common = ["dev", "stress-mock", "seed", "--tag", self.bench.tag, "--groups", str(SEED_GROUPS), "--mock", self.mock,
                  # The mock asks for an approval on about one turn in eight and nobody answers: with the default 120 s
                  # such a turn held its chat for two minutes, so a phase measured approval timeouts, and the small
                  # arm's churn finished no turn at all (all its chats were waiting).
                  "--approval-timeout", str(self.opts.approval_timeout), "--json", *(["--pool"] if self.opts.mock_pool else [])]
        first = None
        if self.agents > SEED_GROUPS:
            reply = self.cli(*common, "--count", str(SEED_GROUPS), "--terminals", "0", timeout=self.opts.seed_timeout)
            first = {"chats": reply.get("chats"), "failed": reply.get("failed"), "error": reply.get("error"), "groups_listed": 0}
            deadline = time.monotonic() + 30
            while time.monotonic() < deadline:  # bounded: the app's own list of groups is the thing waited for
                first["groups_listed"] = len({g.get("name") for g in self.topo().get("workspace_groups") or []})
                if first["groups_listed"] >= SEED_GROUPS:
                    break
                time.sleep(0.5)
            first["seconds"] = round(time.monotonic() - started, 1)
        reply = self.cli(*common, "--count", str(self.agents), "--terminals", str(min(200, max(2, self.agents // 3))),
                         timeout=self.opts.seed_timeout)
        mock = {k: reply.get(k) for k in ("ok", "chats", "terminals", "made", "failed", "firstFailure", "error", "pool")}
        names = [str(g.get("name")) for g in self.topo().get("workspace_groups") or []]
        return seed_outcome(mock, first, names, round(time.monotonic() - started, 1))

    def seed(self):
        seed: dict = {}
        started = time.monotonic()
        if self.agents:
            seed["mock"] = self.seed_mock()
            self.say(f"mock chats: {json.dumps(seed['mock'])}")
        mock_chats = int((seed.get("mock") or {}).get("chats") or 0)
        self.report["agents"]["chats"] = mock_chats
        lanes = max(0, self.workspaces - mock_chats - int((seed.get("mock") or {}).get("terminals") or 0) - 1)
        if self.saved is not None:
            # The session came from the saved fixture: only the lane chats the actions work on are opened live.
            lanes = min(lanes, self.opts.fixture_lanes)
        sessions = [str(uuid.uuid4()) for _ in range(lanes)]
        self.sessions = sessions
        self.pages = LocalPages()
        seed["lanes"] = self.call("debug.scale_fixture", {"chiefs": self.opts.chiefs, "sessions": sessions})
        began = time.monotonic()
        created, errors = self.fixture.open_workspaces(self.app, sessions, began + self.opts.seed_timeout, threads=8)
        self.created = created
        self.call("debug.scale_fixture", {"chiefs": self.opts.chiefs, "sessions": sessions})
        seed["lane_workspaces"] = {"created": len(created), "seconds": round(time.monotonic() - began, 1), "errors": errors}
        made = len(created) + mock_chats + int((seed.get("mock") or {}).get("terminals") or 0) + 1
        # What the app itself lists, not the sum of what the seed was answered: the size every row is read against.
        listed = self.count("workspaces")
        seed["workspaces_made"], seed["workspaces"] = made, listed if listed is not None else made
        seed["seconds"] = round(time.monotonic() - started, 1)
        seed["s_per_workspace"] = round(seed["seconds"] / max(1, made - 1), 4)
        if self.saved is not None:
            seed["fixture"] = dict(self.saved, tag=self.bench.tag)  # a fixture is its tag's: the report says which
        # The workspace the chat tabs go to: a lane chat in the middle of the list, off screen, picked before the mix
        # (which leaves it as it is) and kept for every phase.
        self.far_ws = created[len(created) // 2] if created else None
        self.report["seed"] = seed
        self.say(f"seeded {seed['workspaces']} of {self.workspaces} workspaces in {seed['seconds']} s")
        time.sleep(15)  # the seed's own flushes and writes land before the idle window
        self.note_agents("seed")

    def doctor(self, seconds, name):
        """`cmux app perf doctor` over `seconds`: the numbers of one window, and the raw report in --out."""
        # The journal's counters are cleared when the window opens, then read at both ends: nothing clears them in
        # between (this window is one blocking call), and a count that went backwards is reported as unread, never
        # as a negative number.
        window = self.hang_window()
        hangs_before = self.call("app.hangs", {"limit": 1}, timeout=30)
        reply = self.cli("--app-socket", self.bench.socket, "app", "perf", "doctor", "--record", f"{int(seconds)}s",
                         "--top", "30", "--json", timeout=seconds + 120)
        hangs_after = self.call("app.hangs", {"limit": 1}, timeout=30)
        journal = self.hang_close(window)
        with open(os.path.join(self.out, f"doctor-{name}.json"), "w") as handle:
            json.dump(reply, handle, indent=1)
        out: dict = {"seconds": seconds}
        if reply.get("error"):
            out["doctor_error"] = str(reply["error"])[:300]
        rows = ((reply.get("processes") or {}).get("rows")) or []
        role = lambda r: sum(number(x.get("cpu_pct")) or 0 for x in rows if x.get("role") == r)  # noqa: E731
        if rows:
            out["app_cpu_pct"], out["daemon_cpu_pct"] = round(role("app"), 1), round(role("daemon"), 1)
            out["child_cpu_pct"] = round(role("child"), 1)
            out["disk_write_bytes_per_s"] = round(sum(number(x.get("disk_write_bytes_per_s")) or 0 for x in rows))
            out["daemon_disk_write_bytes_per_s"] = round(sum(number(x.get("disk_write_bytes_per_s")) or 0
                                                             for x in rows if x.get("role") == "daemon"))
            out["daemon_disk_write_bytes_per_min"] = out["daemon_disk_write_bytes_per_s"] * 60
            out["processes"] = len(rows)
            out["memory_mb"] = round(sum(number(x.get("memory_bytes")) or 0 for x in rows) / 1e6, 1)
        frames = reply.get("frames") or {}
        out.update({f"frame_{k}": frames.get(k) for k in ("p95_ms", "p99_ms") if k in frames})
        out["frames"], out["frames_missed"] = frames.get("frames"), frames.get("missed")
        out["main_task"] = main_task_runs(reply.get("passes") or {})
        delta = lambda key: (number(hangs_after.get(key)) or 0) - (number(hangs_before.get(key)) or 0)  # noqa: E731
        if "error" not in hangs_before and "error" not in hangs_after and min(delta(k) for k in ("count", "over_100ms", "over_250ms", "total_ms")) >= 0:
            out["stalls"], out["over_100ms"], out["over_250ms"] = int(delta("count")), int(delta("over_100ms")), int(delta("over_250ms"))
            out["stall_ms"] = round(delta("total_ms"), 1)
            out["stall_ms_per_min"] = round(delta("total_ms") * 60 / max(1, seconds), 1)
            out["main_thread_busy_share"] = hangs_after.get("main_thread_busy_share")
        elif journal.get("stalls") is not None:
            # The counters could not be compared: the journal's own records of the window, a floor when the ring lost some.
            out.update({k: journal[k] for k in ("stalls", "over_100ms", "over_250ms", "stall_ms")})
            out["stall_ms_per_min"] = round(journal["stall_ms"] * 60 / max(1, seconds), 1)
        out["stall_owners_ms"], out["stalls_lost_by_ring"] = journal.get("owners_ms"), journal.get("lost")
        out["longest_stalls"] = journal.get("longest")
        return out

    # ----- what the session holds, and the two workspaces every phase works on

    def topo(self) -> dict:
        snap = self.call("snapshot.get", timeout=180)
        topology = snap.get("topology") or snap
        return topology if isinstance(topology, dict) else {}

    def view(self, ref, topology=None) -> dict:
        """One workspace, flat: {"panes": [{"id", "tabs": [...]}], ...}; {} when the session has no such workspace."""
        import large_session_kinds
        return large_session_kinds.workspace_view(topology if topology is not None else self.topo(), ref)

    def count(self, what, ref=None):
        """One number of the session, read from the app's own topology: `workspaces`, or the `tabs` or `panes` of the
        workspace `ref`. None when it can not be read (the workspace is gone, the snapshot failed)."""
        topology = self.topo()
        if what == "workspaces":
            rows = topology.get("workspaces")
            return len(rows) if isinstance(rows, list) else None
        view = self.view(ref, topology)
        if not view:
            return None
        return len(view["panes"]) if what == "panes" else sum(len(p["tabs"]) for p in view["panes"])

    def focused(self) -> dict:
        return (self.topo().get("focus") or {})

    def go(self, ref) -> dict:
        """The window shows the workspace `ref`; an error unless it then does (a switch that was refused, or that the
        window did not take, must not let the next focused action land somewhere else)."""
        reply = self.act("goToWorkspace", workspace=ref)
        if refusal(reply):
            return {"error": f"goToWorkspace {ref}: {refusal(reply)}"}
        for _ in range(20):
            if self.focused().get("workspace") == ref:
                return reply
            time.sleep(0.1)
        return {"error": f"goToWorkspace {ref} ran, and the window shows {self.focused().get('workspace')}"}

    def survived(self, phase):
        """After `phase`: the bench workspace it worked in is still in the session. One that is gone is a failure of
        that phase by name (`targets_lost`), found here and not by whatever runs next."""
        ref = getattr(self, "bench_ws", None)
        ok = bool(ref) and ref in self.workspace_ids()
        self.report.setdefault("bench_workspace_after", {})[phase] = ok
        if ref and not ok:
            self.lost(f"after {phase}: the bench workspace {ref} was gone")
        return ok

    def lost(self, text):
        self.report.setdefault("targets_lost", []).append(text)
        self.say(f"TARGET LOST: {text}")

    def ensure_targets(self, phase) -> bool:
        """Before `phase`: the bench workspace and the far one still exist, one window holds the session, and the
        window shows the bench workspace. One that is gone is reported (`targets_lost`: the run is then blind) and
        made or picked again, so the phases after it still measure what they say."""
        topology = self.topo()
        ids = {w.get("id") for w in topology.get("workspaces") or []}
        if not ids:
            self.lost(f"before {phase}: the app listed no workspace")
            return False
        windows = len(topology.get("windows") or [])
        if windows != 1 and not self.report.get("windows_seen"):
            self.report["windows_seen"] = windows  # said once: every later phase would only repeat it
            self.lost(f"before {phase}: {windows} windows hold the session, not one")
        if getattr(self, "bench_ws", None) not in ids:
            if getattr(self, "bench_ws", None):
                self.lost(f"before {phase}: the bench workspace {self.bench_ws} was gone")
            made = self.act("workspace.newAtBottom")
            self.bench_ws = next((str(r) for r in made.get("created") or [] if str(r).startswith("ws_")), None)
            if not self.bench_ws:
                self.lost(f"before {phase}: no bench workspace could be made: {refusal(made) or made}")
                return False
        if getattr(self, "far_ws", None) not in ids or self.far_ws == self.bench_ws:
            if getattr(self, "far_ws", None) and self.far_ws != self.bench_ws:
                self.lost(f"before {phase}: the far workspace {self.far_ws} was gone")
            live = [ref for ref in self.created if ref in ids and ref != self.bench_ws]
            self.far_ws = live[len(live) // 2] if live else self.bench_ws
        went = self.go(self.bench_ws)
        if went.get("error"):
            self.lost(f"before {phase}: {went['error']}")
            return False
        return True

    # ----- the hang journal, read by sequence

    def hang_window(self) -> dict:
        """Opens a window on the watchdog's journal: every stall recorded from now belongs to it, by its sequence
        number. The journal's own counters are cleared for `max_gap_ms` (the longest gap, stalls under the threshold
        too), which has no sequence; no count of the window is the difference of two readings."""
        reply = self.call("debug.hangs", {"limit": 1}, timeout=60)
        newest = max([int(number(r.get("sequence")) or 0) for r in reply.get("records") or [] if isinstance(r, dict)] + [self.hang_seq])
        self.hang_seq = newest
        self.call("debug.hangs", {"clear": True, "limit": 0}, timeout=60)
        return {"after": newest, "records": {}, "error": refusal(reply) or None}

    def hang_drain(self, window) -> dict:
        """Takes the window's records the journal holds now (a long window is drained while it runs: the ring keeps
        HANG_RING records). The reply, for its counters."""
        cursor = max([window["after"]] + list(window["records"]))
        reply = self.call("debug.hangs", {"after": cursor, "limit": HANG_RING}, timeout=120)
        if refusal(reply):
            window["error"] = refusal(reply)
            return reply
        for record in reply.get("records") or []:
            if isinstance(record, dict) and int(number(record.get("sequence")) or 0) > window["after"]:
                kept = slim_stall(record)
                kept["kind"] = record.get("kind") or "stall"
                window["records"][kept["sequence"]] = kept
        self.hang_seq = max([self.hang_seq] + list(window["records"]))
        return reply

    def hang_close(self, window) -> dict:
        """The window's stalls (`stall_summary`), `max_gap_ms`, and its longest records. A journal that could not be
        read gives None counts, never zeros."""
        reply = self.hang_drain(window)
        records = list(window["records"].values())
        if window.get("error"):
            return {"stalls": None, "stall_ms": None, "max_ms": None, "over_100ms": None, "over_250ms": None,
                    "max_gap_ms": None, "journal_error": window["error"], "records": records}
        out = stall_summary(records, window["after"])
        out["max_gap_ms"] = round(max(number(reply.get("max_gap_ms")) or 0, out["max_ms"]), 1)
        out["longest"] = sorted((r for r in records if r["kind"] == "stall"), key=lambda r: -r["duration_ms"])[:5]
        out["records"] = records
        return out

    def one_action(self, name, body, rounds, probe=None, expected=None, settle=1.0):
        """`body(i)` `rounds` times alone: the counters, the main-task runs, the stalls and the longest gap, the calls'
        wall time. `probe()` is a count the action changes (read before and after, outside the measured window) and
        `expected` its change per round: a row whose rounds were refused, or whose count did not change by that much,
        carries `error` and is no measurement (the verdict names it; it is not compared between the arms)."""
        before = probe() if probe else None
        self.call("debug.sidebar_perf", {"reset": True})
        self.call("perf.record", {"action": "start"})
        window = self.hang_window()
        times, errors, steps = [], [], []
        for index in range(rounds):
            began, u0 = time.monotonic(), uptime_ns()
            try:
                reply = body(index) or {}
            except Exception as error:  # noqa: BLE001  one action's failure must not lose the others' numbers
                reply = {"error": f"{type(error).__name__}: {error}"}
            times.append(round((time.monotonic() - began) * 1000, 2))
            steps.append((u0, uptime_ns()))
            if refusal(reply):
                errors.append(refusal(reply))
            time.sleep(0.5)  # the action's follow-up work lands inside its own window
        time.sleep(settle)
        hangs = self.hang_close(window)
        record = self.call("perf.record", {"action": "stop"}, timeout=60)
        counters = self.call("debug.sidebar_perf", {"reset": False})
        after = probe() if probe else None
        runs = main_task_runs(record)
        per_step = [near_stalls(hangs["records"], u0, u1) for u0, u1 in steps]
        row = {"rounds": rounds, "counts": per_action(counters, rounds), "main_task_runs": round(runs["total"] / rounds, 2),
               "main_task_owners": runs["owners"], "watched_owner_runs": watched_runs(runs["owners"], rounds),
               "stall_ms": hangs["stall_ms"], "call_ms_p50": pct(times, .5), "call_ms_p95": pct(times, .95),
               "max_gap_ms": hangs["max_gap_ms"], "stalls": hangs["stalls"], "over_100ms": hangs["over_100ms"],
               "stalled_ms_per_action": [s["stalled_ms"] for s in per_step], "stall_owners": hangs.get("owners_ms"),
               "longest_stalls": hangs.get("longest")}
        if hangs.get("journal_error"):
            row["journal_error"] = hangs["journal_error"]
        if "error" in counters:
            row["counts_error"] = str(counters["error"])[:200]
        if probe:
            row["effect"] = {"before": before, "after": after, "expected": None if expected is None else expected * rounds}
        wrong = effect_error(name, None if expected is None else expected * rounds, before, after) if probe else None
        if errors:
            # Loud: a refused round is a failed row, whatever share of the rounds it was.
            row["error"] = f"{len(errors)} of {rounds} rounds refused: {errors[0]}"
            row["refusals"] = errors[:3]
        elif wrong:
            row["error"] = wrong
        gap = row["max_gap_ms"]
        self.say(f"{name}: rows_made {row['counts'].get('rows_made')}, rows_walked {row['counts'].get('rows_walked')}, "
                 f"main tasks {row['main_task_runs']}, call p95 {row['call_ms_p95']} ms, gap {gap if gap is None else round(gap)} ms, "
                 f"stalls {row['stalls']} ({row['stall_ms']} ms)"
                 + (f" ERROR {row['error']}" if row.get("error") else ""))
        return row

    def actions(self):
        rounds = self.opts.rounds
        self.call("perf.probes.enable", {"on": True, "ttl_s": 3600})
        rows = self.report["actions"] = {}
        if not self.ensure_targets("actions"):
            self.report["actions_error"] = "no bench workspace"
            return
        time.sleep(2)
        new: list = []
        # The targets are read when used: `ensure_targets` may have had to make or pick one again.
        workspaces = lambda: self.count("workspaces")  # noqa: E731
        bench_tabs, bench_panes = (lambda: self.count("tabs", self.bench_ws)), (lambda: self.count("panes", self.bench_ws))  # noqa: E731
        far_tabs = lambda: self.count("tabs", self.far_ws)  # noqa: E731

        def new_workspace(_):
            reply = self.act("workspace.newAtBottom")
            refs = [str(r) for r in reply.get("created") or [] if str(r).startswith("ws_")]
            new.extend(refs)
            return reply if refs or refusal(reply) else {"error": f"workspace.newAtBottom named no workspace: {str(reply)[:200]}"}

        def close_workspace(index):
            if index >= len(new):
                return {"error": "no workspace to close"}
            # By the workspace's own id: a go-then-close of "the focused workspace" closes whatever the window shows
            # when the switch does not land, and that was the bench workspace.
            return self.close_workspace(new[index])

        def switch(index):
            # The bare action, as the key sends it; where the window ended up is read after the row.
            return self.act("goToWorkspace", workspace=self.far_ws if index % 2 == 0 else self.bench_ws)

        def bench_name():
            return next((w.get("name") for w in self.topo().get("workspaces") or [] if w.get("id") == self.bench_ws), None)

        rows["new_workspace"] = self.one_action("new_workspace", new_workspace, rounds, workspaces, +1)
        rows["close_workspace"] = self.one_action("close_workspace", close_workspace, rounds, workspaces, -1)
        self.ensure_targets("the tab actions")
        time.sleep(1)
        rows["new_tab"] = self.one_action("new_tab", lambda _: self.act("newSurface"), rounds, bench_tabs, +1)
        rows["close_tab"] = self.one_action("close_tab", lambda _: self.act("closeTab"), rounds, bench_tabs, -1)
        rows["new_page_tab"] = self.one_action("new_page_tab", lambda _: self.act("newTab.page"), rounds, bench_tabs, +1)
        rows["close_page_tab"] = self.one_action("close_page_tab", lambda _: self.act("closeTab"), rounds, bench_tabs, -1)
        if self.report["agents"].get("chats") and self.far_ws != self.bench_ws:
            chat_tabs: list = []
            rows["new_chat_tab"] = self.one_action("new_chat_tab", lambda i: self.new_chat_tab(self.far_ws, i, chat_tabs), rounds,
                                                   far_tabs, +1, settle=2.0)
            rows["new_chat_tab"]["off_screen"] = self.focused().get("workspace") != self.far_ws
            if not rows["new_chat_tab"]["off_screen"] and not rows["new_chat_tab"].get("error"):
                rows["new_chat_tab"]["error"] = "the window showed the workspace the chat tabs were made in"
            self.note_agents("new_chat_tab")
            rows["close_chat_tab"] = self.one_action("close_chat_tab", lambda i: self.close_tab(chat_tabs[i]) if i < len(chat_tabs)
                                                     else {"error": "no chat tab to close"}, rounds, far_tabs, -1)
            self.stop_chats()
        self.ensure_targets("the pane actions")
        rows["split"] = self.one_action("split", lambda _: self.act("splitRight"), rounds, bench_panes, +1)
        rows["close_pane"] = self.one_action("close_pane", lambda _: self.act("closePane"), rounds, bench_panes, -1)
        rows["switch"] = self.one_action("switch", switch, rounds * 2)
        # One window of rows, for the bound of a switch that leaves the view (count_rows): read once, outside the measured window.
        rows["switch"].update(window_rows(self.call("debug.sidebar_rows", timeout=120)))
        shown = self.focused().get("workspace")
        if shown != self.bench_ws and not rows["switch"].get("error"):
            rows["switch"]["error"] = f"after the last switch the window shows {shown}, not the bench workspace {self.bench_ws}"
        self.ensure_targets("rename")
        rows["rename"] = self.one_action("rename", lambda i: self.act("renameWorkspace", name=f"bench {i}"), rounds)
        if bench_name() != f"bench {rounds - 1}" and not rows["rename"].get("error"):
            rows["rename"]["error"] = f"renameWorkspace ran and the bench workspace is named {bench_name()!r}"
        rows["agent_event"] = self.one_action("agent_event", lambda _: self.call("debug.scale_fixture", {"tick": 1}), rounds * 2)

        def scroll(_):
            for dy in (-40, 40):
                for _step in range(15):
                    self.call("debug.sidebar_wheel", {"x": 120, "y": 400, "dy": dy, "count": 3})
                    time.sleep(0.05)
            return {}

        # The sidebar scrolled down and back, with the display's frames over the scroll (`debug.frames`).
        self.call("debug.frames", {"action": "start"})
        rows["sidebar_scroll"] = self.one_action("sidebar_scroll", scroll, 2)
        frames = self.call("debug.frames", {"action": "stop"})
        rows["sidebar_scroll"]["frames"] = {k: frames.get(k) for k in ("frames", "refresh_ms", "p50_ms", "p95_ms", "p99_ms",
                                                                    "max_ms", "missed", "main_p95_ms", "main_total_ms") if k in frames}
        self.report["scroll"] = {"frames": frames.get("frames"), "frames_missed": frames.get("missed"),
                                 "frame_p95_ms": frames.get("p95_ms"), "main_p95_ms": frames.get("main_p95_ms")}
        self.note_agents("actions")

    def close_workspace(self, ref) -> dict:
        """Closes the workspace `ref` and no other: by its id as the action's target, without focus. Where the app
        refuses a target for this action, the window is first shown `ref` (checked) and only then sent the focused
        close; a switch that did not land closes nothing."""
        reply = self.act("closeWorkspace", target=f"workspace:{ref}", focus=False, confirm=True)
        if not refusal(reply):
            return reply
        if ref not in self.workspace_ids():
            return reply
        went = self.go(ref)
        return went if went.get("error") else self.act("closeWorkspace", confirm=True)

    def close_tab(self, tab) -> dict:
        """Closes the tab `tab` by target, without focus: never the focused tab in its place."""
        return self.act("closeTab", target=tab if str(tab).startswith("tab") else f"tab:{tab}", focus=False)

    def chat_tab_load(self):
        """The stall of 2026-12-06, as keys-test measured it on the person's session: while the mock chats stream
        turns, a new agent chat tab is made in a workspace that is not on screen and already holds a chat, a few seconds
        apart; each is charged the stalls that began from 50 ms before its call to 1.5 s after its answer. Then every
        tab made is closed again and the window must still show the workspace it showed."""
        out = self.report["chat_tab_load"] = {}
        steps_wanted = self.opts.load_chat_tabs
        if steps_wanted <= 0 or not self.report["agents"].get("chats"):
            out["skipped"] = "no mock chat in this arm" if steps_wanted > 0 else "--load-chat-tabs 0"
            return
        if not self.ensure_targets("chat tabs under load") or self.far_ws == self.bench_ws:
            out["error"] = "no far workspace to open the chat tabs in"
            return
        far, gap = self.far_ws, self.opts.load_gap
        shown, tabs_before = self.focused().get("workspace"), self.count("tabs", far)
        # Turns start faster here than in the churn, so most mock chats are mid-turn when the first tab is made.
        driver, log = self.start_turns(steps_wanted * (gap + 6) + 40, "chat-tab-load", rate=self.opts.load_rate)
        time.sleep(min(20.0, 4 + self.report["agents"]["chats"] / max(1.0, self.opts.load_rate)))
        self.call("debug.sidebar_perf", {"reset": True})
        self.call("perf.record", {"action": "start"})
        window = self.hang_window()
        steps, tabs = [], []
        window_began, spans = time.monotonic(), {"tab": [], "control": []}
        try:
            for index in range(steps_wanted):
                began, u0 = time.monotonic(), uptime_ns()
                reply = self.new_chat_tab(far, index, tabs)
                steps.append({"call_ms": round((time.monotonic() - began) * 1000, 1), "u0": u0, "u1": uptime_ns(),
                              "error": refusal(reply) or None})
                # Long enough for the tab's own window (1.5 s past its answer) and a control window of the same
                # length after it, in which nothing is asked of the app: what the streaming chats stall by themselves.
                time.sleep(max(gap, 2 * (time.monotonic() - began) + 3.6))
                self.hang_drain(window)
        finally:
            hangs = self.hang_close(window)
            record = self.call("perf.record", {"action": "stop"}, timeout=120)
            counters = self.call("debug.sidebar_perf", {"reset": False})
            window_s = max(0.1, time.monotonic() - window_began)
            turns = self.end_turns(driver, log, wait=5)
        for step in steps:
            u0, u1 = step.pop("u0"), step.pop("u1")
            step.update(near_stalls(hangs["records"], u0, u1))
            # The control window: as long as the tab's, starting where the tab's ends.
            start = u1 + STALL_AFTER_NS + 1e6
            control = near_stalls(hangs["records"], start + STALL_BEFORE_NS, start + STALL_BEFORE_NS + (u1 - u0))
            step["control_stalled_ms"], step["control_longest_ms"] = control["stalled_ms"], control["longest_ms"]
            step["control_stalls"] = control["stalls"]
            step["excess_ms"] = round(max(0.0, step["stalled_ms"] - control["stalled_ms"]), 1)
            spans["tab"].append((u0 - STALL_BEFORE_NS, u1 + STALL_AFTER_NS))
            spans["control"].append((start, start + (u1 - u0) + STALL_BEFORE_NS + STALL_AFTER_NS))
        tabs_made = self.count("tabs", far)
        closed = [refusal(self.close_tab(tab)) for tab in tabs]
        time.sleep(2)
        self.stop_chats()
        runs = main_task_runs(record)
        # The same window cut in two: the stretches around a tab and the stretches with none, each with its own stalls,
        # owners and unnamed frames; and the whole window's rates, so two builds are compared at an equal turn rate.
        split = {}
        for name, pairs in spans.items():
            inside = [r for r in hangs["records"] if any(a <= (number(r.get("start_uptime_ns")) or 0) <= b for a, b in pairs)]
            part = stall_summary(inside, 0)
            seconds = sum(b - a for a, b in pairs) / 1e9
            split[name] = {"seconds": round(seconds, 2), "stalls": part["stalls"], "stall_ms": part["stall_ms"],
                           "stall_ms_per_s": round(part["stall_ms"] / max(0.1, seconds), 1), "over_100ms": part["over_100ms"],
                           "owners_ms": part["owners_ms"], "unnamed_by_frames": part["unnamed_by_frames"]}
        out["windows"] = split
        out["rates"] = {"seconds": round(window_s, 1), "turns_per_s": round((number((turns or {}).get("turns")) or 0) / window_s, 2),
                        "main_task_runs_per_s": round(runs["total"] / window_s, 1),
                        "main_task_owners_per_s": {k: round(v / window_s, 1) for k, v in list(runs["owners"].items())[:15]},
                        "sidebar_counts_per_s": {k: round(v * 1.0 / window_s, 1) for k, v in per_action(counters, 1).items()}}
        charged = sorted(s["stalled_ms"] for s in steps if not s["error"])
        excess = sorted(s["excess_ms"] for s in steps if not s["error"])
        background = sorted(s["control_stalled_ms"] for s in steps if not s["error"])
        out.update({"steps": steps, "turns": turns, "workspace": far, "off_screen": shown != far,
                    "selection_kept": self.focused().get("workspace") == shown,
                    "tabs": {"before": tabs_before, "made": tabs_made, "after_close": self.count("tabs", far)},
                    "stalls": hangs["stalls"], "stall_ms": hangs["stall_ms"], "max_ms": hangs["max_ms"],
                    "over_100ms": hangs["over_100ms"], "over_250ms": hangs["over_250ms"], "lost": hangs.get("lost"),
                    "stall_owners_ms": hangs.get("owners_ms"), "longest_stalls": hangs.get("longest"),
                    "unnamed_by_frames": hangs.get("unnamed_by_frames"),
                    "stalled_ms_per_tab": {"min": charged[0] if charged else None, "median": pct(charged, .5),
                                           "max": charged[-1] if charged else None},
                    "control_stalled_ms_per_window": {"min": background[0] if background else None, "median": pct(background, .5),
                                                      "max": background[-1] if background else None},
                    "excess_ms_per_tab": {"min": excess[0] if excess else None, "median": pct(excess, .5),
                                          "max": excess[-1] if excess else None},
                    "longest_ms": max([s["longest_ms"] for s in steps] or [0]),
                    "owners": sorted({o for s in steps for o in s["owners"]}),
                    "watched_owner_runs": watched_runs(runs["owners"], max(1, len(steps))),
                    "real_session_ms": list(REPRO_REAL_MS), "floor_ms": REPRO_FLOOR_MS})
        # Reproduced: a tab stalls the main thread REPRO_FLOOR_MS or more beyond what the same stretch of streaming
        # stalls with no tab made. (Without the control, 200 streaming chats alone read as the stall on a fixed build.)
        out["reproduces_stall"] = bool(excess) and pct(excess, .5) >= REPRO_FLOOR_MS
        failed = [s["error"] for s in steps if s["error"]]
        if failed:
            out["error"] = f"{len(failed)} of {len(steps)} chat tabs were not made: {failed[0]}"
        elif None in (tabs_before, tabs_made) or tabs_made - tabs_before != len(steps):
            out["error"] = f"{len(steps)} chat tabs were answered as made and the workspace went from {tabs_before} to {tabs_made} tabs"
        elif any(closed) or out["tabs"]["after_close"] != tabs_before:
            out["error"] = f"the chat tabs were not all closed again: {out['tabs']} {[c for c in closed if c][:1]}"
        elif not out["off_screen"] or not out["selection_kept"]:
            out["error"] = f"the window showed {shown} before and {self.focused().get('workspace')} after; the tabs went to {far}"
        elif hangs.get("journal_error"):
            out["error"] = f"the hang journal could not be read: {hangs['journal_error']}"
        self.say(f"chat tabs under load: stalled ms per tab {out['stalled_ms_per_tab']}, with no tab {out['control_stalled_ms_per_window']}, "
                 f"excess {out['excess_ms_per_tab']}, longest {out['longest_ms']} ms, "
                 f"owners {out['owners']}, link-place runs per tab {out['watched_owner_runs'].get('AgentPaneLinkPlaces')}, "
                 f"turns {turns}, reproduces the 2026-12-06 stall: {out['reproduces_stall']}"
                 + (f" ERROR {out['error']}" if out.get("error") else ""))
        self.note_agents("chat_tab_load")

    def start_turns(self, seconds, name, rate=None):
        """`stress-mock run` for `seconds`: the mock chats take turns. (the process this script started, its log) or
        (None, None) with no mock chat."""
        if not self.report["agents"].get("chats"):
            return None, None
        env = self.cli_env()
        log = open(os.path.join(self.out, f"stress-mock-run-{name}.log"), "w")
        driver = subprocess.Popen([self.bench.cli, "dev", "stress-mock", "run", "--tag", self.bench.tag, "--rate",
                                   str(rate or self.opts.rate), "--active", str(max(1, self.report["agents"]["chats"] * 4 // 5)),
                                   "--seconds", str(int(seconds)), "--json"], stdout=log, stderr=subprocess.STDOUT, env=env)
        return driver, log

    def end_turns(self, driver, log, wait=60):
        """Ends the driver this script started (its own PID) and reads its summary line."""
        if not driver:
            return None
        try:
            driver.wait(wait)
        except subprocess.TimeoutExpired:
            driver.terminate()  # the PID this script started
            try:
                driver.wait(20)
            except subprocess.TimeoutExpired:
                driver.kill()
        log.close()
        try:
            with open(log.name) as handle:
                lines = handle.read().splitlines()
            done = next((json.loads(l) for l in reversed(lines) if l.startswith("{")), {})
            out = dict({k: done.get(k) for k in ("turns", "failed", "cut", "reconnects", "error")}, exit=driver.returncode)
            # Since cmux#76698 the driver says why: each refused start's text, turns ended by an unanswered approval,
            # how every turn ended, chats still mid-turn from an earlier run. An older app's driver has none of these.
            out.update({k: done[k] for k in ("failures", "approval_timeouts", "ends", "carried_over") if k in done})
        except (OSError, ValueError):
            out = {"exit": driver.returncode}
        # Every run of turns, by its name: what "no agent died" is read from (a turn that failed or was cut).
        run = os.path.basename(log.name)[len("stress-mock-run-"):-len(".log")]
        # What the chats were doing when the run ended (a turn that never ends shows as running here, run after run),
        # and the driver's last progress lines.
        status = self.cli("dev", "stress-mock", "status", "--tag", self.bench.tag, "--json", timeout=120)
        out["status_after"] = {k: status.get(k) for k in status if isinstance(status.get(k), (int, float, str, bool))} or str(status)[:300]
        try:
            with open(log.name) as handle:
                out["last_lines"] = [l.strip()[:200] for l in handle if l.startswith("stress-mock:")][-3:]
        except OSError:
            pass
        out["agent_processes"] = self.agent_census()
        out["approval_timeout_s"] = self.opts.approval_timeout
        self.report.setdefault("turn_runs", []).append(dict(out, run=run))
        # A turn waiting for an approval ends by itself after the timeout: the next phase starts on chats that are free.
        time.sleep(self.opts.approval_timeout + 2)
        # `agents.died`: one entry per agent that died, which is a turn that failed or was cut (never an ended process).
        self.report["agents"].setdefault("died", []).extend(
            [f"{run}: a turn failed"] * int(out.get("failed") or 0) + [f"{run}: a turn was cut"] * int(out.get("cut") or 0))
        return out

    def kinds(self):
        """Every kind of tab and surface the app itself lists (`action.list`: each `new.<kind>.tab`, and a kind's other
        places), created, switched to and closed in the bench workspace: a row per kind, and the kinds not made, with why."""
        listed = self.call("action.list", timeout=60)
        entries = listed.get("actions") or listed.get("result") or []
        ids = sorted({str(e.get("id") if isinstance(e, dict) else e) for e in entries} - {"None"})
        out = self.report["kinds"] = {"actions_listed": len(ids), "rows": {}, "not_created": {}}
        if not ids:
            out["error"] = f"action.list named no action: {str(listed)[:200]}"
            return
        if not self.ensure_targets("kinds"):
            out["error"] = "no bench workspace"
            return
        time.sleep(1)
        rounds = max(2, self.opts.rounds // 2)
        bench_tabs, bench_panes = (lambda: self.count("tabs", self.bench_ws)), (lambda: self.count("panes", self.bench_ws))  # noqa: E731
        workspaces = lambda: self.count("workspaces")  # noqa: E731
        made = {i.split(".")[1]: {"create": i} for i in ids if i.startswith("new.") and i.endswith(".tab") and i.count(".") == 2}
        for name, action in (("browser.chromium", "openBrowser.chromium"), ("browser.webkit", "openBrowser.webkit")):
            if action in ids:
                made[name] = {"create": action, "url": True}
        out["tab_kinds"] = sorted(made)
        session = None
        for kind, how in sorted(made.items()):
            if kind == "agentChat" and not self.report["agents"].get("chats"):
                out["not_created"][kind] = "no mock agent in this run: a real agent chat would need an account"
                continue
            create = lambda _i, how=how: self.act(how["create"], **({"url": self.pages.url()} if how.get("url") else {}))  # noqa: E731
            # Counted, not matched by id: the app gives a tab it made ahead of the daemon a new id afterwards, so a tab
            # "not in the set from before" may be one that was there (closing those closed the whole workspace).
            keep, had = self.tab_ids(self.bench_ws), bench_tabs()
            row = {"create": self.one_action(f"kind {kind} create", create, rounds, bench_tabs, +1)}
            now = bench_tabs()
            grew = (now - had) if None not in (now, had) else 0
            if grew == rounds and not row["create"].get("error"):
                row["switch"] = self.one_action(f"kind {kind} switch", lambda i: self.act("nextSurface"), rounds * 2)
                row["close"] = self.one_action(f"kind {kind} close", lambda i: self.act("closeTab"), rounds, bench_tabs, -1)
            # What the kind left in the bench workspace: as many tabs as it has over its count from before, closed by
            # id, and only tabs that were not there before.
            now = bench_tabs()
            left = max(0, (now - had) if None not in (now, had) else 0)
            if left:
                import large_session_kinds
                session = session or large_session_kinds.Session(self, entries)
                for tab in sorted(self.tab_ids(self.bench_ws) - keep)[:left]:
                    session.close_tab(tab)
                time.sleep(1)
            row["correct"] = not left and not row["create"].get("error") and bench_tabs() == had
            if grew <= 0:
                out["not_created"][kind] = row["create"].get("error") or "the action ran and the bench workspace got no tab"
            else:
                out["rows"][kind] = row
            self.ensure_targets(f"the kinds after {kind}")
        # Places and structures: one of each the app lists, made and taken away again. (A second window is one of
        # large_session_kinds.py's kinds: it closes the window it made by its id.)
        structures = (("split_right", "new.terminal.right", "closePane"), ("split_down", "new.terminal.down", "closePane"),
                      ("column", "newColumn", "closePane"), ("row", "newRow", "closePane"),
                      ("floating_pane", "newFloatingPane", "closePane"), ("workspace", "new.terminal.workspace", None))
        for name, create, close in structures:
            if create not in ids:
                out["not_created"][name] = f"{create} is not in action.list"
                continue
            before, panes, held = self.shape(), bench_panes(), self.workspace_ids()
            row = {"create": self.one_action(f"structure {name} create", lambda _i, create=create: self.act(create), rounds,
                                             bench_panes if close else workspaces, +1)}
            # A close is sent only for what was made: a focused close after a refused create (a build with no floating
            # panes) closed the bench workspace's own pane, and with it the workspace, in the first full run.
            now = bench_panes()
            if close and panes is not None and now is not None and now > panes:
                row["close"] = self.one_action(f"structure {name} close", lambda i, close=close: self.act(close), now - panes,
                                               bench_panes, -1)
            extra = sorted(self.workspace_ids() - held) if held else []
            if extra:
                closed = self.one_action(f"structure {name} close", lambda i: self.close_workspace(extra[i]), len(extra), workspaces, -1)
                if not close:
                    row["close"] = closed
            self.ensure_targets(f"the check after structure {name}")
            time.sleep(1)
            row["correct"] = self.shape() == before
            if row["create"].get("refusals") or (close and now == panes) or (not close and not extra):
                out["not_created"][name] = row["create"].get("error") or "the action ran and nothing was made"
            else:
                out["rows"][name] = row
        # The kinds no `new.<kind>.tab` lists (pages on a file or a repository, pinned and grouped tabs, zoom, docks,
        # screens, windows, sidebar groups, pinned and archived workspaces, an extension): large_session_kinds.py.
        import large_session_kinds
        large_session_kinds.run(self, entries, out, rounds)
        self.note_agents("kinds")

    def lanes(self):
        """Competitor lanes: every `large_session_lane_<name>.py` beside this file runs here, while this arm's session
        and its mock agents are up, and its result is `competitors.<name>` of the arm. A lane is `run(arm) -> dict`; it
        may use `arm.bench` (the BenchApp: `.app`, `.socket`, `.cli`, `.process`), `arm.call`, `arm.act`, `arm.cli`,
        `arm.one_action`, `arm.start_turns` / `arm.end_turns` (the mock chats' turns), `arm.pages.url()` (a local page),
        `arm.out`, `arm.opts`, `arm.say`, `arm.bench_ws` and `arm.far_ws`. It starts and ends its own processes by
        their PIDs, takes no system-wide input, and returns numbers only. `chrome_next_frame` (bool) and
        `content_ready` ([{"kind", "cmux_ms", "competitor_ms"}]) feed the report's `perfect` lines. A lane whose module
        says `DEFAULT = False` is opt-in: it runs only when `--lanes` or `--only-lanes` names it."""
        import glob
        out = self.report["competitors"] = {}
        for path in sorted(glob.glob(os.path.join(HERE, "large_session_lane_*.py"))):
            name = os.path.basename(path)[len("large_session_lane_"):-3]
            if self.opts.lanes not in ("all", "") and name not in self.opts.lanes.split(","):
                continue
            if self.opts.only_lanes and name not in self.opts.only_lanes.split(","):
                continue
            began = time.monotonic()
            try:
                spec = importlib.util.spec_from_file_location(f"large_session_lane_{name}", path)
                module = importlib.util.module_from_spec(spec)
                spec.loader.exec_module(module)
                # An opt-in lane (`DEFAULT = False` in its module) runs only when --lanes or --only-lanes names it.
                if getattr(module, "DEFAULT", True) is False and name not in f"{self.opts.lanes},{self.opts.only_lanes}".split(","):
                    continue
                self.lane_modules[name] = module
                result = module.run(self)
                out[name] = result if isinstance(result, dict) else {"error": f"the lane returned {type(result).__name__}, not a dict"}
            except Exception as error:  # noqa: BLE001  a lane's failure must not lose the arm
                out[name] = {"error": f"{type(error).__name__}: {error}"}
            out[name]["seconds"] = round(time.monotonic() - began, 1)
            self.say(f"lane {name}: {json.dumps(out[name])[:300]}")
        if out:
            self.note_agents("lanes")

    # ----- bursts: a power user's actions back to back, no waits

    def shape(self):
        """What must be the same after a burst as before it: the workspaces and windows, the bench workspace's panes and
        tabs, and the far workspace's tabs. `bench_found` False (the bench workspace is not in the session) is never a
        correct shape: two readings that both miss it must not compare as equal and pass."""
        topology = self.topo()
        bench, far = self.view(self.bench_ws, topology), self.view(getattr(self, "far_ws", None), topology)
        panes = bench.get("panes") or []
        return {"workspaces": len(topology.get("workspaces") or []), "windows": len(topology.get("windows") or []),
                "bench_found": bool(bench) or uuid.uuid4().hex, "bench_panes": len(panes),
                "bench_tabs": sum(len(p["tabs"]) for p in panes),
                "far_tabs": sum(len(p["tabs"]) for p in far.get("panes") or []) if far else None}

    def tab_ids(self, ref) -> set:
        return {t.get("id") for p in self.view(ref).get("panes") or [] for t in p["tabs"]}

    def workspace_ids(self) -> set:
        return {w.get("id") for w in self.topo().get("workspaces") or []}

    def combos(self):
        """Each combo is a list of steps that leaves the session as it found it; a step is (name, call). A focused close
        is sent only for a tab or pane its own combo made: after a refused create it is a refusal of its own, never a
        close of whatever else has the focus."""
        go = lambda ref: self.act("goToWorkspace", workspace=ref)  # noqa: E731
        bench, far = self.bench_ws, self.far_ws
        made: list = []

        def new_ws():
            reply = self.act("workspace.newAtBottom")
            made[:] = [str(r) for r in reply.get("created") or [] if str(r).startswith("ws_")][:1]
            return reply if made or refusal(reply) else {"error": "workspace.newAtBottom named no workspace"}

        def close_ws():
            if not made:
                return {"error": "no workspace was made"}
            return self.close_workspace(made[0])

        owed = {"tab": 0, "pane": 0}  # what the combos made and have not closed yet

        def make(kind, action):
            def call():
                reply = self.act(action)
                owed[kind] += 0 if refusal(reply) else 1
                return reply
            return call

        def unmake(kind, action):
            def call():
                if owed[kind] <= 0:
                    return {"error": f"{action} not sent: this combo's {kind} was not made"}
                owed[kind] -= 1
                return self.act(action)
            return call

        new_tab, close_tab = make("tab", "newSurface"), unmake("tab", "closeTab")
        keys = {
            "split_right": [("split_right", make("pane", "splitRight")), ("close_pane", unmake("pane", "closePane"))],
            "split_down": [("split_down", make("pane", "splitDown")), ("close_pane", unmake("pane", "closePane"))],
            "tab": [("new_tab", new_tab), ("close_tab", close_tab)],
            "tabs": [("new_tab", new_tab), ("new_tab", new_tab),
                     ("tab_switch", lambda: self.act("nextSurface")), ("tab_switch", lambda: self.act("selectSurfaceByNumber", index=1)),
                     ("close_tab", close_tab), ("tab_switch", lambda: self.act("nextSurface")),
                     ("close_tab", close_tab)],
            "workspace_switch": [("workspace_switch", lambda: go(far)), ("workspace_switch", lambda: go(bench))],
            "workspace_next": [("workspace_switch", lambda: self.act("nextSidebarTab")), ("workspace_switch", lambda: go(bench))],
            "workspace_number": [("workspace_switch", lambda: self.act("selectWorkspaceByNumber", index=3)),
                                 ("workspace_switch", lambda: go(bench))],
            "rename": [("rename", lambda: self.act("renameWorkspace", name=f"bench {uuid.uuid4().hex[:6]}"))],
            "workspace": [("new_workspace", new_ws), ("close_workspace", close_ws), ("workspace_switch", lambda: go(bench))],
        }
        if self.report["agents"].get("chats") and far != bench:
            tabs: list = []
            far_base = self.tab_ids(far)  # the far workspace's own tabs: settled long ago, their ids do not change

            def close_chat():
                if not tabs:
                    return {"error": "no chat tab to close"}
                reply = self.close_tab(tabs.pop())
                if not refusal(reply):
                    return reply
                # The app re-keys a tab it made ahead of the daemon: the id the CLI answered may be gone a moment
                # later. The tab is then the one the far workspace holds beyond its own.
                for _ in range(10):
                    extra = sorted(self.tab_ids(far) - far_base)
                    if extra:
                        again = self.close_tab(extra[0])
                        if not refusal(again):
                            return again
                    time.sleep(0.3)  # the tab is between its two ids
                return reply
            keys["chat_tab"] = [("new_chat_tab", lambda: self.new_chat_tab(far, 0, tabs)), ("close_chat_tab", close_chat)]

        def wheel(dy, count):
            return lambda: self.call("debug.sidebar_wheel", {"x": 120, "y": 400, "dy": dy, "count": count})
        sidebar = {"fling_down": [("sidebar_fling", wheel(-400, 12))] * 6, "fling_up": [("sidebar_fling", wheel(400, 12))] * 6,
                   "jump": [("sidebar_jump", wheel(-4000, 40)), ("sidebar_jump", wheel(4000, 40))],
                   "scroll": [("sidebar_scroll", wheel(-40, 3))] * 8 + [("sidebar_scroll", wheel(40, 3))] * 8}
        import large_session_kinds
        # Pin, zoom, dock, and the pages the kinds phase made. Each is tried once here, unmeasured: one whose steps
        # this session refuses (a dock with no column shown) is left out of the bursts and named, not counted as a
        # burst's refusals.
        left_out = self.report.setdefault("bursts_not_run", {})
        for name, combo in large_session_kinds.combos(self).items():
            if name == "kind_dock":
                # Refused at random in both arms of the first full runs ("the column is not docked", "That column
                # isn't shown"): a dock needs its column on screen. It stays a kinds row, measured once and checked.
                left_out[name] = "not in bursts: a dock needs its column shown, which a burst does not hold still"
                continue
            refused = [f"{step}: {refusal(reply)[:200]}" for step, reply in ((step, call() or {}) for step, call in combo) if refusal(reply)]
            if refused:
                left_out[name] = refused[0]
            else:
                keys[name] = combo
        # The report's list is what the bursts really run (the kinds module wrote its own before the checks above).
        said = (self.report.get("kinds") or {}).get("combos")
        if isinstance(said, dict):
            said["in_bursts"] = sorted(name for name in keys if name.startswith("kind_"))
            said.setdefault("left_out", {}).update({name: why for name, why in left_out.items() if name.startswith("kind_")})
        return keys, sidebar

    def ensure_split(self) -> bool:
        """The bench workspace has a divider to drag: a second pane, made here when it has one. False when it could not
        be made (the resize patterns then do not run: they would only measure refusals)."""
        panes = self.count("panes", self.bench_ws)
        if panes is not None and panes < 2:
            self.act("splitRight")
            time.sleep(1)
            panes = self.count("panes", self.bench_ws)
        return bool(panes and panes >= 2)

    def drop_split(self):
        """The bench workspace back to one pane: only panes beyond the first are closed, and never the last one."""
        for _ in range(4):
            panes = self.count("panes", self.bench_ws)
            if not panes or panes < 2 or self.focused().get("workspace") != self.bench_ws:
                return
            self.act("closePane")
            time.sleep(0.5)

    def resize_combo(self):
        """A divider dragged out and back in many small steps (`debug.mouse`: events in the app, no system input),
        then Equalize Splits, then the resize keys. The split is made before the burst and closed after it. The keys
        go first in the direction the focused pane's divider can move (asked once here), then back, one step each way,
        so no step runs into the divider's limit."""
        def drag():
            layers = self.call("debug.layers")
            window = (layers.get("windows") or [{}])[0]
            height = (window.get("frame") or [0, 0, 0, 900])[3]
            areas = sorted((x + w / 2, height - (y + h / 2)) for x, y, w, h in window.get("divider_areas_in_window") or [] if h > w)
            if not areas:
                return {"error": "no vertical divider to drag"}
            x, y = areas[0]
            self.call("debug.mouse", {"action": "down", "x": x, "y": y})
            for delta in [3.0] * 40 + [-3.0] * 40:
                self.call("debug.mouse", {"action": "drag", "x": x, "y": y, "to_x": x + delta, "to_y": y, "steps": 1,
                                          "press": False, "release": False})
                x += delta
            return self.call("debug.mouse", {"action": "up", "x": x, "y": y})
        out = {"drag": [("divider_drag", drag)], "equalize": [("equalize", lambda: self.act("equalizeSplits"))]}
        for first, back in (("resizePaneRight", "resizePaneLeft"), ("resizePaneLeft", "resizePaneRight")):
            if not refusal(self.act(first)):
                self.act(back)
                out["key_resize"] = [("key_resize", lambda first=first: self.act(first)), ("key_resize", lambda back=back: self.act(back))] * 4
                break
        else:
            self.report.setdefault("bursts_not_run", {})["key_resize"] = "neither resize key moved the bench split's divider"
        return out

    def burst(self, name, combos, seconds, rng=None):
        """The combos back to back for `seconds`, each step sent the moment the one before it answered: steps per
        second, each step's wall time, the frames, the stalls (the hang journal by sequence, drained as it runs), the
        counted work, the steps the app refused, and the session's shape after. A combo always runs to its end."""
        before = self.shape()
        order = list(combos)
        self.call("debug.sidebar_perf", {"reset": True})
        self.call("perf.record", {"action": "start"})
        window = self.hang_window()
        self.call("debug.frames", {"action": "start"})
        times: dict = {}
        errors: list = []
        refused: dict = {}
        began, steps, rounds, drained = time.monotonic(), 0, 0, time.monotonic()
        while time.monotonic() - began < seconds:
            combo = combos[rng.choice(order) if rng else order[rounds % len(order)]]
            rounds += 1
            for step, call in combo:
                at = time.monotonic()
                try:
                    reply = call() or {}
                except Exception as error:  # noqa: BLE001
                    reply = {"error": f"{type(error).__name__}: {error}"}
                times.setdefault(step, []).append(round((time.monotonic() - at) * 1000, 2))
                steps += 1
                if refusal(reply):
                    refused[step] = refused.get(step, 0) + 1
                    if len(errors) < 8:
                        errors.append(f"{step}: {refusal(reply)[:300]}")
            if time.monotonic() - drained > 3:
                self.hang_drain(window)  # the ring holds HANG_RING records: taken while the burst runs
                drained = time.monotonic()
        elapsed = time.monotonic() - began
        frames = self.call("debug.frames", {"action": "stop"})
        hangs = self.hang_close(window)
        record = self.call("perf.record", {"action": "stop"}, timeout=120)
        counters = self.call("debug.sidebar_perf", {"reset": False})
        time.sleep(2)  # the last step's follow-up work lands before the shape is read
        after = self.shape()
        runs = main_task_runs(record)
        every = [t for values in times.values() for t in values]
        refresh = number(frames.get("refresh_ms")) or 0
        per_min = lambda ms: None if ms is None else round(ms * 60 / max(0.1, elapsed), 1)  # noqa: E731
        row = {"seconds": round(elapsed, 1), "steps": steps, "steps_per_s": round(steps / max(0.1, elapsed), 2),
               "call_ms": {"p50": pct(every, .5), "p95": pct(every, .95), "max": pct(every, 1)},
               "by_step": {k: {"n": len(v), "p50": pct(v, .5), "p95": pct(v, .95), "max": pct(v, 1)} for k, v in times.items()},
               "frames": frames.get("frames"), "frames_expected": round(elapsed * 1000 / refresh) if refresh else None,
               "frames_missed": frames.get("missed"), "frame_p95_ms": frames.get("p95_ms"), "frame_max_ms": frames.get("max_ms"),
               "main_p95_ms": frames.get("main_p95_ms"),
               "stalls": hangs["stalls"], "stall_ms": hangs["stall_ms"], "stall_ms_per_min": per_min(hangs["stall_ms"]),
               "max_gap_ms": hangs["max_gap_ms"], "over_100ms": hangs["over_100ms"], "over_250ms": hangs["over_250ms"],
               "stalls_lost": hangs.get("lost"), "stall_owners_ms": hangs.get("owners_ms"), "longest_stalls": hangs.get("longest"),
               "unnamed_by_frames": hangs.get("unnamed_by_frames"),
               "counts": per_action(counters, steps), "main_task_runs": round(runs["total"] / max(1, steps), 2),
               "watched_owner_runs": watched_runs(runs["owners"], steps), "main_task_owners": dict(list(runs["owners"].items())[:12]),
               "shape_before": before, "shape_after": after, "correct": before == after,
               "refusals": sum(refused.values()), "refused_steps": refused, "errors": errors}
        if hangs.get("journal_error"):
            row["journal_error"] = hangs["journal_error"]
        gap = row["max_gap_ms"]
        self.say(f"burst {name}: {row['steps_per_s']} steps/s, call p95 {row['call_ms']['p95']} ms max {row['call_ms']['max']} ms, "
                 f"frames {row['frames']}/{row['frames_expected']}, stall {row['stall_ms_per_min']} ms/min "
                 f"(>100 ms {row['over_100ms']}, >250 ms {row['over_250ms']}, gap {gap if gap is None else round(gap)} ms), "
                 f"rows_walked/step {row['counts'].get('rows_walked')}, correct {row['correct']}, refused {row['refusals']}"
                 + (f" {before} -> {after}" if not row["correct"] else "") + (f" errors {errors[:2]}" if errors else ""))
        return row

    def bursts(self):
        import random
        seconds = self.opts.burst_seconds
        if seconds <= 0:
            return
        rows = self.report["bursts"] = {}
        if not self.ensure_targets("bursts"):
            return
        time.sleep(1)
        driver, log = self.start_turns(seconds * 4 + 180, "bursts")  # the mock chats stream through every pattern
        try:
            keys, sidebar = self.combos()
            rows["keys"] = self.burst("keys", keys, seconds)
            self.ensure_targets("the resize burst")
            if self.ensure_split():  # the divider the resize pattern drags
                rows["resize"] = self.burst("resize", self.resize_combo(), seconds)
            else:
                self.report.setdefault("bursts_not_run", {})["resize"] = "the bench workspace could not be split"
            self.drop_split()
            self.ensure_targets("the sidebar burst")
            rows["sidebar"] = self.burst("sidebar", sidebar, seconds)
            self.ensure_targets("the mixed burst")
            keys, sidebar = self.combos()  # the targets as they are now
            mixed = dict(keys, **sidebar)
            if self.ensure_split():
                mixed.update(self.resize_combo())
            rows["mixed"] = self.burst("mixed", mixed, seconds, rng=random.Random(self.opts.seed))
            self.ensure_targets("the end of the bursts")
            self.drop_split()
        finally:
            self.report["burst_turns"] = self.end_turns(driver, log, wait=5)
            self.stop_chats()
        self.note_agents("bursts")

    def churn(self):
        seconds = self.opts.churn_seconds
        stop = threading.Event()
        driver, log = self.start_turns(seconds + 20, "churn")

        def background():
            while not stop.is_set():
                self.call("debug.scale_fixture", {"tick": self.opts.tick_lanes})
                for dy in (-40, 40):
                    for _ in range(6):
                        self.call("debug.sidebar_wheel", {"x": 120, "y": 400, "dy": dy, "count": 3})
                        stop.wait(0.05)
                stop.wait(0.25)

        worker = threading.Thread(target=background, daemon=True)
        worker.start()
        time.sleep(3)  # the first turns have started
        self.call("debug.sidebar_perf", {"reset": True})
        try:
            out = self.doctor(seconds, "churn")
        finally:
            stop.set()
            worker.join(15)
        counters = self.call("debug.sidebar_perf", {"reset": False})
        out["turns"] = self.end_turns(driver, log)
        out["rates"] = {"turns_per_s": round((number((out["turns"] or {}).get("turns")) or 0) / max(1, seconds), 2),
                        "main_task_runs_per_s": round(((out.get("main_task") or {}).get("total") or 0) / max(1, seconds), 1),
                        "sidebar_counts_per_s": {k: round(v * 1.0 / max(1, seconds), 1) for k, v in per_action(counters, 1).items()}}
        self.report["churn"] = out
        self.say(f"churn: {json.dumps({k: out.get(k) for k in ('stall_ms_per_min', 'over_250ms', 'frame_p95_ms', 'app_cpu_pct', 'daemon_cpu_pct', 'disk_write_bytes_per_s', 'turns')})}")
        self.note_agents("churn")

    def relaunch(self):
        """Quit keeping the layout, then launch on the saved session: what a person's next morning costs."""
        import bench_launch
        self.bench.stop(quit_timeout=120)
        self.bench = None
        path = os.path.join(bench_launch.account_home(), "Library/Application Support",
                            bench_launch.bundle_id(self.opts.app) or "", "launch-times.jsonl")
        out: dict = {}
        began = time.monotonic()
        self.launch(fresh=False)
        out["ready_s"] = self.bench.ready_seconds
        want = max(1, (self.report.get("seed") or {}).get("workspaces", 1) // 2)
        while time.monotonic() - began < 240:
            snap = self.call("snapshot.get", timeout=120)
            have = len(((snap.get("topology") or snap).get("workspaces")) or [])
            if have >= want:
                out["model_loaded_s"], out["workspaces_shown"] = round(time.monotonic() - began, 2), have
                break
            time.sleep(0.5)
        time.sleep(3)  # the launch's record is written off the main thread
        try:
            with open(path) as handle:
                last = json.loads(handle.read().splitlines()[-1])
            for key in ("first_window_frame_ms", "window_usable_ms", "main_ms", "pre_main_ms", "workspaces", "launch_kind"):
                out[key] = last.get(key)
        except (OSError, ValueError, IndexError) as error:
            out["launch_times_error"] = str(error)[:200]
        self.report["relaunch"] = out
        # A lane may measure on the relaunched session: `after_relaunch(arm, began)`, `began` the monotonic time the
        # relaunch started; what it returns is `competitors.<name>.after_relaunch`.
        for name, module in self.lane_modules.items():
            if not hasattr(module, "after_relaunch"):
                continue
            try:
                result = module.after_relaunch(self, began)
            except Exception as error:  # noqa: BLE001  a lane's failure must not lose the arm
                result = {"error": f"{type(error).__name__}: {error}"}
            self.report.setdefault("competitors", {}).setdefault(name, {})["after_relaunch"] = result
        self.say(f"relaunch: {json.dumps(out)}")

    def run(self):
        from bench_launch import LaunchError
        if self.name in self.opts.fixture_arms.split(","):
            # The saved-session fixture (scripts/perf-bench/session_fixture.py): the session is installed, not seeded.
            module = fixture_module()
            if module is None:
                self.report["not_run"] = ("the saved-session fixture (scripts/perf-bench/session_fixture.py) is not in this "
                                          "checkout: this arm is not seeded live (15,000 workspaces would take hours)")
                self.say(self.report["not_run"])
                return self.report
            try:
                self.saved = {k: v for k, v in module.prepare(self.opts.app, self.workspaces, self.out).items()
                              if isinstance(v, (str, int, float, bool))}
                self.fixture_pages, self.fixture_tool = module.serve_pages(), module
            except (Exception, SystemExit) as error:  # noqa: BLE001
                self.report["not_run"] = f"the saved-session fixture could not be installed: {type(error).__name__}: {error}"[:400]
                self.say(self.report["not_run"])
                return self.report
        try:
            self.launch(fresh=self.saved is None)
        except LaunchError as error:
            kind = "crashed" if error.reason == "crashed" else "skipped"
            self.report[kind] = f"{self.name}: app did not launch: {error.reason} {str(error.report.get('detail', ''))[:200]}"
            self.end_fixture()
            return self.report
        try:
            self.report["launch_ready_s"] = self.bench.ready_seconds
            if self.saved is not None:
                self.saved["verified"] = self.fixture_tool.verify(self.bench.socket, self.workspaces)
            self.fixture.hangs(self.app, clear=True)
            self.call("debug.stall", {"ms": PROBE_MS}, timeout=30)
            time.sleep(0.5)
            seen = self.fixture.hangs(self.app)
            self.report["probe"] = {"stall_ms": PROBE_MS, "seen_ms": max(seen.get("max_gap_ms") or 0, seen.get("max_ms") or 0)}
            launched = self.call("debug.sidebar_perf", {"reset": True})  # the launch's counts, and the seed's start from zero
            self.seed()
            seeded = self.report["seed"]
            seeded["work"] = seed_work(self.call("debug.sidebar_perf", {"reset": False}), (seeded.get("workspaces_made") or 1) - 1, launched)
            self.say(f"seed work: {json.dumps(seeded['work'])[:600]}")
            import large_session_kinds
            if self.opts.mix_browser_share is not None:  # browser tabs per seeded workspace, as the person's session had
                large_session_kinds.MIX_BROWSER_SHARE = self.opts.mix_browser_share
                large_session_kinds.MIX_BROWSER_MAX = max(large_session_kinds.MIX_BROWSER_MAX, int(self.workspaces * self.opts.mix_browser_share) + 1)
                large_session_kinds.MIX_SECONDS = max(large_session_kinds.MIX_SECONDS, self.opts.mix_seconds)
            self.report["seed"]["mix"] = large_session_kinds.seed_mix(self)  # other kinds, across the session
            self.dress_far()
            self.report["seed"]["census"] = large_session_kinds.census(self.topo())
            self.report["idle"] = self.doctor(self.opts.idle_seconds, "idle")
            self.say(f"idle: {json.dumps({k: self.report['idle'].get(k) for k in ('app_cpu_pct', 'daemon_cpu_pct', 'disk_write_bytes_per_s', 'stall_ms_per_min', 'processes')})}")
            self.note_agents("idle")
            self.actions()
            self.survived("actions")
            self.chat_tab_load()
            self.survived("chat tabs under load")
            if getattr(self, "bench_ws", None) and not self.opts.no_kinds:
                self.kinds()
                self.survived("kinds")
            self.bursts()
            self.survived("bursts")
            if self.opts.lanes != "none":
                self.ensure_targets("lanes")
                self.lanes()
                self.survived("lanes")
            self.ensure_targets("churn")
            self.churn()
            if not self.opts.no_relaunch:
                self.relaunch()
        except (Exception, SystemExit) as error:  # noqa: BLE001  the arm's numbers so far are still the report
            self.report["error"] = f"{type(error).__name__}: {error}"
            self.say(f"ERROR {self.report['error']}")
        finally:
            self.end()
        return self.report

    def dress_far(self):
        """The far workspace as the person's stress workspaces were: its chat, and two browser tabs on pages of their
        own, opened by target (the workspace is never shown). What it then holds goes to `seed.far`."""
        import large_session_kinds
        far = self.far_ws
        out = self.report["seed"]["far"] = {"workspace": far}
        if not far:
            return
        session, view = large_session_kinds.Session(self), self.view(far)
        if not view:
            out["error"] = "the far workspace is not in the session"
            return
        tabs = [t for p in view["panes"] for t in p["tabs"]]
        ids = {"workspace": far, "pane": view["panes"][0]["id"] if view["panes"] else None, "tab": tabs[0].get("id") if tabs else None}
        actions = [a for a in ("openBrowser.chromium", "openBrowser.webkit") if a in session.cat]
        errors = []
        for index in range(self.opts.far_browser_tabs if actions else 0):
            reply = session.run(actions[index % len(actions)], ids=ids, focus=False, need=("url",), url=self.pages.url())
            if reply.get("error"):
                errors.append(str(reply["error"])[:200])
        time.sleep(2)
        kinds: dict = {}
        for tab in [t for p in self.view(far).get("panes") or [] for t in p["tabs"]]:
            kinds[str(tab.get("kind"))] = kinds.get(str(tab.get("kind")), 0) + 1
        out.update({"tabs_by_kind": kinds, "browser_errors": errors[:2], "shown": self.focused().get("workspace") == far})

    def end(self):
        """The mock chats cleared (the build's Codex profile is its own again), then the app and its daemons end
        (bench_launch's teardown: exact PIDs of this bundle)."""
        if getattr(self, "pages", None):
            self.pages.close()
        try:
            if self.bench is not None and self.report["agents"].get("chats"):
                self.keep_acpmux_logs()
                self.stop_chats()
                cleared = self.cli("dev", "stress-mock", "clear", "--tag", self.bench.tag, "--json", timeout=600)
                self.report["agents"]["cleared"] = {k: cleared.get(k) for k in ("closed", "ended", "error")}
        finally:
            try:
                if self.bench is not None:
                    self.bench.stop(quit_timeout=120)
            finally:
                self.end_fixture()

    def end_fixture(self):
        """After the app quit: the tag's state as it was before the saved-session fixture was installed."""
        if self.fixture_pages is not None:
            self.fixture_pages.shutdown()
        if self.fixture_tool is not None:
            try:
                self.fixture_tool.finish(self.opts.app)
            except (Exception, SystemExit) as error:  # noqa: BLE001
                self.report["fixture_finish_error"] = f"{type(error).__name__}: {error}"[:300]
        self.fixture_pages = self.fixture_tool = None


def run(opts) -> dict:
    from bench_launch import gui_session

    fixture = load("scale-fixture-bench")
    report: dict = {"host": os.uname().nodename, "arms": {}, "bound": {"factor": COUNT_FACTOR, "slack": COUNT_SLACK, "judged": list(COUNTERS) + ["main_task_runs"],
                              "reported": list(REPORTED_COUNTERS), "reported_prefixes": list(REPORTED_PREFIXES)},
                    "contention": fixture.contention_factor([fixture.spin_ratio() for _ in range(9)])}
    # The switches this run's app is started with (--app-env): the side of a switch pair, named in every report.
    report["app_env"] = dict(getattr(opts, "app_env", None) or {})
    if report["app_env"]:
        print(f"large-session: app environment asked for: {json.dumps(report['app_env'], sort_keys=True)}", flush=True)
    session = gui_session()
    if not session.get("ok"):
        report["skipped"] = f"no GUI session on this Mac ({session.get('reason') or session})"
        return report
    mock, built = build_mock(opts.out, opts.mock)
    # Which Codex path this run measured: an app-server per chat (false), or acpmux's Codex pool (true).
    built["pool"] = bool(opts.mock_pool)
    report["mock"] = built
    print(f"large-session: mock agent: {json.dumps(built)}", flush=True)
    sizes = {"small": (opts.small_workspaces, opts.small_agents), "large": (opts.large_workspaces, opts.large_agents),
             "huge": (opts.huge_workspaces, opts.large_agents)}
    for name in [a for a in opts.arms.split(",") if a in sizes]:
        began = time.monotonic()
        arm = Arm(name, opts, fixture, mock, *sizes[name]).run()
        arm["seconds"] = round(time.monotonic() - began, 1)
        report["arms"][name] = arm
        for key in ("crashed", "skipped"):
            if arm.get(key):
                report[key] = arm[key]
                return report
    return report


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--app", required=True)
    ap.add_argument("--tag")
    ap.add_argument("--out", required=True)
    ap.add_argument("--json", required=True)
    ap.add_argument("--arms", default="small,large")
    ap.add_argument("--small-workspaces", type=int, default=30)
    ap.add_argument("--small-agents", type=int, default=4)
    ap.add_argument("--large-workspaces", type=int, default=1500)
    ap.add_argument("--large-agents", type=int, default=200, help="mock Codex chats of the large arm: the person's session "
                    "had about 200 working at once")
    ap.add_argument("--huge-workspaces", type=int, default=15000, help="the `huge` arm (--arms small,large,huge): seeded live, "
                    "so it takes as long as --seed-timeout allows; the report says how many it reached")
    ap.add_argument("--chiefs", type=int, default=5)
    ap.add_argument("--config-bytes", type=int, default=160_000)
    ap.add_argument("--seed-timeout", type=float, default=1500)
    ap.add_argument("--idle-seconds", type=int, default=30)
    ap.add_argument("--churn-seconds", type=int, default=60)
    ap.add_argument("--rounds", type=int, default=5)
    ap.add_argument("--stage-rows", choices=("core", "default", "all"), default="default",
                    help="the stages lane's rows: core (the rows it had before 2026-12-07), default (plus the sidebar, pane focus, tab "
                    "strip, workspace row, group fold and palette rows), all (plus the slow ones: full screen, new window)")
    ap.add_argument("--burst-seconds", type=float, default=60, help="seconds per burst pattern (keys, resize, sidebar, mixed); 0: none")
    ap.add_argument("--seed", type=int, default=1, help="the mixed burst's fixed seed")
    ap.add_argument("--only-lanes", default="", help="run only these lanes (comma list); empty: every lane --lanes allows")
    ap.add_argument("--lanes", default="all", help="competitor lanes to run (large_session_lane_<name>.py): all, none, or names")
    ap.add_argument("--rate", type=float, default=2.0)
    ap.add_argument("--approval-timeout", type=int, default=5, help="seconds a mock turn waits for an approval nobody gives")
    ap.add_argument("--load-chat-tabs", type=int, default=5, help="new agent chat tabs made off screen while the mock chats "
                    "stream (the 2026-12-06 stall, as keys-test measured it); 0: none")
    ap.add_argument("--load-gap", type=float, default=4.0, help="seconds between those chat tabs")
    ap.add_argument("--load-rate", type=float, default=10.0, help="turns started per second while those chat tabs are made")
    ap.add_argument("--far-browser-tabs", type=int, default=2, help="browser tabs beside the chat of the workspace the chat tabs go to")
    ap.add_argument("--mix-browser-share", type=float, default=None, help="share of the seeded workspaces the mix gives a "
                    "browser tab (default: the mix's own 2%%, at most 40)")
    ap.add_argument("--mix-seconds", type=float, default=90.0, help="the mix's time budget when --mix-browser-share is given")
    ap.add_argument("--fixture-arms", default="huge", help="arms launched on the saved-session fixture "
                    "(scripts/perf-bench/session_fixture.py) instead of a live seed; such an arm does not run without it")
    ap.add_argument("--fixture-lanes", type=int, default=50, help="lane chats opened live in a fixture arm (the far workspace is one)")
    ap.add_argument("--no-kinds", action="store_true", help="skip the per-kind rows (a shorter run for one question)")
    ap.add_argument("--tick-lanes", type=int, default=20)
    ap.add_argument("--mock", help=f"a built {MOCK_NAME} (default: cargo build of the crate at this checkout)")
    ap.add_argument("--mock-pool", action="store_true",
                    help="the mock chats go through acpmux's Codex pool (shared mock servers, a relay per chat) instead of "
                         "an app-server per chat; the report's mock.pool says which ran, and agents.phases counts the "
                         "shared servers (mock_pool_server) and relays (codex_link)")
    ap.add_argument("--no-relaunch", action="store_true")
    ap.add_argument("--symbols", help="a folder of this app's dSYMs: the stalls' frames are named with them (atos)")
    ap.add_argument("--app-env", action="append", default=[], metavar="NAME=VALUE",
                    help="added to the app's own environment at every launch of this run (repeatable): one side of a "
                         "switch pair, the same app timed with a switch off and on. Read back from the running app")
    ap.add_argument("--gate", action="store_true", help="exit 1 on fail or crashed, 2 on blind (default: always 0)")
    opts, _ = ap.parse_known_args(argv)
    try:
        opts.app_env = parse_app_env(opts.app_env)
    except ValueError as error:
        ap.error(str(error))
    os.makedirs(opts.out, exist_ok=True)
    began = time.monotonic()
    report = run(opts)
    report["seconds"] = round(time.monotonic() - began, 1)
    name, code, reasons = verdict(report)
    report["verdict"], report["reasons"] = name, reasons
    arms = report.get("arms") or {}
    if arms.get("small") and arms.get("large"):
        report["ratios"] = ratios(arms["small"], arms["large"])
    if arms.get("large") and arms.get("huge") and not arms["huge"].get("not_run"):
        # The third point of the curve: what grows from the large session to the huge one grows with the session.
        report["ratios_huge"] = ratios(arms["large"], arms["huge"])
        report["count_rows_huge"] = count_rows(arms["large"].get("actions") or {}, arms["huge"].get("actions") or {})
    report["sizes"] = {name: {"wanted": a.get("workspaces_wanted"), "reached": (a.get("seed") or {}).get("workspaces"),
                              "seed_s": (a.get("seed") or {}).get("seconds"), "memory_mb_idle": (a.get("idle") or {}).get("memory_mb"),
                              "processes_idle": (a.get("idle") or {}).get("processes")} for name, a in arms.items()}
    report["warnings"] = [f"{arm}: {t.get('failed') or 0} turns failed and {t.get('cut') or 0} were cut in the {t.get('run')} run"
                          for arm, a in arms.items() for t in a.get("turn_runs") or [] if (t.get("failed") or 0) + (t.get("cut") or 0)]
    report["warnings"] += [f"{arm}: not run: {a['not_run']}" for arm, a in arms.items() if a.get("not_run")]
    # The stall this check exists to catch, where it was measured: the large arm's chat tabs under load.
    load = (arms.get("large") or {}).get("chat_tab_load") or {}
    report["repro"] = {"what": "a new agent chat tab in an off-screen workspace, mock chats streaming (keys-test, 2026-12-06)",
                       "real_session_stalled_ms_per_tab": list(REPRO_REAL_MS), "floor_ms": REPRO_FLOOR_MS,
                       "large": {k: load.get(k) for k in ("stalled_ms_per_tab", "control_stalled_ms_per_window", "excess_ms_per_tab",
                                                          "longest_ms", "owners", "watched_owner_runs",
                                                          "reproduces_stall", "error", "skipped")} if load else None,
                       "small": {k: ((arms.get("small") or {}).get("chat_tab_load") or {}).get(k)
                                 for k in ("stalled_ms_per_tab", "longest_ms", "owners", "reproduces_stall", "error")},
                       "reproduced": load.get("reproduces_stall") if load and not load.get("error") else None}
    print(f"large-session: repro {json.dumps(report['repro'])}", flush=True)
    report["warnings"] += [f"{arm}: the session was not as before after the {name} burst: {b.get('shape_before')} -> {b.get('shape_after')}"
                           for arm, a in arms.items() for name, b in (a.get("bursts") or {}).items() if b.get("correct") is False]
    report["competitors"] = {arm: a.get("competitors") for arm, a in arms.items() if a.get("competitors")}
    report["perfect"] = perfect(report)
    report["symbols"] = symbolicate(report, opts.symbols)
    print(f"large-session: symbols: {json.dumps(report['symbols'])[:400]}", flush=True)
    for row in report["perfect"]:
        word = "NOT MEASURED" if row["pass"] is None else "PASS" if row["pass"] else "FAIL"
        print(f"large-session: perfect? {row['name']}: {word} ({row['detail']})", flush=True)
    if name == "skipped":
        report["warning"] = f"large-session measured nothing (fail open): {reasons[0]}"
    with open(opts.json, "w") as handle:
        json.dump(report, handle, indent=1)
    print(f"large-session: {name.upper()} in {report['seconds']} s" + (": " + "; ".join(reasons) if reasons else ""), flush=True)
    for line in report["warnings"]:
        print(f"large-session: WARNING {line}", flush=True)
    print("LARGE-SESSION " + json.dumps({"verdict": name, "reasons": reasons[:6], "seconds": report["seconds"],
                                          "ratios": {k: v.get("ratio") for k, v in (report.get("ratios") or {}).items()}}), flush=True)
    return code if opts.gate else 0


if __name__ == "__main__":
    sys.exit(main())
