#!/usr/bin/env python3
"""SANS-IO guard: a Rust module that says it is sans-IO never reads a clock, opens a socket, sleeps or spawns.

A sans-IO state machine takes time (`now: Instant`) and input as arguments and returns what to send and when
to wake it (`poll_timeout`); its caller owns the clock, the sockets and the tasks. That is what lets its tests
skip minutes of backoff, keepalive and idle timeout in a microsecond, and pipe two peers into each other with
loss, reordering and long RTT as plain inputs. One stray `Instant::now()` inside it ends that quietly: the tests
still pass, but now they sleep or flake.

Which files: a Rust file under cmux-tui/crates whose module doc's first paragraph (its leading `//!` lines up
to the first blank `//!` line) says "sans-IO" (any case, `sans-io`, `sans IO`), and every file below that
module (its `mod x;` files: `foo.rs` owns `foo/`). So `cmux-transport/src/hop.rs` ("this module is its sans-IO
implementation") covers `hop/leg.rs`, `hop/rx.rs` and the rest. A crate's lib.rs that only mentions a sans-IO
part further down is not covered.

What is product code: as check-spawn-owner.py has it (rust_test_modules.py, plus nothing inside an inline
`#[cfg(test)] mod ... { }` block); a comment is not a line. Tests may read the clock.

What it refuses there (FORBIDDEN below): `Instant::now()`, `SystemTime::now()` and chrono's `now()`; tokio's
`sleep`, `sleep_until`, `interval` and `timeout`, and `thread::sleep`; socket types (`UdpSocket`, `TcpStream`,
`TcpListener`, `UnixStream`, `UnixListener`, `UnixDatagram`); `tokio::spawn`, `thread::spawn`; ambient
randomness (`thread_rng()`, `rand::random`, `OsRng`). Address types (`SocketAddr`, `IpAddr`) and the `Instant`
type itself are fine: they are values.

No baseline: every covered file passed when this landed (2026-11-27), so any hit fails with a `next:` line.
A text scan of the covered files only, well under a second. An error in the guard itself prints a warning
and passes (fail open), as the other ratchets do. Its rules are tested by tests/test_sans_io_guard.py.

Usage: scripts/cmux-next/check-sans-io.py [repo-root] [--list]
"""

from __future__ import annotations

import importlib.util
import multiprocessing
import os
import re
import sys
import threading

HERE = os.path.dirname(os.path.abspath(__file__))
CRATES = os.path.join("cmux-tui", "crates")
MARK = re.compile(r"sans[-\s]?io\b", re.IGNORECASE)
COMMENT = re.compile(r"^\s*(//|/\*|\*(\s|/|$))")
FORBIDDEN = [
    ("reads the clock", re.compile(r"\b(?:Instant|SystemTime|Utc|Local)::now\s*\(")),
    ("sleeps or sets a timer", re.compile(
        r"\b(?:tokio::time::|time::)?(?:sleep|sleep_until|interval|interval_at|timeout|timeout_at)\s*\("
        r"|\bthread::sleep\s*\(")),
    ("opens a socket", re.compile(r"\b(?:UdpSocket|TcpStream|TcpListener|UnixStream|UnixListener|UnixDatagram)\b")),
    ("spawns a task or thread", re.compile(r"(?<![\w:])(?:tokio::(?:task::)?|task::|(?:std::)?thread::)spawn\s*\(")),
    ("draws ambient randomness", re.compile(r"\bthread_rng\s*\(|\brand::random\b|\bOsRng\b")),
]
NEXT = ("next: take it as an argument (`now: Instant`, a seeded `&mut impl Rng`, the bytes that came in) and hand "
        "the action back (`poll_transmit`, `poll_timeout`); the driver that owns the socket and the clock does "
        "it. If this file is not sans-IO, take \"sans-IO\" out of its module doc's first paragraph.")
SKIP_DIRS = {"target", ".build", "node_modules"}


