#!/usr/bin/env python3
"""NO-RAW-SPAWN ratchet (reviews 1 and 2 of pl-holder-11).

The cmux daemon is multithreaded and receives descriptors it must never pass
on: a terminal's PTY master and its output ring arrive over the holder link.
On macOS a received descriptor stays inheritable from the `recvmsg` to the
`fcntl(F_SETFD)` after it, and a child another daemon thread spawns in that
window inherits it for its whole life. Only the spawning side can close that
window: every child of the daemon starts through `cmux_process::Command`
(`posix_spawn` with `POSIX_SPAWN_CLOEXEC_DEFAULT` on macOS), which passes
descriptors 0-2 and the ones it is given, and no other.

This guard fails on a raw spawn in the daemon's crates (cmux-tui-core,
cmux-tui, cmux-tui-platform, cmux-pty; product code, not tests):
  - naming std's or tokio's process `Command` (a `use` of it, or its path);
  - `Command::new(` in a file that does not import `cmux_process`'s
    `Command` by name (a glob such as `use super::*` cannot be read here,
    so a file says which `Command` it means: `use cmux_process::Command`,
    or the path `cmux_process::Command::new`);
  - `pre_exec` (std's fork-and-exec hook);
  - `libc::fork`, `vfork`, `posix_spawn`, `posix_spawnp`, an `exec*` call,
    `forkpty`, `nix::unistd::fork`.
Other crates are separate processes that never receive these descriptors.

Existing sites are listed in scripts/cmux-next/raw-spawn-baseline.tsv with
the number of matching lines per FILE and the owner that moves them. A file
with more matches than its row, or with matches and no row, fails: a site
moved out of one file cannot come back in another. A file with fewer
matches than its row only prints a note to lower the row (exit 0): the
pre-push hook judges the push against the INSTALLED copy of this
baseline, so a refusal there would refuse every push that moves a site.

It runs in the local pre-push gate only (no CI step; written under the
2026-10-23 no-new-CI rule, since lifted), which refuses a push whose tree
has a raw-spawn finding the base tree did not have. An error in the guard
itself prints a warning and passes (fail open): a bug here must not block
every push. Its rules are tested by
scripts/cmux-next/tests/check-no-raw-spawn.test.sh, which
tests/test_cmux_next_prepush_gate.py runs.

Usage: scripts/cmux-next/check-no-raw-spawn.py [repo-root] [--list]
  --list  print every matching line and exit 0.
"""

from __future__ import annotations

import contextlib
import importlib.util
import multiprocessing
import os
import re
import sys
import threading

CRATES = ("cmux-tui-apps", "cmux-tui-git", "cmux-tui-hosts", "cmux-tui-link-sync", "cmux-tui-runtime", "cmux-tui-core", "cmux-tui", "cmux-tui-platform", "cmux-pty")
SKIP_DIRS = {"target", ".build", "tests", "benches", "examples", "fixtures"}
BASELINE = "scripts/cmux-next/raw-spawn-baseline.tsv"

ALWAYS = re.compile(
    r"\b(?:std|tokio)::process::Command\b"
    r"|\bprocess::Command::new\b"
    r"|\.pre_exec\s*\("
    r"|\blibc::(?:fork|vfork|posix_spawnp?|execvp?e?|execl[pe]?|forkpty)\s*\("
    r"|\bnix::unistd::fork\b"
)
_ALWAYS_PROCESS_CMD = re.compile(r"\b(?:std|tokio)::process::Command\b|\bprocess::Command::new\b")
_ALWAYS_PRE_EXEC = re.compile(r"\.pre_exec\s*\(")
_ALWAYS_LIBC = re.compile(r"\blibc::(?:fork|vfork|posix_spawnp?|execvp?e?|execl[pe]?|forkpty)\s*\(")
_ALWAYS_NIX = re.compile(r"\bnix::unistd::fork\b")
# `use std::process::{..., Command, ...}`, on one line or several.
PROCESS_GROUP = re.compile(r"\buse\s+(?:std|tokio)::process::\{[^}]*\}")
COMMAND_WORD = re.compile(r"\bCommand\b")
HELPER_COMMAND_IMPORT = re.compile(r"\buse\s+cmux_process::(?:Command\b|\{[^}]*\bCommand\b)")
COMMAND_NEW = re.compile(r"(?<![\w:])Command::new\s*\(")
COMMENT = re.compile(r"^\s*(//|/\*|\*(\s|/|$))")
# Every pattern needs one of these words: a file without them is skipped
# unread past its bytes (most of the 1,600 files), which keeps the guard
# under a second.
TRIGGERS = (b"Command", b"pre_exec", b"fork", b"posix_spawn", b"libc::exec")
_COMMAND_NEW_NEEDLE = "Command::new"
_COMMAND_NEW_LEN = len(_COMMAND_NEW_NEEDLE)


