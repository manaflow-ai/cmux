#!/usr/bin/env python3
"""The NIGHTLY's own app compile and Rust helper builds, on a pull request (.github/workflows/nightly-pr-build.yml).

The ordinary pull request checks compile the app in Debug or plain Release. The Nightly uses
-DCMUX_BLOCKING_CHECKS and -Osize (hot targets at -O) for ARCHS (arm64), and it builds its Rust
helpers in release with their own features. This runs the Nightly's settings on the pull request,
advisory: no rule requires its checks.

  route --base B --rev R
                    print `swift=true|false` and `helpers=true|false`: whether the commits
                    B..R change what the app compile (SWIFT_INPUTS) or a helper (HELPER_INPUTS)
                    is built from.
  keys --rev SHA    print `keys=<json>` and `archs=<json>` (ARCHS, the workflow's matrix) for
                    $GITHUB_OUTPUT: one input key per Swift arch
                    (scripts/ci/job_input_fingerprint.py job nightly-pr-build) and one for the
                    helpers. A pass saves its key as an actions/cache entry; a later run whose
                    inputs are the same finds it and skips the build.
  helpers           cargo check --release --locked each helper the Nightly bundles, with the
                    features and profile its build script passes (HELPERS), on this host's target.
"""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import fnmatch
import hashlib
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(Path(__file__).resolve().parent))

import job_input_fingerprint  # noqa: E402

# The architectures the PR compiles the Nightly's way, and the swift-fleet job's matrix (the keys step
# prints them). arm64 only: a pull request needs no Intel check (Leo, 2026-12-04: "the typical stuff
# doesnt need to have intel macs as a check"), though the pinned CCmuxAppFFI release is universal
# (.github/workflows/app-ffi-release.yml UNIVERSAL), so an x86_64 compile links when one is asked for.
# Before that release it was arm64 alone and an x86_64 compile failed its link ("found architecture
# 'arm64', required architecture 'x86_64'", run 46060630916 job 140714069102, PR 56795). An arch here
# must be one the FFI release builds (tests/test_nightly_pr_build.py reads app-ffi-release.yml).
ARCHS = ("arm64",)
WORKFLOW = ".github/workflows/nightly-pr-build.yml"


def helper_profile(script: Path) -> dict[str, str]:
    profile = re.search(r"^(?:size|release)_profile=\(([^)\n]+)\)$", script.read_text(), re.M)
    if not profile:
        raise ValueError(f"{script}: missing literal Cargo release profile")
    settings = profile[1].split()
    if any(not re.fullmatch(r"CARGO_PROFILE_RELEASE_[A-Z_]+=[a-z0-9]+", setting) for setting in settings):
        raise ValueError(f"{script}: expected literal CARGO_PROFILE_RELEASE_* assignments")
    return dict(setting.split("=", 1) for setting in settings)


# Each Rust helper the Nightly bundles (scripts/ci/nightly-steps/app-build-mobile-host.sh and
# chief-build.sh), as its build script builds it: the working directory, the cargo arguments past
# `build --locked --release --target T`, and whether it sets a release profile.
HELPER_RECIPES = (
    {
        "name": "cmux-rd (Screen Sharing helper)",
        "script": "scripts/cmux-next/build-screen-sharing-helper.sh",
        "dir": "cmux-tui/crates/cmux-rd-host",
        "args": ["--no-default-features", "--features", "link computer-use", "--bin", "cmux-rd"],
        "uses_profile": True,
    },
    {
        "name": "cmux-mobile-host",
        "script": "scripts/cmux-next/build-mobile-host.sh",
        "dir": "cmux-next-ios/rust",
        "args": ["--package", "cmux-mobile-host", "--bin", "cmux-mobile-host"],
        "uses_profile": True,
    },
    {
        "name": "optchat-chief",
        "script": "scripts/cmux-next/build-optchat-chief.sh",
        "dir": "Native/OptChat/optchat-chief",
        "args": ["--bin", "optchat-chief"],
        "uses_profile": False,
    },
)

HELPERS = tuple(
    {**helper, "profile": helper_profile(ROOT / helper["script"]) if helper["uses_profile"] and (ROOT / helper["script"]).is_file() else {}}
    for helper in HELPER_RECIPES
)

