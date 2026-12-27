#!/usr/bin/env python3
"""rivals: cmux NEXT's launch, RAM and CPU against the agent apps and browsers people run beside it.

Leo, 2026-11-22 (ask-7c96907088): "did you guys do it against the fresh starts first install type timings?
those are the ones too. and after shutdown or whatever. restarting a computer. or close enough to it. and
gauging our ram/cpu ceiling and growth too probably. compare more exhaustively. much more. compare to claude
and codex and t3 code too. [...] hell, go look at edge/chrome/safari/slack/helium too."

Every app runs the same session on one Mac, one app at a time, each launch in an empty home
(HOME and CFFIXED_USER_HOME point into the run folder, so nothing touches the worker's ~/Library):

  fresh     a new copy of the vendor's bundle (ditto from the verified cache, the bytes a download or an
            update lays down; not quarantined, so no Gatekeeper prompt) opened for the first time with an
            empty home: the first launch a new install pays (first exec signature check, first-run setup).
            Safari is the system's and cannot be copied: its fresh row is an empty home only.
  restart   the same copy and home, quit, `sudo -n /usr/sbin/purge` (drops the file cache, the closest a
            step gets to a reboot without one), opened again. If purge is unavailable or fails, its rows are
            null with the reason; warm launches still run. A real reboot for cmux alone: scripts/measure/launch-reboot.sh.
  warm      quit and opened again at once, --warm times (the everyday relaunch).
  quarantined  (opt-in, --quarantined) another new copy with an empty home, the `com.apple.quarantine` xattr set on
            every item as a browser download leaves it (RFD 0131 option G: the launch a new user gets from a DMG
            or zip in Downloads), opened for the first time. macOS shows its first-open prompt ("downloaded from
            the Internet") and runs the full Gatekeeper and XProtect check; the copy is opened where it lies, so
            it is also translocated (the window and processes are found under the AppTranslocation folder).
            The prompt waits for a click: on a Mac that does not approve it on its own the row is null ("no window
            within 60 s") and the prompt stays up until someone answers it. Run it on a fleet Mac set to approve
            first-open prompts; with an approver, its click latency is in the number. Nothing here clears the
            quarantine or approves the prompt (no policy is changed or skipped). Safari has no download: null.

Per launch: ms from the open request to the first on-screen window >= 300x200 (benchhelper wait-window,
as xbench's launch-window), then every second for --after s the instance's physical footprint (its peak),
and the CPU seconds every process of the instance spent from its start to the end of that window.
Per app, once: `bundle-size` (du) and `signed-items` (RFD 0131 option F), the code items `codesign --verify --deep`
and the first-exec Gatekeeper check walk: every Mach-O file (thin or fat; executables, dylibs, helpers) and every
sealed nested bundle (a folder holding `_CodeSignature`: frameworks, helper apps, XPC services, plug-ins), the app
itself included; symlinks are not followed (a framework's Versions/Current counts once). The breakdown is kept in
the sample's `machos`, `bundles` and `kinds`.

After the last warm launch, an idle soak: --soak s in --sample s windows of footprint, CPU % (of one core),
wakeups/s, threads, processes and disk writes. Rows: start, end and peak footprint (the ceiling), growth
(MB per minute, least squares over the soak), mean and peak CPU, mean wakeups.

By process group (RFD 0062, hq docs/rfd/0062-ram-cpu-ceiling-and-growth.md): every soak window also splits the
footprint, CPU and wakeups over five groups, for cmux and every rival alike: app (the app process, its CEF or
Electron browser-side helpers and utility processes), renderer (Chromium renderers; Safari's WebKit WebContent),
gpu (Chromium's GPU process; Safari's WebKit GPU), acpmux, terminals (cmux-tui, its holders and terminal hosts);
anything else is "other". The soak's last window also records every process (pid, kind, group, footprint, CPU,
wakeups) as a soak-detail sample. Safari's WebContent, GPU and Networking processes are XPC services, not
children of Safari: procs.Instance counts them through responsibility_get_pid_responsible_for_pid, and the
report says so when a Safari soak found no WebKit process.

Apps sign in nowhere: an agent app's window is its signed-out first screen, a browser's its new tab page.
That is what a person sees on a first launch, and the same for every app.

Growth (RFD 0062's growth bounds): the short slope drops the first --settle-cut s (default 90: launch work
settling, cmux's release takes 90 s); the whole-soak slope stays as its own row. A long soak (--soak 28800, 8 h)
also reads troughs every --trough-every s (default: off under 30 min, else soak/12): at each trough, with
passwordless sudo, `memory_pressure -S -l warn` (Chromium, Electron and WebKit collect garbage and drop caches
on the system's pressure notice) and a read --sample s later, back to normal after; without sudo the trough is
the bucket's lowest sample. Rows: trough growth (MB per minute, least squares over the troughs), the last
trough, and the mean drop a pressure notice bought.

More rows, each its own idle soak after the signed-out session (row ids prefixed signed-in- and tabs-):
  --signed-in NAME=DIR   the app launched from a signed-in profile: DIR's contents (home/ and, for Chromium,
                         data/, as a run's profile folder) copied into a new profile. Made once by hand on the
                         bench Mac (sign in with the app's home pointed at DIR/home); never committed.
  --tabs N               browsers (Chrome, Edge, Helium, Safari): N local idle pages (pages.py, 127.0.0.1) opened
                         as tabs in one window, all but the first in the background: discard, freeze and
                         sleeping tabs show here, given a soak longer than their timers (Chrome and Edge: 5 min).

Usage (on a fleet Mac with a console user; scripts/measure/rivals.sh is the fleet entry):
  rivals.py run --out DIR --app NAME=BUNDLE ... [--rounds 1] [--warm 3] [--after 20] [--soak 300] [--sample 10]
                [--quarantined]
  rivals.py report --out DIR [--md RIVALS.md] [--json results.json]

App names: cmux (cmux NEXT), rex, zed, claude, chatgpt, codex, t3code, slack, chrome, edge, helium, safari; any other
name is launched the same generic way. claude-code (the Claude Code CLI) is a terminal program: --app claude-code=PATH
names its executable (rivals.sh installs it), run in a pseudo-terminal (see CLI).
"""
from __future__ import annotations

import argparse
import atexit
from datetime import datetime, timezone
import json
import os
import platform
import pwd
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
import uuid
from urllib.parse import urlsplit

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

ROWS = [
    # id, label, unit, the summary table
    ("fresh-window", "First launch of a new install, window up", "ms", True),
    ("restart-window", "Launch after purge (close to a restart), window up", "ms", True),
    ("warm-window", "Warm relaunch, window up", "ms", True),
    ("fresh-cpu", "First launch: CPU spent to window + after", "s", True),
    ("restart-cpu", "After purge: CPU spent to window + after", "s", False),
    ("warm-cpu", "Warm relaunch: CPU spent to window + after", "s", False),
    ("fresh-memory-peak", "First launch: peak footprint", "MB", False),
    ("restart-memory-peak", "After purge: peak footprint", "MB", False),
    ("warm-memory-peak", "Warm relaunch: peak footprint", "MB", False),
    ("quarantined-window", "First launch of a quarantined download, window up (prompt included)", "ms", True),
    ("quarantined-cpu", "Quarantined first launch: CPU spent to window + after", "s", False),
    ("quarantined-memory-peak", "Quarantined first launch: peak footprint", "MB", False),
    ("bundle-size", "Bundle on disk", "MB", True),
    ("signed-items", "Signed code items in the bundle (Mach-O files + sealed bundles)", "n", True),
]
SOAK_ROWS = [
    ("memory-start", "footprint at start", "MB", True),
    ("memory-end", "footprint at end", "MB", False),
    ("rss-end", "resident set at end (RSS, every process)", "MB", False),
    ("memory-peak", "peak footprint (ceiling)", "MB", True),
    ("memory-growth", "footprint growth, after the settle cut", "MB/min", True),
    ("memory-growth-all", "footprint growth, whole soak", "MB/min", False),
    ("memory-trough-growth", "trough growth", "MB/min", False),
    ("memory-trough-last", "last trough", "MB", False),
    ("memory-pressure-drop", "drop at a memory-pressure notice, mean", "MB", False),
    ("cpu", "CPU, mean", "%", True),
    ("cpu-peak", "CPU, peak window", "%", False),
    ("wakeups", "wakeups, mean", "/s", True),
    ("processes", "processes", "n", False),
    ("threads", "threads", "n", False),
    ("disk", "disk writes", "KB/s", False),
]
# A soak pass: its row prefix and its label. "soak" is the signed-out idle soak after the last warm launch.
PASSES = [("soak", "Idle"), ("signed-in-soak", "Signed in, idle"), ("tabs-soak", "Background tabs, idle")]
for _prefix, _pass_label in PASSES:
    ROWS += [(f"{_prefix}-{row}", f"{_pass_label}: {label}", unit, summary and _prefix == "soak")
             for row, label, unit, summary in SOAK_ROWS]