def matching_lines(text: str) -> list[tuple[int, str]]:
    """Each line with a raw spawn, once, comments left out. The patterns run
    on the whole text (a regex per file, not per line)."""
    hit_offsets: list[int] = []
    if "process::Command" in text:
        hit_offsets.extend(match.start() for match in _ALWAYS_PROCESS_CMD.finditer(text))
    if ".pre_exec" in text:
        hit_offsets.extend(match.start() for match in _ALWAYS_PRE_EXEC.finditer(text))
    if "libc::" in text:
        hit_offsets.extend(match.start() for match in _ALWAYS_LIBC.finditer(text))
    if "nix::unistd::fork" in text:
        hit_offsets.extend(match.start() for match in _ALWAYS_NIX.finditer(text))
    if "::process::{" in text and "Command" in text:
        for group in PROCESS_GROUP.finditer(text):
            g_start = group.start()
            hit_offsets.extend(g_start + word.start() for word in COMMAND_WORD.finditer(group.group()))
    if _COMMAND_NEW_NEEDLE in text:
        has_helper = ("cmux_process::" in text) and bool(HELPER_COMMAND_IMPORT.search(text))
        if not has_helper:
            find = text.find
            match_cmd_new = COMMAND_NEW.match
            pos = find(_COMMAND_NEW_NEEDLE)
            while pos != -1:
                if match_cmd_new(text, pos) is not None:
                    hit_offsets.append(pos)
                pos = find(_COMMAND_NEW_NEEDLE, pos + _COMMAND_NEW_LEN)
    if not hit_offsets:
        return []
    lines = text.split("\n")
    numbers = sorted({text.count("\n", 0, offset) + 1 for offset in hit_offsets})
    return [(n, lines[n - 1].rstrip()) for n in numbers if not COMMENT.match(lines[n - 1])]


