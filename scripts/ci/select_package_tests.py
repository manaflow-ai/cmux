#!/usr/bin/env python3
"""Pick the Swift packages whose tests a change can affect.

A package's tests can change outcome only when the package, a package it
depends on by path (transitively), one of its declared extra inputs, or the
test job itself changes. Everything else in the repository is either known not
to reach package tests (app sources, app tests, web, docs, other workflows and
scripts) or unknown, and an unknown path selects every package.
"""

from __future__ import annotations

import argparse
import fnmatch
import re
import sys
from functools import lru_cache
from pathlib import Path

PATH_DEPENDENCY = re.compile(r'\.package\(\s*(?:name:\s*"[^"]*",\s*)?path:\s*"([^"]+)"')

# The job itself: its workflow, the scripts its test steps call, and the pinned
# toolchain and GhosttyKit revision. A change to any of these selects everything.
GLOBAL_INPUTS = (
    ".github/workflows/ci.yml",
    ".github/workflows/ci-macos.yml",
    "scripts/build-ghostty-cli-helper.sh",
    "cmux-next-ios/rust/scripts/build-xcframework.sh",
    "scripts/ci/fleet-test-products.py",
    "scripts/ci/ios_ffi_cache.py",
    "scripts/build-xcframework.sh",
    "scripts/ci/git-seed.sh",
    "scripts/ci/release-build-archs.sh",
    "scripts/ci/app_ffi_linux.py",
    "scripts/ci/ci_process_tree.py",
    "scripts/ci/compile_test_plan.py",
    "scripts/ci/ensure-web-bundles.sh",
    "scripts/ci/fleet-test-products.py",
    "scripts/ci/hung_test_watchdog.py",
    "scripts/ci/ios_ffi_cache.py",
    "scripts/ci/owned_spm_scratch.py",
    "scripts/ci/package_input_key.py",
    "scripts/ci/package_interface_fingerprint.py",
    "scripts/ci/package-test-lane.sh",
    "scripts/ci/package-test-lane/swift_suite_outcomes.py",
    "scripts/ci/reuse_package_results.py",
    "scripts/ci/require_swift_test_execution.py",
    "scripts/ci/run-swift-testing-suites.sh",
    "scripts/ci/swift_package_submodules.py",
    "scripts/ci/swift_static_suites.py",
    "scripts/ci/swift_suite_names_precheck.py",
    "scripts/ci/swift-test-debug-info.sh",
    "scripts/ci/swiftpm-binary-module-guard.sh",
    "scripts/ci/github-egress-direct.sh",
    "scripts/ci/github-egress-run.sh",
    "scripts/ci/swiftpm_prefetch_binary_artifacts.py",
    "scripts/ci/run_with_timeout.py",
    "scripts/ci/run_swift_test_bundle.py",
    "scripts/ci/select_package_tests.py",
    "scripts/cmux-next/compile-string-catalogs.sh",
    "scripts/cmux-next/pin-cmux-tui.sh",
    "scripts/cmux-next/cmux-tui-tree-inputs.txt",  # pin-cmux-tui.sh reads it beside itself
    "scripts/ci/verify-binary-archs.sh",
    "scripts/download-prebuilt-ghosttykit.sh",
    "scripts/install-rust-ci.sh",
    "scripts/install-zig-ci.sh",
    "scripts/ghostty-zig-version.sh",
    "scripts/ghosttykit-checksums.txt",
    "scripts/validate-xcframework-archive.py",
    "scripts/select-ci-xcode.sh",
    "scripts/ci/xcode-pins.txt",
    ".xcode-version",
    "cmux-next-ios/rust/scripts/build-xcframework.sh",
    "ghostty",
)
_GLOBAL_INPUTS_SET = frozenset(GLOBAL_INPUTS)

# Paths that cannot reach a package test (except specific declared files under
# PACKAGE_EXTRA_INPUTS / PACKAGE_EXTRA_GLOBS, which are matched before this
# allowlist). Anything not listed here, not under Packages/, and not a declared
# package input or path dependency selects every package and enters every
# package's pkg-reuse key.
#
# Audited directories deliberately KEPT OUT because Swift packages or their
# tests read them directly: persisted-formats/, schemas/, art/, samples/,
# first-party-apps/, plans/, design/, config/, Native/, cmux-next-ios/,
# vendor/, ci/, App/, Assets.xcassets/, Prototypes/.
UNRELATED_PREFIXES = (
    "Resources/",
    "cmux.xcodeproj/",
    "cmux.xcworkspace/",
    "ios/",
    "web/",
    "docs/",
    "skills/",
    "tests/",
    "daemon/",
    "cmux-tui/",
    "Examples/",
    ".github/",
    "scripts/",
    "workers/",
    "tests_v2/",
    "images/",
    "webviews/",
    "cloud-ts/",
    "cmux-next-android/",
    "release-notes/",
    "backend/",
    "server/",
    "services/",
    "clients/",
    "deploy/",
    "evals/",
    "vault/",
    "mux/",
    "cmux-browser/",
    "cmux-screen/",
    "agent-chat/",
    "experiments/",
    "capture-scratch/",
    "cmux-next-exact/",
    "markdown-obsidian-parity/",
    ".agents/",
    ".asc/",
    ".greptile/",
    ".lane-notes/",
)
UNRELATED_SUFFIXES = (".md",)

