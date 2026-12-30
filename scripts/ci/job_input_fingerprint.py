#!/usr/bin/env python3
"""The inputs of a cmux-next job as one key, so a pass can be reused.

With `vars.CI_NEXT_JOB_REUSE == '1'`, cmux-next.yml's fast-tier, fast-tier-cargo,
swift test, daemon tests, Release compile and generated files jobs look up a pass recorded
under `job-pass-<job>-<key>` (an Actions artifact, scripts/ci/job_reuse.py)
before they build. A hit skips the build and the tests and names the run that
passed; a job that passes records its own.

The key covers:

- what the job reads:
  - most jobs here: the commit's full tree hash (`git rev-parse <rev>^{tree}`),
    so a pass is reused only on an identical tree (a rerun, or a re-push of the
    same tree). Any base move changes the key. swift-test and generated-files
    keyed an explicit input list until version 4; a list that misses an input
    reuses a pass for a change that was never built, so they key the whole tree
    too (`whole_tree`). Their lists stay: `--list-inputs` prints them.
  - release-compile: the product closure (below), the same paths the DEV and
    nightly app reuse key: every tree entry outside PRODUCT_EXCLUDES, so an
    unclassified path is an input (fail closed) and a commit that changes only
    docs, tests or other workflows reuses the compile that built the same app
    sources. Its own list stays an input inside an excluded directory
    (product_keeps). Each entry's object id is that subtree's content hash.
    The list is derived from the router (scripts/ci/cmux_next_route.py), the CI
    target graph's `reads` (Packages/macOS/CmuxNext/ci-target-graph.json), the
    web bundles' inputs (scripts/cmux-next/web-bundle-key.py) and the scripts
    each job runs. generated-files also keys its base's (`--base-rev`, HEAD^1)
    settings sources, which its stamp check reads;
- the blob hash of the whole .github/workflows/cmux-next.yml;
- the toolchain the workflow step names with `--extra`: Xcode (the
  `xcodebuild -version` output), the macOS version and build, arch and the
  runner pool (owned, Blacksmith or hosted) for the Mac jobs; the runner,
  `rustc -Vv`, `cargo -V`, the Zig version and the clang that bindgen uses for
  fast-tier-cargo; and the runner image (`image`) when the runner names one;
- the env flags a Mac job's result depends on (`--extra`, '' is a value):
  the selected Swift targets and filter, whether the label is a mini (the GUI
  requirement, the CEF steps), the configured Xcode app and the web bundles'
  source key; for swift-test, the base commit when it checks the generated files
  on its own build (`generated_base`, '' otherwise).

cmux-tui-artifacts keys the cmux-tui artifact build inputs from
scripts/cmux-next/cmux-tui-tree-inputs.txt and the artifact workflow. Its mode flags distinguish daemon
tests, Windows legs and an explicitly selected macOS runner, so a non-publishing dispatch reuses only a
pass that ran the same work.

dev-release-product keys the compiled DEV Release app itself (scripts/ci/dev_release_product_reuse.py
moves the bytes), so its closure is broad: every path in the tree except PRODUCT_EXCLUDES, the paths
that cannot reach the app bundle (docs, tests, other platforms' apps, CI files other than this
workflow). A path no rule names is an input, so a new directory invalidates reuse until it is
classified; a path another job's input list names inside an excluded area stays an input.

When a required value is missing or empty, a declared flag is not passed, a
value is unknown, or git cannot read a revision, it prints no key, and the job
runs as without reuse. Prints `key=` and `fingerprint=` lines for
$GITHUB_OUTPUT and the inputs on stderr (`--list-inputs` lists every path).
"""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import fnmatch
import functools
import hashlib
import importlib.util
import json
import re
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import cmux_next_route as route  # noqa: E402
from ci_process_tree import run_bounded  # noqa: E402

VERSION = 4  # 2 keyed only full trees in actions/cache; 3 keyed input lists. No key of either may match.
WORKFLOW = ".github/workflows/cmux-next.yml"
MAC_TOOLCHAIN = ("xcode", "macos", "macos_build", "arch", "pool")
# Keyed when given; not every runner image sets ImageOS/ImageVersion.
OPTIONAL = ("image",)

# Every Mac job: the package graph and its local packages, the toolchain pins, the workflow and the
# actions it uses, the scripts it runs, the files the package tests and resources read, and the
# submodule gitlinks.
MAC_COMMON = (
    "Packages", "vendor", ".xcode-version", ".gitmodules", "ghostty", "ghostty-next",
    WORKFLOW, ".github/actions", "scripts/cmux-next", "scripts/select-ci-xcode.sh",
    "scripts/ci/xcode-pins.txt", "scripts/ci/cmux_next_route.py", "scripts/ci/cmux_next_rust_inputs.py", "scripts/ci/select_package_tests.py",
    "scripts/ci/reset-stale-submodules.sh", "scripts/ci/owned_spm_scratch.py",
    "scripts/ci/e2e_warm_derived_data.py", "scripts/ci/swiftpm_prefetch_binary_artifacts.py",
    "scripts/ci/swiftpm_build_metrics.py", "scripts/ci/build_metrics.py",
    "scripts/ci/run-xcodebuild-with-diagnostics.sh", "scripts/ci/github-egress-direct.sh",
    "scripts/ci/github-egress-run.sh",
    # The owned-Mac fetch token helper (#58082) and the fleet-default fallback note (#56209).
    "scripts/ci/github_fetch_auth.py", "scripts/ci/fleet_fallback.py",
    # Step bodies moved out of the workflow (#58103: the size budget).
    "scripts/ci/cmux-next-steps",
    "scripts/ci/job_input_fingerprint.py",
    "scripts/ci/job_reuse.py", "schemas", "plans/cmux-next",
) + route.FULL_INPUTS + route.VENDORED_PINS + route.GENERATED_INPUTS


