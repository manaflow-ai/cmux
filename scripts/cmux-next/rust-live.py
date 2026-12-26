#!/usr/bin/env python3
"""cmux live --rust: save Rust in a cmux checkout, and the running daemon is
that build a few seconds later, with every terminal and agent session kept.

  rust-live.py start  [--worktree T] [--build-host H] [--target TRIPLE]
                      [--session S | --socket P] [--foreground]
  rust-live.py stop
  rust-live.py status [--json]
  rust-live.py inputs [--worktree T] [--json]
  rust-live.py measure --out DIR [--runs N] [--terminals N]

The loop (`start`; `cmux live start --rust` runs it):

1. Watch the checkout's cmux-tui/ for a saved .rs, Cargo.toml or Cargo.lock.
2. Build only the daemons the changed crates reach, incrementally: cmux-tui
   (cmux-tui) and acpmux (shipped as cmux-tui-acpmux). With --build-host the
   build runs there: the changed files go over rsync to a tree kept per
   checkout on that host, which keeps its own warm target/ and uses sccache
   when the host has it. Without it the build runs here, in the checkout's
   own target/. Leo's Macs never build: pass --build-host there.
3. Bring the binaries back (rsync, compressed, over the tailnet) into a new
   folder per build, so the running daemon's file is never overwritten.
4. Swap the running daemon for the new build the way
   scripts/cmux-next/daemon-swap-check.py measures it (1-1.3 s): the old
   owner stops and leaves its terminal hosts running, the new one adopts
   them. A daemon a cmux app runs (its executable is the app's
   Contents/Resources/bin/cmux) swaps the way the app hands off its own daemon:
   the new build is renamed over that file (the cmux-tui link to it stays), the
   owner gets SIGTERM, and the app's reconnect runs its own `server ensure`
   from the file, with its own install key, so the app's launch identity is
   kept. A Team-signed app (a NIGHTLY or release) takes only a build signed
   by its own team, the rule its launcher checks at every daemon start; an
   ad-hoc build is refused and the app's file is left alone (`team_refusal`).
   Measured on a side copy of a DEV app (cmux#36389): 1.38 s to the PR's
   daemon, 1.34 s back, 1.16 s forward again; same app pid and shells. `stop`
   puts the app's own file back and hands the daemon back to it. Any other
   daemon: `server restart` when the build has it (cmux#36313); otherwise
   `server stop` then `server ensure`. acpmux: `daemon restart`, which hands
   the agent hosts over the same way.

Every swap goes to the state folder's last.json and history.jsonl, which
`status` (and `cmux live status`) prints: when, from which save, and how long
each step took.

`measure` is the fleet measurement (scripts/measure/rust-live-swap.sh runs
it): a scratch daemon with N shells, then N one-line edits to cmux-tui-core,
each timed from the save to the swapped daemon answering with the edit, with
every shell checked to be the same process, with its screen, still echoing.
It prints one JSON report with p50/p95 and exits 0 only when every run
swapped and every terminal survived.
"""

from __future__ import annotations

import argparse
import ctypes
import fcntl
import hashlib
import json
import os
import re
import shlex
import shutil
import signal
import socket
import stat
import statistics
import subprocess
import sys
import tempfile
import threading
import time
from dataclasses import dataclass, field
from pathlib import Path
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from safe_log import safe_print  # noqa: E402  (a line in a cleanup path never skips the kill)
import live_frames  # noqa: E402  (a frame of each swapped build in the chat, RFD 0152)

WATCHED_SUFFIXES = (".rs", ".toml")
WATCHED_NAMES = ("Cargo.lock",)
SKIPPED_DIRS = {"target", ".git", "node_modules", "dist", "vendor"}
POLL_SECS = 0.05
SETTLE_SECS = 0.08
# With file events (FileEvents, macOS): a save is settled once no event came for this long, the wait for
# the first event is EVENT_WAIT_SECS, and the whole tree is scanned again every RESCAN_SECS (a safety net).
EVENT_SETTLE_SECS = 0.015
EVENT_WAIT_SECS = 1.0
RESCAN_SECS = 30.0
KEEP_BUILDS = 3
START_TIMEOUT_SECS = 300  # the first sync of a whole tree to a build host
# A cmux app runs its daemon from here; the app's reconnect re-runs `server ensure` from this file.
APP_BIN = "/Contents/Resources/bin/"
# How long a new owner may take after the SIGTERM: the app's reconnect backs off up to 30 s.
APP_OWNER_SECS = 35
# package -> (binary cargo builds, the name the app bundles it under)
DAEMONS = {"cmux-tui": ("cmux-tui", "cmux-tui"), "acpmux": ("acpmux", "cmux-tui-acpmux")}
# The measurement's one-line edit: a field in the daemon's `identify` answer,
# which lives in the cmux-tui binary crate, a leaf (cmux-tui-core server/identify_reply.rs).
EDIT_FILE = "cmux-tui/crates/cmux-tui/src/bin/cmux-tui/identify.rs"
EDIT_ANCHOR = '        "daemon_handoff": 1,\n'


def log(message: str) -> None:
    stamp = time.strftime("%H:%M:%SZ", time.gmtime())
    print(f"rust-live {stamp} {message}", file=sys.stderr, flush=True)


def state_dir() -> Path:
    if os.environ.get("CMUX_RUST_LIVE_STATE_DIR"):
        return Path(os.environ["CMUX_RUST_LIVE_STATE_DIR"])
    home = Path.home()
    if sys.platform == "darwin":
        return home / "Library/Caches/cmux-next/rust-live"
    return Path(os.environ.get("XDG_CACHE_HOME") or home / ".cache") / "cmux-next/rust-live"


def checkout(worktree: str | None) -> Path:
    if worktree:
        tree = Path(worktree).resolve()
    else:
        out = subprocess.run(["git", "rev-parse", "--show-toplevel"], capture_output=True, text=True)
        tree = Path(out.stdout.strip() or ".").resolve()
    if not (tree / "cmux-tui/Cargo.toml").is_file():
        raise SystemExit(f"rust-live: {tree} is not a cmux checkout (no cmux-tui/Cargo.toml)")
    return tree


# ---------------------------------------------------------------- watching


def scan(root: Path) -> dict[str, int]:
    """Relative path -> mtime_ns of every watched file under root."""
    found: dict[str, int] = {}
    stack = [root]
    while stack:
        folder = stack.pop()
        try:
            entries = list(os.scandir(folder))
        except OSError:
            continue
        for entry in entries:
            if entry.is_dir(follow_symlinks=False):
                if entry.name not in SKIPPED_DIRS and not entry.name.startswith("."):
                    stack.append(Path(entry.path))
            elif entry.name.endswith(WATCHED_SUFFIXES) or entry.name in WATCHED_NAMES:
                try:
                    found[os.path.relpath(entry.path, root)] = entry.stat().st_mtime_ns
                except OSError:
                    pass
    return found


_DEFAULT_OS_STAT = os.stat


def scan_all(root: Path) -> dict[str, int]:
    """Relative path -> mtime_ns of every file under root (an outside folder the build reads)."""
    found: dict[str, int] = {}
    use_entry_stat = os.stat is _DEFAULT_OS_STAT
    stack = [(os.fspath(root), "")]
    while stack:
        folder, prefix = stack.pop()
        try:
            with os.scandir(folder) as it:
                for entry in it:
                    name = entry.name
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            if name not in SKIPPED_DIRS and not name.startswith("."):
                                stack.append((entry.path, f"{prefix}{name}{os.sep}"))
                            continue
                        if entry.is_symlink() and entry.is_dir(follow_symlinks=True):
                            continue
                        st = entry.stat(follow_symlinks=True) if use_entry_stat else os.stat(entry.path)
                        found[f"{prefix}{name}"] = st.st_mtime_ns
                    except OSError:
                        pass
        except OSError:
            pass
    return found


class FileEvents:
    """The paths the kernel reports changed under some folders (macOS FSEvents, per file, no coalescing
    latency), so a save is seen in milliseconds and the loop restats only what changed, not a 13,000-file
    tree every POLL_SECS: on a loaded fleet Mac that scan made the daemon loop's fs_event stage 374 ms
    p50 against an 11 ms floor (dev-loop-ceiling run 2e520216). `take` returns the paths gathered so far,
    or None when the stream asks for a rescan (dropped events, a folder's own event). Elsewhere, or when
    the stream cannot start, `start` returns None and the loop polls as before."""

    MUST_SCAN = 0x00000001 | 0x00000002 | 0x00000004 | 0x00000020  # MustScanSubDirs, User/KernelDropped, RootChanged

    def __init__(self):
        self.cond = threading.Condition()
        self.paths: list[str] = []
        self.rescan = False

    @classmethod
    def start(cls, folders: list[Path]) -> "FileEvents | None":
        if sys.platform != "darwin" or os.environ.get("CMUX_RUST_LIVE_POLL"):
            return None
        try:
            events = cls()
            events._start_fsevents([os.path.realpath(f) for f in folders if f.exists()])
            return events
        except (OSError, AttributeError, RuntimeError) as error:
            log(f"file events unavailable ({error}); polling every {POLL_SECS} s")
            return None

    def _start_fsevents(self, folders: list[str]) -> None:
        cs = ctypes.CDLL("/System/Library/Frameworks/CoreServices.framework/CoreServices")
        cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
        system = ctypes.CDLL("/usr/lib/libSystem.dylib")
        vp = ctypes.c_void_p
        cf.CFStringCreateWithCString.restype = vp
        cf.CFStringCreateWithCString.argtypes = [vp, ctypes.c_char_p, ctypes.c_uint32]
        cf.CFArrayCreate.restype = vp
        cf.CFArrayCreate.argtypes = [vp, ctypes.POINTER(vp), ctypes.c_long, vp]
        callback_type = ctypes.CFUNCTYPE(None, vp, vp, ctypes.c_size_t, ctypes.POINTER(ctypes.c_char_p),
                                         ctypes.POINTER(ctypes.c_uint32), ctypes.POINTER(ctypes.c_uint64))
        cs.FSEventStreamCreate.restype = vp
        cs.FSEventStreamCreate.argtypes = [vp, callback_type, vp, vp, ctypes.c_uint64, ctypes.c_double, ctypes.c_uint32]
        cs.FSEventStreamSetDispatchQueue.argtypes = [vp, vp]
        cs.FSEventStreamStart.restype = ctypes.c_bool
        cs.FSEventStreamStart.argtypes = [vp]
        system.dispatch_queue_create.restype = vp
        system.dispatch_queue_create.argtypes = [ctypes.c_char_p, vp]

        def on_events(_stream, _info, count, paths, flags, _ids):
            with self.cond:
                for i in range(count):
                    if flags[i] & self.MUST_SCAN:
                        self.rescan = True
                    else:
                        self.paths.append(os.fsdecode(paths[i]))
                self.cond.notify_all()

        self._callback = callback_type(on_events)  # kept alive as long as the stream
        utf8 = 0x08000100
        strings = (vp * len(folders))(*[cf.CFStringCreateWithCString(None, os.fsencode(f), utf8) for f in folders])
        array = cf.CFArrayCreate(None, strings, len(folders), ctypes.addressof(vp.in_dll(cf, "kCFTypeArrayCallBacks")))
        since_now = 0xFFFFFFFFFFFFFFFF
        file_events_no_defer = 0x00000010 | 0x00000002
        stream = cs.FSEventStreamCreate(None, self._callback, None, array, since_now, 0.0, file_events_no_defer)
        if not stream:
            raise RuntimeError("FSEventStreamCreate failed")
        cs.FSEventStreamSetDispatchQueue(stream, system.dispatch_queue_create(b"rust-live-events", None))
        if not cs.FSEventStreamStart(stream):
            raise RuntimeError("FSEventStreamStart failed")
        self._stream = stream

    def take(self, timeout: float) -> list[str] | None:
        """The paths reported since the last take, waiting up to `timeout` s for the first (an empty list:
        none came). None: the stream dropped events or reported a folder, so the caller scans."""
        with self.cond:
            if not self.paths and not self.rescan:
                self.cond.wait(timeout)
            paths, rescan = self.paths, self.rescan
            self.paths, self.rescan = [], False
        return None if rescan else paths


def changes(before: dict[str, int], after: dict[str, int]) -> tuple[list[str], list[str]]:
    changed = [path for path, mtime in after.items() if before.get(path) != mtime]
    removed = [path for path in before if path not in after]
    return changed, removed


