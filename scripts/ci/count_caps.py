#!/usr/bin/env python3
"""List the hard-coded count caps in cmux-tui that refuse work, and which ones say what they guard.

Leo, 2026-11-22, on "acpmux background task cap of 32": "shouldn't have these arbitrary caps yo".
A limit is measured, not arbitrary: a count cap that refuses work keeps a doc line on its
constant starting `Measured:` that names the resource it guards and the number behind it (one
thread or descriptor each, N KiB per item, a protocol field). This script is the detector for
cmuxterm-hq docs/handbook/count-cap-with-no-measurement.md; it reports and never blocks.

A cap here is a `const NAME: <integer type> = N;` whose name reads like a limit (MAX_, _LIMIT,
_CAP, CAPACITY, SLOTS) that the same file compares against (`>= NAME`, `> NAME`, `== NAME`)
within a few lines of a refusal (`Err(`, `bail!`, `too many`, `refus`, `limit`).

    python3 scripts/ci/count_caps.py            # unmeasured caps, one per line: file:line NAME = N
    python3 scripts/ci/count_caps.py --all      # every cap, measured or not
    python3 scripts/ci/count_caps.py --json     # the same as JSON
    python3 scripts/ci/count_caps.py --new-since origin/feat-cmux-next   # only caps a branch adds
    python3 scripts/ci/count_caps.py --self-test
"""

from __future__ import annotations

import argparse
import multiprocessing
import json
import os
import re
import subprocess
import sys
import threading
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

_SCRIPT_DIR = str(Path(__file__).resolve().parent)
if _SCRIPT_DIR not in sys.path:
    sys.path.insert(0, _SCRIPT_DIR)
try:
    from ci_process_tree import usable_cpus as _slot_usable_cpus  # noqa: E402
except ImportError:
    _slot_usable_cpus = None

ROOT = Path(__file__).resolve().parents[2]
SCAN = ("cmux-tui/crates",)
CONST = re.compile(
    r"^\s*(?:pub(?:\([^)]*\))?\s+)?const\s+([A-Z0-9_]+)\s*:\s*(?:usize|u8|u16|u32|u64|i32|i64)\s*=\s*([0-9_]+|[0-9_]+\s*<<\s*[0-9]+)\s*;"
)
_CONST_ML = re.compile(
    r"^[ \t]*(?:pub(?:\([^)]*\))?[ \t]+)?const[ \t]+([A-Z0-9_]+)[ \t]*:[ \t]*(?:usize|u8|u16|u32|u64|i32|i64)[ \t]*=[ \t]*([0-9_]+|[0-9_]+[ \t]*<<[ \t]*[0-9]+)[ \t]*;",
    re.MULTILINE,
)
_CONST_BYTES_ML = re.compile(
    rb"^[ \t]*(?:pub(?:\([^)]*\))?[ \t]+)?const[ \t]+([A-Z0-9_]+)[ \t]*:[ \t]*(?:usize|u8|u16|u32|u64|i32|i64)[ \t]*=[ \t]*([0-9_]+|[0-9_]+[ \t]*<<[ \t]*[0-9]+)[ \t]*;",
    re.MULTILINE,
)
LIMIT_NAME = re.compile(r"(^MAX_|_MAX$|_MAX_|LIMIT|_CAP$|^CAP_|CAPACITY|SLOTS)")
_LIMIT_NAME_BYTES = re.compile(rb"(^MAX_|_MAX$|_MAX_|LIMIT|_CAP$|^CAP_|CAPACITY|SLOTS)")
# Names that are not count caps, by class (the 2026-11-22 sweep decided each by hand first):
_NOT_COUNT_PATTERN = "|".join(
    (
        # byte, size and length bounds
        r"BYTES|_LEN|LENGTH|_SIZE|_BUF|BUFFER|_CHARS|_KIB|_MIB|_TAIL|_DATA$|_OUTPUT|OUTPUT_LIMIT|_INPUT$|_FILE$",
        r"MAX_(LINE|FRAME|STREAM_FRAME|PAYLOAD|MESSAGE|REPLY|HEADER|TEXT|TITLE|QUERY|TOKEN|PATCH|CLAIM|PROLOGUE|COMPONENT|NAME|ENTRY|TICKET|SIDE)$",
        r"NAME_MAX|_MESSAGE$|DIMENSION|CURSOR|CLIPBOARD_TEXT|TEXT_UNITS",
        # time and unit constants
        r"_MS$|_SECS|_SECONDS|_NS$|KBPS|TIMEOUT|_WAIT$|MAX_SAFE_INTEGER",
        # retry, loop and depth bounds
        r"DEPTH|RETRY|RETRIES|ATTEMPTS|RESTARTS|REPEATS|CONTINUATIONS|HOPS|SYMLINK|EXPANSIONS",
        # page and window limits: the most one read returns, or a clamp on a requested limit
        r"DEFAULT_LIMIT|READ_LIMIT|PAGE_MAX|_ROWS$|^MAX_(\w+_)?LIMIT$",
        # per-request argument validation
        r"ARGS$|ARGUMENTS|ENVIRONMENT|_ENV$|SEGMENTS",
    )
)
NOT_COUNT = re.compile(_NOT_COUNT_PATTERN)
_NOT_COUNT_BYTES = re.compile(_NOT_COUNT_PATTERN.encode("ascii"))
REFUSAL = re.compile(r"(Err\(|bail!|too many|refus|limit|already|at most|stop one)", re.IGNORECASE)
# A compare that makes room (drops the oldest) and returns no error is an eviction ring, not a refusal.
EVICTS = re.compile(r"(pop_front|pop_back|remove\(0\)|\.drain\(|\.clear\(\)|truncate\(|evict|forget|make_room)")
HARD_REFUSAL = re.compile(r"(Err\(|bail!|refus)")
WINDOW = 8
_FORK_MIN_ITEMS = 8