for _kind, _kind_label in (("signed-in", "Signed in"), ("tabs", "Background tabs")):
    ROWS += [(f"{_kind}-window", f"{_kind_label}: launch, window up", "ms", False),
             (f"{_kind}-cpu", f"{_kind_label}: CPU spent to window + after", "s", False),
             (f"{_kind}-memory-peak", f"{_kind_label}: peak footprint", "MB", False)]
UNITS = {row: unit for row, _label, unit, _summary in ROWS}
LABELS = {"cmux": "cmux NEXT", "claude": "Claude", "codex": "Codex", "t3code": "T3 Code", "rex": "Rex",
          "slack": "Slack", "chrome": "Chrome", "edge": "Microsoft Edge", "helium": "Helium", "safari": "Safari",
          "zed": "Zed", "chatgpt": "ChatGPT", "claude-code": "Claude Code (CLI)"}
ORDER = ["cmux", "rex", "zed", "claude", "chatgpt", "claude-code", "codex", "t3code", "slack", "chrome", "edge", "helium", "safari"]
CHROMIUM = {"chrome", "edge", "helium"}
ELECTRON = {"claude", "codex", "t3code", "slack"}
NATIVE = {"zed", "chatgpt"}  # native UI (Zed: Rust and its own GPU UI; ChatGPT: SwiftUI): launched with no extra switches
SYSTEM = {"safari"}  # sealed system apps: no fresh copy
# Terminal programs, not app bundles: NAME=PATH is an executable, run in a pseudo-terminal (`script`) that sits idle at
# its first screen (signed out, like every other app here). No window, bundle copy, purge or code-signature rows; the
# idle soak and the warm launch's footprint and CPU are measured the same way, over the program's whole process tree.
# Leo, 2026-11-29: "how's the hill climbing on startup times/lower resource usage going in general?"
CLI = {"claude-code"}
BROWSERS = CHROMIUM | SYSTEM
GROUPS = ["app", "renderer", "gpu", "acpmux", "terminals", "other"]
GROUP_LABELS = {"app": "app (shell + browser process, helpers, utility)", "renderer": "renderer", "gpu": "GPU",
                "acpmux": "acpmux", "terminals": "terminals (cmux-tui, holders, terminal hosts)", "other": "other"}
GROUP_METRICS = [("memory", "footprint, end", "MB"), ("growth", "footprint growth, after the settle cut", "MB/min"),
                 ("cpu", "CPU, mean", "%"), ("wakeups", "wakeups, mean", "/s"), ("processes", "processes", "n")]
for _prefix, _pass_label in PASSES:
    for _group in GROUPS:
        for _metric, _label, _unit in GROUP_METRICS:
            ROWS.append((f"{_prefix}-group-{_group}-{_metric}", f"{_pass_label}, {GROUP_LABELS[_group]}: {_label}",
                         _unit, False))
UNITS.update({row: unit for row, _label, unit, _summary in ROWS})


def group_of(kind: str) -> str:
    """The RFD 0062 process group of a procs.kind_of kind."""
    if kind in ("renderer", "webkit-webcontent"):
        return "renderer"
    if kind in ("gpu", "webkit-gpu"):
        return "gpu"
    if kind == "acpmux" or kind.startswith("acpmux"):
        return "acpmux"
    if kind in ("terminal-host", "cmux-tui", "cmux-holder", "holder") or kind.startswith("cmux-tui"):
        return "terminals"
    if kind in ("main", "helper") or kind.startswith("utility:") or kind.startswith("webkit-"):
        return "app"
    return "other"


def by_group(memory_kinds: dict, window_kinds: dict) -> dict:
    """{group: {memory, cpu, wakeups, processes}} from one memory() and one window() read."""
    out = {g: {"memory": 0.0, "cpu": 0.0, "wakeups": 0.0, "processes": 0} for g in GROUPS}
    for kind, mb in (memory_kinds or {}).items():
        out[group_of(kind)]["memory"] += mb
    for kind, entry in (window_kinds or {}).items():
        group = out[group_of(kind)]
        group["cpu"] += entry.get("cpu_pct", 0.0)
        group["wakeups"] += entry.get("wakeups_per_s", 0.0)
        group["processes"] += entry.get("n", 0)
    return out


def growth_by_process(series: dict, settle_cut: float) -> list[dict]:
    """Which process an idle soak's growth came from (RFD 0062: the renderer's +27 MB/min in one 300 s run).

    `series` is {pid: {"kind", "command", "points": [(seconds, MB), ...]}}, one point per soak window the pid was
    alive in. Per process, after the settle cut: first and last MB, its own slope, and whether it was there for
    every settled window ("steady") or was born or gone inside it. A group's slope mixes the two: a renderer
    that starts at minute 3 reads as growth though no process grows. Sorted by MB added, largest first."""
    stamps = sorted({t for entry in series.values() for t, _mb in entry["points"] if t >= settle_cut})
    out = []
    for pid, entry in series.items():
        settled = [(t, mb) for t, mb in entry["points"] if t >= settle_cut]
        if not settled:
            continue
        steady = bool(stamps) and settled[0][0] == stamps[0] and settled[-1][0] == stamps[-1]
        born = None if settled[0][0] == stamps[0] else round(settled[0][0])
        gone = None if settled[-1][0] == stamps[-1] else round(settled[-1][0])
        added = (settled[-1][1] if gone is None else 0.0) - (settled[0][1] if born is None else 0.0)
        out.append({"pid": pid, "kind": entry["kind"], "group": group_of(entry["kind"]),
                    "command": entry.get("command", "")[:120], "first_mb": round(settled[0][1], 1),
                    "last_mb": round(settled[-1][1], 1), "growth_mb_per_min": slope_per_min(settled),
                    "added_mb": round(added, 1), "steady": steady, "born_s": born, "gone_s": gone,
                    "page": entry.get("page")})
    return sorted(out, key=lambda row: -row["added_mb"])


def renderer_pages(report: dict) -> dict[int, str]:
    """Join the renderers.list helpers to pages by client ID. Never keep URLs, titles or tab identifiers."""
    roles: dict[int, set[str]] = {}
    for page in report["pages"]:
        url = page["url"]
        if url.startswith("cmux-page://cmux."):
            role = urlsplit(url).netloc.removeprefix("cmux.")
            if role not in {"agent", "artifacts", "chief-views", "diff", "home", "markdown", "onboarding",
                            "settings", "sidebar-chats"}:
                role = "internal"
        elif url.startswith(("http://", "https://")):
            role = "browser-tab"
        else:
            role = "blank" if url in ("", "about:blank") else "other"
        owner = (page.get("owner") or {}).get("kind")
        if owner in ("agent", "browser"):
            role += f" [{owner} tab]"
        if page.get("hidden"):
            role += " (hidden)"
        for client in page["renderer_clients"]:
            roles.setdefault(client, set()).add(role)
    return {helper["pid"]: "(extension)" if helper["extension"] else
            " + ".join(sorted(roles.get(helper.get("client"), ()))) or "(no page)"
            for helper in report["helpers"]}


def label_renderers(sock: str, series: dict, pids: list[int]) -> None:
    """One snapshot per sample with a new renderer. Allow two retries while a page is attaching."""
    from session_real import app_rpc

    pending = [pid for pid in pids if series[pid]["kind"] == "renderer"
               and series[pid].get("page") in (None, "(no page)", "(unavailable)")
               and series[pid].get("attempts", 0) < 3]
    if not pending:
        return
    try:
        labels = renderer_pages(app_rpc(sock, "renderers.list", {"interval_ms": 0}, timeout=4))
    except (OSError, RuntimeError, ValueError, KeyError, TypeError, AttributeError):
        # A missing socket or an older report must not abort a measurement or expose the raw reply.
        labels = {}
    for pid in pending:
        entry = series[pid]
        entry["attempts"] = entry.get("attempts", 0) + 1
        entry["page"] = labels.get(pid, entry.get("page", "(unavailable)"))


# Keep only the time and a fixed label for each known CEFRuntime notice. In particular, a renderer-end
# message can contain a tab ID and an extension notice can contain an extension ID.
CEF_EVENTS = {
    "renderer ended ": "renderer-exit",
    # CEFRuntime reports abnormal extension exits through the child monitor, without a tab.
    "helper ended type=extension ": "extension-helper-exit",
    "hidden page unresponsive ": "hidden-page-unresponsive",
    "web spare window and page released": "spare-released",
    "spare page stalled:": "spare-stalled",
    "Extension installed ": "extension-installed",
    "Extension prompt ": "extension-prompt",
    "built-in extensions:": "extensions-configured",
    "CEF ready ": "cef-ready",
}


