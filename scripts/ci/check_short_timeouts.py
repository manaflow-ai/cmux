#!/usr/bin/env python3
"""Ratchet short hard timeouts in the app/daemon and agent request paths.

The checked-in allowlist is a snapshot of the debt on the base branch.  A
new hit, a raised count, or a fixed hit whose allowlist count was not lowered
is an error.  ``--update`` regenerates the snapshot after an intentional
timeout fix lands.
"""

from __future__ import annotations

import argparse
import bisect
import contextlib
import json
import multiprocessing
import os
import re
import shutil
import subprocess
import sys
import threading
from pathlib import Path
from typing import Iterable

ROOT = Path(__file__).resolve().parents[2]
ALLOWLIST = ROOT / "tests" / "short-timeout-allowlist.json"
FLOOR_MS = 30_000

PATH_PREFIXES = (
    "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/",
    "Packages/macOS/CmuxNext/Sources/CmuxNextApp/",
    "Packages/macOS/CmuxNext/Sources/CmuxNextApps/",
    "cmux-tui/crates/acpmux/src/",
    "cmux-tui/crates/cmux-tui/src/cli/",
    "webviews/src/agent-session/",
)
SOURCE_SUFFIXES = {".swift", ".rs", ".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs"}
CANDIDATE = re.compile(r"seconds|milliseconds|from_secs|from_millis|timeout|deadline|SO_(?:SNDTIMEO|RCVTIMEO)", re.I)
CANDIDATE_GIT_GREP = "seconds|milliseconds|from_secs|from_millis|timeout|deadline|SO_SNDTIMEO|SO_RCVTIMEO"

NUM = r"(?:\d[\d_]*)(?:\.\d+)?"
SWIFT_DURATION = re.compile(rf"\.(seconds|milliseconds)\(\s*({NUM})\s*\)")
SWIFT_DEADLINE_WORD = re.compile(r"\b(?:deadline|timeout)\b", re.I)
SWIFT_TIMEOUT_INTERVAL = re.compile(rf"\btimeoutInterval\s*=\s*({NUM})\b")
SWIFT_SOCKET_TIMEOUT = re.compile(r"\bSO_(?:SNDTIMEO|RCVTIMEO)\b")

RUST_DURATION = re.compile(rf"\bDuration::from_(secs|millis)\(\s*({NUM})\s*\)")
RUST_CONST_NAME = re.compile(r"\b(?:const|static)\s+\w*(?:TIMEOUT|BUDGET|DEADLINE|WAIT)\w*\b", re.I)
RUST_TIMEOUT_CALL = re.compile(r"(?:tokio::time::timeout|\.timeout\s*\(|\bwait_timeout\b)")
# A `const`/`static` whose own name says it spaces tries (a backoff's first or largest step, a retry or
# reconnect wait, a poll interval, a progress note) is no timeout, whatever TIMEOUT constant is declared or
# called next to it; a name that also says TIMEOUT, BUDGET or DEADLINE is still judged as one.
RUST_CONST_DECL = re.compile(r"\b(?:const|static)\s+(\w+)\s*:")
RUST_GATE_NAME = re.compile(r"TIMEOUT|BUDGET|DEADLINE", re.I)
RUST_PACE_NAME = re.compile(r"BACKOFF|RETRY|RECONNECT|RESTART|FIRST_WAIT|POLL|INTERVAL|NOTE|PAUSE|EVERY", re.I)

TS_HARD_TIMEOUT = re.compile(
    rf"\b(?:[A-Za-z_]*timeout(?:Ms|_ms)|[A-Za-z_]*deadline)\b\s*(?:\??\s*:\s*[^=,;]+)?(?:=|:)[^;\n]*?({NUM})\b",
    re.I,
)

TIMEOUT_COMMENT = re.compile(r"(?:\/\/|#)\s*timeout:\s*\S", re.I)
_MASK_TOKEN = re.compile(
    r'//[^\n]*|/\*.*?\*/|"""(?:\\.|(?!""").)*"""|"(?:\\.|[^"\\\n])*"|\'(?:\\.|[^\'\\\n])*\'|`(?:\\.|[^`\\\n])*`',
    re.S,
)


