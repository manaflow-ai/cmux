#!/usr/bin/env python3
"""No string catalog names a key twice.

JSON lets an object repeat a key and every parser keeps the last one, so two branches that each add
a `message.delivered` with their own text merge cleanly in git and one text silently replaces the
other (#22773). This parses every tracked `.xcstrings` file and refuses a repeated key in any
object, at any depth: a string key, a language under `localizations`, a plural category.

Exits 1 with one line per repeated key (with the lines it appears on), or per catalog that is not
valid JSON; 0 when clean.

  python3 scripts/cmux-next/check-xcstrings-keys.py [--root DIR]
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import threading

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", ".."))
# What this check reads. scripts/web_lint_prepush.py runs it alone when a push touches one (declared_inputs()).
INPUTS = ("**/*.xcstrings",)


def catalogs(root: str) -> list[str]:
    out = subprocess.run(["git", "-C", root, "ls-files", "-z", "--", "*.xcstrings"],
                         check=True, capture_output=True).stdout
    return sorted(p for p in out.decode().split("\0") if p)


def repeated_keys(text: str | bytes) -> list[str]:
    repeated: list[str] = []

    def pairs(items: list[tuple[str, object]]) -> None:
        n = len(items)
        if n <= 1:
            return None
        if n == 2:
            if items[0][0] == items[1][0]:
                repeated.append(items[0][0])
            return None
        if n == 3:
            k0, k1, k2 = items[0][0], items[1][0], items[2][0]
            if k0 == k1:
                repeated.append(k1)
            if k2 == k0 or k2 == k1:
                repeated.append(k2)
            return None
        if len(dict(items)) != n:
            seen: set[str] = set()
            for key, _ in items:
                if key in seen:
                    repeated.append(key)
                seen.add(key)
        return None

    json.loads(text, object_pairs_hook=pairs)
    return repeated


_XC_ROOT = ""


def _check_catalog_chunk(rels: list[str]) -> list[str]:
    out: list[str] = []
    root = _XC_ROOT
    for rel in rels:
        with open(os.path.join(root, rel), "rb") as f:
            raw = f.read()
        try:
            keys = repeated_keys(raw)
        except json.JSONDecodeError as error:
            out.append(f"{rel}:{error.lineno}: not valid JSON: {error.msg}")
            continue
        if keys:
            text = raw.decode("utf-8")
            text_lines = text.splitlines()
            for key in dict.fromkeys(keys):
                pattern = re.compile(r'^\s*' + re.escape(json.dumps(key)) + r'\s*:')
                lines = [str(n) for n, line in enumerate(text_lines, 1) if pattern.match(line)]
                out.append(f"{rel}:{lines[0] if lines else 1}: key {json.dumps(key)} appears "
                           f"more than once in one object (lines {', '.join(lines) or '?'}); "
                           "give each text its own key")
    return out


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", default=REPO)
    root = parser.parse_args().root
    paths = catalogs(root)
    global _XC_ROOT
    _XC_ROOT = root
    workers = min(os.cpu_count() or 1, 16)
    try:
        if (len(paths) >= 128 and workers >= 2 and sys.platform != "win32"
                and threading.active_count() == 1
                and getattr(sys.modules.get(__name__), "_check_catalog_chunk", None) is _check_catalog_chunk):
            import multiprocessing
            chunk_size = max(64, (len(paths) + workers * 4 - 1) // (workers * 4))
            chunks = [paths[i:i + chunk_size] for i in range(0, len(paths), chunk_size)]
            try:
                ctx = multiprocessing.get_context("fork")
                with ctx.Pool(processes=workers) as pool:
                    findings = [item for group in pool.map(_check_catalog_chunk, chunks) for item in group]
            except (OSError, ValueError):
                findings = _check_catalog_chunk(paths)
        else:
            findings = _check_catalog_chunk(paths)
    finally:
        _XC_ROOT = ""
    for finding in findings:
        print(finding)
    if findings:
        print(f"{len(findings)} problem(s) in {len(paths)} string catalogs", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
