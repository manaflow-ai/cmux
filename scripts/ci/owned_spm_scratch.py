#!/usr/bin/env python3
"""Keep the SwiftPM build directories of CI's Swift jobs on an owned Mac between jobs.

    owned_spm_scratch.py link WORKSPACE [STORE]
    owned_spm_scratch.py lease WORKSPACE [STORE]
    owned_spm_scratch.py evict [STORE]
    owned_spm_scratch.py drop-bundles BUILD
    owned_spm_scratch.py seeded [ROOT KEY]
    owned_spm_scratch.py seed-kept ROOT PREFIX
    owned_spm_scratch.py seed-build ROOT

`seed-build ROOT` (cmux-next-fast-tier-seed.yml on an owned Mac) holds the seed root ROOT for the seed job and
mirrors the checkout ($GITHUB_WORKSPACE) into it, as `lease` does for the fast tier; it prints `root=ROOT`, or
`root=` (empty) when this mini cannot take it now (not provisioned, held by a fast-tier job, or no room).

With CMUX_FAST_TIER_OWNED_SEED=1 (cmux-next.yml's fast tier, unless vars.CI_FAST_TIER_OWNED_SEED is "0"),
`lease` first holds the mini's seed root (seed_lease): the workspace path the R2 base seed is built at,
/Users/runner/_work/cmux/cmux, so the fast tier restores the seed there as Blacksmith does and builds only
what differs from the base. It prints `root=` and `seed=1`; `seeded` then records the warm start.
While another job holds that root it tries the second one, /Users/runner/_work/cmux-2/cmux, seeded at that path
too, on a mini with the disk to keep both (second_seed_fits; vars.CI_FAST_TIER_SECOND_SEED_ROOT "0" turns it off).

swift-package-tests, swift-test and fast-tier run `swift build` for the packages
a change selects. On an owned Mac (a glaeda runner) the workspace is reused, but
actions/checkout cleans it (`git clean -ffdx`), so every job deleted each
package's `.build` and built the package and its dependencies from nothing: 206
to 594 MB per package on one mini on 2026-09-26, 1,430 runner-minutes a day
across the minis. The checkout keeps the modification times of files it did not
change, so a kept `.build` rebuilds only what the change touched.

`link` points each package's `.build` (every Package.swift under Packages/*/*)
at STORE/spm-scratch/<fingerprint>/<package path>, outside
the workspace, where the clean cannot reach. The fingerprint hashes
`xcodebuild -version`, `swift -version`, the workspace path and the vendored
bonsplit commit, so a build against another bonsplit is never reused, and another
Xcode (an upgrade, or a pull request's CMUX_CI_XCODE_APP) or another runner's
workspace never reuses modules another compiler built for another path.

`lease` (fast-tier) shares one build between the mini's runner slots instead.
SwiftPM's build records absolute source paths, so a `.build` built in one
slot's workspace is no warmer than nothing in another's, and with 10 to 13
slots a mini kept one or two of them: about half of fast-tier's jobs started
cold (an LRU replay of the job logs, 2026-10-30). A shared root is a directory
STORE/spm-scratch/<fingerprint of root k> whose `src` is a mirror of the job's
checkout at a path every slot shares. `lease` prefers a free root with a kept
build, holds it exclusively for the job, mirrors the checkout into it, keeping
the time of every file whose content the root already has, so SwiftPM rebuilds
only what differs from the last build there, on any slot; links the root's
packages as `link` does; and prints `root=<src>` to $GITHUB_OUTPUT, where the job
then builds and tests. A new root is made only when every root is busy and the
disk has room for one above the reserve; otherwise the job links its own
workspace as before. A root's sources and builds are one directory, so prune,
`evict` and glaeda-disk's SwiftPM family treat it like any other.

Who writes a kept build: the minis run only this repository's pull requests and
pushes (never a fork's), and a slot's own build was already reused by the next
pull request on that slot, so a root shared by the slots trusts the same
writers. The mirror makes the sources the job's own; what it reuses is objects
SwiftPM judges up to date, as on one slot.

A scratch directory in use is held by a flock on STORE/spm-scratch/<fingerprint>.lock
(shared for `link`, exclusive for a leased root): a small holder process keeps it
until the runner ends the job (the runner kills a job's leftover processes) or the
job's Runner.Worker is gone (a runner that died mid-job), and HOLD_SECONDS at most,
past the longest job that holds one. Before linking, both keep the whole mini's scratch within the free
space above glaeda's reserve (scratch_cap: the manifest's disk.min_free_gib plus
disk.job_growth_gib), dropping the least recently used directories first,
whatever runner or Xcode left them, and skipping any another job holds; a mini
with more free disk keeps more, and glaeda-disk's pressure pass evicts it like
any cache before then. The lock file's time is the directory's last use, and a
directory's size is kept in <fingerprint>.size, measured again only once the
directory was used after it and no job holds it, so a link walks only what changed since.
A directory is dropped by renaming it to .trash-* first, so a half-deleted one
is never reused; the next run sweeps what a killed removal left. `evict` drops
every directory no job holds, for disk tooling and for
owned_build_state.py's `keep` when it runs out of space. Any error leaves the
package to build as before.

`link` also removes the kept resource bundles (<triple>/<config>/*.bundle).
SwiftPM copies a target's resources into its bundle but never deletes one the
current tree no longer has, so a kept bundle carried a String Catalog from
another branch's job into the next job on the same runner, and
compile-string-catalogs.sh then compiled a file that is not in the checkout
(cmux#26961, 2026-10-29: "MiscHandlers.xcstrings: error: Missing required key
'version'" from a branch that moved the catalog). The bundles are copies of
the sources, so SwiftPM copies them again in seconds; compiled modules stay.
`drop-bundles` does the same for a build restored from elsewhere: the GUI jobs on
Blacksmith (cmux-next.yml swift-test, daemon-test, generated-files) restore the base's
fast-tier seed, which can hold a catalog this checkout removed.

`link` and `lease` also say whether the job starts warm: one line in the log and, in
$RUNNER_TEMP/glaeda-warm-start.json (cmux-warm-start/v1), the state ("warm": a
kept build at the path the job builds at; "cold": nothing kept), the kept bytes and why a cold
start was cold ("evicted": this fingerprint's directory was pruned; "never
built": an earlier job linked it but built nothing; "new fingerprint": none was
ever kept on this mini for this toolchain, bonsplit and workspace; "first on
host": the mini keeps no scratch yet; "roots busy": every shared root was in
use and the job's own workspace had nothing kept; "link failed: ..."). glaeda's runner hook
copies the file into the job's record in glaeda-cmux-jobs.jsonl as
"warm_start", which the fleet dashboard counts per job class.
"""
from __future__ import annotations

import concurrent.futures
import contextlib
import fcntl
import hashlib
import itertools
import json
import os
import re
from pathlib import Path
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
import unicodedata
from typing import Mapping
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402

_ORIG_RUN_BOUNDED = run_bounded
_ORIG_OS_WALK = os.walk
_CLONEFILE_UNSET = object()
_CLONEFILE: object = _CLONEFILE_UNSET


def _get_clonefile():
    global _CLONEFILE
    if _CLONEFILE is _CLONEFILE_UNSET:
        try:
            import ctypes
            _CLONEFILE = ctypes.CDLL(None, use_errno=True).clonefile
        except (OSError, AttributeError):
            _CLONEFILE = None
    return _CLONEFILE

DEFAULT_STORE = Path("/Users/Shared/cmux-build-fleet/ci")
# glaeda's mini-fleet manifest on the mini (glaeda-cmux-runner installs it) and the keys of its disk
# section the reserve adds, with glaeda's defaults for a host without one.
FLEET_MANIFESTS = (Path.home() / "glaeda-runner/mini-fleet.json", Path.home() / ".config/glaeda/mini-fleet.json")
GLAEDA_DISK_DEFAULTS = {"min_free_gib": 30, "job_growth_gib": 20}
SHARED_SOURCE = "src"
SCRATCH = "spm-scratch"
TRASH = ".trash-"
# The lock new shared roots are admitted under (not a root's lock: no .lock suffix).
ADMISSION = ".admission"
# What a new shared root is admitted for before any root on the mini is measured: one fast-tier build plus
# its mirrored source (11.6 GiB + 1.8 GiB per root, `du` of spm-scratch on a mini, 2026-10-30), rounded up.
# A measured root larger than this is used instead.
ROOT_BYTES_UNMEASURED = 14 * 1024**3
HELD = "held"
# The holder's bound: past it, the job is gone. It was 65 min (swift-package-tests' 60), but cmux-next.yml's
# swift-test job runs up to 180 min on its linked scratch: at 65 min its hold lapsed, and a later job's prune on
# the same mini renamed its live .build to .trash-* mid-run, so every later shard died on "Failed to open test
# bundle ... (no such file)" (run 48091979185: built 16:35, bundles gone 17:21). A GitHub job runs at most 6 h, so
# 6 h 5 min outlives every job; the holder also ends within WATCH_SECONDS once the job's Runner.Worker is gone,
# so a lost runner frees its scratch at once, not at the bound.
HOLD_SECONDS = 365 * 60
WATCH_SECONDS = 30
# The runner's per-job process: a holder outliving it belongs to a job the runner lost.
JOB_WORKER = "Runner.Worker"
WARM_START_FILE = "glaeda-warm-start.json"
WARM_START_SCHEMA = "cmux-warm-start/v1"


