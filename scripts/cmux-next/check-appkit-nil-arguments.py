#!/usr/bin/env python3
"""Fail on a Swift override of an AppKit method that macOS calls with nil, where the override declares it nonnull.

# guard-inputs: Packages/macOS/**/*.swift Packages/Shared/**/*.swift Packages/iOS/**/*.swift

AppKit declares these parameters nonnull, but macOS itself sends nil. A Swift override that takes the parameter as a
nonnull class reads through the nil the first time it asks for the value's type (`is`, `as?`, `type(of:)`), and the
app ends with SIGSEGV in `swift_getObjectType`. Declare the parameter optional (Swift accepts an optional parameter
in an override) and return early on nil, as AppKit does.

  -[NSWindow addChildWindow:ordered:]   macOS 14.0 (23A339): AppKit's text cursor accessory
                                        (-[TUINSCursorUIController updateParentWindowIfNeeded]) sends a nil child when
                                        a window becomes key. cmux NEXT ended at launch on every macOS 14.0 Mac
                                        (NIGHTLY 4700024674801, Tart VM, 2026-12-02).
  -[NSWindow removeChildWindow:]        the same child, taken off again.

Scans tracked Swift under Packages/macOS, Packages/Shared and Packages/iOS (check-appkit-init-traps.py's file list).
A reviewed `// crash-allow: <reason>` on the line or the line above waives a hit.

Usage:
  python3 -I scripts/cmux-next/check-appkit-nil-arguments.py [--root REPO] [--changed-range BASE..TIP] [FILE ...]
"""
from __future__ import annotations

import argparse
import base64
import hashlib
import importlib.util
import json
import os
import re
import socket
import stat
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
_traps_path = HERE / "check-appkit-init-traps.py"
_spec = importlib.util.spec_from_file_location("appkit_init_traps", _traps_path)
traps = importlib.util.module_from_spec(_spec)
sys.modules[_spec.name] = traps
# Compile the source that the request verifies. Python's -B only disables writing bytecode.
_traps_source = _traps_path.read_bytes()
exec(compile(_traps_source, str(_traps_path), "exec"), vars(traps))

# The method's Swift name, and the parameter type macOS sends nil for.
NIL_FROM_APPKIT = {
    "addChildWindow": "NSWindow",
    "removeChildWindow": "NSWindow",
}
_MODIFIERS = r"(?:(?:public|open|package|internal|fileprivate|private|final|nonisolated|@objc|@MainActor|dynamic)\s+)*"
OVERRIDE = re.compile(
    r"\boverride\s+" + _MODIFIERS + r"func\s+(" + "|".join(NIL_FROM_APPKIT) + r")\s*\(\s*_\s+\w+\s*:\s*([\w.]+)\s*([?!]?)"
)
ALLOW = re.compile(r"//\s*crash-allow:\s*\S")
WORKER_SOCKET_ENV = "CMUX_CI_LAND_GATES_APPKIT_SOCKET"
REQUEST_LIMIT = 2 * 1024 * 1024
SOCKET_TIMEOUT = 5.0
PASS_REPLY = b"pass\n"
TRAPS_INPUT = "scripts/cmux-next/check-appkit-init-traps.py"
SCANNER_INPUTS = {
    "scripts/cmux-next/check-appkit-nil-arguments.py",
    TRAPS_INPUT,
}


def hits_in_source(text: str, rel: str) -> list[str]:
    code = traps.strip_comments_and_strings(text)
    lines = text.split("\n")
    hits = []
    for match in OVERRIDE.finditer(code):
        name, kind, optional = match.groups()
        if kind.rsplit(".", 1)[-1] != NIL_FROM_APPKIT[name] or optional:
            continue
        line = code.count("\n", 0, match.start())
        if ALLOW.search(lines[line]) or (line > 0 and ALLOW.search(lines[line - 1])):
            continue
        hits.append(f"{rel}:{line + 1}: override {name}(_: {kind}) takes a nonnull {kind}, but macOS sends nil "
                    f"(macOS 14.0 ended cmux NEXT at launch): declare it {kind}? and return on nil")
    return hits


