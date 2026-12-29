#!/usr/bin/env python3
"""Print the acpmux lib test shards (crates/acpmux/build.rs `test_shards`) that hold the tests a
filter names, comma-separated, for ACPMUX_TEST_SHARD.

    acpmux-test-shards.py cmux_next_      ->  rest

Each in-crate test module of acpmux is declared under `#[cfg(all(test, acpmux_tests_<shard>))]`.
For every source file whose test functions' names contain the filter, this finds that gate: on the
inline `mod tests {` in the file itself, or on the `#[path = "..."]` declaration of the file in
another source file, or the `#![cfg(acpmux_tests_<shard>)]` a file opens with. Where it reads no
gate (a file declared from another test file, a seam), the file's place names the shard, as
tests/test_ci_acpmux_test_shards.py holds every module to: its top-level module (hub, server, cli),
everything else rest. A filter that names no test at all prints `none`.

    acpmux-test-shards.py --each A B   ->  one `FILTER<TAB>SHARDS` line per filter, one tree read

run-v2-gates.sh builds its acpmux-lib gates one shard at a time with --each: the unsharded lib
test rustc peaks past 19 GiB and a 16 GiB runner killed it (signal 9, run 46511824193).
"""

from __future__ import annotations

import os
import pathlib
import re
import sys

# The shard cfg may follow other top-level cfgs: `#[cfg(all(test, unix, acpmux_tests_rest))]`.
# Requiring `, ` before `acpmux_tests_` ensures `not(acpmux_tests_...)` and `any(acpmux_tests_...)` do not match.
GATE = re.compile(r"#\[cfg\(all\(test,\s*(?:[^\n]*?,\s*)?acpmux_tests_(\w+)(?:,\s*[^\n]*)?\)\)\]")
PATH_ATTR = re.compile(r'#\[path\s*=\s*"([^"]+)"\]')

INNER = re.compile(r"\A(?:\s*//[^\n]*\n)*\s*#!\[cfg\(acpmux_tests_(\w+)\)\]")
SHARDS = ("hub", "server", "cli")


def read_tree(src: pathlib.Path) -> dict[pathlib.Path, str]:
    found: list[pathlib.Path] = []
    stack = [str(src)]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as entries:
                for entry in entries:
                    if entry.is_dir(follow_symlinks=False):
                        stack.append(entry.path)
                    elif entry.name.endswith(".rs"):
                        found.append(pathlib.Path(entry.path))
        except OSError:
            continue
    found.sort()
    return {f: f.read_text(encoding="utf-8", errors="replace") for f in found}


def place_shard(src: pathlib.Path, f: pathlib.Path) -> str:
    top = f.relative_to(src).parts[0].removesuffix(".rs")
    return top if top in SHARDS else "rest"


def _build_path_index(texts: dict[pathlib.Path, str]) -> dict[pathlib.Path, list[str | None]]:
    """Map resolved #[path = "..."] targets -> list of explicit shard names (or None for place fallback)."""
    index: dict[pathlib.Path, list[str | None]] = {}
    for other, other_text in texts.items():
        if "#[path" not in other_text:
            continue
        for m in PATH_ATTR.finditer(other_text):
            gates = list(GATE.finditer(other_text[: m.start()]))
            # The gate is the attribute line right above the #[path] (attributes stack).
            shard = gates[-1].group(1) if (gates and other_text[gates[-1].end() : m.start()].strip() == "") else None
            rel = m.group(1)
            t1 = (other.parent / rel).resolve()
            t2 = (other.parent / other.stem / rel).resolve()
            index.setdefault(t1, []).append(shard)
            if t2 != t1:
                index.setdefault(t2, []).append(shard)
    return index


def shards_for(
    src: pathlib.Path,
    needle: str,
    texts: dict[pathlib.Path, str] | None = None,
    *,
    _path_index: dict[pathlib.Path, list[str | None]] | None = None,
) -> set[str] | None:
    test_fn = re.compile(r"\bfn\s+\w*" + re.escape(needle) + r"\w*\s*\(")
    if texts is None:
        texts = read_tree(src)
    path_index = _path_index
    found: set[str] = set()
    for f, text in texts.items():
        if needle not in text:
            continue
        m_fn = test_fn.search(text)
        if m_fn is None:
            continue
        inner = INNER.match(text)
        if inner:
            found.add(inner.group(1))
            continue
        # An inline test module: the gate sits in this file, above a `mod ... {` before the test.
        first = m_fn.start()
        inline = [m for m in GATE.finditer(text) if m.start() < first]
        if path_index is None:
            path_index = _build_path_index(texts)
        declared: list[str] = []
        for shard in path_index.get(f.resolve(), ()):
            declared.append(shard if shard is not None else place_shard(src, f))
        # Declared by name (`mod persisted_format_tests;`) in its directory's module file.
        for parent in (f.parent / "mod.rs", f.parent / "lib.rs", f.parent.with_suffix(".rs")):
            if parent == f or parent not in texts:
                continue
            for m in re.finditer(
                r"((?:#\[[^\]]*\]\s*)*)(?:pub(?:\([^)]*\))?\s+)?mod\s+" + re.escape(f.stem) + r"\s*;",
                texts[parent],
            ):
                gate = GATE.search(m.group(1))
                declared.append(gate.group(1) if gate else place_shard(src, f))
        if declared:
            found.update(declared)
        elif inline:
            found.update(m.group(1) for m in inline)
        else:
            found.add(place_shard(src, f))
    return found


def main() -> int:
    args = sys.argv[1:]
    each = bool(args) and args[0] == "--each"
    if each:
        args = args[1:]
    if not args or (not each and len(args) != 1):
        print(__doc__, file=sys.stderr)
        return 2
    root = pathlib.Path(__file__).resolve().parents[2]
    src = root / "cmux-tui/crates/acpmux/src"
    texts = read_tree(src)
    path_index = _build_path_index(texts)
    for needle in args:
        shards = shards_for(src, needle, texts, _path_index=path_index)
        placed = ",".join(sorted(shards)) if shards else "none"
        print(f"{needle}\t{placed}" if each else placed)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