# What the helpers compile from: their trees, the cmux-tui crates they use by path, the files outside those
# trees the crates compile in (include_str!, build.rs reads; cmux tests/test_nightly_pr_build.py lists them
# against the helpers job's sparse checkout), the toolchain pins and this check itself. The key is these
# paths' object ids at the commit.
HELPER_INPUTS = (
    "cmux-tui", "cmux-next-ios/rust", "Native/OptChat", "Native/DiffSidecar", ".cargo",
    "plans/cmux-next/spec-proposals/visuals/design-tokens.json", "Resources/sidebar-looks", "Resources/theme-files",
    "schemas/chief-profile", "schemas/settings", "schemas/theme", "schemas/transcript-look",
    "skills/cmux-native-pane/SKILL.md",
    ".github/actions/setup-cmux-tui-rust", ".github/actions/runner-cargo-home", "scripts/ci/toolchain-r2.sh",
    *(helper["script"] for helper in HELPERS), "scripts/ci/nightly_pr_build.py", WORKFLOW,
)


# What the app compile reads, as fnmatch patterns ("*" spans folders): the packages and what they
# vendor, the app resources, the Xcode pin and check-release-compile.sh with what it sources
# (cmux_next_route.MAC_RELEASE_INPUTS), and this check. Test targets never count
# (job_input_fingerprint.PRODUCT_EXCLUDES).
SWIFT_INPUTS = (
    "Packages/*", "vendor/*", "ghostty", "ghostty-next", ".gitmodules", ".xcode-version", "Resources/*",
    "scripts/cmux-next/check-release-compile.sh", "scripts/cmux-next/lib/*", "scripts/ci/xcode-pins.txt",
    "scripts/select-ci-xcode.sh", "scripts/ci/nightly_pr_build.py", "scripts/ci/job_input_fingerprint.py",
    "scripts/ci/run-xcodebuild-with-diagnostics.sh", "scripts/ci/swiftpm-binary-module-guard.sh",
    "scripts/ci/lib/compile-output-cache.sh", "scripts/ci/lib/compile-output-execution.py", "scripts/ci/timeout.sh",
    "scripts/ci/cmux_next_route.py", WORKFLOW,
)


def excluded(path: str) -> bool:
    parts = path.split("/")
    return any(job_input_fingerprint.product_excluded("/".join(parts[:n])) for n in range(1, len(parts) + 1))


def swift_input(path: str) -> bool:
    if excluded(path) and path != WORKFLOW:
        return False
    return (any(fnmatch.fnmatchcase(path, pattern) for pattern in SWIFT_INPUTS)
            or job_input_fingerprint.route.mac_release_input(path))


def helper_input(path: str) -> bool:
    return any(path == root or path.startswith(root + "/") for root in HELPER_INPUTS)


def route(paths: list[str]) -> dict[str, bool]:
    return {"swift": any(map(swift_input, paths)), "helpers": any(map(helper_input, paths))}


def git(*args: str, root: Path = ROOT) -> str:
    return subprocess.run(["git", "-C", str(root), *args], check=True, capture_output=True, text=True).stdout.strip()


def helper_key(rev: str, root: Path = ROOT, recipe_rev: str | None = None) -> str:
    recipe = recipe_rev or rev
    if recipe == rev:
        ids = job_input_fingerprint.object_ids(str(root), rev, list(HELPER_INPUTS))
    else:
        source_inputs = [path for path in HELPER_INPUTS
                         if path not in {"scripts/ci/nightly_pr_build.py", WORKFLOW}]
        with ThreadPoolExecutor(max_workers=2) as pool:
            src_fut = pool.submit(job_input_fingerprint.object_ids, str(root), rev, source_inputs)
            rec_fut = pool.submit(
                job_input_fingerprint.object_ids, str(root), recipe,
                ["scripts/ci/nightly_pr_build.py", WORKFLOW],
            )
            ids = dict(src_fut.result())
            ids.update(rec_fut.result())
    raw = json.dumps({"job": "nightly-pr-build-helpers", "inputs": ids}, sort_keys=True)
    return "nightly-pr-build-helpers-" + hashlib.sha256(raw.encode()).hexdigest()


