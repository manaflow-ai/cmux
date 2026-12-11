#!/usr/bin/env python3
"""Explicit read sets for reviewed, self-contained behavior contract tests.

Only the exact reviewed test bytes may use the sparse checkout. Unknown test
versions, missing inputs, mixed test diffs and reruns keep the full-tree path.
"""
from __future__ import annotations

import hashlib
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[1]
# test path -> (Git blob, read paths, source change prefixes)
MODELS = {
    "tests/test_cloud_power_model.py": (
        "56b0df09b3f31950079e43d70d77fdf19b707534",
        ("schemas/cloud-machine-power/table.json",),
        ("cmux-tui/crates/cmux-cloud-machine/",),
    ),
    "tests/test_sidebar_row_model.py": (
        "8871f70baf678972cf7bbc149d9b39c6a1f435e5",
        ("schemas/sidebar-row/table.json",
         "Packages/macOS/CmuxNext/Sources/CmuxNextSidebar/Model/SidebarRowState.swift"),
        ("cmux-tui/crates/cmux-layout-reducer/src/sidebar_row",),
    ),
}


def blob(data):
    return hashlib.sha1(f"blob {len(data)}\0".encode() + data).hexdigest()


def plan(root, paths, models=MODELS, attempt="1"):
    paths = set(paths)
    direct = set()
    early, fallback = [], []
    for test, (expected, inputs, sources) in sorted(models.items()):
        direct.update((test, *inputs))
        if not (paths.intersection((test, *inputs)) or
                any(path.startswith(sources) for path in paths)):
            continue
        try:
            checked = blob((root / test).read_bytes()) == expected and all(
                (root / path).is_file() and not (root / path).is_symlink() for path in inputs
            ) and not (root / test).is_symlink()
        except OSError:
            checked = False
        (early if checked and attempt == "1" else fallback).append(test)
    # Only the exact known test/input paths qualify to avoid widening checkout.
    # A source change may include a Rust test or other inputs the router needs.
    narrow = bool(paths and early and paths <= direct and not fallback)
    return early, fallback, narrow


def main(argv):
    import os

    if len(argv) != 1:
        raise SystemExit("usage: model_contract_inputs.py CHANGED_PATHS")
    paths = Path(argv[0]).read_text(encoding="utf-8").splitlines()
    early, fallback, narrow = plan(ROOT, paths, attempt=os.environ.get("GITHUB_RUN_ATTEMPT", "1"))
    print("early=" + " ".join(early))
    print("fallback=" + " ".join(fallback))
    print("narrow=" + str(narrow).lower())
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