def packages(workspace: Path) -> list[Path]:
    """Every Packages/*/*/Package.swift's directory, except one reached through a link: a tracked link
    (Packages/macOS -> elsewhere) must not have its target's .build replaced."""
    found = []
    for manifest in sorted(workspace.glob("Packages/*/*/Package.swift")):
        package = manifest.parent
        parts = package.relative_to(workspace).parts
        if not any((workspace.joinpath(*parts[:depth])).is_symlink() for depth in range(1, len(parts) + 1)):
            found.append(package)
    return found


def bonsplit_commit(workspace: Path) -> str:
    """The vendored bonsplit commit the checkout records, or "" when it has none.

    Many packages compile against bonsplit, and SwiftPM's modification-time
    check does not notice a submodule that moved to other sources whose files
    are older than the kept build, so a scratch directory is per bonsplit
    commit: an object built against one bonsplit never links against another.
    """
    try:
        result = run_bounded(
            ["git", "-C", str(workspace), "rev-parse", "HEAD:vendor/bonsplit"],
            capture_output=True, text=True, timeout=60, check=True,
        )
    except (OSError, subprocess.SubprocessError):
        return ""
    return result.stdout.strip()


def toolchain_parts(workspace: Path) -> tuple[str, str, str]:
    """The Xcode and Swift versions (DEVELOPER_DIR's) and the vendored bonsplit commit."""
    def _probe(command: list[str]) -> str:
        result = run_bounded(command, capture_output=True, text=True, timeout=60, check=True)
        return result.stdout + result.stderr

    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
        xcode_fut = pool.submit(_probe, ["xcodebuild", "-version"])
        swift_fut = pool.submit(_probe, ["swift", "-version"])
        bonsplit_fut = pool.submit(bonsplit_commit, workspace)
        return xcode_fut.result(), swift_fut.result(), bonsplit_fut.result()


def fingerprint(parts: tuple[str, str, str], place: str) -> str:
    xcode, swift, bonsplit = parts
    return hashlib.sha256("\n".join(["spm-scratch-v1", xcode, swift, place, bonsplit]).encode()).hexdigest()[:24]


def scratch_identity(parts: tuple[str, str, str], place: str, *, slot: int | None = None) -> dict[str, object]:
    """Explain the existing key without logging paths, tool output or repository revisions."""
    xcode, swift, bonsplit = parts
    fields = {"xcode": xcode, "swift": swift, "bonsplit": bonsplit, "place": place}
    return {"key": fingerprint(parts, place), "mode": "workspace" if slot is None else "shared",
            "slot": slot, "inputs": {k: hashlib.sha256(v.encode()).hexdigest()[:24] for k, v in fields.items()}}


def toolchain_fingerprint(workspace: Path) -> str:
    """The Xcode and Swift versions, the workspace path and the vendored bonsplit commit, hashed."""
    return fingerprint(toolchain_parts(workspace), str(workspace))


def shared_fingerprint(parts: tuple[str, str, str], k: int) -> str:
    """Shared root K's directory: as toolchain_fingerprint, with the root's number in place of the
    workspace path (the root builds from its own source, inside the directory)."""
    return fingerprint(parts, f"shared-root-{k}")


def tree_bytes(root: Path) -> int:
    total = 0
    stack = [os.fspath(root)]
    while stack:
        current = stack.pop()
        try:
            with os.scandir(current) as it:
                for entry in it:
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            stack.append(entry.path)
                        else:
                            total += entry.stat(follow_symlinks=False).st_size
                    except OSError:
                        continue
        except OSError:
            continue
    return total


def lock_path(entry: Path) -> Path:
    return entry.with_name(entry.name + ".lock")


def size_path(entry: Path) -> Path:
    return entry.with_name(entry.name + ".size")


def mtime(path: Path) -> float | None:
    try:
        return path.stat().st_mtime
    except OSError:
        return None


def tree_stats(entry: Path) -> tuple[int, float]:
    """ENTRY's bytes and its last use (its lock file's time, which `link` touches).

    The size comes from ENTRY.size unless the directory was used after it was
    written; then it is measured again, and recorded only when no job holds the
    directory (a held one may still be growing)."""
    used = mtime(lock_path(entry)) or mtime(entry) or 0.0
    recorded = size_path(entry)
    measured = mtime(recorded)
    with contextlib.suppress(OSError, ValueError):
        if measured is not None and measured > used:  # a tie re-measures: coarse clocks
            return int(recorded.read_text()), used
    size = tree_bytes(entry)
    with contextlib.suppress(OSError), open(lock_path(entry), "a") as handle:
        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        staged = recorded.with_name(f"{recorded.name}.{os.getpid()}")
        staged.write_text(str(size))
        staged.replace(recorded)
    return size, used


def drop(entry: Path) -> bool:
    """Remove ENTRY unless a job holds its lock: rename it to .trash-* under an exclusive lock, then delete it."""
    try:
        handle = open(lock_path(entry), "a")
    except OSError:
        return False
    with handle:
        try:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            return False  # a job uses it
        aside = entry.with_name(f"{TRASH}{entry.name}-{os.getpid()}")
        try:
            entry.rename(aside)
        except OSError:
            return False
        with contextlib.suppress(OSError):
            size_path(entry).unlink()
    shutil.rmtree(aside, ignore_errors=True)
    return True


def sweep_trash(scratch: Path) -> None:
    with contextlib.suppress(OSError):
        with os.scandir(scratch) as it:
            for entry in it:
                if entry.name.startswith(TRASH):
                    shutil.rmtree(entry.path, ignore_errors=True)


def entries(scratch: Path) -> list[Path]:
    try:
        with os.scandir(scratch) as it:
            return [
                Path(entry.path)
                for entry in it
                if not entry.name.startswith(TRASH) and entry.is_dir(follow_symlinks=False)
            ]
    except OSError:
        return []


def disk_reserve_bytes(manifests: tuple[Path, ...] = FLEET_MANIFESTS) -> int:
    """The free space the scratch leaves the mini: glaeda's runner floor (disk.min_free_gib, under which
    every job is refused) plus what one admitted job may still write (disk.job_growth_gib), from the
    glaeda mini-fleet manifest on the host (defaults.disk, then the host's overrides.disk)."""
    floor, growth = disk_limits_gib(manifests)
    return int((floor + growth) * 1024**3)