def load_test_modules():
    spec = importlib.util.spec_from_file_location("rust_test_modules", os.path.join(HERE, "rust_test_modules.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def headline(text: str) -> str:
    """The first paragraph of the file's leading `//!` doc."""
    lines = []
    for line in text.split("\n"):
        stripped = line.strip()
        if not stripped.startswith("//!"):
            if lines or stripped:
                break
            continue
        body = stripped[3:].strip()
        if not body:
            if lines:
                break
            continue
        lines.append(body)
    return " ".join(lines)


def module_folder(path: str) -> str:
    here, name = os.path.split(path)
    return here if name in ("mod.rs", "lib.rs", "main.rs") else os.path.join(here, name[:-3])


_TEST_MODULES = None


def product_text(text: str) -> str:
    """TEXT without its inline `#[cfg(test)] mod name { ... }` blocks (rust_test_modules.product_text: only each
    block is test code, product code after one still counts)."""
    global _TEST_MODULES
    if _TEST_MODULES is None:
        _TEST_MODULES = load_test_modules()
    return _TEST_MODULES.product_text(text)


def hits(text: str) -> list[tuple[int, str, str]]:
    found = []
    for number, line in enumerate(product_text(text).split("\n"), 1):
        if COMMENT.match(line):
            continue
        code = line.split("//", 1)[0]
        for why, pattern in FORBIDDEN:
            if pattern.search(code):
                found.append((number, why, line.strip()))
                break
    return found


def rust_files(top: str):
    if not os.path.isdir(top):
        return
    skip = set(SKIP_DIRS) | {"tests", "benches", "examples"}
    stack = [top]
    while stack:
        cur = stack.pop()
        subdirs = []
        rs_files = []
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    name = entry.name
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            if name not in skip:
                                subdirs.append((name, entry.path))
                            continue
                    except OSError:
                        continue
                    if name.endswith(".rs"):
                        rs_files.append((name, entry.path))
        except OSError:
            continue
        if rs_files:
            rs_files.sort(key=lambda item: item[0])
            for _, path in rs_files:
                yield path
        if subdirs:
            subdirs.sort(key=lambda item: item[0], reverse=True)
            for _, dpath in subdirs:
                stack.append(dpath)


HEAD_BYTES = 8192  # a module doc's first paragraph sits well inside this


def crate_of(top: str, path: str) -> str:
    return os.path.join(top, os.path.relpath(path, top).split(os.sep, 1)[0])


_SANS_B = re.compile(rb"sans", re.IGNORECASE)


def _scan_sans_io_head_chunk(paths: list[str]) -> list[str]:
    found: list[str] = []
    for path in paths:
        with open(path, "rb") as f:
            head = f.read(HEAD_BYTES)
        if b"//!" in head and (_SANS_B.search(head) or b"\xc5\xbf" in head) and MARK.search(headline(head.decode("utf-8", errors="replace"))):
            found.append(path)
    return found


def covered(root: str) -> list[str]:
    """Sans-IO files under ROOT's crates (product code only), in path order. Each file's first HEAD_BYTES are
    read to find the marked modules; rust_test_modules scans only the crates that have one."""
    top = os.path.join(root, CRATES)
    if not os.path.isdir(top):
        return []
    paths = list(rust_files(top))
    workers = min(os.cpu_count() or 1, 8)
    if (
        len(paths) >= 256
        and workers >= 2
        and threading.active_count() == 1
        and getattr(sys.modules.get(__name__), "_scan_sans_io_head_chunk", None) is _scan_sans_io_head_chunk
    ):
        chunk_size = max(64, (len(paths) + workers * 4 - 1) // (workers * 4))
        chunks = [paths[i:i + chunk_size] for i in range(0, len(paths), chunk_size)]
        try:
            ctx = multiprocessing.get_context("fork")
            with ctx.Pool(processes=workers) as pool:
                parts = pool.map(_scan_sans_io_head_chunk, chunks)
                pool.close()
                pool.join()
        except (OSError, ValueError):
            parts = [_scan_sans_io_head_chunk(paths)]
    else:
        parts = [_scan_sans_io_head_chunk(paths)]
    marked_list = [path for part in parts for path in part]
    marked = set(marked_list)
    folders = [module_folder(path) for path in marked_list]
    found = [p for p in paths if p in marked or any(p.startswith(folder + os.sep) for folder in folders)]
    tests = {}
    rust_test_modules = load_test_modules() if found else None
    out = []
    for path in found:
        crate = crate_of(top, path)
        if crate not in tests:
            tests[crate] = rust_test_modules.scan(crate)
        if not tests[crate].contains(path):
            out.append(path)
    return out


def main(argv: list[str]) -> int:
    args = [a for a in argv if not a.startswith("--")]
    root = os.path.abspath(args[0] if args else os.getcwd())
    files = covered(root)
    if "--list" in argv:
        for path in files:
            print(os.path.relpath(path, root))
        return 0
    bad = 0
    for path in files:
        with open(path, encoding="utf-8", errors="replace") as f:
            for number, why, line in hits(f.read()):
                bad += 1
                print(f"check-sans-io: {os.path.relpath(path, root)}:{number} {why} in a sans-IO module: {line}")
    if bad:
        print(NEXT)
        return 1
    print(f"check-sans-io: {len(files)} sans-IO file(s) take time, I/O and tasks from their caller")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except Exception as error:  # noqa: BLE001 — fail open, as the other ratchets do
        print(f"::warning title=check-sans-io::the guard itself failed ({error!r}); passing")
        sys.exit(0)