@functools.lru_cache(maxsize=8)
def _web_bundle_inputs_for(path_str: str, mtime_ns: int, size: int) -> tuple[str, ...]:
    del mtime_ns, size
    spec = importlib.util.spec_from_file_location("web_bundle_key", path_str)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return tuple(item for item in module.INPUTS if not item.startswith(":"))


def web_bundle_inputs() -> tuple[str, ...]:
    """The web bundles' source pathspecs (web-bundle-key.py INPUTS), without pathspec magic."""
    path = (HERE.parent / "cmux-next" / "web-bundle-key.py").resolve()
    st = path.stat()
    return _web_bundle_inputs_for(str(path), st.st_mtime_ns, st.st_size)


SWIFT_TEST = (
    # The sidebar layout reducer's cargo test and the pinned CCmuxAppFFI check: the workspace
    # manifest, lockfile, toolchain and cargo config, besides the crates SWIFT_JOB_INPUTS names.
    "cmux-tui/Cargo.toml", "cmux-tui/Cargo.lock", "cmux-tui/rust-toolchain.toml", "cmux-tui/.cargo",
    # The layout reducer step sources it for its warm target dir on a self-hosted Mac outside pull requests.
    "scripts/ci/fleet-rust-cache.sh",
    # Read by the bundle-server-helper and signing script tests.
    "cmux-tui/crates/cmux-server-core/tests/fixtures/app-service-agent.plist", "cmux-helper.entitlements",
    "scripts/sign-cmux-bundle-helpers.sh",
    # The reducer's cargo test sources the memory cap, which runs the other two.
    "scripts/ci/cargo-mem-env.sh", "scripts/ci/cargo-mem-jobs.sh", "scripts/ci/cargo-giant-lock.sh",
    # Select Xcode sets the job's deadline (#68281) that the main-thread-heavy suites stop before.
    "scripts/ci/job_deadline.sh",
    # Select Xcode runs the console check and the prep that wraps it (run 49857419664).
    "scripts/ci/swift-test-prep.sh", "scripts/ci/require-console-user.sh",
    # The Swift test wrapper and shards use these to bound processes and verify execution.
    "scripts/ci/run_with_timeout.py", "scripts/ci/require_swift_test_execution.py", "scripts/ci/ci_process_tree.py",
    # The fleet step and the package, control and main-thread-heavy suite steps source it for their
    # debug-info and --jobs flags (#8775): a change to it changes what the job builds.
    "scripts/ci/swift-test-debug-info.sh",
    # Names the one test bundle a suite run builds (#10428): a change to it changes which tests run.
    "scripts/ci/swift_test_product.py",
) + route.SWIFT_JOB_INPUTS + route.BUNDLE_INPUTS
# generated-files-linux.sh: the generated-files steps' bodies, moved out of the workflow. toolchain-r2.sh
# restores the bun and node both jobs build the web bundles with.
GENERATED = ("scripts/ci/defaults_guard.py", "scripts/ci/cmux-next-steps/generated-files-linux.sh",
             "scripts/ci/toolchain-r2.sh", "docs/mdm", "docs/configuration.md") + route.BUNDLE_INPUTS
# generated-files compares the exports with the base's (HEAD^1) settings sources and exports.
SETTINGS_BASE = (
    "Packages/macOS/CmuxNext/Sources/CmuxNextSettings", "Packages/macOS/CmuxNext/Tests/CmuxNextSettingsTests",
    "schemas/settings", "schemas/settings-export", "docs/mdm", "scripts/ci/defaults_guard.py",
)