def disk_limits_gib(manifests: tuple[Path, ...] = FLEET_MANIFESTS) -> tuple[float, float]:
    """(disk.min_free_gib, disk.job_growth_gib) of the host's glaeda manifest, glaeda's defaults when unread."""
    disk: dict[str, object] = dict(GLAEDA_DISK_DEFAULTS)
    for manifest in manifests:
        try:
            data = json.loads(manifest.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            continue
        layers = [data.get("defaults", {}).get("disk", {})]
        hosts = data.get("hosts")
        if isinstance(hosts, dict) and len(hosts) == 1:  # a mini's copy names only itself
            layers.append(next(iter(hosts.values())).get("overrides", {}).get("disk", {}))
        for layer in layers:
            if isinstance(layer, dict):
                disk.update({key: value for key, value in layer.items() if key in GLAEDA_DISK_DEFAULTS})
        break
    limits = []
    for key in GLAEDA_DISK_DEFAULTS:
        value = disk[key]
        limits.append(float(value) if isinstance(value, (int, float)) and not isinstance(value, bool) and value >= 0
                      else float(GLAEDA_DISK_DEFAULTS[key]))
    return limits[0], limits[1]


def job_growth_bytes(manifests: tuple[Path, ...] = FLEET_MANIFESTS) -> int:
    """What glaeda already reserved for this job when it admitted it (disk.job_growth_gib)."""
    return int(disk_limits_gib(manifests)[1] * 1024**3)


def root_admission_reserve_bytes(estimate: int) -> int:
    """The free space a new shared root of ESTIMATE bytes must leave besides itself. The root is this job's own
    build, which glaeda already admitted against its floor plus one job's growth, and the per-workspace fallback
    writes the same bytes: so the part of the root within that growth needs no room twice. The lease asked
    floor + growth + a whole root (76 GiB free at a measured 26 GiB root, 30 + 20 + 26), refused on minis
    resting under it, and sent the job to a cold per-workspace build of the same size (seed_fits' argument).
    SHARED_ROOT_DOUBLE_RESERVE (2026-12-13)."""
    return max(0, disk_reserve_bytes() - job_growth_bytes() - min(estimate, job_growth_bytes()))


def free_bytes(path: Path) -> int:
    return shutil.disk_usage(path).free


def scratch_cap(scratch: Path, total: int, room: int = 0) -> int:
    """The bytes the mini's scratch may keep: what it holds plus the free space above the reserve,
    less ROOM to make for a new directory. Never a fixed size: a mini with free disk keeps more."""
    return max(0, total + free_bytes(scratch) - disk_reserve_bytes() - room)


def _collect_tree_stats(targets: list[Path]) -> dict[Path, tuple[int, float]]:
    if len(targets) <= 1:
        return {entry: tree_stats(entry) for entry in targets}
    with concurrent.futures.ThreadPoolExecutor(max_workers=min(4, len(targets))) as pool:
        return dict(zip(targets, pool.map(tree_stats, targets)))


def _seed_builds_bytes(seed_workspace: Path) -> int:
    paths = [seed_workspace / build for build in SEED_BUILDS]
    if len(paths) <= 1:
        return sum(tree_bytes(path) for path in paths)
    with concurrent.futures.ThreadPoolExecutor(max_workers=len(paths)) as pool:
        return sum(pool.map(tree_bytes, paths))


def prune(scratch: Path, max_bytes: int | None = None, sizes: dict[str, int] | None = None,
          room: int = 0, measure: Path | None = None) -> list[str]:
    """Drop the least recently used directories no job holds until the mini's scratch fits MAX_BYTES
    (default scratch_cap: the free space above glaeda's floor, less ROOM). SIZES, when given, gets every
    directory's bytes by name (before any drop), or only MEASURE's when there is headroom."""
    sweep_trash(scratch)
    # In scratch_cap the current total cancels on both sides. When free disk
    # covers the reserve and requested room, only the leased root's receipt
    # needs a size. Explicit caps and pressure still measure the full LRU.
    if max_bytes is None and (sizes is None or measure is not None) and free_bytes(scratch) >= disk_reserve_bytes() + room:
        if sizes is not None and measure is not None:
            sizes[measure.name] = tree_stats(measure)[0]
        return []
    stats = _collect_tree_stats(entries(scratch))
    if sizes is not None:
        sizes.update({entry.name: size for entry, (size, _) in stats.items()})
    total = sum(size for size, _ in stats.values())
    if max_bytes is None:
        max_bytes = scratch_cap(scratch, total, room)
    dropped = []
    for entry in sorted(stats, key=lambda entry: stats[entry][1]):
        if total <= max_bytes:
            break
        if drop(entry):
            total -= stats[entry][0]
            dropped.append(entry.name)
            # Only record names produced by fingerprint(), never arbitrary directory names.
            if re.fullmatch(r"[0-9a-f]{24}", entry.name):
                print("swiftpm-prune-v1 " + json.dumps({"key": entry.name, "estimated_bytes": stats[entry][0],
                                                       "room": room, "cap": max_bytes}), file=sys.stderr)
    return dropped


def evict(store: Path = DEFAULT_STORE) -> list[str]:
    """Drop every scratch directory no job holds; returns their paths."""
    scratch = store / SCRATCH
    sweep_trash(scratch)
    return [str(entry) for entry in entries(scratch) if drop(entry)]


# The holders this process started (tests stop them).
HOLDERS: list[subprocess.Popen[str]] = []


def _proc_parent_and_comm(pid: int) -> tuple[int, str] | None:
    """Read (ppid, comm) for PID directly from Linux /proc with 0 subprocesses."""
    try:
        with open(f"/proc/{pid}/stat", "rb") as fh:
            raw = fh.read()
    except OSError:
        return None
    rparen = raw.rfind(b")")
    if rparen < 0:
        return None
    lparen = raw.find(b"(")
    comm = raw[lparen + 1:rparen].decode("utf-8", "replace") if lparen >= 0 else ""
    rest = raw[rparen + 2:].split(None, 3)
    if len(rest) < 2:
        return None
    try:
        ppid = int(rest[1])
    except ValueError:
        return None
    try:
        with open(f"/proc/{pid}/cmdline", "rb") as fh:
            argv0 = fh.read().split(b"\0", 1)[0].decode("utf-8", "replace")
        if argv0:
            comm = argv0
    except OSError:
        pass
    return ppid, comm


def job_worker_pid(pid: int | None = None) -> int:
    """The pid of the Runner.Worker this process runs under (its nearest such ancestor), or 0 outside a runner."""
    pid = os.getpid() if pid is None else pid
    if run_bounded is _ORIG_RUN_BOUNDED:
        if sys.platform.startswith("linux") and os.path.isdir("/proc"):
            seen: set[int] = set()
            cur = pid
            for _ in range(64):
                if cur <= 1 or cur in seen:
                    return 0
                seen.add(cur)
                info = _proc_parent_and_comm(cur)
                if info is None:
                    return 0
                ppid, command = info
                if os.path.basename(command.strip()) == JOB_WORKER:
                    return cur
                cur = ppid
            return 0
        try:
            out = run_bounded(["ps", "-eo", "pid=,ppid=,comm="], capture_output=True, text=True,
                              timeout=10, check=True).stdout
        except (OSError, subprocess.SubprocessError):
            return 0
        table: dict[int, tuple[int, str]] = {}
        for line in out.splitlines():
            parts = line.split(None, 2)
            if len(parts) < 2:
                continue
            try:
                p_id, p_ppid = int(parts[0]), int(parts[1])
            except ValueError:
                continue
            table[p_id] = (p_ppid, parts[2].strip() if len(parts) > 2 else "")
        seen = set()
        cur = pid
        for _ in range(64):
            if cur <= 1 or cur in seen:
                return 0
            seen.add(cur)
            row = table.get(cur)
            if row is None:
                return 0
            ppid, command = row
            if os.path.basename(command) == JOB_WORKER:
                return cur
            cur = ppid
        return 0
    for _ in range(64):
        try:
            out = run_bounded(["ps", "-o", "ppid=,comm=", "-p", str(pid)], capture_output=True, text=True,
                                 timeout=10, check=True).stdout.strip()
        except (OSError, subprocess.SubprocessError):
            return 0
        fields = out.split(None, 1)
        parent, command = (fields + ["", ""])[:2]
        if Path(command.strip()).name == JOB_WORKER:
            return pid
        if not parent.isdigit() or int(parent) <= 1:
            return 0
        pid = int(parent)
    return 0


def alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def keep_while_job_runs(worker: int) -> None:
    """The holder's life: until it is killed, WORKER (the job's Runner.Worker, 0 for none) ends, or HOLD_SECONDS."""
    signal.alarm(HOLD_SECONDS)
    while True:
        if worker and not alive(worker):
            return
        if worker:
            time.sleep(WATCH_SECONDS)
        else:
            signal.pause()


def hold(lock: Path, fd: int | None = None) -> subprocess.Popen[str]:
    """Start a process holding a shared lock on LOCK until it is killed (the runner's orphan cleanup at job end).
    With FD, an open descriptor of LOCK that already holds it (exclusively, for a shared root), the process
    keeps that descriptor's lock instead: flock belongs to the open file, which the holder inherits."""
    worker = str(job_worker_pid())
    argv = [sys.executable, str(Path(__file__).resolve()), "hold", str(lock), worker]
    if fd is not None:
        argv = [*argv[:2], "keep", str(fd), worker]
    holder = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                              text=True, start_new_session=True, pass_fds=() if fd is None else (fd,))
    if holder.stdout is None or holder.stdout.readline().strip() != HELD:
        try:
            os.killpg(holder.pid, signal.SIGKILL)  # its whole group: it leads one (start_new_session)
        except (ProcessLookupError, PermissionError):
            pass
        raise OSError(f"could not hold {lock}")
    holder.stdout.close()
    HOLDERS.append(holder)
    return holder


def drop_resource_bundles(build: Path) -> list[Path]:
    """Remove the resource bundles in a kept BUILD's products folders (<triple>/<config>/*.bundle,
    beside the description.json SwiftPM writes there), so the next build copies only the resources
    the checkout has."""
    dropped = []

    def real_dirs(path: Path) -> list[Path]:
        # Never through a link: a kept build's <triple> or <config> that links elsewhere holds no bundle of ours.
        try:
            with os.scandir(path) as listed:
                return sorted(Path(entry.path) for entry in listed if entry.is_dir(follow_symlinks=False))
        except OSError:
            return []
    if build.is_symlink():
        return dropped
    for triple in real_dirs(build):
        for config in real_dirs(triple):
            description = config / "description.json"
            if not (description.is_file() and not description.is_symlink()):
                continue
            for bundle in real_dirs(config):
                if bundle.suffix == ".bundle":
                    shutil.rmtree(bundle, ignore_errors=True)
                    dropped.append(bundle)
    return dropped


def write_warm_start(state: str, kept_bytes: int, reason: str, environ: Mapping[str, str] = os.environ,
                     *, identity: object = None) -> Path | None:
    """Leave this job's warm-start verdict in $RUNNER_TEMP for glaeda's runner hook (observation only)."""
    temp = environ.get("RUNNER_TEMP", "")
    if not temp:
        return None
    payload = {"schema": WARM_START_SCHEMA, "run_id": environ.get("GITHUB_RUN_ID", ""),
               "run_attempt": environ.get("GITHUB_RUN_ATTEMPT", ""), "source": "spm_scratch",
               "state": state, "bytes": max(0, int(kept_bytes)), "reason": reason[:200]}
    if identity is not None:
        payload["spm_identity"] = identity
    path = Path(temp) / WARM_START_FILE
    with contextlib.suppress(OSError):
        staged = path.with_name(f"{path.name}.{os.getpid()}")
        staged.write_text(json.dumps(payload, sort_keys=True) + "\n", encoding="utf-8")
        staged.replace(path)
        return path
    return None