def _usable_cpus() -> int:
    if _slot_usable_cpus is not None:
        return max(1, int(_slot_usable_cpus()))
    return 1


def is_test_path(path: Path) -> bool:
    parts = path.parts
    return "tests" in parts or path.name.endswith("_tests.rs") or path.name == "tests.rs"


def doc_above(lines: list[str], index: int) -> str:
    out = []
    i = index - 1
    while i >= 0 and (lines[i].lstrip().startswith("///") or lines[i].lstrip().startswith("#[")):
        out.append(lines[i])
        i -= 1
    return "\n".join(reversed(out))


def caps_in(path: Path, text: str) -> list[dict]:
    if "const" not in text:
        return []
    # Fast whole-file scan: skip splitting lines on files with no candidate limit constant.
    # Fall back to line-by-line matching if exotic vertical whitespace (\f, \v, \r) is present.
    fast_ok = "\r" not in text and "\x0b" not in text and "\x0c" not in text
    candidates: list[tuple[int, str, str]] = []
    lines: list[str] | None = None
    if fast_ok:
        for match in _CONST_ML.finditer(text):
            name, value = match.group(1), match.group(2)
            if LIMIT_NAME.search(name) and not NOT_COUNT.search(name):
                candidates.append((match.start(), name, value))
        if not candidates:
            return []
        lines = text.splitlines()
        if len(lines) == text.count("\n") + (0 if text.endswith("\n") else 1):
            indexed: list[tuple[int, str, str]] = []
            prev_pos = 0
            prev_line = 0
            for pos, name, value in candidates:
                prev_line += text.count("\n", prev_pos, pos)
                prev_pos = pos
                indexed.append((prev_line, name, value))
        else:
            fast_ok = False
    if not fast_ok:
        if lines is None:
            lines = text.splitlines()
        indexed = []
        for index, line in enumerate(lines):
            match = CONST.match(line)
            if not match:
                continue
            name, value = match.group(1), match.group(2)
            if LIMIT_NAME.search(name) and not NOT_COUNT.search(name):
                indexed.append((index, name, value))
        if not indexed:
            return []

    assert lines is not None
    found = []
    file_str = str(path)
    for index, name, value in indexed:
        compare = re.compile(rf"(>=|>|==)\s*(?:Self::|self::|super::)?{name}\b")
        refuses = False
        for at, other in enumerate(lines):
            if at == index or name not in other or not compare.search(other):
                continue
            near = "\n".join(lines[max(0, at - 2) : at + WINDOW])
            if REFUSAL.search(near) and (HARD_REFUSAL.search(near) or not EVICTS.search(near)):
                refuses = True
                break
        if not refuses:
            continue
        doc = doc_above(lines, index)
        found.append(
            {
                "file": file_str,
                "line": index + 1,
                "name": name,
                "value": value.replace("_", ""),
                "measured": "Measured:" in doc,
            }
        )
    return found


