#!/usr/bin/env python3
"""No key in the agent pane's string catalog goes unused.

A key whose last use was deleted stays in `webviews/src/agent-session/acpmux/Localizable.xcstrings.d/` (one file per key)
with its text in every language: translators keep paying for it, a search for a sentence finds a
string nothing shows, and an audit of what the chat says reads text a person never sees (the
2026-11-17 ceremony audit found 190 such keys, among them error text whose screen was gone).

A key counts as used when any tracked source file outside string catalogs names it in quotes
(`"key"`, `'key'` or a backtick string), or when a template literal builds it from a named prefix
(`t(\\`tools.harness.${stem}.done\\`)` uses every `tools.harness.` key). Galleries and tests count.

Exits 1 with one line per unused key; 0 when every key is named.

  python3 scripts/cmux-next/check-catalog-unused-keys.py [--root DIR]
"""
from __future__ import annotations

import argparse
import multiprocessing
import os
import re
import subprocess
import sys
import threading

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", ".."))
CATALOG = "webviews/src/agent-session/acpmux/Localizable.xcstrings.d"
ENTRY = ".xcstrings"
SOURCE_SUFFIXES = (".ts", ".tsx", ".mts", ".js", ".mjs", ".swift", ".rs")
QUOTED = re.compile(r"[\"'`]([A-Za-z][\w-]*(?:\.[\w-]+)*)[\"'`]")
TEMPLATE_PREFIX = re.compile(r"`([A-Za-z][\w-]*(?:\.[\w-]+)*\.)\$\{")
PLURAL = {"zero", "one", "two", "few", "many", "other"}


def sources(root: str) -> list[str]:
    out = subprocess.run(
        ["git", "-C", root, "ls-files", "-z", "--", "webviews", "Packages", "Sources", "cmux-tui/crates"],
        check=True,
        capture_output=True,
    ).stdout
    return [p for p in out.decode().split("\0") if p.endswith(SOURCE_SUFFIXES) and "/node_modules/" not in p]


_QUOTED_B = re.compile(rb"""["'`]([A-Za-z][A-Za-z0-9_-]*(?:\.[A-Za-z0-9_-]+)*)["'`]""")
_TEMPLATE_PREFIX_B = re.compile(rb"`([A-Za-z][A-Za-z0-9_-]*(?:\.[A-Za-z0-9_-]+)*\.)\$\{")
_SCAN_CTX: tuple[str, frozenset[bytes], bool, frozenset[str]] | None = None


def _scan_catalog_chunk(rels: list[str]) -> tuple[set[str], set[str]]:
    assert _SCAN_CTX is not None
    root, needed_b, all_ascii_keys, needed = _SCAN_CTX
    named: set[str] = set()
    prefixes: set[str] = set()
    for rel in rels:
        try:
            with open(os.path.join(root, rel), "rb") as f:
                raw_b = f.read()
        except OSError:
            continue
        has_tpl = b"`" in raw_b and b"${" in raw_b
        if all_ascii_keys:
            matched_b = needed_b.intersection(_QUOTED_B.findall(raw_b))
            tpl_b = _TEMPLATE_PREFIX_B.findall(raw_b) if has_tpl else []
            if not matched_b and not tpl_b:
                continue
            try:
                raw_b.decode("utf-8")
            except UnicodeDecodeError:
                continue
            for m in matched_b:
                named.add(m.decode("ascii"))
            for p in tpl_b:
                prefixes.add(p.decode("ascii"))
        else:
            try:
                text = raw_b.decode("utf-8")
            except UnicodeDecodeError:
                continue
            named.update(needed.intersection(QUOTED.findall(text)))
            if has_tpl:
                prefixes.update(TEMPLATE_PREFIX.findall(text))
    return named, prefixes


def unused_keys(root: str) -> list[str]:
    global _SCAN_CTX
    # One file per key (scripts/cmux-next/string_catalogs.py): a key is its file's name.
    keys = [name[: -len(ENTRY)] for name in os.listdir(os.path.join(root, CATALOG)) if name.endswith(ENTRY)]
    needed: set[str] = set(keys)
    for key in keys:
        parent, _, last = key.rpartition(".")
        if last in PLURAL and parent:
            needed.add(parent)
    all_ascii_keys = all(k.isascii() for k in needed)
    needed_b = frozenset(k.encode("ascii") for k in needed) if all_ascii_keys else frozenset()
    all_sources = sources(root)
    named: set[str] = set()
    prefixes: set[str] = set()
    prev_ctx = _SCAN_CTX
    _SCAN_CTX = (root, needed_b, all_ascii_keys, frozenset(needed))
    try:
        if (
            len(all_sources) >= 256
            and sys.modules.get(__name__) is not None
            and len(threading.enumerate()) == 1
        ):
            workers = min(os.cpu_count() or 1, 8)
            if workers > 1:
                try:
                    ctx = multiprocessing.get_context("fork")
                    batch = max(64, len(all_sources) // (workers * 4))
                    chunks = [all_sources[i:i + batch] for i in range(0, len(all_sources), batch)]
                    with ctx.Pool(processes=workers) as pool:
                        for n_set, p_set in pool.map(_scan_catalog_chunk, chunks):
                            named.update(n_set)
                            prefixes.update(p_set)
                except (OSError, ValueError):
                    n_set, p_set = _scan_catalog_chunk(all_sources)
                    named.update(n_set)
                    prefixes.update(p_set)
            else:
                n_set, p_set = _scan_catalog_chunk(all_sources)
                named.update(n_set)
                prefixes.update(p_set)
        else:
            n_set, p_set = _scan_catalog_chunk(all_sources)
            named.update(n_set)
            prefixes.update(p_set)
    finally:
        _SCAN_CTX = prev_ctx
    unused = []
    for key in keys:
        if key in named or any(key.startswith(prefix) for prefix in prefixes):
            continue
        parent, _, last = key.rpartition(".")
        if last in PLURAL and parent in named:
            continue
        unused.append(key)
    return sorted(unused)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", default=REPO)
    root = parser.parse_args().root
    unused = unused_keys(root)
    for key in unused:
        print(f"{CATALOG}/{key}{ENTRY}: key {key} is named by no source file; delete its file with its last use")
    return 1 if unused else 0


if __name__ == "__main__":
    sys.exit(main())