def kept_build(target_root: Path) -> bool:
    """Whether a package directory holds a build SwiftPM planned (<package>/<triple>/<config>/description.json),
    not just the empty folders an earlier link made."""
    return any(target_root.glob("*/*/*/description.json"))


def warm_start(scratch_existed: bool, lock_existed: bool, kept: bool, existed: bool = False) -> tuple[str, str]:
    """(state, reason) for a job whose directory was KEPT (or only EXISTED, unbuilt) or not, read before `link`
    creates anything."""
    if kept:
        return "warm", "kept"
    if existed:
        return "cold", "never built"  # an earlier job linked it and built nothing (it failed or was cancelled first)
    if lock_existed:
        return "cold", "evicted"  # drop() removes the directory and its .size, never its lock
    return "cold", "new fingerprint" if scratch_existed else "first on host"


def no_link_at(entry: Path) -> None:
    """Only this script makes scratch directories: a link or a file at ENTRY's path is removed, never followed."""
    if entry.is_symlink() or (entry.exists() and not entry.is_dir()):
        entry.unlink()


def owned_runner(runner: str) -> bool:
    """A runner on an owned Mac: a standing glaeda runner, or the fleet scheduler's per-job runner
    (<node>-cv2-<stamp>-<hex>, hq mini-ops/sched-mac-asker.py), which runs a trusted job in a reused
    workspace (JOBS/ws-<k>) so a kept build matches its path. Before, only glaeda counted, and a scheduler job
    built CmuxNext from nothing: the tip Swift suite ran 95 minutes on one and hit its 135-minute timeout on
    another (runs 46228845392, 46233165323, 2026-11-29); 25-40 minutes on a glaeda runner."""
    if "-glaeda" in runner or re.search(r"-cv2-\d", runner) is not None:
        return True
    if os.environ.get("RUNNER_ENVIRONMENT", "").strip() == "self-hosted" and runner:
        low = runner.lower()
        return not low.startswith(("blacksmith-", "github actions")) and "-cv2-" not in low
    return False


def link(workspace: Path, store: Path, runner: str, fingerprint: str | None = None,
         verdict: dict[str, object] | None = None) -> list[str]:
    """VERDICT, when given, gets the warm-start state, reason and kept bytes."""
    if not owned_runner(runner) or not store.is_dir():
        return []
    scratch = store / SCRATCH
    scratch_existed = scratch.is_dir() and any(scratch.iterdir())
    scratch.mkdir(parents=True, exist_ok=True)
    if not fingerprint and verdict is not None:
        identity = scratch_identity(toolchain_parts(workspace), str(workspace))
        verdict["spm_identity"] = identity
        fingerprint = str(identity["key"])
    target_root = scratch / (fingerprint or toolchain_fingerprint(workspace))
    lock_existed = lock_path(target_root).exists()
    sizes: dict[str, int] = {}
    with open(lock_path(target_root), "a") as own:
        # Held from here, so prune skips this job's directory; the holder keeps it for the job.
        fcntl.flock(own, fcntl.LOCK_SH)
        no_link_at(target_root)
        existed, kept = target_root.is_dir(), kept_build(target_root)
        os.utime(lock_path(target_root))  # its last use, for prune's order
        prune(scratch, sizes=sizes if kept and verdict is not None else None, measure=target_root)
        hold(lock_path(target_root))
    if verdict is not None:
        state, reason = warm_start(scratch_existed, lock_existed, kept, existed)
        verdict.update(state=state, reason=reason, bytes=sizes.get(target_root.name, 0) if kept else 0)
    return link_packages(workspace, target_root)


def link_packages(workspace: Path, target_root: Path, strict: bool = False) -> list[str]:
    """Point each package's .build in WORKSPACE at its directory in TARGET_ROOT, dropping kept resource bundles.
    STRICT (a shared root) raises on a package it cannot link, so the job falls back to its own workspace."""
    linked = []
    for package in packages(workspace):
        relative = package.relative_to(workspace).as_posix()
        target = target_root / relative.replace("/", "__")
        build = package / ".build"
        try:
            no_link_at(target)
            target.mkdir(parents=True, exist_ok=True)
            drop_resource_bundles(target)
            if build.is_symlink():
                build.unlink()
            elif build.exists():
                shutil.rmtree(build)
            build.symlink_to(target, target_is_directory=True)
            linked.append(relative)
        except OSError as error:
            if strict:
                raise
            print(f"{relative}: not linked ({error})")
    return linked


def same_file(source: Path, target: Path, size: int, target_st: os.stat_result | None = None) -> bool:
    try:
        st = target_st if target_st is not None else os.lstat(target)
        if not stat.S_ISREG(st.st_mode) or st.st_size != size:
            return False
        if size == 0:
            return True
        chunk_size = min(size, 256 << 10)
        with open(source, "rb") as left, open(target, "rb") as right:
            while True:
                block = left.read(chunk_size)
                if block != right.read(chunk_size):
                    return False
                if not block:
                    return True
    except OSError:
        return False


def source_files(workspace: Path) -> list[str]:
    """What a shared root mirrors: the checkout's tracked and untracked (not ignored) files, and .git."""
    listed = run_bounded(["git", "-C", str(workspace), "ls-files", "-z", "--cached", "--others",
                             "--exclude-standard"], capture_output=True, timeout=120, check=True).stdout
    names = dict.fromkeys(os.fsdecode(name) for name in listed.split(b"\0") if name)
    git = workspace / ".git"
    # .git's directories too: after pack-refs `.git/refs/heads` and `.git/refs/tags` hold no file, and a
    # .git with no refs/ directory is "not a git repository" (the daemon tests' build-web-bundles.sh
    # `git clean` exited 128 in the root; cmux runs 46314723042, 46331158978, hosted#1705).
    if git.is_dir():
        stack = [(os.fspath(git), ".git")]
        while stack:
            cur_abs, cur_rel = stack.pop()
            try:
                with os.scandir(cur_abs) as it:
                    for entry in it:
                        rel = f"{cur_rel}/{entry.name}"
                        names[rel] = None
                        if entry.is_dir(follow_symlinks=False):
                            stack.append((entry.path, rel))
            except OSError:
                continue
    return list(names)


def fold(name: str) -> str:
    return unicodedata.normalize("NFC", name).casefold()


def respell(path: Path, listings: dict[str, set[str]]) -> None:
    """Give PATH's entry the spelling PATH asks for. On a case-insensitive disk (APFS on the minis) a
    checkout that renamed Foo.swift to foo.swift finds the root's old entry under the new name, and the
    cleanup walk, which lists the entry's real spelling, would then delete it. An entry whose name differs
    only in case (or Unicode normalization) and that is the same file as PATH is renamed to PATH's
    spelling; on a case-sensitive disk the two names are two files and nothing is renamed. LISTINGS caches
    each directory's names for this mirror."""
    parent, name = str(path.parent), path.name
    names = listings.get(parent)
    if names is None:
        try:
            names = set(os.listdir(parent))
        except FileNotFoundError:
            return
        listings[parent] = names
    if name in names:
        return
    try:
        wanted = os.lstat(path)
    except FileNotFoundError:
        names.add(name)  # made from here on with this spelling
        return
    for other in sorted(names):
        if other == name or fold(other) != fold(name):
            continue
        with contextlib.suppress(FileNotFoundError):
            info = os.lstat(os.path.join(parent, other))
            if (info.st_dev, info.st_ino) == (wanted.st_dev, wanted.st_ino):
                os.rename(os.path.join(parent, other), path)
                names.discard(other)
                break
    names.add(name)


def real_directory(source: Path, relative: str, made: set[str], listings: dict[str, set[str]] | None = None) -> None:
    """Make SOURCE/RELATIVE and every directory between it and SOURCE a real directory. A link (to a directory
    or anywhere else, inside the root or outside it) or a file in the way is removed and replaced, never
    followed: the last checkout's link at a path that is now a directory must not take this checkout's
    writes. MADE remembers the directories already checked in this mirror."""
    path, walked = source, ""
    for part in Path(relative).parts:
        walked = f"{walked}/{part}" if walked else part
        path = path / part
        if walked in made:
            continue
        if listings is not None:
            respell(path, listings)
        try:
            info = path.lstat()
        except FileNotFoundError:
            path.mkdir()
        else:
            if not stat.S_ISDIR(info.st_mode):  # lstat: a link to a directory is a link here
                path.unlink()
                path.mkdir()
        made.add(walked)


# APFS clonefile(2), CLONE_NOFOLLOW: a mirrored file shares the checkout's blocks instead of copying them, so a
# shared root's source costs no new disk (Leo, 2026-12-13: "apfs clones should help. these need to be on everywhere").
CLONE_NOFOLLOW = 0x0001


