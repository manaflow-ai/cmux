#!/usr/bin/env python3
"""Package.swift reads the app FFI pin the one way the re-pin can rewrite (scripts/ci/app_ffi_pin.py check_manifest).

Usage: check-app-ffi-manifest.py ROOT

ROOT is a tree with Packages/macOS/CmuxNext/{Package.swift,app-ffi-pin.json} and scripts/ci/app_ffi_pin.py. Exit 0 when
the manifest holds the pin loader and names its symbols only in the reader's fixed shapes, 1 with one finding line
when it does not, 2 when the tree lacks an input.

Why (2026-11-29; #67195 later taught the reader that shape): #43444 ended the targets list `] + [appFFI, .plugin(...)]`. Nothing on its pull request read that
line, and every app-ffi-repin.yml run after it failed in check_manifest (run 46236175223): the pin stayed at
cmux-app-ffi-f39723bd for five hours and new Rust ops never reached the app. The pre-push gate runs this on any push
that changes the manifest, so the next such edit is refused at the push, not found by the re-pin.
"""
from __future__ import annotations

import importlib.util
import sys
from pathlib import Path

MANIFEST = "Packages/macOS/CmuxNext/Package.swift"
PIN_FILE = "Packages/macOS/CmuxNext/app-ffi-pin.json"
READER = "scripts/ci/app_ffi_pin.py"


def main(argv: list[str]) -> int:
    if len(argv) != 2:
        print(__doc__.split("\n\n", 2)[1], file=sys.stderr)
        return 2
    root = Path(argv[1])
    paths = {name: root / name for name in (MANIFEST, PIN_FILE, READER)}
    missing = [name for name, path in paths.items() if not path.is_file()]
    if missing:
        print(f"check-app-ffi-manifest: the tree has no {', '.join(missing)}", file=sys.stderr)
        return 2
    spec = importlib.util.spec_from_file_location("app_ffi_pin", paths[READER])
    reader = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(reader)
    try:
        _sha, checksum = reader.read(paths[PIN_FILE].read_text(encoding="utf-8"))
        reader.check_manifest(paths[MANIFEST].read_text(encoding="utf-8"), checksum)
    except reader.NotCanonical as error:
        print(f"{MANIFEST}: the app FFI re-pin cannot rewrite this manifest: {error}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
