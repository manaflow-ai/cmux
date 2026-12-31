#!/usr/bin/env python3
"""Keep NEXT's package checkouts and compilation cache on a trusted worker, never its build state.

An incremental Xcode build can keep stale autolink and force-load data in
objects it did not recompile after an import set changed, and those objects
then link into the shipped app. So every shipped build starts from an empty
DerivedData with its inputs at their checkout times. Only the package
checkouts (source, no build output) and Xcode's compilation cache stay,
outside the workspace, scoped to the runner, source path and toolchain. The
compilation cache is content-keyed (each key includes the job's explicit
module dependencies), so a hit replays exactly what a cold compile of the same
inputs produces; it is the warm state main restores from R2 (hq-25), kept on
the dedicated worker's disk instead. Earlier revisions of this script also
kept DerivedData there and replayed old input times; prepare deletes that state.

The worker also keeps the crate sources that the third-party notices read
(CMUX_NEXT_NOTICES_CACHE, about 1,100 crates that each job otherwise downloads
again, about 3 minutes). A crates.io version never changes, fetch_crates.py
checks each download against Cargo.lock's sha256 and writes it under a
partial name first, and the notices read them as text. The checkouts where
the notices run cargo are not kept.

The dedicated nightly-next builder is the one exception (Leo, 2026-10-27: "what if we
just dedicatd one, only, always, and it just incrementally... did the thing? clear its
stuff, etc"). Its runner (`<host>-nightly-next` or glaeda's `<host>-glaeda-nightly-next`)
runs only nightly-next's app build, so it keeps one DerivedData per identity and builds
each new tip on it. Every runner of the dedicated nightly-only minis (`<host>-glaeda-nightly-only-K`) does
the same through the Mac's host build root (below). An incremental build is a real compile of every changed file.

It never starts from an empty DerivedData because of what changed (Leo, 2026-12-10: "but we should aim for 0 full
rebuilds"). The wipes this file made before were a guard for one bug, and that bug is gone:
- 2026-10-18 (#21762) found "stale autolink and force-load data in objects it did not recompile after an import set
  changed". Those builds replayed old input mtimes into a kept DerivedData, so Xcode skipped files that had changed.
  Nothing replays mtimes now, and the Release build reads file contents (XCBUILD_FILE_SYSTEM_MODE=checksum-only,
  app-host-build-root.sh), so every changed source, manifest, module map and setting is seen and its compile reruns.
  An object whose source did not change has the same imports and the same autolink data; the link reads the build
  graph's current object list, so an object of a removed file or target is never linked.
- Xcode itself rebuilds in place when the toolchain, a build setting, Package.swift, Package.resolved, the project,
  an xcconfig or a module map changes: those are inputs of its build description and of every compile task they
  reach. The DEV warm slots (scripts/cmux-next/loop) have built every Package.swift and project change on their kept
  DerivedData since 2026-12-06 with no wipe (2026-12-10: those "mode clean" builds took no longer than the others).
- With content-keyed compiles a wipe only costs: on the one-Mac builder a wiped Release build took 990-1099 s
  against 467 s on the kept DerivedData (2026-12-10), and the old rules wiped 25 of 91 15-minute windows of a day.
What still builds from empty: the first build on a builder (nothing is kept yet; a newer toolchain's or path's
identity adopts the newest kept DerivedData instead of starting empty). A nearly full data volume (prune_host) drops the
compilation cache, never the DerivedData: a clean build writes the same DerivedData back, so emptying it made no room and
cost a clean build (the one-Mac builder, 2026-12-10: 10 of 33 clean builds in a day, each freeing 3.7 GiB). A crashed Xcode
build service drops only the build database (XCBuildData), never the objects or the cache. Each build's line
`NEXT Release build: MODE DerivedData (WHY)` names it, and BUILD_LOG keeps one JSON line per build for the
clean-build detector (leo-workspace tools/now_nightly_clean_builds_source.py: red on any clean build in a day).

One build root per host (prepare-host, finish-host). Xcode's compilation cache keys hold the
absolute source, DerivedData and package checkout paths, so a kept DerivedData and cache per
runner slot gave each slot its own keys: two slots per Mac built every other or every fourth tip
each, their entries pushed each other out of the one size-capped CAS, and an incremental build
compared against that slot's last build several tips back. The Release build step
(app-host-build-root.sh) therefore builds from HOST_ROOT/src, a clone of the checkout, into
HOST_ROOT/DerivedData with the packages in HOST_ROOT/SourcePackages, under a flock that is never
waited for; a held lock builds on the slot's own state as before. The clean rules are the same
ones, judged against the host's last build. The paths are the same on every nightly Mac, so the
keys match across them too.
"""
from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import threading
import time
from typing import Mapping
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from builder_products import reclaim_before_cache_drop  # noqa: E402
from ci_process_tree import run_bounded  # noqa: E402

STATE_ROOT = 'Library/Caches/cmux-nightly-next'
INCREMENTAL_STATE = 'incremental.json'
KEY_PATHS = re.compile(r'(^|/)(Package\.resolved|build\.zig\.zon|rust-toolchain(\.toml)?|\.xcode-version'
                       r'|cef-manifest\.json|ensure-cef\.sh|ensure-remote-browser-host\.sh|download-prebuilt-ghosttykit\.sh'
                       r'|nightly-swift-defines\.sh|run-xcodebuild-with-diagnostics\.sh|fleet-compilation-cache\.sh'
                       r'|app-build-release\.sh|app-host-build-root\.sh|compilation-cache\.sh)$')
# The build's own settings: the Release build step's text (its xcodebuild settings and how it forms
# OTHER_SWIFT_FLAGS) and the decide outputs it reads (BUILD_SETTINGS in the environment of the
# prepare step). A change to either is a clean build: objects compiled under other -D flags,
# architectures or settings are never reused.
BUILD_WORKFLOW = '.github/workflows/nightly.yml'
BUILD_STEP = '      - name: Build nightly app (Release)\n'
BUILD_SETTINGS = ('SWIFT_IMPORT_FLAGS', 'IMPORT_VARIANT', 'EMPTY_BROWSER_SOURCES', 'NIGHTLY_COMPILE_ARCHS',
                  'CHANNEL_ICON_NAME', 'NIGHTLY_FAST_BUILD')
# An import or include line added or removed in a source file: the import set changes, the audited
# case for stale autolink and force-load data in objects that were not recompiled. A changed
# conditional-compilation line (#if, #elseif, #else, #endif, #ifdef, #ifndef, #elif) counts too: it can
# switch an unchanged import line in or out.
IMPORT_SOURCES = ('*.swift', '*.h', '*.hh', '*.hpp', '*.hxx', '*.inc', '*.def', '*.m', '*.mm', '*.c', '*.cc',
                  '*.cpp', '*.cxx', '*.modulemap', '*.apinotes')
IMPORT_LINE = re.compile(r'^[+-](?![+-]).*\bimport\s|^[+-]\s*#\s*(import|include|include_next)\b'
                         r'|^[+-]\s*@import\b'
                         r'|^[+-](?![+-])\s*#\s*(if|ifdef|ifndef|elif|elseif|else|endif)\b')
# SwiftPM manifests feed Xcode's package graph. Xcode rebuilds the affected package targets in place, so a
# manifest-only edit must keep unrelated targets' DerivedData available. Package.resolved remains in KEY_PATHS
# because changing the resolved graph can change any package binary.
STRUCTURE_PATHS = re.compile(r'(^|/)([^/]+\.pbxproj|[^/]+\.xcconfig|[^/]+\.modulemap'
                             r'|[^/]+\.xcscheme|[^/]+\.entitlements|[^/]+\.xcfilelist)$')
# Top-level trees the Release app build never reads (no project or package in it references them), so
# a change there leaves the kept DerivedData valid.
OUTSIDE_APP_BUILD = ('Prototypes/',)
# Trees whose source files the Release app build never compiles into an object Xcode links: the iOS app and its
# packages (the macOS project reads cmux-next-ios only as an input of the cmux-mobile-host cargo phase, which builds
# a separate executable) and scripts/ (the project compiles App/, its fixture and the local packages; scripts/ gives
# it shell and Python tools). An import line there cannot leave stale autolink data in a kept object, so the import
# rule skips them; their structure files (entitlements) still count.
IMPORT_OUTSIDE_APP_BUILD = (*OUTSIDE_APP_BUILD, 'cmux-next-ios/', 'Packages/iOS/', 'scripts/')
# A Swift package target's own source directory: the unit whose import set the clean rule compares.
SWIFT_TARGET_UNIT = re.compile(r'^(?P<unit>(?:.+/)?Sources/[^/]+)/.+\.swift$')
# One Swift import statement (attributes and an access level allowed), as the set compares it.
SWIFT_IMPORT = re.compile(r'^\s*(?:@[A-Za-z_]+(?:\([^)]*\))?\s+)*'
                          r'(?:(?:public|package|internal|private|fileprivate|open)\s+)?import\s+\S')