def clone_into(origin: Path, target: Path, mode: int) -> bool:
    """Replace TARGET with an APFS clone of ORIGIN (mode MODE, its time now, as a copy's), or False where the
    volume or OS has no clonefile (another filesystem, Linux): the caller copies. The clone is made inside a
    directory this call creates (mkdtemp), so no path the checkout may name takes it."""
    clonefile = _get_clonefile()
    if clonefile is None:
        return False
    staging = tempfile.mkdtemp(prefix=f".{target.name}.", suffix=".mirror", dir=target.parent)
    staged = os.path.join(staging, "f")
    try:
        if clonefile(os.fsencode(origin), os.fsencode(staged), CLONE_NOFOLLOW) != 0:
            return False
        if not stat.S_ISREG(os.lstat(staged).st_mode):
            return False  # ORIGIN changed to something else under the walk: the copy reads it again
        os.chmod(staged, mode)
        os.utime(staged)  # written now, so newer than any build, as copy_into's is
        os.replace(staged, target)
        return True
    finally:
        with contextlib.suppress(OSError):
            os.unlink(staged)
        with contextlib.suppress(OSError):
            os.rmdir(staging)


def copy_into(origin: Path, target: Path, mode: int) -> None:
    """Replace TARGET with a copy of ORIGIN (mode MODE): an APFS clone where the volume has them (clone_into),
    else a copy staged in a file this call creates
    exclusively (O_EXCL never opens an existing path, a link included) and written and chmodded through
    its descriptor, so no path the checkout may name takes the write; a failed copy leaves no staged file."""
    if clone_into(origin, target, mode):
        return
    fd, staged = tempfile.mkstemp(prefix=f".{target.name}.", suffix=".mirror", dir=target.parent)
    try:
        with os.fdopen(fd, "wb") as out, open(origin, "rb") as source:
            shutil.copyfileobj(source, out, 1 << 20)
            os.fchmod(out.fileno(), mode)
        os.replace(staged, target)
    except BaseException:
        with contextlib.suppress(OSError):
            os.unlink(staged)
        raise


def raise_error(error: OSError) -> None:
    raise error


_MIRROR_PARALLEL_MIN_FILES = 32


def _sync_regular_file(task: tuple[Path, Path, int, int]) -> bool:
    origin, target, size, mode = task
    try:
        target_st = os.lstat(target)
    except OSError:
        target_st = None
    if target_st is not None and same_file(origin, target, size, target_st=target_st):
        if stat.S_IMODE(target_st.st_mode) != mode:
            os.chmod(target, mode)
        return True
    if target_st is not None and stat.S_ISDIR(target_st.st_mode):
        shutil.rmtree(target)
    copy_into(origin, target, mode)
    return False


def mirror(workspace: Path, source: Path) -> dict[str, int]:
    """Make SOURCE hold exactly WORKSPACE's files (source_files). A file whose content SOURCE already has
    keeps its time there, so SwiftPM rebuilds only what changed; every other file is written now, so it
    is newer than any build. Package .build links are left alone. Raises on any error: a half mirror
    is never built (the next lease mirrors again)."""
    copied = removed = kept = 0
    wanted: set[str] = set()
    gitlinks: set[str] = set()
    reg_tasks: list[tuple[Path, Path, int, int]] = []
    with contextlib.suppress(FileNotFoundError):
        if not stat.S_ISDIR(source.lstat().st_mode):
            source.unlink()  # a link or a file where the root's source belongs is never followed
    source.mkdir(exist_ok=True)
    made: set[str] = set()
    listings: dict[str, set[str]] = {}
    for name in source_files(workspace):
        origin, target = workspace / name, source / name
        try:
            info = origin.lstat()
        except FileNotFoundError:
            continue  # listed but deleted (a .git file that moved under the walk, a removed tracked file)
        if stat.S_ISDIR(info.st_mode):
            # A directory: one of .git's (refs/heads may be empty, and git needs it), or a submodule
            # gitlink: the job checks out no submodule, but its empty directory stays, as in the checkout. Without it `git status` in the root reads ` D ghostty-next` and
            # pin-cmux-tui.sh refuse_dirty_source fails the daemon tests' same-tree fetch.
            real_directory(source, name, made, listings)
            gitlinks.add(name)
            continue
        if not (stat.S_ISREG(info.st_mode) or stat.S_ISLNK(info.st_mode)):
            continue
        wanted.add(name)
        # Before reading or writing TARGET: every directory above it in SOURCE is a real one.
        real_directory(source, os.path.dirname(name), made, listings)
        respell(target, listings)
        if stat.S_ISLNK(info.st_mode):
            link_to = os.readlink(origin)
            if target.is_symlink() and os.readlink(target) == link_to:
                kept += 1
                continue
            if target.is_dir() and not target.is_symlink():
                shutil.rmtree(target)
            target.unlink(missing_ok=True)
            target.symlink_to(link_to)
            copied += 1
            continue
        reg_tasks.append((origin, target, info.st_size, stat.S_IMODE(info.st_mode)))
    if len(reg_tasks) >= _MIRROR_PARALLEL_MIN_FILES:
        _get_clonefile()
        workers = min(8, max(2, os.cpu_count() or 4))
        with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
            for was_kept in pool.map(_sync_regular_file, reg_tasks):
                if was_kept:
                    kept += 1
                else:
                    copied += 1
    else:
        for task in reg_tasks:
            if _sync_regular_file(task):
                kept += 1
            else:
                copied += 1
    parents = {str(Path(name).parent) for name in wanted} | gitlinks
    parents |= {str(parent) for name in parents for parent in Path(name).parents}
    # A directory the walk cannot read would keep its stale files: raise, and the job falls back.
    if os.walk is not _ORIG_OS_WALK:
        for base, dirs, files in os.walk(source, topdown=True, onerror=raise_error):
            relative = os.path.relpath(base, source)
            relative = "" if relative == "." else relative
            for name in list(dirs):
                path = os.path.join(relative, name) if relative else name
                if name == ".build" and os.path.exists(os.path.join(base, "Package.swift")):
                    dirs.remove(name)  # a package's kept build link
                elif os.path.islink(os.path.join(base, name)):
                    dirs.remove(name)  # a link to a directory is a file here: never walked into
                    if path not in wanted:
                        os.unlink(os.path.join(base, name))
                        removed += 1
                elif path not in parents:
                    dirs.remove(name)
                    full = source / path
                    full.unlink() if full.is_symlink() else shutil.rmtree(full)
                    removed += 1
            for name in files:
                path = os.path.join(relative, name) if relative else name
                if path not in wanted:
                    (source / path).unlink()
                    removed += 1
        return {"copied": copied, "kept": kept, "removed": removed}
    cleanup_stack = [(os.fspath(source), "")]
    while cleanup_stack:
        base, relative = cleanup_stack.pop()
        with os.scandir(base) as it:
            dir_entries = list(it)
        has_package_swift = any(e.name == "Package.swift" for e in dir_entries)
        for entry in dir_entries:
            name = entry.name
            path = f"{relative}/{name}" if relative else name
            if entry.is_symlink():
                if path not in wanted:
                    os.unlink(entry.path)
                    removed += 1
            elif entry.is_dir(follow_symlinks=False):
                if name == ".build" and has_package_swift:
                    continue  # a package's kept build link
                if path not in parents:
                    shutil.rmtree(entry.path)
                    removed += 1
                else:
                    cleanup_stack.append((entry.path, path))
            else:
                if path not in wanted:
                    os.unlink(entry.path)
                    removed += 1
    return {"copied": copied, "kept": kept, "removed": removed}


def unbuilt_and_held(entry: Path) -> bool:
    """Whether ENTRY is a root a job holds and has not built yet: room it will still take."""
    if kept_build(entry):
        return False
    try:
        with open(lock_path(entry), "a") as handle:
            fcntl.flock(handle, fcntl.LOCK_SH | fcntl.LOCK_NB)
    except BlockingIOError:
        return True
    except OSError:
        return False
    return False


