#!/usr/bin/env python3
"""SPAWN-OWNER ratchet (cmuxterm-hq#9096, proposal 2): every task and process has an owner.

A task or process nobody owns outlives the thing that started it: a dev Mac collected ~1,900
orphan processes and busy loops that way. The owners are `cmux_scope::Scope` (`scope.spawn`,
`spawn_named`, `spawn_until_cancelled`: its owner's close cancels and joins it) for tasks, and
`cmux_process::Child` for processes (dropped while it runs, it ends its process group and is
reaped, unless `Child::detach(reason)` says why it outlives its handle).

This guard counts, per file of the Rust crates under cmux-tui/crates (product code: no `tests/`,
`benches/`, `examples/`, `*_tests.rs` or `tests.rs` file, no file a `#[cfg(test)] mod name;` declares
(`name.rs`, `name/mod.rs` or its `#[path]`) nor any file below that module: rust_test_modules.py, and nothing inside
an inline `#[cfg(test)] mod ... { }` block), the lines that start one with no owner:
  - `tokio::spawn(`, `tokio::task::spawn(`, `task::spawn(`;
  - `std::thread::spawn(`, `thread::spawn(`;
  - a bare `spawn(` in a file that imports one of those by name;
  - `.spawn()` (a process) in a file that names std's or tokio's process `Command`.
cmux-process and cmux-scope are the owners themselves and are not counted. A comment is not a
line. A text count, not a type check: fast enough for every push (well under a second). For the
exact list a crate's compiler sees, `--clippy -p CRATE` runs clippy's `disallowed_methods` with
scripts/cmux-next/spawn-owner-clippy/clippy.toml (through CLIPPY_CONF_DIR, so no other build
reads it: a clippy.toml under cmux-tui would turn every nested workspace's `-D warnings` red).

Existing sites are rows of scripts/cmux-next/spawn-owner-baseline.tsv (path, count). A file with
more than its row, or a new file with any, fails, with a `next:` line. A file with fewer prints a
note to lower its row; `--update` lowers it (and deletes a row at 0). Rows are never raised here:
the pre-push gate judges a push against the INSTALLED copy of the baseline, and CI
(`--base-ref REF`) fails a baseline whose row is above the base's or new, unless the rise is no more than
what the old cut-at-the-first-test-module reading missed in the base's own copy (debt now recorded). A file that moved
(baseline_renames.py: git's renames plus explicit seams) keeps its old path's row in both.

An error in the guard itself prints a warning and passes (fail open), as the other ratchets do.
Its rules are tested by tests/test_spawn_owner_ratchet.py.

Usage: scripts/cmux-next/check-spawn-owner.py [repo-root] [--list] [--update] [--base-ref REF]
       scripts/cmux-next/check-spawn-owner.py [repo-root] --init   (a new baseline only)
       scripts/cmux-next/check-spawn-owner.py [repo-root] --clippy -p CRATE [-p CRATE ...]
"""

from __future__ import annotations

import importlib.util
import json
import os
import re
import subprocess
import sys
import threading

CRATES_DIR = "cmux-tui/crates"
OWNERS = {"cmux-process", "cmux-scope"}
SKIP_DIRS = {"target", ".build", "tests", "benches", "examples", "fixtures", "node_modules"}
BASELINE = "scripts/cmux-next/spawn-owner-baseline.tsv"