# Specific files outside Packages/ that a package's SwiftPM build plugin or
# test suite reads directly (under directories otherwise in UNRELATED_PREFIXES).
# Declaring them here scopes invalidation to only that package and its
# transitive dependents, preventing false cache hits without busting all 51
# Swift packages on unrelated edits under those prefixes.
PACKAGE_EXTRA_INPUTS: dict[str, tuple[str, ...]] = {
    "CmuxDeviceHub": (
        "webviews/src/ui/deviceGlyphKinds.json",
    ),
    "CmuxNext": (
        "webviews/src/ui/deviceGlyphKinds.json",
        "webviews/src/agent-session/acpmux/flickerLog.ts",
        "webviews/src/agent-session/acpmux/icons/computerUseTile.png",
        "webviews/src/gallery/golden/looks.json",
        "webviews/src/pages/home-channels/chiefBackendList.fixture.json",
        "webviews/test/fixtures/chat-sim/replay-lane-session.ndjson",
        "webviews/test/fixtures/mermaid-front-door.mmd",
        "webviews/test/fixtures/new-tab-intents.json",
    ),
}

# Single-segment glob patterns outside Packages/ that a package's tests read
# (e.g. PageDevServerTests enumerates webviews/src/pages/*/main.tsx).
PACKAGE_EXTRA_GLOBS: dict[str, tuple[str, ...]] = {
    "CmuxNext": (
        "webviews/src/pages/*/main.tsx",
    ),
}


def package_dirs(root: Path) -> dict[str, str]:
    """Package name -> repository-relative directory, for Packages/<group>/<name>."""
    return {
        manifest.parent.name: manifest.parent.relative_to(root).as_posix()
        for manifest in sorted(root.glob("Packages/*/*/Package.swift"))
    }


def path_dependencies(root: Path, directory: str) -> set[str]:
    """Repository-relative directories the package at `directory` depends on by path."""
    manifest = root / directory / "Package.swift"
    resolved_root = root.resolve()
    base_dir = root / directory
    found = set()
    for relative in PATH_DEPENDENCY.findall(manifest.read_text(encoding="utf-8")):
        resolved = (base_dir / relative).resolve()
        try:
            found.add(resolved.relative_to(resolved_root).as_posix())
        except ValueError:
            continue
    return found


def dependency_reader(root: Path):
    """Read each local manifest at most once during a package-selection invocation."""
    @lru_cache(maxsize=None)
    def read(directory: str) -> frozenset[str]:
        if (root / directory / "Package.swift").is_file():
            return frozenset(path_dependencies(root, directory))
        return frozenset()

    return read


def _reachable_directories(root: Path, name: str, dirs: dict[str, str], *, dependencies=None) -> set[str]:
    """Every local directory `name` reaches via its own folder and transitive path dependencies."""
    dependencies = dependency_reader(root) if dependencies is None else dependencies
    visited: set[str] = set()
    pending = [dirs[name]]
    while pending:
        directory = pending.pop()
        normalized = directory.rstrip("/")
        if normalized in visited:
            continue
        visited.add(normalized)
        pending.extend(dependencies(directory))
    return visited


def input_prefixes(root: Path, name: str, dirs: dict[str, str], *, dependencies=None) -> set[str]:
    """Every directory or file prefix whose contents feed `name`'s tests."""
    dir_to_name = {directory.rstrip("/"): pkg_name for pkg_name, directory in dirs.items()}
    visited = _reachable_directories(root, name, dirs, dependencies=dependencies)
    prefixes = {directory + "/" for directory in visited}
    for directory in visited:
        pkg_name = dir_to_name.get(directory)
        if pkg_name:
            for extra in PACKAGE_EXTRA_INPUTS.get(pkg_name, ()):
                prefixes.add(extra.rstrip("/") + "/")
    return prefixes