# Paths that cannot reach the DEV Release app (the cmux scheme: cmux.xcodeproj, its build phases'
# scripts and the packages it links), as fnmatch patterns over whole path segments. Everything else
# in the tree is an input. Keep this exact: a wrong entry here ships a stale app.
PRODUCT_EXCLUDES = (
    # Docs, plans and design notes (only their prose; plans/cmux-next's JSON stays an input). Not
    # top-level Markdown: the app bundles THIRD_PARTY_LICENSES.md.
    "docs", "design", "release-notes", "plans/*.md", "plans/*/*.md", "plans/*/*/*.md",
    # Tests: the repository's, the scripts', and each package's test targets (`xcodebuild build`
    # of the app scheme compiles no test target).
    "tests", "tests_v2", "scripts/cmux-next/tests", "scripts/tests", "Packages/*/Tests", "Packages/*/*/Tests",
    # CI and agent configuration; .github/workflows/cmux-next.yml and .github/actions stay inputs
    # (the keep rule below), the rest of .github is other workflows.
    ".github", ".claude", ".codex", ".agents", ".greptile", ".coderabbit.yaml",
    # Benchmarks and developer tooling no build phase or compile step runs.
    "scripts/fuzz", "scripts/measure", "scripts/perf-bench", "scripts/git-hooks", "scripts/install-git-hooks.sh",
    # The classic iOS app. Not cmux-next-ios, web or backend: the app bundles files from each
    # (build-mobile-host.sh, the model catalog, bundle-cli-resources.sh's cloud catalogs).
    "ios",
    # The repository's front pages (README.md and its translations): no build phase, script or
    # crate reads one (THIRD_PARTY_LICENSES.md, which the app bundles, stays an input).
    "README.md", "README.*.md",
)


_PRODUCT_EXCLUDE_PARTS: tuple[tuple[str, ...], ...] = tuple(
    tuple(pattern.split("/")) for pattern in PRODUCT_EXCLUDES
)


@functools.lru_cache(maxsize=None)
def product_excluded(path: str) -> bool:
    parts = path.split("/")
    plen = len(parts)
    return any(
        len(pat_parts) == plen
        and all(fnmatch.fnmatchcase(part, glob) for part, glob in zip(parts, pat_parts))
        for pat_parts in _PRODUCT_EXCLUDE_PARTS
    )


@functools.lru_cache(maxsize=None)
def product_may_exclude_below(path: str) -> bool:
    """Whether a pattern could exclude something under the directory `path`."""
    parts = path.split("/")
    plen = len(parts)
    return any(
        len(pat_parts) > plen
        and all(fnmatch.fnmatchcase(part, glob) for part, glob in zip(parts, pat_parts))
        for pat_parts in _PRODUCT_EXCLUDE_PARTS
    )


# nightly.yml's `decide` outputs that build-nightly-app passes to (or around) xcodebuild. Every one is
# keyed, '' included; tests/test_nightly_release_product_reuse.py checks the build steps read no other.
NIGHTLY_PRODUCT_FLAGS = (
    "track", "channel", "bundle_id", "app_name", "url_scheme", "entitlements", "icon_name", "variants",
    "compile_archs", "import_variant", "swift_import_flags", "empty_browser_sources", "password_readers_out",
)

# Identity-neutral compile flags for the arm64 cmux.app slice shared between nightly-next and rc
# (scripts/ci/nightly_arm64_product_reuse.py). Bundle ID, app name, URL scheme, entitlements, and
# app icon are applied during packaging/signing (inject-nightly-identities.sh), and CMUX_BLOCKING_CHECKS
# is compiled identically into both tracks and runtime-gated on CFBundleIdentifier.
NIGHTLY_ARM64_PRODUCT_FLAGS = (
    "compile_track", "compile_archs", "import_variant", "swift_import_flags",
    "empty_browser_sources", "password_readers_out",
)


@dataclass(frozen=True)
class Job:
    required: tuple[str, ...]          # toolchain values, never empty
    flags: tuple[str, ...] = ()        # env flags, always passed, '' allowed
    inputs: tuple[str, ...] | None = None  # None: the whole tree
    whole_tree: bool = False           # key the full tree hash even though `inputs` is declared
    web: bool = False                  # also the web bundles' inputs
    base_inputs: tuple[str, ...] = ()  # read at --base-rev
    product: bool = False              # the whole tree minus PRODUCT_EXCLUDES
    workflow: str = WORKFLOW           # the workflow file keyed whole (the one that builds it)
    routed: str = ""                   # a ci/steps.toml step: every path at the rev its inputs route, plus `inputs`


