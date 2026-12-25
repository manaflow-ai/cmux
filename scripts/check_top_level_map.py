#!/usr/bin/env python3
"""MAP.md names every top-level directory of the repo, one line each, and nothing that is gone.

A first question in an unfamiliar area is what each top-level directory is; MAP.md answers it in one read. Deeper
per-directory maps are generated per commit and never committed, so they cannot conflict.

Fails when a top-level directory or submodule is added without its MAP.md line (- `NAME/` what it holds), or a line names one that
is gone. Exit 0 clean, 1 drift, 2 broken check. Under a second.

    python3 -I scripts/check_top_level_map.py [--rev REV] [--map FILE]
"""
import argparse
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
LINE = re.compile(r"^- `([^`/]+)/`")


def top_level(rev: str) -> set[str]:
    got = subprocess.run(["git", "-C", str(ROOT), "ls-tree", rev], capture_output=True, text=True)
    if got.returncode != 0:
        print(f"check_top_level_map: git ls-tree {rev}: {got.stderr.strip()}", file=sys.stderr)
        sys.exit(2)
    out = set()
    for line in got.stdout.splitlines():
        meta, _, name = line.partition("\t")
        if meta.split()[1] in ("tree", "commit"):
            out.add(name)
    return out


def listed(text: str) -> set[str]:
    return {m.group(1) for m in map(LINE.match, text.splitlines()) if m}


def main() -> int:
    p = argparse.ArgumentParser()
    p.add_argument("--rev", default="HEAD")
    p.add_argument("--map", default=str(ROOT / "MAP.md"))
    a = p.parse_args()
    try:
        text = Path(a.map).read_text(encoding="utf-8")
    except OSError as e:
        print(f"check_top_level_map: {e}", file=sys.stderr)
        return 2
    dirs, named = top_level(a.rev), listed(text)
    missing, gone = sorted(dirs - named), sorted(named - dirs)
    if not missing and not gone:
        print(f"check_top_level_map: MAP.md names all {len(dirs)} top-level directories")
        return 0
    for d in missing:
        print(f"MAP.md: no line for the top-level directory {d}/: add a line `- `{d}/` what it holds` in its section")
    for d in gone:
        print(f"MAP.md: {d}/ is not a top-level directory any more: drop or rename its line")
    return 1


if __name__ == "__main__":
    sys.exit(main())