CONDITIONAL_OPEN = re.compile(r'^\s*#\s*if\b')
CONDITIONAL_CLOSE = re.compile(r'^\s*#\s*endif\b')
CONDITIONAL_LINE = re.compile(r'^[+-](?![+-])\s*#\s*(if|elseif|else|endif)\b')
# A Swift package's Tests/ tree holds its test targets and the support targets only they link
# (tests/test_nightly_build_state.py checks every Package.swift for that). The Release build of the
# app scheme compiles none of them, so an import or a structure line there leaves the kept
# DerivedData valid: run 41570134320 compiled clean for 562 s on an import change in
# Packages/Shared/CmuxMessagesLab/Tests/MessagesLabHomeTests/HomeAgentMessageAvatarTests.swift.
PACKAGE_TESTS = re.compile(r'^Packages/[^/]+/[^/]+/Tests/')
PACKAGE_TESTS_GLOB = ':(exclude,glob)Packages/*/*/Tests/**'


def outside_app_build(name: str) -> bool:
    return name.startswith(OUTSIDE_APP_BUILD) or PACKAGE_TESTS.match(name) is not None
NOTICES_CACHE = 'notices-crates'
NOTICES_CACHE_MAX_BYTES = 8 << 30
NOTICES_CACHE_KEPT = ('registry', 'git', 'origin-tags')


def owned(runner: str) -> bool:
    # A Glaeda mini runner (<member>-glaeda[-K]) or the dedicated nightly-next
    # builder (the nightly-next builder mini, plans/cmux-next/nightly-builder-DESIGN.md),
    # whose admission hook runs only this build. Without it the dedicated
    # builder compiled every head cold (425 cache misses, xcodebuild 505 s
    # against 254 s on the signer Mac, run 39396919366).
    if re.fullmatch(r'[a-zA-Z0-9._-]+-(?:glaeda(?:-[0-9]+)?|nightly-next)', runner) is not None:
        return True
    return (
        os.environ.get('RUNNER_ENVIRONMENT', '').strip() == 'self-hosted'
        and bool(runner)
        and os.environ.get('RUNNER_NAME', '') == runner
        and not runner.lower().startswith(('blacksmith-', 'github actions'))
    )


def nightly_only(runner: str) -> bool:
    """A runner of the dedicated nightly-only Macs (<member>-[glaeda-]nightly-only[-xl]-K)."""
    return re.fullmatch(r'[a-zA-Z0-9._-]+-(?:glaeda-)?nightly-only-(?:xl-)?[0-9]+', runner) is not None


def dedicated(runner: str) -> bool:
    """The dedicated nightly-next builder's runner (its hand-made or glaeda-managed name), or any runner of the
    nightly-only minis. Those took the warm path only through a builder label the picker offered after reading
    the runners, and that read failed (HTTP 403, the routing App's spent budget) in four of six nightly-next runs
    (41586556429, 41570134320, ...): each restored the compilation cache and Swift packages from R2 (280-320 s)
    and compiled cold. Every nightly-only slot now builds in the Mac's one host build root
    (app-host-build-root.sh, under a never-waited lock), so a mini still holds one kept DerivedData, whichever
    slot builds; a slot keeps its own only after a build that overlapped another on the same Mac, and its next
    host-root build deletes it (finish_host)."""
    return re.fullmatch(r'[a-zA-Z0-9._-]+-nightly-next', runner) is not None or nightly_only(runner)


def keeps_state(runner: str) -> bool:
    return owned(runner) or dedicated(runner)


KEEP_STATE_FLAG = 'CMUX_NIGHTLY_KEEP_STATE'
# nightly-next-one's kept tree, one per Mac: GitHub picks either signing runner of the Mac per run, and a tree per
# runner would build cold twice and then be only as fresh as that runner's last run. One fixed name, never
# <member>-glaeda[-K] (glaeda-disk removes trees of that pattern after 12 h idle).
ONE_JOB_STATE = 'one-job'
# One extra fixed path for an overlapping Release build. Never allocate per run or per runner.
OVERLAP_STATE = 'one-job-overlap'
HOST_ROOT_NAME = 'host'  # one_job_host_root's directory in the one-job tree; never an identity
ONE_JOB_LEASE = 'build.lease'


def flagged() -> bool:
    """nightly-next-one sets CMUX_NIGHTLY_KEEP_STATE=1: it keeps an incremental DerivedData, SourcePackages and
    compilation cache in one tree per Mac, $HOME/Library/Caches/cmux-nightly-next/one-job (0700), whatever the
    runner's name, and builds from one fixed source path in it (one_job_host_root), never the Mac's shared
    host build root. The job holds glaeda's exclusive
    whole-Mac claim, so one runs at a time; its lease (take_lease) makes a second one wait, bounded, all the same."""
    return os.environ.get(KEEP_STATE_FLAG) == '1'


NEXT_STATE_TRACKS = ('nightly-next', 'rc')


def state_key(runner: str) -> str:
    return ONE_JOB_STATE if flagged() else runner


def track_state_key(runner: str, track: str = 'nightly-next') -> str:
    """Keep RC DerivedData separate from nightly-next (different ARCHS/defines/icon) while sharing notices crates."""
    base = state_key(runner)
    return f'rc-{base}' if track == 'rc' else base


def runner_state_roots(home: Path, runner: str) -> tuple[Path, ...]:
    keys = [track_state_key(runner, t) for t in NEXT_STATE_TRACKS]
    if flagged() and os.environ.get('GITHUB_JOB') == 'nightly-next-build':
        keys.append(OVERLAP_STATE)
    return tuple((home / STATE_ROOT / key).resolve() for key in keys)


def one_job_host_root(home: Path) -> Path:
    """nightly-next-one's build root: src (the checkout cloned whole), DerivedData and SourcePackages at one path
    on the Mac, inside its 0700 tree, never the Mac's shared /Users/Shared root."""
    return home / STATE_ROOT / ONE_JOB_STATE / HOST_ROOT_NAME


def _proc_ppid_and_argv0(pid: int) -> tuple[int, str] | None:
    """Read (ppid, argv0) from /proc on Linux without forking ps; None if unavailable."""
    try:
        with open(f"/proc/{pid}/stat", "rb") as handle:
            stat_bytes = handle.read()
        rparen = stat_bytes.rfind(b")")
        if rparen == -1:
            return None
        rest = stat_bytes[rparen + 2:].split(None, 3)
        if len(rest) < 2 or not rest[1].isdigit():
            return None
        ppid = int(rest[1])
        with open(f"/proc/{pid}/cmdline", "rb") as handle:
            cmd = handle.read()
        argv0 = cmd.split(b"\0", 1)[0].decode("utf-8", "replace").strip() if cmd else ""
        return ppid, argv0
    except OSError:
        return None


def worker_pid() -> int:
    """This job's Runner.Worker: the nearest ancestor of this process by that name, 0 when there is none."""
    pid = os.getpid()
    if os.path.isdir("/proc"):
        for _ in range(64):
            info = _proc_ppid_and_argv0(pid)
            if info is None:
                break
            ppid, argv0 = info
            if os.path.basename(argv0) == 'Runner.Worker':
                return pid
            if ppid <= 1:
                return 0
            pid = ppid
        return 0
    # macOS / non-procfs: fetch the process table in a single ps call instead of up to 64 forks.
    try:
        out = run_bounded(['ps', '-axo', 'pid=,ppid=,command='], capture_output=True, text=True,
                          timeout=10, check=False).stdout
    except (OSError, subprocess.TimeoutExpired):
        return 0
    table: dict[int, tuple[int, str]] = {}
    for line in out.splitlines():
        parts = line.split(None, 2)
        if len(parts) < 3 or not parts[0].isdigit() or not parts[1].isdigit():
            continue
        table[int(parts[0])] = (int(parts[1]), parts[2].split(' ', 1)[0].strip())
    for _ in range(64):
        entry = table.get(pid)
        if entry is None:
            return 0
        ppid, argv0 = entry
        if os.path.basename(argv0) == 'Runner.Worker':
            return pid
        if ppid <= 1:
            return 0
        pid = ppid
    return 0


def live_worker(pid: int) -> bool:
    if pid <= 1:
        return False
    if os.path.isdir("/proc"):
        try:
            with open(f"/proc/{pid}/cmdline", "rb") as handle:
                cmd = handle.read()
        except FileNotFoundError:
            return False
        except OSError:
            return True  # cannot tell: treat the holder as live
        argv0 = cmd.split(b"\0", 1)[0].decode("utf-8", "replace").strip() if cmd else ""
        return os.path.basename(argv0) == 'Runner.Worker'
    try:
        command = run_bounded(['ps', '-o', 'command=', '-p', str(pid)], capture_output=True, text=True,
                              timeout=10, check=False).stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        return True  # cannot tell: treat the holder as live
    return os.path.basename(command.split(' ', 1)[0]) == 'Runner.Worker'


# Each job that takes the one-job tree, and its timeout-minutes in .github/workflows/nightly.yml: GitHub ends
# the holder by then, so a second job waits for the tree no longer than that (tests read the workflow).
LEASE_BOUND_MINUTES = {'nightly-next-prebuild': 45, 'nightly-next-build': 60, 'nightly-next-one': 360}
LEASE_BOUND_DEFAULT_MINUTES = 360
# The waiter keeps this much of its own bound for its build.
LEASE_WAIT_HEADROOM_SECONDS = 15 * 60
# The longest a job waits for the kept tree, whatever the holder's bound: past it a cold build in its own workspace
# is faster than more waiting. Run 48757528629's nightly-next-build (2026-12-11) waited 2138 s at "Start
# Release DerivedData empty" behind earlier runs' holders (its bound was the 6 h default), then built from empty
# DerivedData in 394 s; the run showed no step moving for 35 min.
# Run 49166767440 (2026-12-13) waited 568 s on a nightly builder for a ~90 s warm delta (~394 s cold vs ~304 s warm); cap at 120 s.
LEASE_WAIT_MAX_SECONDS = 2 * 60
LEASE_POLL_SECONDS = 10


