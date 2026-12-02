#!/usr/bin/env python3
"""App-linked crate license gate (plans/cmux-next/remote-desktop-c7.md 3).

For each root crate the macOS app links (cmux-app-ffi) or that a shipped
first-party binary links without the GPL host (cmux-remote-browser), walk
the normal-dependency closure from `cargo metadata` and fail when:
  - a banned crate is in it: anything x264, cmux-rd-host (the GPL desktop
    host), or OpenH264 built from source (the `source` feature of openh264
    or openh264-sys2; Mac uses VideoToolbox; shipped OpenH264 is Cisco's
    prebuilt binary downloaded and loaded at first use);
  - a crate's license is not on the allowlist (MIT, Apache-2.0, BSD,
    ISC, Unicode, Zlib) and the crate is not one of the ten named
    first-party GPL crates.
Build and dev dependencies are not linked into the app and are skipped.

Usage: check_app_crate_licenses.py [--manifest PATH --root NAME]...
(defaults: the two roots above under cmux-tui/crates). Needs cargo; the
unit tests (tests/test_app_crate_licenses.py) feed synthetic metadata.
"""

import argparse
import json
import pathlib
import re
import subprocess
import sys

ALLOWED = {
    "MIT",
    "Apache-2.0",
    "Apache-2.0 WITH LLVM-exception",
    "BSD-2-Clause",
    "BSD-3-Clause",
    "ISC",
    "Unicode-3.0",
    "Unicode-DFS-2016",
    "Zlib",
    "0BSD",
    "CC0-1.0",
}

# First-party crates in the app closure. They declare GPL-3.0-or-later, like
# all first-party code (Lawrence, 2026-10-06: "keep everything GPL, we do not
# want any MIT in cmux"; scripts/cmux-next/notices/check_first_party_licenses.py).
# Named exactly, so a third-party GPL crate still fails this gate.
FIRST_PARTY_GPL = {
    "cmux-rd-ffi",
    "cmux-app-ffi",
    "cmux-rd-core",
    "cmux-rd-proto",
    "cmux-layout-reducer",
    "cmux-layout-reducer-ffi",
    "cmux-focus-core",
    "cmux-imessage",
    "cmux-tasks-core",
    "cmux-bookmarks-core",
    "cmux-cloud-start-core",
    "cmux-tab-discard",
    "cmux-browser-rules",
    "cmux-app-closed-tabs",
    "cmux-app-workspace-creation",
    "cmux-cloud-config",
    "cmux-cloud-environment",
    "cmux-build-space",
    "cmux-cloud-tasks",
    "cmux-cookie-sync",
    "cmux-daemon-conn-core",
    "cmux-daemon-launch-core",
    "cmux-update-prewarm-core",
    "cmux-launch-times-core",
    "cmux-health-core",
    "cmux-sign-clone-sweep",
    "cmux-keymap",
    "cmux-launch-image",
    "cmux-pane-pictures",
    "cmux-design-core",
    "cmux-chat-markdown",
    "cmux-acpmux-remote-wire",
    "cmux-screenshots",
    "cmux-screen-stream",
    "cmux-local-auth",
    "cmux-palette-ranker",
    "cmux-remote-browser",
    "cmux-sdk",
    "cmux-sdk-ffi",
    "cmux-terminal-prediction",
    "cmux-url-input",
    "cmux-window-rules",
}

BANNED = [
    (re.compile(r"x264"), "x264 is GPL and stays in the cmux-rd host binary"),
    (re.compile(r"^cmux-rd-host$"), "the GPL desktop host never links into the app"),
]

# OpenH264 compiled from source is for tests and the bench only; Cisco's
# library loaded at runtime (openh264-sys2 feature `libloading`) is allowed.
SOURCE_BUILT = re.compile(r"^openh264(-sys2)?$")

DEFAULT_ROOTS = [
    ("cmux-tui/crates/cmux-app-ffi/Cargo.toml", "cmux-app-ffi"),
    ("cmux-tui/crates/cmux-remote-browser/Cargo.toml", "cmux-remote-browser"),
]