# ---------------------------------------------------------------- crate graph


@dataclass
class Graph:
    """Which workspace package owns a file, and which daemons reach it."""

    dirs: list[tuple[str, str]]  # (package dir relative to cmux-tui/, package), longest first
    reaches: dict[str, set[str]]  # daemon package -> every workspace package it depends on

    @classmethod
    def load(cls, workspace: Path) -> "Graph":
        out = subprocess.run(
            ["cargo", "metadata", "--format-version", "1", "--no-deps", "--offline"],
            cwd=workspace, capture_output=True, text=True,
        )
        if out.returncode != 0:
            out = subprocess.run(["cargo", "metadata", "--format-version", "1", "--no-deps"],
                                 cwd=workspace, capture_output=True, text=True, check=True)
        meta = json.loads(out.stdout)
        packages = {p["name"]: p for p in meta["packages"]}
        dirs = []
        for name, package in packages.items():
            folder = os.path.relpath(Path(package["manifest_path"]).parent, workspace)
            dirs.append(("" if folder == "." else folder + "/", name))
        dirs.sort(key=lambda d: len(d[0]), reverse=True)
        reaches = {}
        for daemon in DAEMONS:
            seen, todo = set(), [daemon]
            while todo:
                name = todo.pop()
                if name in seen or name not in packages:
                    continue
                seen.add(name)
                todo.extend(d["name"] for d in packages[name]["dependencies"]
                            if d.get("path") and d.get("kind") != "dev")
            reaches[daemon] = seen
        return cls(dirs, reaches)

    def package_of(self, relpath: str) -> str | None:
        if relpath.startswith("../"):
            return None  # outside cmux-tui/ (a design token, a skill page): which crate embeds it is not known here
        for folder, name in self.dirs:
            if relpath.startswith(folder):
                return name
        return None

    def daemons_for(self, relpaths: list[str]) -> tuple[list[str], list[str]]:
        """(daemon packages to rebuild, packages changed). A workspace-level
        file (Cargo.lock, the root Cargo.toml) rebuilds every daemon."""
        packages = sorted({self.package_of(p) or "*" for p in relpaths})
        if "*" in packages or any(p in ("Cargo.lock", "Cargo.toml") for p in relpaths):
            return list(DAEMONS), packages
        return [d for d in DAEMONS if self.reaches[d] & set(packages)], packages


# ---------------------------------------------------------------- building


def outside_path_deps(workspace: Path) -> list[str]:
    """Folders of path dependencies outside cmux-tui/ (relative to the repo root), which a
    build host needs too: cmux-tui depends on workers/cmux-vm, for one."""
    cargo = os.environ.get("CARGO") or "cargo"  # the cargo that runs a test of this, else PATH's
    out = subprocess.run([cargo, "metadata", "--format-version", "1", "--offline"],
                         cwd=workspace, capture_output=True, text=True)
    if out.returncode != 0:
        out = subprocess.run([cargo, "metadata", "--format-version", "1"],
                             cwd=workspace, capture_output=True, text=True, check=True)
    root = workspace.parent.resolve()
    folders = set()
    for package in json.loads(out.stdout)["packages"]:
        if package.get("source") is not None:
            continue  # crates.io or git: cargo fetches those itself
        folder = Path(package["manifest_path"]).parent.resolve()
        if workspace.resolve() in folder.parents or folder == workspace.resolve():
            continue
        if root not in folder.parents:
            continue
        # A crate that inherits from its own workspace (`edition.workspace = true`) needs that
        # workspace's Cargo.toml too, so send the workspace folder.
        for parent in [folder, *folder.parents]:
            if parent == root:
                break
            manifest = parent / "Cargo.toml"
            if manifest.is_file() and "[workspace]" in manifest.read_text(errors="replace"):
                folder = parent
                break
        folders.add(str(folder.relative_to(root)))
    # Keep only the outermost folders.
    return sorted(f for f in folders if not any(f.startswith(o + "/") for o in folders if o != f))


# `include_str!("p")` / `include_bytes!("p")` (relative to the file), or with
# `concat!(env!("CARGO_MANIFEST_DIR"), "/p")` (relative to the crate).
INCLUDE_RE = re.compile(
    r'include_(?:str|bytes)!\s*\(\s*(concat!\s*\(\s*env!\s*\(\s*"CARGO_MANIFEST_DIR"\s*\)\s*,\s*)?"((?:[^"\\]|\\.)*)"')
# A path a build script (or a `#[path]` in one) names relative to its crate: "../../../plans/x.json".
BUILD_PATH_RE = re.compile(r'"(\.\./(?:[^"\\]|\\.)*)"')
# Folders a sync sends from outside cmux-tui/ never need these.
OUTSIDE_EXCLUDES = ("--exclude=.git", "--exclude=zig-out/", "--exclude=.zig-cache/", "--exclude=/target/",
                    "--exclude=node_modules/")


def crate_dir(path: Path, workspace: Path) -> Path:
    """The folder of the Cargo.toml nearest above `path` (inside the workspace)."""
    for parent in path.parents:
        if (parent / "Cargo.toml").is_file() or parent == workspace:
            return parent
    return workspace


def outside_reads(workspace: Path) -> set[Path]:
    """Every path outside the workspace its sources read while they build, from the source: each
    `include_str!`/`include_bytes!` target and each `../` path a build script names. Absolute, resolved."""
    workspace = workspace.resolve()
    found: set[Path] = set()
    stack = [workspace]
    while stack:
        folder = stack.pop()
        try:
            entries = list(os.scandir(folder))
        except OSError:
            continue
        for entry in entries:
            if entry.is_dir(follow_symlinks=False):
                if entry.name not in SKIPPED_DIRS and not entry.name.startswith("."):
                    stack.append(Path(entry.path))
                continue
            if not entry.name.endswith(".rs"):
                continue
            path = Path(entry.path)
            try:
                text = path.read_text(errors="replace")
            except OSError:
                continue
            # Doc and line comments show the macro in examples (`include_str!("path")`); they read nothing.
            text = "\n".join("" if line.lstrip().startswith("//") else line for line in text.splitlines())
            crate = crate_dir(path, workspace)
            for match in INCLUDE_RE.finditer(text):
                literal = match.group(2)
                base = crate if match.group(1) else path.parent
                found.add(Path(os.path.normpath(base / literal.lstrip("/" if match.group(1) else ""))))
            if entry.name == "build.rs" or "build-support" in path.parts:
                for match in BUILD_PATH_RE.finditer(text):
                    found.add(Path(os.path.normpath(crate / match.group(1))))
    return {p for p in found if workspace not in p.parents and p != workspace}


def submodules(tree: Path) -> list[str]:
    """The repo's submodule paths (gitlinks at HEAD), relative to its root."""
    out = subprocess.run(["git", "-C", str(tree), "ls-files", "--stage"], capture_output=True, text=True)
    return [line.split("\t", 1)[1] for line in out.stdout.splitlines() if line.startswith("160000 ")]


def outside_inputs(tree: Path, path_deps: list[str] | None = None) -> list[str]:
    """What a build of tree/cmux-tui reads outside cmux-tui/, relative to the repo root: the folders of
    path dependencies there (workers/cmux-vm), each file or folder the sources include or a build script
    names (plans/.../design-tokens.json), and a submodule whole (ghostty-next) when anything in it is
    read. Outermost entries only, sorted. Computed from the tree each time, so a new include is sent
    without anyone listing it here (the cmux-tui test `rust_live_sends_every_outside_input` checks this
    against cargo's own dep-info)."""
    tree = tree.resolve()
    entries = set(outside_path_deps(tree / "cmux-tui") if path_deps is None else path_deps)
    modules = submodules(tree)
    for path in outside_reads(tree / "cmux-tui"):
        if tree not in path.parents:
            continue  # outside the repo: not ours to send
        rel = path.relative_to(tree).as_posix()
        module = next((m for m in modules if rel == m or rel.startswith(m + "/")), None)
        entries.add(module or rel)
    return sorted(e for e in entries if not any(e.startswith(o + "/") for o in entries if o != e))


def check_out_submodules(tree: Path, entries: list[str]) -> None:
    """Check out each submodule the build reads that this checkout never did: a fresh worktree has an
    empty ghostty-next, and ghostty-vt-sys cannot build libghostty-vt without it."""
    for module in sorted(set(submodules(tree)) & set(entries)):
        folder = tree / module
        if folder.is_dir() and any(folder.iterdir()):
            continue
        log(f"checking out the {module} submodule (the build reads it)")
        result = run(["git", "-C", str(tree), "submodule", "update", "--init", "--depth", "1", "--", module])
        if result.returncode != 0:
            raise RuntimeError(f"git submodule update --init {module}: {result.stderr.strip()}")


def control_dir() -> str:
    """This user's ssh ControlMaster folder: short (a socket path is capped near 104 bytes on macOS), kept across runs
    (ControlPersist), and refused unless it is a real 700 folder this user owns, so another account cannot plant the
    socket an ssh here then talks to."""
    path = f"/tmp/rust-live-{os.getuid()}"
    try:
        os.mkdir(path, 0o700)
    except FileExistsError:
        pass
    st = os.lstat(path)
    if not stat.S_ISDIR(st.st_mode) or st.st_uid != os.getuid() or st.st_mode & 0o077:
        sys.exit(f"rust-live: {path} is not a private folder of this user's; remove it")
    return path


def ssh_options(state: Path) -> list[str]:
    # One connection kept open: each step after the first costs one round trip.
    # CMUX_RUST_LIVE_SSH_OPTS: more ssh options (a port, a jump host, a known-hosts file).
    extra = shlex.split(os.environ.get("CMUX_RUST_LIVE_SSH_OPTS", ""))
    return ["-o", "BatchMode=yes", "-o", "ControlMaster=auto",
            # %C is 40 characters; a socket path under a deep state folder passes macOS's 104 limit.
            "-o", f"ControlPath={control_dir()}/%C", "-o", "ControlPersist=900", *extra]


def run(argv: list[str], **kwargs) -> subprocess.CompletedProcess:
    return subprocess.run(argv, capture_output=True, text=True, **kwargs)


def terminal_cli(binary: Path) -> Path:
    """Keep the bundled cmux-tui name: cmux uses `server` for the machine server."""
    if binary.name == "cmux" and APP_BIN in str(binary):
        terminal = binary.with_name("cmux-tui")
        if terminal.is_file():
            return terminal
    return binary


_DEFAULT_SUBPROCESS_RUN = subprocess.run
_DEFAULT_RUN = run


def _linux_owner_state_dir(pid: int, proc: str = "/proc") -> str | None:
    try:
        with open(f"{proc}/{pid}/environ", "rb") as fh:
            raw = fh.read()
    except OSError:
        return None
    prefix = b"CMUX_TUI_STATE_DIR="
    for entry in raw.split(b"\x00"):
        if entry.startswith(prefix):
            val = entry[len(prefix):].decode("utf-8", "replace")
            return val if val else None
    return None


def owner_state_dir(pid: int) -> str | None:
    """Read the state directory of the terminal daemon identified by pid."""
    if sys.platform == "linux" and run is _DEFAULT_RUN and subprocess.run is _DEFAULT_SUBPROCESS_RUN:
        return _linux_owner_state_dir(pid)
    try:
        out = run(["ps", "eww", "-o", "command=", "-p", str(pid)], timeout=10).stdout
    except (subprocess.TimeoutExpired, OSError):
        return None
    found = re.search(r"(?:^|\s)CMUX_TUI_STATE_DIR=(.*?)(?=\s[A-Za-z_][A-Za-z_0-9]*=|$)", out.strip())
    return found.group(1) if found and found.group(1) else None


# The cargo profile to build (CMUX_RUST_LIVE_PROFILE): dev, so the checkout's warm dev build is reused.
PROFILE = os.environ.get("CMUX_RUST_LIVE_PROFILE") or "dev"