def lease(workspace: Path, store: Path, runner: str, verdict: dict[str, object] | None = None,
          fingerprints: list[str] | None = None) -> Path | None:
    """Lease one of the mini's shared roots for this job and mirror WORKSPACE into its source: the
    directory whose source tree and package builds every runner slot on the mini uses in turn, so a job
    builds at the path the last job on any slot built at. Returns the root's source path, or None when no
    root is free and the disk has no room for another (the caller then links WORKSPACE as before).

    A root is held exclusively by its <fingerprint>.lock (a holder keeps it for the job), so two jobs never
    build in one root; glaeda-disk and prune see it held. A kept build wins over an empty root. Within
    each group a job takes the lowest free number, subject to the same disk reserve.
    FINGERPRINTS (tests) names root k's directory instead of shared_fingerprint(..., k)."""
    if not owned_runner(runner) or not store.is_dir():
        return None
    scratch = store / SCRATCH
    scratch_existed = scratch.is_dir() and any(scratch.iterdir())
    scratch.mkdir(parents=True, exist_ok=True)
    known = entries(scratch)
    # Root k exists only if roots 0..k-1 were busy when it was made, and a lock file outlives its directory
    # (drop keeps it), so every root that exists, or that another job is making now, is numbered below
    # the count of directories and lock files: no root is stranded above the scan.
    locks = sum(1 for path in scratch.glob("*.lock"))
    count = len(fingerprints) if fingerprints is not None else len(known) + locks + 1

    parts = toolchain_parts(workspace) if fingerprints is None else ("", "", "")

    slots: dict[Path, int] = {}

    def root(k: int) -> Path:
        return scratch / (fingerprints[k] if fingerprints is not None else shared_fingerprint(parts, k))

    for k in range(count):
        candidate = root(k)
        if candidate.is_dir() and not candidate.is_symlink():
            slots[candidate] = k
    existing = list(slots)

    def preferred_roots():
        # A job cancelled before planning leaves an empty low-numbered root.
        # Look only until we get a lease. This is a hint: take() below still
        # owns exclusion and we measure the verdict again under that lock.
        if len(existing) < 2:
            yield from existing
            return
        empty = []
        for candidate in existing:
            if kept_build(candidate):
                yield candidate
            else:
                empty.append(candidate)
        yield from empty

    def new_roots():
        # Not bounded by the scan above: another job may take root k (or make it) after the scan and
        # before our lock, so the numbers go on until a lock is ours or the disk has no room. Each held
        # lock is a live job, so this ends after at most as many roots as jobs run at once.
        k = 0
        while fingerprints is None or k < len(fingerprints):
            candidate = root(k)
            if candidate not in existing:
                slots[candidate] = k
                yield candidate
            k += 1

    sizes: dict[str, int] = {}
    held: tuple[Path, int] | None = None
    estimate: int | None = None
    made = False

    busy: set[Path] = set()

    def take(target: Path) -> int | None:
        """TARGET's lock, exclusively, or None when another job holds it."""
        fd = os.open(lock_path(target), os.O_RDWR | os.O_CREAT, 0o644)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            os.close(fd)
            busy.add(target)
            return None  # another job builds there
        except OSError:
            os.close(fd)
            raise  # locks do not work here: the caller links its own workspace
        return fd

    # Every root that exists, kept builds first; then new ones in order while the disk has room for one.
    # A root another job holds or is making (its lock taken) is passed over, never waited for.
    for target in itertools.chain(preferred_roots(), new_roots()):
        lock_existed = lock_path(target).exists()
        if not target.is_symlink() and target.is_dir():
            fd = take(target)
            if fd is None:
                continue
            if not target.is_symlink() and target.is_dir():
                held = (target, fd)  # drop() renames a root only under its lock: ours now, it stays
                break
            os.close(fd)  # pruned between the scan and the lock: making it again goes through admission
        # A new root is admitted under one scratch-wide lock, each against the free disk left after the
        # roots other jobs made and have not built yet, so jobs starting together never make more roots
        # than the disk above the reserve can hold.
        with open(scratch / ADMISSION, "a") as admission:
            fcntl.flock(admission, fcntl.LOCK_EX)
            if estimate is None:
                # The largest root measured, and never less than a whole build: a store with no root yet, or
                # only partly built ones, must not admit roots for zero bytes.
                known_stats = _collect_tree_stats(known)
                estimate = max([ROOT_BYTES_UNMEASURED, *(size for size, _ in known_stats.values())])
                # scratch_cap already reserves a job's growth. Charge only the excess
                # unless a pending peer may still need the full growth allowance.
                pending_root = any(entry != target and unbuilt_and_held(entry) for entry in entries(scratch))
                room = estimate if pending_root else max(0, estimate - job_growth_bytes())
                prune(scratch, room=room)
            pending = sum(1 for entry in entries(scratch) if entry != target and unbuilt_and_held(entry))
            if free_bytes(scratch) - root_admission_reserve_bytes(estimate) - pending * estimate < estimate:
                break
            fd = take(target)
            if fd is None:
                continue
            no_link_at(target)
            made = not target.is_dir()
            target.mkdir(exist_ok=True)  # under the admission lock: the next job counts it as pending
        held = (target, fd)
        break
    if held is None:
        return None
    target, fd = held
    try:
        no_link_at(target)
        existed, kept = target.is_dir() and not made, kept_build(target)
        os.utime(lock_path(target))
        prune(scratch, sizes=sizes if kept and verdict is not None else None, measure=target)
        target.mkdir(exist_ok=True)
        hold(lock_path(target), fd=fd)
    finally:
        os.close(fd)  # the holder keeps the lock from here
    source = target / SHARED_SOURCE
    source.mkdir(exist_ok=True)
    mirror(workspace, source)
    link_packages(source, target, strict=True)
    if verdict is not None:
        state, reason = warm_start(scratch_existed, lock_existed, kept, existed)
        verdict.update(state=state, reason=reason, bytes=sizes.get(target.name, 0) if kept else 0)
        if fingerprints is None:
            slot = slots[target]
            verdict["spm_identity"] = {**scratch_identity(parts, f"shared-root-{slot}", slot=slot),
                                       "busy_roots": len(busy), "existing_roots": len(existing)}
    return source


# The fast tier's base-seed root on an owned mini. cmux-next-fast-tier-seed.yml builds the fast tier's
# Swift packages on Blacksmith at this workspace path every 30 minutes and saves the build to R2, and the
# fast tier on Blacksmith restores it and replays its input times: 6.9 min for a head whose owned-mini
# run was cancelled at 20. SwiftPM's build records absolute paths, so the seed is warm only
# at this path; the same Xcode build makes the same key (fast-tier-cache-key.sh). On the minis the
# shared roots above were warm on 3% of fast-tier jobs in 48 h to 2026-11-18 (cmux#44271): the light
# 228 GiB minis rest at 32-48 GiB free and the lease's reserve never admitted a root there.
SEED_WORKSPACE = Path("/Users/runner/_work/cmux/cmux")
# The second seed root, tried only while another fast-tier job holds the first: of 15 fast-tier jobs that
# started cold and hit the 60-minute cap in 6 h to 01Z 2026-11-23, 7 found the one seed root held by another
# fast-tier job, which came free 12 to 60 minutes later (controller timing records, ci-three-pushes-per-pr).
# SwiftPM's build records absolute paths, so it has its own seed: cmux-next-fast-tier-seed.yml builds one at
# this path too (its blacksmith-root2 pool). vars.CI_FAST_TIER_SECOND_SEED_ROOT "0" turns it off.
SECOND_SEED_WORKSPACE = Path("/Users/runner/_work/cmux-2/cmux")
SECOND_SEED_SETTING = "CMUX_FAST_TIER_SECOND_SEED_ROOT"  # "0" from cmux-next.yml when the variable is "0"
# The third seed root, tried only while other fast-tier jobs hold the first two. A mini takes it only where
# provisioning marked /Users/runner/_work/cmux-3 (SEED_MARKER; hq build-fleet/mini-fleet.json seedRoots), so the
# light minis keep two. One heavy Mac refused 118 fast-tier jobs in 7 d to 2026-11-29 with "every fast-tier seed root
# here is held" while 20 of its 30 job cores sat idle (ci-dash jobs.csv). Leo, 2026-11-29: "they need to be able
# to take a lot more jobs than they do". Its seed: blacksmith-root3. vars.CI_FAST_TIER_THIRD_SEED_ROOT "0" turns it off.
THIRD_SEED_WORKSPACE = Path("/Users/runner/_work/cmux-3/cmux")
THIRD_SEED_SETTING = "CMUX_FAST_TIER_THIRD_SEED_ROOT"  # "0" from cmux-next.yml when the variable is "0"
SEED_LOCK = ".cmux-seed-root.lock"
# Provisioning writes this in the seed root's parent. The nightly-next builder's runner works in
# /Users/runner/_work/cmux/cmux too, so the directory alone does not make the path ours.
SEED_MARKER = ".cmux-seed-root"
SEED_SETTING = "CMUX_FAST_TIER_OWNED_SEED"  # "1" from cmux-next.yml unless vars.CI_FAST_TIER_OWNED_SEED is "0"
# The seed's CmuxNext and CmuxHomeRender builds (15 GiB `du` in seed job 134522053219), rounded up.
SEED_BYTES_ESTIMATE = 16 * 1024**3
SEED_BUILDS = ("Packages/macOS/CmuxNext/.build", "Packages/Shared/CmuxHomeRender/.build")
# A seed root keeps the last job's build. The fast tier and generated-files downloaded the seed into it
# again on every job: 7.8 min (job 137945651156) to 11.6 min (job 138202614348) from R2 on a mini, before
# a build that compiled about as many files as without it. The marker says the kept build descends from
# a seed restored under KEY at AT, and only jobs with KEY's prefix (toolchain, manifests, path) built on it
# since: such a build is SwiftPM's normal incremental state, and mirror() kept the time of every file
# whose content it already had, so the next job of that prefix builds on it with no download.
# seed_lease sets the marker aside (SEED_PENDING); `seed-kept` puts it back only for a job of the same
# prefix within SEED_KEEP_MINUTES (vars.CI_FAST_TIER_SEED_KEEP_MINUTES; "0" restores every time), and
# `seeded ROOT KEY` writes it after a restore. A job that reads neither leaves no marker behind.
SEED_KEPT_MARKER = "cmux-seed-kept.json"
SEED_PENDING = "cmux-seed-kept.pending"
SEED_KEEP_SETTING = "CMUX_FAST_TIER_SEED_KEEP_MINUTES"
SEED_KEEP_MINUTES = 120