def _terms(expression):
    """Splits an SPDX expression into its OR alternatives, each a list of AND terms."""
    expr = expression.replace("/", " OR ").replace("(", " ").replace(")", " ")
    return [
        [t.strip() for t in re.split(r"\s+AND\s+", alt) if t.strip()]
        for alt in re.split(r"\s+OR\s+", expr)
    ]


def license_allowed(expression):
    """True when some OR alternative consists only of allowed licenses."""
    if not expression:
        return False
    # Parenthesized groups like "(MIT OR Apache-2.0) AND Unicode-3.0": every
    # AND operand must have one allowed alternative.
    operands = [o.strip() for o in re.split(r"\s+AND\s+(?![^()]*\))", expression)]
    if len(operands) > 1:
        return all(license_allowed(o.strip("() ")) for o in operands)
    return any(all(term in ALLOWED for term in alt) for alt in _terms(expression))


def closure(metadata, root_name):
    """The root and every crate it links (normal dependencies), each with its
    resolved features under `_features`."""
    by_id = {p["id"]: p for p in metadata["packages"]}
    nodes = {n["id"]: n for n in metadata["resolve"]["nodes"]}
    root = next(pid for pid, p in by_id.items() if p["name"] == root_name)
    seen, stack = set(), [root]
    while stack:
        pid = stack.pop()
        if pid in seen:
            continue
        seen.add(pid)
        for dep in nodes.get(pid, {}).get("deps", []):
            kinds = [k.get("kind") for k in dep.get("dep_kinds", [{"kind": None}])]
            if any(k is None for k in kinds):
                stack.append(dep["pkg"])
    return [dict(by_id[pid], _features=nodes.get(pid, {}).get("features", [])) for pid in sorted(seen)]


def check(metadata, root_name):
    problems = []
    for pkg in closure(metadata, root_name):
        name = pkg["name"]
        for pattern, why in BANNED:
            if pattern.search(name):
                problems.append(f"{root_name}: {name} is banned ({why})")
        if SOURCE_BUILT.search(name) and "source" in pkg["_features"]:
            problems.append(
                f"{root_name}: {name} builds OpenH264 from source (tests and the bench only; "
                "ship Cisco's library loaded at runtime)"
            )
        if name in FIRST_PARTY_GPL:
            continue
        if not license_allowed(pkg.get("license")):
            problems.append(f"{root_name}: {name} has license {pkg.get('license')!r}, not on the allowlist")
    return problems


def stale_lock_explained(repo, stderr):
    """True when cargo's STDERR is its stale-lock refusal: cargo-locks.py explain has then printed the cause and
    the fix."""
    explain = [sys.executable, str(repo / "scripts/cmux-next/cargo-locks.py"), "explain", "-", "--repo", str(repo)]
    return subprocess.run(explain, input=stderr, text=True).returncode == 0


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--manifest", action="append")
    parser.add_argument("--root", action="append")
    args = parser.parse_args()
    roots = list(zip(args.manifest, args.root)) if args.manifest else DEFAULT_ROOTS
    repo = pathlib.Path(__file__).resolve().parents[2]
    problems = []
    for manifest, root in roots:
        command = ["cargo", "metadata", "--locked", "--format-version", "1", "--manifest-path", str(repo / manifest)]
        result = subprocess.run(command, capture_output=True, text=True)
        if result.returncode != 0:
            # A stale lock is named as such (cargo-locks.py explain); any other failure raises as before.
            if stale_lock_explained(repo, result.stderr):
                return 1
            raise subprocess.CalledProcessError(result.returncode, command, result.stdout, result.stderr)
        problems += check(json.loads(result.stdout), root)
    for p in problems:
        print(f"error: {p}", file=sys.stderr)
    if problems:
        return 1
    print(f"app crate licenses: ok ({', '.join(r for _, r in roots)})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