# Codegen units for the two crates a cmux-tui-core edit rebuilds, in this build only (RFD 0174 slice 5).
# At 1024 instead of the dev profile's 256, an edit's incremental rebuild has less to redo per unit:
# 28.65 s -> 27.86 s p50 (fleet Linux, 32 cores, 12 edits per arm in two interleaved runs, job
# e8cd7525058d39c377835ce2; scripts/measure/tui-core-edit-levers.py). 16 units took 92.7 s. Passed as
# --config, so [profile.dev] and every other dev build keep their settings, and dependencies keep
# their build. The first rust-live build after a plain `cargo build` redoes these two crates once.
# CMUX_RUST_LIVE_CODEGEN_UNITS="" leaves the profile's own.
CODEGEN_UNITS = os.environ.get("CMUX_RUST_LIVE_CODEGEN_UNITS", "1024")
EDITED_CRATES = ("cmux-tui-core", "cmux-tui")
# More `cargo --config` values for this build only, `;`-separated (CMUX_RUST_LIVE_CARGO_CONFIG), e.g.
# `profile.dev.package."*".opt-level="s"`: how scripts/measure/dev-loop/daemon_ab.sh tries a build setting
# against the daemon_restart loop before it becomes a default. Unset: nothing changes.
EXTRA_CONFIG = [c.strip() for c in os.environ.get("CMUX_RUST_LIVE_CARGO_CONFIG", "").split(";") if c.strip()]


# A fleet Mac's kache (cmuxterm-hq mac-kache-install.sh): the binary, and the daemon's socket, which belongs to the
# account the daemon serves. A build uses it when that account is this one, ahead of sccache: kache keys are
# path-normalized and it reads the fleet's shared store, so a build host's new tree reuses crates another Mac compiled
# (sccache misses at a new path). Another account's daemon refuses the connection, so then the build skips kache.
KACHE_BIN = "/opt/kache/kache"
KACHE_SOCKET = "/var/run/kache/daemon.sock"
KACHE_SH = (f"[ -z \"$RUSTC_WRAPPER\" ] && [ -x {KACHE_BIN} ] && [ -S {KACHE_SOCKET} ] && [ -O {KACHE_SOCKET} ] "
            f"&& export RUSTC_WRAPPER={KACHE_BIN}; ")


def host_kache() -> bool:
    """This account's kache daemon runs here (KACHE_SH's test, for a local build)."""
    try:
        st = os.stat(KACHE_SOCKET)
    except OSError:
        return False
    return stat.S_ISSOCK(st.st_mode) and st.st_uid == os.geteuid() and os.access(KACHE_BIN, os.X_OK)


def cargo_args(daemons: list[str], target: str | None) -> list[str]:
    argv = ["cargo", "build", "--message-format=short", "--profile", PROFILE]
    if CODEGEN_UNITS:
        for crate in EDITED_CRATES:
            argv += ["--config", f'profile.{PROFILE}.package."{crate}".codegen-units={int(CODEGEN_UNITS)}']
    for value in EXTRA_CONFIG:
        argv += ["--config", value]
    if target:
        argv += ["--target", target]
    for package in daemons:
        argv += ["-p", package, "--bin", DAEMONS[package][0]]
    return argv


# A new executable's first exec on macOS waits for its malware scan, about 5 ms per MB: 2.7-2.9 s of a
# 4.6-4.8 s swap of the 527 MB debug cmux-tui on macOS 27 fleet Macs (dev-loop-ceiling daemon_restart,
# DLC-FIRST-EXEC copy_first_ms; a second exec takes 11-14 ms). The scan needs only the finished file, so it
# starts the moment cargo puts the linked binary in place (a new inode at target/<profile>/<bin>) with a
# `--version` run, and goes on while rustc and cargo finish, the build is fetched and the owner is found;
# the swap then waits for what is left of it. CMUX_RUST_LIVE_PREWARM=0 leaves the first exec to the swap.
PREWARM = sys.platform == "darwin" and os.environ.get("CMUX_RUST_LIVE_PREWARM", "1") != "0"


class Prewarm:
    """Each just-built daemon's first exec, started as soon as cargo writes it, keyed by (device, inode):
    rust-live hard-links the build into its generation folder, so the file the swap runs is the same one."""

    def __init__(self):
        self.lock = threading.Lock()
        self.runs: dict[tuple[int, int], tuple[subprocess.Popen, float]] = {}

    @staticmethod
    def key(path: Path) -> tuple[int, int] | None:
        try:
            st = path.stat()
        except OSError:
            return None
        return st.st_dev, st.st_ino

    def watch(self, paths: list[Path], done: threading.Event) -> None:
        """Until `done`: each path that becomes a new file gets its first exec now. cargo places its output
        with a hard link of the finished file, so a new inode there is a whole binary."""
        before = {path: self.key(path) for path in paths}
        pending = set(paths)
        while pending and not done.wait(0.02):
            for path in list(pending):
                key = self.key(path)
                if key and key != before[path]:
                    pending.discard(path)
                    self.start(path, key)

    def start(self, path: Path, key: tuple[int, int]) -> None:
        try:
            proc = subprocess.Popen([str(path), "--version"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                    stderr=subprocess.DEVNULL, start_new_session=True)
        except OSError:
            return
        with self.lock:
            # Runs no swap took (a build the loop dropped) are reaped here.
            for k, (old, _) in list(self.runs.items()):
                if old.poll() is not None:
                    del self.runs[k]
            self.runs[key] = (proc, time.monotonic())

    def take(self, path: Path) -> tuple[subprocess.Popen, float] | None:
        key = self.key(path)
        with self.lock:
            return self.runs.pop(key, None) if key else None

    def first_exec(self, path: Path, timeout: float = 120) -> str:
        """Waits for `path`'s first exec: the run started at build time, or one now. Returns which."""
        run_ = self.take(path)
        if run_ is not None:
            proc, _ = run_
            try:
                proc.wait(timeout=timeout)
                return "prewarmed"
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
        try:
            subprocess.run([str(path), "--version"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL, timeout=timeout)
        except (OSError, subprocess.TimeoutExpired):
            pass
        return "at swap"


PREWARMED = Prewarm()


class Builder:
    """Builds here, or on --build-host in a tree kept for this checkout."""

    def __init__(self, tree: Path, state: Path, host: str | None, target: str | None):
        self.tree, self.state, self.host, self.target = tree, state, host, target
        key = hashlib.sha256(f"{socket.gethostname()}:{tree}".encode()).hexdigest()[:12]
        self.remote = f".cache/cmux-live-rust/{key}"
        self.incoming = state / "incoming"
        self.incoming.mkdir(parents=True, exist_ok=True)
        self.synced = False
        self.outside: list[str] | None = None  # outside_inputs(tree), set by the loop (None: compute it)
        self.current: subprocess.Popen | None = None  # the build running now, if any

    def cancel(self) -> None:
        """End the running build (its own process group: cargo or the ssh that runs it)."""
        proc = self.current
        if proc is None:
            return
        # The group, whatever its leader's state: a leader that exited (and was reaped) can leave a child running in
        # it, and that child would run into later builds (cmux#41767 review F1). start_new_session made the group's id
        # the leader's pid, which the kernel keeps while any member lives; ProcessLookupError means it is empty.
        pgid = proc.pid
        for sig in (signal.SIGTERM, signal.SIGKILL):
            try:
                os.killpg(pgid, sig)
            except ProcessLookupError:
                return
            except PermissionError:  # macOS, a group whose members are exiting: SIGKILL still goes after the grace
                pass
            if sig == signal.SIGTERM:
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    pass

    def run_build(self, argv: list[str], **kwargs) -> subprocess.CompletedProcess:
        proc = subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                start_new_session=True, **kwargs)
        self.current = proc
        try:
            out, err = proc.communicate()
        finally:
            self.current = None
        return subprocess.CompletedProcess(argv, proc.returncode, out, err)

    def sync(self, changed: list[str], removed: list[str]) -> None:
        """Bring the build host's tree up to the checkout (nothing to do here)."""
        if not self.host:
            return
        rsh = " ".join(["ssh", *map(shlex.quote, ssh_options(self.state))])
        source = f"{self.tree}/cmux-tui/"
        dest = f"{self.host}:{self.remote}/cmux-tui/"
        if not self.synced or removed:
            run(["ssh", *ssh_options(self.state), self.host, f"mkdir -p {self.remote}/cmux-tui"], check=True)
            argv = ["rsync", "-a", "--delete", "-e", rsh,
                    *[f"--exclude=/{d}/" for d in ("target", ".git")], source, dest]
            result = run(argv)
            if result.returncode != 0:
                raise RuntimeError(f"rsync to {self.host}: {result.stderr.strip()}")
            # The build reads files outside cmux-tui/ too: path dependencies (workers/cmux-vm),
            # include_str!/include_bytes! targets and build-script inputs (design-tokens.json, the
            # ghostty-next submodule ghostty-vt-sys builds libghostty-vt from). The set is computed.
            self.send_outside(rsh, skip_submodules=self.synced)
            self.synced = True
            return
        inside = [p for p in changed if not p.startswith("../")]
        outside = [p[3:] for p in changed if p.startswith("../")]
        if inside:
            result = subprocess.run(["rsync", "-a", "-e", rsh, "--files-from=-", source, dest],
                                    input="\n".join(inside) + "\n", capture_output=True, text=True)
            if result.returncode != 0:
                self.synced = False  # the next save sends the whole tree, so this edit is not lost
                raise RuntimeError(f"rsync to {self.host}: {result.stderr.strip()}")
        if outside:
            result = subprocess.run(["rsync", "-a", "-e", rsh, "--files-from=-", f"{self.tree}/",
                                     f"{self.host}:{self.remote}/"],
                                    input="\n".join(outside) + "\n", capture_output=True, text=True)
            if result.returncode != 0:
                self.synced = False
                raise RuntimeError(f"rsync to {self.host}: {result.stderr.strip()}")

    def send_outside(self, rsh: str, skip_submodules: bool) -> None:
        """Send every outside input (outside_inputs) to the build host's tree. A submodule this
        checkout never checked out is checked out first (a fresh worktree has an empty ghostty-next);
        a file a sparse checkout leaves out comes from HEAD."""
        modules = set(submodules(self.tree))
        entries = self.outside if self.outside is not None else outside_inputs(self.tree)
        check_out_submodules(self.tree, entries)
        on_disk = [e for e in entries if (self.tree / e).exists()]
        missing = [e for e in entries if e not in on_disk]
        folders = sorted({str(Path(e).parent) for e in entries} - {"."})
        if folders:
            run(["ssh", *ssh_options(self.state), self.host,
                 "mkdir -p " + " ".join(shlex.quote(f"{self.remote}/{f}") for f in folders)], check=True)
        for entry in on_disk:
            if skip_submodules and entry in modules:
                continue  # sent once; a submodule moves only with its gitlink
            path = self.tree / entry
            source, dest = (f"{path}/", f"{self.host}:{self.remote}/{entry}/") if path.is_dir() else (
                str(path), f"{self.host}:{self.remote}/{entry}")
            result = run(["rsync", "-a", "--delete", "-e", rsh, *OUTSIDE_EXCLUDES, source, dest])
            if result.returncode != 0:
                raise RuntimeError(f"rsync {entry} to {self.host}: {result.stderr.strip()}")
        if missing:
            # Not on disk here (a sparse checkout): the committed copy, as `git archive` writes it.
            tracked = run(["git", "-C", str(self.tree), "ls-tree", "-r", "--name-only", "HEAD", "--", *missing])
            known = [e for e in missing if any(line == e or line.startswith(e + "/")
                                               for line in tracked.stdout.splitlines())]
            for entry in sorted(set(missing) - set(known)):
                log(f"the build reads {entry}, which is neither here nor in HEAD; the build host may fail on it")
            if known:
                archive = subprocess.Popen(["git", "-C", str(self.tree), "archive", "--format=tar", "HEAD", "--",
                                            *known], stdout=subprocess.PIPE)
                untar = subprocess.run(["ssh", *ssh_options(self.state), self.host,
                                        f"tar -x -C {shlex.quote(self.remote)}"],
                                       stdin=archive.stdout, capture_output=True, text=True)
                archive.stdout.close()
                if archive.wait() != 0 or untar.returncode != 0:
                    raise RuntimeError(f"send {', '.join(known)} from HEAD to {self.host}: {untar.stderr.strip()}")

    def live_identity(self, head: str) -> str:
        """A fresh dirty build identity for this build (CMUX_TUI_BUILD_IDENTITY_LIVE).

        cmux-build-identity's build script otherwise walks the whole cmux-tui
        tree with Git on every edit (three `git ls-files`, a `git diff`) and
        hands Cargo ~18k paths to stat: 1.5-4 s before the first rustc of each
        daemon rebuild. Every live build is a new source state, so a new
        HEAD-dirty.<40 hex> identity is as distinct as the hashed one."""
        stamp = hashlib.sha1(f"{self.tree}:{time.time_ns()}:{os.getpid()}".encode()).hexdigest()
        return f"{head}-dirty.{stamp}"

    def live_head(self) -> str:
        """HEAD (CMUX_TUI_BUILD_IDENTITY_LIVE_HEAD): with it set, the per-build identity reaches only the
        cmux-tui binary crate, so cmux-build-identity's build script and crate stay built until HEAD moves
        (0.3 s before the binary's rustc on every edit, dev-loop-ceiling daemon_restart)."""
        return run(["git", "-C", str(self.tree), "rev-parse", "HEAD"]).stdout.strip() or "0" * 40

    def build(self, daemons: list[str]) -> tuple[bool, str]:
        cargo = shlex.join(cargo_args(daemons, self.target))
        head = self.live_head()
        identity = self.live_identity(head)
        if self.host:
            script = (f"cd {self.remote}/cmux-tui && export CARGO_TARGET_DIR=$HOME/{self.remote}/target; "
                      f"export CMUX_TUI_BUILD_IDENTITY_LIVE={shlex.quote(identity)}; "
                      f"export CMUX_TUI_BUILD_IDENTITY_LIVE_HEAD={shlex.quote(head)}; "
                      f"{KACHE_SH}"
                      "[ -z \"$RUSTC_WRAPPER\" ] && command -v sccache >/dev/null && export RUSTC_WRAPPER=sccache; "
                      f"exec {cargo}")
            result = self.run_build(["ssh", *ssh_options(self.state), self.host, f"bash -lc {shlex.quote(script)}"])
        else:
            env = dict(os.environ, CMUX_TUI_BUILD_IDENTITY_LIVE=identity, CMUX_TUI_BUILD_IDENTITY_LIVE_HEAD=head)
            if not env.get("RUSTC_WRAPPER") and host_kache():
                env["RUSTC_WRAPPER"] = KACHE_BIN
            if not env.get("RUSTC_WRAPPER") and shutil.which("sccache"):
                env["RUSTC_WRAPPER"] = "sccache"
            done = threading.Event()
            if PREWARM:
                target = self.tree / "cmux-tui" / (os.environ.get("CARGO_TARGET_DIR") or "target") / self.out_dir()
                threading.Thread(target=PREWARMED.watch, args=([target / DAEMONS[d][0] for d in daemons], done),
                                 daemon=True, name="rust-live-prewarm").start()
            try:
                result = self.run_build(cargo_args(daemons, self.target), cwd=self.tree / "cmux-tui", env=env)
            finally:
                done.set()
        output = (result.stderr or "") + (result.stdout or "")
        return result.returncode == 0, output

    def out_dir(self) -> str:
        folder = "debug" if PROFILE == "dev" else PROFILE
        return f"{self.target}/{folder}" if self.target else folder

    def fetch(self, daemons: list[str], generation: Path) -> dict[str, Path]:
        """Copy each built daemon into its own folder for this build."""
        generation.mkdir(parents=True, exist_ok=True)
        built = {}
        for package in daemons:
            binary, shipped = DAEMONS[package]
            staged = self.incoming / shipped
            if self.host:
                rsh = " ".join(["ssh", *map(shlex.quote, ssh_options(self.state))])
                built_file = f"{self.remote}/target/{self.out_dir()}/{binary}"
                # Without its debug info the debug cmux-tui is 263 MB, not 614 (x86_64 Linux,
                # 2026-11-05), and rsync then sends only what changed against the last build here.
                strip = (f"objcopy --strip-debug {built_file} {built_file}.live 2>/dev/null"
                         f" || strip -S -o {built_file}.live {built_file}")
                result = run(["ssh", *ssh_options(self.state), self.host, strip])
                if result.returncode != 0:
                    raise RuntimeError(f"strip on {self.host}: {result.stderr.strip()}")
                source = f"{self.host}:{built_file}.live"
                # No -z: the delta is a few hundred KB, but zlib still reads all 263 MB, which took
                # 13.7 s of a 1 s copy (scripts/measure/rust-live-fetch.py, 2026-11-27).
                result = run(["rsync", "-e", rsh, source, str(staged)])
                if result.returncode != 0:
                    raise RuntimeError(f"rsync from {self.host}: {result.stderr.strip()}")
            else:
                target = self.tree / "cmux-tui" / (os.environ.get("CARGO_TARGET_DIR") or "target")
                staged = target / self.out_dir() / binary
            dest = generation / shipped
            try:
                # cargo replaces its output with a new file on the next build, so a link keeps this one.
                os.link(staged, dest)
            except OSError:
                shutil.copy2(staged, dest)
            dest.chmod(0o755)
            built[package] = dest
        return built


# ---------------------------------------------------------------- swapping


def executable_of(pid: int) -> Path | None:
    """The file process `pid` runs, or None. Linux: /proc. macOS: libproc's proc_pidpath, a system call
    (lsof, the fallback, took seconds on a loaded fleet Mac: it walks every open file of the process)."""
    try:
        # Linux names a file renamed over since the process started "PATH (deleted)", as an app's
        # owner's is right after a swap renames the new build over it; the owner still runs PATH's.
        exe = Path(os.readlink(f"/proc/{pid}/exe").removesuffix(" (deleted)"))
    except OSError:
        exe = None
        if sys.platform == "darwin":
            try:
                libproc = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True)
                buf = ctypes.create_string_buffer(4096)  # PROC_PIDPATHINFO_MAXSIZE
                if libproc.proc_pidpath(int(pid), buf, ctypes.sizeof(buf)) > 0:
                    exe = Path(os.fsdecode(buf.value))
            except (AttributeError, OSError):
                exe = None
        if exe is None:
            # lsof names the process's executable (its "txt" file) by full path.
            out = run(["lsof", "-a", "-p", str(pid), "-d", "txt", "-Fn"])
            names = [line[1:] for line in out.stdout.splitlines() if line.startswith("n/")]
            exe = Path(names[0]) if names else None
    return exe if exe and exe.is_absolute() and exe.is_file() else None