JOBS = {
    # A pure FFI re-pin runs handler coverage only. Never reuse that pass for
    # the full registry, even when the source tree and toolchain are identical.
    "fast-tier": Job(MAC_TOOLCHAIN + ("suite_scope",), ("generated_base",)),
    "fast-tier-cargo": Job(("runner", "rustc", "cargo", "zig", "clang")),
    # generated_base: the base commit when swift-test checks the generated files on its own build
    # (cmux-next.yml CMUX_NEXT_FOLD_GENERATED, which compares them with the base), else ''.
    "swift-test": Job(MAC_TOOLCHAIN + ("web_bundles",), ("swift_targets", "swift_filter", "mini", "xcode_app",
                                                         "layout_reducer", "generated_base"),
                      SWIFT_TEST + GENERATED, web=True, whole_tree=True),
    # The daemon suites read the whole tree (the app's packages, the same-tree cmux-tui, the web bundles).
    "daemon-test": Job(MAC_TOOLCHAIN + ("web_bundles",), ("mini", "xcode_app", "generated_base")),
    "generated-files": Job(MAC_TOOLCHAIN + ("web_bundles",), ("mini", "xcode_app"), GENERATED, web=True,
                           base_inputs=SETTINGS_BASE, whole_tree=True),
    "release-compile": Job(MAC_TOOLCHAIN, ("mini", "xcode_app"), (
        "LICENSE", "cmux-tui/build-support/notices", "cmux-tui/crates/ghostty-vt-sys/build.rs",
        "cmux-tui/rust-toolchain.toml", "scripts/verify-app-bundle-licenses.sh",
        # Says why the compile runs on a Mac (the build fleet gave no verdict).
        "scripts/ci/fleet_fallback.py",
    ), product=True),
    "cmux-tui-artifacts": Job(
        required=(),
        flags=("daemon_tests", "include_windows", "macos_runner"),
        inputs=(
            "cmux-tui",
            ".github/workflows/cmux-tui-build-package.yml",
            "scripts/ci/job_input_fingerprint.py", "scripts/ci/job_reuse.py", "scripts/ci/cmux_next_route.py", "scripts/ci/cmux_next_rust_inputs.py",
            "scripts/ci", "scripts/cmux-next", "scripts/install-zig-ci.sh", "scripts/ghostty-zig-version.sh",
            "scripts/cmux-next/cmux-tui-tree-inputs.txt",
        ),
        workflow=".github/workflows/cmux-tui-artifacts.yml",
    ),
    # The unsigned DEV Release app (scripts/ci/dev_release_product_reuse.py): Xcode, the SDK, the arch,
    # that script's RECIPE and the cmux-tui tree it bundles (CMUX_TUI_TREE_KEY, or `own`: the tree's
    # own key is a function of TUI_TREE_INPUTS, which the closure keeps). The build
    # settings are the compile step's env (this workflow) and check-cmux-scheme-compile.sh's flags.
    "dev-release-product": Job(("xcode", "sdk", "arch", "recipe", "tui_tree"), product=True),
    # The unsigned cmux NEXT Nightly app before stamping (scripts/ci/nightly_release_product_reuse.py):
    # the same closure, but keyed by nightly.yml (its build steps and their flags), never cmux-next.yml
    # alone, and by `decide`'s outputs that reach the build (NIGHTLY_PRODUCT_FLAGS): the identity, the
    # icon, the arches and the browser-import variant. The job name is part of the key, so a nightly
    # key never equals a DEV key.
    # The runner's macOS too (`sw_vers` version and build): the SDK alone does not name the host
    # tools and system libraries a build runs.
    "nightly-release-product": Job(("xcode", "sdk", "arch", "recipe", "tui_tree", "macos", "macos_build"),
                                   NIGHTLY_PRODUCT_FLAGS, product=True,
                                   workflow=".github/workflows/nightly.yml"),
    # Identity-neutral unsigned arm64 cmux.app shared from nightly-next to rc/* (packaging-only RC
    # reuse, scripts/ci/nightly_arm64_product_reuse.py): omits packaging-only identity fields (bundle_id,
    # app_name, icon_name, entitlements, url_scheme, channel, variants) and host macOS patch build so an
    # RC xl-builder running the same Xcode + SDK reuses nightly-next's compiled arm64 slice and compiles
    # only x86_64.
    "nightly-arm64-product": Job(("xcode", "sdk", "arch", "recipe"),
                                 NIGHTLY_ARM64_PRODUCT_FLAGS, product=True,
                                 workflow=".github/workflows/nightly.yml"),
    # The Nightly's Release compile of the app on a pull request (scripts/ci/nightly_pr_build.py): the
    # product closure and the arch. The fleet job pins its own Xcode (scripts/ci/xcode-pins.txt, in the
    # closure), so the runner's toolchain is not part of it.
    "nightly-pr-build": Job(("arch",), product=True, workflow=".github/workflows/nightly-pr-build.yml"),
    # pr-pipeline.yml's ios fast verdict (scripts/ci/ios_fast_verdict.py): the kit target(s) the plan builds and
    # tests on a Mac, 7,675 Mac min a day (11-27), 1,166 of them a head re-running after its own green. Its closure
    # is the ios-kit step's routed inputs at the merge commit (ci/steps.toml: the iOS sources, the shared packages,
    # the FFI's Rust crates, the Xcode pin), the same set that decides whether any iOS Mac job runs at all, plus the
    # check's own files. `plan` is the plan's targets (a pass of one target is no verdict on another); `xcode_app`
    # the repository's configured Xcode app for pull requests.
    "ios-fast-verdict": Job((), ("plan", "xcode_app"), (
        "scripts/ci/ios_fast_verdict.py", "scripts/ci/ios_fast_verdict.sh", "scripts/ci/ci_steps.py",
        "scripts/ci/hung_test_watchdog.py", "scripts/ci/ci_process_tree.py",
        "ci/steps.toml", "ci/run",
    ), routed="ios-kit", workflow=".github/workflows/pr-pipeline.yml"),
}
GRAPH = route.GRAPH


