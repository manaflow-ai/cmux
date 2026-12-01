#!/usr/bin/env python3
"""CI leak-guard: fail if forbidden upstream domains or telemetry keys appear in source trees."""

from __future__ import annotations

import argparse
import os
import re
import sys
from pathlib import Path

DEFAULT_SCAN_DIRS = (
    "agent-engine",
    "Packages",
    "cmux-next-ios",
    "cmux-tui",
    "Native",
    "webviews",
)

FORBIDDEN_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("t3.codes", re.compile(r"t3\.codes", re.IGNORECASE)),
    ("t3.tools", re.compile(r"t3\.tools", re.IGNORECASE)),
    ("ping.gg", re.compile(r"ping\.gg", re.IGNORECASE)),
    ("ingest.t3", re.compile(r"ingest\.t3", re.IGNORECASE)),
    ("relay.t3", re.compile(r"relay\.t3", re.IGNORECASE)),
    ("clerk.t3", re.compile(r"clerk\.t3", re.IGNORECASE)),
    ("phc_XOWci4", re.compile(r"phc_XOWci4")),
)

SKIP_DIR_NAMES = frozenset(
    {
        ".git",
        "node_modules",
        "dist",
        "dist-electron",
        "build",
        ".build",
        "target",
        "third-party-licenses",
        ".vite-plus",
        "__pycache__",
    }
)

SKIP_FILE_NAMES = frozenset(
    {
        "pnpm-lock.yaml",
        "THIRD_PARTY_LICENSES.md",
        "third-party-licenses.config.json",
    }
)

SKIP_EXTENSIONS = frozenset(
    {
        ".png",
        ".jpg",
        ".jpeg",
        ".gif",
        ".webp",
        ".ico",
        ".icns",
        ".woff",
        ".woff2",
        ".ttf",
        ".otf",
        ".wasm",
        ".tgz",
        ".tar",
        ".gz",
        ".zip",
        ".pdf",
        ".mp4",
        ".mov",
        ".sqlite",
        ".db",
        ".bin",
        ".exe",
        ".dylib",
        ".so",
        ".a",
        ".o",
    }
)


def is_exempt_path(rel_path: Path) -> bool:
    name = rel_path.name
    if name in SKIP_FILE_NAMES or name.startswith("LICENSE"):
        return True
    if rel_path.suffix.lower() in SKIP_EXTENSIONS:
        return True
    parts = rel_path.parts
    if any(part in SKIP_DIR_NAMES for part in parts):
        return True
    # Explicitly exempt test files and replay fixtures.
    if ".test." in name or ".spec." in name:
        return True
    if "testkit" in parts and "fixtures" in parts:
        return True
    if "patches" in parts:
        return True
    return False


def scan_file(abs_path: Path, rel_path: Path) -> list[str]:
    try:
        raw = abs_path.read_bytes()
    except OSError:
        return []
    # Skip binary files containing NUL bytes.
    if b"\x00" in raw[:8192]:
        return []
    text = raw.decode("utf-8", errors="replace")
    findings: list[str] = []
    for lineno, line in enumerate(text.splitlines(), start=1):
        for label, pattern in FORBIDDEN_PATTERNS:
            if pattern.search(line):
                snippet = line.strip()
                if len(snippet) > 160:
                    snippet = snippet[:157] + "..."
                findings.append(f"{rel_path}:{lineno}: [{label}] {snippet}")
    return findings


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(
        description="Fail if forbidden upstream domains or telemetry keys appear in source trees."
    )
    parser.add_argument(
        "paths",
        nargs="*",
        help="Optional relative directories/files to scan (defaults to standard cmux source trees).",
    )
    args = parser.parse_args(argv)

    repo_root = Path(__file__).resolve().parents[2]
    scan_targets = args.paths if args.paths else list(DEFAULT_SCAN_DIRS)

    violations: list[str] = []
    scanned_files = 0

    for target in scan_targets:
        target_path = (repo_root / target).resolve()
        if not target_path.exists():
            continue
        if target_path.is_file():
            rel = target_path.relative_to(repo_root)
            if not is_exempt_path(rel):
                scanned_files += 1
                violations.extend(scan_file(target_path, rel))
            continue

        for dirpath, dirnames, filenames in os.walk(target_path):
            dirnames[:] = [
                d
                for d in sorted(dirnames)
                if d not in SKIP_DIR_NAMES
            ]
            current = Path(dirpath)
            for filename in sorted(filenames):
                abs_file = current / filename
                rel_file = abs_file.relative_to(repo_root)
                if is_exempt_path(rel_file):
                    continue
                scanned_files += 1
                violations.extend(scan_file(abs_file, rel_file))

    if violations:
        print(
            f"ERROR: Found {len(violations)} forbidden upstream leak(s) across {scanned_files} scanned files:",
            file=sys.stderr,
        )
        for item in violations:
            print(f"  {item}", file=sys.stderr)
        return 1

    print(f"OK: No forbidden upstream leaks found ({scanned_files} files scanned).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