class Swapper:
    """Swaps a session's running daemons for new builds, keeping their work."""

    def __init__(self, session: str | None, sock: str | None, env: dict | None = None, state: Path | None = None):
        self.selector = (["--socket", sock] if sock else []) + (["--session", session] if session else [])
        self.sock = sock
        self.env = env
        self.previous: Path | None = None  # the last cmux-tui this loop swapped in
        # The owner's socket once an identify on it named the same pid `server status` did: the handoff's
        # waits then ask the daemon itself (a millisecond) instead of starting a CLI per poll.
        self.owner_sock: str | None = None
        # Where the last app handoff's time went, as monotonic marks (`handoff_trace`): the owner lookup,
        # the links, the SIGTERM, the old owner's exit, the app's drop, its ensure, the new owner's answer.
        self.marks: dict[str, float] = {}
        # An app's daemon file and the copy of what it held before the first swap. Kept in the state
        # folder, one marker per session/socket, so a watcher that died never takes a swapped file for
        # the app's, and a watcher on another session never restores this one's.
        self.state = state
        self.app_original: tuple[Path, Path] | None = None
        marker = self.marker()
        if marker and marker.is_file():
            try:
                saved = json.loads(marker.read_text())
                if saved.get("selector") == self.selector:
                    self.app_original = (Path(saved["file"]), Path(saved["copy"]))
            except (OSError, ValueError, KeyError):
                pass

    def marker(self) -> Path | None:
        if not self.state:
            return None
        key = hashlib.sha256(json.dumps(self.selector).encode()).hexdigest()[:12]
        return self.state / f"app-original-{key}.json"

    def cli(self, binary: Path, *words: str, timeout: float = 60,
            env: dict | None = None) -> subprocess.CompletedProcess:
        return run([str(terminal_cli(binary)), *self.selector, *words],
                   env=self.env if env is None else env, timeout=timeout)

    def restart_app_owner(self, target: Path, pid: int | None, timeout: float) -> subprocess.CompletedProcess:
        # The restart checks the state scope before taking over the socket.
        state_dir = owner_state_dir(pid) if pid is not None else None
        env = None
        if state_dir:
            env = dict(os.environ if self.env is None else self.env)
            env["CMUX_TUI_STATE_DIR"] = state_dir
        return self.cli(target, "--json", "server", "restart", timeout=timeout, env=env)

    def running_binary(self, cli: Path) -> Path | None:
        """The executable of the daemon running before the first swap, so a failed swap can
        put it back (`server status` names its pid)."""
        owner = self.owner(cli)
        return owner[1] if owner else None

    def owner(self, cli: Path, timeout: float = 60) -> tuple[int, Path] | None:
        """The running owner's pid and executable, from `server status`; None when none answers in
        `timeout` seconds. Once the owner's socket is known (`owner_sock`), its own `identify` names the pid,
        a millisecond: `server status` is a CLI start of a debug cmux-tui, and on macOS the executable then
        came from lsof, together 2.7 s of a 7.1 s swap p50 (dev-loop-ceiling step 2e5202168283826e8d6f9ade,
        a fleet Mac at load 12.6)."""
        if self.owner_sock:
            pid = self.identify_pid(self.owner_sock, min(timeout, 1.0))
            exe = executable_of(pid) if pid else None
            if pid and exe:
                return pid, exe
        try:
            # JSON: the text form pads its columns (`pid         4242`), and its layout is not a contract.
            status = self.cli(cli, "--json", "server", "status", timeout=max(timeout, 0.1))
        except subprocess.TimeoutExpired:
            return None
        match = re.search(r'"pid"\s*:\s*(\d+)', status.stdout)
        if not match:
            return None
        pid = match.group(1)
        if self.owner_sock is None:
            sock = re.search(r'"socket"\s*:\s*"([^"]+)"', status.stdout)
            sock = sock.group(1) if sock else self.sock
            if sock and self.identify_pid(sock, 1.0) == int(pid):
                self.owner_sock = sock
        exe = executable_of(int(pid))
        return (int(pid), exe) if exe else None

    @staticmethod
    def identify_pid(sock: str, timeout: float) -> int | None:
        """The pid of the daemon answering on `sock`, or None (none answers in `timeout`)."""
        try:
            pid = request(Path(sock), {"cmd": "identify"}, timeout=max(timeout, 0.01)).get("pid")
            return int(pid) if pid is not None else None
        except (OSError, RuntimeError, ValueError, TypeError):
            return None

    def owner_pid(self, cli: Path, timeout: float) -> int | None:
        """The answering owner's pid: from its socket when known, else from `server status`."""
        if self.owner_sock:
            return self.identify_pid(self.owner_sock, min(timeout, 0.5))
        owner = self.owner(cli, timeout=timeout)
        return owner[0] if owner else None

    @staticmethod
    def place(source: Path, dest: Path) -> None:
        """`dest` names the same file as `source`: a hard link (no bytes move), else a copy (another volume).
        Nothing here writes a file in place: every change is a new file renamed over a name, so a link is a
        copy that costs nothing (a debug cmux-tui is 614 MB: two copies per handoff were most of it)."""
        dest.unlink(missing_ok=True)
        try:
            os.link(source, dest)
        except OSError as error:
            print(f"rust-live: place copies {source} -> {dest} ({error})", file=sys.stderr)
            shutil.copy2(source, dest)

    @staticmethod
    def swap_in(staged: Path, target: Path) -> None:
        """`staged` takes `target`'s name in one step. Linux: an exchange (renameat2 RENAME_EXCHANGE), then
        the old file's name goes: ext4 renaming a file over another (auto_da_alloc) first writes out every
        page of the new build still in memory, 0.33 s p50 of a 0.52 s handoff for a 1 GB debug cmux-tui
        (fleet, 8 vCPU, load 4); an exchange does not. Elsewhere, or where the volume has no exchange: a rename."""
        if sys.platform.startswith("linux"):
            try:
                libc = ctypes.CDLL(None, use_errno=True)
                at_fdcwd, rename_exchange = -100, 2
                if libc.renameat2(at_fdcwd, os.fsencode(staged), at_fdcwd, os.fsencode(target), rename_exchange) == 0:
                    staged.unlink()  # now the old build's name; `before` and the build folder keep the file
                    return
            except (AttributeError, OSError):
                pass  # a libc without renameat2 (before glibc 2.28)
        os.replace(staged, target)

    @staticmethod
    def app_file(exe: Path) -> Path | None:
        """The file a cmux app runs its daemon from, when `exe` is in an app's bin folder (the real
        file: `cmux-tui` there is a link to `cmux`, and both must stay one build). A link into an app's
        bin folder (launchd runs ~/.local/bin/acpmux) is the app's file too."""
        real = exe.resolve()
        return real if APP_BIN in str(real) or APP_BIN in str(exe) else None

    @staticmethod
    def installed_app(target: Path) -> bool:
        """True when `target` is in an app a person installed (/Applications, ~/Applications). Swapping a file
        in its bundle breaks the app's code seal, the app then refuses its own daemon (untrustedExecutable)
        and shows \"background service stopped\". A `cmux app try` copy or a
        side instance is the place to swap."""
        roots = ("/Applications/", str(Path.home() / "Applications") + "/")
        return str(target).startswith(roots)

    def built_by_us(self, exe: Path) -> bool:
        return bool(self.state) and (self.state / "builds") in exe.resolve().parents

    def hand_back(self, target: Path, owner: tuple[int, Path]) -> None:
        """The daemon runs a build this tool made (an app's refuses it, or the CLI cannot connect): restart it
        from the app's own file (`<app>/cmux daemon restart --session S`), SIGTERM if that fails, then check
        that the next owner runs `target` and answers a status call. RuntimeError when it does not."""
        pid = owner[0]
        try:
            result = run([str(target), "daemon", "restart", *self.selector], env=self.env, timeout=60)
            ok = result.returncode == 0
        except (subprocess.TimeoutExpired, OSError):
            ok = False
        if not ok:
            self.terminate_owner(target, pid)
        if self.wait_for_new_owner(target, pid) is None:
            raise RuntimeError(f"the daemon still runs a rust-live build; run `{target} daemon restart` yourself")
        again = self.owner(target, timeout=APP_OWNER_SECS)
        if not again or again[1].resolve() != target.resolve():
            raise RuntimeError(f"{target} is the app's own build again, but its daemon is not from it; run stop again")

    def app_handoff(self, new: Path, pid: int, target: Path) -> None:
        """Swaps an app's daemon the way the app hands off its own: `new` renamed over `target`, then
        SIGTERM to the owner (`pid`), whose terminal hosts stay for the next owner; the app's
        reconnect runs `server ensure` from `target`, with its own install key. A new owner that
        does not answer in APP_OWNER_SECS puts the file that was there back."""
        if self.app_original is None or self.app_original[0] != target:
            marker = self.marker()
            keep = (marker.with_suffix("") if marker else Path(tempfile.mkdtemp(prefix="rust-live-app-"))) / target.name
            keep.parent.mkdir(parents=True, exist_ok=True)
            self.place(target, keep)
            self.app_original = (target, keep)
            if marker:
                marker.write_text(json.dumps({"selector": self.selector, "file": str(target), "copy": str(keep)}) + "\n")
        before = target.with_name(f".{target.name}.rust-live-before")
        staged = target.with_name(f".{target.name}.rust-live")
        self.marks["keep"] = time.monotonic()
        self.place(target, before)
        self.marks["before_placed"] = time.monotonic()
        self.place(new, staged)
        self.marks["staged_placed"] = time.monotonic()
        staged.chmod(0o755)
        self.swap_in(staged, target)  # the running owner keeps the file it mapped
        self.marks["linked"] = time.monotonic()
        if self.owner_takes_over(pid):
            # RFD 0082 path 8: `server restart` starts the new owner beside the old one and
            # hands over the listener and the session.
            restart = self.restart_app_owner(target, pid, timeout=APP_OWNER_SECS)
            self.marks["takeover"] = time.monotonic()
            if restart.returncode == 0 and (self.owner_pid(target, timeout=APP_OWNER_SECS) or pid) != pid:
                self.marks["new_answered"] = time.monotonic()
                before.unlink(missing_ok=True)
                return
            os.replace(before, target)  # the old owner kept the session: only the file goes back
            raise RuntimeError(f"server restart did not take over from {pid}: "
                               f"{(restart.stderr or restart.stdout).strip()[:200]}; {target} is back as it was")
        # The app starts the successor with its own launch configuration.
        self.terminate_owner(new, pid)
        self.marks["sigterm"] = time.monotonic()
        if self.wait_for_new_owner(new, pid) is None:
            os.replace(before, target)  # the app's next ensure runs the build that ran before
            late = self.owner(target, timeout=10)
            if late and late[0] != pid:
                # An owner that came up after the last poll runs the new build, and while it answers the
                # app's ensure starts nothing: hand off once more, to the file that is back.
                self.handoff_to_file(late[0], target)
            elif late and self.built_by_us(late[1]):
                self.hand_back(target, late)
            raise RuntimeError(f"no new daemon answered {APP_OWNER_SECS} s after the handoff; {target} is back as it was")
        before.unlink(missing_ok=True)

    def owner_takes_over(self, pid: int) -> bool:
        """Whether the CLI can take over without losing the app's launch configuration."""
        sock = self.owner_sock or self.sock
        if not sock:
            return False
        try:
            caps = request(Path(sock), {"cmd": "identify"}, timeout=1.0).get("capabilities") or []
        except (OSError, RuntimeError, ValueError, TypeError):
            return False
        if "daemon-takeover-v1" not in caps:
            return False
        # The app passes its install key through a private descriptor. CLI restart carries argv and
        # selected environment values, so it cannot pass that key to the successor. Let the app
        # launch the successor when the old owner received a key or its launch cannot be read.
        try:
            command = run(["ps", "-ww", "-p", str(pid), "-o", "command="], timeout=1)
        except (OSError, subprocess.TimeoutExpired):
            return False
        args = command.stdout.split()
        key_flags = {"--owner-install-key-fd", "--owner-install-key-stdin"}
        return command.returncode == 0 and bool(args) and key_flags.isdisjoint(args)

    def handoff_to_file(self, pid: int, target: Path) -> int | None:
        """SIGTERM to the owner `pid`; the app's reconnect starts the next one from `target`. Returns
        the next owner's pid, or None when none answered in APP_OWNER_SECS."""
        self.terminate_owner(target, pid)
        return self.wait_for_new_owner(target, pid)

    def terminate_owner(self, cli: Path, pid: int) -> None:
        """SIGTERM to `pid` only while it is still the session's owner: the copies before this can take
        seconds, and a pid that exited in that time can belong to another process (or the app's next
        owner) by now."""
        if self.owner_pid(cli, timeout=10) != pid:
            return
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            pass

    def wait_for_new_owner(self, cli: Path, old: int) -> int | None:
        # APP_OWNER_SECS bounds only a no-show: the wait ends the moment the next owner answers.
        deadline = time.monotonic() + APP_OWNER_SECS
        while time.monotonic() < deadline:
            if "old_exited" not in self.marks and not Path(f"/proc/{old}").exists() and Path("/proc/self").exists():
                self.marks["old_exited"] = time.monotonic()
            pid = self.owner_pid(cli, timeout=deadline - time.monotonic())
            if pid is not None and pid != old:
                self.marks["new_answered"] = time.monotonic()
                return pid
            time.sleep(0.01)
        return None

    def handoff_trace(self) -> dict:
        """Seconds between the last handoff's marks, in the order they happened (a mark a host cannot
        see, such as the old owner's exit without /proc, is left out)."""
        marks = sorted(self.marks.items(), key=lambda kv: kv[1])
        return {f"{a}->{b}": round(tb - ta, 4) for (a, ta), (b, tb) in zip(marks, marks[1:])}

    def restore_app(self) -> str | None:
        """Puts the app's own daemon file back and hands the daemon back to it (`stop`)."""
        if self.app_original is None:
            return None
        target, keep = self.app_original
        if not keep.is_file():
            return None
        owner = self.owner(target)
        staged = target.with_name(f".{target.name}.rust-live")
        self.place(keep, staged)
        os.replace(staged, target)
        if owner and self.built_by_us(owner[1]) and self.app_file(owner[1]) != target:
            # A daemon left running from a rust-live build folder (the old swap): back to the app's own file.
            self.hand_back(target, owner)
        # Only this app's owner hands off: one running from somewhere else is not the swapped build.
        elif owner and self.app_file(owner[1]) == target and self.handoff_to_file(owner[0], target) is None:
            # The file is the app's own again, but its daemon still runs the swapped build (or none
            # answers): the marker stays, so the next `stop` hands off again.
            raise RuntimeError(f"{target} is the app's own build again, but no daemon from it answered "
                               f"{APP_OWNER_SECS} s after the handoff; run stop again")
        marker = self.marker()
        if marker:
            marker.unlink(missing_ok=True)
        self.app_original = None
        return str(target)

    def swap(self, built: dict[str, Path]) -> dict:
        steps: dict = {}
        # A swap of one daemon runs it beside the other's older build: name the n/n-1 verdict it swaps under.
        if len(built) == 1:
            steps["skew"] = skew_verdict(os.environ.get("CMUX_ACPMUX_SKEW_REPORT"))
        if "cmux-tui" in built:
            new = built["cmux-tui"]
            t0 = time.monotonic()
            self.marks = {"start": t0}
            # `server status` from the build that already ran (warm pages; macOS assessed it once), not the new one.
            owner = self.owner(self.previous if self.previous and self.previous.is_file() else new)
            target = self.app_file(owner[1]) if owner else None
            if target and self.installed_app(target):
                raise RuntimeError(f"{target} is in an installed app: a swapped file breaks its code seal and the app "
                                   "refuses its daemon. Nothing was changed. Run `cmux app try .` and `live start --rust` "
                                   "against that copy")
            # A Team-signed app runs only its team's builds (AcpmuxDaemonLauncher's strict check): an ad-hoc
            # build in its bin folder is refused at every launch, and the app is left with no daemon.
            refusal = team_refusal(new, target) if owner and target else None
            if refusal:
                raise RuntimeError(refusal)
            self.marks["owner_found"] = time.monotonic()
            if PREWARM:
                # The new build's first exec (its macOS scan), apart from the restart: started when cargo wrote it.
                steps["first_exec"] = PREWARMED.first_exec(new)
                self.marks["first_exec"] = time.monotonic()
            if self.previous is None:
                self.previous = owner[1] if owner else None
            if owner and target:
                self.app_handoff(new, owner[0], target)
                steps["cmux-tui"] = "app handoff"
                steps["cmux-tui_secs"] = round(time.monotonic() - t0, 3)
                steps["trace"] = self.handoff_trace()
                self.previous = new
                return self.swap_acpmux(built, steps)
            restart = self.cli(new, "server", "restart")
            self.marks["restarted"] = time.monotonic()
            if restart.returncode == 0:
                steps["cmux-tui"] = "server restart"
            else:
                # A build without `server restart` (before cmux#36313): the same two steps.
                stop = self.cli(new, "server", "stop")
                if stop.returncode != 0 and "not_running" not in stop.stdout + stop.stderr:
                    raise RuntimeError(f"server stop: {(stop.stderr or stop.stdout).strip()}")
                ensure = self.cli(new, "server", "ensure")
                if ensure.returncode != 0:
                    # Never leave the session without a daemon: the last build that ran goes back.
                    back = self.cli(self.previous, "server", "ensure") if self.previous else None
                    raise RuntimeError(f"server ensure: {(ensure.stderr or ensure.stdout).strip()}"
                                       + ("; the previous build is back" if back and back.returncode == 0 else ""))
                steps["cmux-tui"] = "server stop + ensure"
            steps["cmux-tui_secs"] = round(time.monotonic() - t0, 3)
            # Where the swap's time went (owner lookup, then the new build's first runs): a new executable's
            # first exec on macOS waits for its malware scan, about 5 ms per MB (scripts/measure/macos-first-exec.sh).
            self.marks["done"] = time.monotonic()
            steps["trace"] = self.handoff_trace()
            try:
                steps["cmux-tui_bytes"] = new.stat().st_size
            except OSError:
                pass
            self.previous = new
        return self.swap_acpmux(built, steps)

    def swap_acpmux(self, built: dict[str, Path], steps: dict) -> dict:
        if "acpmux" in built:
            t0 = time.monotonic()
            result = run([str(built["acpmux"]), "daemon", "restart"], env=self.env, timeout=60)
            if result.returncode != 0:
                raise RuntimeError(f"acpmux daemon restart: {(result.stderr or result.stdout).strip()}")
            steps["acpmux"] = "daemon restart"
            steps["acpmux_secs"] = round(time.monotonic() - t0, 3)
        return steps


