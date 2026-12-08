#!/usr/bin/env python3
"""acpmux's module layers for the crate split (RFD 0280): list and ratchet references that point up.

cmux-tui/crates/acpmux/layers.toml names each top-level module's layer: base < hub < cli < top. A
module that the file does not name is base. A reference is a `crate::MODULE` path (or a name in a
`use crate::{...}` group) in a file under src/; the file's module is the first path component under
src/ (`hub/x.rs` is hub, `config.rs` and `config_tests.rs` are config). The reference points up when
MODULE's layer is above the file's.

    acpmux_layers.py list [--to LAYER] [--from LAYER] [--counts]
    acpmux_layers.py check     # exit 1 when the count exceeds [ratchet].upward_refs
    acpmux_layers.py of MODULE # print a module's layer

Each crate cut needs zero references from the layers it moves into the layers it leaves behind.
"""
from __future__ import annotations

import argparse
import collections
import os
import re
import sys
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CRATE = ROOT / "cmux-tui/crates/acpmux"
SRC = CRATE / "src"
ORDER = ["base", "hub", "cli", "top"]
PATH_RE = re.compile(r"\bcrate::([a-z_][a-z0-9_]*)((?:::[A-Za-z_][A-Za-z0-9_]*)*)")
GROUP_RE = re.compile(r"\buse\s+crate::\{", re.S)
COMMENT_RE = re.compile(r"^\s*//")


def load() -> tuple[dict[str, str], int]:
    data = tomllib.loads((CRATE / "layers.toml").read_text())
    layer = {}
    for name in ORDER[1:]:
        for module in data.get(name, []):
            layer[module] = name
    return layer, int(data["ratchet"]["upward_refs"])


def modules() -> set[str]:
    names = set()
    for entry in SRC.iterdir():
        if entry.is_dir():
            names.add(entry.name)
        elif entry.suffix == ".rs":
            names.add(entry.stem)
    return names


def path_modules() -> dict[str, str]:
    """Top-level modules lib.rs declares with `#[path = "..."]`: file -> module (`cli/machine_consent.rs`)."""
    text = (SRC / "lib.rs").read_text()
    found = {}
    for match in re.finditer(
        r'#\[path\s*=\s*"([^"]+)"\]\s*(?:#\[[^\]]*\]\s*|///[^\n]*\n\s*)*(?:pub(?:\([^)]*\))?\s+)?mod\s+(\w+)\s*;',
        text,
    ):
        found[match.group(1)] = match.group(2)
    return found


PATH_MODULES: dict[str, str] = {}


def owner(rel: str, known: set[str]) -> str:
    for file, module in PATH_MODULES.items():
        if rel == file or rel.startswith(file[:-3] + "/") or rel == file[:-3] + "_tests.rs":
            return module
    first = rel.split("/")[0]
    stem = first[:-3] if first.endswith(".rs") else first
    if stem not in known or "/" not in rel and stem.endswith("_tests"):
        base = re.sub(r"_tests$", "", stem)
        if base in known:
            return base
    return stem


def group_names(text: str, start: int) -> list[tuple[int, str]]:
    """Top-level names in the `use crate::{...}` group that opens at `start` (the `{`), with offsets."""
    depth, i, names, token_start = 0, start, [], None
    while i < len(text):
        ch = text[i]
        if ch == "{":
            depth += 1
            if depth == 1:
                token_start = i + 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                names.append(token_start)
                break
        elif ch == "," and depth == 1:
            names.append(token_start)
            token_start = i + 1
        i += 1
    out = []
    for offset in names:
        match = re.match(r"\s*([a-z_][a-z0-9_]*)", text[offset:])
        if match:
            out.append((offset + match.start(1), match.group(1)))
    return out


def upward() -> list[tuple[str, str, str, int, str]]:
    layer, _ = load()
    known = modules() | set(path_modules().values())
    PATH_MODULES.update(path_modules())
    level = {name: ORDER.index(layer.get(name, "base")) for name in known}
    rows = []
    for dirpath, _, files in os.walk(SRC):
        for file in files:
            if not file.endswith(".rs"):
                continue
            path = Path(dirpath) / file
            rel = path.relative_to(SRC).as_posix()
            mine = owner(rel, known)
            if mine not in level:
                continue
            text = path.read_text(errors="replace")
            starts = [0] + [m.end() for m in re.finditer("\n", text)]

            def line_of(offset: int) -> int:
                lo, hi = 0, len(starts) - 1
                while lo < hi:
                    mid = (lo + hi + 1) // 2
                    if starts[mid] <= offset:
                        lo = mid
                    else:
                        hi = mid - 1
                return lo + 1

            hits = [(m.start(), m.group(1), m.group(1) + m.group(2)) for m in PATH_RE.finditer(text)]
            for group in GROUP_RE.finditer(text):
                for offset, name in group_names(text, group.end() - 1):
                    hits.append((offset, name, name + " (use group)"))
            for offset, target, item in hits:
                if target == mine or target not in level or level[target] <= level[mine]:
                    continue
                line_start = starts[line_of(offset) - 1]
                if COMMENT_RE.match(text[line_start:offset]):
                    continue
                rows.append((ORDER[level[mine]], ORDER[level[target]], rel, line_of(offset), item))
    rows.sort()
    return rows


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="cmd", required=True)
    listing = sub.add_parser("list")
    listing.add_argument("--to")
    listing.add_argument("--from", dest="from_")
    listing.add_argument("--counts", action="store_true")
    sub.add_parser("check")
    of = sub.add_parser("of")
    of.add_argument("module")
    args = parser.parse_args()
    if args.cmd == "of":
        layer, _ = load()
        print(layer.get(args.module, "base"))
        return 0
    rows = upward()
    if args.cmd == "list":
        rows = [r for r in rows if (not args.to or r[1] == args.to) and (not args.from_ or r[0] == args.from_)]
        if args.counts:
            for (a, b), n in sorted(collections.Counter((r[0], r[1]) for r in rows).items()):
                files = len({r[2] for r in rows if (r[0], r[1]) == (a, b)})
                print(f"{a} -> {b}: {n} references in {files} files")
            return 0
        for a, b, rel, line, item in rows:
            print(f"{a}->{b}\tsrc/{rel}:{line}\t{item}")
        return 0
    _, allowed = load()
    count = len(rows)
    if count > allowed:
        print(f"acpmux layers: {count} references point up, more than the {allowed} layers.toml allows.", file=sys.stderr)
        print("A module uses its own layer and the layers below it (RFD 0280). The new ones:", file=sys.stderr)
        print("  python3 scripts/ci/acpmux_layers.py list", file=sys.stderr)
        print("Move the item down to the module's layer (keep a `pub use` at the old path), or move the", file=sys.stderr)
        print("module up in cmux-tui/crates/acpmux/layers.toml if nothing below uses it.", file=sys.stderr)
        return 1
    if count < allowed:
        print(f"acpmux layers: {count} upward references (allowed {allowed}); lower [ratchet].upward_refs to {count}.")
    else:
        print(f"acpmux layers: {count} upward references, as allowed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