def lease_bound_seconds(job: str) -> int:
    return 60 * LEASE_BOUND_MINUTES.get(job, LEASE_BOUND_DEFAULT_MINUTES)


def yield_tree(why: str) -> bool:
    """take_lease's answer when it may not have the tree: this job builds from empty DerivedData in its own
    workspace and leaves the kept tree and its lease alone. A held tree costs a cold build, never a red run."""
    print(f'::warning title=nightly build state::{why}; this job builds from empty DerivedData in its own workspace '
          '(nightly-next-one never shares its kept tree)', flush=True)
    return False


def take_lease(state: Path, *, try_only: bool = False) -> bool:
    """Hold the one-job tree for this job, under an flock of the lease file, so the tree is never shared
    concurrently; release_lease ends it. While another live job (its Runner.Worker still runs) holds it, wait
    for it, up to the holder's own bound (the deadline its lease records: its start plus its job's
    timeout-minutes) and never past this job's own bound less LEASE_WAIT_HEADROOM_SECONDS. A holder alive past
    its deadline is hung, and a holder whose lease records no deadline (written before deadlines were) has no
    bound to wait for: both are refused at once. Refused, or still held when the wait ends: False (yield_tree),
    and the caller builds cold in its own workspace; True once this job holds the tree. Why: run 48282852235's nightly-next-prebuild failed at once on
    run 48277063102's live prebuild, which ended 3 min later, and the fixed 900 s wait before this gave up on a
    prebuild with up to 45 min left (2026-12-09)."""
    import fcntl
    job = os.environ.get('GITHUB_JOB', '')
    started = time.time()
    me = {'tracking': os.environ.get('RUNNER_TRACKING_ID', ''), 'run': os.environ.get('GITHUB_RUN_ID', ''),
          'worker': worker_pid(), 'job': job, 'deadline': int(started + lease_bound_seconds(job))}
    own_end = started + min(LEASE_WAIT_MAX_SECONDS, max(0, lease_bound_seconds(job) - LEASE_WAIT_HEADROOM_SECONDS))
    announced = False
    while True:
        holder: dict = {}
        with open(state / ONE_JOB_LEASE, 'a+', encoding='utf-8') as lease:
            try:
                fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                if try_only:
                    return False
                busy = f'{state} is being taken by another job right now'
            else:
                lease.seek(0)
                try:
                    holder = json.loads(lease.read() or '{}')
                except ValueError:
                    holder = {}
                if not isinstance(holder, dict):
                    holder = {}
                if not (holder and holder.get('tracking') != me['tracking']
                        and live_worker(int(holder.get('worker') or 0))):
                    if holder and holder.get('tracking') != me['tracking']:
                        print(f'Taking {state} from run {holder.get("run")}, whose job has ended')
                    lease.seek(0)
                    lease.truncate()
                    lease.write(json.dumps(me, sort_keys=True))
                    return True
                busy = f'{state} is held by run {holder.get("run")} (Runner.Worker {holder.get("worker")})'
                if try_only:
                    return False
                if not isinstance(holder.get('deadline'), int):
                    return yield_tree(f'{busy}, whose lease records no bound')
        now = time.time()
        deadline = holder.get('deadline')
        if deadline is not None and now >= deadline:
            return yield_tree(f'{busy}, alive past its own bound '
                              f'({time.strftime("%H:%M:%SZ", time.gmtime(deadline))})')
        end = min(deadline, own_end) if deadline is not None else own_end
        if now >= end:
            return yield_tree(f'{busy} after waiting {int(now - started)} s')
        if not announced:
            print(f'{busy}; waiting for it until {time.strftime("%H:%M:%SZ", time.gmtime(end))}', flush=True)
            announced = True
        time.sleep(min(LEASE_POLL_SECONDS, max(1, end - now)))


def take_build_tree(primary: Path) -> Path | None:
    # Run 48991694531 waited 600 s for a live builder, then compiled from scratch anyway.
    # Prefer the shared warm path. Only the split build can overlap on these runners.
    if primary.name == ONE_JOB_STATE and os.environ.get('GITHUB_JOB') == 'nightly-next-build':
        if take_lease(primary, try_only=True):
            return primary
        other = primary.parent / OVERLAP_STATE
        try:
            # Reserve a second build's headroom before growing another cache on the data volume: the usual floor,
            # plus the size of the tree a first overlap build writes (OVERLAP_TREE_GIB).
            minimum = HOST_DISK_MIN_FREE_GIB + (0 if (other / HOST_ROOT_NAME / 'DerivedData').is_dir() else OVERLAP_TREE_GIB)
            if disk_free_gib(primary) >= minimum and not other.is_symlink():
                other.mkdir(mode=0o700, exist_ok=True)
                other.chmod(0o700)
                if take_lease(other, try_only=True):
                    print(f'NEXT Release build: {primary} busy, acquired {other} without waiting', flush=True)
                    return other
        except OSError as error:
            print(f'NEXT Release build: second tree unavailable ({error})', flush=True)
    # Both busy, low on disk, or running the original single-job path.
    return primary if take_lease(primary) else None


def release_lease(home: Path) -> bool:
    state = ONE_JOB_STATE
    if (os.environ.get('GITHUB_JOB') == 'nightly-next-build'
            and os.environ.get('CMUX_NIGHTLY_HOST_ROOT') == str(home / STATE_ROOT / OVERLAP_STATE / HOST_ROOT_NAME)):
        state = OVERLAP_STATE
    import fcntl
    path = home / STATE_ROOT / state / ONE_JOB_LEASE
    if not path.is_file():
        return False
    with open(path, 'r+', encoding='utf-8') as lease:
        fcntl.flock(lease, fcntl.LOCK_EX)
        try:
            holder = json.loads(lease.read() or '{}')
        except ValueError:
            holder = {}
        if holder.get('tracking') != os.environ.get('RUNNER_TRACKING_ID', ''):
            return False
        lease.seek(0)
        lease.truncate()
    return True


def release_if_detached(workspace: Path, home: Path) -> bool:
    """Release the one-job (or one-job-overlap) lease once build-universal is no longer a symlink into the
    kept tree (finish_host already cloned Products into the workspace). Fallback symlink builds keep the
    lease until prebuild-pack finishes or the job exits."""
    if not flagged():
        return False
    if (workspace / 'build-universal').is_symlink():
        return False
    return release_lease(home)


def git(workspace: Path, *args: str) -> str:
    return subprocess.run(['git', '-C', str(workspace), *args], check=True, capture_output=True, text=True).stdout


def build_step(workspace: Path) -> str:
    """The Release build step's text in the workflow at HEAD, or the whole workflow when the step
    cannot be found (so a renamed step is a clean build, never a missed change)."""
    text = git(workspace, 'show', f'HEAD:{BUILD_WORKFLOW}')
    start = text.find(BUILD_STEP)
    if start < 0 or text.find(BUILD_STEP, start + 1) >= 0:
        return text
    end = text.find('\n      - name: ', start + len(BUILD_STEP))
    return text[start:] if end < 0 else text[start:end]


def input_key(workspace: Path, toolchain: str, env: Mapping[str, str] | None = None) -> str:
    """The toolchain, the build's settings (build_step and BUILD_SETTINGS) and every lockfile,
    toolchain pin and submodule commit at HEAD."""
    env = os.environ if env is None else env
    settings = [f'{name}={env.get(name, "")}' for name in BUILD_SETTINGS]
    if not hasattr(git, 'call_args_list') and not hasattr(build_step, 'call_args_list'):
        with ThreadPoolExecutor(max_workers=2) as pool:
            f_step = pool.submit(build_step, workspace)
            f_tree = pool.submit(git, workspace, 'ls-tree', '-r', 'HEAD')
            step_text, tree_text = f_step.result(), f_tree.result()
    else:
        step_text = build_step(workspace)
        tree_text = git(workspace, 'ls-tree', '-r', 'HEAD')
    pins = [hashlib.sha256(step_text.encode()).hexdigest(), *settings]
    for line in tree_text.splitlines():
        meta, _, path = line.partition('\t')
        mode, kind, obj = meta.split()
        if kind == 'commit' or KEY_PATHS.search(path):
            pins.append(f'{mode} {obj} {path}')
    return hashlib.sha256('\n'.join([toolchain, *sorted(pins)]).encode()).hexdigest()