def app_bundle(path: Path) -> Path | None:
    """The .app folder `path` is inside, or None."""
    for parent in path.parents:
        if parent.suffix == ".app" and (parent / "Contents").is_dir():
            return parent
    return None


def app_team(app: Path) -> str | None:
    """The Apple Team ID the app's main executable is validly signed by; None for an ad-hoc (DEV) app."""
    import plistlib
    try:
        with open(app / "Contents" / "Info.plist", "rb") as f:
            name = plistlib.load(f).get("CFBundleExecutable")
    except (OSError, ValueError):
        return None
    return code_team(app / "Contents" / "MacOS" / name) if name else None


def code_team(path: Path) -> str | None:
    """The Team ID `path` is validly signed by (`codesign -v --strict`), or None: ad-hoc, unsigned or invalid."""
    if sys.platform != "darwin":
        return None
    try:
        verify = run(["codesign", "-v", "--strict", str(path)], timeout=120)
        if verify.returncode != 0:
            return None
        shown = run(["codesign", "-dv", "--verbose=2", str(path)], timeout=60)
    except (OSError, subprocess.TimeoutExpired):
        return None
    match = re.search(r"^TeamIdentifier=(\S+)$", shown.stderr, re.M)
    team = match.group(1) if match else None
    return team if team and team != "not set" else None


