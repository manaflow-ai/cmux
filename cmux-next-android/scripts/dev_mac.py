#!/usr/bin/env python3
"""Authenticate a tagged cmux NEXT Mac bundle before using its control socket.

This module is deliberately read-only. It never connects to the Unix socket,
starts an application, or asks a Mac to change state. ``verify_tagged_mac``
binds a selected Android package to the exact tagged Mac bundle, then proves
that the isolated socket is a user-owned Unix socket whose listener is the
bundle's executable. The listener is queried twice to catch a socket/PID swap.
"""
from __future__ import annotations

import ctypes
from dataclasses import dataclass
import importlib.util
import os
from pathlib import Path
import plistlib
import re
import stat
import subprocess
import sys
from typing import Callable

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from dev_device import Problem, tool_environment
from dev_target import NAMESPACE, package_for

ROOT = HERE.parents[1]
REVIEW_MAC = ROOT / "cmux-next-ios/scripts/review_mac.py"
MAC_BUNDLE_PREFIX = "com.cmuxterm.app.debug."
SOCKET_PREFIX = "/tmp/cmux-debug-"
TAG = re.compile(r"^[a-z0-9]+(?:-[a-z0-9]+)*$")
PACKAGE = re.compile(r"^dev\.cmux\.android\.t[a-z0-9_]+$")
EXECUTABLE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9 ._-]{0,127}$")


@dataclass(frozen=True)
class VerifiedMac:
    """The identity proved by :func:`verify_tagged_mac`.

    ``pid`` and ``executable`` are evidence for the caller. They must not be
    copied into user-facing receipts unless the caller has a specific reason
    to expose a local process identity.
    """

    app: Path
    bundle_id: str
    tag: str
    socket: Path
    pid: int
    executable: Path
    socket_identity: tuple[int, int]


def _tag_from_package(package: str) -> str:
    if not isinstance(package, str) or not PACKAGE.fullmatch(package):
        raise Problem("Use the canonical tagged Android debug package.")
    raw = package.removeprefix(NAMESPACE + ".t").replace("_", "-")
    try:
        canonical = package_for(raw)
    except ValueError:
        raise Problem("Use the canonical tagged Android debug package.") from None
    if canonical != package or not TAG.fullmatch(raw):
        raise Problem("Use the canonical tagged Android debug package.")
    return raw


def _read_bundle(app: Path, tag: str) -> tuple[dict, str, Path]:
    if (not isinstance(app, Path) or not app.is_absolute() or app.is_symlink()
            or not app.is_dir() or app.suffix != ".app"):
        raise Problem("Supply an absolute tagged Mac .app bundle.")
    plist_path = app / "Contents" / "Info.plist"
    try:
        with plist_path.open("rb") as stream:
            plist = plistlib.load(stream)
    except (OSError, ValueError, plistlib.InvalidFileException):
        raise Problem("The selected Mac app has no readable Info.plist.") from None
    if not isinstance(plist, dict):
        raise Problem("The selected Mac app Info.plist is invalid.")
    bundle_id = plist.get("CFBundleIdentifier")
    # scripts/lib/mobile-attach.sh cmux_attach__bundle_seg converts every
    # dash to a dot in the Mac bundle id, but keeps the tag in the socket.
    if bundle_id != MAC_BUNDLE_PREFIX + tag.replace("-", "."):
        raise Problem("The selected Mac app is not the matching tagged debug bundle.")
    executable_name = plist.get("CFBundleExecutable")
    if not isinstance(executable_name, str) or not EXECUTABLE.fullmatch(executable_name):
        raise Problem("The selected Mac app has no safe executable name.")
    executable = app / "Contents" / "MacOS" / executable_name
    if (executable.is_symlink() or not executable.is_file()
            or not os.access(executable, os.X_OK)):
        raise Problem("The selected Mac app executable is unavailable.")
    env = plist.get("LSEnvironment")
    if not isinstance(env, dict):
        env = {}
    socket = env.get("CMUX_SOCKET_PATH")
    expected_socket = f"{SOCKET_PREFIX}{tag}.sock"
    if socket != expected_socket:
        raise Problem("The selected Mac app has no matching isolated control socket.")
    try:
        # Keep the source of truth aligned with review_mac.py's BuildIdentity
        # and CMUXBuildSpace rules rather than maintaining a second normalizer.
        spec = importlib.util.spec_from_file_location("cmux_review_mac", REVIEW_MAC)
        if spec is None or spec.loader is None:
            raise RuntimeError()
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        app_name = app.name.removesuffix(".app")
        if module.build_space(plist, app_name) != f"dev:{tag}":
            raise Problem("The selected Mac app has a different dev tag.")
    except Problem:
        raise
    except Exception:
        raise Problem("The Mac review tag rules are unavailable.") from None
    return plist, str(bundle_id), executable.resolve()