def structure_changed(workspace: Path, since: str) -> str | None:
    """The first module- or link-shaping file changed between `since` and HEAD, '' if none,
    or None when `since` cannot be compared."""
    if not re.fullmatch(r'[0-9a-f]{40}', since or ''):
        return None
    try:
        names = git(workspace, 'diff', '--name-only', '--no-renames', since, 'HEAD').splitlines()
    except subprocess.CalledProcessError:
        return None
    changed = next((name for name in names
                    if STRUCTURE_PATHS.search(name) and not outside_app_build(name)), '')
    if changed:
        return changed
    try:
        diff = git(workspace, 'diff', '-U0', '--no-renames', since, 'HEAD', '--', *IMPORT_SOURCES,
                   *(f':(exclude){tree}' for tree in IMPORT_OUTSIDE_APP_BUILD), PACKAGE_TESTS_GLOB)
    except subprocess.CalledProcessError:
        return None
    current = ''
    previous = ''
    units: dict[str, str] = {}
    conditionals: dict[str, str] = {}
    for line in diff.splitlines():
        if line.startswith('--- '):
            previous = line[6:] if line.startswith('--- a/') else ''
            continue
        if line.startswith('+++ '):
            current = line[6:] if line.startswith('+++ b/') else ''
            continue
        if not IMPORT_LINE.search(line):
            continue
        # A Swift target file, at either side (a deleted file has no +++ b/ name, an added one no --- a/ name).
        name = current or previous
        unit = SWIFT_TARGET_UNIT.match(name)
        if unit is None or (previous and current and SWIFT_TARGET_UNIT.match(previous) is None):
            return f'an import or a conditional-compilation line in {name or "a source file"}'
        units.setdefault(unit['unit'], name)
        if CONDITIONAL_LINE.search(line):
            conditionals.setdefault(name, unit['unit'])
    if conditionals:
        if (not hasattr(conditional_import, 'call_args_list')
                and not hasattr(git, 'call_args_list')):
            specs = [f'{rev}:{name}' for name in conditionals for rev in (since, 'HEAD')]
            proc = subprocess.run(
                ['git', '-C', str(workspace), 'cat-file', '--batch'],
                input=(''.join(f'{s}\n' for s in specs)).encode('utf-8'),
                capture_output=True, check=False,
            )
            if proc.returncode == 0:
                data, at, blobs = proc.stdout, 0, {}
                for spec in specs:
                    end = data.find(b'\n', at)
                    if end < 0:
                        blobs[spec] = None
                        continue
                    hdr = data[at:end].split()
                    at = end + 1
                    if len(hdr) == 3 and hdr[1] == b'blob':
                        sz = int(hdr[2])
                        blobs[spec] = data[at:at + sz].decode('utf-8', 'replace')
                        at += sz + 1
                    else:
                        blobs[spec] = None
                for name in conditionals:
                    for rev in (since, 'HEAD'):
                        text = blobs.get(f'{rev}:{name}')
                        if text is not None and _text_has_conditional_import(text):
                            return f'a conditional-compilation line around an import in {name}'
            else:
                for name in conditionals:
                    if any(conditional_import(workspace, rev, name) for rev in (since, 'HEAD')):
                        return f'a conditional-compilation line around an import in {name}'
        else:
            for name in conditionals:
                if any(conditional_import(workspace, rev, name) for rev in (since, 'HEAD')):
                    return f'a conditional-compilation line around an import in {name}'
    if units:
        if not hasattr(unit_import_set, 'call_args_list') and not hasattr(git, 'call_args_list'):
            pairs = [(unit, rev) for unit in units for rev in (since, 'HEAD')]
            with ThreadPoolExecutor(max_workers=min(6, len(pairs))) as pool:
                vals = list(pool.map(lambda p: unit_import_set(workspace, p[1], p[0]), pairs))
            by_pair = dict(zip(pairs, vals))
            for unit, name in units.items():
                if by_pair[(unit, since)] != by_pair[(unit, 'HEAD')]:
                    return f'the import set of {unit} ({name})'
        else:
            for unit, name in units.items():
                if unit_import_set(workspace, since, unit) != unit_import_set(workspace, 'HEAD', unit):
                    return f'the import set of {unit} ({name})'
    return ''


def _text_has_conditional_import(text: str) -> bool:
    depth = 0
    for line in text.splitlines():
        if CONDITIONAL_OPEN.match(line):
            depth += 1
        elif CONDITIONAL_CLOSE.match(line):
            depth = max(depth - 1, 0)
        elif depth and SWIFT_IMPORT.match(line):
            return True
    return False


def unit_import_set(workspace: Path, rev: str, unit: str) -> frozenset[str]:
    """The distinct import statements of the Swift files under UNIT at REV, each with its spacing and
    trailing comment dropped (a statement that differs in any other way counts as a change)."""
    try:
        out = git(workspace, 'grep', '-h', '-I', '--no-color', '-F', '-e', 'import', rev, '--',
                  f':(glob){unit}/**/*.swift')
    except subprocess.CalledProcessError as error:
        if error.returncode == 1:  # no match (or no such directory at REV): an empty set
            return frozenset()
        raise
    found = set()
    for line in out.splitlines():
        if SWIFT_IMPORT.match(line):
            found.add(' '.join(line.split('//', 1)[0].rstrip(' ;\t').split()))
    return frozenset(found)


def conditional_import(workspace: Path, rev: str, name: str) -> bool:
    """Whether NAME at REV has an import statement inside an #if block (a missing file has none)."""
    try:
        text = git(workspace, 'show', f'{rev}:{name}')
    except subprocess.CalledProcessError:
        return False
    return _text_has_conditional_import(text)


def checkpoint_complete(state: dict) -> bool:
    """Whether the kept state has every field, each of its type: key and sha strings, built a bool and
    since_clean a non-negative count. Anything else is a clean build."""
    count = state.get('since_clean')
    return (isinstance(state.get('key'), str) and isinstance(state.get('sha'), str)
            and isinstance(state.get('built'), bool)
            and isinstance(count, int) and not isinstance(count, bool) and count >= 0)


def since_clean(state: dict) -> int:
    """The state's count of incremental builds since a clean one (0 when it is not a complete checkpoint)."""
    return state['since_clean'] if checkpoint_complete(state) else 0


def read_state(state_file: Path) -> dict:
    """The kept build state, or {} when it is missing, unreadable or not a JSON object (a clean build)."""
    try:
        state = json.loads(state_file.read_text())
    except (OSError, ValueError):
        return {}
    return state if isinstance(state, dict) else {}


def clean_reason(state: dict, key: str, workspace: Path) -> str:
    """Why this build must start from an empty DerivedData, or ''. What changed never does (module docstring);
    change_note says what Xcode rebuilds in place. To start one by hand, delete the DerivedData."""
    del state, key, workspace
    return ''


def change_note(state: dict, key: str, workspace: Path) -> str:
    """What changed since the kept DerivedData's last build that makes Xcode rebuild more than the edited files, for
    the build's log line; '' when only sources changed. Never a reason to start empty."""
    try:
        if not checkpoint_complete(state):
            return 'no readable record of the last build'
        if state.get('key') != key:
            return 'the toolchain, a build setting, a lockfile or a submodule changed'
        changed = structure_changed(workspace, str(state.get('sha') or ''))
        if changed is None:
            return 'the last built commit cannot be compared'
        return f'{changed} changed' if changed else ''
    except (OSError, ValueError, subprocess.CalledProcessError):
        return ''


BUILD_LOG = 'builds.jsonl'


def log_build(state_dir: Path, mode: str, why: str, sha: str, note: str = '') -> None:
    """One JSON line per build in STATE_ROOT/builds.jsonl and in the shared nightly log directory when there is one, for
    the clean-build detector. Best effort: a write that fails never fails the build."""
    line = json.dumps({'at': int(time.time()), 'mode': mode, 'why': why, 'note': note, 'sha': sha,
                       'host': os.uname().nodename}, sort_keys=True) + '\n'
    targets = [state_dir / BUILD_LOG]
    shared = os.environ.get('CMUX_NIGHTLY_BUILD_LOG_DIR', '')
    if shared:
        targets.append(Path(shared) / BUILD_LOG)
    for target in targets:
        try:
            with open(target, 'a', encoding='utf-8') as stream:
                stream.write(line)
        except OSError:
            pass
    if mode == 'clean':
        print(f'::warning title=NEXT clean build::{why}; the clean-build detector counts each one (target 0 a day)')


def adopt_derived_data(derived_data: Path, others: list[Path]) -> bool:
    """Move the newest other identity's DerivedData (an older toolchain's or path's) into DERIVED_DATA, which does not
    exist; Xcode rebuilds in place whatever the new toolchain or path needs. True when one was adopted."""
    kept = [other for other in others if other.is_dir() and not other.is_symlink()]
    if derived_data.exists() or not kept:
        return False
    newest = max(kept, key=lambda path: path.stat().st_mtime)
    derived_data.parent.mkdir(parents=True, exist_ok=True)
    newest.rename(derived_data)
    return True


def identity_derived_data(runner_state: Path, pattern: str = 'DerivedData') -> list[Path]:
    """The per-identity DerivedData kept under RUNNER_STATE (RUNNER_STATE/IDENTITY/DerivedData*), never the
    one-job host build root's (RUNNER_STATE/host/DerivedData, one_job_host_root): that one is the Release build's own,
    and adopting or removing it as another identity's started every host-root build from empty (the one-Mac builder, 2026-12-10:
    runs 48480828348 and 48480828356 logged "adopted the DerivedData of another toolchain or path", then the host
    root "clean DerivedData (no earlier build on this builder)")."""
    return [path for path in sorted(runner_state.glob(f'*/{pattern}')) if path.parent.name != HOST_ROOT_NAME]