def _can_fork() -> bool:
    return (
        "fork" in multiprocessing.get_all_start_methods()
        and not multiprocessing.current_process().daemon
        and threading.active_count() == 1
        and getattr(sys.modules.get(__name__), "_scan_subtree_chunk", None) is _scan_subtree_chunk
    )


def _scan_one_path(full_path: str, rel_str: str) -> list[dict]:
    try:
        with open(full_path, "rb") as fh:
            raw = fh.read()
    except OSError:
        return []
    if b"const" not in raw:
        return []
    # Bytes prefilter skips UTF-8 decoding for files with no candidate limit constant.
    if b"\r" not in raw and b"\x0b" not in raw and b"\x0c" not in raw:
        has_candidate = False
        for m in _CONST_BYTES_ML.finditer(raw):
            name = m.group(1)
            if _LIMIT_NAME_BYTES.search(name) and not _NOT_COUNT_BYTES.search(name):
                has_candidate = True
                break
        if not has_candidate:
            return []
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        return []
    return caps_in(Path(rel_str), text)


def _walk_and_scan_entry(root_prefix_len: int, entry_path: str, is_dir: bool) -> list[dict]:
    if not is_dir:
        return _scan_one_path(entry_path, entry_path[root_prefix_len:])
    rs_paths: list[str] = []
    stack = [entry_path]
    while stack:
        cur = stack.pop()
        try:
            it = os.scandir(cur)
        except OSError:
            continue
        with it:
            for e in it:
                name = e.name
                try:
                    d = e.is_dir(follow_symlinks=False)
                except OSError:
                    continue
                if d:
                    if name != "tests" and name != "target":
                        stack.append(e.path)
                elif name.endswith(".rs") and not name.endswith("_tests.rs") and name != "tests.rs":
                    rs_paths.append(e.path)
    # Match sorted(base.rglob("*.rs")) Path.parts ordering within this subtree.
    rs_paths.sort(key=lambda p: p.split(os.sep))
    found: list[dict] = []
    for p in rs_paths:
        caps = _scan_one_path(p, p[root_prefix_len:])
        if caps:
            found.extend(caps)
    return found


def _scan_subtree_chunk(args: tuple[int, list[tuple[int, str, bool]]]) -> list[tuple[int, list[dict]]]:
    root_prefix_len, items = args
    out: list[tuple[int, list[dict]]] = []
    for idx, entry_path, is_dir in items:
        found = _walk_and_scan_entry(root_prefix_len, entry_path, is_dir)
        if found:
            out.append((idx, found))
    return out


def scan(root: Path) -> list[dict]:
    root_str = str(root)
    root_prefix_len = len(root_str) if root_str.endswith(os.sep) else len(root_str) + 1
    work: list[tuple[int, str, bool]] = []
    for top in SCAN:
        base = root / top
        if not base.is_dir() or "/target/" in f"{base}/":
            continue
        # Expand two levels (crate/ and crate/src/) so large crates (acpmux, cmux-tui) fan out across workers.
        top_entries: list[tuple[str, bool]] = []
        def _expand(directory: str, depth: int) -> None:
            try:
                it = os.scandir(directory)
            except OSError:
                return
            with it:
                for entry in it:
                    name = entry.name
                    try:
                        is_dir = entry.is_dir(follow_symlinks=False)
                    except OSError:
                        continue
                    if is_dir:
                        if name == "tests" or name == "target":
                            continue
                        if depth > 0:
                            _expand(entry.path, depth - 1)
                        else:
                            top_entries.append((entry.path, True))
                    elif name.endswith(".rs") and not name.endswith("_tests.rs") and name != "tests.rs":
                        top_entries.append((entry.path, False))
        _expand(str(base), 2)
        # Preserve sorted(base.rglob("*.rs")) Path.parts order across expanded work items.
        top_entries.sort(key=lambda item: item[0].split(os.sep))
        for entry_path, is_dir in top_entries:
            work.append((len(work), entry_path, is_dir))
    if not work:
        return []
    workers = min(8, _usable_cpus(), len(work)) if (len(work) >= _FORK_MIN_ITEMS and _can_fork()) else 1
    if workers >= 2:
        chunk_count = min(len(work), workers * 6)
        chunks: list[list[tuple[int, str, bool]]] = [[] for _ in range(chunk_count)]
        for i, item in enumerate(work):
            chunks[i % chunk_count].append(item)
        ctx = multiprocessing.get_context("fork")
        pool = ctx.Pool(processes=workers)
        try:
            parts = pool.map(_scan_subtree_chunk, [(root_prefix_len, chunk) for chunk in chunks])
            pool.close()
            pool.join()  # bounded: finite crate subtree chunks
        except BaseException:
            pool.terminate()
            pool.join()  # bounded: worker pool shutdown
            raise
        ordered = [entry for part in parts for entry in part]
        ordered.sort(key=lambda entry: entry[0])
        caps: list[dict] = []
        for _idx, found in ordered:
            caps.extend(found)
        return caps
    caps = []
    for _idx, entry_path, is_dir in work:
        caps.extend(_walk_and_scan_entry(root_prefix_len, entry_path, is_dir))
    return caps