class Unresolved(Exception):
    """The key cannot name one of the job's inputs."""


def git(root: str, *args: str) -> str:
    return run_bounded(["git", "-C", root, *args], capture_output=True, text=True, check=True,
                          timeout=120).stdout.strip()


def normalize(path: str) -> str:
    """A route pattern as a git path: `webviews/src/*` -> `webviews/src`, `x*` -> its directory."""
    for magic in "*?[":
        if magic in path:
            path = path[:path.index(magic)]
            path = path if path.endswith("/") else path.rsplit("/", 1)[0] if "/" in path else ""
    return path.strip("/")


def graph_reads(root: str, rev: str) -> set[str]:
    try:
        text = git(root, "show", f"{rev}:{GRAPH}")
    except subprocess.CalledProcessError:
        return set()
    try:
        graph = json.loads(text)
        return {read for target in graph["targets"].values() for read in target.get("reads", [])}
    except (ValueError, KeyError, AttributeError, TypeError) as error:
        raise Unresolved(f"{GRAPH} at {rev} does not parse: {error}") from error


def input_paths(root: str, rev: str, job: str) -> list[str]:
    spec = JOBS[job]
    paths = set(spec.inputs or ())
    if job == "cmux-tui-artifacts":
        paths |= tui_tree_inputs(root, rev)
    else:
        paths |= set(MAC_COMMON) | graph_reads(root, rev)
    if spec.web:
        paths |= set(web_bundle_inputs())
    paths = {normalize(path) for path in paths}
    if "" in paths:
        raise Unresolved("an input pattern names the whole tree")
    # A path under a listed directory is covered by that directory's tree id (and git ls-tree would
    # list the inner entry instead of the directory).
    return sorted(path for path in paths if not any(path.startswith(other + "/") for other in paths))


TUI_TREE_INPUTS = "scripts/cmux-next/cmux-tui-tree-inputs.txt"


def tui_tree_inputs(root: str, rev: str) -> set[str]:
    """The paths the bundled cmux-tui tree is keyed by (cmux_tui_tree_key.py), so the app's key
    covers its cmux-tui without computing that key: a fixture under tests or backend stays an input."""
    try:
        text = git(root, "show", f"{rev}:{TUI_TREE_INPUTS}")
    except subprocess.CalledProcessError:
        return set()
    paths = set()
    for line in text.splitlines():
        fields = line.split("#", 1)[0].split()
        if len(fields) == 2:
            paths.add(normalize(fields[1]))
    return paths


PROJECT = "cmux.xcodeproj/project.pbxproj"


def project_files(root: str, rev: str) -> set[str]:
    """The files the Xcode project names relative to the repository root (sourceTree SOURCE_ROOT)."""
    try:
        text = git(root, "show", f"{rev}:{PROJECT}")
    except subprocess.CalledProcessError:
        return set()
    return {normalize(path) for path in re.findall(r'path = "?([^";]+)"?; sourceTree = SOURCE_ROOT;', text)}


def product_keeps(root: str, rev: str) -> set[str]:
    """The paths another input list names, kept as nightly product inputs even inside an excluded tree:
    the Release compile's list, the web bundles' inputs, the bundled release notes, the bundled
    cmux-tui tree's inputs and the files the Xcode project names. app_input_digest.py keeps the same
    set, so the two keys cannot disagree on a listed path."""
    with ThreadPoolExecutor(max_workers=3) as pool:
        f_graph = pool.submit(graph_reads, root, rev)
        f_tui = pool.submit(tui_tree_inputs, root, rev)
        f_proj = pool.submit(project_files, root, rev)
        spec_paths = set(JOBS["release-compile"].inputs or ()) | set(MAC_COMMON) | f_graph.result()
        spec_norm = {normalize(path) for path in spec_paths}
        if "" in spec_norm:
            raise Unresolved("an input pattern names the whole tree")
        rc_inputs = {path for path in spec_norm if not any(path.startswith(other + "/") for other in spec_norm)}
        keeps = (
            rc_inputs
            | {normalize(path) for path in web_bundle_inputs()}
            | {normalize(path) for path in route.BUNDLE_INPUTS}
            | f_tui.result()
            | f_proj.result()
        )
    return {path for path in keeps if path}