def prepare_incremental(workspace: Path, runner_state: Path, identity: str, key: str) -> tuple[str, str]:
    """Link build-universal to the kept DerivedData; returns (mode, reason)."""
    kept = runner_state / identity
    state_file = kept / INCREMENTAL_STATE
    state = read_state(state_file)
    reason = clean_reason(state, key, workspace)
    note = change_note(state, key, workspace)
    derived_data = kept / 'DerivedData'
    others = [retained for retained in identity_derived_data(runner_state) if retained.parent != kept]
    adopted = not reason and adopt_derived_data(derived_data, others)
    # Another identity's DerivedData is never linked back: the newest one was adopted above, the rest go.
    for retained in identity_derived_data(runner_state, 'DerivedData*'):
        if retained.parent != kept:
            remove(retained)
    if reason:
        remove(derived_data)
    elif not derived_data.is_dir():
        reason = 'no earlier build on this builder'
    else:
        # Steps after the build add to and remove from the app bundle in Products (the OptChat
        # Chief, the notices, the Iroh stub). The bundle is rebuilt each time (link, copy, sign:
        # no compile), so nothing a step or an earlier tip put in it can ship again.
        for bundle in sorted((derived_data / 'Build' / 'Products').glob('*/*.app')):
            remove(bundle)
    derived_data.mkdir(parents=True, exist_ok=True)
    head = git(workspace, 'rev-parse', 'HEAD').strip()
    state = {'key': key, 'sha': head, 'built': False,
             'since_clean': 0 if reason else since_clean(state) + 1}
    kept.mkdir(parents=True, exist_ok=True)
    temporary = state_file.with_suffix('.tmp')
    temporary.write_text(json.dumps(state, sort_keys=True))
    temporary.replace(state_file)
    link(workspace / 'build-universal', derived_data)
    if adopted:
        note = f'adopted the DerivedData of another toolchain or path{"; " + note if note else ""}'
    mode, why = ('clean', reason) if reason else ('incremental', f'{state["since_clean"]} since the last clean build'
                                                              + (f'; {note}: Xcode rebuilds what it reaches' if note else ''))
    if not flagged():
        # nightly-next-one's Release build always takes the one-job host build root (prepare-host logs that build);
        # this per-runner tree is only its fallback, so it is no build of its own to count.
        log_build(runner_state, mode, why, head, note)
    return mode, why


def mark_built(workspace: Path, home: Path, runner: str) -> bool:
    """Record that the build prepared on this workspace finished, so the next one may build on it (the workflow
    step runs only when prepare chose a mode)."""
    derived = workspace / 'build-universal'
    if not (dedicated(runner) or flagged()) or not derived.is_symlink():
        return False
    state_file = derived.resolve().parent / INCREMENTAL_STATE
    if not any(root in state_file.parents for root in runner_state_roots(home, runner)):
        return False
    state = read_state(state_file)
    if not checkpoint_complete(state):
        return False
    state['built'] = True
    temporary = state_file.with_suffix('.tmp')
    # Best effort: a write that fails leaves the checkpoint unfinished, so the next build is clean.
    try:
        temporary.write_text(json.dumps(state, sort_keys=True))
        temporary.replace(state_file)
    except OSError as error:
        print(f'::warning title=nightly build state::could not mark the build finished ({error}); '
              'the next build starts clean')
        return False
    return True


def remove(path: Path) -> None:
    """Delete a file, link or tree; a leftover writer cannot refill it after the rename."""
    if not (path.exists() or path.is_symlink()):
        return
    if path.is_symlink() or path.is_file():
        path.unlink()
        return
    stale = path.with_name(f'{path.name}.stale.{os.getpid()}.{time.time_ns()}')
    path.rename(stale)
    shutil.rmtree(stale, ignore_errors=True)


def link(path: Path, target: Path) -> None:
    target.mkdir(parents=True, exist_ok=True)
    if path.is_symlink() and path.resolve() == target.resolve():
        return
    remove(path)
    path.symlink_to(target, target_is_directory=True)


def tree_bytes(path: Path, *, limit: int | None = None) -> int:
    total = 0
    subdirs: list[str] = []
    try:
        with os.scandir(os.fspath(path)) as it:
            for entry in it:
                try:
                    if entry.is_dir(follow_symlinks=False):
                        subdirs.append(entry.path)
                    else:
                        total += entry.stat(follow_symlinks=False).st_size
                        if limit is not None and total > limit:
                            return total
                except OSError:
                    pass
    except OSError:
        return 0
    if not subdirs:
        return total
    stop = threading.Event()

    def scan_subtree(root_dir: str) -> int:
        sub_total = 0
        stack = [root_dir]
        while stack and not stop.is_set():
            current = stack.pop()
            try:
                with os.scandir(current) as it:
                    for entry in it:
                        if stop.is_set():
                            return sub_total
                        try:
                            if entry.is_dir(follow_symlinks=False):
                                stack.append(entry.path)
                            else:
                                sub_total += entry.stat(follow_symlinks=False).st_size
                                if limit is not None and total + sub_total > limit:
                                    stop.set()
                                    return sub_total
                        except OSError:
                            pass
            except OSError:
                pass
        return sub_total

    if len(subdirs) > 1:
        with ThreadPoolExecutor(max_workers=min(8, os.cpu_count() or 4, len(subdirs))) as pool:
            for sub in pool.map(scan_subtree, subdirs):
                total += sub
                if limit is not None and total > limit:
                    stop.set()
    else:
        total += scan_subtree(subdirs[0])
    return total


def notices_cache(home: Path, runner: str, *, overlap: bool = False) -> Path:
    """The kept notices crate sources, emptied once they pass the size bound."""
    cache = home / STATE_ROOT / (OVERLAP_STATE if overlap else state_key(runner)) / NOTICES_CACHE
    if cache.is_dir() and tree_bytes(cache, limit=NOTICES_CACHE_MAX_BYTES) > NOTICES_CACHE_MAX_BYTES:
        remove(cache)
    # Keep only the crate sources fetch_crates.py writes (registry/ and git/),
    # which the notices read as text, and origin-tags/, the stamps
    # lib/origin-net.sh's origin_tag writes once origin answered that a source
    # tag (cmux-rbh-src-*, cmux-tui-src-*, cmux-notices-src-*) exists. Those tags
    # never move, and each stamp is one line the notices compare, never run.
    # Emptied here, every nightly asked github.com again with `git ls-remote`,
    # and with GitHub down the notices step failed the run (RFD 0265 game-day
    # drill, 2026-12-16: that call was the warm build's one GitHub dependency).
    # The cmux-tui checkouts are where generate-third-party-notices.sh runs
    # cargo, so each job checks them out again: a file another job planted
    # there (a .cargo/config.toml) never runs in this one.
    if cache.is_dir():
        for entry in sorted(cache.iterdir()):
            if entry.name not in NOTICES_CACHE_KEPT or not entry.is_dir() or entry.is_symlink():
                remove(entry)
        stamps = cache / 'origin-tags'
        if stamps.is_dir():
            for stamp in sorted(stamps.iterdir()):
                if not stamp.is_file() or stamp.is_symlink():
                    remove(stamp)
    # Directories an interrupted fetch left; fetch_crates.py starts them again.
    for pattern in ('registry/src/*/*.partial', 'git/checkouts/*/*.partial'):
        for partial in sorted(cache.glob(pattern)):
            remove(partial)
    cache.mkdir(parents=True, exist_ok=True)
    return cache


def prepare(workspace: Path, home: Path, runner: str, track: str, toolchain: str) -> Path | None:
    if not (keeps_state(runner) or flagged()) or track not in NEXT_STATE_TRACKS:
        return None
    runner_state = home / STATE_ROOT / track_state_key(runner, track)
    if flagged():
        runner_state.mkdir(parents=True, exist_ok=True)
        for private in (home / STATE_ROOT, runner_state):
            private.chmod(0o700)
        runner_state = take_build_tree(runner_state)
        if runner_state is None:
            # Refused or held past the wait: no kept state, no host build root. main writes no
            # CMUX_NIGHTLY_HOST_BUILD_ROOT, so the Release build uses the empty build-universal
            # app-start-release-derived-data-empty.sh made; mark-built, release and finish-host find nothing of
            # this job's to record.
            return None
    derived = workspace / 'build-universal'
    remove(derived)
    # One identity per source path: a newer toolchain builds on the same DerivedData (Xcode rebuilds in place).
    identity = hashlib.sha256(f'{workspace.resolve()}'.encode()).hexdigest()[:32]
    incremental = None
    if dedicated(runner) or flagged():
        try:
            incremental = prepare_incremental(workspace, runner_state, identity, input_key(workspace, toolchain))
        except (OSError, ValueError, subprocess.CalledProcessError) as error:
            print(f'::warning title=NEXT Release build::kept DerivedData unusable ({error}); building from empty')
            remove(runner_state / identity / INCREMENTAL_STATE)
            remove(derived)
    if incremental:
        mode, why = incremental
        if flagged():
            # Not the Release build's DerivedData: the build takes the one-job host build root, whose
            # `NEXT Release build:` line (prepare-host) follows. Run 48480828372 printed this tree's first use as
            # "NEXT Release build: clean DerivedData (no earlier build on this builder)" beside an incremental host-root build.
            print(f'NEXT fallback DerivedData (used only when the host build root cannot be taken): {mode} ({why}) '
                  f'in {runner_state / identity}')
        else:
            print(f'NEXT Release build: {mode} DerivedData ({why}) in {runner_state / identity}')
            print(f'swift-build: {mode} reason={why}')
        if output := os.environ.get('GITHUB_OUTPUT'):
            with open(output, 'a', encoding='utf-8') as stream:
                stream.write(f'mode={mode}\n')
    else:
        # Every identity of this runner: a toolchain or path change must not leave
        # an older build database behind for a later revision to link back.
        for retained in identity_derived_data(runner_state, 'DerivedData*'):
            remove(retained)
        derived.mkdir()
        print(f'NEXT Release build starts from empty DerivedData; package checkouts and compilation cache: {runner_state / identity}')
    link(workspace / '.spm-cache', runner_state / identity / 'SourcePackages')
    link(derived / 'CompilationCache.noindex', runner_state / identity / 'CompilationCache')
    return runner_state