def _mask(text: str) -> str:
    """Blank comments and string literals while preserving line positions."""

    def blank(match: re.Match[str]) -> str:
        chunk = match.group(0)
        if "\n" not in chunk:
            return " " * len(chunk)
        return "\n".join(" " * len(part) for part in chunk.split("\n"))

    return _MASK_TOKEN.sub(blank, text)


# A test-only attribute: `#[cfg(test)]`, or `#[cfg(all(..., test, ...))]` with `test` one of all's own predicates
# (cmux#66007 sharded acpmux's test modules behind `#[cfg(all(test, acpmux_tests_cli))]` and the like; a predicate
# may hold one level of parentheses, `all(test, not(target_os = "linux"))`). `any(test, ...)` and `not(test)` are not.
_CFG_PREDICATE = r"(?:[^(),]|\([^()]*\))+"
RUST_TEST_CFG = re.compile(
    r"#\s*\[\s*cfg\s*\(\s*(?:test|all\s*\(\s*(?:" + _CFG_PREDICATE + r",\s*)*test\s*(?:,\s*" + _CFG_PREDICATE
    + r")*,?\s*\))\s*\)\s*\]"
)
_WHERE = re.compile(r"\bwhere\b")


def _test_item_end(masked: str, start: int) -> int | None:
    """The index of the last character of the item a test-only attribute ending at START gates, never past it: its
    `;` when it ends with one at the top level (`mod tests;`, a `use`, a `const`); its `,` (a struct field, an enum
    variant, a struct literal's field; not a `where` clause's); the character before a `}` that closes the scope
    around it (the last field, with no comma); else the `}` closing its first block. Before, a `#[cfg(test)] mod
    tests;` blanked everything up to the end of the next block, so the production code after it (agent_login.rs's
    URL_WAIT, login_env.rs's TIMEOUT) was never scanned. Only a `,` waits out a generic's `<...>` (`impl<A, B>`;
    a comparison's or an arrow's `<`/`>` is not one: rustfmt spaces a comparison, and `->`, `=>`, `>=`), so a
    misread `<` can at most end the item at its next `;` or block, never later."""

    depth = 0
    angles = 0
    for i in range(start, len(masked)):
        char = masked[i]
        before = masked[i - 1] if i > 0 else " "
        if char in "([":
            depth += 1
        elif char in ")]":
            depth = max(depth - 1, 0)
        elif char == "<" and (before.isalpha() or before in "_:"):
            angles += 1
        elif char == ">" and angles and not before.isspace() and before not in "-=" and masked[i + 1 : i + 2] != "=":
            angles -= 1
        elif depth:
            continue
        elif char == ";":
            return i
        elif char == "," and not angles and not _WHERE.search(masked, start, i):
            return i
        elif char == "}":
            return i - 1
        elif char == "{":
            braces = 0
            for j in range(i, len(masked)):
                if masked[j] == "{":
                    braces += 1
                elif masked[j] == "}":
                    braces -= 1
                    if braces == 0:
                        return j
            return None
    return None


def _strip_rust_test_modules(masked: str) -> str:
    """Blank each test-only item (``#[cfg(test)] mod ... { ... }``, ``#[cfg(all(test, ...))] fn ...``) in
    already-masked Rust."""

    out = list(masked)
    for match in reversed(list(RUST_TEST_CFG.finditer(masked))):
        closing = _test_item_end(masked, match.end())
        if closing is None:
            continue
        for i in range(match.start(), closing + 1):
            if masked[i] != "\n":
                out[i] = " "
    return "".join(out)


def _value(number: str, unit: str) -> float:
    value = float(number.replace("_", ""))
    return value if unit in {"milliseconds", "millis"} else value * 1000


def _rust_test_file(rel: str) -> bool:
    """A Rust file only a test build compiles: ``*_tests.rs``, or any file in a ``tests`` or
    ``*_tests`` folder (``#[cfg(test)] mod outbound_queue_tests;`` whose cases are files)."""

    if not rel.endswith(".rs"):
        return False
    folders = rel.split("/")[:-1]
    return rel.endswith("_tests.rs") or any(f == "tests" or f.endswith("_tests") for f in folders)


# Past the line above, a reason may sit higher in the comment or attribute block right above the hit: one that
# wraps onto a second line, or sits above `#[cfg(...)]` or a Swift `@attribute`, still belongs to the timeout.
_COMMENT_OR_ATTRIBUTE = re.compile(r"^\s*(?://|/\*|\*|#\[|#!\[|@\w)")