def product_inputs(root: str, rev: str) -> dict[str, str]:
    """`mode type oid` of every top-most tree entry outside PRODUCT_EXCLUDES.

    Inside an excluded directory a path another job's input list names stays an input (the
    Release compile's list and the web bundles' inputs: this workflow, .github/actions, docs/mdm,
    tests/fixtures/classic-to-next, web/data/model-catalog). Outside one a listed directory is
    still split, so Packages' test targets never count."""
    with ThreadPoolExecutor(max_workers=2) as pool:
        f_listing = pool.submit(
            run_bounded,
            ["git", "-C", root, "ls-tree", "-r", "-t", "--full-tree", rev],
            capture_output=True, text=True, timeout=120,
        )
        f_keeps = pool.submit(product_keeps, root, rev)
        listing = f_listing.result()
        if listing.returncode != 0:
            raise Unresolved(listing.stderr.strip() or f"git ls-tree {rev} failed")
        keeps = f_keeps.result()
    keep_ancestors: set[str] = set()
    for keep in keeps:
        parent, sep, _ = keep.rpartition("/")
        while sep and parent not in keep_ancestors:
            keep_ancestors.add(parent)
            parent, sep, _ = parent.rpartition("/")
    found: dict[str, str] = {}
    done = None  # a directory recorded or dropped whole: skip what the listing shows under it
    for line in listing.stdout.splitlines():
        meta, _, path = line.partition("\t")
        if done and path.startswith(done):
            continue
        is_tree = " tree " in meta
        parts = path.split("/")
        ancestors = ["/".join(parts[:index]) for index in range(1, len(parts))]
        roots = [parent for parent in ancestors + [path] if product_excluded(parent)]
        if roots:
            # Kept: a listed path at or under the excluded directory, never one above it ("Packages"
            # does not keep Packages/*/Tests).
            if any(parent in keeps and len(parent) >= len(roots[0]) for parent in ancestors + [path]):
                found[path] = meta
            elif is_tree and path in keep_ancestors:
                continue  # only the kept entries under it, as the listing reaches them
            done = path + "/"
            continue
        if is_tree and product_may_exclude_below(path):
            continue  # entry by entry
        found[path] = meta
        done = path + "/"
    return found


def _batch_show_texts(root: str, rev: str, paths: list[str]) -> dict[str, str]:
    """Read multiple blobs at REV through one `git cat-file --batch` subprocess."""
    if not paths:
        return {}
    specs = "".join(f"{rev}:{p}\n" for p in paths).encode("utf-8")
    proc = run_bounded(
        ["git", "-C", root, "cat-file", "--batch"],
        input=specs, capture_output=True, timeout=120,
    )
    if proc.returncode != 0:
        raise Unresolved(proc.stderr.decode("utf-8", errors="replace").strip() or f"git cat-file failed at {rev}")
    out = proc.stdout
    pos = 0
    results: dict[str, str] = {}
    for p in paths:
        nl = out.find(b"\n", pos)
        if nl < 0:
            raise Unresolved(f"truncated git cat-file output reading {rev}:{p}")
        header = out[pos:nl].decode("utf-8", errors="replace").split()
        pos = nl + 1
        if len(header) < 3 or header[1] == "missing":
            raise Unresolved(f"no {p} at {rev}")
        size = int(header[2])
        blob = out[pos : pos + size]
        pos += size + 1
        results[p] = blob.decode("utf-8", errors="replace")
    return results


def routed_inputs(root: str, rev: str, spec: Job) -> dict[str, str]:
    """`mode type oid` of every blob and gitlink at `rev` that the ci/steps.toml step `spec.routed` routes (its
    input globs less its ignores, read at `rev`), plus `spec.inputs` ('-' when absent)."""
    import ci_steps
    with ThreadPoolExecutor(max_workers=2) as pool:
        f_listing = pool.submit(
            run_bounded,
            ["git", "-C", root, "ls-tree", "-r", "--full-tree", rev],
            capture_output=True, text=True, timeout=120,
        )
        try:
            listed = git(root, "ls-tree", "--name-only", f"{rev}", f"ci/{ci_steps.ENTRIES}/")
            entry_paths = [f for f in listed.split() if f.endswith(".toml")]
            texts = _batch_show_texts(root, rev, ["ci/steps.toml", *entry_paths])
            entries = {Path(f).stem: texts[f] for f in entry_paths}
            table = ci_steps.parse(ci_steps.merge_entries(ci_steps.tomllib.loads(texts["ci/steps.toml"]), entries))
        except (subprocess.CalledProcessError, ValueError) as error:
            msg = getattr(error, "stderr", "")
            raise Unresolved((msg.strip() if isinstance(msg, str) and msg.strip() else "") or f"no ci/steps.toml at {rev}") from error
        listing = f_listing.result()
    step = table.steps.get(spec.routed)
    if step is None or not step.inputs:
        raise Unresolved(f"ci/steps.toml at {rev} has no {spec.routed} step inputs")
    if listing.returncode != 0:
        raise Unresolved(listing.stderr.strip() or f"git ls-tree {rev} failed")
    # ios_fast_verdict.routes_ios's rule (an input glob takes the path; the last ignore that matches decides), with
    # each glob compiled once: the tree has tens of thousands of paths.
    takes = [ci_steps.glob_pattern(glob) for glob in step.inputs]
    ignores = [(ci_steps.glob_pattern(glob.lstrip("!")), glob.startswith("!")) for glob in reversed(step.ignore)]

    def routed(path: str) -> bool:
        if not any(pattern.match(path) for pattern in takes):
            return False
        return next((keep for pattern, keep in ignores if pattern.match(path)), True)

    found: dict[str, str] = {}
    for line in listing.stdout.splitlines():
        meta, _, path = line.partition("\t")
        if routed(path):
            found[path] = meta
    if not found:
        raise Unresolved(f"the {spec.routed} step routes no path at {rev}")
    extra_paths = [path for path in spec.inputs or () if path not in found]
    if extra_paths:
        found.update(object_ids(root, rev, extra_paths))
    return dict(sorted(found.items()))