def team_refusal(new: Path, target: Path, team_of=code_team, app_team_of=app_team) -> str | None:
    """Why `new` must not take `target`'s place in its app, or None when it may.

    The rule is the app's own (AcpmuxServerPeer.executableSignedByAppTeam, checked at every daemon
    launch): a Team-signed app starts only a binary validly signed by the same team. An ad-hoc build
    renamed into its bin folder makes every launch fail with untrustedExecutable until the file is put
    back (2026-12-06: twelve minutes without a daemon and the "background service stopped" banner).
    `cmux app try` refuses the same swap (cmux#72151). A DEV app (ad-hoc) takes any build."""
    app = app_bundle(target)
    if app is None:
        return None
    team = app_team_of(app)
    if team is None:
        return None
    built = team_of(new)
    if built == team:
        return None
    signed = f"signed by team {built}" if built else "ad-hoc signed"
    return (f"refused: {app.name} is signed by team {team} and runs only that team's builds, but this build is "
            f"{signed}, so the app could not start its daemon from it. {target} is unchanged. Run the loop "
            f"against a DEV (ad-hoc) app's daemon, or build with the team's signing identity.")


def skew_verdict(path: str | None) -> dict | None:
    """The n/n-1 report scripts/cmux-next/acpmux-skew-matrix.py wrote (old acpmux with new cmux and the reverse,
    one real prompt each): {"ok": 0|1, "pass": P, "total": T}, or None when there is none to read."""
    if not path:
        return None
    try:
        report = json.loads(Path(path).read_text())
        return {"ok": int(report["ok"]), "pass": int(report["pass"]), "total": int(report["total"])}
    except (OSError, ValueError, KeyError, TypeError):
        return None


# ---------------------------------------------------------------- the loop


@dataclass
class Loop:
    tree: Path
    state: Path
    builder: Builder
    swapper: Swapper
    on_swap: object = None  # called with each record (measure)
    only: tuple = tuple(DAEMONS)  # the daemons this loop may swap (measure: cmux-tui alone)
    stop_event: threading.Event = field(default_factory=threading.Event)
    watching: threading.Event = field(default_factory=threading.Event)  # set after the first scan

    def __post_init__(self):
        self.root = self.tree / "cmux-tui"
        self.graph = Graph.load(self.root)
        self.generation = 0
        self.load_outside()

    def load_outside(self) -> None:
        """What the build reads outside cmux-tui/ (the builder sends it), and the part of it a save
        changes: not path-dependency crates or submodules, whole trees sent once. An edit to a design
        token or a schema the daemon embeds rebuilds and swaps like a saved .rs."""
        deps = outside_path_deps(self.root)
        self.builder.outside = outside_inputs(self.tree, deps)
        skip = set(deps) | set(submodules(self.tree))
        self.outside = [e for e in self.builder.outside if e not in skip]

    def scan(self) -> dict[str, int]:
        """scan(cmux-tui/), and each outside input as `../<path from the repo root>`."""
        found = scan(self.root)
        for entry in self.outside:
            path = self.tree / entry
            if path.is_dir():
                found.update({f"../{entry}/{rel}": mtime for rel, mtime in scan_all(path).items()})
            else:
                try:
                    found[f"../{entry}"] = path.stat().st_mtime_ns
                except OSError:
                    pass
        return found

    def restat(self, found: dict[str, int], paths: list[str]) -> dict[str, int]:
        """`found` with `paths` (keys of `scan`, relative to cmux-tui/) stat'ed again; a path gone is dropped."""
        later = dict(found)
        for rel in paths:
            try:
                later[rel] = os.stat(self.root / rel).st_mtime_ns
            except OSError:
                later.pop(rel, None)
        return later

    def record(self, entry: dict) -> None:
        self.state.mkdir(parents=True, exist_ok=True)
        (self.state / "last.json").write_text(json.dumps(entry, indent=2) + "\n")
        with open(self.state / "history.jsonl", "a") as history:
            history.write(json.dumps(entry) + "\n")
        if entry.get("outcome") == "swapped" and not self.on_swap:
            live_frames.built("rust", tree=self.tree)  # the chat's frames show the swapped daemon, not the save
        if self.on_swap:
            self.on_swap(entry)

    def prune(self) -> None:
        builds = sorted((self.state / "builds").glob("*"), key=lambda p: p.stat().st_mtime)
        rollback = self.swapper.previous.parent if self.swapper.previous else None
        for old in builds[:-KEEP_BUILDS]:
            if old == rollback:
                continue  # the cmux-tui a failed swap goes back to, however many acpmux builds came since
            shutil.rmtree(old, ignore_errors=True)  # only folders this loop made

    def once(self, changed: list[str], removed: list[str], saved_at: float, detected_at: float) -> dict:
        if any(p.endswith("Cargo.toml") for p in changed + removed):
            self.graph = Graph.load(self.root)  # a new crate or path dependency
            self.load_outside()
        daemons, packages = self.graph.daemons_for(changed + removed)
        daemons = [d for d in daemons if d in self.only]
        entry: dict = {
            "saved_at": round(saved_at, 3), "files": (changed + removed)[:20], "packages": packages,
            "daemons": daemons, "build_host": self.builder.host or "here",
            "detect_secs": round(detected_at - saved_at, 3),
        }
        if not daemons:
            entry.update(outcome="skipped", reason="no daemon reaches the changed crates")
            return entry
        t = time.time()
        self.builder.sync(changed, removed)
        entry["sync_secs"] = round(time.time() - t, 3)
        t = time.time()
        ok, output = self.builder.build(daemons)
        entry["build_secs"] = round(time.time() - t, 3)
        # The crates this build compiled (cargo's "Compiling NAME vX" lines): an edit that reaches more
        # than the edited crate and its dependents is a settings mismatch, not the front end.
        entry["compiled"] = re.findall(r"^\s*Compiling (\S+) v", output, re.M)
        if not ok:
            errors = [line for line in output.splitlines() if line.startswith(("error", "warning: build failed"))]
            entry.update(outcome="build_failed", errors=errors[:10] or output.strip().splitlines()[-10:])
            return entry
        self.generation += 1
        t = time.time()
        stamp = time.strftime("%Y%m%dT%H%M%S", time.gmtime())
        built = self.builder.fetch(daemons, self.state / "builds" / f"{stamp}-{self.generation}")
        entry["transfer_secs"] = round(time.time() - t, 3)
        entry["bytes"] = sum(p.stat().st_size for p in built.values())
        if self.stop_event.is_set():
            entry.update(outcome="stopped", reason="the loop was stopped during the build")
            return entry
        t = time.time()
        entry["swap"] = self.swapper.swap(built)
        swapped_at = time.time()
        entry["swap_secs"] = round(swapped_at - t, 3)
        entry["swapped_at"] = round(swapped_at, 3)
        entry["save_to_swapped_secs"] = round(swapped_at - saved_at, 3)
        entry["binaries"] = {k: str(v) for k, v in built.items()}
        entry["outcome"] = "swapped"
        self.prune()
        return entry

    def keys_for(self, paths: list[str]) -> list[str]:
        """The `scan` keys of the files a file event names (an event for anything else is dropped)."""
        keys = []
        for path in paths:
            for base, prefix in self.event_roots:
                if not path.startswith(base + os.sep):
                    continue
                rel = path[len(base) + 1:]
                parts = rel.split(os.sep)
                if any(p in SKIPPED_DIRS or p.startswith(".") for p in parts[:-1]):
                    break
                if not prefix:
                    if parts[-1].endswith(WATCHED_SUFFIXES) or parts[-1] in WATCHED_NAMES:
                        keys.append(rel)
                    break
                keys.append(f"../{prefix}/{rel}" if rel else f"../{prefix}")
                break
        return sorted(set(keys))

    def watch_events(self) -> "FileEvents | None":
        """File events for cmux-tui/ and every outside input, or None (the loop polls)."""
        roots: list[tuple[str, str]] = []
        for entry in self.outside:
            path = self.tree / entry
            # A file's own event names it: its folder is watched, and only that path maps to its key.
            roots.append((os.path.realpath(path if path.is_dir() else path.parent), entry if path.is_dir() else ""))
        self.event_files = {os.path.realpath(self.tree / e): f"../{e}" for e in self.outside if not (self.tree / e).is_dir()}
        self.event_roots = sorted([(os.path.realpath(self.root), ""), *[(b, p) for b, p in roots if p]],
                                  key=lambda bp: -len(bp[0]))
        folders = [self.root, *[Path(b) for b, _ in roots]]
        return FileEvents.start(folders)

    def event_keys(self, paths: list[str]) -> list[str]:
        return sorted(set(self.keys_for(paths)) | {self.event_files[p] for p in paths if p in self.event_files})

    def run(self) -> None:
        log(f"watching {self.root} (build: {self.builder.host or 'here'})")
        events = self.watch_events()  # before the first scan: a save after it is an event
        files = self.scan()  # before the sync: a save during a slow first sync is still seen
        check_out_submodules(self.tree, self.builder.outside or [])
        self.builder.sync([], [])
        self.watching.set()
        (self.state / "watch.ready").write_text(f"{os.getpid()}\n")
        last_scan = time.monotonic()
        while not self.stop_event.is_set():
            if events is None:
                time.sleep(POLL_SECS)
                now = self.scan()
            else:
                paths = events.take(EVENT_WAIT_SECS)
                if paths is None or time.monotonic() - last_scan > RESCAN_SECS:
                    # A dropped event, or the safety net: the whole tree, as polling reads it.
                    now, last_scan = self.scan(), time.monotonic()
                else:
                    now = self.restat(files, self.event_keys(paths)) if paths else files
            changed, removed = changes(files, now)
            if not (changed or removed):
                continue
            if events is not None:
                # An editor's save can be several writes: settle on the events, not a fixed wait. The
                # changed files are stat'ed again once no event came for EVENT_SETTLE_SECS.
                while True:
                    more = events.take(EVENT_SETTLE_SECS)
                    keys = self.event_keys(more) if more else []
                    if more is None:
                        later = self.scan()
                    elif keys:  # another write to a watched file: wait again (other paths' events do not count)
                        changed = sorted(set(changed) | set(keys))
                        later = self.restat(now, keys)
                    else:
                        later = self.restat(now, changed)
                    if later == now and not keys:
                        break
                    now = later
            else:
                # Polling: wait for the writes to settle. Only the changed files are looked at again (a
                # stat each), not the tree: a whole scan is 13,000 files, 0.4 s on a loaded 8 vCPU lane VM,
                # and it was a second scan on every save (the daemon loop's fs_event stage, 459 ms against a
                # 12 ms floor on a fleet Mac). A file saved meanwhile is the next scan's.
                while True:
                    time.sleep(SETTLE_SECS)
                    later = self.restat(now, changed)
                    if later == now:
                        break
                    now = later
            changed, removed = changes(files, now)
            files = now
            if not (changed or removed):
                continue
            saved_at = max((now[p] for p in changed if p in now), default=time.time_ns()) / 1e9
            detected_at = time.time()
            try:
                entry = self.once(changed, removed, saved_at, detected_at)
            except Exception as error:  # noqa: BLE001 - one bad save must not end the loop
                entry = {"saved_at": round(saved_at, 3), "files": changed[:20], "outcome": "failed",
                         "error": str(error)}
            log(summary(entry))
            self.record(entry)
            # Edits saved during that build are picked up by the next scan.


