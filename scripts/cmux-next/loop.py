#!/usr/bin/env python3
"""loop: a warm build slot on a fleet Mac. Push a lane's change, see it running in under a minute.

Leo (2026-12-07): "how are your iteration loops with the debug build? theoretically that can be
incrementally built on that single mac right? then you just get like <1min feedback loops?"

A slot is one checkout on a fleet Mac, with its own warm DerivedData (the live code build,
scripts/live-code/build.sh), its own cargo target, and one side instance of that build
(scripts/cmux-next/side-instance.sh) running in the slot user's GUI session. `loop push` sends a
commit (or the working tree) there and takes the cheapest rung that covers the change:

  swift-live  only edits inside existing CmuxNext Swift files: patch.py compiles them against the
              running build and the app repoints them (seconds, no relaunch)
  rust-swap   only cmux-tui/ Rust: incremental cargo build, the side instance's daemon swapped
              (rust-live.py's Swapper; terminals kept)
  web-live    only webviews/src/ edits: the slot's webviews dev server (web-overlay.sh server, which the
              side instance's web-dev.json points at) serves the new tree and React Fast Refresh shows it;
              no build, no relaunch
  rebuild     anything else: incremental live code build, the side instance remade from it and
              relaunched (its data and sessions are kept: same name, same bundle id)
  none        docs, tests or nothing changed

Leo (2026-12-08): "theoretically we should be able to just supply existing dev builds and have those dev builds
every now and then keep up to date and/or be manually refreshable to latest-ish and just hand those out and be
iterated on across the fleet". A slot is a leasable DEV build: `lease` hands a free one to a lane at its branch,
`push --lease` iterates on it, `release` (or a lapsed TTL, seen by the 10-minute keep-warm: no per-lease timer)
gives it back and moves it to latest-ish feat-cmux-next.

Verbs (stable; the dev-build router calls them):

  loop setup HOST [--slot NAME] [--branch B] [--cores N] [--ram-gb N] [--placement parked|shown]
        make or repair a slot on HOST (idempotent: each step is skipped when already done)
  loop push [BRANCH | --diff] [--host HOST | --slot HOST/NAME] [--rebuild] [--json]
        BRANCH: that branch's tip (local ref, else fetched from origin on the slot);
        no BRANCH: HEAD, plus uncommitted and untracked files when the tree is dirty (--diff forces that)
  loop status [HOST...] [--json]      every slot: branch, sha, built sha, busy/free, last timing, health
  loop pick [--branch B] [--json]     the slot `push` would use (free first, then same branch, then load)
  loop health [--host HOST | --slot HOST/NAME] [--json]
  loop release [--slot HOST/NAME]     clear a busy mark a killed push left
  loop lease [--host H] [--slot S] (--branch B | --pr N | --sha X) --holder NAME --ttl SECONDS [--release] [--json]
        take a free slot (exit 4: none free), move it to that commit by the cheapest rung, make sure its side
        instance runs, prove it with a window shot; prints {host, slot, side, lease, rung, total_s,
        first_pixel_s, edit, view}. --release also opens the commit's Release app beside it (`cmux app try`)
  loop renew --lease ID [--ttl SECONDS]      push the lease's expiry out (default: its own TTL again)
  loop release --lease ID                    free the slot; it moves back to feat-cmux-next in the background
  loop refresh [--host H] [--slot S] [--exact-tip] [--json]
        move an unleased slot to latest-ish feat-cmux-next now (the newest commit whose cmux-tui is published,
        nightly's rule; --exact-tip: the tip itself, its daemons built here when unpublished); exit 5 when leased
  loop shot [--host H] [--slot S] --out FILE   a PNG of the slot's side instance window, copied here
  loop history (--slot HOST/NAME | --lease ID) [--json]
        the builds the slot's side instance ran, newest first (side-instance.sh history: each rebuild keeps the
        one it replaces, the newest 5)
  loop rollback (--slot HOST/NAME | --lease ID) [--to N|COMMIT] [--holder NAME] [--json]
        put an earlier build back in seconds (default the one before; two renames and a relaunch, same data and
        sign-in); run it again to go back. The next push first puts the slot's own build back, then takes its rung
  loop clone (--slot HOST/NAME | --lease ID) NEW [--launch] [--json]
        fork the slot's side instance with its data (APFS clone) as side instance NEW on that Mac, its own bundle
        id, socket and data from then on (side-instance.sh clone); the slot keeps going
  Leo (2026-12-10): "you can roll back and clone and whatever the thing really quickly. we want it to feel as
  ergonomic as an electron app".

A push to a leased slot needs that lease (--lease ID) or its holder (--holder NAME); exit 5 otherwise.

Hosts come from --host, else LOOP_HOSTS (comma separated), else ~/.config/cmux-loop/hosts (one per
line), else cmux35. A slot never holds a whole Mac (RFD 0106): xcodebuild and cargo are capped at the slot's
--cores (default 6), so the Mac keeps serving fleet work. A person's push or lease runs at normal priority inside
that cap; keep-warm (LOOP_BACKGROUND=1) runs under `nice` only, never `taskpolicy -b` (the efficiency cores).
A PR (lease --pr N, or a push of pull/N/head) builds merged onto the slot's feat-cmux-next base when it merges
cleanly, so the slot compiles the PR's own change, not every commit between the PR's base and the tip
(LOOP_PR_ONTO_BASE=0: the bare head).

`--json` prints one object; push's is
  {"slot", "host", "sha", "rung", "ok", "phases": {name: seconds}, "total_s", "health", "error",
   "edit_to_running_s", "edit_to_running_target_s", "edit_to_running_target_met",
   "receipt_schema", "harness", "owner"}
"""

from __future__ import annotations

import argparse
import base64
import errno
import fcntl
import hashlib
import json
import math
import os
import re
import shlex
import platform
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

SCRIPT = Path(__file__).resolve()

# The dev-build measurement is part of the loop's JSON contract. Existing `total_s` and phase fields
# remain unchanged for older callers.
DEV_BUILD_RECEIPT_SCHEMA = "cmux-next.dev-build/v1"
DEV_BUILD_RECEIPT_HARNESS = "cmux-next-loop"
DEV_BUILD_RECEIPT_OWNER = "Prism"
DEV_BUILD_TARGET_S = 300.0


def annotate_dev_build_receipt(out: dict) -> dict:
    """Add stable edit-to-running fields to a completed loop result."""
    out["receipt_schema"] = DEV_BUILD_RECEIPT_SCHEMA
    out["harness"] = DEV_BUILD_RECEIPT_HARNESS
    out["owner"] = DEV_BUILD_RECEIPT_OWNER
    total = out.get("total_s")
    if isinstance(total, (int, float)) and not isinstance(total, bool):
        out["edit_to_running_s"] = total
        out["edit_to_running_target_s"] = DEV_BUILD_TARGET_S
        out["edit_to_running_target_met"] = bool(out.get("ok")) and total <= DEV_BUILD_TARGET_S
    return out

# A slot Mac's own sizing: `loop setup --size lean` writes these into HOST_ENV on the slot Mac, and every loop run there
# (ssh calls and the keep-warm launchd agent alike) reads them before the disk bounds below are set; an explicit
# environment variable still wins. A lean slot is for a Mac with a small disk: it shares the fleet mirror's objects,
# caps the CAS and cargo target small, keeps no DerivedData snapshot, and lets keep-warm build down to a 20 GiB floor.
# It is set up on the live code seat (the one a Swift edit switches a Debug slot to) and drops the other seat at once:
# a lean slot's first edit built a second 15 GB DerivedData beside setup's and took a 228 GB Mac from 23 to 9 GB free.
HOST_ENV = Path.home() / ".config/cmux-loop/env"
# A lean slot's cargo profile (`try`) is 9-14 GiB at its smallest real build: a 6 GiB profile cap dropped 12-13 GiB at
# every keep-warm pass and push ("cargo try over 6 GiB: 391 least recently written entries"), so each next build was
# a cold cargo of 400-915 s (a lean Mac's slot-a history, 2026-12-12). The profile regrows to that size during every
# build anyway, so the cap only decides whether the next build starts warm.
SIZES = {
    "full": {},
    "lean": {"LOOP_DISK_FLOOR_GB": "40", "LOOP_CAS_CAP_GB": "6", "LOOP_CARGO_CAP_GB": "24", "LOOP_PROFILE_CAP_GB": "16",
             "LOOP_DERIVED_SNAPSHOT_CAP_GB": "0", "LOOP_CLONE": "shared", "LOOP_INACTIVE_DERIVED_KEEP_H": "0"},
}


def read_host_env(path: Path = HOST_ENV) -> dict[str, str]:
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except OSError:
        return {}
    out = {}
    for line in lines:
        key, sep, value = line.partition("=")
        if sep and key.strip().startswith("LOOP_"):
            out[key.strip()] = value.strip()
    return out


def write_host_env(size: str, path: Path = HOST_ENV) -> None:
    """Record SIZE's knobs for every later loop run on this Mac (none for full: the file goes)."""
    knobs = SIZES[size]
    if not knobs:
        path.unlink(missing_ok=True)
        return
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(f"# loop setup --size {size}\n" + "".join(f"{k}={v}\n" for k, v in sorted(knobs.items())),
                    encoding="utf-8")


for _key, _value in read_host_env().items():
    os.environ.setdefault(_key, _value)

REMOTE_SCRIPT = "~/.cache/cmux-loop/loop.py"
# The fleet toolchain store holds the node and bun the webviews build needs; launchd and ssh shells lack it, so a
# slot build failed "the webviews app build needs node 22.18 or newer on PATH (found: none)" (2026-12-08).
TOOLCHAIN_BIN = "/Users/Shared/cmux-toolchain-store/tools/bin"
UNREACHABLE = 255  # ssh could not reach the slot Mac (ssh's own exit code)
DEFAULT_HOSTS = ["cmux35"]
FLEET_MIRROR = "/Users/Shared/cmux-build-fleet/git/cmux.git"
FLEET_SUBMODULES = "/Users/Shared/cmux-build-fleet/git/submodules"
ORIGIN = "https://github.com/manaflow-ai/cmux.git"
SSH_OPTS = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "ControlMaster=auto",
            "-o", "ControlPath=~/.ssh/cm-loop-%C", "-o", "ControlPersist=120"]
# Paths whose changes never reach the running app.
# Paths no slot build reads. Leo, 2026-12-11: "for the dev loop still needs to go faster, changes need to reflect in
# <5min". Of a day's agent pushes that took the full rebuild rung, most carried webviews' tests and benches, ci/ config
# or the iOS packages beside their real edit; none of those is in the macOS app, so each turned a seconds-long live
# patch into a 400-2000 s rebuild.
INERT_PREFIXES = ("docs/", "tests/", "tests_v2/", ".github/", "scripts/measure/", "web/", "webviews/test/",
                  "webviews/bench/", "ci/", "Packages/iOS/")
INERT_SUFFIXES = (".md",)
INERT_FILES = (".gitignore",)
# A change to any of these needs a clean build, never a slot's incremental one (exit 3; tools/warm-slot's rule).
# The CEF shim (CEFShim/) is built and embedded only by a full build (embed-cef.sh): an incremental reload relinks the
# app and keeps the shim it already embedded, so a slot at a shim change ran the old shim, the change unseen (2026-12-12:
# a lease at a PR whose fix was in the shim embedded the shim of the main build before it).
CLEAN_BUILD = ("Package.swift", "Package.resolved", "*.xcodeproj/*", "project.yml", "*.xcconfig", "*.entitlements",
               "Info.plist", "Packages/macOS/CmuxNext/CEFShim/*")
EXIT_CLEAN = 3
EXIT_NONE_FREE = 4
EXIT_LEASED = 5
# The slot's lock is held (Busy): its JSON names who holds it, what it is doing and since when.
EXIT_BUSY = 6
# The Mac is under glaeda's host reservation marker: a build no one waits on (keep-warm, prebuild) is refused.
EXIT_RESERVED = 7
# A push by the lease's own holder waits this long for that lease's setup or an earlier push to let go of the slot.
HOLDER_WAIT_S = 1800
MODES = {"swift-live": "live", "swift-web-live": "live", "rust-swap": "live", "web-live": "live", "rebuild": "incremental", "none": "live"}
# webviews/ files the dev server hot reloads; package and build config need its restart, so they rebuild.
WEB_LIVE_PREFIX = "webviews/src/"
KEEP_WARM_OWNER = "keep-warm"
# Prebuild (Leo, 2026-12-11: "some on always building like always building the app preemptively"): a build no one
# waits on yet, a PR head likely to be leased next or the tip on an always-on slot. Like keep-warm it yields at once to
# a lease or a person's push (preempt_keep_warm), but it is not gated on an idle Mac. Owner "prebuild" or
# "prebuild <what>".
PREBUILD_OWNER = "prebuild"
# An always-on slot (host env LOOP_ALWAYS_ON=1, `warm-slot` sets it on the always-on rows): keep-warm builds the
# exact feat-cmux-next tip every tick, with no idle gate and no gap; a prebuilt PR head stays PREBUILD_HOLD_S for its
# lease before the slot goes back to the tip.
PREBUILD_HOLD_S = int(os.environ.get("LOOP_PREBUILD_HOLD_S", "3600"))

# Keep probing a changing tip, but when every speculative compiler run fails, leave the slot and host available
# for demanded work. A new commit alone is no evidence the host recovered. This never gates a requested build.
KEEP_WARM_FAILURE_THRESHOLD = 3
KEEP_WARM_FAILURE_COOLDOWN_S = 1800
KEEP_WARM_FAILURE_MAX_COOLDOWN_S = 3600


def yields(owner) -> bool:
    """A build no one waits on (keep-warm, prebuild): a lease or a person's push stops it and takes the slot."""
    owner = str(owner or "")
    return owner == KEEP_WARM_OWNER or owner == PREBUILD_OWNER or owner.startswith(PREBUILD_OWNER + " ")


def always_on() -> bool:
    return os.environ.get("LOOP_ALWAYS_ON") == "1"
BASE_BRANCH = "feat-cmux-next"
START_BELOW_RATIO = 0.5
# keep-warm runs only on an idle Mac and at most once per this many seconds per slot (LOOP_KEEP_WARM_GAP_S). Leo,
# 2026-12-10: "have the ordering a bit better so the numbers aren't as arbitarry": keep-warm is the lowest class, after
# NIGHTLY, a person's DEV build, GUI looks and prebuilds, so it takes only what nobody else is using, and a tip that
# moves every few minutes no longer keeps a slot rebuilding all day (a lease builds only its own diff either way).
# 600 s, not 3600 (2026-12-11): an hour's gap left an idle slot about 20 feat-cmux-next commits behind, and a lane
# branched from the tip then rebuilt all of them on its first push (aws-m4pro-8:b: 304 files, cargo 1161 s, 1306 s
# in all, for a one-line Swift edit). keep-warm's tick is 600 s, so an idle slot now follows the tip every tick.
KEEP_WARM_GAP_S = int(os.environ.get("LOOP_KEEP_WARM_GAP_S", "600"))
# What keep-warm moves an idle slot to: the exact tip (default), or latest-ish (the newest commit with published
# daemons, which lags the tip by 20 or more commits). Daemons are reused by cmux-tui tree hash, so following the tip
# runs cargo only when the tip's Rust moved. A slot set up with --track latest-ish keeps it only with
# LOOP_KEEP_WARM_TRACK=latest-ish: setup wrote latest-ish as the default, not as a choice.
KEEP_WARM_TRACK = os.environ.get("LOOP_KEEP_WARM_TRACK", "tip")
# A slot more than this many commits behind the feat-cmux-next tip builds the tip now, on a busy Mac and inside the
# gap: its build is niced and capped at the slot's cores, so CI on the Mac keeps the rest. Leo, 2026-12-14: "<1min dev
# build changes!!!! all warm everywhere!!! all self-cleaning everywhere!!!". The same day a one-line edit on a
# warm Mac slot rebuilt 91 files (edit to running 802 s): its keep-warm had skipped ticks as "host busy" and
# each of its tip builds took 150-1650 s, so the slot sat whole builds behind the tip it was asked to follow.
KEEP_WARM_STALE_COMMITS = int(os.environ.get("LOOP_KEEP_WARM_STALE_COMMITS", "2"))
# After a tip build, a tip that moved during it is built again at once (at most this many builds a tick), instead of
# waiting up to a whole 600 s tick with the slot behind.
# A DEV build is served from a slot at most this many commits from its commit (WARM_SERVE_NEAR_COMMITS). keep-warm
# builds the tip again after a build only when the slot is past it: inside it the slot is usable and a lease builds
# the few commits that landed meanwhile. 2026-12-16: tip builds took 9-20 min, the tip moved 3, 8, 14, 16 commits
# meanwhile, and each rebuild kept the slot busy and out of use. Leo, 2026-12-16: "these should all be warm and <1min!".
CLAIM_NEAR_COMMITS = int(os.environ.get("WARM_SERVE_NEAR_COMMITS", "10"))
KEEP_WARM_ROUNDS = int(os.environ.get("LOOP_KEEP_WARM_ROUNDS", "3"))


def log(msg: str) -> None:
    print(f"loop {time.strftime('%H:%M:%S')} {msg}", file=sys.stderr, flush=True)


# glaeda's host reservation marker (glaeda-reservation/v1): `glaeda-mini-fleet reserve`, or the build fleet worker
# for a fleet lease, writes it when a person holds the whole Mac. The controller claims nothing there and glaeda's
# runner gate admits no GitHub job; a build no one waits on (keep-warm, prebuild) starts nothing there either.
# 2026-12-11: a prebuild started cargo and an xcodebuild on a reserved fleet Mac whose timing runs needed a quiet
# host. A lease and a person's push are not gated: someone waits on those. The rules are build-fleet
# internal/reservation's (Read): a missing or expired marker holds nothing, and one it cannot trust holds the Mac,
# so a typo never frees a held host.
RESERVATION = Path(os.environ.get("LOOP_RESERVATION_FILE", "/Users/Shared/cmux-build-fleet/reservation.json"))
RESERVATION_SCHEMA = "glaeda-reservation/v1"
RESERVATION_MAX_BYTES = 64 << 10