HOST_STATE = 'host-state.json'


def toolchain_identity() -> str:
    toolchain = os.environ.get('DEVELOPER_DIR', '') + '\n'
    if not hasattr(subprocess.check_output, 'call_args_list'):
        with ThreadPoolExecutor(max_workers=2) as pool:
            f_xcode = pool.submit(subprocess.check_output, ['xcodebuild', '-version'], text=True)
            f_sdk = pool.submit(subprocess.check_output, ['xcrun', '--sdk', 'macosx', '--show-sdk-build-version'],
                                text=True)
            toolchain += f_xcode.result()
            toolchain += f_sdk.result()
    else:
        toolchain += subprocess.check_output(['xcodebuild', '-version'], text=True)
        toolchain += subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-build-version'], text=True)
    return toolchain


SHARED_HOST_CHANNELS = ('nightly-next', 'rc', 'release')
ONE_JOB_HOST_CHANNELS = (ONE_JOB_STATE, OVERLAP_STATE, f'rc-{ONE_JOB_STATE}', f'release-{ONE_JOB_STATE}')
DEFAULT_SHARED_XCODE_ROOT = Path('/Users/Shared/cmux-build-fleet/xcode')


def sibling_host_roots(root: Path) -> list[Path]:
    """Other channel host roots on this Mac (shared xcode/{nightly-next,rc,release} AND
    $HOME/Library/Caches/cmux-nightly-next/{one-job,one-job-overlap,rc-one-job,release-one-job}/host),
    newest mtime first. RC builds in /Users/Shared/.../xcode/rc while nightly-next-build/prebuild/one keep
    warm state in one-job/host, so bridging both tiers lets RC APFS-clonefile-seed from nightly-next."""
    raw: list[Path] = []
    home = Path.home()
    shared_base = Path(os.environ.get('CMUX_NIGHTLY_SHARED_XCODE_ROOT', str(DEFAULT_SHARED_XCODE_ROOT)))
    if root.name in SHARED_HOST_CHANNELS:
        for name in SHARED_HOST_CHANNELS:
            if name != root.name:
                raw.append(root.parent / name)
        for name in ONE_JOB_HOST_CHANNELS:
            raw.append(home / STATE_ROOT / name / HOST_ROOT_NAME)
    elif root.name == HOST_ROOT_NAME and root.parent.name in ONE_JOB_HOST_CHANNELS:
        for name in ONE_JOB_HOST_CHANNELS:
            if name != root.parent.name:
                raw.append(root.parent.parent / name / HOST_ROOT_NAME)
        for name in SHARED_HOST_CHANNELS:
            raw.append(shared_base / name)
    seen: set[Path] = set()
    try:
        seen.add(root.resolve())
    except OSError:
        pass
    scored: list[tuple[float, Path]] = []
    for sib in raw:
        try:
            if not sib.is_dir() or sib.is_symlink():
                continue
            resolved = sib.resolve()
            if resolved in seen:
                continue
            seen.add(resolved)
            scored.append((last_write(sib), sib))
        except OSError:
            pass
    scored.sort(key=lambda item: (-item[0], item[1].name))
    return [sib for _, sib in scored]


def _sibling_lock_handle(sib: Path):
    """Try a non-blocking shared flock on SIB/lock so we never clone a sibling mid-compile while allowing
    concurrent read-only seeding (CompilationCache + SourcePackages) from the same quiescent donor.
    Returns an open file handle (caller must close) when safe to clone, or None when busy."""
    lock_path = sib / 'lock'
    if not lock_path.exists():
        return False  # no lock file: quiescent
    import fcntl
    try:
        fh = open(lock_path, 'r', encoding='utf-8')
    except OSError:
        return None
    try:
        fcntl.flock(fh, fcntl.LOCK_SH | fcntl.LOCK_NB)
    except BlockingIOError:
        fh.close()
        return None
    except OSError:
        fh.close()
        return None
    return fh


def _dir_has_entries(path: Path) -> bool:
    try:
        return path.is_dir() and not path.is_symlink() and any(path.iterdir())
    except OSError:
        return False


def _apfs_clone_tree(source: Path, staging: Path) -> bool:
    try:
        import apfs_clone
        return apfs_clone.clone_directory(source, staging)
    except (ImportError, OSError):
        return False


def seed_packages(packages: Path, workspace: Path) -> None:
    """The host's package checkouts, seeded once from this slot's own or any warm sibling channel host root
    (nightly-next <-> rc <-> release) as a clone so nothing is fetched again, without workspace-state.json."""
    if _dir_has_entries(packages):
        return
    candidates: list[tuple[Path, Path | None]] = [(workspace / '.spm-cache', None)]
    candidates.extend((sib / 'SourcePackages', sib) for sib in sibling_host_roots(packages.parent))
    for slot, sib in candidates:
        if not slot.is_dir():
            continue
        resolved = slot.resolve()
        if not any(resolved.iterdir()):
            continue
        lock_fh = _sibling_lock_handle(sib) if sib is not None else False
        if lock_fh is None:
            continue
        staging = packages.with_name(f'{packages.name}.seed.{os.getpid()}')
        remove(staging)
        try:
            cloned = _apfs_clone_tree(resolved, staging)
            if not cloned:
                shutil.copytree(resolved, staging, symlinks=True)
            # workspace-state.json holds the slot's absolute artifact paths; kept, every slot of the Mac read
            # that one slot's artifacts (run 43304572615). The build's resolve writes this tree's own.
            remove(staging / 'workspace-state.json')
            remove(packages)
            staging.replace(packages)
            return
        except OSError as error:
            print(f'::warning title=nightly host build root::package checkouts not seeded ({error})')
            remove(staging)
        finally:
            if lock_fh:
                lock_fh.close()
    packages.mkdir(parents=True, exist_ok=True)


def seed_compilation_cache(cache: Path, root: Path) -> str:
    """APFS clonefile-seed ROOT's CompilationCache from the freshest quiescent warm sibling channel (0 extra disk blocks)."""
    if _dir_has_entries(cache):
        return ''
    for sib in sibling_host_roots(root):
        donor = sib / 'CompilationCache'
        if not _dir_has_entries(donor):
            continue
        lock_fh = _sibling_lock_handle(sib)
        if lock_fh is None:
            continue
        staging = cache.with_name(f'{cache.name}.seed.{os.getpid()}')
        remove(staging)
        started = time.monotonic()
        try:
            if not _apfs_clone_tree(donor, staging):
                remove(staging)
                return ''
            remove(cache)
            staging.replace(cache)
            donor_label = sib.parent.name if sib.name == HOST_ROOT_NAME else sib.name
            print(f'NEXT host CompilationCache seeded from {donor_label} via APFS clonefile '
                  f'({(time.monotonic() - started) * 1000:.0f} ms)', flush=True)
            return donor_label
        except OSError as error:
            print(f'::warning title=nightly host build root::CompilationCache not seeded ({error})')
            remove(staging)
            return ''
        finally:
            if lock_fh:
                lock_fh.close()
    return ''


def seed_derived_data(derived_data: Path, root: Path) -> str:
    """APFS clonefile-seed a missing ROOT/DerivedData from the freshest quiescent warm sibling channel
    (0 extra disk blocks). Strips prior channel .app bundles, CompilationCache.noindex symlink, and XCBuildData
    so Xcode replans cleanly."""
    if (derived_data / 'Build').is_dir():
        return ''
    for sib in sibling_host_roots(root):
        donor = sib / 'DerivedData'
        if not (donor / 'Build').is_dir() or donor.is_symlink():
            continue
        lock_fh = _sibling_lock_handle(sib)
        if lock_fh is None:
            continue
        staging = derived_data.with_name(f'{derived_data.name}.seed.{os.getpid()}')
        remove(staging)
        started = time.monotonic()
        try:
            if not _apfs_clone_tree(donor, staging):
                remove(staging)
                return ''
            remove(staging / 'CompilationCache.noindex')
            for bundle in sorted((staging / 'Build' / 'Products').glob('*/*.app')):
                remove(bundle)
            for name in BUILD_DATABASE:
                remove(staging / name)
            remove(derived_data)
            staging.replace(derived_data)
            donor_label = sib.parent.name if sib.name == HOST_ROOT_NAME else sib.name
            print(f'NEXT host DerivedData seeded from {donor_label} via APFS clonefile '
                  f'({(time.monotonic() - started) * 1000:.0f} ms)', flush=True)
            return donor_label
        except OSError as error:
            print(f'::warning title=nightly host build root::DerivedData not seeded ({error})')
            remove(staging)
            return ''
        finally:
            if lock_fh:
                lock_fh.close()
    return '' 