def summary(entry: dict) -> str:
    when = time.strftime("%H:%M:%SZ", time.gmtime(entry.get("saved_at", 0)))
    files = ", ".join(entry.get("files") or []) or "?"
    if entry.get("outcome") != "swapped":
        reason = entry.get("reason") or entry.get("error") or "; ".join(entry.get("errors") or [])
        return f"save at {when} ({files}): {entry.get('outcome')}: {reason}"
    parts = [f"{k[:-5]} {entry[k]:.2f}" for k in ("detect_secs", "sync_secs", "build_secs", "transfer_secs", "swap_secs")
             if k in entry]
    return (f"save at {when} ({files}): swapped {', '.join(entry['daemons'])} in "
            f"{entry['save_to_swapped_secs']:.2f} s from the save ({', '.join(parts)} s)")


# ---------------------------------------------------------------- commands


def pid_file(state: Path) -> Path:
    return state / "watch.pid"


def running_pid(state: Path) -> int | None:
    """The recorded watcher, only while that pid is still this script."""
    try:
        pid = int(pid_file(state).read_text().split()[0])
    except (OSError, ValueError, IndexError):
        return None
    out = run(["ps", "-o", "command=", "-p", str(pid)])
    return pid if "rust-live.py" in out.stdout and "--foreground" in out.stdout else None


def command_start(args) -> int:
    tree = checkout(args.worktree)
    state = state_dir()
    state.mkdir(parents=True, exist_ok=True)
    if args.foreground:
        return run_watcher(args, tree, state)
    # One `start` at a time: the check, the spawn and the wait for the watcher are one step.
    with open(state / "start.lock", "w") as start_lock:
        fcntl.flock(start_lock, fcntl.LOCK_EX)
        return spawn_watcher(args, tree, state)


def spawn_watcher(args, tree: Path, state: Path) -> int:
    if (pid := running_pid(state)) and not args.foreground:
        watched = pid_file(state).read_text().split(maxsplit=1)[1].strip()
        print(f"rust-live: already watching {watched} (pid {pid}); `cmux live stop --rust` stops it")
        return 0
    if not args.foreground:
        argv = [sys.executable, str(Path(__file__).resolve()), "start", "--foreground", "--worktree", str(tree)]
        for flag in ("build_host", "target", "session", "socket"):
            if getattr(args, flag):
                argv += [f"--{flag.replace('_', '-')}", getattr(args, flag)]
        ready = state / "watch.ready"
        ready.unlink(missing_ok=True)
        with open(state / "watch.log", "ab") as out:
            log_start = out.tell()
            proc = subprocess.Popen(argv, stdout=out, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                                    start_new_session=True)
        # Say "watching" only once it is: the crate graph read and the first sync to a build host done.
        deadline = time.monotonic() + START_TIMEOUT_SECS
        while proc.poll() is None and time.monotonic() < deadline:
            if ready.is_file() and ready.read_text().strip() == str(proc.pid):
                break
            time.sleep(0.1)
        if proc.poll() is not None:
            with open(state / "watch.log", "rb") as log_file:
                log_file.seek(log_start)
                tail = log_file.read().decode(errors="replace").strip().splitlines()[-10:]
            print("rust-live: the watcher could not start:\n  " + "\n  ".join(tail), file=sys.stderr)
            return 1
        if not ready.is_file():
            print(f"rust-live: still setting up after {START_TIMEOUT_SECS} s (pid {proc.pid}); "
                  f"see {state / 'watch.log'}")
            return 0
        where = args.build_host or "this machine"
        print(f"rust-live: watching {tree}/cmux-tui; a saved .rs swaps the running daemon "
              f"(builds on {where}; log {state / 'watch.log'}). `cmux live status` shows the last swap.")
        return 0
    return run_watcher(args, tree, state)


def run_watcher(args, tree: Path, state: Path) -> int:
    # The watcher holds watch.lock while it lives, so a second one (a racing `start`, or a
    # `--foreground` run by hand) exits instead of building and swapping on the same saves.
    lock = open(state / "watch.lock", "w")  # noqa: SIM115 - held until the process ends
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        print("rust-live: another watcher already runs for this state folder; `cmux live stop --rust` stops it")
        return 1
    pid_file(state).write_text(f"{os.getpid()} {tree}\n")
    builder = Builder(tree, state, args.build_host, args.target)
    loop = Loop(tree, state, builder, Swapper(args.session, args.socket, state=state))
    signal.signal(signal.SIGTERM, lambda *_: loop.stop_event.set())
    try:
        loop.run()
    except KeyboardInterrupt:
        pass
    except subprocess.CalledProcessError as error:
        detail = (error.stderr or "").strip().splitlines()[-1:] or [f"exit {error.returncode}"]
        print(f"rust-live: `{' '.join(map(str, error.cmd[:1] + error.cmd[-1:]))}` failed: {detail[0]}")
        return 1
    except RuntimeError as error:
        print(f"rust-live: {error}")
        return 1
    finally:
        # An app's daemon file goes back to the app's own build, and so does its daemon (hosts kept).
        try:
            restored = loop.swapper.restore_app()
        except RuntimeError as error:
            print(f"rust-live: {error}", file=sys.stderr)
            return 1
        if restored:
            print(f"rust-live: {restored} is the app's own build again, and its daemon too")
    return 0


def restore_left_apps(state: Path) -> int:
    """Hands every app daemon a watcher left swapped (its marker is still there: the watcher's own
    restore timed out, or it died) back to the app's own build. 0 when none is left."""
    failed = 0
    for marker in sorted(state.glob("app-original-*.json")):
        try:
            selector = json.loads(marker.read_text())["selector"]
        except (OSError, ValueError, KeyError):
            continue
        named = dict(zip(selector[::2], selector[1::2]))
        swapper = Swapper(named.get("--session"), named.get("--socket"), state=state)
        try:
            restored = swapper.restore_app()
        except RuntimeError as error:
            print(f"rust-live: {error}", file=sys.stderr)
            failed += 1
            continue
        if restored:
            print(f"rust-live: {restored} is the app's own build again, and its daemon too")
    return 1 if failed else 0


def command_stop(_args) -> int:
    state = state_dir()
    pid = running_pid(state)
    if pid is None:
        if any(state.glob("app-original-*.json")):
            return restore_left_apps(state)
        safe_print("rust-live: not watching")
        return 0
    os.kill(pid, signal.SIGTERM)
    # It ends after the build under way, if any (and swaps nothing more); wait so no second loop starts.
    deadline = time.monotonic() + 120
    while time.monotonic() < deadline and running_pid(state) == pid:
        time.sleep(0.1)
    if running_pid(state) == pid:
        # Still finishing a build; it swaps nothing more. Its pid file stays, so no second loop starts.
        safe_print(f"rust-live: pid {pid} is finishing its build and then ends; it will swap nothing more")
        return 0
    pid_file(state).unlink(missing_ok=True)
    safe_print(f"rust-live: stopped watching (pid {pid}); the daemon keeps the last build it swapped in")
    # The watcher puts an app's daemon back on its way out; a marker it left means that did not finish.
    return restore_left_apps(state)


def command_status(args) -> int:
    state = state_dir()
    pid = running_pid(state)
    last = None
    try:
        last = json.loads((state / "last.json").read_text())
    except (OSError, ValueError):
        pass
    if args.if_used and pid is None and last is None:
        return 0
    if args.json:
        print(json.dumps({"watching": pid is not None, "pid": pid, "last": last}, indent=2))
        return 0
    tree = pid_file(state).read_text().split(maxsplit=1)[1].strip() if pid else None
    print(f"Rust live: watching {tree} (pid {pid})" if pid else "Rust live: not watching")
    print(f"  last swap: {summary(last)}" if last else "  last swap: none yet")
    return 0


# ---------------------------------------------------------------- measuring


def request(sock: Path, payload: dict, timeout: float = 10.0) -> dict:
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
        conn.settimeout(timeout)
        conn.connect(str(sock))
        conn.sendall((json.dumps(payload) + "\n").encode())
        buf = b""
        while not buf.endswith(b"\n"):
            chunk = conn.recv(65536)
            if not chunk:
                break
            buf += chunk
    response = json.loads(buf)
    if response.get("ok") is not True:
        raise RuntimeError(f"{payload.get('cmd')}: {response}")
    return response.get("data") or {}


def wait_until(what: str, deadline: float, probe):
    last = None
    while time.monotonic() < deadline:
        try:
            value = probe()
        except (OSError, RuntimeError, ValueError) as error:
            last, value = error, None
        if value:
            return value
        time.sleep(0.02)
    raise TimeoutError(f"{what}: timed out (last: {last})")


def shell_pid(screen: str, tag: str) -> int | None:
    for line in reversed(screen.splitlines()):
        line = line.strip()
        if line.startswith(f"{tag}=") and line[len(tag) + 1:].isdigit():
            return int(line[len(tag) + 1:])
    return None


def host_pids(state: Path) -> dict[str, int]:
    found: dict[str, int] = {}
    for path in state.rglob("*.json"):
        try:
            record = json.loads(path.read_text())
        except (OSError, ValueError):
            continue
        if isinstance(record, dict) and "host_pid" in record:
            found[str(record.get("terminal_id") or record.get("id") or path.stem)] = int(record["host_pid"])
    return found


class MeasureApp:
    """The app side of `measure --app`: one connection to the daemon held open, and on its drop the app's
    reconnect (50 ms, then `server ensure` from the app's file until one answers, as DaemonConnection
    and its endpoint provider do)."""

    def __init__(self, app_file: Path, swapper: "Swapper"):
        self.file, self.swapper = app_file, swapper
        self.stopped = threading.Event()
        self.conn: socket.socket | None = None
        self.thread = threading.Thread(target=self.run, daemon=True, name="rust-live-measure-app")
        self.connect()
        self.thread.start()

    def connect(self) -> None:
        conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        conn.connect(str(self.swapper.sock))
        self.conn = conn

    def run(self) -> None:
        while not self.stopped.is_set():
            try:
                if self.conn is not None and self.conn.recv(65536):
                    continue
            except OSError:
                pass
            if self.stopped.is_set():
                return
            self.conn = None
            self.swapper.marks.setdefault("app_dropped", time.monotonic())
            delay = 0.05
            while not self.stopped.wait(delay):
                self.swapper.marks.setdefault("app_ensure", time.monotonic())
                ensure = self.swapper.cli(self.file, "server", "ensure", timeout=30)
                self.swapper.marks["app_ensured" if ensure.returncode == 0 else "app_ensure_failed"] = time.monotonic()
                if ensure.returncode == 0:
                    try:
                        self.connect()
                        break
                    except OSError:
                        pass
                delay = min(delay * 2, 1.0)

    def close(self) -> None:
        self.stopped.set()
        if self.conn is not None:
            try:
                self.conn.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
        self.thread.join(timeout=35)


def percentile(values: list[float], fraction: float) -> float:
    ordered = sorted(values)
    index = min(len(ordered) - 1, max(0, round(fraction * (len(ordered) - 1))))
    return ordered[index]