def seed_marker(root: Path, name: str = SEED_KEPT_MARKER) -> Path:
    return root / SEED_BUILDS[0] / name


def set_seed_marker_aside(root: Path) -> None:
    """At lease: the kept build's marker waits for `seed-kept` to judge it against this job's prefix."""
    marker, pending = seed_marker(root), seed_marker(root, SEED_PENDING)
    try:
        os.replace(marker, pending)
    except FileNotFoundError:
        pending.unlink(missing_ok=True)


def write_seed_marker(root: Path, key: str, at: float | None = None) -> Path | None:
    build = root / SEED_BUILDS[0]
    if not key or not build.is_dir():
        return None
    marker = seed_marker(root)
    staged = marker.with_name(f"{marker.name}.{os.getpid()}")
    staged.write_text(json.dumps({"key": key, "at": time.time() if at is None else at}) + "\n", encoding="utf-8")
    staged.replace(marker)
    seed_marker(root, SEED_PENDING).unlink(missing_ok=True)
    return marker


def seed_keep_minutes(environ: Mapping[str, str] = os.environ) -> float:
    try:
        return max(0.0, float(environ.get(SEED_KEEP_SETTING) or SEED_KEEP_MINUTES))
    except ValueError:
        return float(SEED_KEEP_MINUTES)


def take_kept_seed(root: Path, prefix: str, now: float | None = None,
                   environ: Mapping[str, str] = os.environ) -> str | None:
    """The seed key the root's kept build descends from, when this job (PREFIX) may build on it instead of
    restoring a seed: the same prefix, restored at most seed_keep_minutes ago, and a planned build still
    in every seed directory. Puts the marker back for it; drops it otherwise."""
    pending = seed_marker(root, SEED_PENDING)
    try:
        record = json.loads(pending.read_text(encoding="utf-8"))
        key, at = str(record["key"]), float(record["at"])
    except (OSError, ValueError, KeyError, TypeError):
        pending.unlink(missing_ok=True)
        return None
    pending.unlink(missing_ok=True)
    age = (time.time() if now is None else now) - at
    if (not prefix or not key.startswith(prefix) or not 0 <= age <= seed_keep_minutes(environ) * 60
            or not all(any((root / build).glob("*/*/description.json")) for build in SEED_BUILDS)):
        return None
    write_seed_marker(root, key, at=at)
    return key


def seed_fits(free: int, kept: int, floor_gib: float, growth_gib: float, footprint: int) -> bool:
    """Whether a seed of FOOTPRINT bytes fits a mini with FREE bytes free, KEPT of them already held by the
    last seed job's build (the restore replaces it). glaeda admitted this job against its floor plus its
    growth, and a cold build would write the same bytes, so the seed needs room above the floor only for
    what exceeds one job's growth: not the lease's floor + growth + a whole root (about 67 GiB)."""
    return free + kept >= int(floor_gib * 1024**3) + max(0, footprint - int(growth_gib * 1024**3))


def second_seed_fits(free: int, kept: int, floor_gib: float, growth_gib: float, footprint: int) -> bool:
    """Whether a mini has the disk for a second seed root: its build stays after the job, beside the first
    root's, so it needs room above glaeda's floor for itself and still for the next job's growth."""
    return free + kept >= int((floor_gib + growth_gib) * 1024**3) + footprint


# The off switch for make_seed_room: "0" leaves the scratch alone and the seed root falls through on room as
# before (cmux-next.yml sets it from vars.CI_SPM_SCRATCH_SEED_EVICT).
SEED_EVICT_SETTING = "CMUX_SPM_SCRATCH_SEED_EVICT"


def in_use(entry: Path) -> bool:
    """Whether a job holds ENTRY's lock now (shared or exclusive); drop checks again under its own lock."""
    try:
        with open(lock_path(entry), "a") as handle:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        return True
    return False


def same_volume(a: Path, b: Path) -> bool:
    try:
        return a.stat().st_dev == b.stat().st_dev
    except OSError:
        return False


def free_needed(fits, kept: int, floor_gib: float, growth_gib: float, footprint: int) -> int:
    """The least free space at which FITS (a seed root's room check: seed_fits, second_seed_fits) passes."""
    high = 1
    while not fits(high, kept, floor_gib, growth_gib, footprint):
        high *= 2
    low = 0
    while low < high:
        mid = (low + high) // 2
        if fits(mid, kept, floor_gib, growth_gib, footprint):
            high = mid
        else:
            low = mid + 1
    return low


def make_seed_room(parent: Path, scratch: Path, kept: int, floor_gib: float, growth_gib: float, footprint: int,
                   environ: Mapping[str, str] = os.environ, fits=None) -> list[str]:
    """Drop the least recently used SwiftPM scratch directories no job holds until the seed root fits by its own
    test (FITS, seed_fits by default: glaeda's floor plus what the seed needs past one job's growth), and no further. The bound is
    that admission's threshold, not a size: a mini with room keeps all its scratch. The seed root fell through on
    room on 8 fast-tier jobs (three minis at 15.4, 48.4 and 56.2 GiB free, 2026-11-23) while
    one of them held 31 GiB of scratch. A directory a job holds (its lock, shared or exclusive) is never dropped
    (drop). Off: CMUX_SPM_SCRATCH_SEED_EVICT=0. Returns the dropped directories' names."""
    if environ.get(SEED_EVICT_SETTING, "1") == "0" or not scratch.is_dir() or not same_volume(parent, scratch):
        return []
    short = free_needed(fits or seed_fits, kept, floor_gib, growth_gib, footprint) - free_bytes(parent)
    if short <= 0:
        return []
    stats = _collect_tree_stats(entries(scratch))
    if sum(size for entry, (size, _) in stats.items() if not in_use(entry)) < short:
        return []  # dropping all of it would still leave the seed no room: keep the scratch warm
    sizes: dict[str, int] = {}
    total = sum(size for size, _ in stats.values())
    dropped = prune(scratch, max_bytes=max(0, total - short), sizes=sizes)
    freed = sum(sizes.get(name, 0) for name in dropped)
    if dropped:
        print(f"owned SwiftPM scratch: dropped {len(dropped)} least recently used scratch directories "
              f"({freed / 1024**3:.1f} GiB) to make room for the seed root ({short / 1024**3:.1f} GiB short)")
    return dropped


def seed_lease(workspace: Path, seed_workspace: Path, runner: str,
               verdict: dict[str, object] | None = None, fits=seed_fits,
               store: Path = DEFAULT_STORE) -> Path | None:
    """Hold the mini's seed root for this job and mirror WORKSPACE into it; return it, or None to take the
    shared roots as before: not an owned runner, the root's parent not provisioned (the mini's user owns
    /Users/runner/_work/cmux and marks it with SEED_MARKER), another job holding it, or no room above
    glaeda's floor (seed_fits) even after make_seed_room dropped the idle SwiftPM scratch it may.
    The packages' .build stay real directories there: the job restores the seed into them."""
    if not owned_runner(runner) or os.path.realpath(workspace) == os.path.realpath(seed_workspace):
        return None
    parent = seed_workspace.parent
    if (not parent.is_dir() or parent.is_symlink() or not os.access(parent, os.W_OK)
            or not (parent / SEED_MARKER).is_file()):
        return None
    fd = os.open(parent / SEED_LOCK, os.O_RDWR | os.O_CREAT, 0o644)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        os.close(fd)
        return None
    try:
        kept = _seed_builds_bytes(seed_workspace)
        floor_gib, growth_gib = disk_limits_gib()
        footprint = max(SEED_BYTES_ESTIMATE, kept)
        if not fits(free_bytes(parent), kept, floor_gib, growth_gib, footprint):
            make_seed_room(parent, store / SCRATCH, kept, floor_gib, growth_gib, footprint, fits=fits)
        if not fits(free_bytes(parent), kept, floor_gib, growth_gib, footprint):
            os.close(fd)
            return None
        hold(parent / SEED_LOCK, fd=fd)
    except BaseException:
        release_holders()
        os.close(fd)
        raise
    os.close(fd)  # the holder keeps the lock from here
    with contextlib.suppress(FileNotFoundError):
        if seed_workspace.is_symlink() or not seed_workspace.is_dir():
            seed_workspace.unlink()
    seed_workspace.mkdir(exist_ok=True)
    with contextlib.suppress(OSError):
        set_seed_marker_aside(seed_workspace)  # before the mirror: a half-mirrored root keeps no marker
    mirror(workspace, seed_workspace)
    for package in packages(seed_workspace):
        build = package / ".build"
        if build.is_symlink():
            build.unlink()  # a real directory: the seed is restored into it
        else:
            drop_resource_bundles(build)  # the last job may have built another branch (cmux#26961)
    if verdict is not None:
        verdict.update(state="cold", reason="seed root", bytes=kept)
    return seed_workspace