def load_test_modules():
    """rust_test_modules.py beside this file (a checkout's, or the installed copy's): `-I` puts no
    folder on sys.path. It names the files a `#[cfg(test)] mod name;` makes test code."""
    here = os.path.dirname(os.path.abspath(__file__))
    spec = importlib.util.spec_from_file_location("rust_test_modules", os.path.join(here, "rust_test_modules.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _has_trigger_b(raw: bytes) -> bool:
    return (
        b"Command" in raw
        or b"pre_exec" in raw
        or b"fork" in raw
        or b"posix_spawn" in raw
        or b"libc::exec" in raw
    )


@contextlib.contextmanager
def _managed_fork_pool(workers: int):
    """Yield a bounded fork pool, closing/joining on normal exit and terminating/joining on BaseException."""
    if workers < 2 or not hasattr(os, "fork"):
        yield None
        return
    try:
        pool = multiprocessing.get_context("fork").Pool(processes=workers)
    except (OSError, ValueError):
        yield None
        return
    try:
        yield pool
    except BaseException:
        pool.terminate()
        pool.join()
        raise
    else:
        pool.close()
        pool.join()


_RAW_SPAWN_WORK: list[tuple[int, str, str, bool, bool]] | None = None
_RAW_SPAWN_RTM = None


def _scan_raw_spawn_chunk(
    items: list[tuple[int, str, str, bool, bool]],
    rtm,
) -> tuple[list[tuple[int, str, str, list[tuple[int, str]]]], dict[int, tuple[set[str], set[str]]]]:
    out: list[tuple[int, str, str, list[tuple[int, str]]]] = []
    local_mods: dict[int, object] = {}
    for crate_idx, path, rel, scan_proc, check_rtm in items:
        try:
            with open(path, "rb") as f:
                raw = f.read()
        except OSError:
            continue
        decoded: str | None = None
        if check_rtm and b"#[cfg(" in raw and b"mod " in raw:
            tm = local_mods.get(crate_idx)
            if tm is None:
                tm = rtm.TestModules()
                local_mods[crate_idx] = tm
            decoded = raw.decode("utf-8", errors="replace")
            tm._add_decls(path, decoded)
        if not scan_proc or not _has_trigger_b(raw):
            continue
        text = decoded if decoded is not None else raw.decode("utf-8", errors="replace")
        found = matching_lines(text)
        if found:
            out.append((crate_idx, rel, path, found))
    return out, {idx: (tm.files, tm.folders) for idx, tm in local_mods.items()}


def _scan_raw_spawn_slice(
    bounds: tuple[int, int],
) -> tuple[list[tuple[int, str, str, list[tuple[int, str]]]], dict[int, tuple[set[str], set[str]]]]:
    assert _RAW_SPAWN_WORK is not None
    return _scan_raw_spawn_chunk(_RAW_SPAWN_WORK[bounds[0]:bounds[1]], _RAW_SPAWN_RTM)


def scan(root: str) -> dict[str, list[tuple[int, str]]]:
    global _RAW_SPAWN_WORK, _RAW_SPAWN_RTM
    hits: dict[str, list[tuple[int, str]]] = {}
    rtm = load_test_modules()
    rtm_skip = rtm.SKIP_DIRS
    root_prefix = root.rstrip(os.sep) + os.sep
    prefix_len = len(root_prefix)
    # Single fused walk + single COW fork pool across all CRATES (avoids separate rust_test_modules.scan
    # walks/reads per crate).
    test_modules_by_crate: dict[int, object] = {}
    work: list[tuple[int, str, str, bool, bool]] = []
    for crate_idx, crate in enumerate(CRATES):
        base = os.path.join(root, "cmux-tui", "crates", crate, "src")
        if not os.path.isdir(base):
            continue
        tm = rtm.TestModules()
        test_modules_by_crate[crate_idx] = tm
        stack: list[tuple[str, bool, bool]] = [(base, False, False)]
        while stack:
            dirpath, in_proc_skip, in_dot = stack.pop()
            subdirs: list[tuple[str, str, bool, bool]] = []
            file_entries: list[tuple[str, str]] = []
            try:
                with os.scandir(dirpath) as it:
                    for entry in it:
                        name = entry.name
                        try:
                            is_dir = entry.is_dir(follow_symlinks=True)
                        except OSError:
                            continue
                        if is_dir:
                            if entry.is_symlink() or name in rtm_skip:
                                continue
                            next_proc_skip = in_proc_skip or (name in SKIP_DIRS)
                            next_dot = in_dot or name.startswith(".")
                            if next_proc_skip and next_dot:
                                continue
                            subdirs.append((name, entry.path, next_proc_skip, next_dot))
                            continue
                        if not name.endswith(".rs"):
                            continue
                        try:
                            if not entry.is_file(follow_symlinks=True):
                                continue
                        except OSError:
                            continue
                        file_entries.append((name, entry.path))
            except OSError:
                continue
            subdirs.sort(reverse=True)
            for _, p, ps, dt in subdirs:
                stack.append((p, ps, dt))
            file_entries.sort()
            for name, path in file_entries:
                if rtm.is_test_name(name):
                    if not in_dot:
                        tm._add_folder(rtm.module_folder(path))
                    continue
                rel = (
                    path[prefix_len:].replace(os.sep, "/")
                    if path.startswith(root_prefix)
                    else os.path.relpath(path, root).replace(os.sep, "/")
                )
                scan_proc = not in_proc_skip
                check_rtm = not in_dot
                if scan_proc or check_rtm:
                    work.append((crate_idx, path, rel, scan_proc, check_rtm))

    workers = min(os.cpu_count() or 1, 8)
    raw_hits: list[tuple[int, str, str, list[tuple[int, str]]]] = []
    if (
        len(work) >= 256
        and workers >= 2
        and threading.active_count() == 1
        and getattr(sys.modules.get(__name__), "_scan_raw_spawn_slice", None) is _scan_raw_spawn_slice
    ):
        chunk_size = max(64, (len(work) + workers * 2 - 1) // (workers * 2))
        bounds = [(i, min(i + chunk_size, len(work))) for i in range(0, len(work), chunk_size)]
        prev_work, prev_rtm = _RAW_SPAWN_WORK, _RAW_SPAWN_RTM
        _RAW_SPAWN_WORK, _RAW_SPAWN_RTM = work, rtm
        try:
            with _managed_fork_pool(workers) as pool:
                if pool is not None:
                    for batch, mods in pool.map(_scan_raw_spawn_slice, bounds):
                        raw_hits.extend(batch)
                        for idx, (r_files, r_folders) in mods.items():
                            tm = test_modules_by_crate[idx]
                            tm.files.update(r_files)
                            for folder in r_folders:
                                tm._add_folder(folder)
                else:
                    batch, mods = _scan_raw_spawn_chunk(work, rtm)
                    raw_hits.extend(batch)
                    for idx, (r_files, r_folders) in mods.items():
                        tm = test_modules_by_crate[idx]
                        tm.files.update(r_files)
                        for folder in r_folders:
                            tm._add_folder(folder)
        finally:
            _RAW_SPAWN_WORK, _RAW_SPAWN_RTM = prev_work, prev_rtm
    else:
        batch, mods = _scan_raw_spawn_chunk(work, rtm)
        raw_hits.extend(batch)
        for idx, (r_files, r_folders) in mods.items():
            tm = test_modules_by_crate[idx]
            tm.files.update(r_files)
            for folder in r_folders:
                tm._add_folder(folder)

    for crate_idx, rel, path, found in raw_hits:
        if test_modules_by_crate[crate_idx].contains(path):
            continue
        hits[rel] = found
    return hits


def read_baseline(root: str) -> dict[str, tuple[int, str]]:
    rows: dict[str, tuple[int, str]] = {}
    path = os.path.join(root, BASELINE)
    if not os.path.exists(path):
        return rows
    with open(path, encoding="utf-8") as f:
        for raw in f:
            line = raw.rstrip("\n")
            if not line or line.startswith("#"):
                continue
            parts = line.split("\t")
            if len(parts) < 3 or not parts[1].isdigit() or not parts[2]:
                print(f"check-no-raw-spawn: bad baseline row: {line!r}", file=sys.stderr)
                sys.exit(2)
            rows[parts[0]] = (int(parts[1]), parts[2])
    return rows


def main(argv: list[str]) -> int:
    args = [a for a in argv if not a.startswith("--")]
    root = os.path.abspath(args[0]) if args else os.getcwd()
    hits = scan(root)
    if "--list" in argv:
        for rel, found in sorted(hits.items()):
            for number, line in found:
                print(f"{rel}:{number}: {line.strip()}")
        return 0
    baseline = read_baseline(root)
    status = 0
    for rel, found in sorted(hits.items()):
        allowed = baseline.get(rel, (0, ""))[0]
        if len(found) > allowed:
            status = 1
            print(
                f"check-no-raw-spawn: {rel} has {len(found)} raw-spawn line(s), baseline {allowed}. "
                "A daemon child must start through cmux_process::Command (it passes descriptors "
                "0-2 and the ones it is given; a raw spawn can pass a PTY master or ring the "
                "daemon is receiving on another thread).",
                file=sys.stderr,
            )
            for number, line in found:
                print(f"  {rel}:{number}: {line.strip()}", file=sys.stderr)
    for rel, (allowed, _) in sorted(baseline.items()):
        count = len(hits.get(rel, []))
        if count < allowed:
            print(
                f"check-no-raw-spawn: {rel} now has {count} raw-spawn line(s), baseline {allowed}. "
                f"Lower its row in {BASELINE} to {count}" + (" (delete the row)" if count == 0 else "") + ".",
                file=sys.stderr,
            )
    if status == 0:
        print(f"check-no-raw-spawn: ok ({sum(len(v) for v in hits.values())} baselined line(s) in {len(hits)} file(s))")
    return status


def guarded_main(argv: list[str]) -> int:
    """`main`, failing open on a bug in the guard (not on a finding)."""
    try:
        return main(argv)
    except SystemExit:
        raise
    except Exception as error:  # noqa: BLE001 - fail open on any guard bug
        print(f"check-no-raw-spawn: WARNING: the guard failed ({type(error).__name__}: {error}); "
              "not applied. Tell the Performance Lead (PL-holder) with this line.", file=sys.stderr)
        return 0


if __name__ == "__main__":
    sys.exit(guarded_main(sys.argv[1:]))
