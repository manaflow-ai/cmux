#!/usr/bin/env python3
"""Ensure Swift files reading `ri_resident_size` also read `ri_phys_footprint`.

On macOS, `proc_pid_rusage`\x27s `ri_resident_size` excludes compressed memory pages and can
under-report hidden WebView/renderer memory by >1 GiB while `ri_phys_footprint` reflects
the true physical footprint. Any Swift source reading `ri_resident_size` must pair it with
`ri_phys_footprint` (or document an intentional exception with `// ri-resident-ok: <reason>`).
"""
from __future__ import annotations

import argparse
import os
import re
import sys
from pathlib import Path
from typing import Iterable, List, Optional, Sequence, Tuple

RI_RESIDENT_RE = re.compile(r"\bri_resident_size\b")
RI_FOOTPRINT_RE = re.compile(r"\bri_phys_footprint\b")
RI_OK_RE = re.compile(r"ri-resident-ok:\s*\S")
SKIP_DIRS = frozenset({".git", ".build", "node_modules", "DerivedData", "Tests", "build"})


def strip_swift_comments_and_strings(src: str) -> str:
    """Blank Swift line/block comments and string literals while preserving line breaks."""
    out: List[str] = []
    i = 0
    n = len(src)
    block_depth = 0
    while i < n:
        ch = src[i]
        nxt = src[i + 1] if i + 1 < n else ""
        if block_depth > 0:
            if ch == "/" and nxt == "*":
                block_depth += 1
                out.append("  ")
                i += 2
            elif ch == "*" and nxt == "/":
                block_depth -= 1
                out.append("  ")
                i += 2
            elif ch == "\n":
                out.append("\n")
                i += 1
            else:
                out.append(" ")
                i += 1
            continue
        if ch == "/" and nxt == "/":
            while i < n and src[i] != "\n":
                out.append(" ")
                i += 1
            continue
        if ch == "/" and nxt == "*":
            block_depth = 1
            out.append("  ")
            i += 2
            continue
        if ch == "\"":
            out.append(" ")
            i += 1
            while i < n and src[i] != "\"":
                if src[i] == "\\" and i + 1 < n:
                    out.append("  ")
                    i += 2
                elif src[i] == "\n":
                    out.append("\n")
                    i += 1
                else:
                    out.append(" ")
                    i += 1
            if i < n:
                out.append(" ")
                i += 1
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def scan_source(path: str, src: str) -> List[Tuple[int, str]]:
    if "ri_resident_size" not in src:
        return []
    clean = strip_swift_comments_and_strings(src)
    if "ri_resident_size" not in clean or RI_FOOTPRINT_RE.search(clean):
        return []
    lines = src.splitlines()
    findings: List[Tuple[int, str]] = []
    for m in RI_RESIDENT_RE.finditer(clean):
        ln = clean.count("\n", 0, m.start()) + 1
        window = lines[max(0, ln - 2) : ln]
        if any(RI_OK_RE.search(w) for w in window):
            continue
        findings.append((
            ln,
            f"{path}:{ln}: [ri-resident-without-footprint] `ri_resident_size` read without `ri_phys_footprint`; "
            "read `ri_phys_footprint` (or `max(ri_resident_size, ri_phys_footprint)`) so compressed macOS memory "
            "is counted, or add `// ri-resident-ok: <reason>`.",
        ))
    return findings


def swift_files(root: Path) -> List[Path]:
    out: List[Path] = []
    for dp, dn, fn in os.walk(root):
        dn[:] = [d for d in dn if d not in SKIP_DIRS]
        for f in fn:
            if f.endswith(".swift") and f != "Package.swift":
                out.append(Path(dp) / f)
    return sorted(out)


def check(root: Path, paths: Optional[Iterable[Path]] = None) -> List[str]:
    targets = list(paths) if paths is not None else swift_files(root)
    errors: List[str] = []
    for p in targets:
        try:
            src = p.read_text(encoding="utf-8", errors="ignore")
        except OSError:
            continue
        rel = os.path.relpath(p, root) if p.is_relative_to(root) else str(p)
        for _ln, msg in scan_source(rel, src):
            errors.append(msg)
    return errors


def main(argv: Optional[Sequence[str]] = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--root", type=Path, default=Path("Packages/macOS/CmuxNext"))
    ap.add_argument("files", nargs="*", type=Path)
    args = ap.parse_args(argv)
    errs = check(args.root, args.files or None)
    if errs:
        print("\n".join(errs), file=sys.stderr)
        return 1
    print("check_swift_phys_footprint: clean (0 findings)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