# Written by run-xcodebuild-with-diagnostics.sh when the Xcode build service crashed in a build on ROOT.
HOST_CRASH_MARK = 'xcode-service-crashed'
# Above this share of the data volume used AND under HOST_DISK_MIN_FREE_GIB free, a host build drops its CAS after expired products
# (never its DerivedData: a clean build writes it back, module docstring). One signer Mac ran at 95-97% (30 GiB free, 10 GiB eaten per run) while every build crashed,
# 2026-11-27. The share alone is the wrong test on a big shared container: at 90-98% used the builders still had
# 47-93 GiB free, and the prune freed 4-11 GiB a build then wrote back, so it only turned an incremental build into a
# clean one (2x the minutes) without making room. A full disk is the disk-hygiene pass's job, not a reason to rebuild.
HOST_DISK_FULL_PERCENT = 90
# Room for three builds' growth (about 10 GiB each) plus Xcode's own scratch.
HOST_DISK_MIN_FREE_GIB = 40
# OVERLAP_HEADROOM (2026-12-13): what a first overlapping build adds, the size of a host build root (DerivedData
# 18 GiB, src 5.3 GiB, SourcePackages 5.9 GiB on the nightly-next builder). The overlap tree used to need twice
# HOST_DISK_MIN_FREE_GIB (80 GiB) free; the builder had 74 GiB, so the tree was never made and every
# nightly-next-build queued behind the one before it at "Start Release DerivedData empty": 6.5 min in run
# 49117413919 ("one-job is held by run 49116350076") and 5.4 min in run 49118954241, each on NIGHTLY's critical path.
OVERLAP_TREE_GIB = 30


def disk_used_percent(path: Path) -> float:
    override = os.environ.get('CMUX_NIGHTLY_DISK_USED_PERCENT')
    if override:
        return float(override)
    usage = shutil.disk_usage(path)
    return 100.0 * usage.used / usage.total if usage.total else 0.0


def disk_free_gib(path: Path) -> float:
    override = os.environ.get('CMUX_NIGHTLY_DISK_FREE_GIB')
    if override:
        return float(override)
    return shutil.disk_usage(path).free / 2**30


def prune_reason(root: Path) -> str:
    """Why ROOT's compilation cache must go before this build (the data volume is nearly full and has too little room
    left for a build), or ''."""
    used = disk_used_percent(root)
    if used <= HOST_DISK_FULL_PERCENT:
        return ''
    free = disk_free_gib(root)
    if free >= HOST_DISK_MIN_FREE_GIB:
        print(f'NEXT host build root kept: the data volume is {used:.0f}% used but {free:.0f} GiB is free '
              f'(at least {HOST_DISK_MIN_FREE_GIB})', flush=True)
        return ''
    return (f'the data volume is {used:.0f}% used (over {HOST_DISK_FULL_PERCENT}%) with {free:.0f} GiB free '
            f'(under {HOST_DISK_MIN_FREE_GIB})')


# Xcode's build database and build descriptions under DerivedData: what a crashed build service can leave unreadable.
BUILD_DATABASE = ('Build/Intermediates.noindex/XCBuildData',)


# A per-path identity tree (RUNNER_STATE/<32 hex>: CompilationCache, SourcePackages, incremental.json) no build read
# for this long belongs to a source path that no longer builds here: prepare_incremental drops another identity's
# DerivedData but kept its compilation cache and package checkouts for good (the second NIGHTLY publisher, 2026-12-11:
# two retired paths' trees, 12 GiB, idle 19-20 h, while the data volume sat at 17 GiB free and the host root's own
# compilation cache was next in line). Leo, 2026-12-10: "but we should aim for 0 full rebuilds".
IDENTITY_IDLE_HOURS = 12
IDENTITY_NAME = re.compile(r'^[0-9a-f]{32}$')


def last_write(path: Path) -> float:
    """The newest mtime of PATH and its direct entries (a build rewrites incremental.json and the cache folders)."""
    newest = path.lstat().st_mtime
    for entry in path.iterdir():
        try:
            newest = max(newest, entry.lstat().st_mtime)
        except OSError:
            pass
    return newest


def evict_idle_identities(runner_state: Path, keep: set[str], now: float | None = None) -> int:
    """Remove RUNNER_STATE's identity trees idle IDENTITY_IDLE_HOURS (never the host build root, the notices cache, or
    an identity in KEEP); prints one line each and returns the bytes freed. They go before any cache a live build
    reads: the host root's compilation cache and DerivedData are the last thing a full disk costs."""
    now = time.time() if now is None else now
    freed = 0
    if not runner_state.is_dir():
        return 0
    for tree in sorted(runner_state.iterdir()):
        if not IDENTITY_NAME.match(tree.name) or tree.name in keep or tree.is_symlink() or not tree.is_dir():
            continue
        try:
            idle = (now - last_write(tree)) / 3600
        except OSError:
            continue
        if idle < IDENTITY_IDLE_HOURS:
            continue
        size = tree_bytes(tree)
        remove(tree)
        freed += size
        print(f'NEXT build cache evicted: {tree} ({size / 2**30:.1f} GiB): another source path\'s compilation cache and '
              f'package checkouts, no build for {idle:.0f} h (over {IDENTITY_IDLE_HOURS})', flush=True)
    return freed


def prune_host(root: Path, workspace: Path | None = None) -> str:
    """Drop ROOT's CAS (a path this script made) when prune_reason says so; returns the reason, or ''. The DerivedData
    stays: a clean build writes the same DerivedData back, so emptying it makes no room for this build and turns it
    into a clean one; a full disk is the disk-hygiene pass's job. After a crashed Xcode build service only the build
    database goes: the objects, the module caches and the CAS stay, and Xcode replans from them."""
    if (root / HOST_CRASH_MARK).exists():
        for name in BUILD_DATABASE:
            remove(root / 'DerivedData' / name)
        (root / HOST_CRASH_MARK).unlink(missing_ok=True)
        print(f'NEXT host build root: the Xcode build service crashed in the last build; removed only its build '
              f'database ({", ".join(BUILD_DATABASE)}) in {root}', flush=True)
    # Other caches go first, every build: idle identity trees of retired source paths (evict_idle_identities).
    if root.name == HOST_ROOT_NAME:
        keep = {hashlib.sha256(f'{workspace.resolve()}'.encode()).hexdigest()[:32]} if workspace else set()
        evict_idle_identities(root.parent, keep)
    why = prune_reason(root)
    if why:
        reclaim_before_cache_drop(root, lambda: prune_reason(root))
        why = prune_reason(root)
    if not why:
        return ''
    cache = root / 'CompilationCache'
    freed = tree_bytes(cache) if cache.is_dir() and not cache.is_symlink() else 0
    remove(cache)
    print(f'NEXT host build root pruned: {why} after evicting every idle cache this script owns; removed '
          f'CompilationCache ({freed / 2**30:.1f} GiB) in {root}; kept DerivedData (a clean build writes it back)',
          flush=True)
    return why


def report_host_selection(root: Path, clean: str, note: str, after_failure: bool, pruned: bool) -> None:
    """Checks API receipt for the actual host tree. Reasons can contain source paths, so use fixed codes."""
    if os.environ.get('GITHUB_ACTIONS') != 'true':
        return
    tree = {ONE_JOB_STATE: 'primary', OVERLAP_STATE: 'overlap'}.get(root.parent.name, 'shared')
    mode = 'clean' if clean else 'incremental'
    if clean:
        reason = 'no_prior_build' if clean == 'no earlier build on this builder' else 'unknown'
    elif after_failure:
        reason = 'after_failure'
    elif note == 'the toolchain, a build setting, a lockfile or a submodule changed':
        reason = 'inputs_changed'
    elif note in ('no readable record of the last build', 'the last built commit cannot be compared'):
        reason = 'prior_unknown'
    else:
        reason = 'structure_changed' if note else 'kept'
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    import host_headline  # noqa: PLC0415  (same scripts/ci directory; Leo, 2026-12-16: ''load ' is meaningless we cant keep doing load')
    print(f'::notice title=Nightly Release state::v=1 mode={mode} reason={reason} '
          f'cas_pruned={int(pruned)} tree={tree} {host_headline.fields(host_headline.read())} '
          f'cpus={os.cpu_count() or "unknown"}')


