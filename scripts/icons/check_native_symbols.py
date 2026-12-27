#!/usr/bin/env python3
"""Ratchet: native chrome icons come from the cmux pack (CmuxNextIcons), not raw SF Symbols.

Every icon the app draws comes from one registry, design/icons/source, generated into CmuxNextIcons
(`NSImage.icon(_:)`, `Icon(...)`, `NSImage.icon(symbol:)` for an SF name the pack stands in for).
This counts the calls that draw an SF Symbol directly, per Swift source file under Packages/macOS
(Sources only; tests and the CmuxNextIcons fallback itself are left out):

    Image(systemName:  NSImage(systemSymbolName:  systemImage:  NSImage.systemSymbol(

Today's calls are recorded in scripts/icons/native-symbols-baseline.json. A file may not go above its
count and a file not listed may not add one. A count that drops must be lowered in the same PR
(`--update-baseline`, which refuses to raise any count), so the baseline stays the real debt.

Run: python3 scripts/icons/check_native_symbols.py [--update-baseline]
"""
import json
import os
import re
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
ROOT = REPO / "Packages" / "macOS"
BASELINE = Path(__file__).with_name("native-symbols-baseline.json")
# The pack's own SF fallback (an icon name the pack lacks) is the one place that may draw a symbol.
EXEMPT = ("Packages/macOS/CmuxNext/Sources/CmuxNextIcons/",)
CALL = re.compile(r"\bImage\(systemName:|\bNSImage\(systemSymbolName:|\bsystemImage:|\bNSImage\.systemSymbol\(")


def _read_bytes_raw(path: str) -> bytes:
    fd = os.open(path, os.O_RDONLY)
    try:
        chunk = os.read(fd, 65536)
        if len(chunk) < 65536:
            return chunk
        chunks = [chunk]
        while True:
            more = os.read(fd, 65536)
            if not more:
                break
            chunks.append(more)
        return b"".join(chunks)
    finally:
        os.close(fd)


def _walk_swift_files() -> list[tuple[str, str]]:
    """Yield (rel_posix, abs_path) for every non-exempt .swift file under Packages/macOS/*/Sources via os.scandir."""
    repo_prefix_len = len(str(REPO)) + 1
    exempt_dirs = tuple(e.rstrip("/") for e in EXEMPT)
    results: list[tuple[str, str]] = []
    try:
        pkg_entries = list(os.scandir(ROOT))
    except OSError:
        return results
    stack: list[str] = []
    for entry in pkg_entries:
        if entry.is_dir(follow_symlinks=False):
            sources_dir = os.path.join(entry.path, "Sources")
            if os.path.isdir(sources_dir):
                stack.append(sources_dir)
    while stack:
        cur = stack.pop()
        cur_rel = cur[repo_prefix_len:].replace(os.sep, "/")
        if cur_rel in exempt_dirs or cur_rel.startswith(EXEMPT):
            continue
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    name = entry.name
                    if name.endswith(".swift") and entry.is_file(follow_symlinks=True):
                        rel = entry.path[repo_prefix_len:].replace(os.sep, "/")
                        if not rel.startswith(EXEMPT):
                            results.append((rel, entry.path))
                    elif entry.is_dir(follow_symlinks=False):
                        stack.append(entry.path)
        except OSError:
            continue
    results.sort(key=lambda pair: pair[0])
    return results


def counts():
    found = {}
    findall = CALL.findall
    for rel, full_path in _walk_swift_files():
        raw = _read_bytes_raw(full_path)
        # Every CALL alternative contains the exact ASCII substring "system".
        if b"system" not in raw:
            continue
        text = raw.decode("utf-8", errors="replace")
        n = 0
        for line in text.splitlines():
            if "system" not in line:
                continue
            code = line.split("//", 1)[0]
            if "system" in code:
                n += len(findall(code))
        if n:
            found[rel] = n
    return found


def main(argv):
    actual = counts()
    base = json.loads(BASELINE.read_text()) if BASELINE.exists() else {}
    grew = {f: n for f, n in actual.items() if n > base.get(f, 0)}
    if "--update-baseline" in argv:
        if grew and BASELINE.exists():
            for f, n in sorted(grew.items()):
                print(f"baseline would grow: {f}: {base.get(f, 0)} -> {n}", file=sys.stderr)
            return 1
        BASELINE.write_text(json.dumps(dict(sorted(actual.items())), indent=1) + "\n")
        print(f"native symbols baseline: {sum(actual.values())} calls in {len(actual)} files")
        return 0
    errors = []
    for f, n in sorted(grew.items()):
        errors.append(
            f"{f}: {n} raw SF Symbol calls (baseline {base.get(f, 0)}); draw a pack icon "
            "(NSImage.icon(.name) / Icon(.name), or add the drawing to design/icons/source)"
        )
    for f, allowed in sorted(base.items()):
        n = actual.get(f, 0)
        if n < allowed:
            errors.append(
                f"{f}: {n} raw SF Symbol calls, baseline {allowed}; lower it with "
                "python3 scripts/icons/check_native_symbols.py --update-baseline"
            )
    for e in errors:
        print(f"native symbols: {e}", file=sys.stderr)
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