def _socket_stat(path: Path, uid: int, lstat: Callable[[str], os.stat_result]) -> tuple[int, int]:
    try:
        info = lstat(str(path))
    except OSError:
        raise Problem("The tagged Mac control socket is unavailable.") from None
    if not stat.S_ISSOCK(info.st_mode) or info.st_uid != uid:
        raise Problem("The tagged Mac control socket is not a user-owned Unix socket.")
    return int(info.st_dev), int(info.st_ino)


def _run(argv: list[str], *, timeout: float = 5.0) -> str:
    try:
        result = subprocess.run(argv, stdin=subprocess.DEVNULL, capture_output=True, env=tool_environment(),
                                text=True, timeout=timeout)
    except (OSError, subprocess.SubprocessError):
        raise Problem("Could not inspect the tagged Mac control socket.") from None
    if result.returncode:
        raise Problem("Could not inspect the tagged Mac control socket.")
    return result.stdout


def _socket_pids(output: str, socket: Path) -> set[int]:
    current: int | None = None
    found: set[int] = set()
    for line in output.splitlines():
        if line.startswith("p"):
            value = line[1:]
            current = int(value) if re.fullmatch(r"[1-9][0-9]{0,9}", value) else None
        elif line.startswith("n") and line[1:] == str(socket) and current is not None:
            found.add(current)
    return found


def _listener_pid(socket: Path, run: Callable[..., str]) -> int:
    output = run(["/usr/sbin/lsof", "-nP", "-U", "-a", "-Fpn", "--", str(socket)])
    pids = _socket_pids(output, socket)
    if len(pids) != 1:
        raise Problem("The tagged Mac control socket has no unique listener.")
    return next(iter(pids))


def _listener_executable(pid: int) -> Path:
    # lsof -d txt includes every mapped dylib. Ask the kernel for the single
    # executable image. Never identify it from a process title or arguments.
    try:
        proc = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True)
        lookup = proc.proc_pidpath
        lookup.argtypes = (ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32)
        lookup.restype = ctypes.c_int
        path = ctypes.create_string_buffer(4096)
        if lookup(pid, path, ctypes.sizeof(path)) <= 0 or not path.value.startswith(b"/"):
            raise Problem("The tagged Mac listener executable is unavailable.")
        return Path(os.fsdecode(path.value)).resolve()
    except (OSError, AttributeError):
        raise Problem("A Mac running the tagged app is required for pairing.") from None


def verify_tagged_mac(
    mac_app: Path,
    package: str,
    *,
    uid: int | None = None,
    lstat: Callable[[str], os.stat_result] = os.lstat,
    run: Callable[..., str] = _run,
) -> VerifiedMac:
    """Return a verified tagged Mac process identity without opening its socket.

    ``lstat`` and ``run`` are injectable so tests can model every refusal
    deterministically. Production callers should use the defaults. The caller
    can then pass ``VerifiedMac.socket`` to the existing ``review_mac.py`` RPC
    helpers, but should re-run this function before trusting a later query.
    """
    tag = _tag_from_package(package)
    _, bundle_id, executable = _read_bundle(mac_app, tag)
    socket = Path(f"{SOCKET_PREFIX}{tag}.sock")
    owner = os.getuid() if uid is None else uid
    first_stat = _socket_stat(socket, owner, lstat)
    pid = _listener_pid(socket, run)
    process_executable = _listener_executable(pid)
    if process_executable != executable:
        raise Problem("The tagged Mac socket is owned by a different executable.")
    second_pid = _listener_pid(socket, run)
    second_executable = _listener_executable(second_pid)
    second_stat = _socket_stat(socket, owner, lstat)
    if (second_pid != pid or second_executable != executable or second_stat != first_stat):
        raise Problem("The tagged Mac control socket changed during verification.")
    return VerifiedMac(mac_app, bundle_id, tag, socket, pid, executable, second_stat)

