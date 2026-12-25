#!/usr/bin/env python3
"""The nightly's static capability check skips every capability a daemon adds at runtime.

check-daemon-capabilities.sh --static-only compares the app's capability list
(plans/cmux-next/daemon-capabilities.json) with the bundled manifest that
`cmux-tui __daemon-capabilities` writes. That manifest holds only the static
set; `identify_capabilities` in cmux-tui-core's server/capabilities.rs adds
the rest at startup (agent sessions, cloud transport, ...). The hand list of
those is RUNTIME_ONLY in scripts/cmux-next/daemon_capability_needs.py (the
script and nightly_fallback_covers.py both read it). A capability the app lists that only
`identify_capabilities` adds and that the list misses fails every nightly
build-nightly-app ("the bundled static capability manifest is missing X");
agent-session-folders-v1 did so on 2026-10-31 and no tip reached the feed.
"""

from __future__ import annotations

import functools
import importlib.util
import json
import multiprocessing
import os
import re
import sys
import threading
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "cmux-next" / "daemon_capability_needs.py"
APP_LIST = ROOT / "plans" / "cmux-next" / "daemon-capabilities.json"
CRATES = ROOT / "cmux-tui" / "crates"
CAPABILITIES_RS = CRATES / "cmux-tui-core" / "src" / "server" / "capabilities.rs"

CONST = re.compile(r'\bconst\s+([A-Z][A-Z0-9_]*)\s*:\s*&(?:\'static\s+)?str\s*=\s*"([^"]+)"')
ALIAS = re.compile(r"\buse\s+([\w:]+)::([A-Z][A-Z0-9_]*)\s+as\s+([A-Z][A-Z0-9_]*)\s*;")
# rustfmt wraps a long push across lines and adds a trailing comma (capabilities.rs, #64654):
# the comma is not part of the path, or the name never matches its const (base linux, 11-29).
PUSH = re.compile(r"capabilities\s*\.push\(\s*([^(),]+?)\s*,?\s*\)", re.S)