def keys(rev: str, root: Path = ROOT, recipe_rev: str | None = None) -> dict[str, str]:
    with ThreadPoolExecutor(max_workers=len(ARCHS) + 1) as pool:
        arch_futs = {
            arch: pool.submit(
                job_input_fingerprint.fingerprint,
                str(root), rev, "nightly-pr-build", [f"arch={arch}"],
                workflow_rev=recipe_rev, recipe_rev=recipe_rev,
            )
            for arch in ARCHS
        }
        helper_fut = pool.submit(helper_key, rev, root, recipe_rev)
        out = {arch: f"nightly-pr-build-{arch}-{arch_futs[arch].result()[0]}" for arch in ARCHS}
        out["helpers"] = helper_fut.result()
    return out


def _run_helper(helper: dict[str, object], root: Path) -> tuple[str, int, float]:
    """Run one helper check and return its name, exit status, and elapsed seconds.

    The helpers use separate workspaces and target directories, but Cargo still shares package-cache and
    repository metadata across them. Running one at a time avoids concurrent metadata access.
    """
    name = str(helper["name"])
    command = ["cargo", "check", "--locked", "--release", *helper["args"]]  # type: ignore[index]
    started = time.monotonic()
    print(f"==> {name}: {' '.join(command)} (in {helper['dir']})", flush=True)
    profile = helper_profile(root / str(helper["script"])) if helper["uses_profile"] else {}
    env = {**os.environ, **profile}
    status = 127
    try:
        process = subprocess.Popen(
            command,
            cwd=root / str(helper["dir"]),
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            bufsize=1,
         start_new_session=True)
        assert process.stdout is not None
        for line in process.stdout:
            print(f"[{name}] {line}", end="", flush=True)
        status = process.wait()
    except OSError as error:
        print(f"[{name}] failed to start cargo: {error}", flush=True)
    elapsed = time.monotonic() - started
    print(f"<== {name}: cargo exited {status} after {elapsed:.1f}s", flush=True)
    return name, status, elapsed


def run_helpers(root: Path = ROOT) -> int:
    failed = []
    started = time.monotonic()
    # Keep all checks running even when one fails so a single CI run reports every broken Nightly
    # helper and its measured duration. Cargo's package cache and repository metadata are shared
    # across the workspaces, so concurrent checks can fail before compilation starts.
    for helper in HELPER_RECIPES:
        name, status, _elapsed = _run_helper(helper, root)
        if status != 0:
            failed.append(name)
            print(f"::error title=nightly helper build::{name} does not build the way the Nightly "
                  f"builds it ({helper['script']}): cargo exited {status}", flush=True)
    elapsed = time.monotonic() - started
    if failed:
        print(f"Nightly helper checks failed after {elapsed:.1f}s: {', '.join(sorted(failed))}", flush=True)
        return 1
    print(f"OK: {len(HELPERS)} Nightly Rust helpers build in release with the Nightly's features "
          f"in {elapsed:.1f}s (serial helper checks).", flush=True)
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = parser.add_subparsers(dest="command", required=True)
    r = sub.add_parser("route")
    r.add_argument("--base", required=True)
    r.add_argument("--rev", default="HEAD")
    k = sub.add_parser("keys")
    k.add_argument("--rev", default="HEAD")
    k.add_argument("--recipe-rev", help="workflow and driver revision, defaulting to --rev")
    sub.add_parser("helpers")
    args = parser.parse_args(argv)
    if args.command == "route":
        paths = git("diff", "--name-only", "--no-renames", args.base, args.rev).splitlines()
        for name, value in route(paths).items():
            print(f"{name}={'true' if value else 'false'}")
        return 0
    if args.command == "keys":
        print("keys=" + json.dumps(keys(args.rev, recipe_rev=args.recipe_rev), sort_keys=True, separators=(",", ":")))
        print("archs=" + json.dumps(list(ARCHS), separators=(",", ":")))
        return 0
    return run_helpers()


if __name__ == "__main__":
    sys.exit(main())