def _read_base_blobs(root: Path, base: str, rels: list[str]) -> dict[str, str | None]:
    """Read `{base}:{rel}` blobs for all unique `rels` in one `git cat-file --batch` fork."""
    unique = list(dict.fromkeys(rels))
    if not unique:
        return {}
    batch = [rel for rel in unique if "\n" not in rel and "\r" not in rel]
    out: dict[str, str | None] = {}
    if batch:
        payload = "".join(f"{base}:{rel}\n" for rel in batch).encode("utf-8")
        proc = subprocess.run(["git", "-C", str(root), "cat-file", "--batch"], input=payload, capture_output=True)
        if proc.returncode == 0:
            buf = proc.stdout
            pos = 0
            n = len(buf)
            for rel in batch:
                if pos >= n:
                    out[rel] = None
                    continue
                nl = buf.find(b"\n", pos)
                if nl < 0:
                    out[rel] = None
                    pos = n
                    continue
                parts = buf[pos:nl].split(b" ")
                pos = nl + 1
                if len(parts) == 3 and parts[1] in (b"blob", b"tree", b"commit", b"tag") and parts[2].isdigit():
                    size = int(parts[2])
                    out[rel] = buf[pos : pos + size].decode("utf-8", errors="replace")
                    pos += size + 1
                else:
                    out[rel] = None
    for rel in unique:
        if rel not in out:
            old = subprocess.run(["git", "-C", str(root), "show", f"{base}:{rel}"], capture_output=True, text=True)
            out[rel] = old.stdout if old.returncode == 0 else None
    return out


def new_since(root: Path, base: str, caps: list[dict]) -> list[dict]:
    """The caps not in `base`'s copy of their file: what a branch adds (a review reads these)."""
    if not caps:
        return []
    run = lambda *a: subprocess.run(["git", "-C", str(root), *a], capture_output=True, text=True)
    with ThreadPoolExecutor(max_workers=2) as pool:
        f_branch = pool.submit(run, "diff", "--name-only", f"{base}...HEAD")
        f_dirty = pool.submit(run, "diff", "--name-only")
        changed = set(f_branch.result().stdout.split()) | set(f_dirty.result().stdout.split())
    candidate_files = list(dict.fromkeys(cap["file"] for cap in caps if cap["file"] in changed))
    if not candidate_files:
        return []
    base_texts = _read_base_blobs(root, base, candidate_files)
    before_by_file: dict[str, set[str]] = {}
    for rel in candidate_files:
        text = base_texts.get(rel)
        before_by_file[rel] = {c["name"] for c in caps_in(Path(rel), text)} if text is not None else set()
    return [
        cap for cap in caps
        if cap["file"] in changed and cap["name"] not in before_by_file.get(cap["file"], ())
    ]