def seed_roots(environ: Mapping[str, str] = os.environ) -> list[tuple[Path, object]]:
    """The seed roots a fast-tier job tries, in order, each with its room check. CMUX_FAST_TIER_SEED_WORKSPACE
    names one root alone (tests)."""
    named = environ.get("CMUX_FAST_TIER_SEED_WORKSPACE")
    if named:
        return [(Path(named), seed_fits)]
    roots: list[tuple[Path, object]] = [(SEED_WORKSPACE, seed_fits)]
    if environ.get(SECOND_SEED_SETTING) != "0":
        roots.append((SECOND_SEED_WORKSPACE, second_seed_fits))
    if environ.get(THIRD_SEED_SETTING) != "0":
        roots.append((THIRD_SEED_WORKSPACE, second_seed_fits))  # a kept build beside the others, as the second's
    return roots


def seed_build(workspace: Path, seed_workspace: Path, environ: Mapping[str, str] = os.environ,
               store: Path = DEFAULT_STORE) -> Path | None:
    """The fast-tier seed job on an owned Mac: hold SEED_WORKSPACE, one of seed_roots(), and mirror WORKSPACE into
    it (seed_lease, with that root's room check), so the seed is built at the path a fast tier restores it at.
    #68244 moved the seed jobs off Blacksmith, whose checkout sat beside the seed roots; a mini's does not
    (/Users/cmux/actions-runner-*/_work), and the seed job's own mirror refused every pool (2026-11-30)."""
    fits = dict((str(root), check) for root, check in seed_roots(environ)).get(str(seed_workspace))
    if fits is None:
        return None
    try:
        return seed_lease(workspace, seed_workspace, environ.get("RUNNER_NAME", ""), fits=fits, store=store)
    except (OSError, subprocess.SubprocessError) as error:
        release_holders()
        print(f"owned SwiftPM scratch: no seed root at {seed_workspace} ({error})")
        return None


def write_seeded(environ: Mapping[str, str] = os.environ) -> Path | None:
    """The fast tier restored the base seed into the seed root: this job starts seeded, not cold."""
    return write_warm_start("seeded", 0, "base seed", environ)


def release_holders() -> None:
    for holder in HOLDERS:
        try:
            os.killpg(holder.pid, signal.SIGKILL)  # its whole group: it leads one (start_new_session)
        except (ProcessLookupError, PermissionError):
            pass
        holder.wait()
    HOLDERS.clear()


def write_output(name: str, value: str, environ: Mapping[str, str] = os.environ) -> None:
    output = environ.get("GITHUB_OUTPUT")
    if output:
        with open(output, "a", encoding="utf-8") as handle:
            handle.write(f"{name}={value}\n")


def report(verdict: dict[str, object]) -> None:
    kept_bytes = int(verdict["bytes"])  # type: ignore[call-overload]
    print(f"owned SwiftPM scratch: starts {verdict['state']} ({verdict['reason']}, "
          f"{kept_bytes / 1024**3:.1f} GiB kept)")
    identity = verdict.get("spm_identity")
    if identity is not None:
        print("swiftpm-scratch-v1 " + json.dumps(verdict, sort_keys=True))
    write_warm_start(str(verdict["state"]), kept_bytes, str(verdict["reason"]), identity=identity)


def main(argv: list[str]) -> int:
    if len(argv) in (3, 4) and argv[1] == "keep":
        os.fstat(int(argv[2]))  # the inherited descriptor holds the lock; keep it open
        print(HELD, flush=True)
        keep_while_job_runs(int(argv[3]) if len(argv) == 4 and argv[3].isdigit() else 0)
        return 0
    if len(argv) in (3, 4) and argv[1] == "lease":
        workspace = Path(argv[2]).resolve()
        store = Path(argv[3]) if len(argv) == 4 else DEFAULT_STORE
        runner = os.environ.get("RUNNER_NAME", "")
        verdict = {}
        if os.environ.get(SEED_SETTING) == "1":
            seeded = None
            for seed, fits in seed_roots():
                try:
                    seeded = seed_lease(workspace, seed, runner, verdict=verdict, fits=fits, store=store)
                except (OSError, subprocess.SubprocessError) as error:
                    release_holders()
                    print(f"owned SwiftPM scratch: no seed root at {seed} ({error})")
                    seeded, verdict = None, {}
                if seeded is not None:
                    break
            if seeded is not None:
                write_output("root", str(seeded))
                write_output("seed", "1")
                print(f"owned SwiftPM scratch: building in the mini's seed root {seeded} (the base seed restores here)")
                report(verdict)
                return 0
            print("owned SwiftPM scratch: every seed root is busy, unprovisioned or has no room; taking a shared root")
            verdict = {}
        try:
            fallback = "admission"
            source = lease(workspace, store, runner, verdict=verdict)
        except (OSError, subprocess.SubprocessError) as error:
            release_holders()  # a root half mirrored is never built; the next lease mirrors it again
            print(f"owned SwiftPM scratch: no shared root ({error}); keeping this runner's own build")
            source, verdict = None, {}
            fallback = "lease_error"
        if source is not None:
            write_output("root", str(source))
            print(f"owned SwiftPM scratch: building in the mini's shared root {source}")
            report(verdict)
            return 0
        try:
            linked = link(workspace, store, runner, verdict=verdict)
        except (OSError, subprocess.SubprocessError) as error:
            print(f"owned SwiftPM scratch: skipped ({error})")
            write_warm_start("cold", 0, f"link failed: {error}")
            return 0
        print(f"owned SwiftPM scratch: {len(linked)} packages keep their .build between jobs")
        if verdict:
            identity = verdict.get("spm_identity")
            if isinstance(identity, dict):
                identity.update(fallback=fallback, workspace_reason=verdict["reason"])
            if verdict["state"] == "cold":
                verdict["reason"] = "roots busy"
            report(verdict)
        return 0
    if len(argv) in (3, 4) and argv[1] == "hold":
        handle = open(argv[2], "a")
        fcntl.flock(handle, fcntl.LOCK_SH)
        print(HELD, flush=True)
        # Bounded: a runner that dies mid-job never kills its leftovers, and the lock would last until reboot.
        keep_while_job_runs(int(argv[3]) if len(argv) == 4 and argv[3].isdigit() else 0)
        return 0
    if len(argv) in (3, 4) and argv[1] == "link":
        store = Path(argv[3]) if len(argv) == 4 else DEFAULT_STORE
        verdict: dict[str, object] = {}
        try:
            linked = link(Path(argv[2]).resolve(), store, os.environ.get("RUNNER_NAME", ""), verdict=verdict)
        except (OSError, subprocess.SubprocessError) as error:  # a kept build is an optimization only
            print(f"owned SwiftPM scratch: skipped ({error})")
            write_warm_start("cold", 0, f"link failed: {error}")
            return 0
        print(f"owned SwiftPM scratch: {len(linked)} packages keep their .build between jobs")
        if verdict:
            report(verdict)
        return 0
    if len(argv) in (2, 4) and argv[1] == "seeded":
        write_seeded()
        if len(argv) == 4:
            with contextlib.suppress(OSError):
                write_seed_marker(Path(argv[2]), argv[3])
        print("owned SwiftPM scratch: the base seed was restored into the seed root (starts seeded)")
        return 0
    if len(argv) == 4 and argv[1] == "seed-kept":
        root = Path(argv[2])
        try:
            key = take_kept_seed(root, argv[3])
        except OSError as error:
            print(f"owned SwiftPM scratch: no kept seed ({error})")
            key = None
        if key is None:
            write_output("kept", "0")
            print("owned SwiftPM scratch: the seed root keeps no build of this prefix; restoring the seed")
            return 0
        kept_bytes = _seed_builds_bytes(root)
        write_output("kept", "1")
        write_output("key", key)
        write_warm_start("warm", kept_bytes, "kept seed")
        print(f"owned SwiftPM scratch: starts warm (kept seed {key}, {kept_bytes / 1024**3:.1f} GiB kept); no restore")
        return 0
    if len(argv) == 3 and argv[1] == "seed-build":
        root = seed_build(Path(os.environ.get("GITHUB_WORKSPACE") or os.getcwd()).resolve(), Path(argv[2]))
        write_output("root", "" if root is None else str(root))
        if root is None:
            print(f"owned SwiftPM scratch: {argv[2]} is unprovisioned, held or has no room on this runner; no seed here")
        else:
            print(f"owned SwiftPM scratch: seeding in the seed root {root}")
        return 0
    if len(argv) == 3 and argv[1] == "drop-bundles":
        dropped = drop_resource_bundles(Path(argv[2]))
        print(f"owned SwiftPM scratch: dropped {len(dropped)} resource bundles from {argv[2]}")
        return 0
    if len(argv) in (2, 3) and argv[1] == "evict":
        for path in evict(Path(argv[2]) if len(argv) == 3 else DEFAULT_STORE):
            print(path)
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