def input_globs(root: Path, name: str, dirs: dict[str, str], *, dependencies=None) -> set[str]:
    """Every single-segment glob pattern whose matches feed `name`'s tests."""
    dir_to_name = {directory.rstrip("/"): pkg_name for pkg_name, directory in dirs.items()}
    visited = _reachable_directories(root, name, dirs, dependencies=dependencies)
    globs: set[str] = set()
    for directory in visited:
        pkg_name = dir_to_name.get(directory)
        if pkg_name:
            globs.update(PACKAGE_EXTRA_GLOBS.get(pkg_name, ()))
    return globs


def under(path: str, prefix: str) -> bool:
    """True for a file below the directory `prefix`, or for the directory itself,
    which is how a submodule's revision change appears in a diff."""
    return path.startswith(prefix) or path == prefix.rstrip("/")


def matches_glob(path: str, pattern: str) -> bool:
    """Segment-wise fnmatch so `*` never crosses `/` boundaries."""
    path_parts = path.split("/")
    pattern_parts = pattern.split("/")
    return len(path_parts) == len(pattern_parts) and all(
        fnmatch.fnmatchcase(part, pat) for part, pat in zip(path_parts, pattern_parts)
    )


def select(root: Path, packages: list[str], changed: list[str] | None) -> list[str]:
    """`changed` is None when the diff is unknown, which selects everything."""
    dirs = package_dirs(root)
    missing = [name for name in packages if name not in dirs]
    if missing:
        raise SystemExit(f"package not found under Packages/*/: {', '.join(missing)}")
    if changed is None:
        return packages

    dependencies = dependency_reader(root)
    inputs = {name: input_prefixes(root, name, dirs, dependencies=dependencies) for name in packages}
    globs = {name: input_globs(root, name, dirs, dependencies=dependencies) for name in packages}
    known = set().union(*inputs.values()) if inputs else set()
    known_globs = set().union(*globs.values()) if globs else set()
    for path in changed:
        if path in _GLOBAL_INPUTS_SET:
            print(f"{path} is an input of the package test job; selecting every package", file=sys.stderr)
            return packages
        if (path.startswith("Packages/")
                or any(under(path, prefix) for prefix in known)
                or any(matches_glob(path, pattern) for pattern in known_globs)):
            continue
        if path.startswith(UNRELATED_PREFIXES) or path.endswith(UNRELATED_SUFFIXES):
            continue
        print(f"{path} is not a known package input; selecting every package", file=sys.stderr)
        return packages
    return [
        name
        for name in packages
        if any(
            any(under(path, prefix) for prefix in inputs[name])
            or any(matches_glob(path, pattern) for pattern in globs[name])
            for path in changed
        )
    ]


@lru_cache(maxsize=1)
def routed_input_prefixes(root: Path) -> frozenset[str]:
    """Known package inputs, including transitive local dependencies outside Packages/."""
    dirs = package_dirs(root)
    dependencies = dependency_reader(root)
    return frozenset(
        prefix for name in dirs for prefix in input_prefixes(root, name, dirs, dependencies=dependencies)
    )


@lru_cache(maxsize=1)
def routed_input_globs(root: Path) -> frozenset[str]:
    """Known package glob inputs outside Packages/."""
    dirs = package_dirs(root)
    dependencies = dependency_reader(root)
    return frozenset(
        pattern for name in dirs for pattern in input_globs(root, name, dirs, dependencies=dependencies)
    )


def is_routed_input(path: str, root: Path) -> bool:
    """Inputs eligible to start the targeted PR lane, excluding global sweeps.

    Use the same dependency graph as selection: a vendor submodule revision or
    source change can affect package tests just as a change inside Packages/ can.
    """
    return (
        path.startswith("Packages/")
        or any(under(path, prefix) for prefix in routed_input_prefixes(root))
        or any(matches_glob(path, pattern) for pattern in routed_input_globs(root))
    )


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", default=".")
    parser.add_argument("--changed-files", help="one path per line; omit when the diff is unknown")
    parser.add_argument("--routed-inputs-only", action="store_true",
                        help="select only inputs eligible for the targeted PR lane")
    parser.add_argument("packages", nargs="+")
    args = parser.parse_args(argv)

    changed = None
    if args.changed_files:
        changed = [line for line in Path(args.changed_files).read_text(encoding="utf-8").splitlines() if line]
    if args.routed_inputs_only:
        if changed is None:
            parser.error("--routed-inputs-only requires --changed-files")
        changed = [path for path in changed if is_routed_input(path, Path(args.root))]
    # The list has historical duplicates; keep the first of each.
    packages = list(dict.fromkeys(args.packages))
    for name in select(Path(args.root), packages, changed):
        print(name)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