def command_measure(args) -> int:
    tree = checkout(args.worktree)
    out = Path(args.out).resolve()
    out.mkdir(parents=True, exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix="rust-live-"))
    work.chmod(0o700)
    state = work / "loop"
    edit_path = tree / EDIT_FILE
    original = edit_path.read_text()
    if EDIT_ANCHOR not in original:
        safe_print(json.dumps({"passed": False, "error": f"{EDIT_FILE} no longer has the edit anchor"}))
        return 1
    sock = work / "mux.sock"
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(("ACPMUX_", "CMUX_")) and k not in ("ENV", "BASH_ENV")}
    # Every daemon this run touches is its own: scratch acpmux and config homes too.
    for folder in ("acpmux", "xdg"):
        (work / folder).mkdir(mode=0o700)
    env.update(ACPMUX_HOME=str(work / "acpmux"), XDG_CONFIG_HOME=str(work / "xdg"))
    env.update(CMUX_TUI_STATE_DIR=str(work / "sessions"), CMUX_TUI_HOST_EXE_DIR=str(work / "host-exe"),
               CMUX_TUI_SHELL_INTEGRATION="none", SHELL="/bin/sh")
    report: dict = {"tree": str(tree), "host": socket.gethostname(), "runs": [], "build_host": args.build_host or "here",
                    "cpus": os.cpu_count(), "load_procs": args.load, "app_handoff": args.app,
                    # What the build inherits that changes what cargo compiles (a CI worker's env sets some).
                    "build_env": {k: v for k, v in os.environ.items() if k.startswith(("CARGO_", "RUSTC", "RUSTFLAGS",
                                                                                      "SCCACHE_"))}}
    builder = Builder(tree, state, args.build_host, args.target)
    swapper = Swapper("rust-live-measure", str(sock), env, state=work / "swapper" if args.app else None)
    load = [subprocess.Popen([sys.executable, "-c", "while True: pass"], stdout=subprocess.DEVNULL,
                             stderr=subprocess.DEVNULL, start_new_session=True) for _ in range(args.load)]
    app: MeasureApp | None = None
    swaps: list[dict] = []
    swapped = threading.Condition()

    def on_swap(entry: dict) -> None:
        with swapped:
            swaps.append(entry)
            swapped.notify_all()

    loop = Loop(tree, state, builder, swapper, on_swap=on_swap, only=("cmux-tui",))

    def interrupted(*_):
        raise KeyboardInterrupt  # a fleet timeout's SIGTERM: the edit is taken back in `finally`
    signal.signal(signal.SIGTERM, interrupted)
    started_hosts: dict[str, int] = {}
    first = None
    watcher: threading.Thread | None = None
    try:
        # Warm build (the first build of a fresh checkout is a full one), then the old daemon.
        t = time.time()
        builder.sync([], [])
        ok, output = builder.build(["cmux-tui"])
        report["warm_build_secs"] = round(time.time() - t, 1)
        if not ok:
            raise RuntimeError("warm build failed: " + output.strip()[-2000:])
        first = builder.fetch(["cmux-tui"], state / "builds" / "0-warm")["cmux-tui"]
        if args.app:
            # The daemon runs from an app bundle's bin/cmux, so each swap is the app handoff; a thread plays
            # the app's reconnect (DaemonConnection: first retry 50 ms after the drop, then its own ensure).
            app_file = work / "cmux DEV.app" / "Contents" / "Resources" / "bin" / "cmux"
            app_file.parent.mkdir(parents=True)
            shutil.copy2(first, app_file)
            (app_file.parent / "cmux-tui").symlink_to("cmux")
            first = app_file
        ensure = swapper.cli(first, "server", "ensure")
        if ensure.returncode != 0:
            raise RuntimeError(f"server ensure: {(ensure.stderr or ensure.stdout).strip()}")
        wait_until("daemon", time.monotonic() + 30, lambda: request(sock, {"cmd": "identify"}))
        if args.app:
            app = MeasureApp(first, swapper)
        terms = []
        for i in range(args.terminals):
            created = request(sock, {"cmd": "run", "argv": ["/bin/sh"], "new_workspace": True})
            terms.append({"terminal_id": created["terminal_id"], "surface": created["surface"],
                          "incarnation": created["terminal_incarnation"], "marker": f"rust-live-{os.getpid()}-{i}"})
        for t_ in terms:
            request(sock, {"cmd": "send", "surface": t_["surface"],
                           "text": f"echo {t_['marker']}; echo PID$((0))=$$\n"})
        for t_ in terms:
            screen = wait_until("marker", time.monotonic() + 15, lambda t_=t_: (
                s := request(sock, {"cmd": "read-screen", "surface": t_["surface"]}).get("text") or "")
                and t_["marker"] in s and shell_pid(s, "PID0") and s)
            t_["shell_pid"] = shell_pid(screen, "PID0")
        started_hosts.update(host_pids(work))

        watcher = threading.Thread(target=loop.run, daemon=True, name="rust-live-watcher")
        watcher.start()
        loop.watching.wait(timeout=60)  # the loop's first scan, before the first edit
        for run_index in range(args.runs):
            token = f"r{run_index}-{os.getpid()}"
            # A marker per run, written just before the save: the swap must keep the screen it is on
            # (the first run's marker scrolls off the visible screen after a few runs).
            for t_ in terms:
                # A swap gives each adopted terminal a new surface id: resolve it again.
                t_["surface"] = wait_until("terminal", time.monotonic() + 30, lambda t_=t_: (
                    x := request(sock, {"cmd": "resolve-terminal", "terminal_id": t_["terminal_id"]}))
                    and x.get("lifecycle") == "running" and x.get("surface"))
                t_["marker"] = f"before-{token}-{t_['terminal_id']}"
                request(sock, {"cmd": "send", "surface": t_["surface"], "text": f"clear; echo {t_['marker']}\n"})
            for t_ in terms:
                wait_until("marker", time.monotonic() + 15, lambda t_=t_: t_["marker"] in (
                    request(sock, {"cmd": "read-screen", "surface": t_["surface"]}).get("text") or "").replace(
                    f"echo {t_['marker']}", ""))
            seen = len(swaps)
            edit_path.write_text(original.replace(EDIT_ANCHOR, EDIT_ANCHOR + f'        "live_probe": "{token}",\n', 1))
            saved_at = edit_path.stat().st_mtime_ns / 1e9
            with swapped:
                swapped.wait_for(lambda: len(swaps) > seen, timeout=args.timeout)
            entry = swaps[seen] if len(swaps) > seen else {"outcome": "timed_out"}
            result = {"run": run_index, "outcome": entry.get("outcome"), **{k: entry.get(k) for k in (
                "detect_secs", "sync_secs", "build_secs", "transfer_secs", "swap_secs", "save_to_swapped_secs", "swap",
                "bytes", "compiled", "errors", "error")}}
            if entry.get("outcome") == "swapped":
                ident = request(sock, {"cmd": "identify"})
                answered_at = time.time()
                result["probe_answered"] = ident.get("live_probe") == token
                result["save_to_answer_secs"] = round(answered_at - saved_at, 3)
                result["daemon_pid"] = ident.get("pid")
                checks = []
                deadline = time.monotonic() + 30
                for t_ in terms:
                    try:
                        r = wait_until("adopted", deadline, lambda t_=t_: (
                            x := request(sock, {"cmd": "resolve-terminal", "terminal_id": t_["terminal_id"]}))
                            and x.get("lifecycle") == "running" and x.get("terminal_incarnation") == t_["incarnation"]
                            and x.get("surface"))
                        tag = f"PID{run_index + 1}"
                        request(sock, {"cmd": "send", "surface": r, "text": f"echo {tag}=$$\n"})
                        screen = wait_until("echo", deadline, lambda r=r, tag=tag: (
                            s := request(sock, {"cmd": "read-screen", "surface": r}).get("text") or "")
                            and shell_pid(s, tag) and s)
                        checks.append({"same_shell": shell_pid(screen, tag) == t_["shell_pid"],
                                       "scrollback_kept": t_["marker"] in screen})
                    except TimeoutError as error:
                        checks.append({"same_shell": False, "error": str(error)})
                result["terminals"] = checks
                result["terminals_survived"] = all(c.get("same_shell") and c.get("scrollback_kept") for c in checks)
            report["runs"].append(result)
            safe_print(f"rust-live measure: run {run_index}: {json.dumps(result)}", file=sys.stderr, flush=True)
    except KeyboardInterrupt:
        report["error"] = "interrupted (SIGINT or SIGTERM)"
    except Exception as error:  # noqa: BLE001 - the report says what failed
        report["error"] = str(error)
    finally:
        for proc in load:  # only the load this measurement started
            proc.kill()
            proc.wait()
        loop.stop_event.set()
        loop.builder.cancel()
        if watcher is not None:
            watcher.join(timeout=60)  # never restore the file or remove state under a live watcher
        if app is not None:
            app.close()
        edit_path.write_text(original)
        try:
            ident = request(sock, {"cmd": "identify"})
            request(sock, {"cmd": "shutdown-daemon", "pid": ident.get("pid"),
                           "generation": ident.get("generation"), "end_terminals": True})
        except (OSError, RuntimeError, ValueError):
            pass
        started_hosts.update(host_pids(work))

        def host_alive(pid: int) -> bool:
            try:
                os.kill(pid, 0)
                return True
            except ProcessLookupError:
                return False
            except PermissionError:
                return True

        # Until the daemon's shutdown (end_terminals) ended its hosts; whichever is still alive after 5 s is killed.
        host_deadline = time.monotonic() + 5
        while any(host_alive(pid) for pid in started_hosts.values()) and time.monotonic() < host_deadline:
            time.sleep(0.05)
        for pid in started_hosts.values():  # only the hosts this measurement started
            try:
                os.kill(pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
        shutil.copy2(state / "history.jsonl", out / "history.jsonl") if (state / "history.jsonl").exists() else None
        if not args.keep:
            shutil.rmtree(work, ignore_errors=True)
    good = [r for r in report["runs"] if r.get("outcome") == "swapped" and r.get("probe_answered")]
    if good:
        for key in ("save_to_swapped_secs", "save_to_answer_secs", "build_secs", "transfer_secs", "swap_secs", "detect_secs"):
            values = [r[key] for r in good if isinstance(r.get(key), (int, float))]
            if values:
                report[key.replace("_secs", "")] = {
                    "p50": round(statistics.median(values), 3), "p95": round(percentile(values, 0.95), 3),
                    "min": round(min(values), 3), "max": round(max(values), 3)}
        # The app handoff's phases (Swapper.handoff_trace), p50/p95 over the runs that have each.
        phases: dict[str, list[float]] = {}
        for r in good:
            for k, v in ((r.get("swap") or {}).get("trace") or {}).items():
                phases.setdefault(k, []).append(v)
        if phases:
            report["handoff_phases"] = {k: {"p50": round(statistics.median(v), 4), "p95": round(percentile(v, 0.95), 4),
                                            "n": len(v)} for k, v in phases.items()}
    report["passed"] = bool(report["runs"]) and "error" not in report and len(good) == args.runs and all(
        r.get("terminals_survived") for r in good)
    (out / "result.json").write_text(json.dumps(report, indent=2) + "\n")
    safe_print(json.dumps(report, indent=2))
    return 0 if report["passed"] else 1


def command_inputs(args) -> int:
    """`inputs`: what a build of the checkout's cmux-tui reads outside cmux-tui/ (what `start
    --build-host` sends besides cmux-tui/), one path from the repo root per line, or a JSON list."""
    entries = outside_inputs(checkout(args.worktree))
    print(json.dumps(entries) if args.json else "\n".join(entries))
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    for name in ("start", "measure"):
        p = sub.add_parser(name)
        p.add_argument("--worktree")
        p.add_argument("--build-host", help="ssh host that builds (default: build here)")
        p.add_argument("--target", help="target triple when the build host's differs from this machine's")
        if name == "start":
            p.add_argument("--session")
            p.add_argument("--socket")
            p.add_argument("--foreground", action="store_true")
        else:
            p.add_argument("--out", required=True)
            p.add_argument("--runs", type=int, default=20)
            p.add_argument("--terminals", type=int, default=3)
            p.add_argument("--timeout", type=float, default=300)
            p.add_argument("--keep", action="store_true")
            p.add_argument("--app", action="store_true",
                           help="run the daemon from an app bundle's bin/cmux, so each swap is the app handoff")
            p.add_argument("--load", type=int, default=0, help="busy processes to run beside it (duress)")
    sub.add_parser("stop")
    status = sub.add_parser("status")
    status.add_argument("--json", action="store_true")
    status.add_argument("--if-used", action="store_true", help="print nothing when the loop never ran")
    inputs = sub.add_parser("inputs", help="what a build reads outside cmux-tui/ (what a build host is sent)")
    inputs.add_argument("--worktree")
    inputs.add_argument("--json", action="store_true")
    args = parser.parse_args()
    return {"start": command_start, "stop": command_stop, "status": command_status,
            "measure": command_measure, "inputs": command_inputs}[args.command](args)


if __name__ == "__main__":
    sys.exit(main())