def reservation() -> dict | None:
    """The marker as build-fleet's reader sees it: None (no marker, or expired), {"state": "reserved", owner,
    purpose, since, until}, or {"state": "invalid", "error"}."""
    def invalid(why: str) -> dict:
        return {"state": "invalid", "error": why}

    try:
        fd = os.open(RESERVATION, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except FileNotFoundError:
        return None
    except OSError as e:
        return invalid("marker is not a regular file" if e.errno == errno.ELOOP else str(e))
    try:
        with os.fdopen(fd, "rb") as fh:
            if not stat.S_ISREG(os.fstat(fh.fileno()).st_mode):
                return invalid("marker is not a regular file")
            body = fh.read(RESERVATION_MAX_BYTES + 1)
    except OSError as e:
        return invalid(str(e))
    if len(body) > RESERVATION_MAX_BYTES:
        return invalid("marker too large")
    try:
        doc = json.loads(body)
    except ValueError:
        return invalid("marker is not valid JSON")
    if not isinstance(doc, dict) or doc.get("schema") != RESERVATION_SCHEMA:
        return invalid(f"unsupported schema {str(doc.get('schema') if isinstance(doc, dict) else None)[:256]!r}")
    for k in ("owner", "purpose"):
        if not isinstance(doc.get(k, ""), (str, type(None))):
            return invalid(f"{k} is not a string")
    epoch = {k: doc.get(k) for k in ("since", "until")}
    for k, v in epoch.items():
        # Go's reader takes 1 to 12 digits; a larger until would also overflow time.localtime below.
        if type(v) is not int or not 0 <= v <= 999_999_999_999:
            return invalid(f"{k} is not integer epoch seconds")
    if time.time() >= epoch["until"]:
        return None
    return {"state": "reserved", "owner": (doc.get("owner") or "")[:256],
            "purpose": (doc.get("purpose") or "")[:256], **epoch}


def reservation_hold(holder: str | None = None) -> str | None:
    """Why a build no one waits on may not start on this Mac, or None. An active marker of `holder` (the slot's own
    lease holder) does not hold its own slot."""
    r = reservation()
    if r is None:
        return None
    if r["state"] != "reserved":
        return f"host reservation marker invalid ({r['error']}); a background build waits until it is fixed"
    if holder and r["owner"] == holder:
        return None
    until = time.strftime("%Y-%m-%d %H:%M %Z", time.localtime(r["until"]))
    return f"host reserved by {r['owner']} until {until} ({r['purpose']}); background builds wait for its end"


FAILURE_CHARS = 2000
SWIFT_DIAGNOSTIC = re.compile(r"\.swift:[0-9]+:[0-9]+: error:")


def failure_text(text: str, limit: int = FAILURE_CHARS) -> str:
    """A failure's text cut to `limit` chars that still names its cause: the first line (which command, which exit
    code), the first compiler error with the lines under it, then as much of the tail as fits. A plain [-N:] slice
    kept only the tail, so a failed cargo build's error read as a page of warnings with neither exit code nor error."""
    text = text or ""
    if len(text) <= limit:
        return text
    lines = text.splitlines()
    head = [lines[0][:limit // 4]]
    first = next((i for i, line in enumerate(lines) if i and
                  (re.search(r"(^|\s)error(\[E\d+\])?:", line) or SWIFT_DIAGNOSTIC.search(line))), None)
    if first is not None:
        diagnostic = lines[first]
        if swift := SWIFT_DIAGNOSTIC.search(diagnostic):
            # Long checkout paths must leave room for the location and error, not just the directory.
            diagnostic = diagnostic[max(0, swift.start() - 40):]
        head += ["...", diagnostic[:200]] + [line[:200] for line in lines[first + 1:first + 12]]
    head_s = "\n".join(head)[:limit // 2]
    room = limit - len(head_s) - 5
    return f"{head_s}\n...\n{text[-room:]}"


def process_exit(code: int) -> str:
    # Popen reports a direct signal as a negative return code. Keep the signal explicit
    # even when the killed compiler left no diagnostic.
    return f"exited {code}" + (f" (signal {-code})" if code < 0 else "")


def app_build_error(prefix: str, res: subprocess.CompletedProcess, output: str | None = None) -> RuntimeError:
    detail = process_exit(res.returncode) if res.returncode else "no built app reported"
    # Bound once, including the stable category prefix: taking the last N lines first
    # discards early compiler errors before the slot history can retain them.
    if output is None:
        output = f"{res.stderr or ''}\n{res.stdout or ''}"
    return RuntimeError(failure_text(f"{prefix}: {detail}\n{output}"))


def run(argv, check=True, capture=True, env=None, cwd=None, timeout=None) -> subprocess.CompletedProcess:
    res = subprocess.run(argv, capture_output=capture, text=True, env=env, cwd=cwd, timeout=timeout)
    if check and res.returncode != 0:
        tail = failure_text((res.stderr or "") + (res.stdout or ""), 3000) if capture else ""
        raise RuntimeError(f"{' '.join(map(str, argv[:6]))} exited {res.returncode}: {tail}")
    return res


# ============================================================ client side (an agent's machine)


def hosts_from(args_hosts: list[str] | None) -> list[str]:
    if args_hosts:
        return args_hosts
    if os.environ.get("LOOP_HOSTS"):
        return [h for h in os.environ["LOOP_HOSTS"].split(",") if h]
    return list(dict.fromkeys(DEFAULT_HOSTS + known_hosts()))


def known_hosts() -> list[str]:
    """Hosts this machine set a slot up on (`loop setup` records each)."""
    cfg = Path.home() / ".config/cmux-loop/hosts"
    if not cfg.is_file():
        return []
    return [line.strip() for line in cfg.read_text().splitlines() if line.strip() and not line.startswith("#")]


def remember_host(host: str) -> None:
    if host in known_hosts():
        return
    cfg = Path.home() / ".config/cmux-loop/hosts"
    cfg.parent.mkdir(parents=True, exist_ok=True)
    with cfg.open("a") as fh:
        fh.write(host + "\n")


def streamed(argv: list[str], stdin: str | None, timeout, check: bool) -> subprocess.CompletedProcess:
    """Run `argv` with its stderr shown live (the slot's progress) and kept, its last 200 lines, for the caller to
    read the answer from (a refusal's JSON, or why it ended)."""
    import collections
    import threading

    kept: collections.deque[str] = collections.deque(maxlen=200)
    proc = subprocess.Popen(argv, text=True, stdin=subprocess.PIPE if stdin is not None else None,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE)

    def pump():
        for line in proc.stderr:
            sys.stderr.write(line)
            sys.stderr.flush()
            kept.append(line)

    reader = threading.Thread(target=pump, daemon=True)
    reader.start()
    fired: list[bool] = []

    def expire():
        fired.append(True)
        proc.kill()

    timer = threading.Timer(timeout, expire) if timeout else None
    if timer:
        timer.start()
    try:
        if stdin is not None:
            proc.stdin.write(stdin)
            proc.stdin.close()
        out = proc.stdout.read()
        proc.wait()
    finally:
        if timer:
            timer.cancel()
    reader.join(timeout=5)
    for pipe in (proc.stdout, proc.stderr, proc.stdin):
        if pipe:
            pipe.close()
    if fired:
        raise subprocess.TimeoutExpired(argv, timeout, out, "".join(kept))
    res = subprocess.CompletedProcess(argv, proc.returncode, out, "".join(kept))
    if check and res.returncode != 0:
        raise subprocess.CalledProcessError(res.returncode, argv, res.stdout, res.stderr)
    return res


MISSING_REMOTE_SCRIPT = 86
MISSING_REMOTE_SENTINEL = "__CMUX_LOOP_MISSING_SCRIPT__"
_SCRIPT_DIGEST_CACHE: tuple[Path, int, int, str] | None = None


def script_digest() -> str:
    """Short SHA-256 of SCRIPT, cached by (path, mtime_ns, size) so fan-outs do not re-hash 250 KB per host."""
    global _SCRIPT_DIGEST_CACHE
    st = SCRIPT.stat()
    if _SCRIPT_DIGEST_CACHE and _SCRIPT_DIGEST_CACHE[:3] == (SCRIPT, st.st_mtime_ns, st.st_size):
        return _SCRIPT_DIGEST_CACHE[3]
    digest = hashlib.sha256(SCRIPT.read_bytes()).hexdigest()[:16]
    _SCRIPT_DIGEST_CACHE = (SCRIPT, st.st_mtime_ns, st.st_size, digest)
    return digest


def _install_remote_script(host: str, target: str, check: bool):
    install = (f"mkdir -p ~/.cache/cmux-loop && if [ ! -s {target} ]; then cat > {target}.$$.tmp && "
               f"mv -f {target}.$$.tmp {target}; else cat >/dev/null; fi")
    with SCRIPT.open("rb") as fh:
        try:
            got = subprocess.run(["ssh", *SSH_OPTS, host, install], stdin=fh, capture_output=True, timeout=60)
        except subprocess.TimeoutExpired:
            got = subprocess.CompletedProcess(["ssh", host], 255, b"", f"ssh {host}: no answer in 60 s".encode())
    if got.returncode != 0:
        # One unreachable slot Mac took the whole pool down: `status` and `lease` died on its CalledProcessError, so
        # every slot read "unreachable" from an agent Mac while the other slot answered (2026-12-09). Unless the caller asked to
        # raise, hand back the failure (exit 255, ssh's own) and let the caller go on to the next host.
        if check:
            raise subprocess.CalledProcessError(got.returncode, got.args, got.stdout, got.stderr)
        why = (got.stderr or b"").decode(errors="replace").strip() or f"ssh {host} exit {got.returncode}"
        return subprocess.CompletedProcess(got.args, UNREACHABLE, "", why)
    return None


def remote(host: str, op: list[str], stdin: str | None = None, check=True, stream=False, timeout=None):
    """Run this file's remote verb on HOST in a single SSH call when HOST already caches this exact file.

    Only uploads SCRIPT on a cache miss (exit 86), eliminating one SSH invocation and a ~250 KB stdin upload
    from every steady-state status, push, lease, shot, side, renew, release, and health RPC.
    """
    digest = script_digest()
    target = f"~/.cache/cmux-loop/loop-{digest}.py"
    # The slot-side knobs travel with the call: LOOP_CARGO_PROFILE, LOOP_PRIORITY, LOOP_CAS, LOOP_BACKGROUND.
    knobs = " ".join(f"{k}={shlex.quote(v)}" for k, v in sorted(os.environ.items())
                     if k in ("LOOP_CARGO_PROFILE", "LOOP_PRIORITY", "LOOP_CAS", "LOOP_BACKGROUND", "LOOP_CAS_ROOT"))
    run_cmd = (f"PATH=$HOME/.local/bin:{TOOLCHAIN_BIN}:/opt/homebrew/bin:$PATH {knobs} exec python3 {target} remote "
               + " ".join(map(shlex.quote, op)))
    # Emit a stdout sentinel before exit 86 and test -s (non-empty): hosts whose SSH shell
    # zeroes exit codes (e.g. hosts whose SSH shell swallows non-zero exit codes) return rc=0 on `exit 86`, which skipped upload and
    # surfaced as `unreachable (exit 0)`; -s also self-heals 0-byte truncated uploads.
    fast_cmd = f"if [ ! -s {target} ]; then printf '%s\\n' {MISSING_REMOTE_SENTINEL}; exit {MISSING_REMOTE_SCRIPT}; fi; {run_cmd}"

    def invoke(cmd: str, raise_on_err: bool):
        argv = ["ssh", *SSH_OPTS, host, cmd]
        try:
            if stream:
                return streamed(argv, stdin, timeout, raise_on_err)
            return subprocess.run(argv, text=True, input=stdin, capture_output=True,
                                  check=raise_on_err, timeout=timeout)
        except subprocess.TimeoutExpired:
            if raise_on_err:
                raise
            return subprocess.CompletedProcess(["ssh", host], UNREACHABLE, "", f"ssh {host}: no answer in {timeout} s")

    res = invoke(fast_cmd, False)
    if res.returncode == MISSING_REMOTE_SCRIPT or (res.stdout or "").strip() == MISSING_REMOTE_SENTINEL:
        err = _install_remote_script(host, target, check)
        if err is not None:
            return err
        return invoke(run_cmd, check)
    if res.returncode != 0:
        if check:
            raise subprocess.CalledProcessError(res.returncode, res.args, res.stdout, res.stderr)
        if res.returncode == UNREACHABLE and not (res.stderr or "").strip():
            return subprocess.CompletedProcess(res.args, UNREACHABLE, "", f"ssh {host} exit {res.returncode}")
    return res


NO_ROUTE = re.compile(r"connect to host \S+ port \d+: (Operation timed out|No route to host|Connection refused)"
                      r"|Could not resolve hostname|no answer in \d+ s")


def unreachable_text(host: str, why: str) -> str | None:
    """The refusal for a slot Mac this machine has no ssh route to, or None when WHY is some other failure. 2026-12-10:
    a verify helper's `loop push` from the fleet CI Mac it drove read only "Operation timed out" after the connect
    timeout; fleet CI Macs reach no other Mac's ssh port, by network policy, so no retry helps."""
    line = next((ln for ln in (why or "").splitlines() if NO_ROUTE.search(ln)), None)
    if not line:
        return None
    import socket
    here = socket.gethostname().split(".")[0]
    return (f"loop: {here} has no ssh route to {host} ({line.strip()[:160]}). Fleet CI Macs reach "
            f"no other Mac's ssh port by network policy, so a slot is driven from an agent machine. Next: push "
            f"the branch to GitHub, then on the agent machine run `warm-slot push BRANCH` (or `loop push --branch BRANCH "
            f"--slot {host}/SLOT`): the slot fetches it itself. Override: none here; the network policy decides.")


def last_json(text: str | None) -> dict | None:
    """The last line of `text` that is a JSON object, if any."""
    for line in reversed((text or "").strip().splitlines()):
        line = line.strip()
        if line.startswith("{"):
            try:
                got = json.loads(line)
            except ValueError:
                continue
            if isinstance(got, dict):
                return got
    return None


def apply_result(res) -> dict:
    """A remote apply's answer: its last JSON line on stdout, else on stderr, else its real exit code and the end of
    its stderr (2026-12-09: a refusal printed on stderr read only "remote apply exited 0")."""
    got = last_json(res.stdout) or last_json(res.stderr)
    if got is not None:
        if not got.get("ok") and res.returncode not in (0, None):
            got.setdefault("exit", res.returncode)
        return got
    tail = (res.stderr or "").strip()[-600:]
    return {"ok": False, "error": f"remote apply exited {res.returncode} with no answer"
                                  + (f": {tail}" if tail else " and no output"),
            "exit": res.returncode, "phases": {}}


def remote_json(host: str, op: list[str], timeout=60):
    try:
        res = remote(host, op + ["--json"], check=False, timeout=timeout)
    except subprocess.TimeoutExpired:
        return {"host": host, "error": f"no answer in {timeout} s"}
    try:
        return json.loads(res.stdout)
    except ValueError:
        return {"host": host, "error": (res.stderr or res.stdout or "").strip()[-500:] or f"exit {res.returncode}"}


def all_slots(hosts: list[str]) -> list[dict]:
    """Every host asked at once: one slow or unreachable host costs its own 30 s, not every later host's."""
    from concurrent.futures import ThreadPoolExecutor

    def ask(host: str):
        try:
            return remote_json(host, ["status"], timeout=30)
        except (subprocess.TimeoutExpired, subprocess.CalledProcessError, OSError) as e:
            return {"host": host, "error": str(e)[-300:]}

    with ThreadPoolExecutor(max_workers=max(1, min(16, len(hosts)))) as pool:
        answers = list(pool.map(ask, hosts))
    slots = []
    for host, out in zip(hosts, answers):
        if isinstance(out, dict) and "slots" in out:
            for s in out["slots"]:
                s["host"] = host
                s["load"] = out.get("load")
                s["capacity"] = out.get("capacity")
                s["disk"] = out.get("disk")
                # The host's running DEV apps (one list per host): each slot row carries its own, the host's others
                # (Linux-slot apps, iOS pairs, try installs) go on its first row, so a flat reader counts each once.
                apps = [{**a, "host": host} for a in (out.get("dev_apps") or [])]
                mine = [a for a in apps if a.get("slot") == s.get("slot")]
                rest = [a for a in apps if not a.get("slot")] if s is out["slots"][0] else []
                s["dev_apps"] = mine + rest
                slots.append(s)
        else:
            slots.append({"host": host, "slot": None, "error": out.get("error") if isinstance(out, dict) else str(out)})
    return slots


SETUP_DEADLINE_S = 3 * 3600  # a first setup is 15-40 min (2 h on a loaded Mac); past this it is stuck, not "setup"


def setup_stalled(s: dict, now: float) -> str | None:
    """Why a not-ready slot has been in `setup` past SETUP_DEADLINE_S, else None. 2026-12-14: two slots read `setup`
    for 14 h, one refused at the disk floor and one timed out in a daemon fetch, with nobody alerted: an unfinished
    setup is an error state (`unhealthy`, which status and the alert path already carry) once the deadline passes,
    whatever is written (a dead build's busy lock, a failed last run, or no state at all)."""
    last = s.get("last") if isinstance(s.get("last"), dict) else {}
    setup = s.get("setup") if isinstance(s.get("setup"), dict) else {}
    stamps = [x for x in (s.get("busy_since"), last.get("ts"), setup.get("ts")) if isinstance(x, (int, float))]
    if not stamps or now - max(stamps) < SETUP_DEADLINE_S:
        return None
    why = last.get("error") if last.get("ok") is False and last.get("error") else "setup never finished"
    return f"setup stalled {int((now - max(stamps)) // 3600)} h: {str(why)[:160]}; `loop setup HOST --slot NAME` again"


def slot_phase(s: dict, now: float | None = None) -> tuple[str, str]:
    """The one answer to "is this slot free?", read by status, lease and pick alike (2026-12-09: status printed
    `free` for a slot still in setup and lease then refused it with a bare "no free slot"). Returns (phase, detail),
    phase one of: none, leased, unhealthy, setup, busy, down, free. `setup` covers a first setup and the move back to
    the base branch after a release. `free` (and `down`, whose app a lease starts) are leasable; so is a slot only
    keep-warm is building on, which a lease preempts (detail says so)."""
    now = time.time() if now is None else now
    if not s.get("slot"):
        return "none", str(s.get("error") or "no slot set up")
    lease = s.get("lease")
    if lease and not lease.get("lapsed") and (lease.get("expires_at") or 0) > now:
        return "leased", f"{lease.get('holder')} ({lease.get('id')}, {int((lease.get('expires_at') or 0) - now)} s left)"
    unmet = s.get("unhealthy")
    if unmet or s.get("state") == "unhealthy":
        return "unhealthy", "; ".join(unmet) if isinstance(unmet, list) else str(unmet or "unhealthy")
    if s.get("state") == NO_CAPTURE:
        return NO_CAPTURE, str(s.get("no_capture") or "its side app cannot take a screenshot")
    owner = str(s.get("owner") or "")
    since = s.get("busy_since")
    age = f"{int(now - since)} s in" if s.get("busy") and since else None
    if not s.get("ready"):
        stuck = setup_stalled(s, now)
        if stuck:
            return "unhealthy", stuck
        if s.get("busy") and yields(owner):
            what = f"moving back to {BASE_BRANCH}"
        elif s.get("busy"):
            what = owner or "setup running"
        else:
            what = "not set up yet; `loop setup HOST --slot NAME`"
        return "setup", ", ".join(x for x in (what, age) if x)
    if s.get("busy"):
        if yields(owner):
            return "free", f"{owner} is building here; a lease preempts it"
        return "busy", ", ".join(x for x in (owner, age) if x)
    if s.get("stopped") and s.get("running") is not True:
        return "free", "app stopped while idle; a lease starts it"
    if s.get("running") is False or s.get("state") == "down":
        return "down", "app not running; a lease starts it"
    return "free", ""


def slot_is_free(s: dict, now: float | None = None) -> bool:
    return slot_phase(s, now)[0] in ("free", "down")


def choose(slots: list[dict], branch: str | None) -> dict | None:
    ready = [s for s in slots if slot_phase(s)[0] in ("free", "down", "busy")]
    if not ready:
        return None
    def key(s):
        capacity = s.get("capacity") or {}
        cpu = capacity.get("cpu") or {}
        ratio = cpu.get("load_ratio")
        if ratio is None:
            ratio = (s.get("load") or [99])[0]
        return (slot_phase(s)[0] == "busy", s.get("branch") != branch, ratio)
    return sorted(ready, key=key)[0]


def resolve_slot(args) -> tuple[str, str]:
    if getattr(args, "slot", None):
        if "/" not in args.slot and getattr(args, "host", None):
            return args.host, args.slot  # --host H --slot S
        host, _, name = args.slot.partition("/")
        return host, name or "a"
    if getattr(args, "host", None):
        return args.host, "a"
    slots = all_slots(hosts_from(None))
    pick = choose(slots, getattr(args, "branch", None))
    if not pick:
        errors = [(s.get("host"), str(s.get("error") or "")) for s in slots]
        if errors and all(unreachable_text(h, e) for h, e in errors):
            raise SystemExit(unreachable_text(", ".join(h for h, _ in errors), errors[0][1]))
        raise SystemExit("loop: no ready slot; `loop setup HOST` makes one")
    return pick["host"], pick["slot"]


def snapshot_commit(repo: Path) -> str:
    """HEAD plus tracked edits and untracked (not ignored) files, as one commit object; HEAD when clean."""
    head = run(["git", "-C", str(repo), "rev-parse", "HEAD"]).stdout.strip()
    dirty = run(["git", "-C", str(repo), "status", "--porcelain", "--untracked-files=normal",
                 "--ignore-submodules=all"]).stdout.strip()
    if not dirty:
        return head
    with tempfile.TemporaryDirectory() as tmp:
        # A copy of the real index keeps its skip-worktree bits, so a sparse checkout's absent files stay
        # as HEAD has them instead of reading as deleted.
        index = Path(run(["git", "-C", str(repo), "rev-parse", "--git-path", "index"]).stdout.strip())
        if not index.is_absolute():
            index = repo / index
        shutil.copy2(index, Path(tmp) / "index")
        env = dict(os.environ, GIT_INDEX_FILE=str(Path(tmp) / "index"))
        run(["git", "-C", str(repo), "add", "-A", "--", ".", ":(exclude,glob)**/node_modules/**"], env=env)
        tree = run(["git", "-C", str(repo), "write-tree"], env=env).stdout.strip()
    return run(["git", "-C", str(repo), "commit-tree", tree, "-p", head, "-m", "loop: working tree"]).stdout.strip()


# The client's push to a slot. An agent Mac, 2026-12-12: `loop push lane/... --host H --slot a` ran
# `git push --force` from a blob:none worktree with no bound at 3.7 GB RSS after 11 min, and the `timeout 1800` an agent
# put above it kills only this python, leaving git at ppid 1. Leo: "please dont make things hang".
PUSH_TIMEOUT_S = int(os.environ.get("LOOP_PUSH_TIMEOUT_S") or 600)
# Over this many objects the slot fetches the branch from origin instead (or the push is refused): a warm slot already
# has the base, so a normal edit sends hundreds; tens of thousands means no common history and a whole-repo pack.
PUSH_MAX_OBJECTS = int(os.environ.get("LOOP_PUSH_MAX_OBJECTS") or 20000)


def run_group(argv: list, env=None, timeout=None, stdin: str | None = None) -> subprocess.CompletedProcess:
    """ARGV in its own process group, killed whole (git, pack-objects, ssh, remote-http) when TIMEOUT passes or when
    this process is ended (SIGTERM, ^C), so nothing it started is left at ppid 1."""
    proc = subprocess.Popen(argv, stdin=subprocess.PIPE if stdin is not None else subprocess.DEVNULL,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env,
                            start_new_session=True)

    def kill():
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass

    def on_term(signum, frame):
        kill()
        raise SystemExit(128 + signum)

    prev = signal.signal(signal.SIGTERM, on_term) if threading.current_thread() is threading.main_thread() else None
    try:
        out, err = proc.communicate(stdin, timeout=timeout)
    except subprocess.TimeoutExpired:
        kill()
        out, err = proc.communicate()
        raise subprocess.TimeoutExpired(argv, timeout, out, err)
    except BaseException:
        kill()
        raise
    finally:
        if prev is not None:
            signal.signal(signal.SIGTERM, prev)
    return subprocess.CompletedProcess(argv, proc.returncode, out, err)


def objects_to_send(repo: Path, sha: str, url: str, env: dict) -> int | None:
    """How many objects a push of SHA to URL would pack: SHA's objects not reachable from what URL already has and this
    repo knows. None when it cannot tell (the count is then not a reason to refuse)."""
    try:
        ls = run_group(["git", "-C", str(repo), "ls-remote", url], env=env, timeout=60)
        if ls.returncode != 0:
            return None
        # What a push is offered (receive.hideRefs on the slot keeps its remotes and tags out of it).
        theirs = sorted({w[0] for w in (line.split() for line in ls.stdout.splitlines())
                         if len(w) == 2 and not w[1].startswith(("refs/remotes/", "refs/tags/"))})
        known = run_group(["git", "-C", str(repo), "cat-file", "--batch-check=%(objectname) %(objecttype)"],
                          env=env, timeout=60, stdin="".join(h + "\n" for h in theirs))
        haves = [w[0] for w in (line.split() for line in known.stdout.splitlines())
                 if len(w) == 2 and w[1] == "commit"]
        count = run_group(["git", "-C", str(repo), "rev-list", "--objects", "--count", "--missing=allow-promisor",
                           "--stdin", sha], env=env, timeout=120, stdin="".join("^" + h + "\n" for h in haves))
        return int(count.stdout.strip()) if count.returncode == 0 else None
    except (subprocess.TimeoutExpired, ValueError, OSError):
        return None


def origin_has(repo: Path, branch: str | None, sha: str, env: dict) -> bool:
    """Whether origin's BRANCH is at SHA, so the slot can fetch it itself instead of this machine packing it."""
    if not branch or branch == "HEAD":
        return False
    try:
        got = run_group(["git", "-C", str(repo), "ls-remote", "origin", f"refs/heads/{branch}"], env=env, timeout=60)
    except subprocess.TimeoutExpired:
        return False
    return got.returncode == 0 and got.stdout.split()[:1] == [sha]


def is_partial_clone(repo: Path) -> bool:
    """True when REPO is a blobless or treeless clone: `git push` from it packs through is_promisor_object."""
    for key in ("extensions.partialclone", "remote.origin.promisor"):
        got = run(["git", "-C", str(repo), "config", "--get", key], check=False)
        if got.returncode == 0 and got.stdout.strip() not in ("", "false"):
            return True
    return False


def pushed_tip(repo: Path, branch: str, sha: str) -> bool:
    """True when origin/BRANCH is exactly SHA, so the slot can fetch it from origin without our objects."""
    got = run(["git", "-C", str(repo), "rev-parse", "--verify", "--quiet", f"refs/remotes/origin/{branch}^{{commit}}"],
              check=False)
    return got.returncode == 0 and got.stdout.strip() == sha


# The new commits travel to the slot inside the apply call itself, as a bundle against the heads the slot already has:
# no GitHub round trip and no git push negotiation. Leo: "stop uploading/downloading from github all the time". The
# slot fetching a pushed commit from origin took 0.7 to 16 s (a slot Mac, 2026-12-12: a cold push 9.7 s, 8.8 s
# of it that fetch), a warm whole push 2.96 s. The pack is not thin: a thin one takes older versions of the changed
# files as delta bases, which a blob:none clone lacks (wt_push.py push_command; cmux#81726: pack-objects sat 17 min in
# is_promisor_object). It holds only the objects the slot lacks, so a UI edit's bundle is a few KB.
BUNDLE_REF = "refs/loop/incoming"


def slot_heads(host: str, checkout: str, env: dict) -> list[str]:
    """The commits the slot's checkout has at its HEAD, its loop ref, its base branch and its own branches; [] when it
    cannot tell (the bundle then has no base and the push takes the older routes)."""
    q = shlex.quote(checkout)
    cmd = (f"git -C {q} rev-parse --verify --quiet HEAD; git -C {q} for-each-ref --count=400 "
           f"--format='%(objectname)' {BUNDLE_REF} refs/remotes/origin/{BASE_BRANCH} refs/heads")
    try:
        got = run_group(["ssh", *SSH_OPTS, host, cmd], env=env, timeout=30)
    except subprocess.TimeoutExpired:
        return []
    return list(dict.fromkeys(w for w in got.stdout.split() if re.fullmatch(r"[0-9a-f]{40}", w)))


def make_bundle(repo: Path, sha: str, theirs: list[str], env: dict) -> tuple[bytes | None, str]:
    """A v2 git bundle carrying SHA as BUNDLE_REF with only the objects not reachable from THEIRS (the slot's heads
    this repo knows), and why not (None) when it cannot: no common base, an object this clone lacks (a partial clone
    never fetches one mid-push: GIT_NO_LAZY_FETCH), or more than PUSH_MAX_OBJECTS objects."""
    env = dict(env, GIT_NO_LAZY_FETCH="1")
    known = run_group(["git", "-C", str(repo), "cat-file", "--batch-check=%(objectname) %(objecttype)"],
                      env=env, timeout=60, stdin="".join(h + "\n" for h in theirs))
    haves = [w[0] for w in (line.split() for line in known.stdout.splitlines()) if len(w) == 2 and w[1] == "commit"]
    if not haves:
        return None, "the slot's base is unknown here (none of its heads is in this clone)"
    walk = run_group(["git", "-C", str(repo), "rev-list", "--objects", "--boundary", "--stdin", sha], env=env,
                     timeout=120, stdin="".join("^" + h + "\n" for h in haves))
    if walk.returncode != 0:
        return None, f"rev-list: {walk.stderr.strip()[-300:]}"
    lines = walk.stdout.splitlines()
    prereqs = [line[1:41] for line in lines if line.startswith("-")]
    objects = [line for line in lines if line and not line.startswith("-")]
    if len(objects) > PUSH_MAX_OBJECTS:
        return None, f"{len(objects)} objects (cap {PUSH_MAX_OBJECTS})"
    if not prereqs and objects:
        return None, "no common history with the slot"
    pack = subprocess.run(["git", "-C", str(repo), "pack-objects", "--stdout", "--quiet", "--delta-base-offset"],
                          input="".join(o + "\n" for o in objects).encode(), capture_output=True, env=env, timeout=120)
    if pack.returncode != 0:
        return None, f"pack-objects: {pack.stderr.decode(errors='replace').strip()[-300:]}"
    head = "# v2 git bundle\n" + "".join(f"-{p}\n" for p in prereqs) + f"{sha} {BUNDLE_REF}\n\n"
    return head.encode() + pack.stdout, ""


def fetch_bundle(p, data: bytes, want: str | None) -> tuple[str | None, str]:
    """Fetch BUNDLE_REF from the bundle DATA into the slot's checkout: its sha, or None and why (a base the slot no
    longer has, a bundle that does not carry WANT)."""
    fd, path = tempfile.mkstemp(prefix="loop-incoming-", suffix=".bundle")
    try:
        with os.fdopen(fd, "wb") as fh:
            fh.write(data)
        got = run(["git", "-C", str(p["checkout"]), "fetch", "--quiet", "--no-recurse-submodules", "--no-write-fetch-head",
                   path, f"+{BUNDLE_REF}:{BUNDLE_REF}"], check=False, timeout=300)
        if got.returncode != 0:
            return None, (got.stderr or got.stdout or "").strip()[-300:] or f"git fetch exit {got.returncode}"
        sha = git(p, "rev-parse", BUNDLE_REF)
        if want and sha != want:
            return None, f"the bundle carried {sha[:12]}, not {want[:12]}"
        return sha, ""
    finally:
        os.unlink(path)


def cmd_push(args) -> int:
    flag = getattr(args, "branch_flag", None)
    if flag and args.branch and args.branch != flag:
        raise SystemExit(f"loop push: two branches named ({args.branch!r} and --branch {flag!r}); name one")
    args.branch = flag or args.branch
    if args.sha and not args.branch and not args.diff:
        raise SystemExit("loop push: --sha checks a branch's tip; name the branch: loop push --branch BRANCH --sha SHA")
    t0 = time.monotonic()
    phases: dict[str, float] = {}
    top = run(["git", "rev-parse", "--show-toplevel"], check=False)
    repo = Path(top.stdout.strip()) if top.returncode == 0 else None
    branch_name = args.branch
    fetch_ref = None
    want_sha = args.sha or None
    if branch_name and not args.diff:
        sha = None
        if repo:
            local = run(["git", "-C", str(repo), "rev-parse", "--verify", "--quiet",
                         f"{want_sha or branch_name}^{{commit}}"], check=False)
            sha = local.stdout.strip() if local.returncode == 0 else None
        if not sha:
            fetch_ref = branch_name
        elif repo and is_partial_clone(repo) and pushed_tip(repo, branch_name, sha):
            # A thin pack from a blobless clone walks every promisor object (17 min, 732 CPU-s, 2 GB seen): the
            # slot fetches the pushed commit itself instead.
            fetch_ref, want_sha, sha = branch_name, want_sha or sha, None
    elif not repo:
        raise SystemExit("loop push: not in a git checkout; name a branch")
    else:
        sha = snapshot_commit(repo)
        branch_name = run(["git", "-C", str(repo), "rev-parse", "--abbrev-ref", "HEAD"]).stdout.strip()
    args.branch = branch_name
    host, slot = resolve_slot(args)
    phases["pick"] = round(time.monotonic() - t0, 2)
    t = time.monotonic()
    bundle = None
    if sha:
        checkout = f"Projects/cmux-warm/slot-{slot}"
        # GIT_NO_LAZY_FETCH: a partial clone's push never starts a promisor fetch of what it lacks; it fails instead.
        env = dict(os.environ, GIT_SSH_COMMAND="ssh " + " ".join(SSH_OPTS), GIT_NO_LAZY_FETCH="1")
        if os.environ.get("LOOP_PUSH_BUNDLE", "1") != "0":
            bundle, why = make_bundle(repo, sha, slot_heads(host, checkout, env), env)
            phases["bundle"] = round(time.monotonic() - t, 2)
            if bundle is None:
                log(f"{host}/{slot}: no bundle ({why}); falling back to git push or the slot's origin fetch")
            else:
                log(f"{host}/{slot}: sending {sha[:12]} as a {len(bundle)} B bundle")
    if sha and bundle is None:
        n = objects_to_send(repo, sha, f"{host}:{checkout}", env)
        if n is not None and n > PUSH_MAX_OBJECTS:
            if origin_has(repo, branch_name, sha, env):
                log(f"{host}/{slot}: {n} objects to send (cap {PUSH_MAX_OBJECTS}); the slot fetches "
                    f"{branch_name} from origin instead")
                fetch_ref, want_sha, sha = branch_name, sha, None
            else:
                raise SystemExit(f"loop push: {sha[:12]} would send {n} objects to {host}:{checkout} (cap "
                                 f"{PUSH_MAX_OBJECTS}: no common history with the slot). Push {branch_name} to origin "
                                 f"and run `loop push {branch_name}` so the slot fetches it, or set "
                                 f"LOOP_PUSH_MAX_OBJECTS")
    if sha and bundle is None:
        try:
            res = run_group(["git", "-C", str(repo), "push", "--force", "--no-verify", "--quiet",
                             f"{host}:{checkout}", f"{sha}:refs/loop/incoming"], env=env, timeout=PUSH_TIMEOUT_S)
        except subprocess.TimeoutExpired:
            raise SystemExit(f"loop: git push to {host}:{checkout} passed {PUSH_TIMEOUT_S} s; ended it and all it "
                             f"started (LOOP_PUSH_TIMEOUT_S)")
        if res.returncode != 0:
            if refusal := unreachable_text(host, res.stderr):
                print(refusal, file=sys.stderr)
                return UNREACHABLE
            raise SystemExit(f"loop: git push to {host}:{checkout} failed: {res.stderr.strip()[-800:]}")
    phases["send"] = round(time.monotonic() - t, 2)
    op = ["apply", "--slot", slot, "--branch", branch_name or ""]
    op += ["--sha", sha] if sha else ["--fetch", fetch_ref] + (["--want-sha", want_sha] if want_sha else [])
    if bundle is not None:
        # The bundle rides on the apply call's stdin. Should the slot not take it (a base it has since lost), it
        # fetches a branch from origin instead and says so; a working-tree snapshot (--diff) is on no branch there.
        op.append("--bundle-stdin")
        if branch_name and branch_name != "HEAD" and not args.diff:
            op += ["--fallback-fetch", branch_name]
    if args.rebuild or args.bundle:
        op.append("--rebuild")
    if args.background:
        op.append("--background")
    if getattr(args, "lease", None):
        op += ["--lease", args.lease]
    if getattr(args, "holder", None):
        op += ["--holder", args.holder]
    if getattr(args, "owner", None):
        op += ["--owner", args.owner]
    log(f"{host}/{slot}: applying {(sha or fetch_ref)[:12]} ({branch_name})")
    res = remote(host, op + ["--json"], check=False, stream=True, timeout=3600,
                 stdin=base64.b64encode(bundle).decode() if bundle is not None else None)
    out = apply_result(res)
    if res.returncode == EXIT_CLEAN:
        out["needs_clean"] = True
    if res.returncode == EXIT_LEASED:
        out["leased"] = True
    out["phases"] = {**phases, **out.get("phases", {})}
    out["total_s"] = out["seconds"] = round(time.monotonic() - t0, 2)
    out["host"] = host
    annotate_dev_build_receipt(out)
    if args.json:
        print(json.dumps(out))
    else:
        print_push(out)
    if out.get("needs_clean"):
        return EXIT_CLEAN
    if out.get("leased"):
        return EXIT_LEASED
    return 0 if out.get("ok") else 1


def print_push(out: dict) -> None:
    print(f"{out.get('host')}/{out.get('slot')}  {str(out.get('sha', ''))[:12]}  rung={out.get('rung')}  "
          f"{'ok' if out.get('ok') else 'FAILED'}  total {out.get('total_s')} s")
    for name, secs in out.get("phases", {}).items():
        print(f"  {name:<16} {secs:>7.2f} s")
    h = out.get("health") or {}
    print(f"  health: {'ok' if h.get('ok') else 'NOT OK'} {h.get('detail', '')}")
    if out.get("error"):
        print(f"  error: {out['error']}")


def cmd_status(args) -> int:
    slots = all_slots(hosts_from(args.hosts))
    if args.json:
        print(json.dumps({"slots": slots}))
        return 0
    for s in slots:
        if not s.get("slot"):
            print(f"{s['host']}: no slot ({s.get('error') or 'none set up'})")
            continue
        last = s.get("last") or {}
        phase, detail = slot_phase(s)
        word = {"free": "free", "down": "free (app down)"}.get(phase, phase.upper())
        verdict = f"{word} {detail}".strip() if phase not in ("free", "down") else (f"{word} ({detail})" if detail else word)
        capacity = s.get("capacity") or {}
        cpu = capacity.get("cpu") or {}
        ram = capacity.get("ram") or {}
        ratio = cpu.get("load_ratio")
        ratio_text = f"{ratio:.2f}x" if isinstance(ratio, (int, float)) else "?"
        ram_text = f"{ram.get('available_gb')} / {ram.get('total_gb')} GiB" if ram.get("total_gb") else "?"
        print(f"{s['host']}/{s['slot']}  {verdict}  "
              f"{s.get('branch')} @ {str(s.get('sha'))[:12]} (built {str(s.get('built_sha'))[:12]})  "
              f"last: {last.get('rung')} {last.get('total_s')} s  "
              f"cpu {cpu.get('load', s.get('load'))} ({ratio_text}, start < {cpu.get('start_below_ratio', START_BELOW_RATIO):.2f}x)  "
              f"RAM {ram_text}")
    return 0


def cmd_pick(args) -> int:
    pick = choose(all_slots(hosts_from(None)), args.branch)
    print(json.dumps(pick) if args.json else (f"{pick['host']}/{pick['slot']}" if pick else "none"))
    return 0 if pick else 1


def cmd_setup(args) -> int:
    op = ["setup", "--slot", args.slot, "--cores", str(args.cores), "--ram-gb", str(args.ram_gb),
          "--placement", args.placement, "--build", args.build] + (["--track", args.track] if args.track else [])
    op += ["--size", args.size] if args.size else []
    if args.branch:
        op += ["--branch", args.branch]
    remember_host(args.host)
    res = remote(args.host, op + (["--json"] if args.json else []), check=False, stream=True, timeout=7200)
    if res.stdout:
        print(res.stdout, end="")
    return res.returncode


def cmd_health(args) -> int:
    host, slot = resolve_slot(args)
    out = remote_json(host, ["health", "--slot", slot])
    print(json.dumps(out) if args.json else f"{host}/{slot}: {'ok' if out.get('ok') else 'NOT OK'} {out.get('detail', out.get('error', ''))}")
    return 0 if out.get("ok") else 1


def cmd_release(args) -> int:
    if getattr(args, "lease", None):
        host, slot, _ = split_lease(args.lease)
        res = remote(host, ["release", "--slot", slot, "--lease", args.lease] + (["--json"] if args.json else []),
                     check=False, timeout=120)
    else:
        host, slot = resolve_slot(args)
        res = remote(host, ["release", "--slot", slot], check=False)
    print(res.stdout or res.stderr, end="")
    return res.returncode


def cmd_prebuild(args) -> int:
    """Build a PR's head on a slot before anyone leases it (owner "prebuild pr/N"; a lease preempts it). The slot
    builds exactly what `lease --pr N` would build there (the head onto the slot's base), so that lease finds it built."""
    res = remote(args.host, ["prebuild", "--slot", args.slot, "--pr", str(args.pr), "--json"], check=False,
                 timeout=7200)
    print(res.stdout or res.stderr, end="")
    return res.returncode


def split_lease(lease_id: str) -> tuple[str, str, str]:
    """A lease id is HOST:SLOT:HEX, so renew and release need nothing but the id."""
    parts = lease_id.rsplit(":", 2)
    if len(parts) != 3 or not all(parts):
        raise SystemExit(f"loop: {lease_id!r} is not a lease id (HOST:SLOT:HEX)")
    return parts[0], parts[1], parts[2]


def lease_free(s: dict, now: float) -> bool:
    return slot_is_free(s, now)


def no_free_error(slots: list[dict], want_slot: str | None, now: float) -> str:
    """Why lease found nothing, in the slots' own words (the same phases `status` prints)."""
    # A host whose status probe failed (a timeout on a loaded Mac) has an error row and no slot rows: it is unread,
    # never "not set up" (2026-12-16: three set-up slots were refused "no slot a set up" while their host was busy).
    rows = [s for s in slots if not want_slot or s.get("slot") == want_slot or (not s.get("slot") and s.get("error"))]
    if not rows:
        return f"no slot {want_slot} set up on the asked host(s)" if want_slot else "no slot set up; `loop setup HOST`"
    parts = []
    for s in rows:
        phase, detail = slot_phase(s, now)
        who = f"{s.get('host')}/{s.get('slot')}" if s.get("slot") else str(s.get("host"))
        if phase == "setup":
            parts.append(f"slot {who} is setting up ({detail}); retry in a minute or lease another slot")
        elif phase == "none" and s.get("error"):
            parts.append(f"{who} did not answer the status probe ({detail[-200:]}); its slots are unread, not unset")
        elif phase == "none":
            parts.append(f"{who}: {detail}")
        else:
            parts.append(f"slot {who} is {phase} ({detail})" if detail else f"slot {who} is {phase}")
    return "no free slot: " + "; ".join(parts)


LOST_LEASE_READS = 4  # reads of a host's own lease record after the lease call's ssh died
LOST_LEASE_READ_GAP_S = 15.0
LOST_LEASE_ABSENT_READS = 2  # answered reads in a row without the lease before it counts as never taken
LOST_LEASE_BUILD_WAIT_S = 3600.0  # the lease's build on the host: a rebuild is 5-40 min


def host_lease_record(host: str, slot: str, lease_id: str, reads: int = LOST_LEASE_READS,
                      gap: float = LOST_LEASE_READ_GAP_S, build_wait: float | None = None,
                      absent_reads: int = LOST_LEASE_ABSENT_READS, sha: str | None = None,
                      sleep=None, clock=None) -> dict | None:
    """The host's own word on a lease whose call lost its ssh: SLOT's status row once its lease.json holds LEASE_ID
    and the lease's own build ended (lease_build_ended; read again until then, up to BUILD_WAIT), {} when
    ABSENT_READS answered reads in a row lacked that lease (never taken: one read can come before the host's write),
    None when READS reads in a row went unanswered. SHA: the asked commit, for a host whose lease has no build
    marker yet. SLEEP and CLOCK are read at the call, so a patch of time.sleep holds."""
    build_wait = LOST_LEASE_BUILD_WAIT_S if build_wait is None else build_wait
    sleep, clock = sleep or time.sleep, clock or time.monotonic
    misses, absent, deadline = 0, 0, clock() + build_wait
    while True:
        try:
            got = remote_json(host, ["status", "--fast"], timeout=60)
        except (subprocess.SubprocessError, OSError) as e:
            got = {"error": str(e)}
        rows = got.get("slots") if isinstance(got, dict) else None
        if not isinstance(rows, list):
            misses += 1
            absent = 0  # an unread host breaks a run of absent reads: the lease may have landed in the gap
            if misses >= reads:
                return None
            sleep(gap)
            continue
        misses = 0
        row = next((r for r in rows if r.get("slot") == slot), None) or {}
        if ((row.get("lease") or {}).get("id")) != lease_id:
            absent += 1
            if absent >= absent_reads:
                return {}
            sleep(gap)
            continue
        absent = 0
        if not lease_build_ended(row, sha) and clock() < deadline:
            sleep(gap)
            continue
        return row


def same_sha(a: str | None, b: str | None) -> bool:
    """Whether two commit names are one commit: equal, or one a 7+ character prefix of the other (a short --sha)."""
    a, b = (a or "").lower(), (b or "").lower()
    return bool(a and b) and (a == b or (min(len(a), len(b)) >= 7 and (a.startswith(b) or b.startswith(a))))


def lease_want_sha(lease: dict, sha: str | None) -> str | None:
    """The commit a lease is judged by: the host's resolved full sha (lease.sha) when it is the asked one or none was
    asked (--pr/--branch), else the asked sha."""
    resolved = lease.get("sha")
    return resolved if resolved and (not sha or same_sha(resolved, sha)) else sha


def lease_build_ended(row: dict, sha: str | None) -> bool:
    """Whether the row's lease has had its own build: the host's marker (lease.built, written when its apply
    returned), else, for a host from before the marker, the slot idle with its last build at the lease's commit.
    Never the build that was there before the lease's own started (adopted with an older app)."""
    lease = row.get("lease") if isinstance(row.get("lease"), dict) else {}
    if isinstance(lease.get("built"), dict):
        return True
    last = row.get("last") if isinstance(row.get("last"), dict) else {}
    want = lease_want_sha(lease, sha)
    return not row.get("busy") and bool(want) and same_sha(last.get("sha") or row.get("built_sha"), want)


def adopted_lease(host: str, slot: str, lease_id: str, row: dict, sha: str | None) -> dict:
    """A lease answer from the host's record, for a lease call whose ssh died after the host took it. Applied means
    the slot's last build is the lease's own commit: the asked sha, else the one the host resolved for --pr or
    --branch and wrote into the lease (never an older build that was there before), and that build ended ok."""
    last = row.get("last") if isinstance(row.get("last"), dict) else {}
    lease = row.get("lease") if isinstance(row.get("lease"), dict) else {}
    marker = lease.get("built") if isinstance(lease.get("built"), dict) else None
    built = (marker or {}).get("sha") or last.get("sha") or row.get("built_sha")
    want = lease_want_sha(lease, sha)
    errors = []
    if not lease_build_ended(row, sha):
        errors.append("the lease's build is still running on the host" if row.get("busy") or want
                      else "the host had not resolved the lease's commit yet")
    if want and not same_sha(built, want):
        errors.append(f"the slot's last build is {built}, not the lease's {want}")
    failed = (marker or {}).get("ok") is False or (not marker and last.get("ok") is False)
    if failed:
        errors.append(str((marker or last).get("error") or "the lease's build failed"))
    out = {"ok": not errors, "host": host, "slot": slot, "lease": row.get("lease"),
           "adopted": "the lease call lost its ssh; this is the host's lease record",
           "sha": built, "want_sha": want, "shows_sha": same_sha(built, want), "rung": last.get("rung"),
           "busy": bool(row.get("busy"))}
    if errors:
        out["error"] = "; ".join(errors)
    here = "scripts/cmux-next/loop"
    out["edit"] = f"{here} push --host {host} --slot {slot} --lease {lease_id}"
    out["renew"] = f"{here} renew --lease {lease_id}"
    out["release"] = f"{here} release --lease {lease_id}"
    return out


def cmd_lease(args) -> int:
    """Take a free slot at the asked commit. The remote side takes the lease under a lock, so two callers racing for
    one slot get one lease and one exit 4 (the loser tries the next free slot)."""
    import secrets
    t0 = time.monotonic()
    hosts = [args.host] if args.host else hosts_from(None)
    slots = all_slots(hosts)
    now = time.time()
    free = [s for s in slots if lease_free(s, now) and (not args.slot or s.get("slot") == args.slot)]
    # A named slot on a host whose probe did not answer is asked anyway: the host-side lease judges it by the slot's
    # own record (ready, healthy, not leased) under the lease lock, and refuses with exit 4 if it is not free.
    if args.host and args.slot and not any(s.get("slot") for s in slots if s.get("host") == args.host) \
            and any(s.get("error") for s in slots if s.get("host") == args.host):
        free.append({"host": args.host, "slot": args.slot, "unread": True})
    for s in slots:
        s["phase"], s["phase_detail"] = slot_phase(s, now)
    # Not mid-build first, then one already on the branch (cheapest rung), then the least loaded Mac.
    # A slot that prebuilt this PR (branch pr/N) goes first: its lease builds nothing.
    want = f"pr/{args.pr}" if args.pr else args.branch
    free.sort(key=lambda s: (s.get("branch") != want or (s.get("busy") and yields(s.get("owner"))),
                             s.get("state") == "busy" and not yields(s.get("owner")),
                             (s.get("load") or [99])[0]))
    target = ["--sha", args.sha] if args.sha else ["--pr", str(args.pr)] if args.pr else ["--branch", args.branch]
    last = {"ok": False, "error": no_free_error(slots, args.slot, now), "slots": [
        {"host": s.get("host"), "slot": s.get("slot"), "state": s.get("phase"), "detail": s.get("phase_detail"),
         "lease": s.get("lease")} for s in slots]}
    for s in free:
        host, slot = s["host"], s["slot"]
        lease_id = f"{host}:{slot}:{secrets.token_hex(4)}"
        op = ["lease", "--slot", slot, "--id", lease_id, "--holder", args.holder, "--ttl", str(args.ttl), *target]
        if args.release:
            op.append("--release")
        if getattr(args, "idle_release", None):
            op += ["--idle-release", str(args.idle_release)]
        res = remote(host, op + ["--json"], check=False, stream=True, timeout=7200)
        if res.returncode == UNREACHABLE and not res.stdout:
            # The ssh died, not necessarily the lease: the host may have taken it and be building for it
            # (2026-12-16, hosted#5527: exit 255 read "no free slot" while the host had taken the lease and built for it).
            # The host's own lease record decides; only a host that answers without this lease means not taken.
            row = host_lease_record(host, slot, lease_id, sha=args.sha)
            if row:
                adopted = adopted_lease(host, slot, lease_id, row, args.sha)
                print(json.dumps(adopted) if args.json else json.dumps(adopted, indent=2))
                return 0 if adopted["ok"] else 1
            note = "" if row == {} else (f"; its lease record is unread too, so {lease_id} may be held there: "
                                         f"`loop release --lease {lease_id}` frees it")
            last = {"ok": False, "error": f"{host} unreachable: {res.stderr}"[-400:] + note, "slots": last.get("slots"),
                    **({"maybe_lease": lease_id} if note else {})}
            continue
        try:
            out = json.loads(res.stdout.strip().splitlines()[-1])
        except (ValueError, IndexError):
            out = {"ok": False, "error": f"remote lease exited {res.returncode}"}
        if res.returncode == EXIT_NONE_FREE:
            last = out
            continue
        out["host"] = host
        out["total_s"] = round(time.monotonic() - t0, 2)
        if out.get("first_pixel_remote_s") is not None:
            # The remote clock starts at its own lease call; the client's pick and ssh come first.
            out["first_pixel_s"] = round(out["first_pixel_remote_s"] + (out["total_s"] - out.get("remote_total_s", 0)), 2)
        here = "scripts/cmux-next/loop"
        out["edit"] = f"{here} push --host {host} --slot {slot} --lease {lease_id}"
        side = out.get("side") or f"warm-{slot}"
        seat = f"~/Projects/cmux-warm/slot-{slot}/scripts/cmux-next/side-instance.sh"
        if out.get("side_root"):  # the slot's side root on its app's volume (side_root)
            seat = f"CMUX_SIDE_ROOT={shlex.quote(str(out['side_root']))} {seat}"
        window = out.get("window") or f"cmux warm {slot}"
        scratch = 'dir=$(mktemp -d "${TMPDIR:-/tmp}/cmux-loop.XXXXXX")'
        shot_cmd = shlex.join([here, "shot", "--host", host, "--slot", slot])
        capture = f"{seat} cli {shlex.quote(side)} -- computer-use"
        screenshot = f'{scratch} && {capture} screenshot --out "$dir/shot.png" --window {shlex.quote(window)}'
        recording = f'{scratch} && {capture} record --out "$dir/record.mp4" --seconds 10'
        out["view"] = {
            "shot": f'({scratch} && {shot_cmd} --out "$dir/shot.png")',
            "screenshot_on_host": shlex.join(["ssh", host, screenshot]),
            "record_on_host": shlex.join(["ssh", host, recording]),
            "drive": f"ssh {host} '{seat} cli {side} -- <cmux command>'",
        }
        out["renew"] = f"{here} renew --lease {lease_id}"
        out["release"] = f"{here} release --lease {lease_id}"
        print(json.dumps(out) if args.json else json.dumps(out, indent=2))
        return 0 if out.get("ok") else 1
    # Exit 4 always prints its JSON, with or without --json: a caller that parses it must not get a bare line.
    print(json.dumps(last))
    return EXIT_NONE_FREE


def cmd_renew(args) -> int:
    host, slot, _ = split_lease(args.lease)
    op = ["renew", "--slot", slot, "--lease", args.lease] + (["--ttl", str(args.ttl)] if args.ttl else []) + (
        ["--touch"] if getattr(args, "touch", False) else [])
    res = remote(host, op + ["--json"], check=False, timeout=60)
    print(res.stdout or res.stderr, end="")
    return res.returncode


def cmd_refresh(args) -> int:
    host, slot = resolve_slot(args)
    op = ["refresh", "--slot", slot] + (["--exact-tip"] if args.exact_tip else [])
    res = remote(host, op + ["--json"], check=False, stream=True, timeout=7200)
    print(res.stdout or "", end="")
    return res.returncode


def cmd_shot(args) -> int:
    host, slot = resolve_slot(args)
    res = remote(host, ["shot", "--slot", slot, "--json"], check=False, timeout=120)
    try:
        out = json.loads(res.stdout.strip().splitlines()[-1])
    except (ValueError, IndexError):
        out = {"ok": False, "error": (res.stderr or "").strip()[-400:]}
    if out.get("ok"):
        remote_png = out["path"]
        try:
            copied = subprocess.run(["scp", "-q", *SSH_OPTS, f"{host}:{remote_png}", args.out], check=False)
        finally:
            cleanup = f"rm -f {shlex.quote(remote_png)} && rmdir {shlex.quote(str(Path(remote_png).parent))}"
            subprocess.run(["ssh", *SSH_OPTS, host, cleanup], check=False)
        if copied.returncode == 0:
            out["path"] = str(Path(args.out).resolve())
        else:
            out.update(ok=False, error=f"scp exited {copied.returncode}")
    print(json.dumps(out))
    return 0 if out.get("ok") and Path(args.out).is_file() else 1


def cmd_side(args) -> int:
    """history, rollback and clone of a slot's side instance, run on the slot's Mac (remote_side)."""
    if getattr(args, "lease", None) and not getattr(args, "slot", None):
        host, slot, _ = split_lease(args.lease)
    elif getattr(args, "slot", None):
        host, slot = resolve_slot(args)
    else:
        raise SystemExit(f"loop {args.verb}: name the slot (--slot HOST/NAME or --lease ID)")
    op = [args.verb, "--slot", slot]
    if args.verb == "rollback":
        op += ["--to", args.to] + (["--lease", args.lease] if args.lease else []) + (
            ["--holder", args.holder] if args.holder else [])
    elif args.verb == "clone":
        op += ["--new", args.new] + (["--launch"] if args.launch else [])
    res = remote(host, op, check=False, timeout=900)
    out = last_json(res.stdout) or {"ok": False, "error": (res.stderr or res.stdout or "").strip()[-400:]}
    out.setdefault("host", host)
    if args.json:
        print(json.dumps(out))
    elif args.verb == "history":
        for b in out.get("builds") or []:
            print(f"{b.get('n'):<3} {str(b.get('commit') or '(no commit)')[:12]:<12}  built {b.get('built', ''):<20}  "
                  f"{b.get('state', '')}")
        if out.get("error"):
            print(out["error"], file=sys.stderr)
    else:
        print(out.get("detail") or out.get("error") or json.dumps(out))
    return 0 if out.get("ok", True) and not out.get("error") else (res.returncode or 1)


# ============================================================ remote side (the slot's Mac)


def slot_paths(slot: str) -> dict[str, Path]:
    home = Path.home()
    cache = home / "Library/Caches/cmux-warm" / f"slot-{slot}"
    return {
        "checkout": home / "Projects/cmux-warm" / f"slot-{slot}",
        "cache": cache,
        "state": cache / "state.json",
        "lock": cache / "busy.lock",
        "dd": cache / "dd-live",
        "dd_debug": cache / "dd-debug",
        "build": cache / "live-build",
        "cargo": cache / "cargo-target",
        "bin": cache / "bin",
        "rust": cache / "rust-live",
        "log": cache / "loop.log",
    }


def side_name(slot: str) -> str:
    return f"warm-{slot}"


def load_state(p) -> dict:
    try:
        return json.loads(p["state"].read_text())
    except (OSError, ValueError):
        return {}


def save_state(p, state: dict) -> None:
    p["cache"].mkdir(parents=True, exist_ok=True)
    tmp = p["state"].with_suffix(".tmp")
    tmp.write_text(json.dumps({k: v for k, v in state.items() if not k.startswith("_")}, indent=2))
    tmp.replace(p["state"])


# The try loop's cargo profile: the workspace's dev profile (opt-level 1, line tables) with the workspace's own crates
# at opt-level 0, unpacked debug info and incremental on; dependencies keep dev's opt-level 3 (they never rebuild).
# LOOP_CARGO_PROFILE=dev builds with the plain dev profile instead (the measurement's before arm).
TRY_PROFILE_ENV = {
    "CARGO_PROFILE_TRY_INHERITS": "dev",
    "CARGO_PROFILE_TRY_OPT_LEVEL": "0",
    "CARGO_PROFILE_TRY_DEBUG": "line-tables-only",
    "CARGO_PROFILE_TRY_SPLIT_DEBUGINFO": "unpacked",
    "CARGO_PROFILE_TRY_INCREMENTAL": "true",
}


def cargo_profile() -> str:
    return os.environ.get("LOOP_CARGO_PROFILE") or "try"


def cargo_out(p) -> Path:
    profile = cargo_profile()
    return p["cargo"] / ("debug" if profile == "dev" else profile)


def host_capacity() -> dict:
    """Return measured CPU and RAM headroom for status and build admission."""
    load = list(os.getloadavg())
    cores = os.cpu_count() or 1
    load_ratio = load[0] / cores

    def sysconf_positive(name: str) -> int | None:
        try:
            value = os.sysconf(name)
        except (AttributeError, OSError, ValueError):
            return None
        return value if isinstance(value, int) and value > 0 else None

    page_size = sysconf_positive("SC_PAGE_SIZE")
    total_pages = sysconf_positive("SC_PHYS_PAGES")
    available_pages = sysconf_positive("SC_AVPHYS_PAGES")

    def gib(pages: int | None) -> float | None:
        if pages is None or page_size is None:
            return None
        return round(page_size * pages / (1024 ** 3), 2)

    return {
        "cpu": {
            "load": load,
            "cores": cores,
            "load_ratio": round(load_ratio, 3),
            "start_below_ratio": START_BELOW_RATIO,
            "startable": load_ratio < START_BELOW_RATIO,
        },
        "ram": {
            "total_gb": (ram_total := gib(total_pages)),
            "available_gb": gib(available_pages),
        },
        "swap": swap_usage(ram_total_gb=ram_total),
    }


# keep-warm builds nothing while the kernel reports memory pressure (kern.memorystatus_vm_pressure_level >= 2: warn or
# critical) or absolute swap in use reaches the cap (default min(12 GB, 50% of RAM, floor 4 GB)). Never gate on macOS
# vm.swapusage `used / total`: macOS dynamic_pager grows swap in 1 GiB files with ~1 GiB headroom, so `used / total` is
# >0.75 whenever a Mac holds >=3 GiB of cold swap even at pressure level 1 (normal) with 50-75% free RAM.
# A stale slot outranks a busy CPU, never a Mac out of memory: the lease that needs it builds its own gap.
KEEP_WARM_SWAP_STOP = float(os.environ.get("LOOP_KEEP_WARM_SWAP_STOP", "0.75"))
KEEP_WARM_SWAP_STOP_GB = 12.0


def _swap_stop_gb(ram_total_gb: float | None = None) -> float:
    override = os.environ.get("LOOP_KEEP_WARM_SWAP_STOP_GB", "").strip()
    if override:
        try:
            val = float(override)
            if math.isfinite(val) and val > 0:
                return val
        except ValueError:
            pass
    if ram_total_gb is None:
        try:
            ps, pp = os.sysconf("SC_PAGE_SIZE"), os.sysconf("SC_PHYS_PAGES")
            if isinstance(ps, int) and isinstance(pp, int) and ps > 0 and pp > 0:
                ram_total_gb = ps * pp / (1024 ** 3)
        except (AttributeError, OSError, ValueError):
            ram_total_gb = None
    if ram_total_gb is not None and ram_total_gb > 0:
        return max(4.0, min(KEEP_WARM_SWAP_STOP_GB, round(ram_total_gb * 0.5, 2)))
    return KEEP_WARM_SWAP_STOP_GB


def swap_usage(run=None, *, ram_total_gb: float | None = None) -> dict:
    """Swap in use/total (sysctl vm.swapusage), macOS memory pressure level (kern.memorystatus_vm_pressure_level),
    and whether keep-warm must stand down. Unread or normal pressure below swap cap: not pressured."""
    call = run or subprocess.run
    m = None
    try:
        out = call(["sysctl", "-n", "vm.swapusage"], capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=10)
        m = re.search(r"total = ([\d.]+)M\s+used = ([\d.]+)M", out.stdout or "") if out.returncode == 0 else None
    except (OSError, subprocess.SubprocessError):
        m = None
    pressure_level: int | None = None
    try:
        pout = call(["sysctl", "-n", "kern.memorystatus_vm_pressure_level"], capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=10)
        raw_lvl = (pout.stdout or "").strip() if pout.returncode == 0 else ""
        if raw_lvl.isdigit():
            pressure_level = int(raw_lvl)
    except (OSError, subprocess.SubprocessError):
        pressure_level = None
    total = float(m.group(1)) / 1024 if m else 0.0
    used = float(m.group(2)) / 1024 if m else 0.0
    if (not m or total <= 0) and pressure_level is None:
        return {"pressured": False}
    stop_gb = _swap_stop_gb(ram_total_gb)
    pressured = (pressure_level is not None and pressure_level >= 2) or (total > 0 and used >= stop_gb)
    res: dict = {"used_gb": round(used, 2), "total_gb": round(total, 2), "stop_gb": stop_gb, "pressured": pressured}
    if pressure_level is not None:
        res["pressure_level"] = pressure_level
    return res


def host_idle(state) -> bool:
    """Nobody else is building here: the 1-minute load is under half the cores. Then a push takes every core at
    normal priority; otherwise it is niced and capped at the slot's --cores (RFD 0106)."""
    if os.environ.get("LOOP_PRIORITY") in ("low", "background") or os.environ.get("LOOP_BACKGROUND") == "1":
        return False
    if os.environ.get("LOOP_PRIORITY") == "full":
        return True
    return host_capacity()["cpu"]["startable"]


def jobs(state) -> int:
    return (os.cpu_count() or 8) if state.get("_idle") else int(state.get("cores") or 6)


WASM_TARGET = "wasm32-unknown-unknown"
FAILED_LEASE_S = 300  # how long a lease whose build failed holds its slot unless renewed


def slot_rustup_home(p) -> str | None:
    """A writable RUSTUP_HOME for the slot when the host's toolchain cannot take the wasm target, else None.

    The webview bundle builds cmux-github-refs for wasm32 (webviews/scripts/gen-github-refs-wasm.mjs runs `rustup
    target add` when the target is missing). On a Mac whose rustup toolchains link into the fleet's read-only
    toolchain volume (/Users/Shared/cmux-toolchain/current), that add fails with "Read-only file system", and every
    slot build at the tip failed: one slot Mac's keep-warm and leases, 2026-12-10, so its slots stayed off the tip and
    a lease at a fresh PR was a failed full rebuild. Such a host gets a slot-owned rustup home beside the slot caches,
    the cmux-tui channel and the target installed there once; a host whose toolchain has the target, or can add it,
    is left as it is."""
    try:
        text = (p["checkout"] / "cmux-tui/rust-toolchain.toml").read_text(encoding="utf-8")
    except OSError:
        return None
    import re
    m = re.search(r'(?m)^channel\s*=\s*"([^"]+)"', text)
    if not m:
        return None
    channel = m.group(1)
    name = f"{channel}-aarch64-apple-darwin"
    have = Path(os.environ.get("RUSTUP_HOME") or Path.home() / ".rustup") / "toolchains" / name
    rustlib = have.resolve() / "lib" / "rustlib"
    if (rustlib / WASM_TARGET / "lib").is_dir() or (rustlib.is_dir() and os.access(rustlib, os.W_OK)):
        return None
    home = p["cache"].parent / "rustup"
    if (home / "toolchains" / name / "lib" / "rustlib" / WASM_TARGET / "lib").is_dir():
        return str(home)
    rustup = shutil.which("rustup") or str(Path.home() / ".cargo/bin/rustup")
    env = dict(os.environ, RUSTUP_HOME=str(home))
    log(f"{name} is read-only here and lacks {WASM_TARGET}: installing it into {home} once")
    try:
        done = subprocess.run([rustup, "toolchain", "install", channel, "--profile", "minimal", "--component",
                               "clippy", "--component", "rustfmt", "--target", WASM_TARGET, "--no-self-update"],
                              env=env, capture_output=True, text=True, timeout=1800)
        if done.returncode == 0:
            subprocess.run([rustup, "default", channel], env=env, capture_output=True, timeout=60)
    except (OSError, subprocess.SubprocessError) as failure:
        log(f"slot rustup home: {failure}")
        return None
    if done.returncode:
        log(f"slot rustup home: install failed: {(done.stderr or done.stdout)[-300:]}")
        return None
    return str(home)


HELPER_SCRIPT = "scripts/cmux-next/build-screen-sharing-helper.sh"


def helper_inputs(script_text: str) -> list[str]:
    """The paths whose change changes the Screen Sharing helper (the script's inputs=( ... ) and stub_inputs=( ... ))."""
    paths: list[str] = []
    for name in ("inputs", "stub_inputs"):
        match = re.search(rf"^{name}=\(([^)]*)\)", script_text, re.M)
        if match:
            paths += match.group(1).split()
    return paths


def helper_source_changed(p) -> bool:
    """Whether the checkout's HEAD differs from the base branch in what the Screen Sharing helper is built from."""
    try:
        paths = helper_inputs((p["checkout"] / HELPER_SCRIPT).read_text(encoding="utf-8"))
        if not paths:
            return False
        done = subprocess.run(["git", "-C", str(p["checkout"]), "diff", "--quiet", f"refs/remotes/origin/{BASE_BRANCH}",
                               "HEAD", "--", *paths], capture_output=True, timeout=60)
    except (OSError, subprocess.SubprocessError):
        return False
    return done.returncode == 1


def build_env(p, state) -> dict:
    """The environment every build step runs in: the xcodebuild shim first on PATH, its -jobs from LOOP_JOBS."""
    ensure_shim(p, state)
    env = dict(os.environ)
    if rustup_home := slot_rustup_home(p):
        env["RUSTUP_HOME"] = rustup_home
    env["PATH"] = f"{p['bin']}:{Path.home()}/.local/bin:{TOOLCHAIN_BIN}:/opt/homebrew/bin:{env.get('PATH', '')}"
    env["LOOP_JOBS"] = str(jobs(state))
    env["CARGO_BUILD_JOBS"] = str(jobs(state))
    env["CARGO_TARGET_DIR"] = str(p["cargo"])
    env.update(TRY_PROFILE_ENV)
    env["CMUX_LIVE_CODE_DERIVED_DATA"] = str(p["dd"])
    # Same-tree daemons (pin-cmux-tui.sh) kept once per Mac by tree key, outside any checkout: each slot fetched its
    # own ~420 MB copy into its checkout's cmux-tui/target, which disk hygiene removes, at 7 MB/s from files.cmux.com
    # on the office Macs (cmuxs-mac-mini-6:b 2026-12-11: 530 s of a 734 s one-line Swift push).
    env.setdefault("CMUX_TUI_TREE_STORE", str(TREE_STORE))
    # The slot builds a detached commit: the branch or PR it stands for names the build (reload.sh CMUXBranch, the DEV
    # window's DevBuildMark).
    if state.get("branch"):
        env["CMUX_BUILD_BRANCH"] = str(state["branch"])
    env["CMUX_TUI_TREE_WAIT_SECONDS"] = "0"
    # The ghostty CLI helper's own zig build is not part of what a try needs, and fails with a zig older than the pin.
    env.setdefault("CMUX_SKIP_ZIG_BUILD", "1")
    if state.get("daemons") == "local":
        env["CMUX_NEXT_TUI_BIN"] = str(cargo_out(p) / "cmux-tui")
        env["CMUX_NEXT_ACPMUX_BIN"] = str(cargo_out(p) / "acpmux")
        if state.get("_cargo_job"):
            env["CMUX_NEXT_TUI_BIN_READY"] = str(state["_cargo_job"].ready)
    elif state.get("daemons") == "artifact" and state.get("tui_key"):
        # HEAD's own tree is not published; this published tree has its Rust (tree_key_substitute).
        env["CMUX_TUI_TREE_KEY"] = state["tui_key"]
        if state.get("acpmux_bin"):
            env["CMUX_NEXT_ACPMUX_BIN"] = state["acpmux_bin"]
    # A change to the Computer Use helper's own crates gets its own helper in the slot's app (reload.sh builds it on a
    # cache miss when this is set): without one the app runs Computer Use in the installed NIGHTLY's helper, so a
    # lease could never prove the change (cmux#83668, 2026-12-14). Other changes keep the NIGHTLY fallback: a
    # fat-LTO helper build is minutes.
    if helper_source_changed(p):
        env.setdefault("CMUX_NEXT_SCREEN_HELPER_BUILD", "1")
        # The slot builds the change's own tree, and a tree cut before cmux#83703 ignores the variable above (cmux#83668,
        # 2026-12-14: the lease built no helper). Its build_allowed() reads a fleet tag, so give it one.
        env.setdefault("CMUX_FLEET_BUILD_TAG", f"warm-{state.get('slot', 'slot')}-helper")
    env.setdefault("CMUX_RELOAD_NO_GLOBAL_CLI_LINKS", "1")
    # The slot's seat is already budgeted (RFD 0106: the -jobs cap above), so its build never queues behind the
    # host's CI builds on reload.sh's per-user xcodebuild lock. CI callers count RELOAD_CI_LOCK_SLOTS lock slots
    # (machine_build_slots), a slot build counted machine_build_slots' 2 of that same pool: two fleet-worker
    # build-ahead jobs holding slots 1 and 2 held the PR 79237 lease's compile for about 15 min on a warm Mac
    # (2026-12-10, "==> queued: this machine runs 2 tagged build(s) at once"). Past CI's slots, one per warm slot.
    env.setdefault("CMUX_XCODEBUILD_LOCK_CONCURRENCY", str(RELOAD_CI_LOCK_SLOTS + slot_count()))
    return env


RELOAD_CI_LOCK_SLOTS = 5  # scripts/reload.sh machine_build_slots: what a CI caller (CI or GITHUB_ACTIONS set) takes


def slot_count() -> int:
    """The warm slots set up on this host (each its own seat)."""
    return max(1, len(list((Path.home() / "Library/Caches/cmux-warm").glob("slot-*"))))


def low_priority(argv: list[str], state: dict | None = None) -> list[str]:
    """A person's push or lease runs at normal priority, inside the slot's -jobs cap (its RFD 0106 share): niced
    under a CI load of 2x the cores it got only leftovers, and the PR 79237 lease took 35 min (2026-12-10). Only
    keep-warm (LOOP_BACKGROUND=1) yields, by `nice` alone: `taskpolicy -b` also pinned it to the efficiency cores
    and throttled its IO, and its cargo build ran out the 3600 s bound (2026-12-08), leaving the slot off the tip
    so the next lease rebuilt everything."""
    if os.environ.get("LOOP_BACKGROUND") != "1" or (state is not None and state.get("_idle")):
        return argv
    return ["nice", "-n", "10"] + argv


CAS_ROOT = Path(os.environ.get("LOOP_CAS_ROOT", "/Users/Shared/cmux-warm/cas"))
TREE_STORE = Path(os.environ.get("LOOP_TREE_STORE") or Path.home() / "Library/Caches/cmux-warm/tui-tree")
TREE_KEEP = max(1, int(os.environ.get("LOOP_TREE_KEEP", "6")))


def trim_tree_store(report: list) -> None:
    """Keep the TREE_KEEP most recently used same-tree daemon sets in TREE_STORE (about 420 MB each)."""
    if not TREE_STORE.is_dir():
        return
    trees = sorted((d for d in TREE_STORE.iterdir() if d.is_dir() and not d.name.startswith(".")),
                   key=lambda d: d.stat().st_mtime, reverse=True)
    for d in trees[TREE_KEEP:]:
        if not held(d):
            drop(d, f"same-tree daemons past the newest {TREE_KEEP}", report)


def slot_cas(p) -> Path:
    return CAS_ROOT / p["cache"].name  # slot-a, slot-b


def write_shim(p, cores: int, live: bool = False) -> None:
    """xcodebuild on the slot's PATH: the real one with -jobs capped to the slot's cores (RFD 0106) and,
    unless LOOP_CAS=0, the compilation cache on in the slot's own CAS (slot_cas)
    (hq docs/findings/2026-12-05-xcode-path-keyed-state.md): scripts/ci/fleet-compilation-cache.sh's
    prefix maps, with this slot's DerivedData mapped too, so a job the slot compiled replays in its next build."""
    p["bin"].mkdir(parents=True, exist_ok=True)
    real = run(["xcrun", "--find", "xcodebuild"]).stdout.strip() or "/usr/bin/xcodebuild"
    # One CAS per slot, not per Mac: a store another slot's checkout filled crashed Xcode's build service when it
    # replayed that slot's cached diagnostics (SWBBuildService SIGABRT in swiftscan_cache_replay_compilation ->
    # FileSpecificDiagnosticConsumer::subconsumerForLocation, bad_optional_access), twice on ultra2 slot a's setup
    # after slot b filled the shared store (2026-12-09). Its own store still makes the slot's next build replay.
    cas_dir = slot_cas(p)
    # A live code build compiles without the cache: scripts/live-code/patch.py replays a file's frontend compile
    # from the build log, and a cached compile job (-cache-compile-job) reads its inputs from the CAS tree, not the
    # disk, so every CmuxNextApp patch failed "error opening input file .../GeneratedStringSymbols_*.swift" and the
    # push rebuilt (2026-12-10). The cache missed every job of those live builds anyway (0 hits of 9220, of 1273).
    cas = "" if os.environ.get("LOOP_CAS") == "0" or live else str(cas_dir)
    if cas:
        cas_dir.mkdir(parents=True, exist_ok=True)
        try:
            CAS_ROOT.chmod(0o2775)
        except OSError:
            pass
    shim = p["bin"] / "xcodebuild"
    body = f"""#!/bin/bash
# loop.py's xcodebuild for slot {p['cache'].name}: capped jobs, the slot's own compilation cache.
real={shlex.quote(real)}
case " $* " in
  *" -version "*|*" -showsdks "*|*" -list "*|*" -showBuildSettings "*|*" -find"*|*" -resolvePackageDependencies "*) exec "$real" "$@" ;;
esac
extra=(-jobs "${{LOOP_JOBS:-{cores}}}")
cas={shlex.quote(cas)}
script={shlex.quote(str(p['checkout']))}/scripts/ci/fleet-compilation-cache.sh
# The DerivedData this build uses is the one mapped to /^dd: the debug seat (reload.sh -derivedDataPath dd-debug)
# was keyed by its absolute path while the map named the live seat, so a moved seat missed its own entries.
dd={shlex.quote(str(p['dd']))}
prev=
for a in "$@"; do [[ "$prev" == -derivedDataPath ]] && dd="$a"; prev="$a"; done
if [[ -n "$cas" && -x "$script" ]]; then
  extra+=(COMPILATION_CACHE_ENABLE_CACHING=YES "COMPILATION_CACHE_CAS_PATH=$cas")
  while IFS= read -r s; do [[ -n "$s" ]] && extra+=("$s"); done < <(
    CMUX_CI_FLEET_CACHE_OFF=1 CMUX_FLEET_CAS_DERIVED_DATA="$dd" "$script" 2>/dev/null)
  # One Swift file per job wherever the cache is on: Xcode 27.2 crashes replaying a cached batch job's diagnostics
  # (cmux#77461). Here, not only from the checkout's fleet-compilation-cache.sh, which may predate the macros.
  extra+=('SWIFT_ENABLE_BATCH_MODE=$(CMUX_CI_SWIFT_BATCH_WHEN_CACHE_$(COMPILATION_CACHE_ENABLE_CACHING))'
          CMUX_CI_SWIFT_BATCH_WHEN_CACHE_YES=NO CMUX_CI_SWIFT_BATCH_WHEN_CACHE_NO=YES)
fi
tail=()
# A live code build links CmuxNextApp statically, so there is no framework to embed; Xcode 27.2 names the
# embed's source CmuxNextApp-product, which scripts/live-code/lib/xcodebuild-args.sh's exclusion missed.
if [[ "${{CMUX_LIVE_CODE_BUILD:-}}" == 1 ]]; then
  tail+=('EXCLUDED_SOURCE_FILE_NAMES=$(inherited) CmuxNextApp CmuxNextApp-product')
fi
exec "$real" "${{extra[@]}}" "$@" "${{tail[@]}}"
"""
    if not shim.is_file() or shim.read_text() != body:
        # Replaced whole, never rewritten in place: a build still running the old shim keeps reading its own copy.
        # A private name beside it (the noclobber guard, #78535), so two loops never write one temp file.
        fd, name = tempfile.mkstemp(prefix=".xcodebuild.", dir=shim.parent)
        with os.fdopen(fd, "w") as out:
            out.write(body)
        tmp = Path(name)
        tmp.chmod(0o755)
        tmp.replace(shim)


def ensure_shim(p, state) -> None:
    """The slot's shim as this loop.py writes it, before any build uses it. Only `setup` wrote it before, so a slot
    set up before a shim change kept the old one: one slot's still pointed at the per-Mac shared CAS after
    the move to one CAS per slot, and every push and lease there crashed SWBBuildService replaying another slot's
    diagnostics (2026-12-09). Once per process: write_shim rewrites only when the contents differ."""
    if state.get("_shim"):
        return
    write_shim(p, int(state.get("cores") or 6), live=state.get("build") == "live")
    state["_shim"] = True


# ============================================================ the slot's stable signing identity
# A side copy re-sealed ad hoc is a new app to macOS at every rebuild: its signature is only its cdhash, so the
# Screen Recording grant a person gave the slot's app (System Settings, Privacy & Security) stops applying, its
# next capture is denied and a prompt comes up with nobody to answer it. Each slot Mac gets one self-signed code
# signing certificate, made here on the Mac, in a keychain of its own; the side copy's outer seal signs with it
# (CMUX_SIDE_SIGN_IDENTITY, lib/adhoc-seal.sh), so its designated requirement (bundle id and certificate) stays the
# same across rebuilds and a grant given once keeps applying. The certificate has no team (no OU), so the copy
# still reads as unsigned to the daemon's install-key trust (CodeSigningTeam.current() is nil), as it did ad hoc.
# Nothing Apple issued is used or copied. The keychain password is made on the Mac, kept 0600 beside the keychain's
# folder, and never put on a command line or in a log: `security -i` reads it from stdin.
SIGN_KEYCHAIN = Path.home() / "Library/Keychains/cmux-slot-sign.keychain-db"
SIGN_SECRET = Path.home() / ".config/cmux-slot-sign/keychain-password"
SIGN_CN = "cmux slot dev signing"
SIGN_DAYS = 7300


def _security_stdin(lines: list[str], timeout: int = 60) -> subprocess.CompletedProcess:
    """`security -i` with LINES on stdin: a password in them never reaches argv or ps."""
    return subprocess.run(["security", "-i"], input="\n".join(lines) + "\n", capture_output=True, text=True,
                          timeout=timeout)


def _sign_secret() -> str:
    if SIGN_SECRET.is_file():
        return SIGN_SECRET.read_text().strip()
    import secrets
    SIGN_SECRET.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    os.chmod(SIGN_SECRET.parent, 0o700)
    value = secrets.token_hex(24)
    fd = os.open(str(SIGN_SECRET), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w") as fh:
        fh.write(value + "\n")
    return value


def _sign_hashes() -> list[str]:
    """SHA-1s of the code signing identities in the slot keychain (trusted or not: a self-signed one never is)."""
    res = subprocess.run(["security", "find-identity", "-p", "codesigning", str(SIGN_KEYCHAIN)],
                         capture_output=True, text=True, timeout=30)
    return re.findall(r"^\s*\d+\)\s+([0-9A-F]{40})\s+\"" + re.escape(SIGN_CN), res.stdout, re.M)


def _make_sign_cert(secret: str) -> None:
    """A self-signed code signing certificate and key, made with the system's openssl, imported for codesign only."""
    import secrets
    with tempfile.TemporaryDirectory(prefix="cmux-slot-sign.") as tmp:
        t = Path(tmp)
        os.chmod(tmp, 0o700)
        (t / "req.cnf").write_text(
            "[req]\ndistinguished_name=dn\nprompt=no\nx509_extensions=ext\n"
            f"[dn]\nCN={SIGN_CN}\n"
            "[ext]\nbasicConstraints=critical,CA:false\nkeyUsage=critical,digitalSignature\n"
            "extendedKeyUsage=critical,codeSigning\nsubjectKeyIdentifier=hash\n")
        run(["/usr/bin/openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", str(SIGN_DAYS),
             "-config", str(t / "req.cnf"), "-keyout", str(t / "key.pem"), "-out", str(t / "cert.pem")], timeout=60)
        p12pass = secrets.token_hex(16)
        (t / "p12pass").write_text(p12pass)
        run(["/usr/bin/openssl", "pkcs12", "-export", "-inkey", str(t / "key.pem"), "-in", str(t / "cert.pem"),
             "-name", SIGN_CN, "-out", str(t / "id.p12"), "-passout", f"file:{t / 'p12pass'}"], timeout=60)
        # -T: codesign reads the key without a dialog; the partition list does the same for apple tools.
        res = _security_stdin([f"import {shlex.quote(str(t / 'id.p12'))} -k {shlex.quote(str(SIGN_KEYCHAIN))} "
                               f"-f pkcs12 -P {p12pass} -T /usr/bin/codesign",
                               f"set-key-partition-list -S apple-tool:,apple:,codesign: -s -k {secret} "
                               f"{shlex.quote(str(SIGN_KEYCHAIN))}"])
        if res.returncode != 0 or "error" in (res.stdout + res.stderr).lower():
            raise RuntimeError(f"importing the slot signing identity failed: "
                               f"{(res.stderr or res.stdout).replace(secret, '***').replace(p12pass, '***')[-300:]}")


def slot_sign_identity() -> dict:
    """{"identity": SHA-1, "keychain": path} of this Mac's slot signing identity, made once and unlocked now, else
    {"error": why}. Never raises: a slot that cannot have one seals ad hoc, as before, and says so."""
    if sys.platform != "darwin" or os.environ.get("LOOP_SLOT_SIGN", "1") == "0":
        return {"error": "off (not macOS, or LOOP_SLOT_SIGN=0)"}
    try:
        secret = _sign_secret()
        kc = shlex.quote(str(SIGN_KEYCHAIN))
        if not SIGN_KEYCHAIN.exists():
            res = _security_stdin([f"create-keychain -p {secret} {kc}"])
            if not SIGN_KEYCHAIN.exists():
                return {"error": f"create-keychain failed: {(res.stderr or res.stdout).replace(secret, '***')[-200:]}"}
        # No auto-lock timeout and no lock on sleep: a lease's seal never meets a locked keychain mid-day.
        res = _security_stdin([f"unlock-keychain -p {secret} {kc}", f"set-keychain-settings {kc}"])
        if res.returncode != 0 or "error" in (res.stdout + res.stderr).lower():
            return {"error": f"unlocking {SIGN_KEYCHAIN.name} failed: "
                             f"{(res.stderr or res.stdout).replace(secret, '***')[-200:]}"}
        hashes = _sign_hashes()
        if not hashes:
            _make_sign_cert(secret)
            hashes = _sign_hashes()
        if not hashes:
            return {"error": f"no '{SIGN_CN}' identity in {SIGN_KEYCHAIN} after making one"}
        return {"identity": hashes[0], "keychain": str(SIGN_KEYCHAIN)}
    except Exception as e:  # noqa: BLE001 - signing ad hoc is the fallback, never a failed lease
        return {"error": f"{type(e).__name__}: {e}"[:300]}


def slot_sign_env() -> dict:
    """The env that has side-instance.sh seal the slot's copy with the stable identity, or {} (ad hoc)."""
    got = slot_sign_identity()
    if not got.get("identity"):
        log(f"slot signing identity: {got.get('error')}; the side copy is sealed ad hoc (a rebuild drops its "
            "Screen Recording grant)")
        return {}
    return {"CMUX_SIDE_SIGN_IDENTITY": got["identity"], "CMUX_SIDE_SIGN_KEYCHAIN": got["keychain"]}


# side-instance.sh verbs that seal a copy (make, and the spare, clone and rollback copies it keeps).
SEALING_SIDE_VERBS = ("make", "clone", "spare", "rollback")


def side(p, *args, check=True, timeout=600, touch=True) -> subprocess.CompletedProcess:
    """side-instance.sh for the slot. touch=False: a call that is not use (status's health ping), so the app's
    cli-used mark, which the idle bound reads, stays as it was."""
    env = None
    root = side_root(p)
    if root:
        env = dict(os.environ, CMUX_SIDE_ROOT=str(root))
    if not touch:
        env = dict(env or os.environ, CMUX_SIDE_NO_TOUCH="1")
    if args and args[0] in SEALING_SIDE_VERBS and (sign := slot_sign_env()):
        env = dict(env or os.environ, **sign)
    return run([str(p["checkout"] / "scripts/cmux-next/side-instance.sh"), *args], check=check, timeout=timeout,
               cwd=p["checkout"], env=env)


def volume_of(path: Path) -> int | None:
    """st_dev of PATH, or of its nearest existing parent."""
    for q in (path, *path.parents):
        try:
            return q.stat().st_dev
        except OSError:
            continue
    return None


def side_root(p) -> Path | None:
    """The side instance's root on the built app's own volume, when the default root is on another one: `make`
    copies the app with an APFS clone (cp -c), which fails across volumes, so it fell back to a full copy of the
    1.9 GB, 10k-file Debug app onto the Mac's system volume on every relaunch (an AWS slot's app lives on
    /Volumes/ephemeral0, its default root on a 99% full system volume): the relaunch phase took 100-213 s a push,
    7+ min under CI IO (2026-12-10). On one volume the clone is near instant and takes no space. None (the default
    root, so the copy's bundle id and grants stay) when both are on one volume, or LOOP_SIDE_ROOT=default."""
    if os.environ.get("LOOP_SIDE_ROOT") == "default" or os.environ.get("CMUX_SIDE_ROOT"):
        return None
    default = Path.home() / "Library/Application Support/cmux-side"
    app_dir = p["cache"] / "app"
    a, d = volume_of(app_dir), volume_of(default)
    if a is None or d is None or a == d:
        return None
    root = p["cache"].resolve() / "side-root"
    root.mkdir(parents=True, exist_ok=True)
    return root


def health(p, slot: str) -> dict:
    t = time.monotonic()
    if not (p["checkout"] / "scripts/cmux-next/side-instance.sh").is_file():
        # A slot whose first setup is still cloning: answering here keeps `status` of the host's other slots working
        # (it raised FileNotFoundError, and the whole host read unreachable).
        return {"ok": False, "detail": "no checkout yet (setup running)", "seconds": 0.0}
    res = side(p, "cli", side_name(slot), "--", "ping", check=False, timeout=30, touch=False)
    ok = res.returncode == 0 and "PONG" in (res.stdout or "").upper()
    detail = (res.stdout or res.stderr or "").strip().splitlines()
    return {"ok": ok, "detail": (detail[-1] if detail else "")[:200], "seconds": round(time.monotonic() - t, 2)}


# A git killed mid-write (an ssh drop, a lease's timeout) leaves .git/index.lock behind, and every later checkout in
# the slot then fails "Unable to create '.../index.lock': File exists" until a person removes it (2026-12-15, a fleet
# Mac: a 0-byte lock with no git process failed the next lease). git holds its lock file open while it writes, so a
# lock nobody has open and older than DEAD_LOCK_AGE_S is dead: it is moved aside (kept, never deleted) before git runs.
DEAD_LOCK_AGE_S = 30


def git_dir(checkout: Path) -> Path:
    dot = checkout / ".git"
    if dot.is_file():  # a worktree or submodule: "gitdir: PATH"
        text = dot.read_text(errors="replace").strip()
        if text.startswith("gitdir:"):
            target = Path(text[len("gitdir:"):].strip())
            return target if target.is_absolute() else (checkout / target).resolve()
    return dot


def lock_open(path: Path) -> bool:
    """Whether any process has PATH open (lsof); True when lsof cannot say, so an unknown lock is left alone."""
    try:
        done = subprocess.run(["lsof", "-t", "--", str(path)], capture_output=True, text=True, timeout=20)
    except (OSError, subprocess.TimeoutExpired):
        return True
    if done.stdout.strip():
        return True
    return done.returncode not in (0, 1)  # lsof exits 1 when nothing has it open


def clear_dead_index_lock(checkout: Path, now: float | None = None, is_open=lock_open) -> Path | None:
    """Move a dead index.lock aside; the new path, or None when there was none or it may be live."""
    lock = git_dir(checkout) / "index.lock"
    try:
        age = (time.time() if now is None else now) - lock.stat().st_mtime
    except OSError:
        return None
    if age < DEAD_LOCK_AGE_S or is_open(lock):
        return None
    aside = lock.with_name(f"index.lock.dead-{int(lock.stat().st_mtime)}")
    try:
        lock.rename(aside)
    except OSError:
        return None
    log(f"moved a dead {lock} ({int(age)} s old, no process has it open) to {aside.name}")
    return aside


def git(p, *args, check=True) -> str:
    clear_dead_index_lock(Path(p["checkout"]))
    return run(["git", "-C", str(p["checkout"]), *args], check=check).stdout.strip()


def ensure_checkout(p, branch: str | None) -> None:
    co = p["checkout"]
    if not (co / ".git").exists():
        co.parent.mkdir(parents=True, exist_ok=True)
        lean = os.environ.get("LOOP_CLONE") == "shared"
        if Path(FLEET_MIRROR).is_dir():
            # A lean slot keeps the mirror as its alternate (no copy of the 7 GB of objects); a full one dissociates.
            log(f"clone from the fleet mirror {FLEET_MIRROR}" + (", sharing its objects" if lean else ""))
            run(["git", "clone", "--reference", FLEET_MIRROR, *([] if lean else ["--dissociate"]), "--no-checkout",
                 "--branch", "feat-cmux-next", FLEET_MIRROR, str(co)], timeout=1800)
            git(p, "remote", "set-url", "origin", ORIGIN)
        else:
            log("no fleet mirror here: a blobless clone from GitHub")
            # HTTP/1.1: an HTTP/2 stream cancelled mid-pack ("curl 92 ... CANCEL") failed the clone and the checkout's
            # blob fetch alike; kept in the clone's config.
            run(["git", "-c", "http.version=HTTP/1.1", "clone", "--filter=blob:none", "--no-checkout",
                 "--config", "http.version=HTTP/1.1", "--branch", "feat-cmux-next", ORIGIN, str(co)], timeout=3600)
        git(p, "config", "receive.denyCurrentBranch", "ignore")
    # A push to the slot is offered only HEAD, its branch and refs/loop/*: the 52,594 refs/remotes and 1,399 tags a
    # clone of the fleet mirror carries made every client `git push` walk them all as haves (a warm slot,
    # 2026-12-12: 3.7 GB RSS after 11 min; 0.1 s and 21 MB once hidden). Existing slots get it too.
    if git(p, "config", "--get-all", "receive.hideRefs", check=False).split() != ["refs/remotes/", "refs/tags/"]:
        git(p, "config", "--unset-all", "receive.hideRefs", check=False)
        git(p, "config", "--add", "receive.hideRefs", "refs/remotes/")
        git(p, "config", "--add", "receive.hideRefs", "refs/tags/")
    if branch:
        run(["git", "-C", str(co), "fetch", "--no-recurse-submodules", "origin", f"+{branch}:refs/remotes/origin/{branch}"],
            timeout=600)
        sha = git(p, "rev-parse", f"refs/remotes/origin/{branch}")
        checkout_sha(p, sha)


def checkout_sha(p, sha: str) -> None:
    git(p, "checkout", "--force", "--quiet", "--detach", sha)
    sync_submodules(p)


SUBMODULES = ("ghostty", "ghostty-next", "homebrew-cmux")


def submodule_pins(p) -> dict[str, str]:
    """The commit HEAD pins for each submodule it has (an older commit may lack ghostty-next)."""
    pins = {}
    for name in SUBMODULES:
        pin = git(p, "rev-parse", "--verify", "--quiet", f"HEAD:{name}", check=False)
        if re.fullmatch(r"[0-9a-f]{40}", pin):
            pins[name] = pin
    return pins


def stale_submodules(p) -> list[str]:
    """Submodules whose checkout is not the commit HEAD pins: not checked out, or left at an older commit."""
    stale = []
    for name, pin in submodule_pins(p).items():
        sub = p["checkout"] / name
        # No .git of its own: rev-parse would answer for the superproject.
        have = ""
        if (sub / ".git").exists():
            have = run(["git", "-C", str(sub), "rev-parse", "HEAD"], check=False).stdout.strip()
        if have != pin:
            stale.append(name)
    return stale


def has_commit(repo: Path, sha: str) -> bool:
    return run(["git", "-C", str(repo), "cat-file", "-e", f"{sha}^{{commit}}"], check=False).returncode == 0


def sync_submodules(p) -> None:
    """Check out the submodules at HEAD's pins, from the host's fleet mirror when it has the pin.

    A mirror that lacks the pin is fetched from upstream first: a slot host outside the build fleet keeps a mirror
    nobody refreshes (one's ghostty-next.git stopped at 2026-12-05), the update failed quietly, ghostty-next stayed
    at the old commit, libghostty-vt came from the cache under the old tree's key, and every push failed with
    error[E0425] GHOSTTY_TERMINAL_OPT_RESIZE_ANCHORS_FRAME_BOTTOM (2026-12-10). A submodule still off its pin after the
    update is an error naming it, never a build against the wrong source."""
    co = p["checkout"]
    for name, pin in submodule_pins(p).items():
        mirror = Path(FLEET_SUBMODULES) / f"{name}.git"
        upstream = git(p, "config", "-f", ".gitmodules", f"submodule.{name}.url", check=False)
        if mirror.is_dir() and not has_commit(mirror, pin) and upstream:
            run(["git", "-C", str(mirror), "fetch", "--no-recurse-submodules", "--quiet", "--no-tags", upstream, pin], check=False, timeout=1200)
            if has_commit(mirror, pin):
                run(["git", "-C", str(mirror), "update-ref", f"refs/pins/{pin}", pin], check=False)
        if mirror.is_dir() and has_commit(mirror, pin):
            git(p, "config", f"submodule.{name}.url", str(mirror), check=False)
        elif upstream:
            git(p, "config", f"submodule.{name}.url", upstream, check=False)
    res = run(["git", "-C", str(co), "-c", "protocol.file.allow=always", "submodule", "update", "--init", "--quiet"],
              check=False, timeout=1200)
    if res.returncode != 0:
        # A Mac's fleet submodule mirror can lag the pinned commit ("not our ref"): the slot's ghostty-next stayed
        # empty and its cargo build failed on a missing build.zig. Fall back to the URLs in .gitmodules.
        log(f"submodules from the fleet mirror failed ({(res.stderr or '').strip()[-160:]}); from .gitmodules' URLs")
        git(p, "submodule", "sync", "--quiet", check=False)
        res = run(["git", "-C", str(co), "-c", "http.version=HTTP/1.1", "submodule", "update", "--init", "--quiet"],
                  check=False, timeout=1800)
    if stale := stale_submodules(p):
        tail = ((res.stderr or "") + (res.stdout or ""))[-1500:]
        raise RuntimeError(f"submodule(s) {', '.join(stale)} not at the commit HEAD pins after the update: {tail}")


def changed_files(p, old: str, new: str) -> list[tuple[str, str]]:
    out = git(p, "diff", "--name-status", "--no-renames", old, new)
    rows = []
    for line in out.splitlines():
        status, _, path = line.partition("\t")
        rows.append((status[:1], path))
    return rows


def live_swift_module(path: str) -> bool:
    """A Swift file of a CmuxNext module: Packages/<platform>/<package>/Sources/CmuxNext<Module>/..."""
    parts = path.split("/")
    if not path.endswith(".swift") or parts[0] != "Packages" or "Sources" not in parts:
        return False
    at = parts.index("Sources") + 1
    return at < len(parts) - 1 and parts[at].startswith("CmuxNext")


def inert(path: str) -> bool:
    return path.startswith(INERT_PREFIXES) or path.endswith(INERT_SUFFIXES) or path in INERT_FILES


def classify(rows: list[tuple[str, str]]) -> str:
    live = [r for r in rows if not inert(r[1])]
    if not live:
        return "none"
    if all(s == "M" and live_swift_module(f) for s, f in live):
        return "swift-live"
    # A Swift edit with a webviews edit: both live rungs, one after the other (each falls back to the rebuild).
    if (any(live_swift_module(f) for _, f in live) and any(f.startswith(WEB_LIVE_PREFIX) for _, f in live)
            and all((s == "M" and live_swift_module(f)) or (s in ("M", "A") and f.startswith(WEB_LIVE_PREFIX))
                    for s, f in live)):
        return "swift-web-live"
    if all(f.startswith("cmux-tui/") and (f.endswith(".rs") or f.endswith("Cargo.toml") or f.endswith("Cargo.lock"))
           for _, f in live):
        return "rust-swap"
    if all(s in ("M", "A") and f.startswith(WEB_LIVE_PREFIX) for s, f in live):
        return "web-live"
    return "rebuild"


def tree_input_specs(p) -> list[tuple[str, str]]:
    """(kind, path) of every cmux-tui tree-key input the checkout lists (cmux-tui-tree-inputs.txt)."""
    try:
        text = (p["checkout"] / "scripts/cmux-next/cmux-tui-tree-inputs.txt").read_text(encoding="utf-8")
    except OSError:
        return []
    specs = []
    for raw in text.splitlines():
        raw = raw.strip()
        if raw and not raw.startswith("#"):
            kind, _, path = raw.partition(" ")
            specs.append((kind, path.strip()))
    return specs


def tree_inputs_touched(p, files: list[str]) -> bool:
    """Whether any of these paths is a cmux-tui tree-key input (or under a tree input), as cmux-next's path routing
    tells own_tui (classify-pull-request-paths.sh). A checkout without the list counts every change as one."""
    specs = tree_input_specs(p)
    if not specs:
        return bool(files)
    return any(f == path or (kind == "tree" and f.startswith(path + "/")) for f in files for kind, path in specs)


def tree_key_substitute(p, env) -> tuple[str, str | None]:
    """Which cmux-tui tree the slot's build bundles: ("own", None) for HEAD's own published tree, ("same", key) for a
    published tree built from HEAD's Rust and recipes when HEAD's own is not published (pin-cmux-tui.sh
    same-daemon-key), ("none", None) when neither exists, so the daemons build here with cargo, and ("unknown",
    None) when that could not be read (an older checkout without the command, a read failure): the build then asks
    for HEAD's own tree, as before.

    A lane that adds a Settings string (and Swift and webviews, no Rust) has a tree key of its own: the key hashes
    Localizable.xcstrings.d, which cmux-tui's tests read, and is published only after it merges. resolve-acpmux.sh
    still found its acpmux in the commit-addressed cache, the slot took daemons=artifact, and the app build's
    cmux-tui fetch failed at once: "cmux-tui for this checkout's tree 5e448ed0... is not published ...
    CMUX_TUI_TREE_WAIT_SECONDS=0 does not wait for it" (lane/wallpaper-finder-picker at 09cffa0094e7, 2026-12-10).
    Its binaries are its base's tree 57af9b43's: the build bundles that published tree by key (CMUX_TUI_TREE_KEY),
    as CI's path routing tests such a pull request on the newest published tree (CMUX_TUI_TREE_BASE_FALLBACK)."""
    pin = p["checkout"] / "scripts/cmux-next/pin-cmux-tui.sh"
    if not pin.is_file():
        return "unknown", None
    # A lane cut before same-daemon-key existed has a pin script without it: the base's copy runs in its place,
    # beside the checkout's inputs list and key script (its script_dir), and is removed after.
    borrowed = None
    if "same-daemon-key)" not in pin.read_text(encoding="utf-8", errors="replace"):
        base = git(p, "show", f"refs/remotes/origin/{BASE_BRANCH}:scripts/cmux-next/pin-cmux-tui.sh", check=False)
        if "same-daemon-key)" not in (base or ""):
            return "unknown", None
        borrowed = pin = p["checkout"] / "scripts/cmux-next/.loop-base-pin-cmux-tui.sh"
        pin.write_text(base + "\n", encoding="utf-8")
    env = {k: v for k, v in env.items() if k not in ("CMUX_TUI_TREE_KEY", "GITHUB_OUTPUT", "GITHUB_STEP_SUMMARY")}
    try:
        res = run(["bash", str(pin), "same-daemon-key"], check=False, env=env, cwd=p["checkout"], timeout=240)
    except subprocess.TimeoutExpired:
        log("cmux-tui tree: same-daemon-key ran past 240 s; asking for HEAD's own tree")
        return "unknown", None
    finally:
        if borrowed:
            borrowed.unlink(missing_ok=True)
    why = (res.stderr or "").strip().splitlines()[-1:] or [""]
    key = (res.stdout or "").strip().splitlines()[-1:] or [""]
    if res.returncode == 0 and re.fullmatch(r"[0-9a-f]{40}", key[0]):
        log(f"cmux-tui tree: {why[0]}")
        return "same", key[0]
    if res.returncode == 3:
        return "own", None
    if res.returncode == 1:
        log(f"cmux-tui tree: {why[0]}; building the daemons here")
        return "none", None
    log(f"cmux-tui tree: same-daemon-key exit {res.returncode} ({why[0]}); asking for HEAD's own tree")
    return "unknown", None


def substitute_acpmux(p, env) -> str | None:
    """The acpmux of the substitute tree env names (CMUX_TUI_TREE_KEY), fetched and checksum-verified by
    pin-cmux-tui.sh fetch-acpmux; None when that fails."""
    pin = str(p["checkout"] / "scripts/cmux-next/pin-cmux-tui.sh")
    try:
        if run(["bash", pin, "fetch-acpmux"], check=False, env=env, cwd=p["checkout"], timeout=300).returncode:
            return None
        where = run(["bash", pin, "acpmux-path"], check=False, env=env, cwd=p["checkout"], timeout=60)
    except subprocess.TimeoutExpired:
        return None
    path = (where.stdout or "").strip()
    return path if where.returncode == 0 and path and os.access(path, os.X_OK) else None


def resolve_daemons(p, state, overlap: bool = False) -> str:
    """cmux-tui and acpmux for the checked-out tree: the cmux-tui artifacts workflow's published build when
    the tree has one (the audit, hq docs/findings/2026-12-05-xcode-ci-cache-audit.md: 56 of 100 Debug
    compiles rebuilt acpmux from source, 12 min a job), else this slot's own incremental cargo build: a lane's
    unpublished Rust has no artifact, and that build is the Rust edit's loop. Asked once per Rust change: a
    slot already on its own build, or on an artifact with no Rust change since, asks nothing (30 s saved).

    `local` is not sticky: a slot a lane's Rust push left on its own cargo build asks for the artifact again once
    the tree's Rust moves (keep-warm moving it back to feat-cmux-next). It was: every keep-warm after one Rust push
    built cmux-tui and acpmux from source at background priority, and on a loaded slot Mac that cargo build ran out
    its 3600 s bound (2026-12-08, state daemons=local, last error `cargo build ... timed out after 3600 seconds`)."""
    sha = git(p, "rev-parse", "HEAD")
    # Keyed by content: the cmux-tui source tree the slot's daemons were made from. A push whose cmux-tui tree is the
    # same (any lane that touches no Rust, merged onto the slot's base) keeps them as they are, with no artifact
    # lookup and no cargo run. Keyed by commit before, a lane's first push on cmux9s-mac-mini:a (2026-12-11, one
    # Swift file over the slot's base) still ran cargo for 232 s of its 414 s.
    tree = tui_tree(p, sha)
    if tree and state.get("daemons_tree") == tree and state.get("daemons") in ("local", "artifact") and (
            state["daemons"] == "artifact" or ((cargo_out(p) / "cmux-tui").is_file()
                                              and (cargo_out(p) / "acpmux").is_file())):
        return state["daemons"]
    resolved = _resolve_daemons(p, state, sha, overlap)
    if tree:
        state["daemons_tree"] = tree
    return resolved


def tui_tree(p, sha: str) -> str:
    """The git tree hash of cmux-tui/ at SHA: the daemons' whole source, so equal hashes mean equal daemons."""
    return git(p, "rev-parse", f"{sha}:cmux-tui", check=False).strip()


def _resolve_daemons(p, state, sha: str, overlap: bool) -> str:
    if state.get("daemons") == "local" and not rust_changed(p, state, sha):
        return "local"
    # Any tree input, not only Rust: a Settings string edit moves the tree key too, and an artifact slot that kept the
    # old answer then fetched a key nobody published (tree_key_substitute).
    if state.get("daemons") == "artifact" and state.get("built_sha") and not tree_inputs_touched(
            p, [f for _, f in changed_files(p, state["built_sha"], sha)]):
        return "artifact"
    env = build_env(p, dict(state, daemons=None, tui_key=None))
    verdict, key = tree_key_substitute(p, env)
    state.pop("tui_key", None)
    if key:
        state["tui_key"] = env["CMUX_TUI_TREE_KEY"] = key
    res = None
    if verdict != "none":
        try:
            res = run([str(p["checkout"] / "scripts/cmux-next/resolve-acpmux.sh"), "--repo", str(p["checkout"])],
                      check=False, env=env, cwd=p["checkout"], timeout=300)
        except subprocess.TimeoutExpired:
            # The published-acpmux fetch can sit past the bound (a slot Mac, 2026-12-16: a lease died with
            # "resolve-acpmux.sh timed out after 300 seconds" and no slot lease at all). A timeout is a miss: the
            # slot builds the daemons itself, as it does for any tree nobody published.
            log("resolve-acpmux timed out after 300 s; building the daemons locally")
            res = None
    state.pop("acpmux_bin", None)
    if (res is None or res.returncode != 0) and key and (bin_ := substitute_acpmux(p, env)):
        # build-acpmux.sh seeds its commit cache from this commit's own tree only, so a cold cache misses: the
        # substitute tree's acpmux goes to the build by path (CMUX_NEXT_ACPMUX_BIN), as resolve-acpmux.sh suggests.
        state["acpmux_bin"] = bin_
        res = subprocess.CompletedProcess([], 0, bin_, "")
    if res is not None and res.returncode == 0 and res.stdout.strip():
        state["daemons"] = "artifact"
    else:
        state.pop("tui_key", None)
        state.pop("acpmux_bin", None)
        state["daemons"] = "local"
        if overlap and overlap_supported(p):
            state["_cargo_job"] = CargoJob(p, state)
        else:
            cargo_build(p, state)
    return state["daemons"]


class CargoJob:
    """The daemons' cargo build running beside the app's xcodebuild instead of before it. A slot that tracks the
    tip has no published cmux-tui for a fresh tip (the artifacts run lags it by 20 or more commits), so every tip move
    with Rust in it built cmux-tui and acpmux here first, and only then the app: the daemons phase was 537-632 s ahead
    of a 488-554 s build on a warm Mac (2026-12-10, 6 keep-warm refreshes), the biggest cost of a clean refresh.
    The app build needs only the finished binary, in its Bundle cmux-tui phase near the end, and
    bundle-cmux-tui.sh waits for CMUX_NEXT_TUI_BIN_READY (this job's marker: "ok" or the error) before it copies
    CMUX_NEXT_TUI_BIN. LOOP_CARGO_OVERLAP=0 builds the daemons first, as before."""

    def __init__(self, p, state):
        self.ready = p["cache"] / "cargo-ready"
        self.ready.unlink(missing_ok=True)
        self.error: str | None = None
        self.seconds: float | None = None
        self.t = time.monotonic()
        self.thread = threading.Thread(target=self._run, args=(p, state), daemon=True)
        self.thread.start()

    def _run(self, p, state) -> None:
        try:
            cargo_build(p, state)
        except Exception as e:  # noqa: BLE001 - the app build's bundle phase and join() report it
            self.error = failure_text(str(e)) or type(e).__name__
        self.seconds = round(time.monotonic() - self.t, 2)
        self.ready.write_text("ok\n" if self.error is None else f"error: {self.error}\n")

    def join(self, timeout: float = 3700) -> float:
        self.thread.join(timeout)
        if self.thread.is_alive():
            raise RuntimeError(f"cargo build of the daemons still running after {timeout:g} s")
        if self.error:
            raise RuntimeError(self.error)
        return self.seconds or 0.0


CARGO_OVERLAP = os.environ.get("LOOP_CARGO_OVERLAP", "1") != "0"


def overlap_supported(p) -> bool:
    """Whether the checked-out tree's Bundle cmux-tui phase waits for CMUX_NEXT_TUI_BIN_READY: an older tree's would
    copy the previous binary while cargo still builds, so it gets the daemons-first order."""
    try:
        return "CMUX_NEXT_TUI_BIN_READY" in (p["checkout"] / "scripts/cmux-next/bundle-cmux-tui.sh").read_text()
    except OSError:
        return False


def join_cargo(state, phases) -> None:
    """Wait for an overlapped daemons build (see CargoJob) and record its own seconds as phases["cargo"]."""
    if job := state.pop("_cargo_job", None):
        phases["cargo"] = job.join()


RUST_INPUT = ("cmux-tui/",)


def rust_changed(p, state, sha: str) -> bool:
    """Whether cargo has anything to do: a .rs, Cargo.toml or Cargo.lock under cmux-tui/ changed since the sha this
    slot last built with cargo, or its binaries are missing."""
    if not (cargo_out(p) / "cmux-tui").is_file() or not (cargo_out(p) / "acpmux").is_file():
        return True
    built = (state.get("cargo") or {}).get(cargo_profile())
    if not built:
        return True
    if tui_tree(p, built) and tui_tree(p, built) == tui_tree(p, sha):
        return False
    files = git(p, "diff", "--name-only", built, sha, "--", "cmux-tui", check=False).splitlines()
    return any(f.endswith((".rs", "Cargo.toml", "Cargo.lock", "build.rs")) for f in files)


def pinned_commit(p, want: str) -> str | None:
    """The full SHA of commit `want` in the slot's checkout, fetched from origin by name when it is a full SHA the
    branch fetch did not bring; None when origin does not serve it."""
    def resolve() -> str | None:
        res = run(["git", "-C", str(p["checkout"]), "rev-parse", "--verify", "--quiet", f"{want}^{{commit}}"],
                  check=False)
        return res.stdout.strip() if res.returncode == 0 and res.stdout.strip() else None
    if found := resolve():
        return found
    if re.fullmatch(r"[0-9a-f]{40}", want):
        run(["git", "-C", str(p["checkout"]), "fetch", "--no-recurse-submodules", "origin", want],
            check=False, timeout=600)
        return resolve()
    return None


def install_head_cli(p, state) -> dict:
    """Make the slot's `cmux` CLI the CLI this checkout built, so a slot command is the head's: `cmux app inner` and
    every verb a PR adds. `side-instance.sh cli` runs the side instance's COPY of the app (`side-instance.sh path`),
    not the build product in state["app"], so the copy is the target that counts; the build product is kept in step.
    The first version wrote only the build product: the copy kept the base's CLI and a slot's `app inner` answered with
    the base's usage (2026-12-16)."""
    built = cargo_out(p) / "cmux-tui"
    if not built.is_file():
        return {"installed": False, "why": "no built cmux-tui"}
    apps = []
    if state.get("app"):
        apps.append(Path(state["app"]))
    try:
        copy = side(p, "path", side_name(state["slot"]), check=False, touch=False).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        copy = ""
    if copy and Path(copy) not in apps:
        apps.append(Path(copy))
    if not apps:
        return {"installed": False, "why": "no app"}
    out = {"installed": False, "targets": {}}
    for app in apps:
        target = app / "Contents/Resources/bin/cmux"
        try:
            if target.is_file() and target.stat().st_size == built.stat().st_size \
                    and subprocess.run(["cmp", "-s", str(built), str(target)]).returncode == 0:
                out["targets"][str(app)] = "already the head's build"
                continue
            tmp = target.with_name(".cmux.loop-new")
            shutil.copy2(built, tmp)
            os.replace(tmp, target)  # renamed over, as rust_swap does: a running process keeps its old inode
            out["targets"][str(app)] = f"installed {target.stat().st_size} bytes"
            out["installed"] = True
        except OSError as e:
            out["targets"][str(app)] = f"{type(e).__name__}: {e}"[:200]
    return out


def cargo_build(p, state, force: bool = False) -> float | None:
    """Incremental cargo build of the daemons; None when nothing Rust changed since the last one (skipped)."""
    sha = git(p, "rev-parse", "HEAD")
    if not force and not rust_changed(p, state, sha):
        return None
    budget_profile(p, [])
    t = time.monotonic()
    env = build_env(p, state)
    # JSON on stdout (every unit of the graph, fresh ones too), diagnostics rendered on stderr as before.
    argv = low_priority(["cargo", "build", "-j", str(jobs(state)), "--message-format=json-render-diagnostics",
                         "--profile", cargo_profile(), "-p", "cmux-tui", "-p", "acpmux", "--bins"], state)
    res = run(argv, check=False, cwd=p["checkout"] / "cmux-tui", env=env, timeout=3600)
    if res.returncode != 0:
        raise RuntimeError(failure_text(f"cargo build {process_exit(res.returncode)}: {res.stderr or ''}"))
    touch_live_units(cargo_out(p), res.stdout or "")
    state.setdefault("cargo", {})[cargo_profile()] = sha
    return round(time.monotonic() - t, 2)


UNIT_HASH = re.compile(r"-([0-9a-f]{16})(?=[./]|$)")
# touch_live_units' times, one line per marked build, newest last: budget_profile never drops an entry written at or
# after the oldest kept line, so the units of the last LIVE_BUILDS cargo builds survive, not only the last one's. A
# slot alternates trees (keep-warm's tip, then a pushed PR on an older base, then the tip again): with one mark, the
# push's build left the tip's units unmarked and the next build's budget dropped them (a warm Mac 2026-12-10:
# 'cargo try over 12 GiB: 380 least recently written entries', 12.0 GiB, then 202 crates recompiled, aws-lc-sys and
# bindgen among them; cargo 632 s for a push whose own Rust was unchanged).
LIVE_STAMP = ".loop-live-units"


def last_used(st: os.stat_result) -> float:
    """When a cargo entry was last written or marked live by touch_live_units (which sets only the access time)."""
    return max(st.st_mtime, st.st_atime)
LIVE_BUILDS = max(1, int(os.environ.get("LOOP_LIVE_BUILDS", "3")))


def touch_live_units(prof: Path, stdout: str) -> int:
    """Mark every unit the last cargo build used as just written, fresh ones included, so budget_profile's
    least-recently-written order drops stale units (an old PR's crates), never the dependency crates every build
    reuses: cargo writes a unit only when it compiles it, so a third-party crate built once read as the oldest
    entry and went first, and the next build recompiled the whole dependency tree (a warm Mac, 2026-12-10:
    'cargo try over 12 GiB: 28917 least recently written entries', 13.8 GiB dropped; daemons phases of
    239-1085 s a push). The mark is the access time only: cargo reads modification times, and a dependency's rlib
    in deps/ written newer than a build script's own output inside build/NAME-HASH/ (a directory entry, whose inner
    files the mark never reached) made cargo rerun every build script and recompile everything above it on every
    build (a warm Mac, 2026-12-14: 237 of 838 units, ring, aws-lc-sys and zstd-sys among them, rebuilt by two
    keep-warm builds 21 min apart with no Rust dependency change; cargo 445-563 s each). budget_profile and
    trim_stale_deps read the later of the two times. Returns the entries touched."""
    hashes: set[str] = set()
    for line in stdout.splitlines():
        if not line.startswith("{"):
            continue
        try:
            msg = json.loads(line)
        except ValueError:
            continue
        for path in [*(msg.get("filenames") or []), msg.get("out_dir") or "", msg.get("executable") or ""]:
            hashes.update(UNIT_HASH.findall(str(path)))
    if not hashes:
        return 0
    now = time.time()
    touched = 0
    for sub in PROFILE_CACHES:
        d = prof / sub
        if not d.is_dir():
            continue
        for e in os.scandir(d):
            m = UNIT_HASH.search(e.name)
            if m and m.group(1) in hashes:
                try:
                    st = e.stat(follow_symlinks=False)
                    os.utime(e.path, ns=(int(now * 1e9), st.st_mtime_ns), follow_symlinks=False)
                    touched += 1
                except OSError:
                    pass
    try:
        marks = [*live_marks(prof), now][-LIVE_BUILDS:]
        (prof / LIVE_STAMP).write_text("".join(f"{m}\n" for m in marks))
    except OSError:
        pass
    return touched


# Lines of a build's output kept, with the second they arrived, in history.jsonl's "marks": reload.sh's own
# "==> step" lines and the web bundle builders' "== NAME (N s)" lines. reload.sh times only what follows its
# log's opening ("reload succeeded in Ns"), so a push's "build" phase showed 951 s of which the log accounted
# for 269 s, and nothing said where the rest went.
MARK = re.compile(r"^(==> |== |web bundles |sync-app-runtime: |warning: )")


def run_marked(argv, out_path: Path, cwd=None, env=None, timeout=None) -> tuple[subprocess.CompletedProcess, list]:
    """run() for a build: stdout and stderr kept apart as run() keeps them, and every line also written to
    `out_path` as it arrives, prefixed with the seconds since the start (`+  12.3 `), so build.out reads as a
    timeline while the build runs and after. Returns the result and the MARK lines as [seconds, line]."""
    import threading
    t0 = time.monotonic()
    proc = subprocess.Popen(argv, cwd=cwd, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                            errors="replace", bufsize=1)
    lock = threading.Lock()
    kept: dict[str, list[str]] = {"out": [], "err": []}
    marks: list = []
    out_path.parent.mkdir(parents=True, exist_ok=True)
    with out_path.open("w") as fh:
        def pump(stream, name):
            for line in stream:
                at = round(time.monotonic() - t0, 1)
                with lock:
                    kept[name].append(line)
                    fh.write(f"+{at:7.1f} {line}" if line.endswith("\n") else f"+{at:7.1f} {line}\n")
                    fh.flush()
                    if MARK.match(line):
                        marks.append([at, line.rstrip()[:160]])
        readers = [threading.Thread(target=pump, args=(proc.stdout, "out"), daemon=True),
                   threading.Thread(target=pump, args=(proc.stderr, "err"), daemon=True)]
        for r in readers:
            r.start()
        try:
            proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
            raise
        finally:
            for r in readers:
                r.join(timeout=10)
    res = subprocess.CompletedProcess(argv, proc.returncode, "".join(kept["out"]), "".join(kept["err"]))
    return res, marks


def live_marks(prof: Path) -> list[float]:
    """touch_live_units' kept marks, oldest first (a one-line stamp from before LIVE_BUILDS reads as one mark)."""
    try:
        text = (prof / LIVE_STAMP).read_text()
    except OSError:
        return []
    marks = []
    for line in text.split():
        try:
            marks.append(float(line))
        except ValueError:
            continue
    return sorted(marks)[-LIVE_BUILDS:]


def live_since(prof: Path) -> float | None:
    """The oldest kept mark of the last LIVE_BUILDS marked builds: every unit one of them used was written at or
    after it. None before the first marked build."""
    marks = live_marks(prof)
    return marks[0] if marks else None


CAS_REMARK = re.compile(r"\bcache (hit|miss)\b", re.IGNORECASE)
# reload.sh names its log when it starts; "==> log: PATH" comes only from reload_finalize, which a build-only
# run may never print, and then the CAS counts were never read.
RELOAD_LOG = re.compile(r"^==> reload starting \(.*\blog: (.+)\)\s*$")


def cas_counts(log: Path) -> dict:
    """Compilation cache hits and misses from the build's diagnostic remarks."""
    hits = misses = 0
    try:
        with log.open(errors="replace") as fh:
            for line in fh:
                # Xcode 27.2 writes "note: Replay cache hit (in target ...)", "note: replay cache hit" and a bare
                # "Cache hit"; older remarks read "local cache hit for key: llvmcas://...". Only "cache hit for key"
                # was counted, so every Debug build reported 0/0.
                m = CAS_REMARK.search(line)
                if m and m.group(1).lower() == "hit":
                    hits += 1
                elif m:
                    misses += 1
    except OSError:
        pass
    return {"hits": hits, "misses": misses}


LAST_GOOD_DIR = "app-last-good"


def last_good_path(p, app: Path) -> Path:
    return p["cache"] / LAST_GOOD_DIR / app.name


def keep_last_good_app(p, state) -> None:
    """Before a rebuild: the slot's built app set aside as a copy-on-write clone (instant, no new blocks), and an
    app a killed build already lost put back. scripts/reload.sh removes the tagged app when its build fails ("a
    stale one must not survive a failed build"), so every failed keep-warm rebuild (disk admission, a compile
    error, a timeout: 72 on one Mac in a day) left a ready slot with no app, which status reads `unhealthy`
    ("built app is gone") until a rebuild finally passed, 10 to 30 min. Leo, 2026-12-14: "wtf? fix this asap"."""
    if not state.get("app"):
        return
    app = Path(str(state["app"]))
    keep = last_good_path(p, app)
    if not app.is_dir():
        restore_last_good_app(p, state)
        return
    shutil.rmtree(keep.parent, ignore_errors=True)
    keep.parent.mkdir(parents=True, exist_ok=True)
    done = subprocess.run(["cp", "-cR", str(app), str(keep)], capture_output=True, text=True)  # APFS clone
    if done.returncode != 0:
        try:
            shutil.copytree(app, keep, symlinks=True)  # no clone support: a plain copy
        except (OSError, shutil.Error):
            shutil.rmtree(keep.parent, ignore_errors=True)  # no copy, no promise: the build runs as it did


def restore_last_good_app(p, state) -> bool:
    """The app a failed rebuild lost, renamed back from the copy keep_last_good_app set aside."""
    if not state.get("app"):
        return False
    app = Path(str(state["app"]))
    keep = last_good_path(p, app)
    if app.exists() or not keep.is_dir():
        return False
    try:
        os.rename(keep, app)
    except OSError:
        return False
    log(f"restore: {app}: the rebuild failed, the last good app is back")
    return True


def live_build(p, state) -> str:
    """The slot's live code build; a build that fails leaves the slot's last good app where it was."""
    keep_last_good_app(p, state)
    try:
        app = live_build_run(p, state)
    except BaseException:
        restore_last_good_app(p, state)
        raise
    shutil.rmtree(p["cache"] / LAST_GOOD_DIR, ignore_errors=True)
    return app


def live_build_run(p, state) -> str:
    env = build_env(p, state)
    res, state["_marks"] = run_marked(low_priority([str(p["checkout"] / "scripts/live-code/build.sh"), str(p["build"]),
                                                    f"warm-{state['slot']}"], state),
                                      p["cache"] / "build.out", cwd=p["checkout"], env=env, timeout=5400)
    app = (res.stdout or "").strip().splitlines()[-1] if res.stdout and res.stdout.strip() else ""
    if res.returncode != 0 or not app or not Path(app).is_dir():
        raise app_build_error("live code build failed", res)
    state["cas"] = cas_counts(p["build"] / "xcodebuild.log")
    return app


def debug_build(p, state) -> str:
    """The slot's incremental Debug build (reload.sh build-only, app kept) in its own seat's DerivedData; the app's path."""
    env = build_env(p, state)
    # --keep-app: reload.sh keeps the tagged app there (a build-only run otherwise deletes it after validating).
    keep = p["cache"] / "app" / f"cmux warm-{state['slot']}.app"
    keep.parent.mkdir(parents=True, exist_ok=True)
    res, state["_marks"] = run_marked(low_priority([str(p["checkout"] / "scripts/reload.sh"), "--tag",
                                                    f"warm-{state['slot']}", "--build-only", "--keep-app", str(keep),
                                                    "--derived-data", str(p["dd_debug"])], state),
                                      p["cache"] / "build.out", cwd=p["checkout"], env=env, timeout=5400)
    text = (res.stdout or "") + (res.stderr or "")
    lines = text.splitlines()
    app = next((lines[i + 1].strip() for i, l in enumerate(lines) if l.startswith("App path:") and i + 1 < len(lines)), "")
    if not app and keep.is_dir() and res.returncode == 0:
        app = str(keep)
    if not app or not Path(app).is_dir():
        # Keep the Debug wrapper's error-only view so ordinary build output cannot
        # displace a prefixed diagnostic from the bounded history.
        raise app_build_error("Debug build failed", res, "\n".join(l for l in lines if "error" in l.lower()))
    log = next((l[len("==> log: "):].strip() for l in lines if l.startswith("==> log: ")), "") or next(
        (m.group(1).strip() for l in lines if (m := RELOAD_LOG.match(l))), "")
    if log:
        state["cas"] = cas_counts(Path(log))
    return app


def app_build(p, state) -> str:
    return live_build(p, state) if state.get("build") == "live" else debug_build(p, state)


def remake_side(p, state, app: str, placement: str, launch: bool = True) -> None:
    """The slot's side instance made anew from APP and launched; with launch=False (keep-warm's rebuild of a slot
    whose app quit while unleased, IDLE_RELEASE_S) made and left stopped, so a lease launches the new build."""
    name = side_name(state["slot"])
    # The slot's own build goes back in place: an earlier rollback is over (the build it put back stays in history).
    state.pop("rolled_back", None)
    side(p, "stop", name, check=False, timeout=120)
    live = ["--live-code"] if state.get("build") == "live" else []
    # --spare: a warm, sealed copy waits beside it, so `loop clone` forks the slot's build in about a second.
    side(p, "make", name, "--from", app, *live, "--spare", "--label", f"cmux warm {state['slot']}", timeout=600)
    # No slot host holds the agent account's password (cmux-ci run --sign-in agent keeps it on the submitting Mac), so
    # a slot's chat cannot start an agent: it gets a recorded chat to show instead (side-instance.sh seed-chat).
    # LOOP_SEED_CHAT=0 leaves the slot without one.
    if os.environ.get("LOOP_SEED_CHAT", "1") != "0":
        side(p, "seed-chat", name, check=False, timeout=60)
    if not launch:
        return
    side(p, "launch", name, f"--{placement}", timeout=300)
    state.pop("stopped", None)


def start_stopped(p, state, phases: dict) -> None:
    """A slot whose app quit while idle (stop_app) gets it back before a rung that needs it running (a Swift patch,
    a daemon swap, a web reload): the copy is already made, so this is a launch (about 4 s), not a rebuild."""
    if not state.get("stopped") or health(p, state["slot"])["ok"]:
        state.pop("stopped", None)
        return
    t = time.monotonic()
    side(p, "launch", side_name(state["slot"]), f"--{state.get('placement') or 'parked'}", check=False, timeout=300)
    wait_healthy(p, state["slot"], 60)
    phases["launch"] = round(time.monotonic() - t, 2)
    state.pop("stopped", None)
    live = side_live_dir(p, state)
    # Patches belong to the build they were compiled against: a remade copy starts from its own code.
    if live.is_dir():
        old = live / "old"
        old.mkdir(exist_ok=True)
        for f in live.glob("patch-*"):
            f.replace(old / f.name)


def side_live_dir(p, state) -> Path:
    path = side(p, "path", side_name(state["slot"]), check=False).stdout.strip()
    return Path(path).parent / "live-code" if path else Path("/nonexistent")


def wait_healthy(p, slot: str, deadline_s: float = 120) -> dict:
    end = time.monotonic() + deadline_s
    h = {"ok": False}
    while time.monotonic() < end:
        h = health(p, slot)
        if h["ok"]:
            return h
        time.sleep(0.2)
    return h


PATCH_LINE = re.compile(r"^patch\.py: (.+?\.dylib) lookup_s=")


def patch_name(line: str) -> str:
    """The patch's file stem from patch.py's summary line. Its path holds a space on every slot Mac (the side
    instance lives under ~/Library/Application Support/cmux-side), so a whitespace split named every patch
    "Application", the app's `applied patch-....dylib` line never matched, and every Swift push fell back to the
    full rebuild after 30 s (cmuxs-mac-mini-6:b 2026-12-11: the patch applied in 236 ms, the push took 734 s)."""
    m = PATCH_LINE.match(line)
    return Path(m.group(1)).stem if m else Path(line.split()[1]).stem


def read_live_log_since(log_path: Path, before_stat: os.stat_result | None) -> str:
    """Read UTF-8 text appended to live-code.log since before_stat using binary byte offsets.
    Handles multi-byte UTF-8 prefixes, partial writes, truncation, and log rotation."""
    try:
        with log_path.open("rb") as fh:
            cur = os.fstat(fh.fileno())
            if before_stat is not None:
                same_file = (cur.st_dev == before_stat.st_dev and cur.st_ino == before_stat.st_ino)
                offset = before_stat.st_size if (same_file and cur.st_size >= before_stat.st_size) else 0
            else:
                offset = 0
            if offset:
                fh.seek(offset)
            raw = fh.read()
    except OSError:
        return ""
    return raw.decode("utf-8", errors="replace")


def swift_patch(p, state, files: list[str]) -> dict:
    live = side_live_dir(p, state)
    log_path = live / "live-code.log"
    try:
        before_stat = log_path.stat()
    except OSError:
        before_stat = None
    res = run(["python3", str(p["checkout"] / "scripts/live-code/patch.py"), "--log", str(p["build"] / "xcodebuild.log"),
               "--live", str(live), "--jobs", str(state.get("cores") or 6),
               *[str(p["checkout"] / f) for f in files]], check=False, timeout=600, cwd=p["checkout"])
    line = next((l for l in (res.stdout + res.stderr).splitlines() if l.startswith("patch.py: ") and "total_s=" in l), "")
    if res.returncode != 0 or not line:
        return {"ok": False, "why": "compile: " + "\n".join((res.stderr or res.stdout).splitlines()[-15:])}
    name = patch_name(line)
    end = time.monotonic() + 30
    while time.monotonic() < end:
        text = read_live_log_since(log_path, before_stat)
        for l in text.splitlines():
            if name in l and "applied" in l:
                return {"ok": True, "patch": name, "detail": line}
            if name in l and "refused" in l:
                return {"ok": False, "why": l.strip()}
        time.sleep(0.05)
    return {"ok": False, "why": f"the app did not answer {name} in 30 s"}


def side_env(p, state, verb: str = "env") -> dict:
    """os.environ with the side instance's exports applied (`side-instance.sh env|cli-env NAME`)."""
    env = dict(os.environ)
    for line in side(p, verb, side_name(state["slot"])).stdout.splitlines():
        line = line.strip()
        if line.startswith("export "):
            # One export line can set several: `export A=x B=y\ z`.
            for word in shlex.split(line[len("export "):]):
                k, _, v = word.partition("=")
                env[k] = v
        elif line.startswith("unset "):
            for k in line[len("unset "):].split():
                env.pop(k, None)
    return env


# ------------------------------------------------------------ web: the slot's webviews dev server (RFD 0152, web row)


def web_port(slot: str) -> int:
    """One port per slot, clear of web-overlay.sh's 4200 default (a person's or another side instance's server)."""
    return 4310 + (sum(map(ord, slot)) % 80)


def web_env(p, state) -> dict:
    """web-overlay.sh pointed at this slot's side instance (`side-instance.sh env`: its CMUX_NEXT_CONFIG_FILE, so
    web-dev.json lands beside the copy's settings, never the Mac's own cmux, and its own web-slot state folder)."""
    env = side_env(p, state, "env")
    env["PATH"] = f"{Path.home()}/.local/bin:{TOOLCHAIN_BIN}:/opt/homebrew/bin:{env.get('PATH', '')}"
    return env


def web_up(state) -> bool:
    port = (state.get("web") or {}).get("port")
    if not port:
        return False
    import socket
    with socket.socket() as s:
        s.settimeout(1)
        return s.connect_ex(("127.0.0.1", int(port))) == 0


def web_server(p, state) -> dict:
    """Start (or keep) the slot's webviews dev server from its checkout and point the side instance at it: from then on
    a webviews/src/ change in the checkout shows by React Fast Refresh. Reuses a server already on the port."""
    t = time.monotonic()
    port = web_port(state["slot"])
    res = run([str(p["checkout"] / "scripts/cmux-next/web-overlay.sh"), "server", "--local", "--worktree",
               str(p["checkout"]), "--port", str(port)], check=False, env=web_env(p, state), cwd=p["checkout"],
              timeout=900)
    ok = res.returncode == 0
    state["web"] = {"port": port, "ok": ok, "ts": time.time()} if ok else {"port": None, "ok": False}
    tail = "\n".join(((res.stderr or "") + (res.stdout or "")).strip().splitlines()[-6:])
    return {"ok": ok, "port": port, "seconds": round(time.monotonic() - t, 2), "detail": tail[-800:]}


def web_off(p, state) -> None:
    if not state.get("web"):
        return
    run([str(p["checkout"] / "scripts/cmux-next/web-overlay.sh"), "off"], check=False, env=web_env(p, state),
        cwd=p["checkout"], timeout=120)
    state["web"] = None


def web_reload(p, state, files: list[str]) -> dict:
    """The checkout already holds the change; Vite's watcher sends the HMR update to every open page. Asking the dev
    server for each changed module waits until it has transformed it (the update is out), bounded at 30 s."""
    import urllib.request
    from concurrent.futures import ThreadPoolExecutor
    port = state["web"]["port"]
    t = time.monotonic()

    def wait_for_module(f: str) -> None:
        url = f"http://127.0.0.1:{port}/{f[len('webviews/'):]}"
        end = time.monotonic() + 30
        while time.monotonic() < end:
            try:
                with urllib.request.urlopen(url, timeout=10) as r:  # user-agent: loopback Vite dev server
                    r.read()
                return
            except OSError:
                time.sleep(0.2)
    if files:
        with ThreadPoolExecutor(max_workers=len(files)) as executor:
            list(executor.map(wait_for_module, files))
    return {"ok": True, "seconds": round(time.monotonic() - t, 2)}


# A self-accepting module only this check imports: rewriting it sends an HMR update no page applies, never a full
# reload. Kept out of git by the checkout's info/exclude, so snapshots and `git status` never see it.
WEB_CANARY = "webviews/src/cmux-slot-watch-canary.ts"
WEB_FRESH_S = 10.0  # the watcher sees a save in well under a second (`[cmux hot swap] ... watch 11-80` ms)


def web_canary_write(p, token: str) -> None:
    exclude = Path(git(p, "rev-parse", "--git-path", "info/exclude"))
    exclude = exclude if exclude.is_absolute() else p["checkout"] / exclude
    line = "/" + WEB_CANARY
    have = exclude.read_text().splitlines() if exclude.is_file() else []
    if line not in have:
        exclude.parent.mkdir(parents=True, exist_ok=True)
        with exclude.open("a") as fh:
            fh.write(("\n" if have and not exclude.read_text().endswith("\n") else "") + line + "\n")
    (p["checkout"] / WEB_CANARY).write_text(
        f'// Written by scripts/cmux-next/loop.py (web_fresh): proves the dev server sees this checkout.\n'
        f'export const slotPush = "{token}";\nif (import.meta.hot) import.meta.hot.accept();\n')


def web_served(port: int, timeout: float = 5) -> str:
    import urllib.request
    url = f"http://127.0.0.1:{port}/{WEB_CANARY[len('webviews/'):]}"
    try:
        with urllib.request.urlopen(url, timeout=timeout) as r:  # user-agent: loopback Vite dev server
            return r.read().decode("utf-8", "replace")
    except OSError as e:
        return f"<{e}>"


def web_fresh(p, state, sha: str, wait_s: float | None = None) -> dict:
    """Does the slot's dev server serve what the checkout holds now? Writes a canary module, has the server load it,
    rewrites it naming this push (sha and a nonce) and waits for the server to serve the new text. The first load can
    read the file itself; the second text only arrives through the server's watcher, the one path every pushed
    webviews/src edit takes. 2026-12-10: a warm slot's dev server stopped seeing file changes at a 09:23 checkout
    and served the old code for 87 minutes while every push and lease read ok, until a verify helper restarted it."""
    port = int((state.get("web") or {}).get("port") or 0)
    t = time.monotonic()
    nonce = f"{sha[:12]}-{os.getpid()}-{int(time.time() * 1000)}"
    web_canary_write(p, f"prime-{nonce}")
    web_served(port)
    web_canary_write(p, f"push-{nonce}")
    end = time.monotonic() + (WEB_FRESH_S if wait_s is None else wait_s)
    body = ""
    while True:
        body = web_served(port)
        if f"push-{nonce}" in body:
            return {"ok": True, "port": port, "sha": sha, "seconds": round(time.monotonic() - t, 2)}
        if time.monotonic() >= end:
            break
        time.sleep(0.1)
    seen = re.search(r'slotPush = "([^"]*)"', body)
    return {"ok": False, "port": port, "sha": sha, "seconds": round(time.monotonic() - t, 2),
            "served": seen.group(1) if seen else body.strip()[:200]}


def web_keep_log(p, state) -> str | None:
    """The stale server's own log, copied into the slot's cache before the restart truncates it: the incident's
    09:23 log was lost to the hand restart, so its cause stayed unread."""
    try:
        folder = side_env(p, state, "env").get("CMUX_WEB_SLOT_STATE_DIR")
        src = Path(folder) / "dev-server.log" if folder else None
        if not src or not src.is_file():
            return None
        dst = p["cache"] / f"web-stale-{time.strftime('%Y%m%d-%H%M%S')}.log"
        shutil.copy2(src, dst)
        for old in sorted(p["cache"].glob("web-stale-*.log"))[:-5]:  # the newest five
            old.unlink(missing_ok=True)
        return str(dst)
    except Exception as e:  # noqa: BLE001 - evidence only; the restart goes on
        log(f"slot-{state.get('slot')}: dev server log not kept: {e}")
        return None


def web_stop(p, state) -> None:
    """Stops the slot's dev server for a restart (`web-overlay.sh server off`: kills its process group). `web_off`'s
    `web-overlay.sh off` only sets web-dev.json's enabled to false and leaves the server running, so a start after it
    found the same tree on the port and reused the stale server ("already running")."""
    run([str(p["checkout"] / "scripts/cmux-next/web-overlay.sh"), "server", "off"], check=False,
        env=web_env(p, state), cwd=p["checkout"], timeout=120)
    state["web"] = None


def web_ensure_fresh(p, state, sha: str, out: dict, phases: dict) -> None:
    """After every push on a slot whose dev server runs: the server must serve the pushed commit. A stale one is
    restarted from the checkout and checked again; still stale, the push fails with why. A stale build is never shown
    silently (cmuxterm-hq docs/handbook/fallback-answers-as-success.md names this check as its detector)."""
    if not (state.get("web") or {}).get("port") or not (p["checkout"] / "webviews/package.json").is_file():
        return
    t = time.monotonic()
    first = web_fresh(p, state, sha) if web_up(state) else {"ok": False, "served": "no answer on the port"}
    if not first["ok"]:
        log(f"slot-{state['slot']}: dev server on :{(state.get('web') or {}).get('port')} is stale (served "
            f"{first.get('served')!r}, not this push's {sha[:12]}): restarting it")
        out["web_restarted"] = f"stale: served {first.get('served')!r}"[:300]
        if kept := web_keep_log(p, state):
            out["web_stale_log"] = kept
        web_stop(p, state)
        w = web_server(p, state)
        if not w["ok"]:
            phases["web_fresh"] = round(time.monotonic() - t, 2)
            raise RuntimeError(f"the slot's dev server served stale code and did not restart: {w['detail']}")
        first = web_fresh(p, state, sha)
    phases["web_fresh"] = round(time.monotonic() - t, 2)
    out["web_fresh"] = first
    if not first["ok"]:
        raise RuntimeError(f"the slot's dev server on :{first['port']} serves stale code even after a restart "
                           f"(served {first.get('served')!r}, not {sha[:12]}); the page would show an old build")
    state["web_sha"] = sha


def rust_swap(p, state) -> dict:
    sys.path.insert(0, str(p["checkout"] / "scripts/cmux-next"))
    import importlib.util
    spec = importlib.util.spec_from_file_location("rust_live", p["checkout"] / "scripts/cmux-next/rust-live.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    gen = p["rust"] / "gen" / time.strftime("%Y%m%d-%H%M%S")
    gen.mkdir(parents=True, exist_ok=True)
    staged = gen / "cmux-tui"
    shutil.copy2(cargo_out(p) / "cmux-tui", staged)
    env = side_env(p, state, "cli-env")
    os.environ.update({k: v for k, v in env.items()})
    for k in set(os.environ) - set(env):
        os.environ.pop(k, None)
    swapper = mod.Swapper(None, None, env=env, state=p["rust"])
    steps = swapper.swap({"cmux-tui": staged})
    return {"ok": True, "steps": steps}


def busy_text(slot: str | None, s: dict, now: float | None = None) -> str:
    """Who holds a slot's lock and what it does, for a refusal or a wait: "slot-a busy: lease NAME's setup (pid 123,
    since 18:05:10)". 2026-12-09: a holder's own push read only "slot busy (lease NAME)", as if another lane held it."""
    owner = str(s.get("owner") or "")
    if owner.startswith("lease "):
        what = f"{owner}'s setup"
    elif owner.startswith("setup"):
        what = owner
    elif owner == KEEP_WARM_OWNER:
        what = f"keep-warm's background build of {BASE_BRANCH}"
    elif owner:
        what = f"a push of {owner}"
    else:
        what = "another loop process"
    bits = []
    if s.get("busy_pid"):
        bits.append(f"pid {s['busy_pid']}")
    if s.get("busy_since"):
        since = float(s["busy_since"])
        bits.append(f"since {time.strftime('%H:%M:%S', time.localtime(since))}"
                    + (f", {int((now or time.time()) - since)} s" if now is not None else ""))
    return f"{f'slot-{slot}' if slot else 'slot'} busy: {what}" + (f" ({', '.join(bits)})" if bits else "")


class SlotBusy(SystemExit):
    """The slot's lock is held. Exits EXIT_BUSY; main() prints its JSON on stdout, where the client reads it."""

    def __init__(self, text: str, holder: dict):
        super().__init__(EXIT_BUSY)
        self.text, self.holder = text, holder

    def payload(self) -> dict:
        return {"ok": False, "busy": True, "error": self.text, "holder": self.holder}


class Busy:
    """The slot's lock. `wait_s` > 0 (a push by the lease's own holder) waits that long for it instead of refusing."""

    def __init__(self, p, state, owner: str, wait_s: float = 0, slot: str | None = None):
        self.p, self.state, self.owner, self.wait_s, self.slot = p, state, owner, wait_s, slot
        self.locked = False

    def holder(self) -> dict:
        held = load_state(self.p)
        return {k: held.get(k) for k in ("owner", "busy_pid", "busy_since")}

    def __enter__(self):
        if self.locked:
            return self
        self.p["cache"].mkdir(parents=True, exist_ok=True)
        self.fh = self.p["lock"].open("a")
        try:
            fcntl.flock(self.fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            holder = self.holder()
            text = busy_text(self.slot, holder, time.time())
            if self.wait_s <= 0:
                self.fh.close()
                raise SlotBusy(text, holder)
            log(f"waiting up to {int(self.wait_s)} s for {text.split(' busy: ', 1)[-1]}")
            deadline = time.monotonic() + self.wait_s
            while True:
                time.sleep(2)
                try:
                    fcntl.flock(self.fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    break
                except BlockingIOError:
                    if time.monotonic() >= deadline:
                        self.fh.close()
                        holder = self.holder()
                        raise SlotBusy(f"{busy_text(self.slot, holder, time.time())}; waited {int(self.wait_s)} s",
                                       holder)
            log("the slot is free; applying")
        self.locked = True
        # Only a group this process leads (keep-warm's setpgid): a verb started over Tailscale SSH sits in
        # tailscaled's own process group, and a kill of that pgid would reach every ssh session on the Mac.
        pgid = os.getpgid(0)
        self.state.update(busy=True, owner=self.owner, busy_since=time.time(), busy_pid=os.getpid(),
                          busy_pgid=pgid if pgid == os.getpid() else None)
        save_state(self.p, self.state)
        return self

    def __exit__(self, *exc):
        self.state.update(busy=False, busy_since=None, busy_pid=None, busy_pgid=None)
        save_state(self.p, self.state)
        fcntl.flock(self.fh, fcntl.LOCK_UN)
        self.locked = False


# ------------------------------------------------------------ leases
# The lease lives in its own file (lease.json beside state.json) under its own lock, so a build that holds the
# state in memory for an hour never writes an old lease back over a new one. No timer per lease: the 10-minute
# keep-warm drops lapsed ones (constant cost however many leases there are).


def lease_file(p) -> Path:
    return p["cache"] / "lease.json"


def read_lease(p) -> dict | None:
    try:
        return json.loads(lease_file(p).read_text()) or None
    except (OSError, ValueError):
        return None


def live_lease(p) -> dict | None:
    lease = read_lease(p)
    return lease if lease and (lease.get("expires_at") or 0) > time.time() else None


class LeaseLock:
    def __init__(self, p):
        self.p = p

    def __enter__(self):
        self.p["cache"].mkdir(parents=True, exist_ok=True)
        self.fh = (self.p["cache"] / "lease.lock").open("a")
        fcntl.flock(self.fh, fcntl.LOCK_EX)
        return self

    def __exit__(self, *exc):
        fcntl.flock(self.fh, fcntl.LOCK_UN)
        self.fh.close()


def write_lease(p, lease: dict | None) -> None:
    if lease is None:
        lease_file(p).unlink(missing_ok=True)
        return
    tmp = lease_file(p).with_suffix(".tmp")
    tmp.write_text(json.dumps(lease, indent=2))
    tmp.replace(lease_file(p))


# Leo, 2026-12-11: "go pls clean up after yourselves so youu're not sunning extraneous dev builds that dont need to be
# on." A lease that saw no use for its idle bound goes back to the pool, and a slot app no live lease is using quits
# (a lease or push starts it again: the launch is about 4 s). Use is the take, a push or build under the lease, a
# loop verb on the slot (shot, history, rollback, clone, `renew --touch`) or a call into the app's CLI
# (side-instance.sh cli marks cli-used; loop's own health ping does not). A plain renew is a heartbeat (warm-slot's
# beat), not use: before, `warm-slot beat -- sleep N` held a slot nobody looked at for hours. The bound comes with the
# lease (`lease --idle-release S`, tools/warm-slots.json keep_warm.idle_release_s), else this default; the 10-minute
# keep-warm applies it, so there is no timer per lease (constant cost).
IDLE_RELEASE_S = int(os.environ.get("LOOP_IDLE_RELEASE_S", "900"))
NOT_USE_OWNERS = (KEEP_WARM_OWNER, "refresh")


def side_dir(p, name: str) -> Path:
    return (side_root(p) or Path(os.environ.get("CMUX_SIDE_ROOT") or SIDE_ROOT)) / name


def cli_used(p, name: str) -> float | None:
    """When the side instance's CLI was last called by someone (side-instance.sh cli touches cli-used)."""
    try:
        return (side_dir(p, name) / "cli-used").stat().st_mtime
    except OSError:
        return None


def last_use(p, state: dict, lease: dict | None) -> float | None:
    """The newest sign that someone uses the slot: the lease's take and last use, a push or build that was not
    keep-warm's own, a call into its app's CLI, and the end of the last lease (a just-released slot is not idle)."""
    last = state.get("last") or {}
    marks = [(lease or {}).get("taken_at"), (lease or {}).get("used_at"), (state.get("released") or {}).get("ts"),
             (state.get("setup") or {}).get("ts"),
             None if last.get("owner") in NOT_USE_OWNERS else last.get("ts"), cli_used(p, side_name(state["slot"]))]
    marks = [m for m in marks if isinstance(m, (int, float))]
    return max(marks) if marks else None


def touch_lease(p) -> None:
    """Mark the live lease used now (a push, a loop verb, `renew --touch`)."""
    with LeaseLock(p):
        lease = live_lease(p)
        if lease:
            lease["used_at"] = time.time()
            write_lease(p, lease)


def copies_file(p) -> Path:
    return p["cache"] / "copies.json"


def read_copies(p) -> list[dict]:
    try:
        rows = json.loads(copies_file(p).read_text())
        return [r for r in rows if isinstance(r, dict) and r.get("name")] if isinstance(rows, list) else []
    except (OSError, ValueError):
        return []


def write_copies(p, rows: list[dict]) -> None:
    tmp = copies_file(p).with_suffix(".tmp")
    tmp.write_text(json.dumps(rows, indent=2))
    tmp.replace(copies_file(p))


def record_copy(p, name: str, lease: dict | None) -> None:
    """A side copy this loop launched (`loop clone --launch`): the lease it ran under, so that lease's end quits it."""
    with LeaseLock(p):
        rows = [r for r in read_copies(p) if r["name"] != name]
        rows.append({"name": name, "lease": (lease or {}).get("id"), "holder": (lease or {}).get("holder"),
                     "ts": time.time()})
        write_copies(p, rows)


def stop_app(p, state: dict, why: str, lease: dict | None = None) -> dict:
    """Quit the slot's side instance and the copies this loop launched under LEASE (or, with no lease, every copy it
    launched under a lease that is over, or with none, past the idle bound). Only what side-instance.sh recorded as
    this slot's copies (its own pid file and bundle), never another app. state["stopped"] says why; leases.jsonl
    keeps the row."""
    out: dict = {"slot": state.get("slot"), "why": why, "stopped": []}
    res = side(p, "stop", side_name(state["slot"]), check=False, timeout=120)
    if res.returncode == 0 and "not running" not in (res.stdout or ""):
        out["stopped"].append(side_name(state["slot"]))
    elif res.returncode:
        out["error"] = ((res.stderr or "") + (res.stdout or "")).strip()[-300:]
    with LeaseLock(p):
        held = live_lease(p)
        keep, gone = [], []
        for r in read_copies(p):
            ended = (r.get("lease") == (lease or {}).get("id") if lease else
                     (r.get("lease") and r.get("lease") != (held or {}).get("id")) or
                     (not r.get("lease") and time.time() - (r.get("ts") or 0) >= IDLE_RELEASE_S))
            (gone if ended else keep).append(r)
        write_copies(p, keep)
    for r in gone:
        res = side(p, "stop", r["name"], check=False, timeout=120)
        if res.returncode == 0 and "not running" not in (res.stdout or ""):
            out["stopped"].append(r["name"])
    web_off(p, state)
    state["stopped"] = {"ts": time.time(), "why": why, "lease": (lease or {}).get("id")}
    out["ts"] = state["stopped"]["ts"]
    with (p["cache"] / "leases.jsonl").open("a") as fh:
        fh.write(json.dumps({"event": "stop", **out, "lease": (lease or {}).get("id"),
                             "holder": (lease or {}).get("holder")}) + "\n")
    log(f"slot-{state.get('slot')}: {why}; stopped {', '.join(out['stopped']) or 'nothing (not running)'}")
    return out


def slot_building(p, state: dict) -> bool:
    """A push or build holds the slot's lock now (a busy mark nobody holds is a killed push: not building)."""
    if not state.get("busy") or not p["lock"].exists():
        return False
    with p["lock"].open("a") as fh:
        try:
            fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return True
        fcntl.flock(fh, fcntl.LOCK_UN)
    return False


def end_lease(p, lease: dict, why: str) -> dict:
    """A lease is over (released, lapsed, idle past its bound): its slot's app and copies quit. The caller already
    removed the lease under LeaseLock. The tip refresh that follows builds without launching."""
    state = load_state(p)
    state["released"] = {"ts": time.time(), "lease": lease.get("id"), "why": why}
    out = stop_app(p, state, why, lease)
    fresh = load_state(p)
    fresh.update(released=state["released"], stopped=state["stopped"], web=state.get("web"))
    save_state(p, fresh)
    return out


def lease_allows(lease: dict | None, lease_id: str | None, holder: str | None) -> bool:
    """Whether a change may run on a slot whose live lease is LEASE. A change that names a lease runs only under that
    lease, live on this slot's own record: a lapsed or unknown id may mean another holder has the slot now
    (2026-12-16: a push under a lease id that had lapsed minutes before, rebuilt the slot unrefused)."""
    if lease_id:
        return bool(lease) and lease_id == lease.get("id")
    return not lease or (bool(holder) and holder == lease.get("holder"))


def lease_refusal(p, slot: str, lease_id: str | None, verb: str) -> tuple[str, dict | None]:
    """Why lease_allows said no, and the live lease it names, both from one read of the slot's record: classifying the
    id from one read and naming the holder (or returning the lease) from an earlier one could say "not leased" while a
    new holder had just taken the slot, or name holder y beside x's lease."""
    held = read_lease(p)
    live = held if held and (held.get("expires_at") or 0) > time.time() else None
    return _lease_refusal_words(slot, held, live, lease_id, verb), live


def _lease_refusal_words(slot: str, held: dict | None, live: dict | None, lease_id: str | None, verb: str) -> str:
    if lease_id and not (live and live.get("id") == lease_id):
        why = ("lapsed at " + time.strftime("%H:%M:%SZ", time.gmtime(held.get("expires_at") or 0))
               if held and held.get("id") == lease_id else "unknown on this slot")
        return (f"lease {lease_id} is {why}; slot-{slot} is "
                + (f"leased to {live.get('holder')}" if live else "not leased") + "; lease it again")
    if not live:  # the lease that refused this lapsed or was released since: nothing holds the slot now
        return f"slot-{slot} was leased when checked and is not now; {verb} again"
    until = time.strftime("%H:%M:%SZ", time.gmtime(live.get("expires_at") or 0))
    return f"slot-{slot} is leased to {live.get('holder')} until {until}; {verb} with --lease ID"


def is_remote_prebuild(cmd: str, owner: str) -> bool:
    """Recognize the exact slot-side argv constructed by remote(), not arbitrary command text."""
    try:
        argv = shlex.split(cmd)
    except ValueError:
        return False
    match = re.fullmatch(r"prebuild pr/([0-9]+)", owner)
    if match is None or len(argv) != 8:
        return False
    interpreter, script, verb, action, slot_flag, _slot, pr_flag, pr = argv
    return bool(re.fullmatch(r"python3(?:\.[0-9]+)?", Path(interpreter).name)
                and re.search(r"(?:^|/)\.cache/cmux-loop/loop-[0-9a-f]{16}\.py$", script)
                and (verb, action, slot_flag, pr_flag, pr) == ("remote", "prebuild", "--slot", "--pr", match[1]))


def preempt_keep_warm(p, wait_s: float = 60) -> str | None:
    """A lease outranks keep-warm's background build: stop that build (its process group: the loop process, its
    xcodebuild or cargo and their compilers; incremental state survives a kill) and wait for the slot's lock. Only a
    keep-warm build is stopped, never a push or another lease."""
    import signal
    state = load_state(p)
    if not state.get("busy") or not yields(state.get("owner")):
        return None
    pid, pgid = state.get("busy_pid"), state.get("busy_pgid")
    if not pid or not pgid or pgid == os.getpgid(0):
        return None
    if sys.platform == "linux" and run is _DEFAULT_RUN and subprocess.run is _DEFAULT_SUBPROCESS_RUN:
        cmd = _linux_pid_command(int(pid))
    else:
        cmd = run(["ps", "-o", "command=", "-p", str(pid)], check=False, timeout=10).stdout
    if not ("loop" in cmd and ("keep-warm" in cmd or "--after-release" in cmd or "--owner prebuild" in cmd)):
        if not is_remote_prebuild(cmd, state["owner"]):
            return None
        try:
            if os.getpgid(int(pid)) != int(pgid):
                return None
        except OSError:
            return None
    # xcodebuild puts itself in a process group of its own, so the group alone misses it: the tree under the pid too.
    tree = descendants(int(pid))
    for target in tree:
        try:
            os.kill(target, signal.SIGTERM)
        except OSError:
            pass
    try:
        os.killpg(int(pgid), signal.SIGTERM)
    except OSError:
        pass
    end = time.monotonic() + wait_s
    while time.monotonic() < end:
        with p["lock"].open("a") as fh:
            try:
                fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
                fcntl.flock(fh, fcntl.LOCK_UN)
                return f"stopped keep-warm build {pid}"
            except BlockingIOError:
                time.sleep(0.5)
    for target in tree:
        try:
            os.kill(target, signal.SIGKILL)
        except OSError:
            pass
    time.sleep(1)
    return f"killed keep-warm build {pid}"


_DEFAULT_SUBPROCESS_RUN = subprocess.run
_DEFAULT_RUN = run
_DEFAULT_OS_LSTAT = os.lstat


def _linux_pid_command(pid: int, proc: str = "/proc") -> str:
    try:
        with open(f"{proc}/{pid}/cmdline", "rb") as fh:
            raw = fh.read()
    except OSError:
        return ""
    return raw.rstrip(b"\x00").replace(b"\x00", b" ").decode("utf-8", "replace")


def _linux_pid_ppid(proc: str = "/proc") -> dict[int, list[int]]:
    kids: dict[int, list[int]] = {}
    try:
        with os.scandir(proc) as it:
            for entry in it:
                name = entry.name
                if not name.isdigit():
                    continue
                try:
                    with open(f"{proc}/{name}/stat", "rb") as fh:
                        raw = fh.read()
                except OSError:
                    continue
                rparen = raw.rfind(b")")
                if rparen < 0:
                    continue
                fields = raw[rparen + 2:].split()
                if len(fields) >= 2 and fields[1].isdigit():
                    kids.setdefault(int(fields[1]), []).append(int(name))
    except OSError:
        return kids
    return kids


_BUILD_TOOL_NAMES = frozenset({"cargo", "rustc", "xcodebuild", "swift-frontend", "clang"})


def _linux_comm_running(names: frozenset[str] = _BUILD_TOOL_NAMES, proc: str = "/proc") -> bool:
    try:
        with os.scandir(proc) as it:
            for entry in it:
                name = entry.name
                if not name.isdigit():
                    continue
                try:
                    with open(f"{proc}/{name}/comm", "r", encoding="utf-8", errors="replace") as fh:
                        if fh.read().strip() in names:
                            return True
                except OSError:
                    pass
    except OSError:
        return False
    return False


def descendants(root: int) -> list[int]:
    """root and every process under it (by parent pid), children first."""
    if sys.platform == "linux" and run is _DEFAULT_RUN and subprocess.run is _DEFAULT_SUBPROCESS_RUN:
        kids = _linux_pid_ppid()
    else:
        rows = run(["ps", "-axo", "pid=,ppid="], check=False, timeout=10).stdout.split()
        kids = {}
        for pid, ppid in zip(rows[0::2], rows[1::2]):
            kids.setdefault(int(ppid), []).append(int(pid))
    out, todo = [], [root]
    while todo:
        cur = todo.pop()
        out.append(cur)
        todo.extend(kids.get(cur, []))
    return out[::-1]


def on_console_user() -> str:
    """The account whose session is on the physical console (IOConsoleUsers entry with kCGSSessionOnConsoleKey true,
    login done), "" at the login window or when ioreg does not answer.

    Not `stat /dev/console`: that names the last GUI login, and a hidden Screen Sharing login moves it while the
    build user keeps the console. The same read as bench_launch.console_user."""
    import plistlib
    done = run(["ioreg", "-n", "Root", "-d1", "-a"], check=False)
    try:
        data = plistlib.loads((done.stdout or "").encode("utf-8", "replace"))
    except Exception:  # noqa: BLE001 - an unreadable answer is "no console user", never a crash of status
        return ""
    entries = data[0] if isinstance(data, list) and data else data
    for entry in (entries or {}).get("IOConsoleUsers") or []:
        if entry.get("kCGSSessionOnConsoleKey") and entry.get("kCGSessionLoginDoneKey", True):
            name = entry.get("kCGSSessionUserNameKey") or ""
            return "" if name == "loginwindow" else str(name)
    return ""


def remote_setup(args) -> int:
    p = slot_paths(args.slot)
    state = load_state(p)
    if getattr(args, "size", None):
        write_host_env(args.size)
        os.environ.update(SIZES[args.size])
        apply_size_bounds()
        state["size"] = args.size
        if args.size == "lean":
            args.build = "live"  # one DerivedData seat: the one Swift edits patch
    state.update(slot=args.slot, cores=args.cores, ram_gb=args.ram_gb, placement=args.placement,
                 checkout=str(p["checkout"]), user=os.environ.get("USER"), build=args.build,
                 track=getattr(args, "track", None) or state.get("track") or "latest-ish")
    state["_idle"] = host_idle(state)
    install_keep_warm()
    phases = {}
    with Busy(p, state, f"setup by {os.environ.get('SSH_CLIENT', 'local').split()[0]}"):
        t = time.monotonic()
        console = on_console_user()
        sessions = run(["who"], check=False).stdout
        if f"{os.environ.get('USER')} " not in sessions or "console" not in sessions:
            raise SystemExit(f"loop setup: {os.environ.get('USER')} has no GUI login session here; a side instance needs one")
        state["console_user"] = console
        # The slot's stable signing identity, made once per Mac (slot_sign_identity): its side copy keeps one
        # signature across rebuilds, so a Screen Recording grant survives them.
        sign = slot_sign_identity()
        state["sign_identity"] = sign.get("identity") or None
        log(f"setup: slot signing identity {sign.get('identity') or 'none: ' + str(sign.get('error'))}")
        ensure_shim(p, state)
        # Fresh: no clone yet, or a first setup that died before its checkout finished (an ssh drop mid-clone left
        # a .git with no tree and no submodules, and every later setup then skipped the checkout and failed on
        # missing scripts, then on an empty ghostty-next, 2026-12-09). The tree's own copy of this
        # file is the mark of a finished checkout.
        fresh = not (p["checkout"] / ".git").exists() or not (p["checkout"] / "scripts/cmux-next/loop.py").is_file()
        ensure_checkout(p, args.branch if (args.branch and (fresh or args.branch != state.get("branch"))) else None)
        if fresh and not args.branch:
            # Latest-ish, as keep-warm and refresh pick: the newest feat-cmux-next commit whose cmux-tui is published,
            # so a new slot downloads its daemons instead of compiling them (the exact tip cost a cold slot a cargo
            # build of cmux-tui and acpmux before its first app, 2026-12-09).
            # The resolver is the tree's own script, so the tip's files come first (no submodules: cheap).
            tip = git(p, "rev-parse", f"refs/remotes/origin/{BASE_BRANCH}")
            git(p, "checkout", "--force", "--quiet", "--detach", tip)
            target = resolve_target(p, exact_tip=False)
            log(f"setup at {target['sha'][:12]} ({target['how']}{', ' + str(target.get('behind')) + ' behind the tip' if target.get('behind') else ''})")
            checkout_sha(p, target["sha"] or tip)
        elif not fresh:
            sync_submodules(p)  # idempotent and quick when they are in place; a setup that died left them empty
        if args.branch:
            state["branch"] = args.branch
        state["sha"] = git(p, "rev-parse", "HEAD")
        phases["checkout"] = round(time.monotonic() - t, 2)
        t = time.monotonic()
        need_build = state.get("built_sha") != state["sha"] or not Path(state.get("app") or "/nonexistent").is_dir()
        if need_build:
            try:
                require_disk_room(p, state, phases, owner="setup")
            except DiskAdmissionRefused as e:
                state["last"] = {"ok": False, "error": str(e), "ts": time.time(), "owner": "setup"}
                state["setup"] = {"phases": phases, "ts": time.time()}
                print(json.dumps({"slot": args.slot, "ok": False, "error": str(e), "phases": phases,
                                  "state": state}))
                return 1
        resolve_daemons(p, state, overlap=CARGO_OVERLAP and need_build)
        phases["daemons"] = round(time.monotonic() - t, 2)
        t = time.monotonic()
        try:
            if not (p["dd"] if args.build == "live" else p["dd_debug"]).exists():
                phases["restore_base"] = restore_base(p, state)
            if need_build:
                state["app"] = app_build(p, state)
                state["built_sha"] = state["sha"]
                state["patched"] = []
        finally:
            join_cargo(state, phases)
        phases["build"] = round(time.monotonic() - t, 2)
        snapshot_base(p, state)
        t = time.monotonic()
        h = health(p, args.slot)
        if need_build or not h["ok"]:
            remake_side(p, state, state["app"], args.placement)
            h = wait_healthy(p, args.slot)
        phases["side_instance"] = round(time.monotonic() - t, 2)
        state["health"] = h
        state["ready"] = h["ok"]
        state["setup"] = {"phases": phases, "ts": time.time()}
    out = {"slot": args.slot, "ok": h["ok"], "phases": phases, "cas": state.get("cas"), "health": h, "state": state}
    print(json.dumps(out) if args.json else json.dumps(out, indent=2))
    return 0 if h["ok"] else 1


def snapshot_base(p, state) -> None:
    """An APFS clone of this seat's DerivedData at a feat-cmux-next tip (base-SHA), so this seat can start
    over from the base instead of cold. A clone is warm only at the seat it was made at
    (hq docs/findings/2026-12-05-xcode-path-keyed-state.md); other seats get the base's work from the CAS."""
    tip = git(p, "rev-parse", "--verify", "--quiet", "refs/remotes/origin/feat-cmux-next", check=False)
    if not tip or state.get("built_sha") != tip:
        return
    snaps = p["cache"] / "snapshots"
    snaps.mkdir(exist_ok=True)
    seat = p["dd"] if state.get("build") == "live" else p["dd_debug"]
    target = snaps / f"base-{seat.name}-{tip[:12]}"
    if target.exists() or not seat.is_dir():
        return
    seat_bytes = tree_bytes(seat, require_complete=True)
    if not seat_bytes or seat_bytes > SNAPSHOT_CAP_GB * GIB:
        log(f"snapshot skipped for {seat}: size unknown or above {SNAPSHOT_CAP_GB:g} GiB")
        return
    if clone_derived_data(seat, target):
        # Keep the old clone until the replacement has been staged. A low-disk refusal or a failed APFS clone must
        # leave one usable base behind for the next setup.
        for old in snaps.glob(f"base-{seat.name}-*"):
            if old != target:
                drop(old, "superseded base snapshot", [])
                if old.exists():
                    return
        state["base_snapshot"] = str(target)


def clone_derived_data(source: Path, target: Path) -> bool:
    # The slot lock protects both callers. If a process died midway, reuse its staging slot.
    staged = target.parent / ".derived-data-stage"
    try:
        source_bytes = tree_bytes(source, require_complete=True)
        free = free_gb(target.parent)
        required = DISK_FLOOR_GB + source_bytes / GIB
        if source_bytes and free < required:
            log(f"could not clone DerivedData from {source}: only {free:.1f} GiB free; "
                f"needs {required:.1f} GiB to preserve the disk floor")
            return False
        if staged.exists():
            shutil.rmtree(staged)
        result = run(["cp", "-c", "-R", str(source), str(staged)], check=False, timeout=600)
        if result.returncode == 0 and staged.is_dir():
            staged.rename(target)
            return True
    except (OSError, subprocess.TimeoutExpired) as error:
        log(f"could not clone DerivedData from {source}: {error}")
    finally:
        if staged.is_dir():
            shutil.rmtree(staged, ignore_errors=True)
    return False


def restore_base(p, state) -> float:
    t = time.monotonic()
    seat = p["dd"] if state.get("build") == "live" else p["dd_debug"]
    snaps = sorted((p["cache"] / "snapshots").glob(f"base-{seat.name}-*"), key=lambda d: d.stat().st_mtime)
    if snaps and 0 < tree_bytes(snaps[-1], require_complete=True) <= SNAPSHOT_CAP_GB * GIB:
        clone_derived_data(snaps[-1], seat)
    return round(time.monotonic() - t, 2)


class CleanBuild(Exception):
    pass


class DiskAdmissionRefused(Exception):
    pass


def require_disk_room(p, state, phases: dict, *, owner: str) -> dict:
    """Trim the current slot while its Busy lock is held, then refuse a build that would start below its floor.
    keep-warm already warns under DISK_FLOOR_GB and builds down to DISK_STOP_GB (monitored by its stop watchdog), so
    admitting keep-warm above DISK_STOP_GB prevents lean 228 GiB minis at 30-39.9 GiB free from staying unhealthy."""
    t = time.monotonic()
    report: list = []
    trim_slot(p, report)
    trim_shared([p], report)
    free = free_gb()
    refuse_below = DISK_STOP_GB if owner == KEEP_WARM_OWNER else DISK_FLOOR_GB
    result = {"free_gb": round(free, 1), "floor_gb": DISK_FLOOR_GB, "low": free < DISK_FLOOR_GB,
              "trimmed": report}
    phases["disk"] = round(time.monotonic() - t, 2)
    state["disk"] = result
    if result["low"]:
        disk_alarm(free, report)
    if free < refuse_below:
        raise DiskAdmissionRefused(f"disk admission refused for {owner}: {free:.1f} GiB free, "
                                   f"under the {refuse_below:g} GiB floor after trimming")
    return result


def needs_clean(files: list[str]) -> list[str]:
    import fnmatch
    return [f for f in files if any(fnmatch.fnmatch(f, pat) or fnmatch.fnmatch(f.rsplit("/", 1)[-1], pat)
                                    for pat in CLEAN_BUILD)]


def remote_apply(args) -> int:
    """A push's apply. A lease holder's push (`push --lease ID`) keeps that lease alive while it builds: its holder
    waits on this build and cannot renew meanwhile, so a rebuild longer than the TTL lapsed the lease mid-push and
    the slot read free to everyone else (2026-12-16: a lease with a 600 s TTL lapsed at 17:16:42Z in its holder's
    rebuild that began 17:12:25Z). The lease's own setup (owner "lease ...") already beats in remote_lease."""
    p = slot_paths(args.slot)
    lease = live_lease(p) if getattr(args, "lease", None) else None
    if not (lease and lease.get("id") == args.lease and not str(getattr(args, "owner", "") or "").startswith("lease ")):
        return _remote_apply(args)
    stop = threading.Event()
    ttl = float(lease.get("ttl") or 600)
    beat = threading.Thread(target=keep_initial_lease, args=(p, dict(lease), ttl, stop), name="push-lease-beat",
                            daemon=True)
    beat.start()
    try:
        return _remote_apply(args)
    finally:
        stop.set()


def _remote_apply(args) -> int:
    # Read the pusher's bundle first, before any wait: ssh writes all of stdin before it reads our output.
    bundle_data = base64.b64decode(sys.stdin.read()) if getattr(args, "bundle_stdin", False) else None
    p = slot_paths(args.slot)
    state = load_state(p)
    if not state.get("ready") and not state.get("app"):
        print(json.dumps({"ok": False, "slot": args.slot, "error": "slot not set up; loop setup HOST"}))
        return 1
    phases: dict[str, float] = {}
    out: dict = {"slot": args.slot, "ok": False, "phases": phases}
    lease = live_lease(p)
    if not lease_allows(lease, getattr(args, "lease", None), getattr(args, "holder", None)):
        error, now_held = lease_refusal(p, args.slot, getattr(args, "lease", None), "push")
        out.update(error=error, lease=now_held)
        print(json.dumps(out))
        return EXIT_LEASED
    if lease:
        out["lease"] = lease.get("id")
    # A build no one waits on (keep-warm, `push --owner prebuild`, prebuild) never starts on a reserved Mac.
    if yields(getattr(args, "owner", None)) and (held := reservation_hold(lease.get("holder") if lease else None)):
        out.update(error=held, reservation=reservation())
        print(json.dumps(out))
        return EXIT_RESERVED
    T = time.monotonic()
    if args.background:
        os.environ["LOOP_BACKGROUND"] = "1"
    state["_idle"] = host_idle(state)
    out["priority"] = "full" if state["_idle"] else "low"
    if not state["_idle"] and lease and not args.background:
        # Someone waits on a lease's build and on its holder's pushes: it runs at normal priority on the slot's own
        # cores (the -j cap stays the slot's, RFD 0106), never niced under the host's CI. Niced at load 25-40 on a
        # 14-core CI Mac, a lease took 24 min at p50 and 52 at p95 (two slot Macs, 2026-12-09..10).
        state["_interactive"] = True
        out["priority"] = "slot-cores"
    # The lease's own holder waits for its lease's setup (or its own earlier push) to let go of the slot, never a
    # refusal (2026-12-09: a holder's push right after its lease built read "slot busy (lease NAME)"). The lease's
    # setup itself (owner "lease NAME") and everyone else keep the immediate refusal.
    owner = getattr(args, "owner", None) or args.branch or "?"
    holder_push = bool(lease) and not str(owner).startswith("lease ")
    # A new lease's setup behind the same holder's earlier lease's setup, still running (its client gave up, or the
    # lease was released and taken again): the holder waits for its own setup, never a refusal "slot busy (lease
    # NAME's setup)" (2026-12-16, a fleet Mac). Another holder's setup keeps the immediate refusal.
    own_setup = (bool(lease) and str(owner).startswith("lease ") and bool(load_state(p).get("busy"))
                 and load_state(p).get("owner") == owner)
    # A person's push outranks keep-warm's background rewarm, as a lease does: stop that build (its incremental
    # state survives) and take the slot, never a refusal (2026-12-10: two pushes right after a warm Mac's reboot
    # both died in 22-28 s on "slot-a busy: keep-warm's background build"). keep-warm's own refresh never preempts.
    t_wait = time.monotonic()
    if yields(owner) and os.getpgid(0) != os.getpid():
        # A build a lease may stop leads a process group of its own (as keep-warm's tick does), so busy_pgid names it
        # and preempt_keep_warm can stop it: warm-slot's reset push (`push feat-cmux-next --owner keep-warm`) runs
        # here over ssh, in sshd's group, and a lease was refused "busy" behind it (2026-12-16, two slots).
        try:
            os.setpgid(0, 0)
        except OSError:
            pass
    if not args.background and not yields(owner):
        out["preempted"] = preempt_keep_warm(p)
    with Busy(p, state, owner, wait_s=HOLDER_WAIT_S if holder_push or own_setup else (30 if out.get("preempted") else 0),
              slot=args.slot):
        try:
            # The wait for the slot's lock and the fetch, each its own phase: a push that waited 882 s for the
            # lease's own build showed no phase at all, only its total.
            if (waited := time.monotonic() - t_wait) >= 1:
                phases["wait"] = round(waited, 2)
            t = time.monotonic()
            fetch, want_sha, sha = args.fetch, args.want_sha, None
            if bundle_data is not None:
                sha, why = fetch_bundle(p, bundle_data, args.sha)
                phases["fetch"] = round(time.monotonic() - t, 2)
                out["via"] = "bundle"
                if not sha:
                    fetch, want_sha = getattr(args, "fallback_fetch", None), args.sha
                    out["via"], out["bundle_fallback"] = "origin", why
                    log(f"slot-{args.slot}: the bundle was not taken ({why}); "
                        + (f"fetching {fetch} from origin" if fetch else "no branch to fetch"))
                    if not fetch:
                        raise RuntimeError(f"the pushed bundle was not taken: {why}; push again")
            if sha:
                pass
            elif fetch:
                run(["git", "-C", str(p["checkout"]), "fetch", "--no-recurse-submodules", "origin",
                     f"+{fetch}:refs/remotes/origin/{fetch}"], timeout=600)
                phases["fetch"] = round(time.monotonic() - t, 2)
                out.setdefault("via", "origin")
                sha = git(p, "rev-parse", f"refs/remotes/origin/{fetch}")
                if want_sha and not sha.startswith(want_sha):
                    # The branch moved past the commit the push named: build that commit, never fail. It failed
                    # after the holder's wait instead. An ancestor of the new tip is already here; any other full
                    # SHA is fetched by name.
                    sha = pinned_commit(p, want_sha)
                    if not sha:
                        raise RuntimeError(f"origin/{fetch} moved past {want_sha[:12]}, which origin no "
                                           f"longer serves")
            else:
                sha = args.sha
            if onto_base_ref(args.branch):
                sha = onto_base(p, state, sha, out)
            out["sha"] = sha
            # A change to build config (Package.swift, the project, ...) takes the slot's rebuild rung, never a
            # refusal. The build still reuses the slot's warm DerivedData and Xcode's incremental planner. Keep the
            # project files in the result so callers can explain the rung without counting it as a cold/full build.
            project_files = needs_clean([f for _, f in changed_files(p, state["built_sha"], sha)])
            if project_files:
                out["project_files"] = project_files[:10]
                log(f"slot-{args.slot}: {', '.join(project_files[:3])} changed: rebuilding incrementally")
            if args.background:
                os.environ["LOOP_BACKGROUND"] = "1"
            old_pins = git(p, "ls-tree", "HEAD", *SUBMODULES, check=False)
            git(p, "checkout", "--force", "--quiet", "--detach", sha)
            # Also when the pins are unchanged but a checkout is off them (an earlier sync that failed).
            if git(p, "ls-tree", "HEAD", *SUBMODULES, check=False) != old_pins or stale_submodules(p):
                sync_submodules(p)
            state.update(sha=sha, branch=args.branch or state.get("branch"))
            out["sha"] = sha
            phases["checkout"] = round(time.monotonic() - t, 2)
            rows = changed_files(p, state["built_sha"], sha)
            rung = "rebuild" if args.rebuild or out.get("project_files") else classify(rows)
            built = built_app_commit(state)
            if rung != "rebuild" and built and built != state.get("built_sha") and not state.get("rolled_back"):
                # The slot's record said built_sha while its app was another commit's build, so a push read rung
                # "none" and reported applied while the app ran the old base (2026-12-16, a lease at 6446f6fa served
                # app 5a62d4d4). The app's own CMUXCommit decides: rebuild.
                out["stale_built_sha"] = {"recorded": state.get("built_sha"), "app": built}
                log(f"slot-{args.slot}: the app is {built[:12]}'s build, not {str(state.get('built_sha'))[:12]}: "
                    f"rebuilding")
                rung = "rebuild"
            if rung in ("swift-live", "swift-web-live") and state.get("build") != "live":
                # A Debug slot has no live code build to patch, so it switches to one, once, and keeps it: this push
                # builds the live code app, and the next Swift-only push patches it in seconds. Before, a Debug slot
                # (every slot: setup's --build defaults to debug) took a full rebuild for every Swift edit, and no
                # slot push had ever patched Swift (2026-12-10).
                state["build"] = "live"
                out["switched"] = "live"
                rung = "rebuild"
            # Rust edits since the build ride with Swift ones only by a rebuild.
            out["rung"] = rung
            out["files"] = len(rows)
            if rung == "none":
                # Only files no build reads changed: the running app is this commit's. Keeping the old built_sha made
                # every later push diff from it, so the next push's rung and onto_base base read a stale commit.
                state["built_sha"] = sha
            # keep-warm's own move to the tip leaves an app that quit while unleased stopped; anyone else's push
            # starts it.
            quiet = rung == "rebuild" and owner in NOT_USE_OWNERS and bool(state.get("stopped")) and not lease
            if rung != "rebuild":
                start_stopped(p, state, phases)
            web_after = rung == "swift-web-live"
            if web_after:
                rung = "swift-live"
            if state.get("rolled_back") and rung != "rebuild":
                # `loop rollback` put an earlier build in place, while the slot's build (and every rung's base) is still
                # built_sha: that build goes back first, a relaunch and no build, then the rung applies on it.
                t = time.monotonic()
                remake_side(p, state, state["app"], state.get("placement") or "parked")
                phases["unroll"] = round(time.monotonic() - t, 2)
            if rung == "swift-live":
                require_disk_room(p, state, phases, owner=owner)
                files = sorted(f for s, f in rows if s == "M" and live_swift_module(f))
                t = time.monotonic()
                res = swift_patch(p, state, files)
                phases["patch"] = round(time.monotonic() - t, 2)
                if res["ok"]:
                    out["patch"] = res.get("detail")
                    state["patched"] = files
                else:
                    out["fallback"] = res["why"][-600:]
                    rung = out["rung"] = "rebuild"
                if web_after and rung == "swift-live":
                    rung = "web-live"
                    out["rung"] = "swift-web-live"
            if rung == "rust-swap":
                require_disk_room(p, state, phases, owner=owner)
                state["daemons"] = "local"
                secs = cargo_build(p, state)
                phases["cargo"] = secs if secs is not None else 0.0
                t = time.monotonic()
                try:
                    res = rust_swap(p, state)
                    out["swap"] = res.get("steps")
                except Exception as e:  # noqa: BLE001 - any swap failure takes the rebuild
                    out["fallback"] = f"swap: {e}"[-600:]
                    rung = out["rung"] = "rebuild"
                phases["swap"] = round(time.monotonic() - t, 2)
            elif rung == "web-live":
                files = sorted(f for s, f in rows if f.startswith(WEB_LIVE_PREFIX))
                if not web_up(state):
                    w = web_server(p, state)
                    phases["web_server"] = w["seconds"]
                    if not w["ok"]:
                        out["fallback"] = f"web dev server: {w['detail']}"[-600:]
                        rung = out["rung"] = "rebuild"
                if rung == "web-live":
                    res = web_reload(p, state, files)
                    phases["web"] = res["seconds"]
                    if web_after:
                        rung = "swift-web-live"
            if rung == "rebuild":
                require_disk_room(p, state, phases, owner=owner)
                t = time.monotonic()
                resolve_daemons(p, state, overlap=CARGO_OVERLAP)
                phases["daemons"] = round(time.monotonic() - t, 2)
                t = time.monotonic()
                try:
                    app = app_build(p, state)
                finally:
                    join_cargo(state, phases)
                phases["build"] = round(time.monotonic() - t, 2)
                out["cas"] = state.get("cas")
                t = time.monotonic()
                remake_side(p, state, app, state.get("placement") or "parked", launch=not quiet)
                phases["relaunch"] = round(time.monotonic() - t, 2)
                state.update(app=app, built_sha=sha, patched=[])
            # Every rung, a rebuild included: the side instance's pages load from the dev server, so the push shows
            # only when that server serves the pushed commit.
            web_ensure_fresh(p, state, sha, out, phases)
            if quiet and rung == "rebuild":
                h = {"ok": True, "detail": "built; the app stays stopped until a lease or push (idle, unleased)"}
            else:
                t = time.monotonic()
                h = wait_healthy(p, args.slot, 120)
                phases["health"] = round(time.monotonic() - t, 2)
            out["health"] = h
            out["ok"] = h["ok"]
            out["app_path"] = state.get("app")
            if out["ok"]:
                out["cli"] = install_head_cli(p, state)
        except CleanBuild:
            pass
        except DiskAdmissionRefused as e:
            out["disk_refused"] = True
            out["error"] = str(e)
        except Exception as e:  # noqa: BLE001 - reported to the caller as JSON
            out["error"] = failure_text(str(e))
        out["total_s"] = out["seconds"] = round(time.monotonic() - T, 2)
        annotate_dev_build_receipt(out)
        out["mode"] = out.get("mode") or MODES.get(out.get("rung") or "", "incremental")
        previous = state.get("last") or {}
        state["last"] = {k: out.get(k) for k in ("sha", "rung", "mode", "ok", "phases", "total_s", "error")}
        # Why the push took its rung (history had only the rung, so a day of rebuilds could not say why).
        state["last"].update({k: out[k] for k in ("files", "project_files", "fallback", "switched", "onto_base",
                                                  "pr_head") if out.get(k)})
        state["last"]["ts"] = time.time()
        state["last"]["owner"] = getattr(args, "owner", None) or args.branch
        record_keep_warm_failure(state["last"], previous)
        if marks := state.pop("_marks", None):
            state["last"]["marks"] = marks
        state["health"] = out.get("health")
        with (p["cache"] / "history.jsonl").open("a") as fh:
            fh.write(json.dumps(state["last"]) + "\n")
        if lease and owner not in NOT_USE_OWNERS:
            touch_lease(p)  # the push's end is use: the idle bound counts from here, not from its start
        if out.get("ok") and out.get("rung") in UI_LEDGER_RUNGS:
            ui_ledger(out["total_s"], f"loop push {out['rung']}, slot {args.slot}", out["rung"], out.get("phases"))
    print(json.dumps(out))
    if out.get("needs_clean"):
        return EXIT_CLEAN
    return 0 if out["ok"] else 1


# A push the running app shows without a relaunch is one UI edit -> visible reading for NOW's speed chain
# (leo-workspace tools/now_speed_chain_source.py pools every host's ledger rows): the same {at, seconds} line
# scripts/live-code/live-mode.py writes for a save. Slot pushes wrote none, so the goal ui-edit-to-dev-10s read
# unknown while slots patched (2026-12-10).
UI_LEDGER = Path(os.environ.get("LOOP_UI_LEDGER", Path.home() / ".local/state/speed-chain/ui-edit-to-see.jsonl"))
UI_LEDGER_RUNGS = ("swift-live", "web-live", "swift-web-live")


def ui_ledger(seconds: float, source: str, rung: str | None = None, phases: dict | None = None) -> None:
    """One row per shown push. `rung` names the series (swift-live, web-live, swift-web-live) and `phases` the
    stage seconds the push already measured (patch, web_server, web, web_fresh, launch, swap), so one slow row
    says which stage was slow (a 26.4 s web-live row could not be split)."""
    try:
        UI_LEDGER.parent.mkdir(parents=True, exist_ok=True)
        at = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
        row = {"at": at, "seconds": round(float(seconds), 3), "source": source}
        if rung:
            row["rung"] = rung
        if phases:
            row["phases"] = {k: v for k, v in phases.items() if isinstance(v, (int, float))}
        with UI_LEDGER.open("a") as fh:
            fh.write(json.dumps(row) + "\n")
    except OSError:
        pass


KEEP_WARM_LABEL = "ai.manaflow.cmux-warm-keep"


def install_keep_warm() -> None:
    """A launchd agent of the slot user that runs `remote keep-warm` every 10 minutes (idempotent)."""
    stable = Path.home() / ".cache/cmux-loop/loop.py"
    stable.parent.mkdir(parents=True, exist_ok=True)
    if SCRIPT != stable:
        shutil.copy2(SCRIPT, stable)
    plist = Path.home() / f"Library/LaunchAgents/{KEEP_WARM_LABEL}.plist"
    python = shutil.which("python3") or "/usr/bin/python3"
    path = f"{Path.home()}/.local/bin:{TOOLCHAIN_BIN}:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    body = f"""<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>{KEEP_WARM_LABEL}</string>
<key>ProgramArguments</key><array><string>{python}</string><string>{stable}</string><string>remote</string><string>keep-warm</string></array>
<key>EnvironmentVariables</key><dict><key>PATH</key><string>{path}</string></dict>
<key>StartInterval</key><integer>600</integer>
<key>StandardOutPath</key><string>{Path.home()}/Library/Caches/cmux-warm/keep-warm.log</string>
<key>StandardErrorPath</key><string>{Path.home()}/Library/Caches/cmux-warm/keep-warm.log</string>
</dict></plist>
"""
    if plist.is_file() and plist.read_text() == body:
        return
    plist.parent.mkdir(parents=True, exist_ok=True)
    plist.write_text(body)
    uid = os.getuid()
    run(["launchctl", "bootout", f"gui/{uid}/{KEEP_WARM_LABEL}"], check=False)
    run(["launchctl", "bootstrap", f"gui/{uid}", str(plist)], check=False)


# Disk bounds: a slot's Mac filled to its last few hundred MiB and broke every build and test on it. Nothing the
# slot wrote had a size bound: the cargo target (two profiles, most of it incremental sessions), the per-Mac CAS,
# side-instance try-out copies (cmux-side/builds/*, pr-*) after their app quit, and a failed tip build retried
# every 10 minutes, each retry adding incremental sessions. keep-warm runs `trim_disk` first, every 10 minutes,
# and, under the floor, warns and still builds down to DISK_STOP_GB.
GIB = 1 << 30
# A speculative background build must not take a Mac under the fleet's free-disk floor: keep-warm filled a host from 39
# to 11.8 GiB free in about an hour (stopped at the old half-of-20 = 10 GiB bound, six times in 12 h). It starts above
# DISK_FLOOR_GB and stops at the fleet floor, so one build can take only the gap between them.
FLEET_FLOOR_GB = float(os.environ.get("LOOP_FLEET_FLOOR_GB") or 30)
DISK_FLOOR_GB = float(os.environ.get("LOOP_DISK_FLOOR_GB", "60"))
CARGO_CAP_GB = float(os.environ.get("LOOP_CARGO_CAP_GB", "40"))
CARGO_STALE_H = float(os.environ.get("LOOP_CARGO_STALE_H", "6"))
UNMARKED_KEEP_H = float(os.environ.get("LOOP_UNMARKED_KEEP_H", "24"))
CAS_CAP_GB = float(os.environ.get("LOOP_CAS_CAP_GB", "20"))
SNAPSHOT_CAP_GB = float(os.environ.get("LOOP_DERIVED_SNAPSHOT_CAP_GB", "16"))
INACTIVE_SEAT_KEEP_H = float(os.environ.get("LOOP_INACTIVE_DERIVED_KEEP_H", "24"))
TRY_KEEP_H = float(os.environ.get("LOOP_TRY_KEEP_H", "24"))
# 28, not 12: a full slot try profile regrows to 20+ GiB in every tip build, so a 12 GiB cap dropped 9-10 GiB of
# units at each pass (a slot Mac keep-warm.log, 2026-12-15: cargo try over 12 GiB: 1450 least recently
# written entries, 9.9 GiB) and the next cargo took 835-2313 s (20 builds, median ~1250 s) against the 300 s
# edit-to-running target. Under CARGO_CAP_GB (40), above a lean slot own 16.
PROFILE_CAP_GB = float(os.environ.get("LOOP_PROFILE_CAP_GB", "28"))
# Xcode's build database keeps a key set per configured target hash and never drops the old ones: a slot Mac,
# 2026-12-12, dd-live's build.db at 5.7 GB (191,327 keys), grown by a link flag that changed per symbol set
# (live-code/build.sh now alternates two names). Over the cap, XCBuildData goes; the next build plans again.
BUILD_DB_CAP_GB = float(os.environ.get("LOOP_BUILD_DB_CAP_GB", "2"))
SIDE_ROOT = Path.home() / "Library/Application Support/cmux-side"
ALARM_LOG = Path.home() / "Library/Caches/cmux-warm/disk-alarm.jsonl"
# The floor gates only the start of a keep-warm build; one build can then grow the slot by tens of GiB, and a
# disk cleaner cannot reclaim units the build holds open. While it runs, keep-warm's own build stops when the
# volume falls under this bound (default half the floor, never under the fleet floor).
DISK_STOP_GB = float(os.environ.get("LOOP_DISK_STOP_GB") or max(DISK_FLOOR_GB / 2, FLEET_FLOOR_GB))


def apply_size_bounds() -> None:
    """Re-read the disk bounds after setup --size changed the environment in this same run."""
    global DISK_FLOOR_GB, CARGO_CAP_GB, CAS_CAP_GB, SNAPSHOT_CAP_GB, PROFILE_CAP_GB, INACTIVE_SEAT_KEEP_H, DISK_STOP_GB
    DISK_FLOOR_GB = float(os.environ.get("LOOP_DISK_FLOOR_GB", "60"))
    DISK_STOP_GB = float(os.environ.get("LOOP_DISK_STOP_GB") or max(DISK_FLOOR_GB / 2, FLEET_FLOOR_GB))
    CARGO_CAP_GB = float(os.environ.get("LOOP_CARGO_CAP_GB", "40"))
    CAS_CAP_GB = float(os.environ.get("LOOP_CAS_CAP_GB", "20"))
    SNAPSHOT_CAP_GB = float(os.environ.get("LOOP_DERIVED_SNAPSHOT_CAP_GB", "16"))
    PROFILE_CAP_GB = float(os.environ.get("LOOP_PROFILE_CAP_GB", "28"))
    INACTIVE_SEAT_KEEP_H = float(os.environ.get("LOOP_INACTIVE_DERIVED_KEEP_H", "24"))


def free_gb(path: Path | None = None) -> float:
    """Free space on the volume the slots live on: ~/Library/Caches/cmux-warm, followed through a symlink (a Mac
    may keep its slots on a larger instance volume such as /Volumes/ephemeral0, its system volume being the full one)."""
    if path is None:
        root = Path.home() / "Library/Caches/cmux-warm"
        path = root.resolve() if root.exists() else Path.home()
    return shutil.disk_usage(path).free / GIB


def tree_bytes(path: Path, *, require_complete: bool = False) -> int:
    """Allocated bytes under path (du -sk: APFS clones and sparse files counted as du counts them)."""
    if not path.exists():
        return 0
    try:
        out = run(["du", "-sk", str(path)], check=False, timeout=900)
        if require_complete and out.returncode != 0:
            return 0
        return int(out.stdout.split()[0]) * 1024
    except (IndexError, ValueError, subprocess.TimeoutExpired):
        return 0


def held(path: Path) -> bool:
    """A process runs from under path or has a file open there (unsure counts as held)."""
    if run(["pgrep", "-f", str(path)], check=False).returncode == 0:
        return True
    try:
        r = run(["lsof", "-t", "+D", str(path)], check=False, timeout=300)
    except subprocess.TimeoutExpired:
        return True
    return bool(r.stdout.strip()) or r.returncode not in (0, 1)


def builds_running() -> bool:
    if sys.platform == "linux" and run is _DEFAULT_RUN and subprocess.run is _DEFAULT_SUBPROCESS_RUN:
        return _linux_comm_running()
    return run(["pgrep", "-x", "cargo|rustc|xcodebuild|swift-frontend|clang"], check=False, timeout=10).returncode == 0


def drop(path: Path, why: str, report: list) -> None:
    """Delete a cache dir the slot made: renamed aside first, so a reader never sees half a tree."""
    size = tree_bytes(path)
    aside = path.with_name(f".{path.name}.trim-{os.getpid()}")
    try:
        path.rename(aside)
    except OSError as e:
        report.append({"path": str(path), "error": str(e)})
        return
    if aside.is_dir() and not aside.is_symlink():
        shutil.rmtree(aside, ignore_errors=True)
    else:
        aside.unlink(missing_ok=True)
    report.append({"path": str(path), "gb": round(size / GIB, 2), "why": why})
    log(f"trim: {path} ({size / GIB:.1f} GiB): {why}")


def trim_cargo(p, report: list) -> None:
    """Over LOOP_CARGO_CAP_GB: incremental sessions go first (cargo redoes them), then profiles the loop does not
    build (a hand build's `debug` beside the loop's `try`), oldest first."""
    target = p["cargo"]
    if not target.is_dir() or tree_bytes(target) <= CARGO_CAP_GB * GIB:
        return
    own = cargo_out(p).name
    incr = sorted(target.glob("*/incremental"), key=lambda d: d.stat().st_mtime)
    others = sorted((d for d in target.iterdir() if d.is_dir() and d.name != own and (d / "deps").is_dir()),
                    key=lambda d: d.stat().st_mtime)
    for d in incr + others:
        if tree_bytes(target) <= CARGO_CAP_GB * GIB:
            return
        if d.exists():
            drop(d, f"cargo target over {CARGO_CAP_GB:g} GiB", report)
    if tree_bytes(target) > CARGO_CAP_GB * GIB:
        trim_stale_deps(target / own / "deps", report)


def trim_stale_deps(deps: Path, report: list) -> None:
    """Still over the cap with only the loop's own profile left: its deps/ keeps every rebuild's artifacts under a
    new hash and never drops the old ones (a slot's `try/deps` was most of its cargo target). Artifacts no build
    wrote for LOOP_CARGO_STALE_H go, moved aside as one folder and dropped like any other trim; a later build
    remakes any it still needs."""
    if not deps.is_dir():
        return
    cutoff = time.time() - CARGO_STALE_H * 3600
    aside = deps.with_name(f".deps-stale-{os.getpid()}")
    moved = 0
    try:
        aside.mkdir(exist_ok=True)
        for e in os.scandir(deps):
            try:
                if e.is_file(follow_symlinks=False) and last_used(e.stat(follow_symlinks=False)) < cutoff:
                    os.rename(e.path, aside / e.name)
                    moved += 1
            except OSError:
                continue
    except OSError as e:
        report.append({"path": str(deps), "error": str(e)})
        return
    if moved:
        drop(aside, f"cargo target over {CARGO_CAP_GB:g} GiB: {moved} deps artifacts unwritten for {CARGO_STALE_H:g} h",
             report)
    else:
        aside.rmdir()


PROFILE_CACHES = ("deps", "incremental", "build", ".fingerprint", "examples")


def inode_blocks(st: os.stat_result, seen: set | None) -> int:
    """st's allocated bytes, or 0 when another hard link to the same inode was already counted in SEEN."""
    if seen is not None and st.st_nlink > 1:
        key = (st.st_dev, st.st_ino)
        if key in seen:
            return 0
        seen.add(key)
    return st.st_blocks * 512


def entry_bytes(path: Path, seen: set | None = None) -> int:
    """Allocated bytes of one file or tree (st_blocks, as du counts), without a du process per entry. With SEEN, a
    file with more than one hard link counts once across every call that shares SEEN, as du counts it: rustc links
    an object of incremental/ into deps/ and the fleet's dedupe links identical files, so a try/ that du put at 13.2
    GiB summed to 46.5 GiB per link (a slot Mac, 2026-12-14: 485029 linked files in deps/), every keep-warm pass
    logged \"34.8 GiB after the trim, over 12 GiB\" and dropped 11.7 GiB of units the next build compiled again."""
    try:
        st = path.lstat()
    except OSError:
        return 0
    if not path.is_dir() or path.is_symlink():
        return inode_blocks(st, seen)
    use_entry_stat = os.lstat is _DEFAULT_OS_LSTAT
    total = 0
    stack = [os.fspath(path)]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    try:
                        st = entry.stat(follow_symlinks=False) if use_entry_stat else os.lstat(entry.path)
                        total += inode_blocks(st, seen)
                        if entry.is_dir(follow_symlinks=False):
                            stack.append(entry.path)
                    except OSError:
                        pass
        except OSError:
            pass
    return total


RCGU_STALE_S = 900


def prune_stale_objects(prof: Path, report: list) -> int:
    """Drop codegen objects (`<crate>-<hash>.<cgu>.rcgu.o`) older builds of a unit left in deps/. macOS keeps debug
    info unpacked, so each incremental rebuild of a local crate writes new objects under the same unit hash and never
    removes the old ones; touch_live_units marks a live unit by hash, so every stale object of it read as live too and
    budget_profile could free nothing (a slot Mac 2026-12-13: try/deps 24.4 GiB, 19.0 GiB of .rcgu.o in 168171 files,
    16.6 GiB of them stale). Birth time survives the live mark's utime: an object born more than RCGU_STALE_S before
    the unit's newest rlib/rmeta/binary, with no hard link left in incremental/, is from an older build and no link
    reads it. Skipped while a cargo build holds
    the profile lock, and where the filesystem reports no birth time. Returns the bytes freed."""
    deps = prof / "deps"
    if not deps.is_dir():
        return 0
    try:
        lock = os.open(prof / ".cargo-lock", os.O_RDWR)
    except OSError:
        lock = None
    try:
        if lock is not None:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError:
                return 0
        anchors: dict[str, float] = {}
        objects: list[tuple[str, float, int, int, str]] = []
        for e in os.scandir(deps):
            m = re.match(r"^(?:lib)?(.+?-[0-9a-f]{16})(\..*)?$", e.name)
            if not m:
                continue
            try:
                st = e.stat(follow_symlinks=False)
            except OSError:
                continue
            born = getattr(st, "st_birthtime", None)
            if born is None:
                return 0
            unit = m.group(1)
            if e.name.endswith(".rcgu.o"):
                objects.append((unit, born, st.st_blocks * 512, st.st_nlink, e.path))
            elif e.name.endswith(".d"):
                continue
            else:
                anchors[unit] = max(anchors.get(unit, 0.0), born)
        # A current object rustc reused from incremental/ is a hard link (nlink > 1) whose birth time is the build that
        # first wrote it: never stale. On the slot Mac every old object had nlink 1.
        stale = [(b, path) for unit, born, b, nlink, path in objects
                 if nlink == 1 and unit in anchors and born < anchors[unit] - RCGU_STALE_S]
        if not stale:
            return 0
        aside = prof / f".stale-objects-{os.getpid()}"
        aside.mkdir(exist_ok=True)
        moved = 0
        for b, path in stale:
            try:
                os.rename(path, aside / os.path.basename(path))
                moved += b
            except OSError:
                continue
        drop(aside, f"{len(stale)} codegen objects older builds left in deps/", report)
        return moved
    finally:
        if lock is not None:
            os.close(lock)


def budget_profile(p, report: list, cap_gb: float | None = None) -> int:
    """The loop's own cargo profile (`try`) under a byte budget, least recently written first. Run at the start of
    every cargo build and by keep-warm. LOOP_CARGO_CAP_GB bounds the whole target at 40 GiB and trim_stale_deps
    only drops what no build wrote for 6 h, so a run of try builds an hour apart (each PR's crates under new
    hashes) grew one slot's try/ well past its share on a Mac that had run out of disk, and its next try build
    failed with ENOSPC. Over LOOP_PROFILE_CAP_GB, entries of deps/, incremental/, build/, .fingerprint/
    and examples/ go oldest first until the profile is at 80% of the budget, moved aside as one folder and dropped;
    cargo remakes any a later build needs. The profile's own binaries (cmux-tui, acpmux: what a running slot
    app execs) are never touched, nor any unit the last LIVE_BUILDS builds used (touch_live_units' LIVE_STAMP): one build's live
    set can exceed the budget, so oldest-first still reached it and a keep-warm trim or push dropped live dependency
    units; the next push recompiled the whole tree. Over budget on live units alone, it logs and keeps them. Returns the bytes freed."""
    cap = (PROFILE_CAP_GB if cap_gb is None else cap_gb) * GIB
    prof = cargo_out(p)
    if cap <= 0 or not prof.is_dir():
        return 0
    freed_objects = prune_stale_objects(prof, report)
    entries = []
    for sub in PROFILE_CACHES:
        d = prof / sub
        if not d.is_dir():
            continue
        for e in os.scandir(d):
            try:
                mtime = last_used(e.stat(follow_symlinks=False))
            except OSError:
                continue
            entries.append((mtime, Path(e.path)))
    seen: set = set()  # one inode counts once: a hard link in deps/ and incremental/ is one file's blocks, not two
    sized = [(m, path, entry_bytes(path, seen)) for m, path in entries]
    total = sum(b for _, _, b in sized) + sum(
        inode_blocks(f.lstat(), seen) for f in prof.iterdir() if f.is_file() and not f.is_symlink())
    if total <= cap:
        return freed_objects
    goal = cap * 0.8
    live = live_since(prof)
    if live is None:
        # No cargo build has marked its live units yet: a profile from before touch_live_units, or every build since
        # skipped cargo because no Rust changed. Oldest-first then drops the dependency units the next build reuses
        # (a warm Mac 2026-12-10, after the deploy of the live mark: 15.7 GiB dropped from an unmarked profile), so
        # keep what was written lately until the next cargo build marks them. A failed build never marks (a Mac whose
        # keep-warm build was stopped at the disk bound sat at 17 GiB over a 12 GiB budget for hours, every pass logging
        # "kept", while the volume fell under its floor), so the keep is by age: UNMARKED_KEEP_H (24 h), and
        # CARGO_STALE_H (6 h) while the volume is under the disk floor.
        keep_h = UNMARKED_KEEP_H
        try:
            if shutil.disk_usage(prof).free < DISK_FLOOR_GB * GIB:
                keep_h = min(keep_h, CARGO_STALE_H)
        except OSError:
            pass
        live = time.time() - keep_h * 3600
        log(f"cargo {prof.name}: {total / GIB:.1f} GiB, over {cap / GIB:g} GiB, no build marked its live units yet; "
            f"dropping entries unwritten for {keep_h:g} h")
    aside = prof.with_name(f".{prof.name}-budget-{os.getpid()}")
    freed = moved = 0
    try:
        aside.mkdir(exist_ok=True)
        # Over the budget on the last LIVE_BUILDS builds' units, a second pass keeps only the newest build's: a cap
        # that logs "kept" each pass is no cap. A slot Mac, 2026-12-12: slot-a's try/ sat at 17.1 GiB over a 6 GiB lean
        # budget (every keep-warm pass logging "kept"), cargo-target was its fastest writer (+17.2 GB/day) and
        # the pressure pass found 0 GB it could take. The units only older builds used go; the next build of an older
        # tree recompiles them, which costs minutes, where keeping them cost the disk. Detector:
        # scripts/cmux-next/test_loop_profile_budget.py.
        newest = (live_marks(prof) or [live])[-1]
        for since in dict.fromkeys((live, max(live, newest))):
            for mtime, path, size in sorted(sized, key=lambda r: r[0]):
                if total - freed <= (goal if since == live else cap):
                    break
                if mtime >= since - 1 or not os.path.lexists(path):
                    continue
                try:
                    os.rename(path, aside / f"{path.parent.name}--{path.name}")
                except OSError:
                    continue
                freed += size
                moved += 1
            if total - freed <= cap:
                break
    except OSError as e:
        report.append({"path": str(prof), "error": str(e)})
        return 0
    if moved:
        drop(aside, f"cargo {prof.name} over {cap / GIB:g} GiB: {moved} least recently written entries", report)
    else:
        aside.rmdir()
    if total - freed > cap:
        log(f"cargo {prof.name}: {(total - freed) / GIB:.1f} GiB after the trim, over {cap / GIB:g} GiB on the last "
            f"build's own units; kept (LOOP_PROFILE_CAP_GB raises the budget)")
    return freed + freed_objects


def trim_snapshots(p, report: list) -> None:
    """Keep the newest DerivedData base snapshot per seat; older ones are superseded."""
    snaps = p["cache"] / "snapshots"
    for seat in ("dd-live", "dd-debug"):
        copies = sorted(snaps.glob(f"base-{seat}-*"), key=lambda d: d.stat().st_mtime)
        for d in copies[:-1]:
            drop(d, "superseded base snapshot", report)
        if copies and tree_bytes(copies[-1]) > SNAPSHOT_CAP_GB * GIB:
            drop(copies[-1], f"base snapshot over {SNAPSHOT_CAP_GB:g} GiB", report)


def trim_build_db(seat: Path, report: list, cap_gb: float | None = None) -> None:
    """A seat's XCBuildData goes when its build.db is over LOOP_BUILD_DB_CAP_GB and no build runs."""
    cap = (BUILD_DB_CAP_GB if cap_gb is None else cap_gb) * GIB
    xcb = seat / "Build/Intermediates.noindex/XCBuildData"
    try:
        size = (xcb / "build.db").stat().st_size
    except OSError:
        return
    if size <= cap:
        return
    if builds_running() or held(xcb):
        report.append({"path": str(xcb), "skipped": "a build is running"})
        return
    drop(xcb, f"build.db {size / GIB:.1f} GiB, over {cap / GIB:g} GiB", report)


def trim_cas(report: list) -> None:
    """A slot's compilation CAS over LOOP_CAS_CAP_GB is dropped whole while no build runs (an llvmcas store is
    one database; removing single files from it corrupts it). The slot refills it on its next build. The older
    per-Mac store (its database files straight under CAS_ROOT) is treated the same way."""
    if not CAS_ROOT.is_dir():
        return
    stores = [d for d in CAS_ROOT.iterdir() if d.is_dir() and d.name.startswith("slot-")]
    legacy = [f for f in CAS_ROOT.iterdir() if not (f.is_dir() and f.name.startswith("slot-"))]
    for store in stores + ([CAS_ROOT] if legacy else []):
        size = sum(tree_bytes(f) for f in legacy) if store == CAS_ROOT else tree_bytes(store)
        if size <= CAS_CAP_GB * GIB:
            continue
        if builds_running():
            report.append({"path": str(store), "skipped": "a build is running"})
            return
        if store == CAS_ROOT:
            for f in legacy:
                drop(f, f"shared CAS over {CAS_CAP_GB:g} GiB", report)
        else:
            drop(store, f"CAS over {CAS_CAP_GB:g} GiB", report)


def trim_tries(slots: list, report: list) -> None:
    """Try-out copies whose app is not running and that nobody touched for LOOP_TRY_KEEP_H hours: side-instance
    copies (cmux-side/builds/*, cmux-side/pr-*) and app bundles built by hand into a slot's cache beside its own
    app/ (the integration builds). Slot side instances (warm-*), named ones and the slot's app/ are left alone."""
    cutoff = time.time() - TRY_KEEP_H * 3600
    cands = [a for p in slots if p["cache"].is_dir() for a in p["cache"].glob("*.app")]
    if SIDE_ROOT.is_dir():
        cands += list((SIDE_ROOT / "builds").glob("*")) + list(SIDE_ROOT.glob("pr-*"))
    for d in sorted(cands, key=lambda d: d.stat().st_mtime):
        if d.is_dir() and d.stat().st_mtime < cutoff and not held(d):
            drop(d, f"try-out copy idle over {TRY_KEEP_H:g} h, not running", report)


def disk_alarm(free: float, report: list) -> None:
    """Under the floor after trimming: one line in disk-alarm.jsonl and on stderr (the keep-warm log), and the
    slot's state carries it, so `loop status` shows it."""
    row = {"ts": time.time(), "host": os.uname().nodename, "free_gb": round(free, 1), "floor_gb": DISK_FLOOR_GB,
           "trimmed": report}
    ALARM_LOG.parent.mkdir(parents=True, exist_ok=True)
    with ALARM_LOG.open("a") as fh:
        fh.write(json.dumps(row) + "\n")
    log(f"DISK ALARM: {free:.1f} GiB free, under the {DISK_FLOOR_GB:g} GiB floor; keep-warm still builds above its stop bound")


class DiskWatch:
    """While keep-warm builds: every `interval` seconds read the free space, and under DISK_STOP_GB stop every
    process under this one (xcodebuild, cargo and their compilers; incremental state survives, as for a lease's
    preempt) and write a disk alarm. Only keep-warm's own tree: never a push, a lease or another job's build."""

    def __init__(self, interval: float = 10.0, free=None, kill=None):
        self.interval, self.free = interval, free or free_gb
        self.kill = kill or self._kill_own_tree
        self.tripped: float | None = None
        self._stop = threading.Event()
        self._thread = threading.Thread(target=self._run, name="keep-warm-disk-watch", daemon=True)

    @staticmethod
    def _kill_own_tree() -> None:
        import signal
        me = os.getpid()
        for target in descendants(me):
            if target != me:
                try:
                    os.kill(target, signal.SIGTERM)
                except OSError:
                    pass

    def _run(self) -> None:
        while not self._stop.wait(self.interval):
            free = self.free()
            if free < DISK_STOP_GB:
                self.tripped = free
                disk_alarm(free, [{"why": f"keep-warm build stopped under the {DISK_STOP_GB:g} GiB stop bound"}])
                self.kill()
                return

    def __enter__(self) -> "DiskWatch":
        self._thread.start()
        return self

    def __exit__(self, *exc) -> None:
        self._stop.set()
        self._thread.join(timeout=5)


def trim_slot(p, report: list) -> None:
    trim_snapshots(p, report)
    state = load_state(p)
    build = state.get("build")
    if build in ("live", "debug"):
        inactive = p["dd_debug"] if build == "live" else p["dd"]
        if (inactive.is_dir() and
                inactive.stat().st_mtime < time.time() - INACTIVE_SEAT_KEEP_H * 3600 and
                not held(inactive)):
            drop(inactive, f"inactive DerivedData over {INACTIVE_SEAT_KEEP_H:g} h old", report)
    for seat in (p["dd"], p["dd_debug"]):
        trim_build_db(seat, report)
    if not held(p["cargo"]):
        budget_profile(p, report)
        trim_cargo(p, report)


def trim_shared(slots: list, report: list) -> None:
    trim_cas(report)
    trim_tree_store(report)
    trim_tries(slots, report)


def trim_disk(slots: list) -> dict:
    report: list = []
    for p in slots:
        with p["lock"].open("a") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                continue
            trim_slot(p, report)
    trim_shared(slots, report)
    free = free_gb()
    if free < DISK_FLOOR_GB:
        disk_alarm(free, report)
    return {"free_gb": round(free, 1), "floor_gb": DISK_FLOOR_GB, "low": free < DISK_FLOOR_GB, "trimmed": report}


WS_STATE = Path.home() / "Library/Caches/cmux-warm/windowserver.json"
WS_ALARM_LOG = Path.home() / "Library/Caches/cmux-warm/windowserver-alarm.jsonl"
WS_PROBE_S = float(os.environ.get("LOOP_WS_PROBE_S", "10"))
# The cheapest WindowServer round trip a new GUI client makes: CGMainDisplayID opens the CoreGraphics connection
# (SLSMainConnection, CGSDisplayInitialize), where a wedged WindowServer leaves every new client in mach_msg forever.
_WS_PROBE = ("import ctypes;cg=ctypes.CDLL('/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics');"
             "cg.CGMainDisplayID.restype=ctypes.c_uint32;print(cg.CGMainDisplayID())")


def windowserver_probe(timeout: float = WS_PROBE_S, argv: list | None = None) -> dict:
    """Whether a new GUI client gets an answer from WindowServer within `timeout` seconds. A hung WindowServer
    took every relaunch on a warm Mac down after the whole build (2026-12-10: three pushes of 303-821 s, each
    ok:false at relaunch, the side app's park-display helper stuck in NSApplication init); the probe finds it in
    seconds. Any exit is an answer (no display, no permission); only a hang past the bound is unhealthy."""
    if sys.platform != "darwin" and argv is None:
        return {"ok": True, "ts": time.time(), "seconds": 0.0, "detail": "not macOS"}
    argv = argv or ["/usr/bin/python3", "-I", "-c", _WS_PROBE]
    t = time.monotonic()
    proc = subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, start_new_session=True)
    try:
        out, _ = proc.communicate(timeout=timeout)
        ok, detail = True, f"answered, exit {proc.returncode}: {(out or '').strip()[-120:]}"
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)  # its own group (start_new_session): its children too
        except (ProcessLookupError, PermissionError):  # EPERM: only zombies left (macOS)
            pass
        try:
            proc.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            pass  # a client stuck in the kernel; its pid stays killed and the probe still answers
        ok, detail = False, f"no answer in {timeout:g} s: WindowServer hangs new GUI clients"
    return {"ok": ok, "ts": time.time(), "seconds": round(time.monotonic() - t, 2), "detail": detail}


def windowserver_check(state_path: Path | None = None, alarm_log: Path | None = None, probe=None) -> dict:
    """Probe, keep the verdict in windowserver.json (slot_unmet reads it), and on a hang append one row to
    windowserver-alarm.jsonl and log WINDOWSERVER ALARM in the keep-warm log."""
    state_path = state_path or WS_STATE
    alarm_log = alarm_log or WS_ALARM_LOG
    res = (probe or windowserver_probe)()
    state_path.parent.mkdir(parents=True, exist_ok=True)
    state_path.write_text(json.dumps(res) + "\n")
    if not res["ok"]:
        with alarm_log.open("a") as fh:
            fh.write(json.dumps({**res, "host": os.uname().nodename}) + "\n")
        log(f"WINDOWSERVER ALARM: {res['detail']}; no slot leases or builds here until it answers "
            f"(restart WindowServer or reboot the Mac)")
    return res


def windowserver_unmet(state_path: Path | None = None, probe=None) -> str | None:
    """The lease gate's reason while the last probe hung. It probes again before refusing, so the Mac comes back
    the moment WindowServer answers (after a reboot), not at the next keep-warm run; a healthy or absent verdict
    costs only the read."""
    state_path = state_path or WS_STATE
    try:
        last = json.loads(state_path.read_text())
    except (OSError, ValueError):
        return None
    if last.get("ok", True):
        return None
    res = windowserver_check(state_path=state_path, probe=probe)
    return None if res["ok"] else f"WindowServer: {res['detail']}"


LOOP_REPO_PATH = "scripts/cmux-next/loop.py"


def refresh_stable_script(checkouts: list[Path] | None = None, stable: Path | None = None) -> str | None:
    """Make ~/.cache/cmux-loop/loop.py, the copy the keep-warm agent runs, the feat-cmux-next copy a slot checkout
    has already fetched. Only `loop setup` (install_keep_warm) wrote it, and `remote` ships each caller's copy as
    loop-HASH.py beside it, so the agent kept running the setup-day code (2026-12-12: two slot Macs kept a 39 GiB slot
    because their loop.py predated #81579's trim, until it was copied by hand). A copy that does not compile is
    never installed (a broken tip would stop the very agent that installs its fix). Takes effect on the next tick."""
    stable = stable or Path.home() / ".cache/cmux-loop/loop.py"
    if checkouts is None:
        checkouts = sorted((Path.home() / "Projects/cmux-warm").glob("slot-*"))
    for co in checkouts:
        try:
            got = subprocess.run(["git", "-C", str(co), "show", f"refs/remotes/origin/{BASE_BRANCH}:{LOOP_REPO_PATH}"],
                                 capture_output=True, timeout=30)
        except (OSError, subprocess.SubprocessError):
            continue
        if got.returncode != 0 or not got.stdout:
            continue
        try:
            compile(got.stdout, str(stable), "exec")
        except (SyntaxError, ValueError):
            continue
        try:
            if stable.is_file() and stable.read_bytes() == got.stdout:
                return None
            stable.parent.mkdir(parents=True, exist_ok=True)
            tmp = stable.with_name(stable.name + ".tmp")
            tmp.write_bytes(got.stdout)
            os.replace(tmp, stable)
        except OSError:
            continue
        return f"{stable.name} refreshed from {co.name} origin/{BASE_BRANCH}"
    return None


def commits_behind_tip(p, state) -> int | None:
    """Commits on origin feat-cmux-next past the slot's built commit (fetched now); None when git cannot say."""
    built = str(state.get("built_sha") or "")
    if not built:
        return None
    try:
        run(["git", "-C", str(p["checkout"]), "fetch", "--quiet", "--no-recurse-submodules", "origin",
             f"+{BASE_BRANCH}:refs/remotes/origin/{BASE_BRANCH}"], check=False, timeout=600)
        out = git(p, "rev-list", "--count", f"{built}..refs/remotes/origin/{BASE_BRANCH}", check=False)
    except (RuntimeError, OSError, subprocess.TimeoutExpired):
        return None
    return int(out) if out.isdigit() else None


def keep_warm_build_again(behind, capacity: dict) -> bool:
    """Whether keep-warm builds the tip again after a build that the tip moved past: only a slot more than
    CLAIM_NEAR_COMMITS behind (inside it the slot is claimable and a lease builds the small diff), and not under
    swap pressure or, within KEEP_WARM_STALE_COMMITS, on a busy Mac."""
    if not behind or behind <= CLAIM_NEAR_COMMITS or (capacity.get("swap") or {}).get("pressured"):
        return False
    return not (behind <= KEEP_WARM_STALE_COMMITS and not capacity["cpu"]["startable"])


def remote_keep_warm(args) -> int:
    """Keep every idle slot built at the feat-cmux-next tip, so a try compiles only its own diff (a slot left on an
    old base rebuilds every crate and target a base change reached). A slot pushed to in the last --idle-after
    seconds keeps its branch; one whose last push is older moves to the tip and builds it at low priority, only while
    the Mac is otherwise idle (1-minute load under START_BELOW_RATIO per core) and at most once per --gap seconds."""
    try:
        os.setpgid(0, 0)  # its own process group, so a lease can stop this build and every compiler under it
    except OSError:
        pass  # launchd already made it a session leader
    root = Path.home() / "Library/Caches/cmux-warm"
    report = []
    refreshed = refresh_stable_script()
    if refreshed:
        report.append({"refreshed": refreshed})
    disk = trim_disk([slot_paths(d.name[len("slot-"):]) for d in sorted(root.glob("slot-*"))])
    ws = windowserver_check()
    capacity = host_capacity()
    cpu = capacity["cpu"]
    swap = capacity.get("swap") or {}
    # Read once per tick: a slot reaching a build here is unleased (a live lease is skipped above), so no holder.
    held = reservation_hold()
    for d in sorted(root.glob("slot-*")):
        slot = d.name[len("slot-"):]
        p = slot_paths(slot)
        state = load_state(p)
        if not state.get("ready"):
            continue
        forced = False
        ended = None
        building = slot_building(p, state)
        with LeaseLock(p):
            lease = read_lease(p)
            if lease and (lease.get("expires_at") or 0) > time.time():
                bound = lease.get("idle_s") or args.idle_release
                since = last_use(p, state, lease)
                if building or not bound or since is None or time.time() - since < bound:
                    report.append({"slot": slot, "skipped": f"leased to {lease.get('holder')}",
                                   "idle_s": None if since is None else int(time.time() - since)})
                    continue
                # Idle past its bound: no push, build, loop verb or CLI call (a heartbeat renew is not use).
                write_lease(p, None)
                ended = (lease, f"lease {lease.get('id')} of {lease.get('holder')} idle "
                                f"{int((time.time() - since) // 60)} min (bound {int(bound // 60)} min)")
                report.append({"slot": slot, "idle_released": lease.get("id"), "why": ended[1]})
            elif lease:
                # A holder that died never released: its TTL lapsed, so the slot goes back to the pool and the base.
                write_lease(p, None)
                ended = (lease, f"lease {lease.get('id')} of {lease.get('holder')} lapsed")
                report.append({"slot": slot, "expired": lease.get("id")})
        if ended:
            log(f"slot-{slot}: {ended[1]}; back to {BASE_BRANCH}")
            end_lease(p, *ended)
            state = load_state(p)
            forced = True
        elif not building and not state.get("stopped"):
            # Unleased and nobody used it for the bound (a push with no lease, a released slot's app a refresh
            # started): its app quits; a lease or push starts it again.
            since = last_use(p, state, None)
            if (since is None or time.time() - since >= args.idle_release) and health(p, slot)["ok"]:
                idle = "never used" if since is None else f"idle {int((time.time() - since) // 60)} min"
                stopped = stop_app(p, state, f"unleased, {idle} (bound {args.idle_release // 60} min)")
                fresh = load_state(p)
                fresh.update(stopped=state["stopped"], web=state.get("web"))
                save_state(p, fresh)
                state = fresh
                report.append({"slot": slot, "app_stopped": stopped["stopped"], "why": stopped["why"]})
        if not ws["ok"]:
            report.append({"slot": slot, "skipped": f"WindowServer: {ws['detail']}"})
            continue
        if disk["low"]:
            # The floor warns and the slot still builds: disk floors warn, never refuse. A refused start left the warm
            # tree stale for every tip while a few GiB under the floor. The alarm row is already written (disk_alarm);
            # the build's own watch stops it under DISK_STOP_GB, so only that bound still holds a start back.
            if disk["free_gb"] < DISK_STOP_GB:
                report.append({"slot": slot, "skipped": f"disk {disk['free_gb']:g} GiB under the {DISK_STOP_GB:g} GiB stop bound"})
                continue
            report.append({"slot": slot, "warned": f"disk under the {DISK_FLOOR_GB:g} GiB floor; building anyway"})
        if held:
            report.append({"slot": slot, "skipped": held})
            continue
        # In use: a person's push or setup in the last --idle-after seconds; keep-warm's own builds do not count.
        own = (state.get("last") or {}).get("owner") in (KEEP_WARM_OWNER, "refresh") or \
            str((state.get("last") or {}).get("owner") or "").startswith(PREBUILD_OWNER + " ")
        last = max(0 if own else (state.get("last") or {}).get("ts") or 0, (state.get("setup") or {}).get("ts") or 0)
        # A built app a disk prune removed is rebuilt now: no idle gate, no gap, and refresh_slot's "at latest-ish"
        # (built_sha unchanged) does not apply, since the sha is built but its product is not there.
        forced = forced or bool(product_missing(state))
        if not forced and time.time() - last < args.idle_after:
            report.append({"slot": slot, "skipped": "in use"})
            continue
        # A prebuilt PR head waits PREBUILD_HOLD_S for its lease, then the slot goes back to the tip.
        prebuilt = str((state.get("last") or {}).get("owner") or "").startswith(PREBUILD_OWNER + " ")
        if prebuilt and not forced and time.time() - ((state.get("last") or {}).get("ts") or 0) < PREBUILD_HOLD_S:
            report.append({"slot": slot, "skipped": "holds a prebuilt PR head for its lease"})
            continue
        if swap.get("pressured") and not forced:
            # Under kernel memory pressure or deep in swap no build starts, always-on, stale slot or not: a rustc here takes 4-12 GB.
            lvl = swap.get("pressure_level")
            stop_gb = swap.get("stop_gb", KEEP_WARM_SWAP_STOP_GB)
            why = f"pressure level {lvl}, " if isinstance(lvl, int) and lvl >= 2 else ""
            report.append({"slot": slot, "skipped": f"host deep in swap: {why}{swap.get('used_gb', 0)} of "
                           f"{swap.get('total_gb', 0)} GB (stop at {stop_gb:g} GB or pressure >= 2)"})
            continue
        if always_on():
            # Always building: the exact tip every tick, no idle gate, no gap; a lease still preempts it.
            report.append(refresh_slot(p, state, exact_tip=True, owner=KEEP_WARM_OWNER))
            continue
        # Only when idle: another build on this Mac (CI, NIGHTLY, a lease's push on the other slot) outranks it,
        # unless the slot is more than KEEP_WARM_STALE_COMMITS behind the tip (a stale slot makes every lease rebuild
        # the whole gap on the agent's clock).
        kept = ((state.get("last") or {}).get("ts") or 0) if own else 0
        gated = ""
        if not cpu["startable"]:
            gated = (f"host busy: load {cpu['load'][0]:.1f} on {cpu['cores']} cores, "
                     f"keep-warm starts under {START_BELOW_RATIO:g} per core")
        elif not forced and time.time() - kept < args.gap:
            gated = f"kept warm {int((time.time() - kept) / 60)} min ago (every {args.gap // 60} min at most)"
        if gated:
            behind = commits_behind_tip(p, state)
            if behind is None or behind <= KEEP_WARM_STALE_COMMITS:
                report.append({"slot": slot, "skipped": gated, "behind": behind})
                continue
            log(f"slot-{slot}: {behind} commits behind {BASE_BRANCH} (over {KEEP_WARM_STALE_COMMITS}): "
                f"building the tip past \"{gated}\"")
        # A slot set up with --track tip follows the feat-cmux-next tip itself (its daemons built here,
        # incrementally on its own cargo target), so a PR branched from the tip leases with only its own diff to
        # build; latest-ish (the default) stays on the newest commit with published daemons and never runs cargo.
        exact = KEEP_WARM_TRACK == "tip" or state.get("track") == "tip"
        for round_ in range(max(1, KEEP_WARM_ROUNDS)):
            with DiskWatch() as watch:
                row = refresh_slot(p, state, exact_tip=exact, owner=KEEP_WARM_OWNER)
            if watch.tripped is not None:
                # Stopped for disk, not failed: the next tick with room builds the same target again.
                fresh = load_state(p)
                if (fresh.get("last") or {}).get("ok") is False:
                    fresh["last"]["ok"] = None
                    fresh["last"]["stopped"] = "disk"
                    fresh["last"].pop("keep_warm_failure_count", None)
                    save_state(p, fresh)
                row["disk_stopped_gb"] = round(watch.tripped, 1)
            report.append(row)
            if not exact or watch.tripped is not None or row.get("exit") != 0 or round_ + 1 >= KEEP_WARM_ROUNDS:
                break
            # The tip moved while it built: build it again now, not a tick later (a lease arriving preempts this).
            state = load_state(p)
            behind = commits_behind_tip(p, state)
            if not keep_warm_build_again(behind, host_capacity()):
                break
            log(f"slot-{slot}: the tip moved {behind} commits during its build; building it again")
    print(json.dumps({"ts": time.time(), "disk": disk, "windowserver": ws, "slots": report}))
    return 0


def resolve_target(p, exact_tip: bool) -> dict:
    """Where a slot at rest sits: the newest feat-cmux-next commit whose cmux-tui tree the artifacts workflow
    published, the nightly's rule (`pin-cmux-tui.sh resolve-newest-published`), so its build never runs cargo; the
    tip itself when asked, or when nothing in reach is published. Resolved in a no-checkout worktree at the tip
    (the script reads HEAD), so the slot's own checkout and running app are left alone until the build."""
    run(["git", "-C", str(p["checkout"]), "fetch", "--quiet", "--no-recurse-submodules", "origin",
         f"+{BASE_BRANCH}:refs/remotes/origin/{BASE_BRANCH}"], check=False, timeout=600)
    tip = git(p, "rev-parse", f"refs/remotes/origin/{BASE_BRANCH}", check=False)
    out = {"tip": tip, "sha": tip, "how": "tip"}
    if exact_tip or not tip:
        return out
    wt = p["cache"] / "tip-head"  # a worktree with no files: only its HEAD, which the resolver reads
    try:
        if not (wt / ".git").exists():
            git(p, "worktree", "prune", check=False)
            git(p, "worktree", "add", "--quiet", "--detach", "--no-checkout", str(wt), tip)
        run(["git", "-C", str(wt), "update-ref", "--no-deref", "HEAD", tip])
        res = run([str(p["checkout"] / "scripts/cmux-next/pin-cmux-tui.sh"), "resolve-newest-published"],
                  check=False, cwd=wt, timeout=600)
    # OSError: a push left the checkout on a branch with no pin-cmux-tui.sh (a classic `main` push, 2026-12-14): the
    # tip goes back on, whose tree has it. Raising here failed every keep-warm and refresh of that slot, and it read
    # unhealthy (no side-instance.sh) for 19 h.
    except (RuntimeError, subprocess.TimeoutExpired, OSError) as e:
        out["why"] = str(e)[-300:]
        return out
    fields = dict(line.split("=", 1) for line in (res.stdout or "").splitlines() if "=" in line)
    if res.returncode == 0 and fields.get("source_commit"):
        out.update(sha=fields["source_commit"], how="newest-published", behind=int(fields.get("behind") or 0),
                   behind_hours=int(fields.get("behind_hours") or 0))
    else:
        out["why"] = ((res.stderr or "").strip().splitlines() or ["no published tree"])[-1][-300:]
    return out


def keep_warm_failure_count(last: dict) -> int:
    """Only completed speculative app/Cargo build failures count. Disk stops, setup, health, and other errors do not."""
    if last.get("owner") != KEEP_WARM_OWNER or last.get("ok") is not False:
        return 0
    error = last.get("error")
    if not isinstance(error, str) or not error.startswith((
            "cargo build exited ", "cargo build of the daemons still running after ",
            "Debug build failed:", "live code build failed:")):
        return 0
    count = last.get("keep_warm_failure_count")
    # Older loop versions recorded the failure but no streak.
    return max(1, min(KEEP_WARM_FAILURE_THRESHOLD + 1, count)) if type(count) is int else 1


def keep_warm_failure_age(last: dict, now: float) -> float:
    ts = last.get("ts")
    if isinstance(ts, (int, float)) and not isinstance(ts, bool) and math.isfinite(ts) and ts <= now:
        return now - ts
    # Missing, corrupt, or future timestamps must never hold the slot back.
    return math.inf


def record_keep_warm_failure(last: dict, previous: dict) -> None:
    """Carry the recent streak only across consecutive speculative build failures."""
    if not keep_warm_failure_count(last):
        return
    count = 1
    if keep_warm_failure_age(previous, last["ts"]) <= 2 * KEEP_WARM_FAILURE_MAX_COOLDOWN_S:
        count += keep_warm_failure_count(previous)
    last["keep_warm_failure_count"] = min(KEEP_WARM_FAILURE_THRESHOLD + 1, count)


def keep_warm_retry_after(last: dict, now: float) -> int:
    count = keep_warm_failure_count(last)
    if count < KEEP_WARM_FAILURE_THRESHOLD:
        return 0
    bound = min(KEEP_WARM_FAILURE_MAX_COOLDOWN_S,
                KEEP_WARM_FAILURE_COOLDOWN_S * (count - KEEP_WARM_FAILURE_THRESHOLD + 1))
    return math.ceil(max(0, bound - keep_warm_failure_age(last, now)))


def refresh_slot(p, state, exact_tip: bool, owner: str) -> dict:
    """Move an unleased slot to latest-ish feat-cmux-next: an incremental build and a relaunch at the slot's normal
    priority (niced and capped at its cores while the Mac is busy; never `taskpolicy -b`, under which a loaded
    slot Mac starved the build to its 3600 s timeout)."""
    slot = state["slot"]
    target = resolve_target(p, exact_tip)
    sha = target["sha"]
    if not sha or (sha == state.get("built_sha") and not product_missing(state)):
        return {"slot": slot, "skipped": "at latest-ish", **target}
    # A target that already failed here fails again: retrying it every 10 minutes only adds incremental sessions.
    # An asked-for `refresh` tries again.
    if owner == KEEP_WARM_OWNER and (state.get("last") or {}).get("sha") == sha and \
            (state.get("last") or {}).get("ok") is False:
        return {"slot": slot, "skipped": "target failed here", **target}
    if owner == KEEP_WARM_OWNER:
        last = state.get("last") or {}
        if retry_after := keep_warm_retry_after(last, time.time()):
            return {"slot": slot, "skipped": "background build failure cooldown",
                    "keep_warm_failure_count": keep_warm_failure_count(last), "retry_after_s": retry_after, **target}
    os.environ.pop("LOOP_BACKGROUND", None)
    if state.get("build") != "live":
        # The slot's first Swift edit switched it to the live code build with a full rebuild, on the agent's clock
        # (four such pushes 443-2153 s, 2026-12-10). The idle refresh, which rebuilds anyway, switches it instead.
        state["build"] = "live"
        save_state(p, state)
    res = remote_apply(argparse.Namespace(slot=slot, sha=sha, fetch=None, want_sha=None, branch=BASE_BRANCH,
                                          rebuild=True, background=False, json=True, allow_clean=True,
                                          owner=owner, lease=None, holder=None))
    return {"slot": slot, "exit": res, **target}


def remote_refresh(args) -> int:
    p = slot_paths(args.slot)
    state = load_state(p)
    lease = live_lease(p)
    if lease and not getattr(args, "after_release", False):
        print(json.dumps({"ok": False, "slot": args.slot, "error": f"leased to {lease.get('holder')}", "lease": lease}))
        return EXIT_LEASED
    if getattr(args, "after_release", False):
        # The released lane's dev server goes; the base's app serves its own bundled web UI again. The app and the
        # copies the lease launched quit (end_lease); a lease or push starts the app again.
        try:
            ended = json.loads(getattr(args, "ended_lease", None) or "null")
        except ValueError:
            ended = None
        if isinstance(ended, dict) and not live_lease(p):
            end_lease(p, ended, getattr(args, "why", None) or "released")
            state = load_state(p)
        web_off(p, state)
        save_state(p, state)
        # Back to the base is keep-warm's work, the lowest class: on a busy Mac it waits for keep-warm's next idle
        # tick (remote_keep_warm) instead of building beside CI, NIGHTLY or another slot's push.
        if held := reservation_hold():
            print(json.dumps({"ok": True, "slot": args.slot, "skipped": f"{held}; keep-warm moves it to the base "
                              f"after the reservation"}))
            return 0
        cpu = host_capacity()["cpu"]
        if not cpu["startable"]:
            print(json.dumps({"ok": True, "slot": args.slot, "skipped": f"host busy: load {cpu['load'][0]:.1f} on "
                              f"{cpu['cores']} cores; keep-warm moves it to the base when the Mac is idle"}))
            return 0
    out = refresh_slot(p, state, exact_tip=args.exact_tip or state.get("track") == "tip",
                       owner=getattr(args, "owner", None) or "refresh")
    print(json.dumps(out))
    return 0 if out.get("exit", 0) == 0 else 1


def window_title(slot: str) -> str:
    """The side instance's app name, which Computer Use's --window matches (side-instance.sh make --label)."""
    return f"cmux warm {slot}"


# loop.py travels alone: warm-slot fetches this one file, and `remote` installs it on the slot Mac as
# ~/.cache/cmux-loop/loop-HASH.py, so no scripts/measure/ sits beside it there. Reading the gate by its repo-relative
# path made every lease die after the build with FileNotFoundError ~/.cache/measure/unattended_capture.py while the
# slot read free (2026-12-09). The sibling gate answers when it is there (a checkout); otherwise this file's copy of
# its rule does (tests/test_loop_lease.py's StandaloneCopy holds the two equal and runs loop.py alone).
_CAPTURE_BYPASS_KEY = "forceBypassScreenCaptureAlert"
_CAPTURE_MANAGED = Path("/Library/Managed Preferences/com.apple.applicationaccess.plist")


def capture_gate_path() -> Path | None:
    """scripts/measure/unattended_capture.py beside this file's checkout, or None when this copy travels alone."""
    parents = SCRIPT.parents
    gate = parents[1] / "measure/unattended_capture.py" if len(parents) > 1 else None
    return gate if gate is not None and gate.is_file() else None


def capture_refusal_inline(environ=None, managed: Path = _CAPTURE_MANAGED) -> str | None:
    """unattended_capture.capture_refusal's rule, for a loop.py without scripts/measure/ beside it."""
    import plistlib
    env = os.environ if environ is None else environ
    if (env.get("CMUX_CAPTURE_ATTENDED") or "").strip() == "1":
        return None
    if not any((env.get(name) or "").strip() not in ("", "0", "false") for name in ("CMUX_CI_JOB_ID", "GITHUB_ACTIONS", "CI")):
        return None
    try:
        with Path(managed).open("rb") as stream:
            if plistlib.load(stream).get(_CAPTURE_BYPASS_KEY) is True:
                return None
    except (OSError, ValueError, plistlib.InvalidFileException, AttributeError):
        pass
    return (f"unattended Mac without the MDM {_CAPTURE_BYPASS_KEY} restriction: a ScreenCaptureKit capture would leave "
            f"macOS's screen-capture acknowledgement up with nobody to answer it (set CMUX_CAPTURE_ATTENDED=1 when a person "
            "watches this screen)")


def capture_refusal() -> str | None:
    """scripts/measure/unattended_capture.py's verdict: on an unattended Mac without the MDM screen-capture bypass,
    a Computer Use capture leaves macOS's acknowledgement up with nobody to answer it."""
    gate = capture_gate_path()
    if gate is None:
        return capture_refusal_inline()
    import importlib.util
    spec = importlib.util.spec_from_file_location("unattended_capture", gate)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module.capture_refusal()


def product_missing(state: dict) -> str | None:
    """The slot's built app path when its file is gone (a disk prune of DerivedData took it; a disk prune
    left slots reading `free` and every lease died in `side-instance make`: no app at ...),
    else None. A slot never built, or one whose app path is unknown, is not read as missing."""
    app = state.get("app")
    return str(app) if state.get("ready") and app and not Path(str(app)).exists() else None


MIN_PYTHON = (3, 10)


def build_tools_unmet(which=shutil.which, run=subprocess.run, system: str | None = None) -> list[str]:
    """What the slot's build needs on this Mac and it lacks: python3 >= 3.10 (the wire-types plugins) and, on a Mac,
    a working Xcode. 2026-12-16: a slot read free, then failed after 7 minutes of cargo work on Python 3.9."""
    unmet = []
    py = which("python3")
    if not py:
        unmet.append("no python3 on PATH (the build's wire-types plugins need 3.10+)")
    else:
        try:
            got = run([py, "-c", "import sys; print('%d.%d' % sys.version_info[:2])"], capture_output=True, text=True,
                      timeout=20)
            ver = tuple(int(x) for x in got.stdout.strip().split(".")[:2])
            if got.returncode or ver < MIN_PYTHON:
                unmet.append(f"python3 is {'.'.join(map(str, ver)) if got.returncode == 0 else 'unreadable'}; the "
                             f"build's wire-types plugins need {MIN_PYTHON[0]}.{MIN_PYTHON[1]}+ ({py})")
        except (OSError, ValueError, subprocess.SubprocessError) as e:
            unmet.append(f"python3 does not answer ({type(e).__name__}) at {py}")
    if (system or platform.system()) == "Darwin":
        try:
            got = run(["xcodebuild", "-version"], capture_output=True, text=True, timeout=30)
            if got.returncode:
                unmet.append(f"xcodebuild -version exits {got.returncode}: "
                             f"{(got.stderr or got.stdout).strip()[-120:]}")
        except (OSError, subprocess.SubprocessError) as e:
            unmet.append(f"xcodebuild does not run ({type(e).__name__})")
    return unmet


def slot_unmet(p, state: dict) -> list[str]:
    """What a lease of this slot needs and this Mac lacks. A ready slot with any reads `unhealthy` in status, never
    free, and `lease` refuses it before taking the lease or building (exit 4: the caller tries the next slot)."""
    unmet = []
    if gone := product_missing(state):
        unmet.append(f"built app is gone ({gone}); keep-warm rebuilds it")
    if not (p["checkout"] / "scripts/cmux-next/side-instance.sh").is_file():
        unmet.append(f"no scripts/cmux-next/side-instance.sh in {p['checkout']}")
    try:
        capture_refusal()
    except Exception as e:  # noqa: BLE001 - any failure of the gate is the reason the lease would die later
        unmet.append(f"the capture gate does not load ({type(e).__name__}: {e})"[:300])
    hung = windowserver_unmet()
    if hung:
        unmet.append(hung)
    unmet.extend(build_tools_unmet())
    return unmet


# A slot whose side app holds no Screen Recording grant reads `no-capture`, never free: no lease picks it (every lease
# takes a first-pixel screenshot and its holder works by looking); a push, which takes none, still may. 2026-12-14,
# a fleet Mac: both slots read free while `computer-use status` in their app said permissions.screen_capture
# denied, so a lease got a slot whose every screenshot failed "the screen_capture permission is not granted". The
# verdict lives on the host (slot-X/capture.json), so every client that reads status sees it. status asks a running
# app at most every CAPTURE_PROBE_EVERY_S; a stopped app keeps its last verdict, a denial for CAPTURE_DENIED_TTL_S
# (its next run asks again; a push or an explicit --slot lease runs it).
NO_CAPTURE = "no-capture"
CAPTURE_PROBE_EVERY_S = 600
CAPTURE_DENIED_TTL_S = 6 * 3600


def capture_verdict(text: str | None) -> dict | None:
    """`computer-use status --json` from a slot's app: {"ok", "detail"} for its screen_capture grant, None when it
    names none (the app is not running, an older CLI)."""
    got = last_json(text)
    perms = got.get("permissions") if isinstance(got, dict) else None
    grant = perms.get("screen_capture") if isinstance(perms, dict) else None
    if grant == "granted":
        return {"ok": True, "detail": "screen_capture granted"}
    if grant == "denied":
        return {"ok": False, "detail": "its side app's screen_capture permission is denied (computer-use status): "
                                       "a screenshot of its window fails"}
    return None


def read_capture(p) -> dict | None:
    try:
        got = json.loads((p["cache"] / "capture.json").read_text())
    except (OSError, ValueError):
        return None
    return got if isinstance(got, dict) and isinstance(got.get("ok"), bool) else None


def write_capture(p, ok: bool, detail: str, now: float | None = None) -> dict:
    verdict = {"ok": ok, "ts": time.time() if now is None else now, "detail": str(detail)[:300]}
    try:
        p["cache"].mkdir(parents=True, exist_ok=True)
        tmp = p["cache"] / "capture.json.tmp"
        tmp.write_text(json.dumps(verdict) + "\n")
        tmp.replace(p["cache"] / "capture.json")
    except OSError:
        pass  # an unwritable cache keeps no verdict; status still answers
    return verdict


def capture_probe(p, slot: str) -> dict | None:
    """Ask the slot's running app for its screen_capture grant (no screenshot, no prompt) and keep the answer."""
    try:
        res = side(p, "cli", side_name(slot), "--", "computer-use", "status", "--json", check=False, timeout=30,
                   touch=False)
    except Exception:  # noqa: BLE001 - a probe that hangs or fails says nothing; status still answers
        return None
    verdict = capture_verdict(res.stdout)
    return write_capture(p, verdict["ok"], verdict["detail"]) if verdict else None


def no_capture(verdict: dict | None, now: float | None = None) -> str | None:
    """Why this slot cannot screenshot its window, from its kept verdict, else None."""
    now = time.time() if now is None else now
    if isinstance(verdict, dict) and verdict.get("ok") is False \
            and now - float(verdict.get("ts") or 0) < CAPTURE_DENIED_TTL_S:
        return str(verdict.get("detail") or "its last screenshot failed for want of the screen_capture permission")
    return None


def shot(p, slot: str, out_png: str) -> dict:
    t = time.monotonic()
    try:
        refused = capture_refusal()
    except Exception as e:  # noqa: BLE001 - a broken gate skips the capture; it never takes the lease down
        refused = f"capture gate failed ({type(e).__name__}: {e})"[:300]
    if refused:
        return {"ok": False, "path": out_png, "seconds": 0.0, "detail": refused, "skipped": True}
    # side-instance.sh shot draws the slot's own window through the app's control socket (side_window.py): one window is
    # chosen (a sheet or the key window first), so a stray second window no longer fails it with "2 windows match
    # 'cmux warm a'" the way Computer Use's --window title match did.
    res = side(p, "shot", side_name(slot), "--out", out_png, "--title", window_title(slot), check=False, timeout=90)
    ok = res.returncode == 0 and Path(out_png).is_file() and Path(out_png).stat().st_size > 0
    detail = "" if ok else ((res.stderr or res.stdout or "").strip()[-300:])
    if ok:
        write_capture(p, True, "a screenshot of its window succeeded")
    elif "screen_capture permission is not granted" in detail:
        write_capture(p, False, detail)
    return {"ok": ok, "path": out_png, "seconds": round(time.monotonic() - t, 2), "detail": detail}


def built_app_commit(state: dict) -> str | None:
    """The CMUXCommit of the slot's build product (state["app"]), or None when there is none to read."""
    app = state.get("app")
    if not app or not Path(str(app)).is_dir():
        return None
    res = run(["/usr/libexec/PlistBuddy", "-c", "Print :CMUXCommit", f"{app}/Contents/Info.plist"], check=False)
    return (res.stdout or "").strip() or None


# Rungs that patch the running app in place: its CMUXCommit stays the build's commit.
LIVE_RUNGS = ("swift-live", "web-live", "swift-web-live", "rust-swap")


def app_commit(p, slot: str) -> str | None:
    path = side(p, "path", side_name(slot), check=False).stdout.strip()
    if not path:
        return None
    res = run(["/usr/libexec/PlistBuddy", "-c", "Print :CMUXCommit", f"{path}/Contents/Info.plist"], check=False)
    return res.stdout.strip() or None


def remote_side(args) -> int:
    p = slot_paths(args.slot)
    state = load_state(p)
    name = side_name(args.slot)
    if args.op == "history":
        res = side(p, "history", name, "--json", check=False, timeout=60)
        out = last_json(res.stdout) or {"ok": False, "error": (res.stderr or "").strip()[-400:]}
        out.update(slot=args.slot, ok=res.returncode == 0)
        print(json.dumps(out), flush=True)
        return res.returncode
    out: dict = {"slot": args.slot, "side": name, "ok": False}
    if args.op == "rollback":
        lease = live_lease(p)
        if not lease_allows(lease, args.lease, args.holder):
            error, now_held = lease_refusal(p, args.slot, args.lease, "roll back")
            out.update(error=error, lease=now_held)
            print(json.dumps(out), flush=True)
            return 5
    t = time.monotonic()
    with Busy(p, state, owner=f"{args.op} {name}", slot=args.slot):
        if args.op == "rollback":
            res = side(p, "rollback", name, args.to or "1", check=False, timeout=600)
            if res.returncode == 0:
                state["rolled_back"] = app_commit(p, args.slot) or "unknown"
        else:
            res = side(p, "clone", name, args.new, *(["--launch", "--parked"] if args.launch else []), check=False,
                       timeout=600)
            out["clone"] = args.new
            out["path"] = side(p, "path", args.new, check=False).stdout.strip() or None
    out["seconds"] = round(time.monotonic() - t, 2)
    out["ok"] = res.returncode == 0
    lines = [ln for ln in (res.stdout or "").splitlines() if ln.strip()]
    out["detail"] = "\n".join(ln for ln in lines if "rolled back" in ln or "cloned" in ln or "goes back" in ln) or (
        lines[-1] if lines else "")
    if args.op == "rollback":
        out["app_commit"] = app_commit(p, args.slot)
        if out["ok"]:
            out["health"] = health(p, args.slot)
    if not out["ok"]:
        out["error"] = ((res.stderr or "") + (res.stdout or "")).strip()[-600:]
    print(json.dumps(out), flush=True)
    return 0 if out["ok"] else 1


def remote_shot(args) -> int:
    p = slot_paths(args.slot)
    # With no explicit output, keep a private staging directory until the client copies the shot.
    scratch = tempfile.mkdtemp(prefix="cmux-loop-shot.") if args.out is None else None
    keep = False
    touch_lease(p)
    try:
        out = shot(p, args.slot, str(Path(scratch) / "shot.png") if scratch else args.out)
        out["app_commit"] = app_commit(p, args.slot)
        print(json.dumps(out), flush=True)
        keep = out["ok"]
        return 0 if keep else 1
    finally:
        if scratch and not keep:
            shutil.rmtree(scratch, ignore_errors=True)


PULL_REF = re.compile(r"^(?:refs/(?:remotes/origin/)?)?(?:pull/\d+/head|pr/\d+)$")


def onto_base(p, state, sha: str, out: dict) -> str:
    """A PR head merged onto the slot's built feat-cmux-next commit, as a commit object (git merge-tree, no
    checkout), when it merges cleanly: the slot then compiles the PR's own files. Built at the bare head, a PR whose
    base is hours behind the slot's tip recompiled every Swift module and Rust crate those hours touched, and
    keep-warm compiled them all again to go back (a warm Mac, 2026-12-10: PR 79237, 1319 s of build, 679 s of
    cargo). The head itself when the slot is not on feat-cmux-next, the PR already contains its base, the merge
    conflicts, or LOOP_PR_ONTO_BASE=0."""
    base = str(state.get("built_sha") or "")
    if os.environ.get("LOOP_PR_ONTO_BASE", "1") == "0" or not base or base == sha:
        return sha
    co = str(p["checkout"])

    def ok(*argv: str) -> bool:
        return run(["git", "-C", co, *argv], check=False, timeout=120).returncode == 0

    # The slot's last build was itself a merge this function made (a lane's earlier push): its first parent is the
    # feat-cmux-next commit it was built on, so the next push of that lane merges onto the same commit and compiles
    # only what the lane changed since.
    if not ok("merge-base", "--is-ancestor", base, f"refs/remotes/origin/{BASE_BRANCH}"):
        msg = run(["git", "-C", co, "log", "-1", "--format=%s", base], check=False, timeout=60).stdout
        if "(loop onto_base)" in msg:
            parent = run(["git", "-C", co, "rev-parse", f"{base}^1"], check=False, timeout=60).stdout.strip()
            if parent:
                base = parent
        else:
            # Another lane's own commit (a branch built before branches merged onto the base): its fork point from
            # feat-cmux-next, which differs from the slot's build by that lane's few files only. Before, such a slot
            # built every later push at its bare head (cmuxs-mac-mini-6:b 2026-12-11, a one-line Swift edit 30
            # commits behind: 577 files, cargo 565 s, build 675 s, 741 s in all).
            fork = run(["git", "-C", co, "merge-base", base, f"refs/remotes/origin/{BASE_BRANCH}"], check=False,
                       timeout=120).stdout.strip()
            if fork:
                base = fork

    if ok("merge-base", "--is-ancestor", base, sha):
        return sha
    if not ok("merge-base", "--is-ancestor", base, f"refs/remotes/origin/{BASE_BRANCH}"):
        return sha
    tree = run(["git", "-C", co, "merge-tree", "--write-tree", base, sha], check=False, timeout=300)
    if tree.returncode != 0 or not tree.stdout.split():
        out["onto_base"] = f"conflicts with {BASE_BRANCH} {base[:12]}: built at the bare head"
        return sha
    merged = run(["git", "-C", co, "-c", "user.name=cmux loop", "-c", "user.email=loop@cmux.invalid", "commit-tree",
                  tree.stdout.split()[0], "-p", base, "-p", sha, "-m",
                  f"DEV: {sha[:12]} onto {BASE_BRANCH} {base[:12]} (loop onto_base)"], timeout=60).stdout.strip()
    out.update(pr_head=sha, onto_base=base)
    log(f"slot-{state.get('slot', '?')}: {sha[:12]} merged onto {BASE_BRANCH} {base[:12]} as {merged[:12]}")
    return merged


def onto_base_ref(ref) -> bool:
    """Whether a push or lease of REF builds it merged onto the slot's feat-cmux-next commit (onto_base): a PR head,
    and any lane branch but feat-cmux-next itself. Lane branches built at their bare head: of a day's 44 agent
    rebuilds on the warm slots (2026-12-11), most were lane pushes whose base sat hours from the slot's tip, and each
    recompiled the Swift modules and Rust crates those hours touched (daemons 400-1170 s, build 600-1500 s) for a
    one- or two-file edit. LOOP_BRANCH_ONTO_BASE=0 builds a branch at its head."""
    ref = str(ref or "")
    if PULL_REF.match(ref):
        return True
    if not ref or ref in (BASE_BRANCH, f"origin/{BASE_BRANCH}", f"refs/heads/{BASE_BRANCH}") or ref.startswith("refs/"):
        return False
    return os.environ.get("LOOP_BRANCH_ONTO_BASE", "1") != "0"


def fetch_target(p, args) -> tuple[str, str]:
    """The lease's commit and its label: a PR's head (pull/N/head) merged onto the slot's base (onto_base), a
    branch's tip, or a sha (fetched if absent)."""
    co = str(p["checkout"])
    if args.pr:
        ref = f"refs/remotes/origin/pr/{args.pr}"
        run(["git", "-C", co, "fetch", "--quiet", "--no-recurse-submodules", "origin", f"+pull/{args.pr}/head:{ref}"],
            timeout=600)
        return onto_base(p, load_state(p), git(p, "rev-parse", ref), {}), f"pr/{args.pr}"
    if args.branch:
        run(["git", "-C", co, "fetch", "--quiet", "--no-recurse-submodules", "origin",
             f"+{args.branch}:refs/remotes/origin/{args.branch}"], timeout=600)
        sha = git(p, "rev-parse", f"refs/remotes/origin/{args.branch}")
        return (onto_base(p, load_state(p), sha, {}) if onto_base_ref(args.branch) else sha), args.branch
    if run(["git", "-C", co, "cat-file", "-e", f"{args.sha}^{{commit}}"], check=False).returncode != 0:
        run(["git", "-C", co, "fetch", "--quiet", "--no-recurse-submodules", "origin", args.sha], timeout=600)
    return git(p, "rev-parse", f"{args.sha}^{{commit}}"), args.sha[:12]


def remote_prebuild(args) -> int:
    """The slot side of `loop prebuild`: refused while leased or busy with anything but keep-warm or a prebuild."""
    p = slot_paths(args.slot)
    state = load_state(p)
    if not state.get("ready"):
        print(json.dumps({"ok": False, "slot": args.slot, "error": "not set up"}))
        return 1
    if live_lease(p):
        print(json.dumps({"ok": False, "slot": args.slot, "error": "leased"}))
        return EXIT_LEASED
    if state.get("busy") and not yields(state.get("owner")):
        print(json.dumps({"ok": False, "slot": args.slot, "error": f"busy: {state.get('owner')}"}))
        return EXIT_BUSY
    if held := reservation_hold():
        print(json.dumps({"ok": False, "slot": args.slot, "error": held, "reservation": reservation()}))
        return EXIT_RESERVED
    args.branch, args.sha = None, None
    sha, label = fetch_target(p, args)
    if sha == state.get("built_sha"):
        print(json.dumps({"ok": True, "slot": args.slot, "skipped": "already built", "sha": sha}))
        return 0
    os.environ.pop("LOOP_BACKGROUND", None)
    return remote_apply(argparse.Namespace(slot=args.slot, sha=sha, fetch=None, want_sha=None, branch=label,
                                           rebuild=True, background=False, json=True, allow_clean=True,
                                           owner=f"{PREBUILD_OWNER} {label}", lease=None, holder=None))


def remote_lease(args) -> int:
    """A lease that dies after it was written gives the slot back: the capture gate's FileNotFoundError left the
    lease file behind, so the slot read leased to a holder that had nothing for up to its TTL (2026-12-09)."""
    claimed: dict = {}
    stop = threading.Event()
    args.initial_beat = stop
    beat = threading.Thread(target=keep_initial_lease, args=(slot_paths(args.slot), claimed, args.ttl, stop),
                            name="initial-lease-beat", daemon=True)
    beat.start()
    try:
        return _remote_lease(args, claimed)
    except Exception as e:  # noqa: BLE001 - failed setup must not strand its own claim
        stop.set()
        p = slot_paths(args.slot)
        drop_initial_lease(p, claimed)
        print(json.dumps({"ok": False, "slot": args.slot,
                          "error": f"lease {args.id} failed; its claim was given back if still owned: "
                                   f"{type(e).__name__}: {e}"[-800:]}))
        return 1
    finally:
        stop.set()


def keep_initial_lease(p, claimed: dict, ttl: float, stop: threading.Event) -> None:
    """Hold the slot's own record of a lease alive while that lease's first build runs. The caller is blocked in
    `lease` and cannot renew, so a TTL (warm-slot's 1200 s) shorter than the build let keep-warm lapse the claim and
    the lease then failed "initial lease lost or expired" on a build that succeeded (2026-12-16: two slots, builds of
    1320 s and 1246 s under a 1200 s TTL). Renews only the same claim (id, taken_at, holder) while it is still live,
    and never after the lease's hand-over set STOP (checked under the lease lock, so a beat never follows it)."""
    every = max(0.05, min(60.0, float(ttl) / 4))
    while not stop.wait(every):
        try:
            with LeaseLock(p):
                if stop.is_set():
                    return
                held = read_lease(p)
                now = time.time()
                if same_initial_lease(held, claimed) and (held.get("expires_at") or 0) > now:
                    held["expires_at"] = max(held.get("expires_at") or 0, now + float(ttl))
                    write_lease(p, held)
        except (OSError, ValueError):
            continue  # one missed beat; the next one renews


def same_initial_lease(held: dict | None, claimed: dict) -> bool:
    return bool(held and claimed and all(held.get(k) == claimed.get(k) for k in ("id", "taken_at", "holder")))


def drop_initial_lease(p, claimed: dict) -> None:
    with LeaseLock(p):
        if same_initial_lease(read_lease(p), claimed):
            write_lease(p, None)


def require_initial_lease(p, claimed: dict) -> dict:
    """Caller holds LeaseLock. Never resurrect an expired claim or overwrite its successor."""
    held = live_lease(p)
    if not same_initial_lease(held, claimed):
        raise RuntimeError("initial lease lost or expired; lease again")
    return held


def _remote_lease(args, claimed: dict) -> int:
    T = time.monotonic()
    p = slot_paths(args.slot)
    state = load_state(p)
    out: dict = {"ok": False, "slot": args.slot, "side": side_name(args.slot), "window": window_title(args.slot)}
    if root := side_root(p):
        out["side_root"] = str(root)
    if not state.get("ready"):
        phase, detail = slot_phase({**state, "slot": args.slot})
        out["error"] = f"slot {args.slot} is setting up ({detail})" if phase == "setup" else f"slot-{args.slot} is not set up"
        print(json.dumps(out))
        return EXIT_NONE_FREE
    unmet = slot_unmet(p, state)
    if unmet:
        out.update(error=f"slot-{args.slot} is unhealthy: {'; '.join(unmet)}", unhealthy=unmet,
                   next=f"scripts/cmux-next/loop setup HOST --slot {args.slot} (repairs it), or lease another slot")
        print(json.dumps(out))
        return EXIT_NONE_FREE
    now = time.time()
    lease = {"id": args.id, "holder": args.holder, "branch": args.branch, "pr": args.pr, "sha": args.sha,
             "release": bool(args.release), "ttl": args.ttl, "taken_at": now, "expires_at": now + args.ttl,
             "used_at": now, "idle_s": getattr(args, "idle_release", None) or IDLE_RELEASE_S}
    with LeaseLock(p):
        held_by = live_lease(p)
        if held_by:
            out.update(error=f"leased to {held_by.get('holder')}", lease=held_by)
            print(json.dumps(out))
            return EXIT_NONE_FREE
        write_lease(p, lease)
        claimed.update(lease)
    out["lease"] = lease
    out["preempted"] = preempt_keep_warm(p)
    try:
        sha, label = fetch_target(p, args)
    except (RuntimeError, subprocess.TimeoutExpired) as e:
        drop_initial_lease(p, claimed)
        out["error"] = f"fetch: {e}"[-800:]
        print(json.dumps(out))
        return 1
    with LeaseLock(p):
        lease = require_initial_lease(p, claimed)
        lease["sha"] = sha
        write_lease(p, lease)
    out["fetch_s"] = round(time.monotonic() - T, 2)
    buf = __import__("io").StringIO()
    real = sys.stdout
    sys.stdout = buf
    try:
        code = remote_apply(argparse.Namespace(slot=args.slot, sha=sha, fetch=None, want_sha=None, branch=label,
                                               rebuild=False, background=False, json=True, allow_clean=True,
                                               owner=f"lease {args.holder}", lease=args.id, holder=args.holder))
    except SlotBusy as e:  # Cancellation is not busy: propagate it and let the claim expire normally.
        sys.stdout = real
        drop_initial_lease(p, claimed)
        out["error"] = e.text[-400:]
        print(json.dumps(out))
        return EXIT_NONE_FREE
    finally:
        sys.stdout = real
    try:
        applied = json.loads(buf.getvalue().strip().splitlines()[-1])
    except (ValueError, IndexError):
        applied = {"ok": False, "error": f"apply exited {code}"}
    with LeaseLock(p):
        # The lease's own build ended: a client whose lease call lost its ssh adopts the lease from this marker,
        # never from the slot's earlier build (host_lease_record).
        held = require_initial_lease(p, claimed)
        held["built"] = {"at": time.time(), "sha": applied.get("sha") or sha, "ok": bool(applied.get("ok")),
                         "error": (str(applied.get("error"))[-400:] if applied.get("error") else None)}
        write_lease(p, held)
    out["apply"] = applied
    out["rung"] = applied.get("rung")
    if applied.get("disk_refused"):
        drop_initial_lease(p, claimed)
        out["error"] = applied.get("error") or "disk admission refused"
        out["lease"] = None
        print(json.dumps(out))
        return 1
    state = load_state(p)
    if not applied.get("ok"):
        # The app may still be up from an earlier build: make sure something answers, and say what failed.
        out["error"] = applied.get("error") or "the side instance did not answer after the change"
    h = health(p, args.slot)
    if not h["ok"] and state.get("app"):
        remake_side(p, state, state["app"], state.get("placement") or "parked")
        h = wait_healthy(p, args.slot, 120)
    out["health"] = h
    png = str(p["cache"] / "lease-first-pixel.png")
    s = shot(p, args.slot, png)
    if not s.get("ok") and "not granted" in str(s.get("detail") or ""):
        # A Mac with no Screen Recording grant yet (one slot Mac, 2026-12-10) built and answers: the missing picture is
        # not a failed lease. Failing it handed the caller exit 1 after a good 452 s build and gave the slot back.
        s["skipped"] = "no screen-capture grant on this Mac"
    out["shot"] = s
    out["first_pixel_remote_s"] = round(time.monotonic() - T, 2) if s["ok"] else None
    out["app_commit"] = app_commit(p, args.slot)
    out["shows_sha"] = out["app_commit"] == sha
    if not out["shows_sha"] and applied.get("ok") and applied.get("rung") not in LIVE_RUNGS:
        # Applied means the running app is the asked commit, read after the apply: a rebuild's app carries it, and
        # rung "none" only when nothing a build reads changed between the app's commit and it.
        try:
            same = bool(out["app_commit"]) and applied.get("rung") == "none" and \
                classify(changed_files(p, out["app_commit"], sha)) == "none"
        except Exception:  # an app commit the checkout does not have: not shown to be the same
            same = False
        if not same:
            applied["ok"] = False
            applied["error"] = (f"the app runs {str(out['app_commit'])[:12]}, not the asked {sha[:12]} "
                                f"(rung {applied.get('rung')})")
            out["error"] = applied["error"]
    if not out["shows_sha"]:
        out["shows_note"] = ("the app runs an older build with this commit's live patches or web code on top"
                             if applied.get("rung") in ("swift-live", "web-live", "rust-swap", "none") else
                             "the app's CMUXCommit is not the leased commit")
    # A capture the unattended-Mac gate skipped proves nothing either way; it does not fail a lease that built and answers.
    out["ok"] = bool(applied.get("ok") and h["ok"] and (s["ok"] or s.get("skipped")))
    if args.release:
        # RFD 0152's Release row: that commit's published Release app beside the slot's (`cmux app try REF --beside`;
        # it never builds here, an open PR's head goes into a NIGHTLY copy instead).
        t = time.monotonic()
        ref = str(args.pr) if args.pr else sha
        res = side(p, "cli", side_name(args.slot), "--", "app", "try", ref, "--beside", check=False, timeout=3600)
        out["release_try"] = {"ok": res.returncode == 0, "seconds": round(time.monotonic() - t, 2),
                              "detail": "\n".join(((res.stdout or "") + (res.stderr or "")).strip().splitlines()[-8:])}
    # A web edit later shows by Fast Refresh only through the slot's dev server: start it now, after the first pixel.
    if not web_up(state) and (p["checkout"] / "webviews/package.json").is_file():
        script = Path.home() / ".cache/cmux-loop/loop.py"
        subprocess.Popen([sys.executable, str(script if script.is_file() else SCRIPT), "remote", "web", "--slot",
                          args.slot], stdout=subprocess.DEVNULL, stderr=open(p["cache"] / "web-server.log", "a"),
                         start_new_session=True)
        out["web"] = "starting"
    out["remote_total_s"] = round(time.monotonic() - T, 2)
    if stop := getattr(args, "initial_beat", None):
        stop.set()  # before the lock: a beat that takes the lock after this writes nothing
    with LeaseLock(p):
        held = require_initial_lease(p, claimed)
        if out["ok"]:  # the TTL is the holder's time with the slot: it starts now, not when the build began
            held["expires_at"] = max(held.get("expires_at") or 0, time.time() + float(args.ttl))
            write_lease(p, held)
        # A failed lease keeps the slot only FAILED_LEASE_S unless renewed: `warm-slot lease` is told it failed (exit
        # 1) and remembers no lease, so the slot read leased to nobody for its whole TTL (one slot, 2026-12-10, a PR
        # whose build failed). A holder who pushes a fix (`loop push --lease`, `warm-slot edit`) renews it.
        if not out["ok"]:
            held["expires_at"] = min(held.get("expires_at") or 0, time.time() + FAILED_LEASE_S)
            write_lease(p, held)
            out["expires_at"] = held["expires_at"]
        # A renewal during the build may have changed expiry. Report the current claim while locked.
        out["lease"] = held
        print(json.dumps(out))
    return 0 if out["ok"] else 1


def remote_web(args) -> int:
    p = slot_paths(args.slot)
    state = load_state(p)
    w = web_server(p, state)
    fresh = load_state(p)
    fresh["web"] = state.get("web")
    save_state(p, fresh)
    print(json.dumps(w))
    return 0 if w["ok"] else 1


def remote_renew(args) -> int:
    p = slot_paths(args.slot)
    with LeaseLock(p):
        lease = read_lease(p)
        if not lease or lease.get("id") != args.lease:
            print(json.dumps({"ok": False, "error": f"no lease {args.lease} on slot-{args.slot}", "lease": lease}))
            return 1
        if (lease.get("expires_at") or 0) <= time.time():
            print(json.dumps({"ok": False, "error": "lapsed; lease again", "lease": lease}))
            return 1
        lease["expires_at"] = time.time() + (args.ttl or lease.get("ttl") or 3600)
        if args.ttl:
            lease["ttl"] = args.ttl
        if getattr(args, "touch", False):
            lease["used_at"] = time.time()
        write_lease(p, lease)
    print(json.dumps({"ok": True, "lease": lease}))
    return 0


def release_lease(args) -> int:
    p = slot_paths(args.slot)
    with LeaseLock(p):
        lease = read_lease(p)
        if not lease or lease.get("id") != args.lease:
            print(json.dumps({"ok": False, "error": f"no lease {args.lease} on slot-{args.slot}", "lease": lease}))
            return 1
        write_lease(p, None)
    script = Path.home() / ".cache/cmux-loop/loop.py"
    # The background refresh first quits the app and the copies this lease launched (end_lease), then moves the slot
    # to the tip without launching it: release answers at once.
    subprocess.Popen([sys.executable, str(script if script.is_file() else SCRIPT), "remote", "refresh", "--slot",
                      args.slot, "--after-release", "--owner", KEEP_WARM_OWNER, "--ended-lease", json.dumps(lease),
                      "--why", getattr(args, "why", None) or "released"],
                     stdout=open(p["cache"] / "refresh.log", "a"), stderr=subprocess.STDOUT, start_new_session=True)
    print(json.dumps({"ok": True, "released": lease, "then": f"slot-{args.slot} moves back to {BASE_BRANCH} in the background"}))
    return 0


def remote_status(args) -> int:
    root = Path.home() / "Library/Caches/cmux-warm"
    slots = []
    console_now = on_console_user()
    for d in sorted(root.glob("slot-*")):
        p = slot_paths(d.name[len("slot-"):])
        state = load_state(p)
        if not state:
            continue
        # A busy mark whose lock nobody holds is a killed push: report it free.
        if state.get("busy") and p["lock"].exists():
            with p["lock"].open("a") as fh:
                try:
                    fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    fcntl.flock(fh, fcntl.LOCK_UN)
                    state["busy"] = False
                except BlockingIOError:
                    pass
        state["running"] = health(p, state["slot"])["ok"] if not args.fast else None
        # Live, not the value setup stored: a console that changed since (a login, a switch) changes capture.
        state["console_user"] = console_now or "(no console session)"
        lease = read_lease(p)
        if lease:
            lease["lapsed"] = (lease.get("expires_at") or 0) <= time.time()
        state["lease"] = lease
        unmet = slot_unmet(p, state) if state.get("ready") else []
        state["unhealthy"] = unmet or None
        cap = read_capture(p)
        if state["running"] and (cap is None or time.time() - float(cap.get("ts") or 0) >= CAPTURE_PROBE_EVERY_S):
            cap = capture_probe(p, state["slot"]) or cap
        state["capture"] = cap
        state["no_capture"] = no_capture(cap)
        # An app that quit while idle (stop_app) is a free slot: a lease or push starts it.
        state["state"] = ("leased" if lease and not lease["lapsed"] else
                          "busy" if state.get("busy") else "unhealthy" if unmet else
                          NO_CAPTURE if state["no_capture"] and state.get("ready") else
                          "free" if state.get("ready") and (state["running"] is not False or state.get("stopped"))
                          else "down" if state.get("ready") else "setup")
        since = last_use(p, state, lease if lease and not lease["lapsed"] else None)
        state["idle_for_s"] = None if since is None else int(time.time() - since)
        state["idle_bound_s"] = (lease or {}).get("idle_s") or IDLE_RELEASE_S
        state["mode"] = MODES.get((state.get("last") or {}).get("rung") or "", "incremental")
        state["app_path"] = state.get("app")
        stamp = (state.get("last") or {}).get("ts") or (state.get("setup") or {}).get("ts")
        state["updated_at"] = stamp
        slots.append(state)
    capacity = host_capacity()
    free = free_gb()
    out = {"host": os.uname().nodename, "load": capacity["cpu"]["load"], "cores": capacity["cpu"]["cores"],
           "capacity": capacity, "slots": slots, "dev_apps": dev_apps(slots),
           "disk": {"free_gb": round(free, 1), "floor_gb": DISK_FLOOR_GB, "low": free < DISK_FLOOR_GB}}
    print(json.dumps(out) if args.json else json.dumps(out, indent=2))
    return 0


APP_MAIN = re.compile(r"^(/.*?\.app)/Contents/MacOS/[^/]+$")
LSTART = "%a %b %d %H:%M:%S %Y"


def ios_live_lease(bundle: str, now: float | None = None) -> dict | None:
    """The live lease of the iOS live pair or slot whose Mac app BUNDLE is (scripts/ios-live/host.sh `lease`:
    <pair or slot>/lease/owner.json, {"owner", "since", "until"}), as a dev_apps lease ({"id", "holder", "until"}),
    or None when no live one holds it. The pair's own lease is the only lease such an app has: without it a leased
    pair app was listed as unleased."""
    parts = Path(bundle).parts
    if "ios-live" not in parts:
        return None
    top = parts.index("ios-live")
    now = time.time() if now is None else now
    for end in range(len(parts) - 1, top, -1):
        owner = Path(*parts[:end]) / "lease" / "owner.json"
        try:
            cur = json.loads(owner.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            continue
        if not isinstance(cur, dict) or not cur.get("owner") or float(cur.get("until") or 0) <= now:
            return None
        return {"id": "ios-live:" + "/".join(parts[top + 1:end]), "holder": str(cur["owner"]),
                "until": cur.get("until")}
    return None


def dev_apps(slots: list[dict], ps_text: str | None = None) -> list[dict]:
    """Every DEV app running as this user here: a main executable of a cmux bundle that is a DEV build (its name says
    DEV, or it lives under the warm slots or the side-instance copies). Each with the slot or copy it is, its lease
    (or none), when it started, and how long nobody used it, for NOW's running-DEV-builds line. The Mac's NIGHTLY
    and production apps are not DEV builds and are not listed."""
    if ps_text is None:
        ps_text = run(["ps", "-x", "-U", str(os.getuid()), "-o", "pid=,lstart=,comm="], check=False).stdout or ""
    by_path: dict[str, dict] = {}
    for st in slots:
        p = slot_paths(st["slot"])
        path = side(p, "path", side_name(st["slot"]), check=False, timeout=30).stdout.strip() \
            if (p["checkout"] / "scripts/cmux-next/side-instance.sh").is_file() else ""
        lease = st.get("lease") if isinstance(st.get("lease"), dict) and not st["lease"].get("lapsed") else None
        if path:
            by_path[path.rstrip("/")] = {"kind": "slot", "slot": st["slot"], "name": side_name(st["slot"]),
                                         "lease": lease, "idle_s": st.get("idle_for_s"),
                                         "bound_s": st.get("idle_bound_s") or IDLE_RELEASE_S}
        for c in read_copies(p):
            cpath = (side_dir(p, c["name"]))
            held = lease if lease and lease.get("id") == c.get("lease") else None
            by_path[f"copy:{c['name']}"] = {"kind": "copy", "slot": st["slot"], "name": c["name"], "lease": held,
                                            "dir": str(cpath), "idle_s": st.get("idle_for_s") if held else
                                            int(time.time() - (c.get("ts") or 0)), "bound_s": IDLE_RELEASE_S}
    out = []
    for line in ps_text.splitlines():
        parts = line.split(None, 6)
        if len(parts) < 7 or not parts[0].isdigit():
            continue
        m = APP_MAIN.match(parts[6].strip())
        if not m:
            continue
        bundle = m.group(1)
        if ".app/" in bundle:  # a helper inside an app bundle (its renderer, file helper): the app counts once
            continue
        base = Path(bundle).name
        under = "/cmux-warm/" in bundle or "/cmux-side/" in bundle or "/side-root/" in bundle
        if "cmux" not in base.lower() or "park-display" in base or not (under or "DEV" in base):
            continue
        try:
            started = time.mktime(time.strptime(" ".join(parts[1:6]), LSTART))
        except ValueError:
            started = None
        known = by_path.get(bundle) or next((v for k, v in by_path.items() if k.startswith("copy:") and
                                             bundle.startswith(v.get("dir", "\0") + "/")), None)
        # Not this loop's: a by-hand side copy, a Linux slot's app (warm-slot's linux_slot runs it from
        # ~/Applications/linux-slot), an iOS live pair's Mac app, a dev-build-try install. Listed, never quit here.
        kind = (known or {}).get("kind") or ("side-copy" if under else "linux-slot" if "/linux-slot/" in bundle else
                                             "ios-live" if "/ios-live/" in bundle else
                                             "dev-build-try" if "try" in base.lower() else "other")
        lease = (known or {}).get("lease") or (ios_live_lease(bundle) if kind == "ios-live" else None)
        out.append({"pid": int(parts[0]), "app": bundle, "name": (known or {}).get("name") or base,
                    "kind": kind, "slot": (known or {}).get("slot"), "started_at": started,
                    "lease_id": (lease or {}).get("id"), "holder": (lease or {}).get("holder"),
                    "idle_s": (known or {}).get("idle_s"), "bound_s": (known or {}).get("bound_s") or IDLE_RELEASE_S})
    return out


def remote_health(args) -> int:
    p = slot_paths(args.slot)
    h = health(p, args.slot)
    print(json.dumps(h))
    return 0 if h["ok"] else 1


def remote_release(args) -> int:
    if getattr(args, "lease", None):
        return release_lease(args)
    p = slot_paths(args.slot)
    state = load_state(p)
    with p["lock"].open("a") as fh:
        try:
            fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            print(f"slot-{args.slot}: a push is running (pid holds the lock); not released")
            return 1
        state.update(busy=False, busy_since=None)
        save_state(p, state)
    print(f"slot-{args.slot}: free")
    return 0


def build_parser() -> argparse.ArgumentParser:
    ap = argparse.ArgumentParser(prog="loop", description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="verb", required=True)

    s = sub.add_parser("prebuild", help="build a PR's head on a slot before anyone leases it (a lease preempts it)")
    s.add_argument("host")
    s.add_argument("--slot", default="a")
    s.add_argument("--pr", type=int, required=True)
    s.set_defaults(fn=cmd_prebuild)

    s = sub.add_parser("setup")
    s.add_argument("host")
    s.add_argument("--slot", default="a")
    s.add_argument("--branch")
    s.add_argument("--cores", type=int, default=6)
    s.add_argument("--ram-gb", type=int, default=12)
    s.add_argument("--placement", choices=["parked", "shown"], default="parked")
    s.add_argument("--build", choices=["debug", "live"], default="debug",
                   help="debug: the incremental Debug build (default); live: the live code build Swift patches go into")
    s.add_argument("--track", choices=["latest-ish", "tip"], default=None,
                   help="what keep-warm moves an idle slot to: latest-ish (default, published daemons) or the tip itself")
    s.add_argument("--size", choices=sorted(SIZES), default=None,
                   help="lean: a small-disk Mac (shared-object clone, small caps, the 20 GiB floor), kept for every later "
                        "loop run there; full: the default bounds (default: what the Mac already has)")
    s.add_argument("--json", action="store_true")
    s.set_defaults(fn=cmd_setup)

    s = sub.add_parser("push")
    s.add_argument("branch", nargs="?")
    # `warm-slot push --branch lane/X` takes the flag; two helpers in a row typed it here too and got "unrecognized
    # arguments" (2026-12-16). Both spellings name the same ref.
    s.add_argument("--branch", dest="branch_flag", metavar="BRANCH", help="the branch, as `loop push BRANCH`")
    s.add_argument("--diff", action="store_true")
    s.add_argument("--host")
    s.add_argument("--slot")
    s.add_argument("--rebuild", action="store_true")
    s.add_argument("--sha", help="the commit BRANCH must be at (checked on the slot)")
    s.add_argument("--bundle", action="store_true", help="an incremental build, never a live patch: app_path is a built app")
    s.add_argument("--background", action="store_true", help="build at background QoS (taskpolicy -b) on the slot")
    s.add_argument("--lease", help="the lease of a leased slot (loop lease prints it)")
    s.add_argument("--holder", help="or the lease's holder")
    s.add_argument("--owner", help="prebuild: a build no one waits on yet; a lease preempts it")
    s.add_argument("--json", action="store_true")
    s.set_defaults(fn=cmd_push)

    s = sub.add_parser("status")
    s.add_argument("hosts", nargs="*")
    s.add_argument("--json", action="store_true")
    s.set_defaults(fn=cmd_status)

    s = sub.add_parser("pick")
    s.add_argument("--branch")
    s.add_argument("--json", action="store_true")
    s.set_defaults(fn=cmd_pick)

    for name, fn in (("health", cmd_health), ("release", cmd_release)):
        s = sub.add_parser(name)
        s.add_argument("--host")
        s.add_argument("--slot")
        s.add_argument("--json", action="store_true")
        if name == "release":
            s.add_argument("--lease", help="free this lease's slot (it then moves back to feat-cmux-next)")
        s.set_defaults(fn=fn)

    s = sub.add_parser("lease")
    s.add_argument("--host")
    s.add_argument("--slot")
    want = s.add_mutually_exclusive_group(required=True)
    want.add_argument("--branch")
    want.add_argument("--pr", type=int)
    want.add_argument("--sha")
    s.add_argument("--holder", required=True)
    s.add_argument("--ttl", type=int, required=True, help="seconds; renew pushes it out, keep-warm frees a lapsed one")
    s.add_argument("--idle-release", type=int,
                   help=f"seconds without use (a push, a loop verb, a CLI call) before keep-warm releases it "
                        f"(default {IDLE_RELEASE_S})")
    s.add_argument("--release", action="store_true", help="also open the commit's Release app beside it (cmux app try)")
    s.add_argument("--json", action="store_true")
    s.set_defaults(fn=cmd_lease)

    s = sub.add_parser("renew")
    s.add_argument("--lease", required=True)
    s.add_argument("--ttl", type=int)
    s.add_argument("--touch", action="store_true",
                   help="also mark the lease used now; a plain renew is a heartbeat and does not keep an idle lease")
    s.add_argument("--json", action="store_true")
    s.set_defaults(fn=cmd_renew)

    s = sub.add_parser("refresh")
    s.add_argument("--host")
    s.add_argument("--slot")
    s.add_argument("--exact-tip", action="store_true")
    s.add_argument("--json", action="store_true")
    s.set_defaults(fn=cmd_refresh)

    s = sub.add_parser("shot")
    s.add_argument("--host")
    s.add_argument("--slot")
    s.add_argument("--out", required=True)
    s.add_argument("--json", action="store_true")
    s.set_defaults(fn=cmd_shot)

    for verb in ("history", "rollback", "clone"):
        s = sub.add_parser(verb)
        s.add_argument("--host")
        s.add_argument("--slot", help="HOST/NAME")
        s.add_argument("--lease", help="the lease's slot (and, for rollback, the right to change it)")
        s.add_argument("--json", action="store_true")
        if verb == "rollback":
            s.add_argument("--to", default="1", help="N (1: the build before) or a commit's hex prefix")
            s.add_argument("--holder")
        if verb == "clone":
            s.add_argument("new", help="the clone's side instance name")
            s.add_argument("--launch", action="store_true")
        s.set_defaults(fn=cmd_side, verb=verb, to="1", holder=None, new=None, launch=False)

    r = sub.add_parser("remote", help=argparse.SUPPRESS)
    rsub = r.add_subparsers(dest="op", required=True)
    s = rsub.add_parser("setup")
    s.add_argument("--slot", default="a")
    s.add_argument("--branch")
    s.add_argument("--cores", type=int, default=6)
    s.add_argument("--ram-gb", type=int, default=12)
    s.add_argument("--placement", default="parked")
    s.add_argument("--build", default="debug")
    s.add_argument("--track", default=None)
    s.add_argument("--size", choices=sorted(SIZES), default=None)
    s.add_argument("--json", action="store_true")
    s.set_defaults(fn=remote_setup)
    s = rsub.add_parser("keep-warm")
    s.add_argument("--idle-after", type=int, default=600)
    s.add_argument("--gap", type=int, default=KEEP_WARM_GAP_S)
    s.add_argument("--idle-release", type=int, default=IDLE_RELEASE_S,
                   help="seconds without use before a lease is released and an unleased slot's app quits")
    s.add_argument("--json", action="store_true")
    s.set_defaults(fn=remote_keep_warm)
    s = rsub.add_parser("prebuild")
    s.add_argument("--slot", default="a")
    s.add_argument("--pr", type=int, required=True)
    s.add_argument("--json", action="store_true")
    s.set_defaults(fn=remote_prebuild)
    s = rsub.add_parser("apply")
    s.add_argument("--slot", default="a")
    s.add_argument("--sha")
    s.add_argument("--fetch")
    s.add_argument("--want-sha")
    s.add_argument("--bundle-stdin", action="store_true", help="the new commits come as a base64 git bundle on stdin")
    s.add_argument("--fallback-fetch", help="the branch to fetch from origin when the bundle is not taken")
    s.add_argument("--branch")
    s.add_argument("--rebuild", action="store_true")
    s.add_argument("--background", action="store_true")
    s.add_argument("--lease")
    s.add_argument("--holder")
    s.add_argument("--owner", help="who the build is for (prebuild: yields to a lease)")
    s.add_argument("--json", action="store_true")
    s.set_defaults(fn=remote_apply)
    s = rsub.add_parser("status")
    s.add_argument("--json", action="store_true")
    s.add_argument("--fast", action="store_true")
    s.set_defaults(fn=remote_status)
    for name, fn in (("health", remote_health), ("release", remote_release)):
        s = rsub.add_parser(name)
        s.add_argument("--slot", default="a")
        s.add_argument("--json", action="store_true")
        if name == "release":
            s.add_argument("--lease")
        s.set_defaults(fn=fn)
    s = rsub.add_parser("lease")
    s.add_argument("--slot", default="a")
    s.add_argument("--id", required=True)
    s.add_argument("--holder", required=True)
    s.add_argument("--ttl", type=int, required=True)
    s.add_argument("--idle-release", type=int)
    s.add_argument("--branch")
    s.add_argument("--pr", type=int)
    s.add_argument("--sha")
    s.add_argument("--release", action="store_true")
    s.add_argument("--json", action="store_true")
    s.set_defaults(fn=remote_lease)
    s = rsub.add_parser("renew")
    s.add_argument("--slot", default="a")
    s.add_argument("--lease", required=True)
    s.add_argument("--ttl", type=int)
    s.add_argument("--touch", action="store_true")
    s.add_argument("--json", action="store_true")
    s.set_defaults(fn=remote_renew)
    s = rsub.add_parser("refresh")
    s.add_argument("--slot", default="a")
    s.add_argument("--exact-tip", action="store_true")
    s.add_argument("--after-release", action="store_true")
    s.add_argument("--ended-lease", help=argparse.SUPPRESS)  # the released lease's JSON: its app and copies quit
    s.add_argument("--why", help=argparse.SUPPRESS)
    s.add_argument("--owner")
    s.add_argument("--json", action="store_true")
    s.set_defaults(fn=remote_refresh)
    s = rsub.add_parser("web")
    s.add_argument("--slot", default="a")
    s.add_argument("--json", action="store_true")
    s.set_defaults(fn=remote_web)
    s = rsub.add_parser("shot")
    s.add_argument("--slot", default="a")
    s.add_argument("--out")
    s.add_argument("--json", action="store_true")
    s.set_defaults(fn=remote_shot)
    for verb in ("history", "rollback", "clone"):
        s = rsub.add_parser(verb)
        s.add_argument("--slot", default="a")
        s.add_argument("--json", action="store_true")
        s.add_argument("--to", default="1")
        s.add_argument("--lease")
        s.add_argument("--holder")
        s.add_argument("--new")
        s.add_argument("--launch", action="store_true")
        s.set_defaults(fn=remote_side)
    return ap


SHIPPED_COPY = re.compile(r"^loop-[0-9a-f]{16}\.py$")


def refresh_stable_from_shipped(args, script: Path | None = None) -> str | None:
    """A remote op run from a caller's shipped copy (loop-HASH.py) also refreshes the keep-warm agent's loop.py.
    Only keep-warm called refresh_stable_script, so a Mac whose loop.py predates that function never ran it: its
    agent kept the 2026-12-12 09:24 copy, without budget_profile's keep-newest pass, and the slot's cargo try/ sat at
    25.8 GiB over a 6 GiB budget, every tick logging "kept" while the volume was 20 GiB free (a slot Mac, 2026-12-13).
    Every lease and push runs a shipped copy, so the next one fixes it. Never fails the op."""
    script = script or SCRIPT
    if getattr(args, "verb", None) != "remote" or not SHIPPED_COPY.match(script.name):
        return None
    try:
        return refresh_stable_script()
    except Exception as e:  # noqa: BLE001 - the op the caller asked for still runs
        log(f"stable loop.py refresh failed: {e}")
        return None


def main() -> int:
    args = build_parser().parse_args()
    if refreshed := refresh_stable_from_shipped(args):
        log(refreshed)
    try:
        return args.fn(args)
    except SlotBusy as e:
        # On stdout, the line the client reads (apply_result), never only a SystemExit message on stderr.
        print(json.dumps({**e.payload(), **({"slot": args.slot} if getattr(args, "slot", None) else {})}), flush=True)
        log(e.text)
        return EXIT_BUSY


if __name__ == "__main__":
    sys.exit(main())