def prepare_host(root: Path, workspace: Path, toolchain: str) -> tuple[str, str]:
    """Ready ROOT/DerivedData for the tree cloned into ROOT/src; returns (mode, reason). The caller
    holds ROOT's lock."""
    src = root / 'src'
    state_file = root / HOST_STATE
    state = read_state(state_file)
    key = input_key(src, toolchain)
    pruned = bool(prune_host(root, workspace))
    reason = clean_reason(state, key, src)
    note = '' if reason else change_note(state, key, src)
    derived_data = root / 'DerivedData'
    cleanup_start = time.monotonic()
    bundle_candidates = 0
    seeded_dd_from = ''
    if reason:
        cleanup_mode = 'clean'
        remove(derived_data)
    elif not (derived_data / 'Build').is_dir():
        seeded_dd_from = seed_derived_data(derived_data, root)
        if seeded_dd_from:
            cleanup_mode = f'seeded:{seeded_dd_from}'
            note = f'seeded DerivedData from {seeded_dd_from} via APFS clonefile' + (f'; {note}' if note else '')
        else:
            cleanup_mode = 'missing'
            reason = 'no earlier build on this builder'
    else:
        cleanup_mode = 'incremental'
        for bundle in sorted((derived_data / 'Build' / 'Products').glob('*/*.app')):
            bundle_candidates += 1
            remove(bundle)
    print(f'NEXT host product cleanup: mode={cleanup_mode} bundle_candidates={bundle_candidates} '
          f'elapsed_seconds={time.monotonic() - cleanup_start:.3f}', flush=True)
    derived_data.mkdir(parents=True, exist_ok=True)
    # Without the fleet cache the CAS lives in DerivedData; keep it across clean builds and seed from sibling channel.
    if (not pruned and not _dir_has_entries(root / 'CompilationCache') and not _dir_has_entries(root / 'SourcePackages')
            and not hasattr(seed_compilation_cache, 'call_args_list') and not hasattr(seed_packages, 'call_args_list')):
        with ThreadPoolExecutor(max_workers=2) as pool:
            f_cas = pool.submit(seed_compilation_cache, root / 'CompilationCache', root)
            f_pkg = pool.submit(seed_packages, root / 'SourcePackages', workspace)
            f_cas.result()
            f_pkg.result()
    else:
        if not pruned:
            seed_compilation_cache(root / 'CompilationCache', root)
        seed_packages(root / 'SourcePackages', workspace)
    link(derived_data / 'CompilationCache.noindex', root / 'CompilationCache')
    link(src / '.spm-cache', root / 'SourcePackages')
    remove(src / 'build-universal')
    head = git(src, 'rev-parse', 'HEAD').strip()
    state = {'key': key, 'sha': head, 'built': False, 'since_clean': 0 if reason else since_clean(state) + 1,
             'after_failure': not reason and state.get('built') is not True}
    temporary = state_file.with_suffix('.tmp')
    temporary.write_text(json.dumps(state, sort_keys=True))
    temporary.replace(state_file)
    report_host_selection(root, reason, note, state['after_failure'], pruned)
    if reason:
        log_build(root, 'clean', reason, head)
        return 'clean', reason
    after = ', on a failed build' if state['after_failure'] else ''
    why = f'{state["since_clean"]} since the last clean build{after}' + (f'; {note}: Xcode rebuilds what it reaches' if note else '')
    log_build(root, 'incremental', why, head, note)
    return 'incremental', why


# xcodebuild's status when it ran to its end and the build failed (a compile or link error). Any other
# status (a signal, a timeout's kill, a wrapper's own error) leaves the build unfinished.
XCODEBUILD_FAILED = 65


def fail_host(root: Path, status: int) -> bool:
    """After a build in ROOT that xcodebuild ended with a failure: record it, so the next build may build on
    what it finished (clean_reason). Only XCODEBUILD_FAILED counts; a killed build stays unfinished."""
    state_file = root / HOST_STATE
    state = read_state(state_file)
    if status != XCODEBUILD_FAILED or not checkpoint_complete(state) or state['built'] is True:
        return False
    state['failed'] = True
    temporary = state_file.with_suffix('.tmp')
    try:
        temporary.write_text(json.dumps(state, sort_keys=True))
        temporary.replace(state_file)
    except OSError as error:
        print(f'::warning title=nightly build state::could not record the failed build ({error}); '
              'the next build starts clean')
        return False
    return True


def finish_host(root: Path, workspace: Path, home: Path, runner: str) -> None:
    """After a successful build in ROOT: mark it built, and give the workspace its own clone of the
    products (later steps change the app bundle; the host's next build must not see that). The slot's
    own kept DerivedData is dropped: the host's replaces it, and a later fallback build starts clean."""
    state_file = root / HOST_STATE
    state = read_state(state_file)
    if checkpoint_complete(state):
        state['built'] = True
        temporary = state_file.with_suffix('.tmp')
        temporary.write_text(json.dumps(state, sort_keys=True))
        temporary.replace(state_file)
    cleanup_start = time.monotonic()
    derived = workspace / 'build-universal'
    if derived.is_symlink():
        slot = derived.resolve()
        if any(r in slot.parents for r in runner_state_roots(home, runner)):
            remove(slot.parent / INCREMENTAL_STATE)
            remove(slot)
    remove(derived)
    (derived / 'Build').mkdir(parents=True)
    cleanup_seconds = time.monotonic() - cleanup_start
    source = root / 'DerivedData' / 'Build' / 'Products'
    target = derived / 'Build' / 'Products'
    clone_start = time.monotonic()
    try:
        import apfs_clone
        cloned = apfs_clone.clone_directory(source, target)
    except ImportError:
        cloned = False
    clone_seconds = time.monotonic() - clone_start
    copy_seconds = 0.0
    if not cloned:
        copy_start = time.monotonic()
        shutil.copytree(source, target, symlinks=True)
        copy_seconds = time.monotonic() - copy_start
    print(f'NEXT host product handoff: method={"clone" if cloned else "copy"} '
          f'cleanup_seconds={cleanup_seconds:.3f} clone_attempt_seconds={clone_seconds:.3f} '
          f'fallback_copy_seconds={copy_seconds:.3f}', flush=True)


def main(argv: list[str]) -> int:
    workspace = Path(os.environ.get('GITHUB_WORKSPACE', '.')).resolve()
    if len(argv) == 3 and argv[1] == 'prepare':
        runner = os.environ.get('RUNNER_NAME', '')
        if (keeps_state(runner) or flagged()) and argv[2] in NEXT_STATE_TRACKS:
            if tree := prepare(workspace, Path.home(), runner, argv[2], toolchain_identity()):
                overlap = tree.name == OVERLAP_STATE
                cache = notices_cache(Path.home(), runner, overlap=overlap)
                print(f'NEXT third-party notices read crate sources kept in {cache}')
                github_env = os.environ.get('GITHUB_ENV')
                if github_env:
                    with open(github_env, 'a', encoding='utf-8') as env:
                        env.write(f'CMUX_NEXT_NOTICES_CACHE={cache}\n')
                        if flagged():
                            # The Release build runs from one fixed source path on the Mac, whichever signing
                            # runner (each with its own workspace) took the job: Xcode's DerivedData and
                            # compilation cache record absolute source paths (app-host-build-root.sh).
                            env.write('CMUX_NIGHTLY_HOST_BUILD_ROOT=1\n')
                            root = tree / HOST_ROOT_NAME if overlap else one_job_host_root(Path.home())
                            env.write(f'CMUX_NIGHTLY_HOST_ROOT={root}\n')
                        elif dedicated(runner):
                            # The Release build step may take the host build root (app-host-build-root.sh).
                            env.write('CMUX_NIGHTLY_HOST_BUILD_ROOT=1\n')
        return 0
    if len(argv) == 3 and argv[1] == 'prepare-host':
        mode, why = prepare_host(Path(argv[2]), workspace, toolchain_identity())
        print(f'NEXT Release build: {mode} DerivedData ({why}) in {Path(argv[2]) / "DerivedData"} (host build root)')
        # One fixed-form line per Release build, for counting clean builds from the run logs.
        print(f'swift-build: {mode} reason={why}')
        # This decides the build, not the slot's own prepare line above it in the log.
        if summary := os.environ.get('GITHUB_STEP_SUMMARY'):
            with open(summary, 'a', encoding='utf-8') as stream:
                stream.write(f'### NEXT Release build\n- DerivedData: {mode} ({why}), host build root\n')
        return 0
    if len(argv) == 3 and argv[1] == 'finish-host':
        finish_host(Path(argv[2]), workspace, Path.home(), os.environ.get('RUNNER_NAME', ''))
        return 0
    if len(argv) == 4 and argv[1] == 'fail-host':
        if fail_host(Path(argv[2]), int(argv[3]) if argv[3].isdigit() else -1):
            print('NEXT Release build failed in xcodebuild; the next build may build on what it finished')
        if flagged() and release_lease(Path.home()):
            print('nightly-next-one released its kept tree after build failure')
        return 0
    if len(argv) == 2 and argv[1] == 'mark-built':
        if mark_built(workspace, Path.home(), os.environ.get('RUNNER_NAME', '')):
            print('NEXT Release build finished; the next build on this builder may build on its DerivedData')
        return 0
    if len(argv) == 2 and argv[1] == 'release':
        if release_lease(Path.home()):
            print('nightly-next-one released its kept tree')
        return 0
    if len(argv) == 2 and argv[1] == 'release-after-build':
        if release_if_detached(workspace, Path.home()):
            print('nightly-next-one released its kept tree after build')
        return 0
    print('usage: nightly_build_state.py prepare TRACK | mark-built | release | release-after-build'
          ' | prepare-host ROOT | finish-host ROOT | fail-host ROOT STATUS',
          file=sys.stderr)
    return 2


if __name__ == '__main__':
    sys.exit(main(sys.argv))