def runtime_only() -> set[str]:
    spec = importlib.util.spec_from_file_location("daemon_capability_needs", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return set(module.RUNTIME_ONLY)


def function_body(text: str, name: str) -> str:
    start = re.search(rf"\bfn\s+{name}\b[^{{]*\{{", text)
    if not start:
        raise AssertionError(f"{CAPABILITIES_RS}: no fn {name}")
    depth, index = 1, start.end()
    while depth:
        char = text[index]
        depth += {"{": 1, "}": -1}.get(char, 0)
        index += 1
    return text[start.end():index - 1]


_SCAN_PATHS: list[Path] | None = None


def _scan_constants_slice(args: tuple[int, int]) -> list[tuple[int, Path, list[tuple[str, str]]]]:
    assert _SCAN_PATHS is not None
    start, stride = args
    paths = _SCAN_PATHS
    out: list[tuple[int, Path, list[tuple[str, str]]]] = []
    for pos in range(start, len(paths), stride):
        path = paths[pos]
        raw = path.read_bytes()
        has_const = b"const" in raw and b"str" in raw and b'"' in raw
        has_alias = b"use" in raw and b"::" in raw and b"as" in raw
        if not (has_const or has_alias):
            continue
        text = raw.decode("utf-8", errors="replace")
        entries: list[tuple[str, str]] = []
        if has_const:
            for name, value in CONST.findall(text):
                entries.append((name, value))
        if has_alias:
            for module_path, original, alias in ALIAS.findall(text):
                entries.append((alias, f"use:{module_path}::{original}"))
        if entries:
            out.append((pos, path, entries))
    return out


@functools.lru_cache(maxsize=1)
def _cached_constants() -> dict[str, tuple[tuple[Path, str], ...]]:
    paths: list[Path] = []
    for dirpath, dirnames, filenames in os.walk(CRATES):
        dirnames[:] = [d for d in dirnames if d != "target"]
        base = Path(dirpath)
        for filename in filenames:
            if filename.endswith(".rs"):
                paths.append(base / filename)
    global _SCAN_PATHS
    prev_paths = _SCAN_PATHS
    _SCAN_PATHS = paths
    try:
        try:
            cpus = len(os.sched_getaffinity(0))
        except (AttributeError, OSError):
            cpus = os.cpu_count() or 1
        workers = min(cpus, 8)
        if (
            len(paths) >= 64
            and workers >= 2
            and threading.active_count() == 1
            and getattr(sys.modules.get(__name__), "_scan_constants_slice", None) is _scan_constants_slice
        ):
            slices = [(w, workers) for w in range(workers)]
            try:
                ctx = multiprocessing.get_context("fork")
                with ctx.Pool(processes=workers) as pool:
                    parts = pool.map(_scan_constants_slice, slices)
                    pool.close()
                    pool.join()
            except (OSError, ValueError):
                parts = [_scan_constants_slice((0, 1))]
        else:
            parts = [_scan_constants_slice((0, 1))]
    finally:
        _SCAN_PATHS = prev_paths
    rows = [item for part in parts for item in part]
    rows.sort(key=lambda item: item[0])
    found: dict[str, list[tuple[Path, str]]] = {}
    for _, path, entries in rows:
        for name, val in entries:
            found.setdefault(name, []).append((path, val))
    return {k: tuple(v) for k, v in found.items()}


def constants() -> dict[str, list[tuple[Path, str]]]:
    """Each `const NAME: &str = "..."` (value) and `use path::ORIG as NAME;` (alias "use:path::ORIG")."""
    return {k: list(v) for k, v in _cached_constants().items()}


def narrow(candidates: list[tuple[Path, str]], modules: list[str]) -> list[tuple[Path, str]]:
    """The candidates in the module the path names, most specific first: `a::b` is b.rs
    or b/, then a_b.rs (a `#[path]` module file), then a.rs or a/. A path naming a
    re-exported crate (crate::cloud_conversations) matches no file and keeps them all."""
    tests = []
    if modules:
        last = modules[-1]
        tests.append(lambda p: p.stem == last or last in p.relative_to(CRATES).parts[:-1])
    if len(modules) > 1:
        tests.append(lambda p: p.stem == "_".join(modules[-2:]))
        tests.append(lambda p: p.stem == modules[-2] or modules[-2] in p.relative_to(CRATES).parts[:-1])
    for test in tests:
        found = [(p, v) for p, v in candidates if test(p)]
        if found:
            return found
    return candidates


def resolve(expr: str, consts: dict[str, list[tuple[Path, str]]], depth: int = 0) -> str:
    # rustfmt wraps a long push as `push(\n    path,\n)`: the trailing comma is not part of the path.
    expr = re.sub(r"\s+", "", expr).rstrip(",")
    if expr.startswith('"'):
        return expr.strip('"')
    *modules, name = expr.split("::")
    candidates = consts.get(name, [])
    modules = [m for m in modules if m not in ("crate", "super", "self")]
    if modules:
        candidates = narrow(candidates, modules)
    if depth < 4:
        candidates = [(p, resolve(v[4:], consts, depth + 1) if v.startswith("use:") else v)
                      for p, v in candidates]
    values = {v for _, v in candidates}
    if len(values) != 1:
        raise AssertionError(f"cannot resolve {expr} in capabilities.rs to one string: {sorted(values)}")
    return values.pop()


class StaticCapabilityRuntimeOnlyTests(unittest.TestCase):
    def test_runtime_added_app_capabilities_are_runtime_only(self) -> None:
        consts = constants()
        rust = CAPABILITIES_RS.read_text(encoding="utf-8")
        runtime_added = {resolve(e, consts) for e in PUSH.findall(function_body(rust, "identify_capabilities"))}
        app = json.loads(APP_LIST.read_text(encoding="utf-8"))
        needed = set(app.get("required", [])) | set(app.get("optional", []))
        missing = sorted((runtime_added & needed) - runtime_only())
        self.assertEqual(missing, [], f"add these to RUNTIME_ONLY in {SCRIPT.relative_to(ROOT)}: identify_capabilities "
                         "adds them at runtime, so the static manifest never lists them and every nightly fails")

    def test_resolver_finds_the_capability_that_broke_nightly(self) -> None:
        rust = CAPABILITIES_RS.read_text(encoding="utf-8")
        consts = constants()
        resolved = {resolve(e, consts) for e in PUSH.findall(function_body(rust, "identify_capabilities"))}
        self.assertIn("agent-session-folders-v1", resolved)
        self.assertIn("agent-session-start-v1", resolved)


if __name__ == "__main__":
    unittest.main()