def self_test() -> int:
    unmeasured = """
/// The most tasks one chat runs at once.
const MAX_RUNNING: usize = 32;
fn start() -> Result<(), E> {
    if running >= MAX_RUNNING {
        return Err(E::new("too many tasks; stop one first"));
    }
}
"""
    measured = """
/// Each is a thread.
/// Measured: one thread each, 2 MiB of stack address space.
pub(crate) const MAX_WAITS: usize = 64;
fn wait() { if waits.len() >= MAX_WAITS { return Err(refusal("too many waits")); } }
"""
    not_a_refusal = """
const MAX_ITEMS: usize = 8;
fn shown() { let n = items.len().min(MAX_ITEMS); if n == MAX_ITEMS { log::info!("full view"); } }
"""
    a_size = """
const OUTPUT_MAX_BYTES: usize = 1 << 20;
fn read() { if n > OUTPUT_MAX_BYTES { return Err(E::new("too large")); } }
"""
    # One sample per excluded class: each is a bound that refuses, but not a count of held work.
    not_counts = {
        "a line bound": "const MAX_LINE: usize = 65536;",
        "a frame bound": "const MAX_FRAME: usize = 1 << 24;",
        "a payload bound": "const MAX_PAYLOAD: usize = 4096;",
        "a title bound": "const MAX_TITLE: usize = 200;",
        "a pg identifier": "const APP_ID_NAME_MAX: usize = 63;",
        "a time bound": "const MAX_DEBOUNCE_SECONDS: u64 = 60;",
        "a nanosecond sample": "const KEY_SAMPLE_LIMIT_NS: u64 = 5_000;",
        "a depth bound": "const MAX_DEPTH: usize = 16;",
        "a retry bound": "const INTERFACE_RETRY_LIMIT: u32 = 64;",
        "a restart bound": "const MAX_RESTARTS: u32 = 5;",
        "a continuation bound": "const MAX_CONTINUATIONS: u64 = 50;",
        "a hop bound": "const MAX_PEER_HOPS: usize = 4;",
        "a symlink bound": "const MAX_SYMLINK_EXPANSIONS: usize = 40;",
        "a page default": "const DEFAULT_LIMIT: usize = 50;",
        "a clamp on a requested limit": "const MAX_DIRECTORY_LIMIT: u32 = 4096;",
        "a page of rows": "const MAX_WINDOW_ROWS: usize = 500;",
        "an argv bound": "const MAX_ARGS: usize = 256;",
        "an environment bound": "const MAX_PROCESS_ENVIRONMENT: usize = 512;",
    }
    for why, const in not_counts.items():
        name = const.split()[1].rstrip(":")
        sample = f"{const}\nfn f() {{ if n > {name} {{ return Err(E::new(\"too many\")); }} }}\n"
        assert caps_in(Path("e.rs"), sample) == [], f"{why} is no count cap"
    ring = """
const TOLD_LIMIT: usize = 256;
fn tell() { if told.len() >= TOLD_LIMIT { told.pop_front(); } told.push_back(id); }
"""
    assert caps_in(Path("f.rs"), ring) == [], "an eviction ring that never refuses is no cap"
    held = """
const MAX_PENDING: usize = 8;
fn hold() { if pending.len() >= MAX_PENDING { pending.pop_front(); return Err(E::new("refused")); } }
"""
    assert [c["name"] for c in caps_in(Path("g.rs"), held)] == ["MAX_PENDING"], "a ring that also refuses is a cap"
    in_flight = """
const MAX_PAGE_INFLIGHT: usize = 64;
fn call() { if slot.inflight >= MAX_PAGE_INFLIGHT { return refused("too many calls in flight"); } }
"""
    assert [c["name"] for c in caps_in(Path("h.rs"), in_flight)] == ["MAX_PAGE_INFLIGHT"], "calls in flight are a count"
    one = caps_in(Path("a.rs"), unmeasured)
    assert [(c["name"], c["value"], c["measured"]) for c in one] == [("MAX_RUNNING", "32", False)], one
    two = caps_in(Path("b.rs"), measured)
    assert [(c["name"], c["measured"]) for c in two] == [("MAX_WAITS", True)], two
    assert caps_in(Path("c.rs"), not_a_refusal) == [], "a clamp with no refusal is no cap"
    assert caps_in(Path("d.rs"), a_size) == [], "a byte bound is no count cap"
    print("count_caps self-test: ok")
    return 0


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--all", action="store_true", help="list measured caps too")
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("--new-since", metavar="BASE", help="only caps this branch adds over BASE")
    parser.add_argument("--root", type=Path, default=ROOT)
    args = parser.parse_args(argv)
    if args.self_test:
        return self_test()
    caps = scan(args.root)
    if args.new_since:
        caps = new_since(args.root, args.new_since, caps)
    shown = caps if args.all else [c for c in caps if not c["measured"]]
    if args.json:
        print(json.dumps({"caps": shown, "total": len(caps), "unmeasured": sum(not c["measured"] for c in caps)}, indent=2))
        return 0
    for cap in shown:
        mark = "measured" if cap["measured"] else "no Measured: line"
        print(f"{cap['file']}:{cap['line']} {cap['name']} = {cap['value']} ({mark})")
    unmeasured = sum(not c["measured"] for c in caps)
    print(f"{len(caps)} count caps that refuse work; {unmeasured} with no Measured: line", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
