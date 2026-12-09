#!/usr/bin/env python3
"""Crates moved to the private platform repo stay out of this one.

Leo (ask-4da3a5db3c): "our algorithms absolutely must be private." Public code runs their programs from PATH instead of linking them.
"""

from __future__ import annotations

import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MOVED = ("cmux-place-cost", "cmux-pool-pod")


def test_moved_crates_are_gone() -> None:
    back = [c for c in MOVED if (ROOT / "cmux-tui" / "crates" / c / "Cargo.toml").exists()]
    assert not back, f"moved to the private platform repo, keep out of cmux: {back}"


def manifests() -> list[Path]:
    """Every tracked Cargo.toml under cmux-tui and Native."""
    out = subprocess.run(
        ["git", "-C", str(ROOT), "ls-files", "-z", "--", "cmux-tui/**/Cargo.toml", "cmux-tui/Cargo.toml",
         "Native/**/Cargo.toml"],
        check=True, capture_output=True, text=True,
    ).stdout
    return [ROOT / name for name in out.split("\0") if name]


def test_no_manifest_depends_on_them() -> None:
    names = "|".join(re.escape(c) for c in MOVED)
    pattern = re.compile(rf'^\s*"?(?:crates/)?({names})"?\s*[=.,\]]', re.M)
    hits = []
    for manifest in manifests():
        for m in pattern.finditer(manifest.read_text(encoding="utf-8")):
            hits.append(f"{manifest.relative_to(ROOT)}: {m.group(1)}")
    assert not hits, f"a manifest links a crate that moved to the private platform repo: {hits}"


if __name__ == "__main__":
    for test in (test_moved_crates_are_gone, test_no_manifest_depends_on_them):
        try:
            test()
        except AssertionError as error:
            print(f"FAIL {test.__name__}: {error}")
            sys.exit(1)
    print("ok")
