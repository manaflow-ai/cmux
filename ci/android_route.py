#!/usr/bin/env python3
"""Route the Android build from the same merge diff as the PR pipeline."""

from __future__ import annotations

import json
import os
import sys
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKSPACES = {"cmux-tui/Cargo.lock": "cmux-mobile-ffi",
              "cmux-next-ios/rust/Cargo.lock": "cmux-mobile-link-ffi"}
FILES = {
    ".github/workflows/cmux-android-parity.yml", ".github/workflows/pr-pipeline.yml",
    ".github/workflows/pr-router.yml", "ci/android_route.py", "ci/verify_android_debug.py", "ci/android_emulator.py",
    "cmux-tui/Cargo.toml", "cmux-tui/Cargo.lock", "cmux-tui/rust-toolchain.toml",
    "Packages/Shared/CmuxAuthRuntime/Sources/CmuxAuthRuntime/Coordinator/AuthConfig.swift",
    "web/public/ghostty-vt.wasm", "THIRD_PARTY_LICENSES.md",
}
DIRECTORIES = (
    ".github/actions/setup-cmux-tui-rust/", ".github/actions/runner-cargo-home/",
    ".cargo/", "cmux-tui/.cargo/", "cmux-tui/vendor/", "cmux-next-ios/rust/",
    "cmux-next-ios/App/Assets.xcassets/LaunchMark.imageset/",
    "cmux-next-ios/Symbols/Symbols.xcassets/cmux.agent.",
    "cmux-next-ios/Symbols/Symbols.xcassets/cmux.workspaces.",
    "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileMarkdown/Resources/web/",
    "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLinkFFI/",
    "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileOnboarding/Resources/",
    "schemas/deeplinks/",
)


def local_dependencies(lock: Path, crate: str) -> set[str]:
    """Walk local dependencies only. Both iOS and Android build these very same Rust crates."""
    with lock.open("rb") as source:
        packages = {p["name"]: p for p in tomllib.load(source)["package"] if "source" not in p}
    if crate not in packages:
        raise ValueError(f"{crate} missing from {lock}")
    todo = [crate]
    seen = set()
    while todo:
        name = todo.pop()
        if name in seen or name not in packages:
            continue
        seen.add(name)
        todo.extend(dep.split()[0] for dep in packages[name].get("dependencies", ()))
    return seen


def reaches_android(paths: list[str] | None, root: Path = ROOT) -> bool:
    if paths is None:
        return True
    changed_crates = set()
    for path in paths:
        if path in FILES or path.startswith(DIRECTORIES):
            return True
        if path.startswith("cmux-next-android/") and not path.endswith(".md"):
            return True
        if path.startswith("cmux-next-ios/CmuxMobileKit/Sources/") and path.endswith("/Resources/Localizable.xcstrings"):
            return True
        if path.startswith("cmux-tui/crates/"):
            changed_crates.add(path.split("/")[2])
    if not changed_crates:
        return False
    try:
        return any(changed_crates & local_dependencies(root / lock, crate) for lock, crate in WORKSPACES.items())
    except (OSError, ValueError, KeyError, TypeError, IndexError):
        # A sparse checkout or malformed lock must never turn a Rust change into a skip.
        return True


def include_route(raw: str, name: str) -> str:
    """Add one entry without losing another job or starting a duplicate."""
    routes = json.loads(raw)
    if not isinstance(routes, list) or not all(isinstance(item, str) for item in routes):
        raise ValueError("Expected a JSON list of route names")
    if name not in routes:
        routes.append(name)
    return json.dumps(routes, separators=(",", ":"))


if __name__ == "__main__":
    sys.path.insert(0, str(ROOT / "scripts/ci"))
    from pr_router import changed_files

    # On an unrelated change emit nothing. The workflow passes through the
    # original lists in that case and when the selector skips a draft or edit.
    if reaches_android(changed_files()):
        print("start=" + include_route(os.environ["ROUTED_WORKFLOWS"], "pr-pipeline.yml"))
        print("jobs=" + include_route(os.environ["ROUTED_JOBS"], "android"))