def _commented(lines: list[str], line: int) -> bool:
    # The hit's own line, and the line above whatever it holds (a call's first line can carry the reason).
    if any(TIMEOUT_COMMENT.search(lines[i]) for i in (line, line - 1) if 0 <= i < len(lines)):
        return True
    above = line - 1
    while 0 <= above < len(lines) and _COMMENT_OR_ATTRIBUTE.match(lines[above]):
        if TIMEOUT_COMMENT.search(lines[above]):
            return True
        above -= 1
    return False


def _hit(hits: list[dict], pattern: str, line: int, source: str, lines: list[str]) -> None:
    if not _commented(lines, line - 1):
        hits.append({"pattern": pattern, "line": line, "source": source.strip()})


def scan_source(text: str, rel: str) -> list[dict]:
    """Return short-timeout hits for one repository-relative source file."""

    dot = rel.rfind(".")
    if dot == -1 or rel[dot:] not in SOURCE_SUFFIXES or not rel.startswith(PATH_PREFIXES):
        return []
    if _rust_test_file(rel):
        return []
    is_swift = rel.endswith(".swift")
    is_rs = rel.endswith(".rs")
    if is_rs:
        if "Duration::from_secs(" not in text and "Duration::from_millis(" not in text:
            return []
    elif is_swift:
        if (
            ".seconds(" not in text
            and ".milliseconds(" not in text
            and "timeoutInterval" not in text
            and "SO_SNDTIMEO" not in text
            and "SO_RCVTIMEO" not in text
        ):
            return []
    else:
        text_low = text.lower()
        if "timeoutms" not in text_low and "timeout_ms" not in text_low and "deadline" not in text_low:
            return []
    raw_lines = text.splitlines()
    masked = _mask(text)
    if is_rs:
        masked = _strip_rust_test_modules(masked)
    lines = masked.splitlines()
    line_starts = [0]
    pos = masked.find("\n")
    while pos != -1:
        line_starts.append(pos + 1)
        pos = masked.find("\n", pos + 1)
    hits: list[dict] = []

    if is_swift:
        has_ti = "timeoutInterval" in masked
        has_so = "SO_" in masked
        if has_ti or has_so:
            for index, line in enumerate(lines):
                raw = raw_lines[index] if index < len(raw_lines) else ""
                if has_ti and "timeoutInterval" in line:
                    for match in SWIFT_TIMEOUT_INTERVAL.finditer(line):
                        if float(match.group(1).replace("_", "")) * 1000 < FLOOR_MS:
                            _hit(hits, "swift-timeoutInterval", index + 1, raw, raw_lines)
                if has_so and "SO_" in line:
                    for _ in SWIFT_SOCKET_TIMEOUT.finditer(line):
                        _hit(hits, "swift-socket-timeout", index + 1, raw, raw_lines)
    elif not is_rs:
        masked_low = masked.lower()
        if "timeoutms" in masked_low or "timeout_ms" in masked_low or "deadline" in masked_low:
            for index, line in enumerate(lines):
                line_low = line.lower()
                if "timeoutms" not in line_low and "timeout_ms" not in line_low and "deadline" not in line_low:
                    continue
                raw = raw_lines[index] if index < len(raw_lines) else ""
                for match in TS_HARD_TIMEOUT.finditer(line):
                    if float(match.group(1).replace("_", "")) < FLOOR_MS:
                        _hit(hits, "ts-hard-timeout", index + 1, raw, raw_lines)

    if rel.endswith(".swift"):
        for match in SWIFT_DURATION.finditer(masked):
            index = bisect.bisect_right(line_starts, match.start()) - 1
            context = "\n".join(lines[max(0, index - 3) : index + 1])
            if SWIFT_DEADLINE_WORD.search(context) and _value(match.group(2), match.group(1)) < FLOOR_MS:
                raw = raw_lines[index] if index < len(raw_lines) else ""
                _hit(hits, "swift-duration", index + 1, raw, raw_lines)
    elif rel.endswith(".rs"):
        for match in RUST_DURATION.finditer(masked):
            index = bisect.bisect_right(line_starts, match.start()) - 1
            value = _value(match.group(2), match.group(1))
            declared = RUST_CONST_DECL.search(lines[index]) if index < len(lines) else None
            pace = (
                declared is not None
                and declared.start() < match.start()
                and RUST_PACE_NAME.search(declared.group(1)) is not None
                and RUST_GATE_NAME.search(declared.group(1)) is None
            )
            context = "\n".join(lines[max(0, index - 3) : min(len(lines), index + 4)])
            gate = not pace and bool(RUST_CONST_NAME.search(context) or RUST_TIMEOUT_CALL.search(context))
            if value < FLOOR_MS and gate:
                raw = raw_lines[index] if index < len(raw_lines) else ""
                _hit(hits, "rust-duration", index + 1, raw, raw_lines)
    return hits