def read_regular_file(root: Path, path: str, limit: int) -> bytes | None:
    parts = path.split("/")
    if any(part in ("", ".", "..") for part in parts):
        return None
    directory_flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    directory = os.open(root, directory_flags)
    try:
        for part in parts[:-1]:
            child = os.open(part, directory_flags, dir_fd=directory)
            os.close(directory)
            directory = child
        fd = os.open(parts[-1], os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
    finally:
        os.close(directory)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_size > limit:
            return None
        with os.fdopen(fd, "rb", closefd=False) as source:
            data = source.read(limit + 1)
        return data if len(data) <= limit else None
    finally:
        os.close(fd)


def projection_request(root: Path, changed: set[str], selected: set[str]) -> bytes | None:
    # The regular scan tolerates undecodable Git paths. They cannot be sent as a verified input.
    if any("\ufffd" in path for path in changed):
        return None
    candidates = SCANNER_INPUTS | changed
    staged = subprocess.run(
        ["git", "--literal-pathspecs", "-C", str(root), "ls-files", "--stage", "-z", "--", *sorted(candidates)],
        capture_output=True, check=True, timeout=5,
    ).stdout.decode("utf-8")
    entries = {}
    for row in staged.split("\0"):
        if not row:
            continue
        metadata, path = row.split("\t", 1)
        mode, oid, stage = metadata.split()
        if (
            path not in candidates or path in entries or stage != "0"
            or mode not in ("100644", "100755") or not re.fullmatch(r"[0-9a-f]{40}", oid)
        ):
            return None
        entries[path] = (mode, oid)
    # A removed path is absent from both sets. A missing tracked file is only absent from the scan.
    if entries.keys() != SCANNER_INPUTS | selected:
        return None

    request = bytearray(b'{"inputs":[')
    for path, (mode, oid) in sorted(entries.items()):
        available = REQUEST_LIMIT - len(request) - len(b"]}")
        data = read_regular_file(root, path, available * 3 // 4)
        if data is None or hashlib.sha1(f"blob {len(data)}\0".encode("ascii") + data).hexdigest() != oid:
            return None
        if path == TRAPS_INPUT and data != _traps_source:
            return None
        entry = json.dumps(
            {"path": path, "mode": mode, "oid": oid, "data": base64.b64encode(data).decode("ascii")},
            ensure_ascii=False, separators=(",", ":"),
        ).encode("utf-8")
        separator = b"," if request[-1] != ord("[") else b""
        if len(separator) + len(entry) > available:
            return None
        request.extend(separator)
        request.extend(entry)
    request.extend(b"]}")
    return bytes(request)


def worker_pass(root: Path, changed: set[str], selected: set[str]) -> bool:
    address = os.environ.get(WORKER_SOCKET_ENV)
    if not address or not (sys.flags.isolated and sys.flags.no_site and sys.flags.dont_write_bytecode):
        return False
    try:
        if not Path(address).is_socket():
            return False
        system_python = Path("/usr/bin/python3")
        if sys.platform == "darwin":
            # macOS's system shim launches the developer tools interpreter selected by xcrun.
            system_python = Path(subprocess.run(
                ["/usr/bin/xcrun", "--find", "python3"], capture_output=True, check=True, text=True, timeout=5,
            ).stdout.strip())
        python = Path(getattr(sys, "_base_executable", "") or sys.executable)
        if python.resolve(strict=True) != system_python.resolve(strict=True):
            return False
        root = root.resolve(strict=True)
        if HERE != root / "scripts" / "cmux-next":
            return False
        request = projection_request(root, changed, selected)
        if request is None:
            return False
        deadline = time.monotonic() + SOCKET_TIMEOUT
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
            client.settimeout(SOCKET_TIMEOUT)
            client.connect(address)
            client.settimeout(max(0, deadline - time.monotonic()))
            client.sendall(request)
            client.shutdown(socket.SHUT_WR)
            reply = b""
            while PASS_REPLY.startswith(reply):
                client.settimeout(max(0, deadline - time.monotonic()))
                chunk = client.recv(len(PASS_REPLY) + 1 - len(reply))
                if not chunk:
                    return reply == PASS_REPLY
                reply += chunk
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError):
        # An unavailable worker or proof leaves the ordinary check responsible for the result.
        return False
    return False


def check_root(root: Path, files: list[str], changed_range: str = "") -> list[str]:
    listed = traps.swift_files(root, files)
    if changed_range:
        changed = traps.changed_files_in_range(root, changed_range)
        listed = [(path, rel) for path, rel in listed if rel in changed]
        if not files and worker_pass(root, changed, {rel for _, rel in listed}):
            return []
    findings = []
    for path, rel in listed:
        if path.is_file():
            findings += hits_in_source(path.read_text(encoding="utf-8", errors="replace"), rel)
    return findings


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", type=Path, default=traps.ROOT, help="Repository root (default: repo containing this script)")
    parser.add_argument("--changed-range", default="", help="Only check changed Swift files in BASE..TIP")
    parser.add_argument("files", nargs="*", help="Optional Swift files to check instead of scanning the packages")
    args = parser.parse_args(argv)
    findings = check_root(args.root, args.files, changed_range=args.changed_range)
    for finding in findings:
        print("appkit-nil-argument: " + finding)
    if findings:
        print(f"check-appkit-nil-arguments: {len(findings)} violation(s).")
        return 1
    print("check-appkit-nil-arguments: ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