def load_baseline_renames():
    """baseline_renames.py beside this file: the one rename map the pre-push gate reads too (None without it)."""
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "baseline_renames.py")
    if not os.path.isfile(path):
        return None
    spec = importlib.util.spec_from_file_location("cmux_next_baseline_renames", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


# A baseline allowance follows its file across a move: git's renames (`git diff -M`, across folders and crates)
# plus the explicit seams in baseline_renames.MOVED_BASELINE_PATHS. A new path inherits only from its old path,
# and only while the old path has no row of its own left, or, split, what its row no longer holds.
baseline_renames = load_baseline_renames()
MOVED_BASELINE_PATHS = baseline_renames.MOVED_BASELINE_PATHS if baseline_renames else {}
CLIPPY_CONF = "scripts/cmux-next/spawn-owner-clippy"
NEXT = ("next: spawn the task with its owner's `Scope::spawn` / `spawn_named` / `spawn_until_cancelled` "
        "(cmux-scope; the owner closes it), or start the process with `cmux_process::Command` and keep "
        "its `Child` (it ends with its owner; `Child::detach(reason)` when it must outlive it).")

TASK_SPAWN = re.compile(r"(?<![\w:])(?:tokio::(?:task::)?|task::|(?:std::)?thread::)spawn\s*\(")
SPAWN_IMPORT = re.compile(
    r"\buse\s+(?:tokio::(?:task::)?spawn\b|std::thread::spawn\b|tokio::(?:task::)?\{[^}]*\bspawn\b[^}]*\}"
    r"|std::thread::\{[^}]*\bspawn\b[^}]*\})")
BARE_SPAWN = re.compile(r"(?<![\w:.])spawn\s*\(")
RAW_COMMAND = re.compile(
    r"\b(?:std|tokio)::process::(?:Command\b|\{[^}]*\bCommand\b)|(?<![\w:])process::Command\b")
PROCESS_SPAWN = re.compile(r"\.spawn\(\s*\)")
COMMENT = re.compile(r"^\s*(//|/\*|\*(\s|/|$))")
TRIGGER = b"spawn"
HERE = os.path.dirname(os.path.abspath(__file__))


def load_test_modules():
    """rust_test_modules.py beside this file (a checkout's, or the installed copy's): `-I` puts no
    folder on sys.path."""
    spec = importlib.util.spec_from_file_location("rust_test_modules", os.path.join(HERE, "rust_test_modules.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


_TEST_MODULES = None


def product_text(text: str) -> str:
    """TEXT without its inline `#[cfg(test)] mod name { ... }` blocks (rust_test_modules.product_text: only each
    block is test code, product code after one still counts)."""
    global _TEST_MODULES
    if _TEST_MODULES is None:
        _TEST_MODULES = load_test_modules()
    return _TEST_MODULES.product_text(text)


_SPAWN_CONTEXT_B = (b"tokio::", b"task::", b"thread::", b"process::")


def matching_lines(text: str) -> list[tuple[int, str]]:
    if "spawn" not in text:
        return []
    if "tokio::" not in text and "task::" not in text and "thread::" not in text and "process::" not in text:
        return []
    if "#[cfg(" in text:
        text = product_text(text)
    patterns = [TASK_SPAWN]
    if ("tokio::" in text or "std::thread::" in text) and SPAWN_IMPORT.search(text):
        patterns.append(BARE_SPAWN)
    if "process::" in text and "Command" in text and RAW_COMMAND.search(text):
        patterns.append(PROCESS_SPAWN)
    found = []
    for number, line in enumerate(text.split("\n"), 1):
        if "spawn" not in line or COMMENT.match(line):
            continue
        code = line.split("//", 1)[0]
        if any(p.search(code) for p in patterns):
            found.append((number, line.rstrip()))
    return found


def _scan_spawn_chunk(paths: list[str]) -> tuple[set[str], set[str], list[tuple[str, list[tuple[int, str]]]]]:
    rtm = load_test_modules()
    local_tm = rtm.TestModules()
    cands: list[tuple[str, list[tuple[int, str]]]] = []
    for path in paths:
        try:
            with open(path, "rb") as f:
                raw = f.read()
        except OSError:
            continue
        local_tm.add_file(path, raw)
        if TRIGGER in raw and any(ctx in raw for ctx in _SPAWN_CONTEXT_B):
            found = matching_lines(raw.decode("utf-8", errors="replace"))
            if found:
                cands.append((path, found))
    return local_tm.files, local_tm.folders, cands


def scan(root: str) -> dict[str, list[tuple[int, str]]]:
    hits: dict[str, list[tuple[int, str]]] = {}
    base = os.path.join(root, CRATES_DIR)
    if not os.path.isdir(base):
        return hits
    # One read per file: the files that name a spawn wait until every `#[cfg(test)] mod name;` is known.
    rtm = load_test_modules()
    test_modules = rtm.TestModules()
    work: list[str] = []
    for crate in sorted(os.listdir(base)):
        if crate in OWNERS:
            continue
        top = os.path.join(base, crate)
        if not os.path.isdir(top):
            continue
        stack = [top]
        while stack:
            cur = stack.pop()
            subdirs: list[tuple[str, str]] = []
            rs_files: list[tuple[str, str]] = []
            try:
                with os.scandir(cur) as it:
                    for entry in it:
                        name = entry.name
                        try:
                            if entry.is_dir(follow_symlinks=False):
                                if name not in SKIP_DIRS and not name.startswith("."):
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
                for name, path in rs_files:
                    if rtm.is_test_name(name):
                        test_modules.add_file(path, b"")
                    else:
                        work.append(path)
            if subdirs:
                subdirs.sort(key=lambda item: item[0], reverse=True)
                for _, dpath in subdirs:
                    stack.append(dpath)
    candidates: list[tuple[str, list[tuple[int, str]]]] = []
    workers = min(os.cpu_count() or 1, 8)
    if (
        len(work) >= 256
        and workers >= 2
        and threading.active_count() == 1
        and getattr(sys.modules.get(__name__), "_scan_spawn_chunk", None) is _scan_spawn_chunk
    ):
        try:
            import multiprocessing
            from concurrent.futures import ProcessPoolExecutor

            chunk_size = max(128, (len(work) + workers * 2 - 1) // (workers * 2))
            chunks = [work[i:i + chunk_size] for i in range(0, len(work), chunk_size)]
            with ProcessPoolExecutor(workers, mp_context=multiprocessing.get_context("fork")) as pool:
                for files, folders, cands in pool.map(_scan_spawn_chunk, chunks):
                    test_modules.files.update(files)
                    for folder in folders:
                        test_modules._add_folder(folder)
                    candidates.extend(cands)
            work = []
        except (OSError, ValueError):
            pass
    if work:
        files, folders, cands = _scan_spawn_chunk(work)
        test_modules.files.update(files)
        for folder in folders:
            test_modules._add_folder(folder)
        candidates.extend(cands)
    root_prefix = root.rstrip(os.sep) + os.sep
    plen = len(root_prefix)
    for path, found in candidates:
        if test_modules.contains(path):
            continue
        rel = path[plen:].replace(os.sep, "/") if path.startswith(root_prefix) else os.path.relpath(path, root).replace(os.sep, "/")
        hits[rel] = found
    return hits


def parse_baseline(text: str) -> dict[str, int]:
    rows: dict[str, int] = {}
    for line in text.splitlines():
        if not line or line.startswith("#"):
            continue
        parts = line.split("\t")
        if len(parts) < 2 or not parts[1].isdigit():
            print(f"check-spawn-owner: bad baseline row: {line!r}", file=sys.stderr)
            sys.exit(2)
        rows[parts[0]] = int(parts[1])
    return rows


HEADER = ("# path\tlines that spawn a task or process with no owner (check-spawn-owner.py; rows only go down:\n"
          "# move a site to Scope::spawn or cmux_process::Child, then lower its row with --update)\n")


def write_baseline(root: str, rows: dict[str, int]) -> None:
    with open(os.path.join(root, BASELINE), "w", encoding="utf-8") as f:
        f.write(HEADER)
        for path, count in sorted(rows.items()):
            if count > 0:
                f.write(f"{path}\t{count}\n")


def read_baseline(root: str) -> dict[str, int]:
    path = os.path.join(root, BASELINE)
    if not os.path.exists(path):
        return {}
    with open(path, encoding="utf-8") as f:
        return parse_baseline(f.read())


def base_baseline(root: str, ref: str) -> dict[str, int] | None:
    shown = subprocess.run(["git", "-C", root, "show", f"{ref}:{BASELINE}"], capture_output=True, text=True)
    return parse_baseline(shown.stdout) if shown.returncode == 0 else None


# The reading before 2026-11-28: a file stopped at its first inline test module, so code after a mid-file one
# was never counted. Kept only to size what that reading hid.
_OLD_CUT = re.compile(r"^#\[cfg\(test\)\]\s*\n(?:#\[[^\n]*\]\s*\n)*(?:pub(?:\([^)]*\))?\s+)?mod\s+\w+\s*\{",
                      re.MULTILINE)


def hidden_in_base(root: str, ref: str, path: str) -> int:
    """The unowned spawn lines REF's copy of PATH has that the old cut-at-the-first-test-module reading missed
    (0 when REF has no such file). Only that much may enter the baseline as recorded debt; a spawn the old
    reading also saw is a base red or a raise, judged as before."""
    shown = subprocess.run(["git", "-C", root, "show", f"{ref}:{path}"], capture_output=True)
    if shown.returncode != 0:
        return 0
    text = shown.stdout.decode("utf-8", errors="replace")
    cut = _OLD_CUT.search(text)
    return max(0, len(matching_lines(text)) - len(matching_lines(text[:cut.start()] if cut else text)))


def note(msg: str) -> None:
    """A judgment that passes (a carried or recorded row): an Actions notice under GITHUB_ACTIONS, so
    scripts/ci/new_red_only.sh, which drops `::notice` lines, never reads it as a failure the base lacks
    (#75167: a split's carry note was the one "new" line against a base red for other reasons)."""
    print(f"::notice title=check-spawn-owner::{msg}" if os.environ.get("GITHUB_ACTIONS") else msg)


def judge_against_base(rows: dict[str, int], base: dict[str, int] | None, ref: str,
                       moved: dict[str, str] | None = None, root: str = ".") -> int:
    """1 when the baseline has a row above the base's copy, or one the base had not (a new file's
    debt): the baseline only goes down. A base with no baseline file judges nothing. MOVED ({new
    path: old path}, baseline_renames.renames) lets a moved file's row read its old path's base row."""
    moved = MOVED_BASELINE_PATHS if moved is None else moved
    if base is None:
        print(f"check-spawn-owner: {ref} has no {BASELINE}; the baseline is not judged against it")
        return 0
    status = 0
    # A split (an explicit seam whose old path keeps a row) carries what the old path's base row no longer
    # holds, shared by its new paths in order: the two files' rows together never pass the base's one row.
    left = {old: base[old] - rows[old] for old in set(moved.values()) if old in base and old in rows}
    for path, count in sorted(rows.items()):
        base_count = base.get(path)
        moved_from = moved.get(path)
        if base_count is None and moved_from in base and moved_from not in rows:
            base_count = base[moved_from]
            note(f"check-spawn-owner: {BASELINE} carries {moved_from} -> {path} at {count} "
                  f"(base {ref}: {base_count})")
        elif base_count is None and left.get(moved_from, 0) > 0:
            base_count = min(count, left[moved_from])
            left[moved_from] -= base_count
            note(f"check-spawn-owner: {BASELINE} carries {base_count} of {moved_from}'s base row "
                  f"{base[moved_from]} -> {path} (split; {moved_from} now {rows[moved_from]})")
        if count > (base_count or 0) and count <= (base_count or 0) + hidden_in_base(root, ref, path):
            # Debt the base's own file already held, which the old reading missed (a mid-file inline test
            # module hid everything after it): recorded, not added.
            note(f"check-spawn-owner: {BASELINE} records {path} at {count}: the old reading missed that "
                  f"many in {ref}'s own copy (base row {(base_count or 0)})")
        elif count > (base_count or 0):
            status = 1
            print(f"check-spawn-owner: {BASELINE} raises {path} to {count} (base {ref}: {(base_count or 0)}). "
                  "The baseline only goes down.", file=sys.stderr)
    if status:
        print(NEXT, file=sys.stderr)
    return status


def clippy(root: str, crates: list[str]) -> int:
    """Clippy's own `disallowed_methods` findings for CRATES, counted per file beside the baseline."""
    env = dict(os.environ, CLIPPY_CONF_DIR=os.path.join(root, CLIPPY_CONF))
    args = ["cargo", "clippy", "--message-format=json", "--quiet"]
    for crate in crates:
        args += ["-p", crate]
    args += ["--", "-A", "clippy::all", "-W", "clippy::disallowed_methods"]
    out = subprocess.run(args, cwd=os.path.join(root, "cmux-tui"), env=env, capture_output=True, text=True)
    counts: dict[str, set[int]] = {}
    for line in out.stdout.splitlines():
        try:
            message = json.loads(line).get("message") or {}
        except json.JSONDecodeError:
            continue
        if (message.get("code") or {}).get("code") != "clippy::disallowed_methods":
            continue
        for span in message.get("spans", []):
            if span.get("is_primary"):
                path = os.path.normpath(os.path.join("cmux-tui", span["file_name"])).replace(os.sep, "/")
                counts.setdefault(path, set()).add(span["line_start"])
    baseline = read_baseline(root)
    for path, lines in sorted(counts.items()):
        print(f"{path}\tclippy {len(lines)}\tbaseline {baseline.get(path, 0)}")
    print(f"check-spawn-owner: clippy found {sum(len(v) for v in counts.values())} line(s) in {len(counts)} file(s)"
          f" (cargo exit {out.returncode})")
    return 0 if out.returncode == 0 else 2


def main(argv: list[str]) -> int:
    flags = {"--list", "--update", "--init"}
    args, base_ref, crates, use_clippy = [], None, [], False
    it = iter(argv)
    for a in it:
        if a == "--base-ref":
            base_ref = next(it)
        elif a == "-p":
            crates.append(next(it))
        elif a == "--clippy":
            use_clippy = True
        elif a not in flags:
            args.append(a)
    root = os.path.abspath(args[0]) if args else os.getcwd()
    if use_clippy:
        return clippy(root, crates)
    hits = scan(root)
    if "--list" in argv:
        for rel, found in sorted(hits.items()):
            for number, line in found:
                print(f"{rel}:{number}: {line.strip()}")
        return 0
    if "--init" in argv:
        # Only where there is no baseline yet: an existing one only goes down.
        if os.path.exists(os.path.join(root, BASELINE)):
            print(f"check-spawn-owner: {BASELINE} exists; --init writes a new one only", file=sys.stderr)
            return 2
        write_baseline(root, {rel: len(found) for rel, found in hits.items()})
        print(f"check-spawn-owner: wrote {BASELINE}: {sum(len(v) for v in hits.values())} line(s) in {len(hits)} file(s)")
        return 0
    baseline = read_baseline(root)
    status = 0
    for rel, found in sorted(hits.items()):
        allowed = baseline.get(rel, 0)
        if len(found) > allowed:
            status = 1
            what = "a new file" if rel not in baseline else f"baseline {allowed}"
            print(f"check-spawn-owner: {rel} has {len(found)} spawn line(s) with no owner ({what}).", file=sys.stderr)
            for number, line in found:
                print(f"  {rel}:{number}: {line.strip()}", file=sys.stderr)
    if status:
        print(NEXT, file=sys.stderr)
    lowered = {}
    for rel, allowed in sorted(baseline.items()):
        count = len(hits.get(rel, []))
        if count < allowed:
            lowered[rel] = count
            if "--update" not in argv:
                print(f"check-spawn-owner: {rel} now has {count} spawn line(s) with no owner, baseline {allowed}. "
                      f"Lower its row: scripts/cmux-next/check-spawn-owner.py --update", file=sys.stderr)
    if "--update" in argv and lowered:
        write_baseline(root, {**baseline, **lowered})
        for rel, count in lowered.items():
            print(f"check-spawn-owner: lowered {rel} {baseline[rel]} -> {count}")
    if base_ref:
        status |= judge_against_base(read_baseline(root), base_baseline(root, base_ref), base_ref,
                                     baseline_renames.renames(root, base_ref) if baseline_renames else None,
                                     root)
    if status == 0:
        total = sum(min(len(v), baseline.get(k, 0)) for k, v in hits.items())
        print(f"check-spawn-owner: ok ({total} baselined line(s) in {len(hits)} file(s))")
    return status


def guarded_main(argv: list[str]) -> int:
    """`main`, failing open on a bug in the guard (not on a finding)."""
    try:
        return main(argv)
    except SystemExit:
        raise
    except Exception as error:  # noqa: BLE001 - fail open on any guard bug
        print(f"check-spawn-owner: WARNING: the guard failed ({type(error).__name__}: {error}); not applied.",
              file=sys.stderr)
        return 0


if __name__ == "__main__":
    sys.exit(guarded_main(sys.argv[1:]))