_CANDIDATE_NEEDLES = (
    ".seconds(", ".milliseconds(", "timeoutInterval", "SO_SNDTIMEO", "SO_RCVTIMEO",
    "Duration::from_secs(", "Duration::from_millis(",
    "timeoutms", "timeout_ms", "deadline",
)


@contextlib.contextmanager
def _managed_fork_pool(workers: int):
    pool = multiprocessing.get_context("fork").Pool(processes=workers)
    try:
        yield pool
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: pool workers terminated above
        raise
    else:
        pool.close()
        pool.join()  # bounded: pool closed after all items finished


def _rg_tracked_source_files(root: Path, prefixes: list[str]) -> list[tuple[str, Path]] | None:
    if shutil.which("rg") is None:
        return None
    try:
        ls = subprocess.run(
            ["git", "-C", str(root), "-c", "core.quotePath=false", "ls-files", "-s", "-z", "--", *prefixes],
            capture_output=True,
            check=False,
            timeout=30,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if ls.returncode != 0:
        return None
    tracked_regular: set[str] = set()
    tracked_special: set[str] = set()
    for entry in ls.stdout.decode("utf-8", errors="surrogateescape").split("\0"):
        if not entry:
            continue
        meta, sep, rel = entry.partition("\t")
        if not sep or not rel:
            continue
        dot = rel.rfind(".")
        if dot == -1 or rel[dot:] not in SOURCE_SUFFIXES or _rust_test_file(rel):
            continue
        mode = meta.split(" ", 1)[0]
        if mode == "120000":
            tracked_special.add(rel)
        elif mode in ("100644", "100755"):
            tracked_regular.add(rel)
    if not tracked_regular and not tracked_special:
        return []
    cmd = ["rg", "--no-config", "--no-ignore", "--hidden", "-a", "-l", "-F", "-i", "-0"]
    for ext in sorted(SOURCE_SUFFIXES):
        cmd.extend(["-g", f"*{ext}"])
    for needle in _CANDIDATE_NEEDLES:
        cmd.extend(["-e", needle])
    cmd.append("--")
    cmd.extend(prefixes)
    try:
        res = subprocess.run(
            cmd,
            cwd=str(root),
            capture_output=True,
            check=False,
            timeout=30,
            env=dict(os.environ, LC_ALL="C"),
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if res.returncode not in (0, 1):
        return None
    hits: set[str] = set(tracked_special)
    for raw_rel in res.stdout.decode("utf-8", errors="surrogateescape").split("\0"):
        if not raw_rel:
            continue
        rel = raw_rel[2:] if raw_rel.startswith("./") else raw_rel
        if rel in tracked_regular:
            hits.add(rel)
    return [(rel, root / rel) for rel in sorted(hits)]


def source_files(root: Path) -> Iterable[tuple[str, Path]]:
    # Let rg / git's C scanner discard the many source files that cannot contain a
    # timeout before Python masks and parses them.  Temporary fixture roots in
    # the unit tests use the small recursive fallback.
    tracked = root / ".git"
    if tracked.exists():
        prefixes = [p for p in PATH_PREFIXES if (root / p).is_dir()]
        if not prefixes:
            return
        rg_hits = _rg_tracked_source_files(root, prefixes)
        if rg_hits is not None:
            yield from rg_hits
            return
        command = ["git", "-C", str(root), "grep", "-I", "-i", "-l", "-z", "-E", CANDIDATE_GIT_GREP, "--", *prefixes]
        result = subprocess.run(command, capture_output=True, check=False, timeout=60)
        if result.returncode not in (0, 1):
            raise RuntimeError(result.stderr.decode(errors="replace"))
        for raw in result.stdout.decode(errors="replace").split("\0"):
            if not raw:
                continue
            path = root / raw
            if path.suffix in SOURCE_SUFFIXES and not _rust_test_file(raw):
                yield raw, path
        return
    for prefix in PATH_PREFIXES:
        directory = root / prefix
        if not directory.is_dir():
            continue
        stack = [str(directory)]
        found_local: list[tuple[str, Path]] = []
        while stack:
            cur = stack.pop()
            try:
                with os.scandir(cur) as it:
                    for entry in it:
                        try:
                            if entry.is_dir(follow_symlinks=True):
                                if not entry.is_symlink():
                                    stack.append(entry.path)
                                continue
                            if not entry.is_file(follow_symlinks=True):
                                continue
                        except OSError:
                            continue
                        p = Path(entry.path)
                        if p.suffix not in SOURCE_SUFFIXES:
                            continue
                        rel = p.relative_to(root).as_posix()
                        if _rust_test_file(rel):
                            continue
                        found_local.append((rel, p))
            except OSError:
                continue
        found_local.sort(key=lambda item: item[0])
        yield from found_local


def scan_tree(root: Path = ROOT) -> dict[str, int]:
    return {key: len(lines) for key, lines in scan_tree_lines(root).items()}


def _scan_timeout_file(item: tuple[str, str]) -> list[tuple[str, int]]:
    rel, full = item
    try:
        with open(full, "r", encoding="utf-8") as handle:
            text = handle.read()
    except (OSError, UnicodeDecodeError):
        return []
    hits = scan_source(text, rel)
    return [(f"{rel}:{hit['pattern']}", hit["line"]) for hit in hits]


def scan_tree_lines(root: Path = ROOT) -> dict[str, list[int]]:
    """Like scan_tree, but each file:pattern key maps to the line numbers of its hits."""

    work = [(rel, str(path)) for rel, path in source_files(root)]
    counts: dict[str, list[int]] = {}
    workers = min(os.cpu_count() or 1, 8)
    if (
        len(work) >= 64
        and workers > 1
        and sys.platform != "win32"
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and getattr(sys.modules.get(__name__), "_scan_timeout_file", None) is _scan_timeout_file
    ):
        try:
            chunk = max(8, min(64, len(work) // (workers * 4)))
            with _managed_fork_pool(workers) as pool:
                for group in pool.map(_scan_timeout_file, work, chunksize=chunk):
                    for key, line in group:
                        counts.setdefault(key, []).append(line)
            return dict(sorted(counts.items()))
        except (OSError, ValueError):
            pass
    for item in work:
        for key, line in _scan_timeout_file(item):
            counts.setdefault(key, []).append(line)
    return dict(sorted(counts.items()))


def load(path: Path = ALLOWLIST) -> dict:
    if not path.exists():
        return {"about": "", "allow": {}}
    return json.loads(path.read_text(encoding="utf-8"))


PLACEMENT_HINT = (
    "put a `// timeout: <reason>` comment on that line or in the unbroken comment block directly above it "
    "(a reason above an enclosing call, such as `tokio::time::timeout(`, a few lines higher does not count)"
)


def problems(found: dict[str, int], allow: dict, lines: dict[str, list[int]] | None = None) -> list[str]:
    entries = allow.get("allow", {})
    errors: list[str] = []
    for key, count in found.items():
        entry = entries.get(key)
        if entry is None:
            where = f" at line(s) {', '.join(map(str, lines[key]))}" if lines and lines.get(key) else ""
            errors.append(
                f"{key}: {count} new short timeout(s){where}; remove the timeout, or {PLACEMENT_HINT}"
            )
            continue
        expected = entry.get("count")
        if not isinstance(expected, int) or expected < 1:
            errors.append(f"{key}: allowlist count must be a positive integer")
        elif count > expected:
            errors.append(f"{key}: {count} hits, allowlist says {expected}; a new short timeout was added")
        elif count < expected:
            errors.append(f"{key}: {count} hits, allowlist says {expected}; lower the count (the list only shrinks)")
    for key, entry in entries.items():
        if key not in found:
            errors.append(f"{key}: allowlisted but no longer present; remove this entry")
        if not isinstance(entry, dict) or not str(entry.get("reason", "")).strip():
            errors.append(f"{key}: allowlist entry needs a non-empty reason")
    return errors


GUARD_CHECK_RESULTS_ENV = "CMUX_GUARD_CHECK_RESULTS"


def report_guard_checks(errors: list[str]) -> None:
    """One red guard check per problem line, in the guard runner's "<passed 0|1><TAB><check>" format, so a base
    red on this step excuses only the problems the base has (a count line changes when a change adds another
    timeout to the same file). Without it, cmux#42296's new acpmux hub/shutdown.rs timeout landed as "red on the
    base too" (cmuxterm-hq docs/handbook/base-red-excused-for-ever.md)."""
    path = os.environ.get(GUARD_CHECK_RESULTS_ENV, "")
    if not path:
        return
    with open(path, "a", encoding="utf-8") as handle:
        for error in errors:
            handle.write("0\t" + " ".join(error.split()) + "\n")


def update(path: Path, found: dict[str, int], previous: dict) -> None:
    old = previous.get("allow", {})
    entries = {
        key: {
            "count": count,
            "reason": old.get(key, {}).get(
                "reason", "debt: pre-existing short hard timeout; remove or replace with liveness"
            ),
        }
        for key, count in found.items()
    }
    about = (
        "Short hard timeout ratchet for app/daemon, acpmux, CLI and agent-session paths. "
        "Regenerate intentionally with: python3 scripts/ci/check_short_timeouts.py --update"
    )
    # Keep one compact JSON line per file:pattern, matching the repository's
    # other ratchet allowlists so a shrink is easy to review.
    lines = ["{", f"  \"about\": {json.dumps(about)},", '  "allow": {']
    ordered = list(entries.items())
    for index, (key, entry) in enumerate(ordered):
        comma = "," if index < len(ordered) - 1 else ""
        lines.append(f"    {json.dumps(key)}: {json.dumps(entry, sort_keys=True)}{comma}")
    lines.extend(["  }", "}", ""])
    path.write_text("\n".join(lines), encoding="utf-8")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", type=Path, default=ROOT)
    parser.add_argument("--allowlist", type=Path, default=ALLOWLIST)
    parser.add_argument("--update", action="store_true", help="regenerate the baseline from the current tree")
    args = parser.parse_args()
    prism_sock = ""
    prism_digest = None
    prism_meta = None
    prism_cache = None
    if not args.update:
        try:
            import short_timeouts_prism_cache as prism_cache  # noqa: PLC0415

            prism_sock = prism_cache.resolve_prism_socket()
            if prism_sock:
                prism_digest, prism_meta = prism_cache.compute_ac_key(
                    root=args.root,
                    prefixes=PATH_PREFIXES,
                    allowlist_path=args.allowlist,
                    script_paths=[Path(__file__).resolve()],
                )
                if prism_digest and prism_meta is not None:
                    cached = prism_cache.ac_get_verdict(prism_sock, prism_digest, prism_meta)
                    if cached is not None:
                        print(
                            f"short timeout guard passed ({cached['total_hits']} retained hits "
                            f"in {cached['entry_count']} file:pattern entries)"
                        )
                        return 0
        except Exception:
            prism_sock = ""
            prism_digest = None
            prism_meta = None

    hit_lines = scan_tree_lines(args.root)
    found = {key: len(v) for key, v in hit_lines.items()}
    allow = load(args.allowlist)
    if args.update:
        update(args.allowlist, found, allow)
        print(f"updated {args.allowlist} with {len(found)} entries")
        return 0
    errors = problems(found, allow, hit_lines)
    if errors:
        print("short timeout guard failed:")
        print("\n".join(f"  {error}" for error in errors))
        return 1
    total_hits = sum(found.values())
    if prism_cache is not None and prism_sock and prism_digest and prism_meta is not None:
        try:
            prism_cache.ac_put_verdict(
                prism_sock, prism_digest, prism_meta, total_hits=total_hits, entry_count=len(found)
            )
        except Exception:
            pass
    print(f"short timeout guard passed ({total_hits} retained hits in {len(found)} file:pattern entries)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