def object_ids(root: str, rev: str, paths: list[str]) -> dict[str, str]:
    """`mode type oid` of each path at `rev` (submodule gitlinks included), or '-' when absent."""
    if not paths:
        return {}
    listing = run_bounded(["git", "-C", root, "ls-tree", "--full-tree", rev, "--", *paths],
                             capture_output=True, text=True, timeout=120)
    if listing.returncode != 0:
        raise Unresolved(listing.stderr.strip() or f"git ls-tree {rev} failed")
    found = {}
    for line in listing.stdout.splitlines():
        meta, _, path = line.partition("\t")
        found[path] = meta
    return {path: found.get(path, "-") for path in paths}


def _batch_rev_parse(root: str, specs: tuple[str, ...]) -> list[str] | None:
    """Resolve multiple git revisions/objects in one `git rev-parse` subprocess."""
    if (
        len(specs) <= 1
        or hasattr(git, "call_args_list")
        or hasattr(run_bounded, "call_args_list")
    ):
        return None
    proc = run_bounded(["git", "-C", root, "rev-parse", *specs], capture_output=True, text=True, timeout=120)
    if proc.returncode != 0:
        return None
    lines = proc.stdout.splitlines()
    if len(lines) != len(specs) or not all(lines):
        return None
    return lines


def fingerprint(root: str, rev: str, job: str, extra: list[str], base_rev: str | None = None,
                workflow_rev: str | None = None, recipe_rev: str | None = None) -> tuple[str, dict]:
    """Fingerprint a source revision using the workflow and recipe from another revision when needed.

    A reusable workflow runs from its merge ref while the build inputs come from the pull request
    head. Older heads can therefore predate the workflow and its driver. Keep the source tree in the
    input closure, but resolve the workflow and recipe blobs from the trusted merge ref.
    """
    spec = JOBS[job]
    values: dict[str, str] = {}
    for item in extra:
        name, sep, value = item.partition("=")
        if not sep:
            raise Unresolved(f"--extra {item!r} is not NAME=VALUE")
        values[name] = " ".join(value.split())
    unknown = sorted(set(values) - set(spec.required) - set(spec.flags) - set(OPTIONAL))
    if unknown:
        raise Unresolved(f"unknown toolchain value {', '.join(unknown)}")
    missing = [name for name in spec.required if not values.get(name)]
    missing += [name for name in spec.flags if name not in values]
    if missing:
        raise Unresolved(f"no toolchain value for {', '.join(missing)}")
    try:
        recipe_ref = recipe_rev or workflow_rev or rev
        wf_ref = workflow_rev or recipe_ref
        want_tree = not spec.routed and not spec.product and (spec.inputs is None or spec.whole_tree)
        want_base = bool(spec.base_inputs and base_rev)
        batch_specs: list[str] = [f"{rev}^{{commit}}", f"{recipe_ref}^{{commit}}", f"{wf_ref}:{spec.workflow}"]
        if want_tree:
            batch_specs.append(f"{rev}^{{tree}}")
        if want_base:
            batch_specs.append(f"{base_rev}^{{commit}}")
        batched = _batch_rev_parse(root, tuple(batch_specs))
        if batched is not None:
            commit, recipe, workflow = batched[0], batched[1], batched[2]
            idx = 3
            tree_sha = batched[idx] if want_tree else None
            if want_tree:
                idx += 1
            base_commit = batched[idx] if want_base else None
        else:
            commit = git(root, "rev-parse", "--verify", f"{rev}^{{commit}}")
            recipe = git(root, "rev-parse", "--verify", f"{recipe_ref}^{{commit}}")
            workflow = git(root, "rev-parse", "--verify", f"{(workflow_rev or recipe)}:{spec.workflow}")
            tree_sha = None
            base_commit = None
        value: dict = {"version": VERSION, "job": job, "workflow": workflow,
                       "toolchain": {name: values[name] for name in spec.required + OPTIONAL if name in values},
                       "flags": {name: values[name] for name in spec.flags}}
        if spec.routed:
            value["inputs"] = routed_inputs(root, commit, spec)
        elif spec.product:
            if job == "nightly-pr-build" and recipe_rev:
                with ThreadPoolExecutor(max_workers=2) as pool:
                    f_prod = pool.submit(product_inputs, root, commit)
                    f_recipe = pool.submit(
                        object_ids, root, recipe,
                        ["scripts/ci/nightly_pr_build.py", ".github/workflows/nightly-pr-build.yml"],
                    )
                    value["inputs"] = f_prod.result()
                    value["inputs"].update(f_recipe.result())
            else:
                value["inputs"] = product_inputs(root, commit)
        elif spec.inputs is None or spec.whole_tree:
            if spec.base_inputs and base_rev:
                if tree_sha is None:
                    with ThreadPoolExecutor(max_workers=2) as pool:
                        f_tree = pool.submit(git, root, "rev-parse", "--verify", f"{rev}^{{tree}}")
                        f_base = pool.submit(
                            lambda: object_ids(root, base_commit or git(root, "rev-parse", "--verify", f"{base_rev}^{{commit}}"),
                                               sorted(spec.base_inputs))
                        )
                        value["tree"] = f_tree.result()
                        value["base_inputs"] = f_base.result()
                else:
                    value["tree"] = tree_sha
                    value["base_inputs"] = object_ids(root, base_commit, sorted(spec.base_inputs))
            else:
                value["tree"] = tree_sha if tree_sha is not None else git(root, "rev-parse", "--verify", f"{rev}^{{tree}}")
        else:
            if spec.base_inputs and base_rev:
                with ThreadPoolExecutor(max_workers=2) as pool:
                    f_in = pool.submit(lambda: object_ids(root, commit, input_paths(root, commit, job)))
                    f_base = pool.submit(
                        lambda: object_ids(root, base_commit or git(root, "rev-parse", "--verify", f"{base_rev}^{{commit}}"),
                                           sorted(spec.base_inputs))
                    )
                    value["inputs"] = f_in.result()
                    value["base_inputs"] = f_base.result()
            else:
                value["inputs"] = object_ids(root, commit, input_paths(root, commit, job))
        if spec.base_inputs and "base_inputs" not in value:
            if not base_rev:
                raise Unresolved(f"{job} keys its base's settings sources: pass --base-rev")
            base = base_commit or git(root, "rev-parse", "--verify", f"{base_rev}^{{commit}}")
            value["base_inputs"] = object_ids(root, base, sorted(spec.base_inputs))
    except subprocess.CalledProcessError as error:
        raise Unresolved(error.stderr.strip() or str(error)) from error
    raw = json.dumps(value, sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(raw.encode()).hexdigest(), value


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("job", choices=sorted(JOBS))
    parser.add_argument("--root", default=".")
    parser.add_argument("--rev", default="HEAD")
    parser.add_argument("--base-rev", help="the base commit (HEAD^1); generated-files keys its settings sources")
    parser.add_argument("--extra", action="append", default=[], help="NAME=VALUE of the toolchain or a flag (repeatable)")
    parser.add_argument("--list-inputs", action="store_true", help="print every keyed path on stderr")
    parser.add_argument("--mirror-plan", default="", help="write a non-enforcing candidate plan (empty disables)")
    args = parser.parse_args(argv)
    if args.list_inputs and (JOBS[args.job].product or JOBS[args.job].routed):
        try:
            spec = JOBS[args.job]
            for path in (routed_inputs(args.root, args.rev, spec) if spec.routed else product_inputs(args.root, args.rev)):
                print(f"input {path}", file=sys.stderr)
        except (Unresolved, subprocess.CalledProcessError) as why:
            print(f"::notice title=No input list for {args.job}::{why}", file=sys.stderr)
        return 0
    if args.list_inputs and JOBS[args.job].inputs is not None:
        # Only the paths: no toolchain needed (tests check the job's scripts are on the list).
        try:
            for path in input_paths(args.root, args.rev, args.job):
                print(f"input {path}", file=sys.stderr)
            for path in sorted(JOBS[args.job].base_inputs):
                print(f"base-input {path}", file=sys.stderr)
        except (Unresolved, subprocess.CalledProcessError) as why:
            print(f"::notice title=No input list for {args.job}::{why}", file=sys.stderr)
        return 0
    try:
        digest, value = fingerprint(args.root, args.rev, args.job, args.extra, args.base_rev)
    except Unresolved as why:
        print(f"::notice title=No reuse for {args.job}::{why}", file=sys.stderr)
        return 0
    if "tree" in value:
        print(f"tree {value['tree']}", file=sys.stderr)
    else:
        present = sum(1 for meta in value["inputs"].values() if meta != "-")
        print(f"inputs {len(value['inputs'])} paths, {present} present", file=sys.stderr)
        if JOBS[args.job].routed:
            print("  (--list-inputs lists them)", file=sys.stderr)
        else:
            for path, meta in value["inputs"].items():
                print(f"  {meta} {path}", file=sys.stderr)
        for path, meta in value.get("base_inputs", {}).items():
            print(f"  base {meta} {path}", file=sys.stderr)
    print(f"workflow {value['workflow']} {JOBS[args.job].workflow}", file=sys.stderr)
    for name, text in sorted({**value["toolchain"], **value["flags"]}.items()):
        print(f"{name} {text}", file=sys.stderr)
    print(f"key=job-pass-{args.job}-{digest[:40]}")
    print(f"fingerprint={digest}")
    if args.mirror_plan:
        try:
            import rebuild_mirror
            rebuild_mirror.start(args.root, args.rev, args.job, value, Path(args.mirror_plan))
        except Exception as why:
            # The observer cannot change the full-tree key or fail the test job.
            print(f"::notice title=Rebuild mirror unavailable::{why}", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