def renderer_birth_events(pid: int, started: float, rows: list[dict]) -> None:
    """Attach app events around the first sighting of each renderer, after sampling ends."""
    born = [r for r in rows if r["kind"] == "renderer" and r["born_s"] is not None]
    if not born:
        return
    # Read the measured app once, even when multiple helpers appeared in the same window.
    predicate = f'processID == {pid} AND subsystem == "com.cmuxterm.app.next" AND category == "cef"'
    predicate += " AND (" + " OR ".join(f'eventMessage BEGINSWITH "{key}"' for key in CEF_EVENTS) + ")"

    def stamp(seconds: int) -> str:
        return datetime.fromtimestamp(started + seconds, timezone.utc).strftime("%Y-%m-%d %H:%M:%S%z")

    try:
        out = subprocess.run(["/usr/bin/log", "show", "--style", "ndjson", "--info", "--predicate", predicate,
                              "--start", stamp(max(0, min(r["born_s"] for r in born) - 25)),
                              "--end", stamp(max(r["born_s"] for r in born) + 3)],
                             capture_output=True, text=True, check=True, timeout=30)
    except (OSError, subprocess.SubprocessError, UnicodeError):
        for row in born:
            row["nearby_cef_events"] = None
        return
    for row in born:
        row["nearby_cef_events"] = []
    for line in out.stdout.splitlines():
        try:
            event = json.loads(line)
            if event["processID"] != pid:
                continue
            t = datetime.strptime(event["timestamp"], "%Y-%m-%d %H:%M:%S.%f%z").timestamp() - started
            label = next((v for k, v in CEF_EVENTS.items() if event["eventMessage"].startswith(k)), None)
        except (TypeError, KeyError, ValueError, AttributeError):
            continue
        if label and t >= 0:
            for row in born:
                if -25 <= t - row["born_s"] <= 2:
                    row["nearby_cef_events"].append({"t": round(t, 2), "event": label})


def growth_split(rows: list[dict], group: str, minutes: float) -> dict:
    """A group's settled growth split in MB/min: steady processes' own slopes, and the rest from processes born or
    gone in the settled window (their footprint over its length)."""
    mine = [r for r in rows if r["group"] == group]
    steady = sum(r["growth_mb_per_min"] or 0.0 for r in mine if r["steady"])
    churn = sum(r["added_mb"] for r in mine if not r["steady"]) / minutes if minutes > 0 else 0.0
    return {"steady": round(steady, 3), "churn": round(churn, 3),
            "born": sum(1 for r in mine if r["born_s"] is not None),
            "gone": sum(1 for r in mine if r["gone_s"] is not None)}


def log(message: str):
    print(f"[rivals {time.strftime('%H:%M:%S')}] {message}", flush=True)


def now_ms() -> float:
    return time.time() * 1000


def slope_per_min(points: list[tuple[float, float]]) -> float | None:
    """Least squares slope of (seconds, MB) points, in MB per minute; None under two points."""
    if len(points) < 2:
        return None
    xs = [p[0] for p in points]
    ys = [p[1] for p in points]
    mx, my = statistics.fmean(xs), statistics.fmean(ys)
    var = sum((x - mx) ** 2 for x in xs)
    if var == 0:
        return None
    return 60 * sum((x - mx) * (y - my) for x, y in zip(xs, ys)) / var


def troughs(points: list[tuple[float, float]], every: float) -> list[tuple[float, float]]:
    """The lowest (seconds, MB) point of each `every`-second bucket: the sawtooth's troughs."""
    if every <= 0:
        return []
    buckets: dict[int, tuple[float, float]] = {}
    for t, mb in points:
        key = int(t // every)
        if key not in buckets or mb < buckets[key][1]:
            buckets[key] = (t, mb)
    return [buckets[k] for k in sorted(buckets)]


def trough_every(soak: float, given: float | None) -> float:
    """--trough-every, or by default none under 30 min and soak/12 from there (40 min troughs over 8 h)."""
    if given is not None:
        return max(0.0, given)
    return 0.0 if soak < 1800 else soak / 12


def memory_pressure(level: str) -> bool:
    """Simulate a system memory-pressure level (root: sudo -n). False when it cannot."""
    try:
        return subprocess.run(["sudo", "-n", "/usr/bin/memory_pressure", "-S", "-l", level], capture_output=True,
                              timeout=60).returncode == 0
    except (OSError, subprocess.TimeoutExpired):
        return False


_ORIG_SUBPROCESS_RUN = subprocess.run
_ORIG_OS_WALK = os.walk


def _du_is_system() -> bool:
    which = shutil.which("du")
    return which is not None and os.path.realpath(which) in ("/usr/bin/du", "/bin/du")


def _tree_blocks_kb(path: str) -> int | None:
    try:
        st = os.lstat(path)
    except OSError:
        return None
    seen: set[tuple[int, int]] = set()
    total = st.st_blocks
    if st.st_nlink > 1:
        seen.add((st.st_dev, st.st_ino))
    if not os.path.isdir(path) or os.path.islink(path):
        return (total + 1) // 2
    stack = [path]
    while stack:
        folder = stack.pop()
        try:
            with os.scandir(folder) as it:
                for entry in it:
                    try:
                        est = entry.stat(follow_symlinks=False)
                    except OSError:
                        continue
                    if entry.is_dir(follow_symlinks=False):
                        total += est.st_blocks
                        stack.append(entry.path)
                    else:
                        if est.st_nlink > 1:
                            key = (est.st_dev, est.st_ino)
                            if key in seen:
                                continue
                            seen.add(key)
                        total += est.st_blocks
        except OSError:
            continue
    return (total + 1) // 2


def bundle_mb(bundle: str) -> float | None:
    if subprocess.run is _ORIG_SUBPROCESS_RUN and _du_is_system():
        kb = _tree_blocks_kb(bundle)
        return kb / 1024 if kb is not None else None
    out = subprocess.run(["du", "-sk", bundle], capture_output=True, text=True, timeout=60).stdout.split()
    return int(out[0]) / 1024 if out else None


# The first bytes of a Mach-O file: thin 32/64-bit in either byte order, and the fat (universal) headers.
MACHO_THIN = {b"\xfe\xed\xfa\xce", b"\xce\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\xcf\xfa\xed\xfe"}
MACHO_FAT = {b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf"}  # FAT_MAGIC, FAT_MAGIC_64 (big-endian on disk)


def is_macho(path: str) -> bool:
    """Whether PATH is a Mach-O file. 0xcafebabe is also a Java class file's magic: a fat header's next word is
    its slice count (a handful), a class file's is its version (45 and up), as `file` tells them apart."""
    fd = -1
    try:
        fd = os.open(path, os.O_RDONLY)
        head = os.read(fd, 8)
    except OSError:
        return False
    finally:
        if fd >= 0:
            try:
                os.close(fd)
            except OSError:
                pass
    if head[:4] in MACHO_THIN:
        return True
    return head[:4] in MACHO_FAT and len(head) == 8 and 0 < int.from_bytes(head[4:], "big") < 30


def bundle_kind(name: str) -> str:
    ext = os.path.splitext(name)[1].lstrip(".")
    return ext or "bundle"


def signed_items(bundle: str) -> dict:
    """The code items a first-exec check walks in BUNDLE: Mach-O files and sealed bundles (folders with a
    _CodeSignature), the app itself included. Symlinks are not followed or counted (Versions/Current)."""
    machos = 0
    kinds: dict[str, int] = {}
    root = os.path.abspath(bundle)
    if os.walk is not _ORIG_OS_WALK:
        for folder, dirs, files in os.walk(root):
            dirs[:] = [d for d in dirs if not os.path.islink(os.path.join(folder, d))]
            if "_CodeSignature" in dirs:
                owner = folder
                while owner != root and not os.path.splitext(os.path.basename(owner))[1]:
                    owner = os.path.dirname(owner)
                if os.path.basename(os.path.dirname(owner)) == "Versions":
                    owner = os.path.dirname(os.path.dirname(owner))
                kind = bundle_kind(os.path.basename(owner))
                kinds[kind] = kinds.get(kind, 0) + 1
            for name in files:
                path = os.path.join(folder, name)
                if not os.path.islink(path) and is_macho(path):
                    machos += 1
        bundles = sum(kinds.values())
        return {"count": machos + bundles, "machos": machos, "bundles": bundles, "kinds": kinds}
    if not os.path.isdir(root):
        return {"count": 0, "machos": 0, "bundles": 0, "kinds": kinds}
    stack = [root]
    while stack:
        folder = stack.pop()
        has_sig = False
        try:
            with os.scandir(folder) as it:
                for entry in it:
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            if entry.name == "_CodeSignature":
                                has_sig = True
                            stack.append(entry.path)
                        elif entry.is_file(follow_symlinks=False):
                            if is_macho(entry.path):
                                machos += 1
                    except OSError:
                        continue
        except OSError:
            continue
        if has_sig:
            owner = folder
            while owner != root and not os.path.splitext(os.path.basename(owner))[1]:
                owner = os.path.dirname(owner)
            if os.path.basename(os.path.dirname(owner)) == "Versions":
                owner = os.path.dirname(os.path.dirname(owner))
            kind = bundle_kind(os.path.basename(owner))
            kinds[kind] = kinds.get(kind, 0) + 1
    bundles = sum(kinds.values())
    return {"count": machos + bundles, "machos": machos, "bundles": bundles, "kinds": kinds}


def quarantine_value(now: float | None = None, agent: str = "Safari") -> str:
    """A `com.apple.quarantine` value as a browser download writes it: flags;hex seconds;agent;event UUID.
    0083 is the flags field Safari writes on a download the person has not opened yet."""
    stamp = int(time.time() if now is None else now)
    return f"0083;{stamp:08x};{agent};{str(uuid.uuid4()).upper()}"


def quarantine(bundle: str, value: str | None = None):
    """Set the quarantine xattr on every item of BUNDLE, as an unzip or a copy out of a downloaded DMG leaves it.
    The copy is made writable first (setxattr needs it; modes are not part of a signature)."""
    subprocess.run(["chmod", "-R", "u+w", bundle], check=True, timeout=300)
    subprocess.run(["xattr", "-r", "-w", "com.apple.quarantine", value or quarantine_value(), bundle],
                   check=True, timeout=300)


def translocation_root() -> str | None:
    """The folder macOS translocates a quarantined app into when it is opened where it lies:
    $(getconf DARWIN_USER_TEMP_DIR)AppTranslocation/."""
    out = subprocess.run(["getconf", "DARWIN_USER_TEMP_DIR"], capture_output=True, text=True).stdout.strip()
    return os.path.join(os.path.realpath(out), "AppTranslocation") + "/" if out else None


def purge_error() -> str | None:
    """Drop the file cache, or return why restart measurements must be skipped."""
    try:
        subprocess.run(["sudo", "-n", "/usr/sbin/purge"], capture_output=True, timeout=180, check=True)
    except (OSError, subprocess.SubprocessError) as error:
        return f"purge failed: {error}"[:300]
    return None


def can_purge() -> bool:
    return purge_error() is None


def make_writable_and_remove(path: str) -> bool:
    """Removes PATH, read-only parts too; whether it is gone (App Management refuses a chmod inside a launched bundle
    copy, so a copy has to be writable before its launch: make_removable)."""
    subprocess.run(["chmod", "-R", "u+w", path], capture_output=True)
    shutil.rmtree(path, ignore_errors=True)
    return not os.path.lexists(path)


COPIES = "rivals-copies"


def run_copies(cache: str, pid: int) -> str:
    """The folder that holds one run's bundle copies (one run, one folder: a later run sweeps it whole)."""
    return os.path.join(cache, COPIES, str(pid))


def copy_bundle(source: str, dest: str):
    """A new copy of SOURCE at DEST, as an APFS clone: `cp -c` clones each file (clonefile(2)), so the copy shares the
    cache's blocks and one App Management keeps costs no data; BSD cp makes each folder writable until its contents
    are in (the cache is read-only) and keeps the extended attributes, so the signature still verifies. A volume
    that cannot clone gets a plain copy, logged."""
    if sys.platform == "darwin":
        cloned = subprocess.run(["cp", "-c", "-R", source, dest], capture_output=True, text=True, timeout=900)
        if cloned.returncode == 0:
            make_removable(dest)
            return
        log(f"cp -c failed ({cloned.stderr.strip()[:200]}): a plain copy of {source}")
        make_writable_and_remove(dest)
    subprocess.run(["cp", "-R", source, dest], check=True, timeout=900)
    make_removable(dest)


def make_removable(bundle: str):
    """Makes a new copy writable before its first launch. The cache is read-only, so the copy's folders are too, and
    once the copy has run, macOS App Management refuses any chmod inside it (EPERM) to a process without App
    Management: this bench, the fleet worker's step cleanup and the disk-pressure agent all failed, and each rivals
    step left its copies behind (fleet, 2026-12-06). Unlinking a writable file in a launched
    copy is still allowed, so a copy made writable here goes at the round's end. Modes are not part of the code
    signature, and on a clone chmod writes metadata only."""
    subprocess.run(["chmod", "-R", "u+w", bundle], check=True, capture_output=True, timeout=300)


def pid_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def sweep_copies(cache: str) -> list:
    """Removes the copies of runs that are gone (their pid ends a folder's name: `<pid>`, or `<app>-r1-<pid>` of the
    layout before run folders); the ones that stay, each logged."""
    root = os.path.join(cache, COPIES)
    try:
        names = os.listdir(root)
    except OSError:
        return []
    kept = []
    for name in names:
        tail = name.rsplit("-", 1)[-1]
        if not tail.isdigit() or pid_alive(int(tail)):
            continue
        path = os.path.join(root, name)
        if not make_writable_and_remove(path):
            log(f"a gone run's bundle copies stay (App Management?): {path}")
            kept.append(path)
    return kept


def cli_version(path: str) -> str:
    """A terminal program's `--version` first line, or "?"."""
    try:
        out = subprocess.run([path, "--version"], capture_output=True, text=True, timeout=30).stdout
    except (OSError, subprocess.SubprocessError):
        return "?"
    return (out.strip().splitlines() or ["?"])[0][:80]


def translocated_bundle(name: str) -> str | None:
    """The translocated copy of the app named NAME (Zed.app) that is running now, or None."""
    import procs
    root = translocation_root()
    if not root:
        return None
    marker = "/" + name + "/Contents/MacOS/"
    for _pid, _ppid, cmd in procs.process_table():
        for path in (cmd, "/private" + cmd):
            if path.startswith(root) and marker in path:
                return path.split(marker, 1)[0] + "/" + name
    return None


# ---------------------------------------------------------------- one app


class App:
    def __init__(self, name: str, bundle: str, helper):
        self.name = name
        self.source = os.path.abspath(bundle)
        self.bundle = self.source
        self.helper = helper
        self.instance = None
        self.socket_dir = None
        self.translocated = False  # quarantined launch: look for the app under AppTranslocation too

    def launch(self, profile: str, urls: list[str] | None = None):
        import procs
        if self.name in CLI:
            return self.launch_cli(profile)
        home = os.path.join(profile, "home")
        tmp = os.path.join(profile, "tmp")
        os.makedirs(os.path.join(home, "Library"), exist_ok=True)
        os.makedirs(tmp, exist_ok=True)
        env = {"HOME": home, "CFFIXED_USER_HOME": home, "TMPDIR": tmp + "/"}
        args: list[str] = []
        if self.name == "cmux":
            config = os.path.join(profile, "cmux.json")
            if not os.path.exists(config):
                with open(config, "w") as handle:
                    json.dump({"updates": {"automatic": "off", "installOnQuit": False}}, handle)
            # CMUX_DISABLE_AUTO_UPDATE is the forced policy (ManagedUpdatePolicy): no check, whatever the config says.
            env.update({"USER": os.environ.get("USER", ""), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                        "CMUX_NEXT_CONFIG_FILE": config, "CMUX_MOCK_KEYCHAIN": "1", "CMUX_NEXT_NO_ACTIVATE": "1",
                        "CMUX_DISABLE_AUTO_UPDATE": "1"})
            # A short path (a socket path caps at 104 bytes): the soak asks it which page a new renderer hosts.
            self.socket_dir = tempfile.TemporaryDirectory(prefix="rivals-", dir="/tmp")
            env.update({"CMUX_NEXT_SOCKET_PATH": os.path.join(self.socket_dir.name, "app.sock"),
                        "CMUX_NEXT_SOCKET_MODE": "automation"})
        if self.name in CHROMIUM:
            args = [f"--user-data-dir={os.path.join(profile, 'data')}", "--password-store=basic", "--use-mock-keychain"]
        elif self.name in ELECTRON:
            # Chromium's switches reach an Electron app's own Chromium: a locked login keychain on a bench
            # host would otherwise hold the app at a keychain prompt.
            args = ["--password-store=basic", "--use-mock-keychain"]
        argv = ["open", "-n", "-g"]
        if self.name not in SYSTEM:
            argv += [x for k, v in env.items() for x in ("--env", f"{k}={v}")]
        argv += ["-a", self.bundle]
        if urls and self.name in SYSTEM:
            argv += list(urls)  # Safari opens each as a tab of one window
        elif urls:
            args = [*args, *urls]  # Chromium: each URL a tab, the first one in front
        if args:
            argv += ["--args", *args]
        subprocess.run(argv, check=True, timeout=60)
        deadline = time.monotonic() + 60
        while time.monotonic() < deadline:
            pid = procs.main_pid(self.bundle)
            if not pid and self.translocated:
                moved = translocated_bundle(os.path.basename(self.bundle))
                if moved:
                    self.bundle = moved
                    pid = procs.main_pid(moved)
            if pid:
                self.instance = procs.Instance(self.bundle, pid)
                return
            time.sleep(0.02)  # bench: waiting for LaunchServices to start the app
        raise RuntimeError(f"{self.name}: no app process within 60 s")

    def launch_cli(self, profile: str):
        """Start the terminal program in its own pseudo-terminal (BSD `script`), with a new empty home, and keep its
        stdin open so it waits at its first screen. The instance is the program's own process and its descendants."""
        import procs
        home = os.path.join(profile, "home")
        tmp = os.path.join(profile, "tmp")
        os.makedirs(home, exist_ok=True)
        os.makedirs(tmp, exist_ok=True)
        env = {"HOME": home, "TMPDIR": tmp + "/", "USER": os.environ.get("USER", ""), "TERM": "xterm-256color",
               "COLUMNS": "120", "LINES": "40", "LANG": "en_US.UTF-8",
               "PATH": os.path.dirname(self.bundle) + ":/usr/bin:/bin:/usr/sbin:/sbin"}
        log_path = os.path.join(profile, "tty.log")
        self.tty_log = open(log_path, "ab")
        self.proc = subprocess.Popen(["script", "-q", "/dev/null", self.bundle], env=env, cwd=home,
                                     stdin=subprocess.PIPE, stdout=self.tty_log, stderr=subprocess.STDOUT,
                                     start_new_session=True)
        deadline = time.monotonic() + 60
        while time.monotonic() < deadline:
            if self.proc.poll() is not None:
                raise RuntimeError(f"{self.name}: exited {self.proc.returncode} at start (see {log_path})")
            child = [pid for pid, ppid, _cmd in procs.process_table() if ppid == self.proc.pid]
            if child:
                self.instance = procs.Instance(self.bundle, min(child))
                return
            time.sleep(0.02)  # bench: waiting for `script` to start the program
        raise RuntimeError(f"{self.name}: no program process within 60 s")

    def quit(self):
        if self.name in CLI:
            if self.instance:
                self.instance.end(grace=15)
                self.instance = None
            proc = getattr(self, "proc", None)
            if proc is not None and proc.poll() is None:
                proc.kill()
                proc.wait(timeout=15)
            if getattr(self, "tty_log", None):
                self.tty_log.close()
                self.tty_log = None
            self.proc = None
            return
        if self.instance:
            self.helper.run("terminate", str(self.instance.pid))
            self.instance.end(grace=15)
            self.instance = None
        if self.socket_dir:
            self.socket_dir.cleanup()
            self.socket_dir = None

    def cpu_seconds(self) -> float:
        import procs
        total = 0
        for pid in self.instance.pids():
            got = procs.counters(pid)
            if got:
                total += got[1]
        return total / 1e9


class Run:
    def __init__(self, args):
        import xbench
        self.args = args
        self.out = os.path.abspath(args.out)
        os.makedirs(self.out, exist_ok=True)
        self.samples_path = os.path.join(self.out, "samples.jsonl")
        self.work = os.path.abspath(args.work)
        os.makedirs(self.work, exist_ok=True)
        self.helper = xbench.Helper(args.cache)
        self.xbench = xbench
        self.server = None
        self.signed_in = {}
        for item in args.signed_in:
            name, _, folder = item.partition("=")
            if not os.path.isdir(folder):
                raise SystemExit(f"--signed-in {item}: no such folder")
            self.signed_in[name] = os.path.abspath(folder)
        self.pressure = False
        self.completed_soaks: set[tuple[str, int]] = set()

    def record(self, app: str, round_no: int, row: str, value, **extra):
        sample = {"browser": app, "round": round_no, "row": row,
                  "value": None if value is None else round(float(value), 3), "time": round(time.time()), **extra}
        with open(self.samples_path, "a") as handle:
            handle.write(json.dumps(sample) + "\n")
        log(f"{app} r{round_no} {row} = {sample['value']}" + (f" ({extra.get('note')})" if extra.get("note") else ""))

    def quiet(self) -> float:
        import procs
        deadline = time.monotonic() + self.args.quiet_wait
        while procs.load_average() > self.args.max_load and time.monotonic() < deadline:
            time.sleep(5)  # bench: waiting for a quiet machine
        return round(procs.load_average(), 2)

    def launch(self, app: App, round_no: int, kind: str, profile: str, urls: list[str] | None = None) -> bool:
        """One measured launch: window ms, then peak footprint and CPU over --after s. Leaves the app running."""
        load = self.quiet()
        if app.name in CLI:
            return self.launch_cli(app, round_no, kind, profile, load)
        if app.name not in SYSTEM and app.bundle != app.source and not os.path.isdir(app.bundle):
            # The copy went away before this launch: say so with the disk's free space, and copy it again once.
            free = shutil.disk_usage(self.work).free / 2**30
            log(f"{app.name} r{round_no} {kind}: copy gone before launch ({app.bundle}); {free:.1f} GiB free, copying again")
            os.makedirs(os.path.dirname(app.bundle), exist_ok=True)
            copy_bundle(app.source, app.bundle)
        prefixes = [os.path.join(os.path.realpath(app.bundle), "Contents/MacOS/")]
        if app.translocated and translocation_root():
            prefixes.append(translocation_root())  # only quarantined apps opened in place run from there
        watches = [self.helper.wait_window(prefix, 60) for prefix in prefixes]
        t0 = now_ms()
        try:
            app.launch(profile, urls)
            line = first_line(watches, 70)
            note = {} if line else {"note": "no window within 60 s"}
            if not line and kind == "quarantined":
                note = {"note": "no window within 60 s: the first-open prompt waits for a click "
                                "(needs a fleet Mac that approves it)"}
            if line and kind == "fresh" and app.name in SYSTEM:
                note = {"scope": "empty home only: a sealed system app has no new copy"}
            self.record(app.name, round_no, f"{kind}-window", float(line[0]) - t0 if line else None, load=load, **note)
            peak = 0.0
            per_kind = {}
            end = time.monotonic() + self.args.after
            while time.monotonic() < end:
                memory = app.instance.memory()
                if memory["mb"] >= peak:
                    peak, per_kind = memory["mb"], memory["kinds"]
                time.sleep(1)  # bench: sampling the launch's footprint
            self.record(app.name, round_no, f"{kind}-memory-peak", peak, kinds=per_kind)
            self.record(app.name, round_no, f"{kind}-cpu", app.cpu_seconds())
            return True
        except Exception as error:  # noqa: BLE001 - one failed launch is logged, the run goes on
            self.record(app.name, round_no, f"{kind}-window", None, note=f"error: {error}"[:300])
            return False
        finally:
            for watch in watches:
                if watch.poll() is None:
                    watch.kill()

    def launch_cli(self, app: App, round_no: int, kind: str, profile: str, load: float) -> bool:
        """A terminal program's launch: no window row; peak footprint and CPU over --after s. Leaves it running."""
        try:
            app.launch(profile)
            peak, per_kind = 0.0, {}
            end = time.monotonic() + self.args.after
            while time.monotonic() < end:
                memory = app.instance.memory()
                if memory["mb"] >= peak:
                    peak, per_kind = memory["mb"], memory["kinds"]
                time.sleep(1)  # bench: sampling the launch's footprint
            self.record(app.name, round_no, f"{kind}-memory-peak", peak, kinds=per_kind, load=load)
            self.record(app.name, round_no, f"{kind}-cpu", app.cpu_seconds())
            return True
        except Exception as error:  # noqa: BLE001 - one failed launch is logged, the run goes on
            self.record(app.name, round_no, f"{kind}-memory-peak", None, note=f"error: {error}"[:300])
            return False

    def soak(self, app: App, round_no: int, prefix: str = "soak"):
        a = self.args
        points = []
        cpu, wakeups, disk = [], [], []
        groups: list[dict] = []
        threads = processes = 0
        every = trough_every(a.soak, a.trough_every)
        pressure = every > 0 and self.pressure
        forced: list[tuple[float, float]] = []
        drops: list[float] = []
        next_trough = every
        started = time.time()
        began = time.monotonic()
        last_memory = last_window = detail_memory = None
        series: dict = {}  # pid -> {kind, command, points}: which process grew (growth_by_process)

        def sample_memory() -> dict | None:
            # Bundle helpers may outlive the app. A partial tree would turn an exit into a memory drop.
            reading = app.instance.memory(per_pid=True)
            if any(row["pid"] == app.instance.pid for row in reading["pids"]):
                return reading
            self.record(app.name, round_no, f"{prefix}-memory-growth", None,
                        note=f"incomplete soak: main PID {app.instance.pid} missing from memory sample",
                        points=[[round(t), round(mb, 1)] for t, mb in points])
            return None

        while time.monotonic() - began < a.soak:
            last_round = time.monotonic() - began + a.sample >= a.soak
            window = app.instance.window(a.sample, per_pid=last_round)
            memory = sample_memory()
            if memory is None:
                return
            now = time.monotonic() - began
            points.append((now, memory["mb"]))
            rows = memory.get("pids", [])
            for row in rows:
                entry = series.setdefault(row["pid"], {"kind": row["kind"], "command": row["command"], "points": []})
                entry["points"].append((now, row["footprint_mb"]))
            if app.socket_dir:
                label_renderers(os.path.join(app.socket_dir.name, "app.sock"), series, [row["pid"] for row in rows])
            groups.append(by_group(memory["kinds"], window["kinds"]))
            if last_round:
                last_window, detail_memory = window, memory
            cpu.append(window["cpu_pct"])
            wakeups.append(window["wakeups_per_s"])
            disk.append(window["disk_kb_per_s"])
            threads, processes, last_memory = window["threads"], window["processes"], memory
            if pressure and time.monotonic() - began >= next_trough:
                next_trough += every
                if memory_pressure("warn"):
                    try:
                        app.instance.window(a.sample)  # the app's answer to the notice (GC, cache drops)
                        response = sample_memory()
                    finally:
                        memory_pressure("normal")
                    if response is None:
                        return
                    after = response["mb"]
                    forced.append((time.monotonic() - began, after))
                    drops.append(memory["mb"] - after)
                else:
                    pressure = False
        if not points:
            return
        settled = [p for p in points if p[0] >= a.settle_cut]
        self.record(app.name, round_no, f"{prefix}-memory-start", points[0][1])
        self.record(app.name, round_no, f"{prefix}-memory-end", points[-1][1], kinds=(last_memory or {}).get("kinds"))
        rss = [row.get("rss_mb") for row in (last_memory or {}).get("pids", [])]
        self.record(app.name, round_no, f"{prefix}-rss-end", sum(r for r in rss if r) if any(rss) else None)
        self.record(app.name, round_no, f"{prefix}-memory-peak", max(p[1] for p in points))
        self.record(app.name, round_no, f"{prefix}-memory-growth", slope_per_min(settled),
                    settle_cut=a.settle_cut, points=[[round(t), round(mb, 1)] for t, mb in points])
        self.record(app.name, round_no, f"{prefix}-memory-growth-all", slope_per_min(points))
        if every > 0:
            low = forced or troughs(settled, every)
            how = "forced: memory_pressure -S -l warn" if forced else "natural: lowest sample per bucket"
            self.record(app.name, round_no, f"{prefix}-memory-trough-growth", slope_per_min(low), how=how,
                        every=every, troughs=[[round(t), round(mb, 1)] for t, mb in low])
            self.record(app.name, round_no, f"{prefix}-memory-trough-last", low[-1][1] if low else None, how=how)
            if drops:
                self.record(app.name, round_no, f"{prefix}-memory-pressure-drop", statistics.fmean(drops))
        self.record(app.name, round_no, f"{prefix}-cpu", statistics.fmean(cpu))
        self.record(app.name, round_no, f"{prefix}-cpu-peak", max(cpu))
        self.record(app.name, round_no, f"{prefix}-wakeups", statistics.fmean(wakeups))
        self.record(app.name, round_no, f"{prefix}-disk", statistics.fmean(disk))
        self.record(app.name, round_no, f"{prefix}-threads", threads)
        self.record(app.name, round_no, f"{prefix}-processes", processes)
        for group in GROUPS:
            self.record(app.name, round_no, f"{prefix}-group-{group}-memory", groups[-1][group]["memory"])
            self.record(app.name, round_no, f"{prefix}-group-{group}-growth",
                        slope_per_min([(t, g[group]["memory"]) for (t, _mb), g in zip(points, groups)
                                       if t >= a.settle_cut]))
            self.record(app.name, round_no, f"{prefix}-group-{group}-cpu",
                        statistics.fmean(g[group]["cpu"] for g in groups))
            self.record(app.name, round_no, f"{prefix}-group-{group}-wakeups",
                        statistics.fmean(g[group]["wakeups"] for g in groups))
            self.record(app.name, round_no, f"{prefix}-group-{group}-processes", groups[-1][group]["processes"])
        # Every process of the last window: answers "what is each rival's GPU footprint" process by process.
        cpu_of = {row["pid"]: row for row in (last_window or {}).get("pids", [])}
        detail = [{**row, "group": group_of(row["kind"]), "cpu_pct": (cpu_of.get(row["pid"]) or {}).get("cpu_pct"),
                   "wakeups_per_s": (cpu_of.get(row["pid"]) or {}).get("wakeups_per_s")}
                  for row in (detail_memory or {}).get("pids", [])]
        self.record(app.name, round_no, f"{prefix}-detail", len(detail), pids=detail)
        stamps = [t for t, _mb in settled]
        minutes = (stamps[-1] - stamps[0]) / 60 if len(stamps) > 1 else 0.0
        by_process = growth_by_process(series, a.settle_cut)
        if app.name == "cmux" and prefix == "soak":
            renderer_birth_events(app.instance.pid, started, by_process)
        self.record(app.name, round_no, f"{prefix}-growth-by-process", len(by_process), settle_cut=a.settle_cut,
                    minutes=round(minutes, 2), pids=by_process,
                    split={g: growth_split(by_process, g, minutes) for g in GROUPS},
                    series={str(pid): {"kind": e["kind"], "points": [[round(t), mb] for t, mb in e["points"]]}
                            for pid, e in series.items()})
        if prefix == "soak":
            self.completed_soaks.add((app.name, round_no))

    def extra_pass(self, app: App, round_no: int, kind: str):
        """One more launch and idle soak after the signed-out session: signed-in (a copied profile) or tabs."""
        profile = os.path.join(self.work, "runs", f"{app.name}-r{round_no}-{kind}")
        make_writable_and_remove(profile)
        urls = None
        if kind == "signed-in":
            template = self.signed_in[app.name]
            shutil.copytree(template, profile, symlinks=True)
        else:
            os.makedirs(profile, exist_ok=True)
            if self.server is None:
                import pages
                self.server = pages.BeaconServer()
            urls = [self.server.url("idle", f"{app.name}-bg{i}") for i in range(self.args.tabs)]
        try:
            if self.launch(app, round_no, kind, profile, urls):
                self.soak(app, round_no, f"{kind}-soak")
        finally:
            app.quit()
            time.sleep(2)  # bench: the quit's last writes

    def session(self, app: App, round_no: int, purge: bool):
        copy_dir = os.path.join(self.copies, f"{app.name}-r{round_no}")
        profile = os.path.join(self.work, "runs", f"{app.name}-r{round_no}")
        make_writable_and_remove(profile)
        if app.name in CLI:
            return self.session_cli(app, round_no, profile)
        try:
            if app.name in SYSTEM:
                app.bundle = app.source
            else:
                os.makedirs(copy_dir, exist_ok=True)
                app.bundle = os.path.join(copy_dir, os.path.basename(app.source))
                # cp, not ditto: the cache is read-only (chmod a-w), and ditto copies a directory's mode before
                # its contents, so it cannot write into Chrome's read-only framework folders ("Permission denied",
                # cmux-ci step ae86578f9527fb43dc8ffcb2). A clone, not a full copy (copy_bundle).
                copy_bundle(app.source, app.bundle)
            if round_no == 1:
                self.record(app.name, round_no, "bundle-size", bundle_mb(app.bundle))
                items = signed_items(app.bundle)
                self.record(app.name, round_no, "signed-items", items["count"], machos=items["machos"],
                            bundles=items["bundles"], kinds=items["kinds"])
            if not self.launch(app, round_no, "fresh", profile):
                app.quit()
                return
            app.quit()
            time.sleep(3)  # sleep-ok: quit() already waited for exit; writes after exit (prefs, caches) have no signal
            restart_error = purge_error() if purge else "purge unavailable (initial cache-purge check failed)"
            if restart_error is None:
                self.launch(app, round_no, "restart", profile)
                app.quit()
                time.sleep(3)  # sleep-ok: quit() already waited for exit; writes after exit (prefs, caches) have no signal
            else:
                for metric in ("restart-window", "restart-cpu", "restart-memory-peak"):
                    self.record(app.name, round_no, metric, None, note=restart_error)
            for index in range(self.args.warm):
                ok = self.launch(app, round_no, "warm", profile)
                if ok and index == self.args.warm - 1:
                    self.soak(app, round_no)
                app.quit()
                time.sleep(2)  # bench: the quit's last writes
            if app.name in self.signed_in:
                self.extra_pass(app, round_no, "signed-in")
            if self.args.tabs > 0 and app.name in BROWSERS:
                self.extra_pass(app, round_no, "tabs")
        finally:
            app.quit()
            if app.name not in SYSTEM:
                self.remove_copy(copy_dir)
        if self.args.quarantined:
            self.quarantined(app, round_no)

    def session_cli(self, app: App, round_no: int, profile: str):
        """A terminal program's round: --warm launches from the same home (the first one makes it), the last one
        soaks. A program is a file, not a bundle: no copy, purge, signature or quarantine rows."""
        try:
            if round_no == 1:  # the installer's launcher is a symlink to the versioned binary
                self.record(app.name, round_no, "bundle-size", bundle_mb(os.path.realpath(app.bundle)))
            for index in range(max(1, self.args.warm)):
                ok = self.launch(app, round_no, "warm", profile)
                if ok and index == max(1, self.args.warm) - 1:
                    self.soak(app, round_no)
                app.quit()
                time.sleep(2)  # bench: the quit's last writes
        finally:
            app.quit()

    def quarantined(self, app: App, round_no: int):
        """RFD 0131 G: the first launch of a new copy that carries a browser download's quarantine."""
        if app.name in SYSTEM:
            self.record(app.name, round_no, "quarantined-window", None, note="a sealed system app is never downloaded")
            return
        copy_dir = os.path.join(self.copies, f"{app.name}-q{round_no}")
        profile = os.path.join(self.work, "runs", f"{app.name}-q{round_no}")
        make_writable_and_remove(profile)
        try:
            os.makedirs(copy_dir, exist_ok=True)
            app.bundle = os.path.join(copy_dir, os.path.basename(app.source))
            copy_bundle(app.source, app.bundle)
            quarantine(app.bundle)
            app.translocated = True
            self.launch(app, round_no, "quarantined", profile)
        except Exception as error:  # noqa: BLE001 - the row is null with its reason, the run goes on
            self.record(app.name, round_no, "quarantined-window", None, note=f"error: {error}"[:300])
        finally:
            app.quit()
            app.translocated = False
            self.remove_copy(copy_dir)

    def remove_copy(self, copy_dir: str):
        """A round's copy goes at the round's end; one App Management keeps is a clone (no data) and goes with the
        run's folder, here at exit or in a later run's sweep."""
        if not make_writable_and_remove(copy_dir):
            log(f"the copy stays until a later run's sweep (App Management?): {copy_dir}")

    def main(self):
        a = self.args
        swept = sweep_copies(a.cache)
        # The step's own work folder, not --cache: a fleet worker below its disk floor prunes caches while a step
        # runs, and two RFD 0062 born-at-idle soaks lost the cmux copy between the copy and its first `open -n`
        # (cmux-ci e9b589d9 and a196b6ca: "no such file" ~75 s after bundle-size read it, updates already off).
        self.copies = run_copies(self.work, os.getpid())
        atexit.register(make_writable_and_remove, self.copies)
        if swept:
            log(f"{len(swept)} gone run(s)' copies could not be removed: {', '.join(swept)}")
        apps = dict(item.split("=", 1) for item in a.app)
        apps.setdefault("safari", "/Applications/Safari.app")
        if "rex" not in apps and os.path.isdir("/Applications/Rex.app"):
            apps["rex"] = "/Applications/Rex.app"  # Rex is a beta with no public download: the host's own copy
        names = [n for n in a.apps.split(",") if n]
        chosen = []
        for name in names:
            bundle = apps.get(name)
            if name in CLI and bundle and os.path.isfile(bundle) and os.access(bundle, os.X_OK):
                chosen.append(App(name, bundle, self.helper))
                continue
            if not bundle or not os.path.isdir(bundle):
                log(f"{name}: no bundle (--app {name}=PATH), skipped")
                self.record(name, 0, "fresh-window", None, note="no bundle on this host")
                continue
            chosen.append(App(name, bundle, self.helper))
        machine = self.xbench.Run.machine(self)
        purge = bool(chosen) and can_purge()
        self.pressure = bool(chosen) and trough_every(a.soak, a.trough_every) > 0 and memory_pressure("normal")
        meta = {"machine": machine, "cmux_ref": a.cmux_ref, "args": vars(a), "purge": purge,
                "pressure": self.pressure, "signed_in": sorted(self.signed_in),
                "apps": {app.name: {"name": LABELS.get(app.name, app.name), "bundle": app.source,
                                    "version": cli_version(app.source) if app.name in CLI
                                    else self.xbench.bundle_version(app.source),
                                    "team": self.xbench.team_id(app.source)} for app in chosen}}
        with open(os.path.join(self.out, "meta.json"), "w") as handle:
            json.dump(meta, handle, indent=1)
        if not chosen:
            # rivals.sh still runs report with this metadata and the per-app skip reasons.
            log("No requested app was available to measure.")
            sys.exit(1)
        log(f"machine {json.dumps(machine)}; purge {'yes' if purge else 'no (restart rows are null)'}")
        if not self.xbench.can_launch_apps():
            print("PERF-BENCH-NO-GUI: `open` cannot start an app here (needs a logged-in console user)", flush=True)
            sys.exit(3)
        caffeinate = subprocess.Popen(["caffeinate", "-dimsu"])
        try:
            order = list(chosen)
            for round_no in range(1, a.rounds + 1):
                order = order[1:] + order[:1] if round_no > 1 else order  # rotate each round
                for app in order:
                    log(f"{app.name} round {round_no}")
                    try:
                        self.session(app, round_no, purge)
                    except Exception as error:  # one app's failure costs its row, never the other apps' numbers
                        log(f"{app.name} round {round_no} failed: {error!r}")
                        self.record(app.name, round_no, "fresh-window", None, note=f"session failed: {error}"[:200])
                    if a.soak > 0 and (app.name, round_no) not in self.completed_soaks:
                        self.record(app.name, round_no, "soak-memory-start", None,
                                    note="no complete idle soak was recorded")
        finally:
            caffeinate.terminate()
        if a.soak > 0 and not self.completed_soaks:
            log("No requested app produced a complete idle soak.")
            return 1
        return 0


# ---------------------------------------------------------------- report


def aggregate(samples: list[dict]) -> dict:
    rows: dict[str, dict[str, dict]] = {}
    grouped: dict[tuple[str, str], list[float]] = {}
    for s in samples:
        if s.get("value") is not None and s.get("row") in UNITS:
            grouped.setdefault((s["row"], s["browser"]), []).append(s["value"])
    for (row, app), values in grouped.items():
        rows.setdefault(row, {})[app] = {"median": round(statistics.median(values), 3), "min": min(values),
                                         "max": max(values), "n": len(values)}
    return rows


def group_rows(rows: dict, prefix: str = "soak") -> list[str]:
    """The per-group row ids of the groups some app has a nonzero number in."""
    def used(group):
        return any(cell["median"] for m, _l, _u in GROUP_METRICS
                   for cell in rows.get(f"{prefix}-group-{group}-{m}", {}).values())
    return [f"{prefix}-group-{g}-{m}" for g in GROUPS if used(g) for m, _l, _u in GROUP_METRICS]


def pass_rows(rows: dict, prefix: str) -> list[str]:
    """A soak pass's row ids: every one for the signed-out soak, only the measured ones for the others."""
    ids = [f"{prefix}-{row}" for row, _l, _u, _s in SOAK_ROWS]
    optional = {f"{prefix}-{r}" for r in ("memory-growth-all", "memory-trough-growth", "memory-trough-last",
                                          "memory-pressure-drop")}
    return [i for i in ids if i in rows or (prefix == "soak" and i not in optional)]


def fmt(value, unit: str) -> str:
    if value is None:
        return "–"
    if unit == "ms":
        return f"{value:,.0f}"
    if unit == "MB":
        return f"{value:,.0f}"
    if unit == "MB/min":  # RFD 0062's long bound is 0.02 MB/min: small slopes keep three places
        return f"{value:+.3f}" if abs(value) < 1 else f"{value:+.1f}"
    if unit in ("%", "/s", "s", "KB/s"):
        return f"{value:.2f}" if value < 10 else f"{value:.1f}"
    return f"{value:g}"


def ratio(cmux_value, other) -> str:
    if cmux_value is None or other is None or other == 0 or cmux_value == 0:
        return ""
    return f" (cmux {cmux_value / other:.1f}x more)" if cmux_value >= other else f" (cmux {other / cmux_value:.1f}x less)"


def first_line(watches: list, timeout: float) -> list[str]:
    """The first window line any of the wait-window helpers prints, split; [] if none does within TIMEOUT s."""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        running = False
        for watch in watches:
            code = watch.poll()
            if code is None:
                running = True
            elif code == 0:
                return (watch.stdout.read() or "").split()
        if not running:
            return []
        time.sleep(0.005)  # bench: the helpers poll windows every 2 ms; this only collects their answer
    return []


def growth_by_process_lines(samples: list[dict], present: list[str], top: int = 8) -> list[str]:
    """Report section: per app, each group's growth split (steady processes against born or gone ones) and the
    processes that added the most MB after the settle cut."""
    lines = []
    for app in present:
        got = [s for s in samples if s.get("browser") == app and s.get("row") == "soak-growth-by-process"]
        if not got:
            continue
        last = got[-1]
        split = last.get("split") or {}
        lines += [f"## Idle growth by process: {LABELS.get(app, app)} (after the {last.get('settle_cut')} s settle cut, "
                  f"{last.get('minutes')} min)", "",
                  "| group | steady processes (MB/min) | born or gone (MB/min) | born | gone |", "|---|---:|---:|---:|---:|"]
        for group in GROUPS:
            row = split.get(group)
            if row and (row["steady"] or row["churn"] or row["born"] or row["gone"]):
                lines.append(f"| {GROUP_LABELS[group]} | {row['steady']:+.3f} | {row['churn']:+.3f} | {row['born']} | "
                             f"{row['gone']} |")
        lines += ["", "| pid | group | kind | page | first (MB) | last (MB) | added (MB) | slope (MB/min) | born / gone (s) |",
                  "|---:|---|---|---|---:|---:|---:|---:|---|"]
        for row in (last.get("pids") or [])[:top]:
            slope = row.get("growth_mb_per_min")
            when = " / ".join(str(v) if v is not None else "-" for v in (row.get("born_s"), row.get("gone_s")))
            lines.append(f"| {row['pid']} | {row['group']} | {row['kind']} | {row.get('page') or '–'} | {row['first_mb']:,.1f} | "
                         f"{row['last_mb']:,.1f} | {row['added_mb']:+,.1f} | "
                         f"{'–' if slope is None else f'{slope:+.3f}'} | {when} |")
        for row in last.get("pids") or []:
            if "nearby_cef_events" in row:
                lines.append("")
                events = row["nearby_cef_events"]
                summary = "log unavailable" if events is None else (
                    ", ".join(f"{e['event']} at {e['t']} s" for e in events) or "no matching events")
                lines.append(f"Renderer {row['pid']} first seen at {row['born_s']} s. Nearby CEF events: {summary}.")
        lines.append("")
    return lines


def report(out: str, md_path: str | None, json_path: str | None) -> int:
    path = os.path.join(out, "samples.jsonl")
    samples = [json.loads(line) for line in open(path) if line.strip()] if os.path.exists(path) else []
    meta = json.load(open(os.path.join(out, "meta.json")))
    rows = aggregate(samples)
    errors = [{k: s.get(k) for k in ("browser", "round", "row", "note")} for s in samples
              if s.get("value") is None and s.get("note")]
    result = {"date": time.strftime("%Y-%m-%d"), "machine": meta["machine"], "cmux_ref": meta.get("cmux_ref"),
              "apps": meta["apps"], "purge": meta.get("purge"), "rows": rows, "errors": errors,
              "method": "scripts/perf-bench/rivals.py", "samples": samples}
    if json_path:
        with open(json_path, "w") as handle:
            json.dump(result, handle, indent=1)
    present = [a for a in ORDER if a in meta["apps"]] + sorted(a for a in meta["apps"] if a not in ORDER)
    m = meta["machine"]
    lines = [f"# rivals, {result['date']}: cmux NEXT against agent apps and browsers", "",
             f"{m.get('chip')} ({m.get('model')}), {m.get('cores')} cores, {m.get('ram_gb')} GB, macOS {m.get('macos')} "
             f"({m.get('build')}), host {m.get('host')}. cmux ref {meta.get('cmux_ref') or '?'}. "
             f"Rounds {meta['args'].get('rounds')}, warm launches {meta['args'].get('warm')}, after-launch window "
             f"{meta['args'].get('after')} s, idle soak {meta['args'].get('soak')} s in {meta['args'].get('sample')} s "
             f"windows. Purge before the restart launch: {'yes' if meta.get('purge') else 'no (no passwordless sudo)'}.",
             "", "| App | Version | Team |", "|---|---|---|"]
    for app in present:
        info = meta["apps"][app]
        lines.append(f"| {info['name']} | {info.get('version')} | {info.get('team')} |")
    lines.append("")
    sections = [
        ("Launch to window (ms, median [min–max]; in brackets, cmux against that app)",
         ["fresh-window", "restart-window", "warm-window"]),
        ("First launch of a quarantined download (--quarantined; the first-open prompt is in the number)",
         ["quarantined-window", "quarantined-cpu", "quarantined-memory-peak"]),
        ("What a launch costs (to window + the after-launch window)",
         ["fresh-cpu", "restart-cpu", "warm-cpu", "fresh-memory-peak", "restart-memory-peak", "warm-memory-peak"]),
        ("Idle: RAM ceiling and growth, CPU, wakeups", pass_rows(rows, "soak")),
        ("Idle by process group (RFD 0062: footprint at the soak's end, CPU and wakeups mean over the soak)",
         group_rows(rows)),
        ("Signed in: launch and idle (--signed-in)", [r for r in ("signed-in-window", "signed-in-cpu",
                                                               "signed-in-memory-peak") if r in rows]
         + pass_rows(rows, "signed-in-soak") + group_rows(rows, "signed-in-soak")),
        (f"Background tabs: {meta['args'].get('tabs') or 0} local idle pages, idle (--tabs)",
         [r for r in ("tabs-window", "tabs-cpu", "tabs-memory-peak") if r in rows]
         + pass_rows(rows, "tabs-soak") + group_rows(rows, "tabs-soak")),
        ("On disk", ["bundle-size", "signed-items"]),
    ]
    labels = {row: (label, unit) for row, label, unit, _summary in ROWS}
    for title, ids in sections:
        if not ids:
            continue
        lines += [f"## {title}", "", "| Row | " + " | ".join(LABELS.get(a, a) for a in present) + " |",
                  "|---|" + "---:|" * len(present)]
        for row in ids:
            label, unit = labels[row]
            per = rows.get(row, {})
            cmux_value = (per.get("cmux") or {}).get("median")
            cells = []
            for app in present:
                cell = per.get(app)
                if not cell:
                    cells.append("–")
                    continue
                spread = f" [{fmt(cell['min'], unit)}–{fmt(cell['max'], unit)}]" if cell["n"] > 1 else ""
                rel = "" if app == "cmux" or UNITS.get(row) == "MB/min" else ratio(cmux_value, cell["median"])
                cells.append(fmt(cell["median"], unit) + spread + rel)
            lines.append(f"| {label} ({unit}) | " + " | ".join(cells) + " |")
        lines.append("")
    if "safari" in meta["apps"] and rows.get("soak-processes", {}).get("safari"):
        webkit = [p for s in samples if s.get("browser") == "safari" and s.get("row") == "soak-detail"
                  for p in s.get("pids") or [] if str(p.get("kind", "")).startswith("webkit-")]
        lines += ["Safari's WebKit XPC processes (WebContent, GPU, Networking) counted: " +
                  (f"{len(webkit)} in the soak's last window." if webkit else
                   "NONE FOUND: Safari's rows miss its web content (responsibility lookup failed)."), ""]
    if errors:
        lines += ["## Not measured", ""]
        seen = set()
        for e in errors:
            key = (e["browser"], e["row"], e["note"])
            if key not in seen:
                seen.add(key)
                lines.append(f"- {LABELS.get(e['browser'], e['browser'])} {e['row']}: {e['note']}")
        lines.append("")
    lines += growth_by_process_lines(samples, present)
    lines += ["Method: scripts/perf-bench/rivals.py (docstring). Every app is signed out (its first screen) outside the Signed in rows.", ""]
    import growth_bounds
    lines += growth_bounds.lines(rows, "cmux", meta["args"].get("soak"))
    text = "\n".join(lines)
    if md_path:
        with open(md_path, "w") as handle:
            handle.write(text)
    print(text, flush=True)
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    run = sub.add_parser("run")
    run.add_argument("--out", required=True)
    run.add_argument("--work", default="/private/tmp/rivals")
    # The account's own home, not the step's $HOME (fetch_browsers.py: a launched copy cannot be deleted).
    run.add_argument("--cache", default=os.path.join(pwd.getpwuid(os.getuid()).pw_dir, "Library/Caches/cmux-perf-bench"))
    run.add_argument("--app", action="append", default=[], help="NAME=BUNDLE")
    run.add_argument("--apps", default=",".join(ORDER), help="the apps to measure, in order")
    run.add_argument("--rounds", type=int, default=1)
    run.add_argument("--warm", type=int, default=3, help="warm relaunches per round (the last one soaks)")
    run.add_argument("--after", type=float, default=20, help="seconds sampled after each launch's window")
    run.add_argument("--soak", type=float, default=300, help="idle soak seconds after the last warm launch")
    run.add_argument("--sample", type=float, default=10, help="soak window seconds")
    run.add_argument("--settle-cut", type=float, default=90,
                     help="seconds of the soak's start left out of the growth slope (launch work settling)")
    run.add_argument("--trough-every", type=float, default=None,
                     help="trough reading period, s (default: none under a 30 min soak, else soak/12)")
    run.add_argument("--signed-in", action="append", default=[], metavar="NAME=DIR",
                     help="a signed-in profile folder for NAME (home/, data/): one more launch and soak from it")
    run.add_argument("--tabs", type=int, default=0, help="browsers: one more launch with N background tabs and soak")
    run.add_argument("--max-load", type=float, default=4)
    run.add_argument("--quiet-wait", type=float, default=120)
    run.add_argument("--cmux-ref", default=None)
    run.add_argument("--quarantined", action="store_true",
                     help="also a first launch of a quarantined copy (needs a Mac that approves the first-open prompt)")
    rep = sub.add_parser("report")
    rep.add_argument("--out", required=True)
    rep.add_argument("--md")
    rep.add_argument("--json")
    args = parser.parse_args()
    if args.command == "run":
        if platform.system() != "Darwin":
            raise SystemExit("rivals.py run: macOS only")
        return Run(args).main()
    return report(args.out, args.md, args.json)


if __name__ == "__main__":
    sys.exit(main())
