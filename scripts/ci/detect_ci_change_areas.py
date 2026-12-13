#!/usr/bin/env python3
"""Classify a PR diff into CI areas that should run."""

from __future__ import annotations

import argparse
import ast
import importlib.util
import json
import os
import re
import subprocess
import sys
import time
from dataclasses import dataclass
from functools import lru_cache
from pathlib import Path
from typing import Iterable, Optional
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded, usable_cpus  # noqa: E402


@dataclass(frozen=True)
class ChangeAreas:
    macos: bool
    web: bool
    agent_session_web: bool
    swift_packages: bool
    release_build: bool

    @classmethod
    def all(cls) -> ChangeAreas:
        return cls(macos=True, web=True, agent_session_web=True, swift_packages=True, release_build=True)

    def __or__(self, other: ChangeAreas) -> ChangeAreas:
        return ChangeAreas(
            macos=self.macos or other.macos,
            web=self.web or other.web,
            agent_session_web=self.agent_session_web or other.agent_session_web,
            swift_packages=self.swift_packages or other.swift_packages,
            release_build=self.release_build or other.release_build,
        )

    def as_output_lines(self) -> list[str]:
        return [
            f"macos={bool_output(self.macos)}",
            f"web={bool_output(self.web)}",
            f"agent_session_web={bool_output(self.agent_session_web)}",
            f"swift_packages={bool_output(self.swift_packages)}",
            f"release_build={bool_output(self.release_build)}",
        ]


def bool_output(value: bool) -> str:
    return "true" if value else "false"


def normalize_path(path: str) -> str:
    normalized = path.strip().replace("\\", "/")
    while normalized.startswith("./"):
        normalized = normalized[2:]
    return normalized


CI_WORKFLOW_PATH = ".github/workflows/ci.yml"
GUARD_WORKFLOW_PATH = ".github/workflows/ci-guards.yml"
WEB_WORKFLOW_PATH = ".github/workflows/ci-web.yml"
MACOS_WORKFLOW_PATH = ".github/workflows/ci-macos.yml"
MACOS_XCODE_PROJECT_PATH = "cmux.xcodeproj/project.pbxproj"
MACOS_PRODUCT_TARGET = "cmux-next"

_LOCAL_PATH_DEPENDENCY_RE = re.compile(r'\.package\(\s*(?:name:\s*"[^"]*"\s*,\s*)?path:\s*"([^"]+)"')
_LOCAL_PATH_DECLARATION_RE = re.compile(r"\.package\([^)]*\bpath\s*:", re.DOTALL)
_PACKAGE_PRODUCT_RE = re.compile(r'\.(?:library|executable|plugin)\s*\(\s*name:\s*"([^"]+)"', re.DOTALL)
_PBX_OBJECT_RE = re.compile(r"(?m)^[ \t]*([A-Za-z0-9]+)\s+/\*[^*]*\*/\s*=\s*\{([\s\S]*?)\};[ \t]*$")


def is_other_workflow_config(path: str) -> bool:
    # ci.yml's macOS and web jobs read no other workflow file. An edit to one is
    # checked by the reusable guard workflow and by that workflow's own triggers.
    if path == CI_WORKFLOW_PATH:
        return False
    return path.startswith(".github/workflows/") or path == ".github/actionlint.yaml"


CI_CONTROL_PLANE_ONLY = frozenset({
    # The shared merge helper and its deployment-status classifier are used by
    # GitHub/agents, not by any macOS product job. Keep policy-only changes out
    # of native compile admission; their focused guard tests remain Linux-side.
    "scripts/gh-merge-green",
    "scripts/ci/vercel_merge_gate.py",
    "scripts/tests/test_vercel_merge_gate.py",
    "scripts/ci/web_validation.py",
    # Operational helpers: janitors, census and reporting, registry validation,
    # R2 canaries, build diagnostics. No workflow runs any of them on a macOS
    # runner -- directly or through a wrapper script or composite action -- and
    # none is read by the Xcode product. Their own Linux guards still route
    # independently of the macOS area. Editing one used to buy a universal
    # Release build.
    #
    # test_execution_registry.py is deliberately NOT here: run_python_test_lane.py
    # imports it and ci-macos.yml runs that on a Mac, which is the same reason
    # cache_restore_receipt.py stays out.
    "scripts/ci/actions_artifact_prune.py",
    "scripts/ci/build_graph_health.py",
    "scripts/ci/cmux_workload_profile.py",
    # The portable guard runner and its regression suite execute only in the
    # Linux guard jobs. They are CI control-plane inputs, not native product
    # inputs, so changing either must not admit macOS compile work.
    "scripts/ci/run_ci_guards.py",
    "tests/test_ci_run_guards.py",
    "scripts/ci/notify-indexnow.py",
    "scripts/ci/r2-canary-cloudflare.py",
    "scripts/ci/r2_cache_census.py",
    "scripts/ci/r2_cache_prune.py",
    "scripts/ci/cmux_binaries_prune.py",
    "scripts/ci/r2_storage_census.py",
    "scripts/ci/swift_incremental_diagnostics.py",
    "scripts/ci/triage-radar.py",
    "scripts/ci/validate_test_execution_registry.py",
    # The registry check's pull request lanes (--pr-lanes).
    "scripts/ci/pr_test_lanes.py",
    "scripts/ci/verify-r2-canary.py",
    # ci-web.yml's subarea router. It keeps the web area below -- editing it
    # selects every web subarea through the helper's own ALL_SUBAREA_INPUTS --
    # but it never reaches a macOS build.
    "scripts/ci/web_subareas.py",
})

# Publishing consumes finished products. These exact helpers never run in PR
# compile/test lanes. Validate publishing through its guards/release workflows.
CI_PUBLISHING_ONLY = frozenset({
    "scripts/ci/download-run-artifact.py",
    "scripts/ci/drop-previous-nightlies-with-other-sparkle-key.sh",
    "scripts/ci/nightly-sparkle-key.sh",
    "scripts/prebuild_sparkle_deltas.sh",
    "scripts/sparkle_generate_appcast.sh",
    # The local release script behind /release-local and /release-nightly. No
    # workflow runs it; its guards read it as text on Linux.
    "scripts/build-sign-upload.sh",
})

CI_MACOS_ADMISSION_CONTROL_INPUTS = frozenset({
    "scripts/ci/build_input_fingerprint.py",
    "scripts/ci/find_admitted_build.py",
})

CI_MACOS_TEST_PRODUCT_INPUTS = frozenset({
    "scripts/ci/app_host_test_products.py",
    "scripts/ci/parallel_artifact_download.py",
    "scripts/ci/apfs_clone.py",
    "scripts/ci/sync_tree.py",
    "scripts/ci/canonical-build-root.sh",
    "scripts/ci/compile-app-host-test-product.sh",
    "scripts/ci/product_input_identity.py",
    "scripts/ci/peer_product_source.py",
    "scripts/ci/relocate_package_framework_rpaths.py",
    "scripts/ci/restore-app-host-test-product.sh",
    "scripts/ci/reuse_app_host_products.py",
    "scripts/ci/sanitize-xcode-source-packages-cache.py",
})


# Areas only gate ci.yml and the reusable workflows it calls. A helper no job in
# that tree can execute cannot change what a pull request's lanes do.
_LOCAL_WORKFLOW_CALL_RE = re.compile(r"""uses:\s*["']?\./(\.github/workflows/[A-Za-z0-9_.-]+\.ya?ml)""")
# Text nothing executes: prose, and captured CI logs (#41545's base_red_excuse
# fixtures quote a run that printed tests/test_cmux_next_route.py, which made
# every helper that test names route to every area).
_DOCUMENTATION_SUFFIXES = (".md", ".mdx", ".txt", ".log")
# Files where `#` starts a comment. Outside scripts/, actions and tests/, one
# that names a helper only in a comment does not run it (a Cargo.toml's note on
# the release strip routed that strip script to every lane, #42338).
_HASH_COMMENT_SUFFIXES = (".toml", ".yml", ".yaml", ".sh", ".bash", ".zsh")
# Files where `//` and `/* */` start comments. One that names a helper only in
# a comment does not run it (web/tests/vm-image-cmux-vm-auto-roll.test.ts, #48644,
# cites scripts/ci/one_linux_label.py and made what that helper reaches every area).
_SLASH_COMMENT_SUFFIXES = (".ts", ".tsx", ".js", ".mjs", ".cjs", ".swift", ".rs", ".go")
_SLASH_BLOCK_COMMENT_RE = re.compile(r"/\*.*?\*/", re.S)
_SLASH_LINE_COMMENT_RE = re.compile(r"(?<![:/\\])//[^\n]*")


def _without_slash_comments(text: str) -> str:
    """`text` without `//` line comments (a URL's `://` stays) and `/* */` blocks."""
    return _SLASH_LINE_COMMENT_RE.sub("", _SLASH_BLOCK_COMMENT_RE.sub("", text))
# Data files that name helpers without running them: git attributes, the
# warm-source table, whose entries describe a source in prose (#28568), the
# single-host fallback declaration, whose `fallback` lines name the rescue that
# moves a stuck job (#40880), and every other data file under .github/: tables
# scripts read, issue templates, code owners, the run-request files whose edit
# triggers a workflow. A file listed here is a dead end when ci_helper_areas()
# walks back from a helper. A file under .github/ that is neither here nor a
# workflow, action, script or documentation fails every helper it names open,
# so test_every_github_file_is_placed_by_the_helper_walk fails on the pull
# request that adds it: list it here if nothing executes what it names.
_NON_RUNNING_FILES = frozenset({
    ".gitattributes",
    ".github/CODEOWNERS",
    ".github/ci-infra.manifest", ".github/ci-infra.pin",  # #76297: the infra copy's digests and pin, never run
    ".github/ISSUE_TEMPLATE/bug_report.yml",
    ".github/ISSUE_TEMPLATE/config.yml",
    ".github/ISSUE_TEMPLATE/feature_request.yml",
    ".github/actionlint.yaml",
    ".github/artifact-retention.json",
    ".github/change-classes.json",
    ".github/checkout-lean.json",
    ".github/cloud-backend-paths.json",
    ".github/cloud-harness-matrix/request",
    ".github/cloud-machine-count-probe/request",
    ".github/cloud-staging-test-sweep/request",
    ".github/cloud-surge-proof/request",
    ".github/cloud-vm-image-graduate/request",
    ".github/cold-tier/cmux-lawrence-cold-recipient.crt",
    ".github/design-surfaces.json",
    ".github/gateway-e2e/request",
    ".github/github-token-budget.json",
    ".github/golden-inputs.json",
    ".github/hourly-full-tier.json",
    ".github/ios-review-gate-devices.json",
    ".github/job-size-classes.json",
    ".github/labels.json",
    ".github/language-boundaries.toml",
    # The nightly macOS VM matrix's pool by runner label (#73944): nightly_runner_preflight.py reads it.
    ".github/macos-vm-pool.json",
    ".github/mobile-worker-prod-deploy/request",
    ".github/nightly-known-bad.json",
    # The NIGHTLY's gate list (#71944): tests/test_nightly_next_gates.py reads it against
    # request-nightly-next.sh's refusals; the scripts it names in prose run from elsewhere.
    ".github/nightly-next-gates.toml",
    # Every step that can stop a NEXT nightly publishing (a50157a006d): tests/test_nightly_publish_gates.py reads it.
    ".github/nightly-publish-gates.json",
    ".github/nightly-step-coverage.json",
    ".github/piece-swap.json",
    ".github/post-merge-batch.json",
    ".github/post-merge-checks.json",
    ".github/pr-slow-checks.json",
    ".github/release-thanks.json",
    ".github/review-fabric-policy.json",
    ".github/runner-vocabulary.json",
    ".github/runners.json",
    ".github/rust-workspaces.toml",
    ".github/single-host-fallbacks.json",
    ".github/sparse-checkout-default-path.json",
    ".github/standalone-files.json",
    ".github/swift-warning-budget.tsv",
    ".github/warm-sources.json",
    ".github/workflow-job-bounds.json",
    # The always-run job list job_inputs.py reads: job names, not commands.
    "scripts/ci/job-inputs-always.json",
})


def routed_workflows(root: Path) -> Optional[frozenset[str]]:
    """ci.yml plus every local workflow it calls, transitively.

    None when ci.yml itself is unreadable. A called workflow that is missing
    here (the trusted router's root holds only some of them) is still routed;
    only its own callees go unexpanded.
    """
    seen: set[str] = set()
    frontier = [CI_WORKFLOW_PATH]
    while frontier:
        workflow = frontier.pop()
        if workflow in seen:
            continue
        seen.add(workflow)
        try:
            text = (root / workflow).read_text(encoding="utf-8")
        except OSError:
            if workflow == CI_WORKFLOW_PATH:
                return None
            continue
        frontier.extend(_LOCAL_WORKFLOW_CALL_RE.findall(text))
    return frozenset(seen)


LEAN_CHECKOUT_TABLE = ".github/checkout-lean.json"


# Variables that point git at another repository, index or work tree. Every git call here names its
# tree (`-C root`, or the job's checkout), so one of these left set by the caller only misroutes it:
# a commit hook's relative GIT_INDEX_FILE=.git/index, leaked into an agent's shell from a test
# fixture's commit, failed `sparse-checkout set` in a worktree whose .git is a file ("index file
# open failed: Not a directory"), and every helper walk read "could not search" (2026-12-10).
GIT_LOCATION_VARIABLES = frozenset({"GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_PREFIX", "GIT_COMMON_DIR"})


def _git_env() -> dict[str, str]:
    """os.environ without GIT_LOCATION_VARIABLES, for every git this router runs."""
    return {key: value for key, value in os.environ.items() if key not in GIT_LOCATION_VARIABLES}


@lru_cache(maxsize=None)
def _tree_is_complete(root: str) -> bool:
    """True when the tree at `root` holds every file the helper walk searches.

    ci.yml's `changes` job checks out a narrower sparse set than the table's `sparse_checkout`
    (.github/checkout-lean.json), which saves the blobs of the paths routing never opens
    (78-80 s of a cold workspace, 2026-11-23). The helper walk's `git grep` sees only checked-out
    files, so before its first search it widens the checkout to the table's patterns: the tree
    the job had before it was narrowed, and the same answer. A checkout that is not sparse is
    complete already. False when the table or the widening fails, which the walk reads as
    "could not search" and answers every area.
    """
    def git(*args: str, **options) -> subprocess.CompletedProcess:
        return subprocess.run(["git", "-C", root, *args], capture_output=True, text=True, env=_git_env(), **options)

    try:
        if git("config", "--bool", "core.sparseCheckout").stdout.strip() != "true":
            return True
        patterns = json.loads((Path(root) / LEAN_CHECKOUT_TABLE).read_text(encoding="utf-8"))["sparse_checkout"]
        widened = git("sparse-checkout", "set", "--no-cone", "--stdin", input="\n".join(patterns) + "\n", timeout=240)
        return widened.returncode == 0
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError):
        return False


# One `git grep` of the whole tree takes about 3 s on a runner, and the helper walk runs one per token.
# cmux#62625 touched 110 scripts: ~165 searches, many of them the same token again, ran past the `changes`
# job's 5-minute timeout, so every CI run of it ended cancelled. While classify_files() runs, answers are
# kept per token (the tree does not change under it), and past HELPER_WALK_BUDGET_ENV seconds the walk
# answers every area, as for a tree it cannot search: the route is wider, never narrower, and it ends.
HELPER_WALK_BUDGET_ENV = "CMUX_CI_HELPER_WALK_BUDGET_S"
DEFAULT_HELPER_WALK_BUDGET_S = 150.0
_naming_cache: Optional[dict[tuple[str, str], Optional[list[str]]]] = None
_walk_deadline: Optional[float] = None


def _helper_walk_budget_s() -> float:
    try:
        return max(0.0, float(os.environ.get(HELPER_WALK_BUDGET_ENV) or DEFAULT_HELPER_WALK_BUDGET_S))
    except ValueError:
        return DEFAULT_HELPER_WALK_BUDGET_S


class _helper_walk_scope:
    """Keeps _files_naming() answers and one deadline for a classification; nested scopes share the
    outermost. Outside a scope every call searches the tree and no deadline applies, as before."""

    def __enter__(self) -> None:
        global _naming_cache, _walk_deadline
        self._outer = _naming_cache is not None
        if not self._outer:
            _naming_cache = {}
            _walk_deadline = time.monotonic() + _helper_walk_budget_s()

    def __exit__(self, *exc: object) -> None:
        global _naming_cache, _walk_deadline
        if not self._outer:
            _naming_cache = None
            _walk_deadline = None
            _name_indexes.pop(None, None)
            _scope_index_keys.clear()


def _helper_walk_out_of_time() -> bool:
    return _walk_deadline is not None and time.monotonic() > _walk_deadline


def _grep_tree(root: Path, tokens: list[str]) -> Optional[subprocess.CompletedProcess]:
    """`git grep -I -l -F` for `tokens` over the tree, stopped at the walk's deadline.

    The deadline was checked only between searches, so one search started just before it ran on:
    with 31 other workers reading the tree, a search takes 50-100 s, and the walk answered at
    300 s against a 150 s budget. None when the search fails or the deadline stops it, which the
    walk reads as "could not search" and answers every area, as it did past the deadline before.
    """
    command = ["git", "-C", str(root), "grep", "-I", "-l", "-F"]
    for token in tokens:
        command += ["-e", token]
    timeout = None if _walk_deadline is None else max(0.0, _walk_deadline - time.monotonic())
    try:
        result = run_bounded(command, capture_output=True, text=True, timeout=timeout, env=_git_env())
    except subprocess.TimeoutExpired:
        return None
    return result if result.returncode in (0, 1) else None


# A name index, built once per tree, answers every token of a walk from memory: one read of the tree,
# split over the machine's cores, instead of one `git grep` per walk level. Each `git grep` reads all
# ~81,500 tracked files (1.5 GB); alone that is 2-6 s, but under the 32-worker router suite one took
# 50-100 s, and the routing test's ~17 of them sat at the 150 s budget (191-242 s, red in 2 of 3
# runs, 2026-12-01). The index holds, per name that a tracked path is made of, the text files that
# name it as a whole word; a token's files are those holding every name its path is made of, each then
# checked as `git grep -F` plus the whole-name rule check it, so the answer is the same. A clean
# worktree keeps its index for the process (the same HEAD tree, the same files); a dirty one for one
# classification. A tree under NAME_INDEX_MIN_FILES, or a sparse one, greps as before.
NAME_INDEX_MIN_FILES = 5000
_NAME_BYTES = bytes(c if chr(c).isascii() and (chr(c).isalnum() or chr(c) in "_-") else 32 for c in range(256))


@dataclass
class _NameIndex:
    paths: list[str]
    names: frozenset[bytes]
    files: dict[bytes, list[int]]


# Keyed by (root, HEAD tree) for a clean worktree; None holds the current classification's dirty-tree indexes.
_name_indexes: dict[object, dict[str, Optional[_NameIndex]]] = {}


def _index_part(paths: list[str], first: int, step: int, names: frozenset[bytes], root: str) -> dict[bytes, list[int]]:
    files: dict[bytes, list[int]] = {}
    for number in range(first, len(paths), step):
        try:
            with open(os.path.join(root, paths[number]), "rb") as handle:
                data = handle.read()
        except OSError:
            continue
        if b"\0" in data[:8000]:  # git grep -I's binary rule
            continue
        for name in names.intersection(data.translate(_NAME_BYTES).split()):
            files.setdefault(name, []).append(number)
    return files


def _build_name_index(root: str) -> Optional[_NameIndex]:
    """Every tracked regular file the worktree's `git grep` reads, indexed by the path names it holds.
    None when the tree is small, a part fails or the walk's deadline passes: the walk greps instead.
    The parts are plain forks, not multiprocessing children: the router test suite runs in daemonic
    Pool workers, which multiprocessing forbids to have children."""
    import pickle
    import select

    sparse = subprocess.run(["git", "-C", root, "config", "--bool", "core.sparseCheckout"], capture_output=True, text=True,
                            env=_git_env())
    if sparse.stdout.strip() == "true":
        return None
    listed = subprocess.run(["git", "-C", root, "ls-files", "-z", "-s", "-t"], capture_output=True, env=_git_env())
    if listed.returncode != 0 or not hasattr(os, "fork"):
        return None
    paths = []
    for entry in listed.stdout.split(b"\0"):
        if not entry:
            continue
        meta, _, path = entry.partition(b"\t")
        tag, mode = meta.split(b" ")[:2]
        if tag == b"S":
            # `git grep` reads a skip-worktree entry from its blob, which the index does not: a sparse
            # tree (ci.yml's `changes` job, even widened) greps as before.
            return None
        if mode in (b"100644", b"100755"):  # links and submodules are not read, as by `git grep`
            paths.append(path.decode("utf-8", errors="surrogateescape"))
    if len(paths) < NAME_INDEX_MIN_FILES:
        return None
    names = frozenset("\n".join(paths).encode("utf-8", errors="surrogateescape").translate(_NAME_BYTES).split())
    step = max(1, min(16, usable_cpus()))
    parts: dict[int, tuple[int, bytearray]] = {}
    try:
        for first in range(step):
            read_end, write_end = os.pipe()
            pid = os.fork()
            if pid == 0:
                code = 1
                try:
                    os.close(read_end)
                    with os.fdopen(write_end, "wb") as out:
                        pickle.dump(_index_part(paths, first, step, names, root), out, protocol=pickle.HIGHEST_PROTOCOL)
                    code = 0
                finally:
                    os._exit(code)
            os.close(write_end)
            parts[read_end] = (pid, bytearray())
        waiting = select.poll()
        for end in parts:
            waiting.register(end, select.POLLIN | select.POLLHUP)
        open_ends = set(parts)
        while open_ends:
            left = None if _walk_deadline is None else _walk_deadline - time.monotonic()
            if left is not None and left <= 0:
                return None
            ready = waiting.poll(None if left is None else max(1, int(left * 1000)))
            if not ready:
                return None
            for end, _ in ready:
                chunk = os.read(end, 1 << 20)
                if chunk:
                    parts[end][1].extend(chunk)
                else:
                    waiting.unregister(end)
                    open_ends.discard(end)
        files: dict[bytes, list[int]] = {}
        for end, (pid, data) in parts.items():
            _, status = os.waitpid(pid, 0)
            parts[end] = (0, data)
            if status != 0:
                return None
            for name, numbers in pickle.loads(bytes(data)).items():
                files.setdefault(name, []).extend(numbers)
        for numbers in files.values():
            numbers.sort()
        return _NameIndex(paths, names, files)
    except (OSError, EOFError, ValueError, pickle.UnpicklingError):
        return None
    finally:
        for end, (pid, _) in parts.items():
            try:
                os.close(end)
            except OSError:
                pass
            if pid:
                try:
                    os.kill(pid, 9)
                    os.waitpid(pid, 0)
                except (OSError, ChildProcessError):
                    pass


_scope_index_keys: dict[str, object] = {}


def _name_index(root: str) -> Optional[_NameIndex]:
    """The tree's name index, inside a classification only. Whether the worktree is clean is read once
    a classification: the tree does not change under one."""
    if _naming_cache is None:
        return None
    if root not in _scope_index_keys:
        try:
            status = subprocess.run(["git", "-C", root, "status", "--porcelain", "--untracked-files=no"],
                                    capture_output=True, text=True, env=_git_env())
            tree = subprocess.run(["git", "-C", root, "rev-parse", "HEAD^{tree}"], capture_output=True, text=True,
                                  env=_git_env())
            clean = status.returncode == 0 and not status.stdout.strip() and tree.returncode == 0
        except (OSError, subprocess.SubprocessError):
            clean = False
        _scope_index_keys[root] = (root, tree.stdout.strip()) if clean else None
    held = _name_indexes.setdefault(_scope_index_keys[root], {})
    if root not in held:
        held[root] = _build_name_index(root)
    return held[root]


_NOT_INDEXED = object()


def _indexed_naming(root: Path, token: str):
    """The files naming `token`, from the tree's name index, or _NOT_INDEXED to search the tree."""
    index = _name_index(str(root))
    names = token.encode("utf-8", errors="surrogateescape").translate(_NAME_BYTES).split()
    if index is None or not names or any(name not in index.names for name in names):
        return _NOT_INDEXED
    holders = sorted((index.files.get(name, []) for name in names), key=len)
    candidates = set(holders[0]).intersection(*holders[1:])
    needle = token.encode("utf-8", errors="surrogateescape")
    whole_name = _whole_name(token)
    named = []
    for number in sorted(candidates):
        try:
            data = (root / index.paths[number]).read_bytes()
        except OSError:
            return None
        if needle in data and whole_name.search(data.decode("utf-8", errors="replace")):
            named.append(index.paths[number])
    return named


def _files_naming(root: Path, token: str) -> Optional[list[str]]:
    """Tracked files that name `token` as a whole name, not inside a longer one.

    `tests/test_foo.py` names the test, not `foo`; the test is its own
    referrer and is judged by its own rule.
    """
    key = (str(root), token)
    if _naming_cache is not None and key in _naming_cache:
        return _naming_cache[key]
    named = _files_naming_uncached(root, token)
    if _naming_cache is not None:
        _naming_cache[key] = named
    return named


def _prefetch_naming(root: Path, tokens: Iterable[str]) -> None:
    """Fills the classification's cache for every token in `tokens` it lacks with one `git grep`.

    One whole-tree `git grep` costs the same for one `-e` as for forty: it reads every tracked file
    either way, and that read is the cost (3.4 s a token alone on a lane VM, 108 s with 31 others
    running, 2026-11-30, which made the 32-worker test run pass the walk's budget). The batch's hits
    map back to tokens by each file's bytes, as `git grep -F -e TOKEN` alone matches, then by the same
    whole-name rule, so every token gets the answer _files_naming_uncached() would give. A failed
    search or read fills nothing, and each token then searches alone, as before. Outside a
    classification (no cache) it does nothing.
    """
    if _naming_cache is None:
        return
    todo = sorted({token for token in tokens if token and (str(root), token) not in _naming_cache})
    if len(todo) < 2 or not _tree_is_complete(str(root)) or _name_index(str(root)) is not None:
        return
    result = _grep_tree(root, todo)
    if result is None:
        return
    hits: dict[str, list[str]] = {token: [] for token in todo}
    for candidate in result.stdout.splitlines():
        try:
            data = (root / candidate).read_bytes()
        except OSError:
            return
        matched = [token for token in todo if token.encode("utf-8") in data]
        if not matched:
            continue
        text = data.decode("utf-8", errors="replace")
        for token in matched:
            if _whole_name(token).search(text):
                hits[token].append(candidate)
    for token in todo:
        _naming_cache[(str(root), token)] = hits[token]


def _whole_name(token: str) -> "re.Pattern[str]":
    return re.compile(rf"(?<![A-Za-z0-9_-]){re.escape(token)}(?![A-Za-z0-9_-])")


def _files_naming_uncached(root: Path, token: str) -> Optional[list[str]]:
    if not _tree_is_complete(str(root)):
        return None
    indexed = _indexed_naming(root, token)
    if indexed is not _NOT_INDEXED:
        return indexed
    # -I: a binary file (an image, an archive) names no helper.
    result = _grep_tree(root, [token])
    if result is None:
        return None
    whole_name = _whole_name(token)
    named = []
    for candidate in result.stdout.splitlines():
        try:
            text = (root / candidate).read_text(encoding="utf-8", errors="replace")
        except OSError:
            return None
        if whole_name.search(text):
            named.append(candidate)
    return named


def searchable_files(root: Path, pathspec: str) -> Optional[frozenset[str]]:
    """The tracked files under `pathspec` that _files_naming() can return: the
    non-empty text files. None when git cannot search the tree."""
    if not _tree_is_complete(str(root)):
        return None
    result = subprocess.run(
        ["git", "-C", str(root), "grep", "-I", "-l", "-e", "", "--", pathspec],
        capture_output=True, text=True, env=_git_env(),
    )
    if result.returncode not in (0, 1):
        return None
    return frozenset(result.stdout.splitlines())


def _is_docs_table(path: str) -> bool:
    """A table under docs/ that local tools read, never CI (#61514's
    docs/benches/relevance-map.toml lists the tests a path's bench runs, and
    made every helper those tests reach route to every area)."""
    return path.startswith("docs/") and path.endswith((".toml", ".json", ".yml", ".yaml"))


# Suffixes of a table a script reads. A file with one directly under .github/ (not workflows/, not actions/) is
# data: GitHub runs nothing there but workflows and actions, and every such file the walk had placed by hand
# (24 .json, 3 .toml, a .tsv, a .yaml in _NON_RUNNING_FILES) was one. Listing each by hand drifted: six landed
# unlisted (ci-infra.manifest, ci-infra.pin, job-size-classes.json, pr-slow-checks.json, runner-vocabulary.json,
# sparse-checkout-default-path.json), and the manifest, which lists every scripts/ci copy with its hash, made
# those scripts every area (test_repository_helpers_route_by_where_they_run went red on the base, cmux#78682).
_GITHUB_TABLE_SUFFIXES = (".json", ".toml", ".yml", ".yaml", ".tsv", ".pin", ".manifest")
# Image files: never run, and git grep skips them, so they name nothing; placed so no .github file is unplaced.
_IMAGE_SUFFIXES = (".png", ".jpg", ".jpeg", ".gif", ".webp", ".svg")


def _is_github_table(path: str) -> bool:
    """A .github table or entry file, or an image outside workflows/actions, is data whatever it names."""
    if not path.startswith(".github/") or path.startswith((".github/workflows/", ".github/actions/")):
        return False
    if path.endswith(_IMAGE_SUFFIXES):
        return True
    return path.endswith(_GITHUB_TABLE_SUFFIXES) and (
        path.count("/") == 1 or path.count("/") == 2 and path.split("/")[1].endswith(".d")
    )


def _is_run_request_file(path: str) -> bool:
    """A `.github/NAME/request` file: prose whose edit triggers a workflow by its `paths:` filter, never run. Each was
    listed by hand; #70854's cloud-prod-test-sweep/request was not, and the helper walk test went red on the base."""
    parts = path.split("/")
    return len(parts) == 3 and parts[0] == ".github" and parts[2] == "request"


_STEP_FILE_RE = re.compile(r"ci/steps\.d/[A-Za-z0-9_-]+\.toml")


def _is_step_file(path: str) -> bool:
    """A `ci/steps.d/NAME.toml` step file, which scripts/ci/ci_steps.py merges into ci/steps.toml as step NAME.
    The walk placed the table but not its files: #70776's acpmux-skew-matrix.toml names
    scripts/ci/cmux-tui-test-target.sh, and every script that reaches it went to macOS and Release."""
    return _STEP_FILE_RE.fullmatch(path) is not None


def referrer_role(path: str) -> Optional[str]:
    """What ci_helper_areas() makes of a tracked file that names a helper, or
    None when it cannot place the file and so answers every area.

    "workflow": routed by its jobs, or a dead end outside ci.yml's call tree.
    "documentation" and "data": a dead end. "action": followed through the jobs
    that use its directory. "script": followed through whatever names it.
    "test": placed by where the test runs.
    """
    if path.startswith(".github/workflows/"):
        return "workflow"
    if path == "ci/steps.toml" or _is_step_file(path):
        # The CI v2 step table (and its ci/steps.d/NAME.toml steps, scripts/ci/ci_steps.py ENTRIES): pr-pipeline.yml
        # runs them by their own `inputs` outside ci.yml's call tree: a dead end. Its path lists made helpers every area.
        return "workflow"
    if path.endswith(_DOCUMENTATION_SUFFIXES) or _is_docs_table(path):
        return "documentation"
    if path in _NON_RUNNING_FILES or Path(path).name in (".gitignore", ".dockerignore"):
        # An ignore list names paths, never runs them: .gitignore names scripts/ci/reach_map.py's build output,
        # which made scripts/ci/owned_build_state.py every area.
        return "data"
    if path.endswith(_MINIFIED_SUFFIXES):
        # A minified vendored bundle is third-party code shipped as a file; it runs nothing of this repository:
        # Resources/markdown-viewer/mermaid.min.js holds `sim` as an identifier, which made scripts/ci/owned_build_state.py
        # every area once the Swift and catalog hits were gone (cmux#81709, 2026-12-13).
        return "data"
    if path.endswith(_LOCALIZATION_SUFFIXES):
        # A localization catalog holds UI strings, never runs anything: CmuxNextPhone/Localizable.xcstrings' Turkish
        # "simülatör" read as naming scripts/nightly-sim/sim.py, which made scripts/ci/owned_build_state.py every area
        # (cmux#81709, 2026-12-12).
        return "data"
    if path.startswith("ci/steps.d/") and path.endswith(".reads"):
        # A step's generated input list (#75289: `inputs_from`, from the crate graph): paths and prose, never run. Its
        # header names cmux-next-member-tests.sh, which made that script, and every helper it reaches, every area.
        return "data"
    if _is_run_request_file(path) or _is_github_table(path):
        return "data"
    if path.startswith("ci/") and path.endswith((".json", ".toml")):
        # A table under ci/ other than the step table (push_only_workflows.json, required-checks.toml,
        # proof-record/schema.json): scripts read it, nothing runs it. push_only_workflows.json names the
        # post-merge workflow, which made scripts/ci/owned_build_state.py every area.
        return "data"
    if path.startswith("tests/fixtures/") and path.endswith((".yml", ".yaml", ".json")):
        # A captured workflow or a table a test reads, never run as CI
        # (#64464's base_red_excuse_step_mapping/cmux-63557-acpmux.yml snapshot
        # named the warm-target helpers and made them every area).
        return "data"
    if path.startswith(".github/actions/") and path.endswith(("/action.yml", "/action.yaml")):
        return "action"
    if path.startswith("tests/"):
        return "test"
    if path.startswith("scripts/") or (path.startswith(".github/") and path.endswith(_WALKABLE_SCRIPT_SUFFIXES)):
        # A script under .github/ (an action's own script, .github/scripts/)
        # runs wherever the files that name it run, like one under scripts/.
        return "script"
    return None


def _is_nested_script(path: str) -> bool:
    """Whether `path` is a script in a `scripts/` directory below the root (cmux-next-ios/scripts/review.sh and the
    review_mac.py it runs), which referrer_role() does not place: the walk follows it by what runs it by its path."""
    parts = Path(path).parts
    return len(parts) > 2 and "scripts" in parts[1:-1] and path.endswith(_WALKABLE_SCRIPT_SUFFIXES)


def cmux_tui_source_areas(path: str) -> Optional[ChangeAreas]:
    """The areas a cmux-tui Rust source selects as a change of its own, or None for any other file.

    cmux-tui/ is the standalone Rust project its own workflow gates; ci.yml routes a change to one of
    its sources by is_macos_change() and is_web_change() (cmux-tui/crates/cmux-git/ feeds ci-web.yml),
    as _classify_paths() does. A helper such a file names runs in those jobs at most.

    A JSON table under a crate's src/ is compiled into it (`include_str!`) and runs nothing of its own:
    cmux-tui's ui_goto/routes.json names scripts/cmux-next/hot-verify.py in its prose, which made
    scripts/ci/owned_build_state.py every area (cmux#81709, 2026-12-13). It routes like the crate's sources.
    """
    if not path.startswith("cmux-tui/"):
        return None
    if not (path.endswith(".rs") or (path.endswith(".json") and "/src/" in path)):
        return None
    macos = is_macos_change(path, None)
    return ChangeAreas(
        macos=macos,
        web=is_web_change(path),
        agent_session_web=is_agent_session_web_change(path),
        swift_packages=False,
        release_build=macos and not is_release_build_neutral(path),
    )


def is_unowned_ci_helper(path: str) -> bool:
    return (
        path.startswith("scripts/ci/")
        and path.endswith(".py")
        and "/" not in path[len("scripts/ci/") :]
        and path not in CI_CONTROL_PLANE_ONLY
        and path not in CI_PUBLISHING_ONLY
        and path not in CI_MACOS_ADMISSION_CONTROL_INPUTS
        and path not in CI_MACOS_TEST_PRODUCT_INPUTS
    )


# Script sources ci_helper_areas() can trace through the tree by name.
# .ps1: a Windows job's PowerShell script (#42833 added .github/scripts/cmux-rd-motion.ps1 unplaced).
# .cjs: an actions/github-script module (#78452's .github/scripts/nightly/promote-*.cjs were unplaced).
_WALKABLE_SCRIPT_SUFFIXES = (".py", ".sh", ".bash", ".zsh", ".js", ".mjs", ".cjs", ".ts", ".ps1")


def is_walkable_script(path: str) -> bool:
    return path.startswith("scripts/") and path.endswith(_WALKABLE_SCRIPT_SUFFIXES)


def forces_all_areas(path: str) -> bool:
    # Unknown direct CI implementation files remain fail-open. Narrow only
    # explicitly-owned control-plane helpers whose product-area semantics are
    # covered by a dedicated lane.
    if is_unowned_ci_helper(path):
        return True
    return path == CI_WORKFLOW_PATH


_TEST_REFERENCE_RE = re.compile(r"tests/[A-Za-z0-9_./-]*")
_CI_GUARD_PROFILE_MARKER = "scripts/ci/cmux_workload_profile.py run cmux.ci.guard"
_CI_GUARD_ENTRYPOINT = "scripts/ci/workloads/ci-guard.sh"


def is_plainly_linux_runner(runs_on: str) -> bool:
    # Anything else counts as macOS: a matrix or needs expression, a list or
    # group on the following lines, or a label this does not recognize.
    value = runs_on.strip()
    # A CI_LINUX_SPLIT lookup is keyed by the job's name (#79936): ['ci/macos-admission-gate'] names no Mac label.
    value = re.sub(r"\['ci/[\w-]+'\]", "", value)
    if not value or re.search(r"macos|matrix\.|needs\.|inputs\.", value, re.IGNORECASE):
        return False
    return bool(re.search(r"LINUX_RUNNER|LINUX_ARM64_RUNNER|ubuntu|'cmux-linux'", value))


_JOB_SPLIT_RE = re.compile(r"(?m)^  (?=[A-Za-z0-9_-]+:\s*$)")

# `changes` routes every other job and `ci-status` is the required gate, so an
# edit to either always runs every area.
_ROUTING_JOBS = frozenset({"changes", "ci-status"})


def split_workflow_jobs(workflow: str) -> Optional[tuple[str, dict[str, str]]]:
    """Return the text before `jobs:` and each job's block, or None if unreadable."""
    preamble, found, body = workflow.partition("\njobs:\n")
    if not found:
        return None
    jobs: dict[str, str] = {}
    for block in _JOB_SPLIT_RE.split(body):
        name, _, _ = block.partition(":")
        if not block.strip():
            continue
        if not re.fullmatch(r"[A-Za-z0-9_-]+", name) or name in jobs:
            return None
        jobs[name] = block
    return (preamble, jobs) if jobs else None


def job_is_plainly_linux(block: str) -> bool:
    runs_on = re.search(r"(?m)^    runs-on:[ \t]*(.*)$", block)
    return bool(runs_on) and is_plainly_linux_runner(runs_on.group(1))


def _changed_workflow_jobs(base: str, head: str) -> Optional[tuple[dict[str, str], dict[str, str], frozenset[str]]]:
    """Each side's job blocks and the jobs that differ, or None.

    None when either side is unreadable, the text before `jobs:` differs (it
    reaches every job), or nothing differs; each caller then fails open.
    """
    base_parts = split_workflow_jobs(base)
    head_parts = split_workflow_jobs(head)
    if base_parts is None or head_parts is None:
        return None
    (base_preamble, base_jobs), (head_preamble, head_jobs) = base_parts, head_parts
    if base_preamble != head_preamble:
        return None
    changed = frozenset(name for name in base_jobs.keys() | head_jobs.keys() if base_jobs.get(name) != head_jobs.get(name))
    return (base_jobs, head_jobs, changed) if changed else None


NO_AREAS = ChangeAreas(macos=False, web=False, agent_session_web=False, swift_packages=False, release_build=False)

# What a ci.yml job that calls one of these reusable workflows selects. Its
# `with:` inputs, `if:` and `needs:` all sit in the calling job's own block.
_CALLED_WORKFLOW_AREAS = {
    MACOS_WORKFLOW_PATH: ChangeAreas(
        macos=True, web=False, agent_session_web=False,
        swift_packages=False, release_build=True,
    ),
    WEB_WORKFLOW_PATH: ChangeAreas(
        macos=False, web=True, agent_session_web=True,
        swift_packages=False, release_build=False,
    ),
}
_JOB_CALL_RE = re.compile(r"""(?m)^    uses:[ \t]*["']?\./(\.github/workflows/[A-Za-z0-9_.-]+\.ya?ml)["']?[ \t]*$""")


def ci_workflow_change_areas(base: str, head: str) -> Optional[ChangeAreas]:
    """The areas a ci.yml edit selects, compared job by job, or None for all.

    A plainly Linux job selects nothing, including the gates that decide
    whether macOS runs without running Mac work (`macos-admission-gate`). A job that
    calls ci-macos.yml or ci-web.yml selects that area. Routing
    jobs, the preamble, and any other job run every area.
    """
    diff = _changed_workflow_jobs(base, head)
    if diff is None:
        return None
    base_jobs, head_jobs, changed = diff
    if changed & _ROUTING_JOBS:
        return None
    selected = NO_AREAS
    for name in changed:
        for jobs in (base_jobs, head_jobs):
            block = jobs.get(name)
            if block is None or job_is_plainly_linux(block):
                continue
            call = _JOB_CALL_RE.search(block)
            called = _CALLED_WORKFLOW_AREAS.get(call.group(1)) if call else None
            if called is None:
                return None
            selected = selected | called
    return selected


def ci_workflow_change_is_linux_only(base: str, head: str) -> bool:
    """True when base and head ci.yml differ only in jobs that run on Linux.

    Triggers, env, permissions and concurrency live before `jobs:` and reach
    every job, so any change there is not Linux-only. Unreadable input and an
    unchanged file are not Linux-only either, so the caller fails open.
    """
    return ci_workflow_change_areas(base, head) == NO_AREAS


def _release_jobs(jobs: dict[str, str]) -> frozenset[str]:
    """Jobs that read the Release route, and the jobs whose outputs feed them.

    Only a job gated on `inputs.release_build` pulls in the jobs whose outputs
    it reads. The status gate names the route only to report it, so what it
    reads from the other jobs does not reach the Release build.
    """
    named = {name for name, block in jobs.items() if "release_build" in block}
    consumers = {name for name, block in jobs.items() if "inputs.release_build" in block}
    while True:
        feeders = {
            name
            for name in jobs
            if name not in consumers
            and any(
                re.search(rf"needs\.{re.escape(name)}\.outputs\b", jobs[consumer])
                for consumer in consumers
            )
        }
        if not feeders:
            return frozenset(named | consumers)
        consumers |= feeders


_FULL_LINE_COMMENT_RE = re.compile(r"(?m)^[ \t]*#(?![!{]).*\n?")
_INPUTS_BLOCK_RE = re.compile(r"(?ms)^  workflow_call:\n    inputs:\n(.*?)(?=^ {0,4}\S)")
_INPUT_ENTRY_RE = re.compile(r"(?m)^      ([A-Za-z0-9_-]+):[ \t]*(?:#.*)?\n")
_INPUT_LEVEL_RE = re.compile(r"(?m)^      \S.*$")


def _significant_lines(text: str) -> list[str]:
    return [line.rstrip() for line in text.splitlines() if line.strip()]


def _workflow_call_inputs(preamble: str) -> Optional[tuple[str, dict[str, str]]]:
    """The preamble without its workflow_call inputs, and each input's block.

    None when an inputs block is there but unreadable. Without one, the rest is
    None, and the caller compares the whole preamble instead.
    """
    preamble = _FULL_LINE_COMMENT_RE.sub("", preamble)
    match = _INPUTS_BLOCK_RE.search(preamble + "\nend:\n")
    if match is None:
        return (None, {}) if "inputs:" not in preamble else None
    block = match.group(1)
    # Every line at an input's indent must open a block-style input; a flow
    # style or unfamiliar one would pin its edit on the input before it.
    if any(not _INPUT_ENTRY_RE.fullmatch(line + "\n") for line in _INPUT_LEVEL_RE.findall(block)):
        return None
    names = _INPUT_ENTRY_RE.findall(block)
    pieces = _INPUT_ENTRY_RE.split(block)
    if pieces[0].strip() or len(names) != len(set(names)):
        return None
    inputs = dict(zip(names, pieces[2::2]))
    return preamble[: match.start(1)] + preamble[match.end(1) :], inputs


def _macos_workflow_changed_jobs(base: str, head: str) -> Optional[tuple[dict[str, str], dict[str, str], frozenset[str]]]:
    """Like _changed_workflow_jobs(), for ci-macos.yml.

    Full-line comments change no job, though the macOS area still runs the
    file. A changed workflow_call input reaches only the jobs that read it;
    any other change above `jobs:` reaches every job, so the answer is None.
    """
    if base == head:
        return None
    base_parts = split_workflow_jobs(base)
    head_parts = split_workflow_jobs(head)
    if base_parts is None or head_parts is None:
        return None
    (base_preamble, base_jobs), (head_preamble, head_jobs) = base_parts, head_parts
    base_inputs = _workflow_call_inputs(base_preamble)
    head_inputs = _workflow_call_inputs(head_preamble)
    if base_inputs is None or head_inputs is None:
        return None
    base_rest = base_inputs[0] if base_inputs[0] is not None else _FULL_LINE_COMMENT_RE.sub("", base_preamble)
    head_rest = head_inputs[0] if head_inputs[0] is not None else _FULL_LINE_COMMENT_RE.sub("", head_preamble)
    if _significant_lines(base_rest) != _significant_lines(head_rest):
        return None
    changed_inputs = {
        name for name in base_inputs[1].keys() | head_inputs[1].keys()
        if _significant_lines(base_inputs[1].get(name, "")) != _significant_lines(head_inputs[1].get(name, ""))
        or (name in base_inputs[1]) != (name in head_inputs[1])
    }
    if any(re.search(rf"\binputs\.{re.escape(item)}\b", head_rest) for item in changed_inputs):
        # The workflow's own env reads it, and every job inherits that.
        return None
    changed = {
        name
        for name in base_jobs.keys() | head_jobs.keys()
        if _FULL_LINE_COMMENT_RE.sub("", base_jobs.get(name, "")) != _FULL_LINE_COMMENT_RE.sub("", head_jobs.get(name, ""))
    }
    for name, block in head_jobs.items():
        if any(re.search(rf"\binputs\.{re.escape(item)}\b", block) for item in changed_inputs):
            changed.add(name)
    # Nothing but comments differs: the macOS area still runs the file.
    return base_jobs, head_jobs, frozenset(changed)


def macos_workflow_change_areas(base: str, head: str) -> Optional[ChangeAreas]:
    """The areas a ci-macos.yml edit selects, compared job by job, or None for all.

    Every job the workflow owns runs behind the macOS area. Only a job that
    mentions `release_build` (the Release jobs, the steps that produce their
    helper, the status gate that reports them), or whose outputs such a job
    reads, needs the Release build as well. A changed workflow_call input reaches the jobs that read it; the rest of
    the preamble reaches every job.
    """
    diff = _macos_workflow_changed_jobs(base, head)
    if diff is None:
        return None
    base_jobs, head_jobs, changed = diff
    release = _release_jobs(base_jobs) | _release_jobs(head_jobs)
    return ChangeAreas(
        macos=True, web=False, agent_session_web=False,
        swift_packages=False, release_build=bool(changed & release),
    )


_AREA_NAMES = ("macos", "web", "agent_session_web", "swift_packages", "release_build")
_AREA_OUTPUT_RE = re.compile(r"needs\.changes\.outputs\.([A-Za-z0-9_]+)")
# `changes` outputs the areas do not decide: the Linux guards route by path.
_SELF_ROUTED_OUTPUTS = frozenset({
    "linux_guard_tests", "linux_guard_test_groups", "linux_guard_history",
    "linux_guard_cli", "linux_guard_source",
})
# `changes` outputs derived from the macOS area (detect_linux_guard_changes.py
# sets ghosttykit_release from it; the suite and pool outputs serve macOS).
_MACOS_DERIVED_OUTPUTS = frozenset({
    "ghosttykit_release", "full_suite", "compile_admitted", "source_parent1",
    "macos_pr_runner", "macos_pr_xcode_app", "macos_pr_retry_runner",
})


# Scripts that name CI helpers as paths to classify them. Only their imports
# run a helper; following their path lists would reach the `changes` job, and
# so every area, from any helper they list.
_ROUTING_TABLES = frozenset({
    "scripts/ci/detect_ci_change_areas.py",
    "scripts/ci/detect_linux_guard_changes.py",
    # The cargo fast tier's input list (#49682 put the warm-target helpers in it).
    "scripts/ci/fast_tier_cargo_route.py",
    "scripts/ci/workflow_guard_groups.py",
})
# Python that names scripts only as the inputs and steps it judges, and runs none of them: it starts only
# gh, git, lane-gh and cmux-ci. Its imports and the modules it loads by file (a `NAME.py` string) still
# run them; any other string is prose. base_red_excuse.py's GUARD_WORKFLOWS says app-store-shelf-pr
# "installs every App Store shelf listing at the head (app-store-shelf-check.sh)", and the walk from
# every script that check runs (scripts/ci/cmux-tui-test-target.sh, the testbox mtimes helper) went on
# through base_red_excuse's 82 namers and failed open.
_RUNS_NO_SCRIPT_IT_NAMES = frozenset({"scripts/ci/base_red_excuse.py"})
# Python whose tuples, lists, sets and dicts of paths are the paths it routes, never ones it runs: it starts only
# git, and loads a module by file only from a lone string constant (cmux_next_route.py's GENERATED_OUTPUTS and
# ACTION_EXPORT_INPUTS), which still counts, as its imports do. Its native inputs list
# scripts/ci/owned_build_state.py, and focused_tests.py imports it, which carried owned_build_state.py on to
# ci-web.yml and made it a web change (cmux#81709, 2026-12-13).
_ROUTES_THE_PATHS_IT_LISTS = frozenset({"scripts/ci/cmux_next_route.py"})
# Files that list test paths without running them: the routing tables,
# cmux-next.yml's path router, the guard wiring test's manual-lane list, and
# base_red_excuse.py's guard-test input table with its test's fixtures (#30467).
_TEST_PATH_LISTS = _ROUTING_TABLES | frozenset({
    # The car guards' and affected tier's tables of tests per changed path: cmux-next-car-guards.yml and the
    # feat-cmux-next workflows run what they list, none of them in ci.yml's call tree. Followed as scripts, they
    # carried #74799's tests/test_cmux_next_fast_gates.py (which names feat-parity-check.sh) on to pr_router and
    # every test it imports, and made scripts/blacksmith-testbox-source-mtimes.py every area.
    "scripts/ci/affected-jobs.json",
    "scripts/ci/focused-tests-extra.json",
    "scripts/ci/base_red_excuse.py",
    "scripts/ci/cmux_next_route.py",
    "tests/test_base_red_excuse.py",
    "tests/test_ci_workflow_guards_are_wired.py",
})
# The execution registry runs its entries: ci-macos.yml's
# `run_python_test_lane.py --lane ...` step executes every test in the lanes it
# names (macos-shell, macos-cli-no-socket and their fish variants). Only these
# lanes run no Mac job; a new lane is run until it is added here.
_TEST_REGISTRY_PATH = "tests/test-execution.toml"
# The registry's area fragments, which replaced the single file (scripts/ci/test_execution_registry.py).
_TEST_REGISTRY_FRAGMENTS = "tests/test-execution.d"
_TEST_REGISTRY_FRAGMENT_RE = re.compile(r"tests/test-execution\.d/[^/]+\.toml")


def is_test_registry_path(path: str) -> bool:
    return path == _TEST_REGISTRY_PATH or _TEST_REGISTRY_FRAGMENT_RE.fullmatch(path) is not None


def _test_registry_text(root: Path) -> str:
    """The merged registry under `root` as one TOML text: the old single file while it is there,
    then each fragment by name (a fragment holds only [[test]] entries). Raises OSError with neither."""
    texts = []
    legacy = root / _TEST_REGISTRY_PATH
    if legacy.is_file():
        texts.append(legacy.read_text(encoding="utf-8"))
    fragments = root / _TEST_REGISTRY_FRAGMENTS
    if fragments.is_dir():
        texts += [path.read_text(encoding="utf-8")
                  for path in sorted(fragments.glob("*.toml"), key=lambda path: path.name)]
    if not texts:
        raise FileNotFoundError(f"{root / _TEST_REGISTRY_FRAGMENTS}: no test registry")
    body = "\n".join(text.rstrip("\n") + "\n" for text in texts)
    return body if legacy.is_file() else "version = 1\n\n" + body
_TEST_REGISTRY_INERT_LANES = frozenset({"linux-guard", "legacy", "manual"})
_COMMENT_RE = re.compile(r"(?m)(?:^[ \t]*#(?![{!]).*$|[ \t]+#(?![{!]).*$)")


@lru_cache(maxsize=64)
def _without_comments(text: str) -> str:
    """`text` without `#` comments, which name helpers without running them.

    A `#` must start the line or follow whitespace; `${{`, `#!` and a `#` inside
    a word stay. A string holding " #" loses its tail, which can only hide a
    name, so the walk then answers from the referrers it still finds.
    """
    return _COMMENT_RE.sub("", text)


@lru_cache(maxsize=32)
def _parsed_python(text: str) -> Optional[tuple[ast.AST, tuple[ast.AST, ...]]]:
    """A Python source's tree and its nodes in ast.walk() order, or None when it does not parse. The helper walk asks
    several questions of each referrer it reads (_python_names, _python_file_can_run, _python_imports_or_names_file):
    one parse and one walk serve them all. After cmux-infra#6733 the walk of scripts/ci/owned_build_state.py went past
    its old false hits and parsed about 5,200 times; outside a _helper_walk_scope (the cmux test) it ran 54 minutes
    (cmux#81709, 2026-12-13). Callers only read the tree."""
    try:
        tree = ast.parse(text)
    except (SyntaxError, ValueError):
        return None
    return tree, tuple(ast.walk(tree))


def _names(text: str, token: str) -> bool:
    return bool(re.search(rf"(?<![A-Za-z0-9_-]){re.escape(token)}(?![A-Za-z0-9_-])", _without_comments(text)))


# Localization catalogs: UI strings, never run (referrer_role answers "data").
_LOCALIZATION_SUFFIXES = (".xcstrings", ".strings", ".stringsdict")
# Minified vendored bundles (mermaid.min.js): third-party code, never a run of a repository script.
_MINIFIED_SUFFIXES = (".min.js", ".min.mjs", ".min.cjs")


def _names_script_file(text: str, token: str, suffixes: set[str], directories: Optional[set[str]] = None) -> bool:
    """Whether `text` names the script `token` is the stem of as a file: `token.py` (any of its `suffixes`) or a
    path ending in `/token`. A Swift source can run a script only by its file name or path; the bare stem there is
    a word (`sim` is a variable, a log key, "sim shut down"), the way an extensionless script's bare name already
    is (cmux#81709: about ten Swift files under Packages/ name `sim`, which made scripts/ci/owned_build_state.py,
    which reaches scripts/nightly-sim/sim.py, every area)."""
    if any(_names(text, f"{token}{suffix}") for suffix in suffixes):
        return True
    if ".py" in suffixes and re.search(rf"-m\s+(?:[A-Za-z0-9_]+\.)*{re.escape(token)}(?![A-Za-z0-9_-])", text):
        # `python3 -m scripts.ci.owned_build_state` runs it as a module.
        return True
    # A path to another file of that stem (Cargo.toml's `path = "tests/sim.rs"`, cmux#81709) is not this script; its
    # own suffixes matched above.
    # With the script's `directories` known, a path names it only through that directory or `./`
    # (receipt-inputs/static-checks.txt names cmux-tui/crates/acpmux/tests/sim, which is not scripts/nightly-sim/sim).
    directory = (
        rf"(?:(?<![A-Za-z0-9_-])\.|(?<![A-Za-z0-9_.-])(?:{'|'.join(re.escape(d) for d in sorted(directories))}))"
        if directories and "" not in directories else ""
    )
    return bool(re.search(rf"{directory}/{re.escape(token)}(?![A-Za-z0-9_-])(?!\.[A-Za-z0-9])", text))


# Files no interpreter runs: a table or a list some program reads. Such a file can hand a script to its reader only as a
# path the reader resolves, never by a bare file name in its prose.
_DATA_FORMAT_SUFFIXES = (".json", ".jsonc", ".toml", ".yml", ".yaml", ".txt", ".csv", ".tsv")


def _names_script_path(text: str, token: str, suffixes: set[str], directories: Optional[set[str]] = None) -> bool:
    """Whether `text` names the script `token` is the stem of by a path through its directory or `./`
    (`scripts/cmux-next/hot-verify.py`, `./hot-verify.py`), the only way a data file hands a script to the program that
    reads it. A bare `hot-verify.py` in a table's prose runs nothing: cmux-tui's ui_goto/routes.json says "hot-verify.py
    look opens it", which made scripts/ci/owned_build_state.py every area (cmux#81709, 2026-12-13). With no directory
    known (a script at the root), any naming counts (fails open)."""
    if not directories or "" in directories:
        return True
    directory = rf"(?:(?<![A-Za-z0-9_-])\.|(?<![A-Za-z0-9_.-])(?:{'|'.join(re.escape(d) for d in sorted(directories))}))"
    ends = "|".join(re.escape(suffix) for suffix in sorted(suffixes))
    return bool(re.search(rf"{directory}/{re.escape(token)}(?:{ends})?(?![A-Za-z0-9_-])(?!\.[A-Za-z0-9])", text))


def _without_dotted_uses(text: str, token: str) -> str:
    """`text` without `token.member` where the member is no script extension: a dotted name (a log key, a
    member access) in a Swift, Rust or JavaScript source, not the script `token` is the stem of. The script
    itself stays named as `token.py`, `dir/token` or a bare `token`. AppLogTests.swift's "sim.stream state=1"
    log line named scripts/nightly-sim/sim.py, which made scripts/ci/owned_build_state.py every area; so did a URL
    host, ConversationBackgroundTests.swift's "http://sim/media/1.png", which the first sub drops; and a quoted key
    prefix, SimulatorKitRuntime.swift's "sim:\\(udid)" device id, which the second drops (a script is never run as
    `"token:..."`)."""
    extensions = "|".join(re.escape(suffix.lstrip(".")) for suffix in _WALKABLE_SCRIPT_SUFFIXES)
    text = re.sub(rf"(?<=://){re.escape(token)}(?=[/:?#\"'\s]|$)", "", text)
    text = re.sub(rf"(?<=[\"'`]){re.escape(token)}:(?=[^\s/])", "", text)
    return re.sub(rf"(?<![A-Za-z0-9_/.-]){re.escape(token)}\.(?!(?:{extensions})\b)[A-Za-z_]\w*", "", text)


def _is_assertion(node: ast.AST) -> bool:
    if isinstance(node, ast.Assert):
        return True
    if not isinstance(node, ast.Call):
        return False
    func = node.func
    name = func.attr if isinstance(func, ast.Attribute) else func.id if isinstance(func, ast.Name) else ""
    return name.startswith("assert") or name == "subTest"


def _assertion_only_strings(tree: ast.AST) -> set[int]:
    """The ids of string constants a test only checks: inside an `assert` or an
    assert*() call, or in a `for` loop's literal whose variable the loop body
    uses only in those (tests/test_cmux_next_checks_workflow.py asserts that
    ci.yml lists tests/test_web_bundle_key_inputs.sh; it runs nothing)."""
    checked: set[int] = set()

    def strings_under(node: ast.AST) -> None:
        for child in ast.walk(node):
            if isinstance(child, ast.Constant) and isinstance(child.value, str):
                checked.add(id(child))

    for node in ast.walk(tree):
        if _is_assertion(node):
            strings_under(node)
        elif (isinstance(node, ast.For) and isinstance(node.target, ast.Name)
              and isinstance(node.iter, (ast.Tuple, ast.List, ast.Set))):
            variable = node.target.id
            inside_checks: set[int] = set()
            for statement in node.body:
                for child in ast.walk(statement):
                    if _is_assertion(child):
                        inside_checks.update(id(n) for n in ast.walk(child))
            uses = [child for statement in node.body for child in ast.walk(statement)
                    if isinstance(child, ast.Name) and child.id == variable]
            if uses and all(id(use) in inside_checks for use in uses):
                strings_under(node.iter)
    return checked


# A name followed by a data file's suffix names that file, not the script: compile_preflight.py reads
# "scripts/ci/pr_router.json", which is no run of pr_router.py. The walk took it for one, reached
# cmux-next-compile-preflight.yml's web job and made scripts/ci/owned_build_state.py every area.
_OTHER_FILE_SUFFIX_LOOKAHEAD = r"(?!\.(?:json|jsonl|toml|ya?ml|md|txt|lock|csv|reads)(?![A-Za-z0-9_-]))"


def _reaches_directory(referrer: str, text: str, script: str) -> bool:
    """Whether `referrer` sits in `script`'s directory or names that directory (a sys.path entry, a path)."""
    directory = Path(script).parent
    if str(directory) in ("", ".") or Path(referrer).parent == directory:
        return True
    return bool(re.search(rf"(?<![A-Za-z0-9_.-]){re.escape(directory.name)}(?![A-Za-z0-9_-])", text))


@lru_cache(maxsize=256)
def _same_stem_files(root: Path, stem: str) -> tuple[str, ...]:
    """Files named `stem` or `stem.<any suffix>`: what a bare stem may resolve to (a Python module, a TypeScript
    `./probe` import of webviews/src/swipeNavigation/probe.ts, a shell `./sim`)."""
    try:
        out = subprocess.run(
            ["git", "-C", str(root), "ls-files", "--cached", "--others", "--exclude-standard", "--",
             f":(glob)**/{stem}", f":(glob)**/{stem}.*"],
            capture_output=True, text=True, timeout=30, check=True, env=_git_env(),
        ).stdout
    except (OSError, subprocess.SubprocessError):
        return ()
    return tuple(line for line in out.splitlines() if line)


def _file_name_is_shared(root: Path, scripts: Optional[set[str]]) -> bool:
    """Whether another tracked file has the file name of one of `scripts` (scripts/cmux-next/classic-migrate/main.ts
    and cloud-ts/apps/cli/src/main.ts), so a bare file name does not pick the script out."""
    return any(
        Path(other).name == Path(script).name and other != script
        for script in scripts or () for other in _same_stem_files(root, Path(script).stem)
    )


def _python_imports_or_names_file(text: str, token: str, suffixes: set[str], directories: set[str]) -> bool:
    """Whether Python source imports `token` (`import token`, `from token import`, `from pkg.token import`,
    `import_module("token")`) or names the script as a file or path (_names_script_file). A string holding the bare
    word is no run of a script that has an extension: cmux-tui/scripts/test_check_resource_api_boundary.py names a
    `sim` feature (cmux#81709). Unparsable source is True, so the walk keeps failing open."""
    parsed = _parsed_python(text)
    if parsed is None:
        return True
    tree, nodes = parsed
    for node in nodes:
        if isinstance(node, ast.Import) and any(alias.name.split(".")[-1] == token or alias.name.split(".")[0] == token
                                                for alias in node.names):
            return True
        if isinstance(node, ast.ImportFrom) and (
                (node.module and token in node.module.split("."))
                or any(alias.name == token for alias in node.names)):
            return True
        if (isinstance(node, ast.Call) and node.args and isinstance(node.args[0], ast.Constant)
                and isinstance(node.args[0].value, str) and node.args[0].value.split(".")[-1] == token
                and ((isinstance(node.func, ast.Attribute) and node.func.attr in ("import_module", "run_module"))
                     or (isinstance(node.func, ast.Name) and node.func.id in ("__import__", "import_module", "run_module")))):
            return True
    return _names_script_file(_without_comments(text), token, suffixes, directories or None)


def _sys_path_only_outside_the_repository(text: str) -> bool:
    """Whether every `sys.path.insert`/`sys.path.append` in Python source adds an absolute path or a `~` path given
    as a literal (a directory outside the checkout), and there is at least one. Anything else (no change, a computed
    path, an unparsable file) is False, so the walk keeps failing open."""
    parsed = _parsed_python(text)
    if parsed is None:
        return False
    tree, nodes = parsed
    added: list[ast.expr] = []
    for node in nodes:
        if (isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute)
                and node.func.attr in ("insert", "append", "extend")
                and isinstance(node.func.value, ast.Attribute) and node.func.value.attr == "path"
                and isinstance(node.func.value.value, ast.Name) and node.func.value.value.id == "sys"):
            if node.func.attr == "extend" or not node.args:
                return False
            added.append(node.args[-1])
    return bool(added) and all(
        isinstance(arg, ast.Constant) and isinstance(arg.value, str) and arg.value.startswith(("/", "~"))
        for arg in added
    )


def _reaches_script(root: Path, referrer: str, text: str, scripts: Optional[set[str]]) -> bool:
    """False when `referrer` names a script's stem but reaches another file of the same name instead: it sits in that
    file's directory or names it, and reaches none of `scripts` that way. cmux-next-ios/verify/agentqa/aq.py's
    `from sim import Sim` (with verify/e2e on sys.path) and verify/alignment/run.sh's `verify/e2e/{sim.py,...}` are
    cmux-next-ios/verify/e2e/sim.py, not scripts/nightly-sim/sim.py (cmux#81709). With no other file of that name
    the answer stays True, so the walk keeps failing open."""
    if not scripts:
        return True
    if any(_reaches_directory(referrer, text, script) for script in scripts):
        return True
    if referrer.endswith(".py") and _sys_path_only_outside_the_repository(text):
        # cmux-next-ios/verify/imsg-replies/threads/run1.py: `sys.path.insert(0,'/tmp/imsg-parity/tools'); from sim
        # import *` imports a copy outside the checkout, never scripts/nightly-sim/sim.py (cmux#81709).
        return False
    others = [
        other for script in scripts for other in _same_stem_files(root, Path(script).stem)
        if other not in scripts and Path(other).parent not in {Path(s).parent for s in scripts}
    ]
    if not others:
        return True
    if any(_reaches_directory(referrer, text, other) for other in others):
        return False
    if referrer.endswith(".py"):
        # A sibling module it imports first may put the other file's directory on sys.path: verify/termqa/q11.py
        # runs `import tq` (which adds verify/e2e) before `from sim import Sim` (cmux#81709). One level, read as data.
        for sibling in _imported_siblings(root, referrer, text):
            try:
                sibling_text = (root / sibling).read_text(encoding="utf-8", errors="replace")
            except OSError:
                continue
            if (not any(_reaches_directory(sibling, sibling_text, script) for script in scripts)
                    and any(_reaches_directory(sibling, sibling_text, other) for other in others)):
                return False
    return True


def _imported_siblings(root: Path, referrer: str, text: str) -> list[str]:
    """The modules in `referrer`'s own directory that it imports by a bare name."""
    parsed = _parsed_python(text)
    if parsed is None:
        return []
    tree, nodes = parsed
    names: list[str] = []
    for node in nodes:
        if isinstance(node, ast.Import):
            names.extend(alias.name for alias in node.names if "." not in alias.name)
        elif isinstance(node, ast.ImportFrom) and node.module and not node.level and "." not in node.module:
            names.append(node.module)
    directory = Path(referrer).parent
    return [str(directory / f"{name}.py") for name in dict.fromkeys(names)
            if (root / directory / f"{name}.py").is_file() and str(directory / f"{name}.py") != referrer]


def _python_names(text: str, token: str, *, imports_only: bool = False, modules_only: bool = False,
                  runs_only: bool = False, listed_are_data: bool = False) -> Optional[bool]:
    """Whether Python source imports `token` or names it in a string that is not
    a docstring (a path it runs), or None when it does not parse. A routing
    table's strings are paths it classifies, so there only imports count.
    `modules_only`: only an import or a string naming `token.py` (a module it
    loads by file) counts (_RUNS_NO_SCRIPT_IT_NAMES). `runs_only`: a string the
    file only asserts on (_assertion_only_strings) is a path it checks, not runs. `listed_are_data`: a string
    in a tuple, list, set or dict literal is a path it routes (_ROUTES_THE_PATHS_IT_LISTS)."""
    parsed = _parsed_python(text)
    if parsed is None:
        return None
    tree, nodes = parsed
    docstrings = _assertion_only_strings(tree) if runs_only else set()
    if listed_are_data:
        for node in nodes:
            if isinstance(node, (ast.Tuple, ast.List, ast.Set)):
                docstrings.update(id(element) for element in node.elts if isinstance(element, ast.Constant))
            elif isinstance(node, ast.Dict):
                docstrings.update(id(item) for item in (*node.keys, *node.values) if isinstance(item, ast.Constant))
    for node in nodes:
        if isinstance(node, (ast.Module, ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef)):
            body = getattr(node, "body", [])
            if body and isinstance(body[0], ast.Expr) and isinstance(body[0].value, ast.Constant):
                docstrings.add(id(body[0].value))
    whole_name = re.compile(
        rf"(?<![A-Za-z0-9_-]){re.escape(token)}\.py(?![A-Za-z0-9_-])" if modules_only
        else rf"(?<![A-Za-z0-9_-]){re.escape(token)}(?![A-Za-z0-9_-]){_OTHER_FILE_SUFFIX_LOOKAHEAD}"
    )
    for node in nodes:
        if isinstance(node, ast.Import) and any(alias.name.split(".")[-1] == token for alias in node.names):
            return True
        # `from scripts.ci import helper` and `from . import helper` import helper too.
        if isinstance(node, ast.ImportFrom) and (
            (node.module or "").split(".")[-1] == token or any(alias.name == token for alias in node.names)
        ):
            return True
        if (not imports_only and isinstance(node, ast.Constant) and isinstance(node.value, str)
                and id(node) not in docstrings and whole_name.search(node.value)):
            return True
    return False


# Modules and calls through which Python starts another program.
_PROCESS_MODULES = frozenset({"subprocess", "pty", "pexpect", "sh", "plumbum", "multiprocessing", "asyncio", "concurrent"})
_PROCESS_CALLS = re.compile(r"^(?:system|popen|posix_spawnp?|exec[lv]p?e?|spawn[lv]p?e?|startfile|fork|forkpty)$")
# Modules and calls through which Python loads or runs a source by its file.
_LOADER_MODULES = frozenset({"importlib", "runpy", "imp", "zipimport"})
_LOADER_CALLS = frozenset({"run_path", "run_module", "spec_from_file_location", "SourceFileLoader", "import_module"})
# Builtins that run source text, called by their bare name (`re.compile` is no such call).
_LOADER_BUILTINS = frozenset({"exec", "eval", "compile", "__import__"})


@lru_cache(maxsize=1024)
def _python_file_can_run(text: str) -> tuple[bool, bool]:
    """_python_can_run() of a source, or (True, True) when it does not parse (fails open)."""
    parsed = _parsed_python(text)
    return (True, True) if parsed is None else _python_can_run(parsed[0])


def _python_can_run(tree: ast.AST) -> tuple[bool, bool]:
    """Whether the parsed Python can start a process, and whether it can load a source by file. A file that can do
    neither runs no path it names. Anything it calls by a name this cannot follow (a helper module's own run())
    counts as a process start through that module's import: an import of any module outside the standard set
    below means it may (fails open)."""
    starts = loads = False
    for node in ast.walk(tree):
        if isinstance(node, (ast.Import, ast.ImportFrom)):
            modules = ([alias.name for alias in node.names] if isinstance(node, ast.Import)
                       else [node.module or ""])
            for module in modules:
                top = module.split(".")[0]
                if node.__class__ is ast.ImportFrom and node.level:
                    starts = True  # a sibling module may start one
                elif top in _PROCESS_MODULES:
                    starts = True
                elif top in _LOADER_MODULES:
                    loads = True
                elif top not in _INERT_STDLIB_MODULES:
                    starts = True  # a repository or third-party module may start one
        elif isinstance(node, ast.Call):
            func = node.func
            name = func.attr if isinstance(func, ast.Attribute) else func.id if isinstance(func, ast.Name) else ""
            if _PROCESS_CALLS.match(name) and isinstance(func, ast.Attribute):
                starts = True
            if name in _LOADER_CALLS or (isinstance(func, ast.Name) and name in _LOADER_BUILTINS):
                loads = True
    return starts, loads


# Standard library modules that start no process and load no source by file.
_INERT_STDLIB_MODULES = frozenset({
    "__future__", "abc", "argparse", "array", "ast", "base64", "binascii", "bisect", "calendar", "collections",
    "contextlib", "copy", "csv", "dataclasses", "datetime", "decimal", "difflib", "enum", "errno", "fnmatch",
    "fractions", "functools", "glob", "hashlib", "heapq", "hmac", "html", "io", "itertools", "json", "keyword",
    "locale", "logging", "math", "numbers", "operator", "os", "pathlib", "pprint", "random", "re", "shlex",
    "shutil", "stat", "statistics", "string", "struct", "sys", "tempfile", "textwrap", "time", "tomllib", "types",
    "typing", "unicodedata", "uuid", "warnings", "zlib",
})


def _python_runner_names(root: Path, runner: str, test: str) -> Optional[bool]:
    """Whether the Python file `runner` names `test` outside comments and
    docstrings, or None when it cannot be read or parsed (fail open)."""
    try:
        text = (root / runner).read_text(encoding="utf-8", errors="replace")
    except OSError:
        return None
    return _python_names(text, test, runs_only=True)


def _may_run(root: Path, namer: str, target: str) -> bool:
    """Whether `namer` may run `target`: not documentation or data, and not a file that cites it only in a
    comment or docstring (this detector cites scripts/run_ci_linux_split_tests.sh in a comment)."""
    if referrer_role(namer) in ("documentation", "data") or _cites_only_in_comments(root, namer, target):
        return False
    return not (namer.endswith(".py") and _python_runner_names(root, namer, target) is False)


def _cites_only_in_comments(root: Path, runner: str, test: str) -> bool:
    """Whether `runner`, a `#`- or `//`-comment file, names `test` only in comments, so it does not run it
    (ci-macos.yml cites tests/test_ci_fork_runner_routing.py, web/tests/vm-image-cmux-vm-auto-roll.test.ts
    cites tests/test_ci_ephemeral_pool_readers.py). Unreadable or another kind of file: False (fails open)."""
    if runner.endswith(_HASH_COMMENT_SUFFIXES):
        return _shell_runner_names(root, runner, test) is False
    if not runner.endswith(_SLASH_COMMENT_SUFFIXES):
        return False
    try:
        text = (root / runner).read_text(encoding="utf-8", errors="replace")
    except OSError:
        return False
    return not _names(_without_slash_comments(text), test)


def _shell_runner_names(root: Path, runner: str, test: str) -> Optional[bool]:
    """Whether the shell script `runner` names `test` outside comments, or None
    when it cannot be read (fail open)."""
    try:
        text = (root / runner).read_text(encoding="utf-8", errors="replace")
    except OSError:
        return None
    return _names(text, test)


def _nothing_imports_test(
    root: Path, test: str, references: Optional[tuple[frozenset[str], frozenset[str]]] = None
) -> bool:
    """True when no tracked file but the test, its inert registry entry, the
    test path lists and documentation names its module, outside a Python file
    that names it only as a string (a path) rather than importing it."""
    # A test the registry declares in a lane no job runs (manual, say) counts, and so does one with no
    # entry: no lane runs it, and the callers have found no workflow that names it. #78543's
    # tests/test_base_red_excuse_deterministic_guard.py and #80764's
    # tests/test_nightly_rc_no_cancel_and_zero_network_early_gates.py, both unregistered, made every
    # helper they reach every area. A test with an entry in a lane that runs still fails open.
    # The registry itself is no test with an entry of its own: under tests/, it is judged as a runner of what it
    # lists, so a non-inert lane there (macos-shell) still fails open.
    if is_test_registry_path(test) or not _registry_lane_is_inert(root, test, no_entry=True):
        return False
    stem = Path(test).stem
    namers = _files_naming(root, stem)
    if namers is None:
        return False
    for namer in namers:
        if namer == test or namer in _TEST_PATH_LISTS or referrer_role(namer) in ("documentation", "data"):
            continue
        if is_test_registry_path(namer) and _registry_lane_is_inert(root, test):
            continue
        # A Linux guard test that imports it reaches no Mac job either: tests/test_nightly_trusted_routing.py
        # imports tests/test_ci_fork_runner_routing.py, a manual-lane test, which made every helper the
        # latter names (scripts/blacksmith-testbox-source-mtimes.py, through one_linux_label) every area.
        if namer.startswith("tests/") and is_guard_only_test(namer, references):
            continue
        if namer.endswith(".py"):
            try:
                text = (root / namer).read_text(encoding="utf-8", errors="replace")
            except OSError:
                return False
            if _python_names(text, stem, imports_only=True) is False:
                continue
        # A shell script that names the test only in a comment (scripts/ci/
        # feat-parity-check.sh: "Detector: tests/test_feat_parity_land_gates_
        # base_tip.py") does not run it, as in the runner filter above.
        # Nor does any `#`- or `//`-comment file (a workflow, ci/steps.toml, a web test) that cites it only
        # in a comment.
        elif _cites_only_in_comments(root, namer, test):
            continue
        # Nor does a script under scripts/ that nothing in the tree runs: a runner people start by hand
        # (#79936's scripts/run_ci_linux_split_tests.sh lists tests/test_cargo_locks.py), as in the
        # runner walk.
        elif namer.startswith("scripts/") and namer.endswith((".sh", ".bash", ".zsh")):
            hand_runners = _files_naming(root, Path(namer).stem)
            if hand_runners is not None and not [
                other for other in hand_runners
                if other != namer and _may_run(root, other, namer)
            ]:
                continue
        return False
    return True


def _jobs_naming(jobs: dict[str, str], token: str) -> frozenset[str]:
    return frozenset(name for name, block in jobs.items() if _names(block, token))


def _routed_job_areas(workflow: str, text: str, token: str) -> Optional[ChangeAreas]:
    """The areas that decide whether the routed jobs naming `token` run, or None
    for every area.

    A ci-macos.yml job runs behind the macOS area, with Release only for its
    own jobs, as macos_workflow_change_areas() reads an edit. A
    ci-web.yml job runs behind web. Any other plainly Linux job runs behind the
    areas its `if:` reads, which may be none: the static stage and the guards
    route themselves. The routing and status jobs, other Mac jobs, and a name
    outside any job answer None.
    """
    # A leading newline lets a file that starts at `jobs:` split too.
    parts = split_workflow_jobs("\n" + text)
    if parts is None:
        return None
    preamble, jobs = parts
    naming = _jobs_naming(jobs, token)
    if _names(preamble, token):
        return None
    if not naming:
        return NO_AREAS
    if workflow == MACOS_WORKFLOW_PATH:
        if "swift-package-tests" in naming:
            # That lane is chosen by package path, which a helper is not.
            return None
        return ChangeAreas(
            macos=True, web=False, agent_session_web=False, swift_packages=False,
            release_build=bool(naming & _release_jobs(jobs)),
        )
    if workflow == WEB_WORKFLOW_PATH:
        return _CALLED_WORKFLOW_AREAS[workflow]
    selected = NO_AREAS
    for name in naming:
        block = jobs[name]
        if (workflow == CI_WORKFLOW_PATH and name in _ROUTING_JOBS) or not job_is_plainly_linux(block):
            return None
        # Gated only by `changes` outputs this can read, anywhere in the job
        # (its condition, folded or not, and its steps'): a job that waits
        # on another job may be skipped by more than it says, so it runs
        # every area.
        needs = re.search(r"(?m)^    needs:[ \t]*(.*)$", block)
        needed = set(re.findall(r"[A-Za-z0-9_-]+", needs.group(1))) if needs else set()
        if needs and not needed:
            needed = set(re.findall(r"(?m)^      - ([A-Za-z0-9_-]+)[ \t]*$", block))
        if needed - {"changes", "static-preflight"}:
            return None
        read = set(_AREA_OUTPUT_RE.findall(block))
        areas = {output for output in read if output in _AREA_NAMES}
        for output in read - areas - _SELF_ROUTED_OUTPUTS:
            if output not in _MACOS_DERIVED_OUTPUTS:
                return None
            areas.add("macos")
        selected = selected | ChangeAreas(**{area: area in areas for area in _AREA_NAMES})
    return selected


def ci_helper_areas(
    path: str,
    root: Path,
    test_references: Optional[tuple[frozenset[str], frozenset[str]]],
    base_root: Optional[Path] = None,
    why: Optional[list[str]] = None,
) -> Optional[ChangeAreas]:
    """_ci_helper_areas() inside a _helper_walk_scope: a caller outside classify_files() (cmux's
    tests/test_ci_change_areas.py) gets the same naming cache and deadline, where with neither one helper's walk
    ran 54 minutes and its job timed out (cmux#81709, 2026-12-13). Inside classify_files() the scope is the
    classification's own."""
    with _helper_walk_scope():
        return _ci_helper_areas(path, root, test_references, base_root, why)


def _ci_helper_areas(
    path: str,
    root: Path,
    test_references: Optional[tuple[frozenset[str], frozenset[str]]],
    base_root: Optional[Path] = None,
    why: Optional[list[str]] = None,
) -> Optional[ChangeAreas]:
    """The areas whose routed jobs could execute this scripts/ci helper, or None
    for every area.

    Walks back from the helper through every tracked file that runs it: a
    script or composite action is followed in turn; a workflow outside ci.yml's
    call tree, a Linux-only guard test and documentation are dead ends.
    Comments, Python docstrings and the routing tables' path lists do not
    count as running it. A routed workflow that names the helper (or a script
    or action that runs it) selects only the areas gating the jobs that name
    it, per _routed_job_areas(). A helper no routed job reaches selects none.
    Anything the walk cannot place (app sources, a test that runs on a Mac, a
    read failure, a helper nothing names) answers None, as before, and appends
    the reason to `why`.
    """
    def every_area(reason: str) -> None:
        if why is not None:
            why.append(reason)
        return None

    if not (root / path).is_file():
        return every_area(f"{path} is not in the tree")
    routed = routed_workflows(root)
    base_routed = routed_workflows(base_root) if base_root is not None else frozenset()
    if routed is None or base_routed is None:
        return every_area("ci.yml is unreadable")
    routed |= base_routed
    selected = NO_AREAS
    visited_tokens: set[str] = set()
    visited_files = {path}
    tokens = [Path(path).stem]
    # The extensions of the scripts each token is the stem of: a Swift source names such a script only as a file
    # (_names_script_file).
    script_suffixes: dict[str, set[str]] = {}
    if Path(path).suffix:
        script_suffixes.setdefault(Path(path).stem, set()).add(Path(path).suffix)
    # The files each token is the stem of: Python imports a bare stem from the importer's directory or a directory it
    # puts on sys.path, a shell script by a path (_reaches_script).
    script_paths: dict[str, set[str]] = {}
    if Path(path).suffix:
        script_paths.setdefault(Path(path).stem, set()).add(path)
    # Stems of tests/ helper modules (tests/real_git.py): Python imports them by
    # stem, anything else runs them by file name, so a Rust test's own
    # `fn real_git()` does not reach tests/real_git.py.
    module_tokens: set[str] = set()
    referenced = False
    while tokens:
        token = tokens.pop()
        if token in visited_tokens:
            continue
        visited_tokens.add(token)
        if _helper_walk_out_of_time():
            return every_area(f"the helper walk passed its {_helper_walk_budget_s():g} s budget ({HELPER_WALK_BUDGET_ENV})")
        # The tokens still waiting are searched with this one: one tree read, not one each.
        _prefetch_naming(root, [token, *tokens])
        referrers = _files_naming(root, token)
        if referrers is None:
            return every_area(f"could not search for {token}")
        for referrer in referrers:
            if referrer.startswith(".github/workflows/") and referrer in routed:
                # One workflow can name several tokens of the same chain.
                try:
                    text = (root / referrer).read_text(encoding="utf-8")
                except OSError:
                    return every_area(f"could not read {referrer}")
                if token in script_suffixes and not _names_script_file(
                        text, token, script_suffixes[token], {Path(p).parent.name for p in script_paths.get(token, ())}):
                    # A workflow runs a script with an extension by its file name, its path or `-m`; the bare stem is a
                    # word there: ci-infra-overlay.yml's `main` branch named scripts/cmux-next/classic-migrate/main.ts,
                    # which made scripts/ci/owned_build_state.py every area (cmux#81709, 2026-12-13).
                    continue
                areas = _routed_job_areas(referrer, text, token)
                if areas is None:
                    return every_area(f"{referrer} runs {token} in a routing, status or Mac job, or its header")
                selected = selected | areas
                referenced = True
                continue
            if token in module_tokens and not referrer.endswith(".py"):
                try:
                    text = (root / referrer).read_text(encoding="utf-8", errors="replace")
                except OSError:
                    return every_area(f"could not read {referrer}")
                if not _names(text, f"{token}.py"):
                    continue
            if referrer in visited_files:
                continue
            visited_files.add(referrer)
            referenced = True
            role = referrer_role(referrer)
            if role in ("workflow", "documentation", "data"):
                continue
            if is_test_registry_path(referrer) and _registry_names(root, referrer, token) is False:
                # Named only in an entry's `reason`: the lane runner runs paths, not prose.
                continue
            if role in ("script", "action") or referrer.startswith(".github/actions/"):
                try:
                    text = (root / referrer).read_text(encoding="utf-8", errors="replace")
                except OSError:
                    return every_area(f"could not read {referrer}")
                # A tracked Python file runs a path it names only when it can run something: start a process or load
                # a source by file. One that can do neither names paths as data, and only its imports run anything
                # (scripts/ci/select_package_tests.py's GLOBAL_INPUTS lists scripts/ci/owned_spm_scratch.py as an input
                # it fingerprints; ci.yml's routing job runs it, which made scripts/ci/owned_build_state.py every area,
                # cmux#81709, 2026-12-13).
                starts, loads = _python_file_can_run(text) if referrer.endswith(".py") else (True, True)
                named = (
                    _python_names(text, token, imports_only=referrer in _ROUTING_TABLES or not (starts or loads),
                                  modules_only=referrer in _RUNS_NO_SCRIPT_IT_NAMES or not starts,
                                  listed_are_data=referrer in _ROUTES_THE_PATHS_IT_LISTS)
                    if referrer.endswith(".py") else None
                )
                if named is False or (named is None and not _names(text, token)):
                    continue
                if (referrer.endswith(".py") and token in script_suffixes
                        and not _python_imports_or_names_file(text, token, script_suffixes[token],
                                                              {Path(p).parent.name for p in script_paths.get(token, ())})):
                    continue
                if referrer.endswith(".py") and not _reaches_script(root, referrer, text, script_paths.get(token)):
                    continue
            elif not referrer.startswith("tests/") and referrer.endswith(_HASH_COMMENT_SUFFIXES):
                try:
                    text = (root / referrer).read_text(encoding="utf-8", errors="replace")
                except OSError:
                    return every_area(f"could not read {referrer}")
                if not _names(text, token):
                    continue
                # A shell script runs a script with an extension by its file name or a path; the bare stem there is a
                # variable or a flag value (cmux-next-ios/scripts/switch.sh: `sim=""`, `"$sim"`; cmux#81709).
                if (referrer.endswith((".sh", ".bash", ".zsh")) and token in script_suffixes
                        and not _names_script_file(_without_comments(text), token, script_suffixes[token],
                                             {Path(p).parent.name for p in script_paths.get(token, ())})):
                    continue
            elif referrer.endswith(".py"):
                # Any other Python source names a script only by importing it or in a string (a path it runs): a
                # variable is no use of it. cmux-next-ios/scripts/handoff_receipt.py's `sim = m.get("simulator")`
                # made scripts/ci/owned_build_state.py every area (cmux#81709, 2026-12-13).
                try:
                    text = (root / referrer).read_text(encoding="utf-8", errors="replace")
                except OSError:
                    return every_area(f"could not read {referrer}")
                named = _python_names(text, token)
                if named is False or (named is None and not _names(text, token)):
                    continue
                if (token in script_suffixes
                        and not _python_imports_or_names_file(text, token, script_suffixes[token],
                                                              {Path(p).parent.name for p in script_paths.get(token, ())})):
                    continue
                if not _reaches_script(root, referrer, text, script_paths.get(token)):
                    continue
            elif referrer.endswith(_SLASH_COMMENT_SUFFIXES):
                try:
                    text = (root / referrer).read_text(encoding="utf-8", errors="replace")
                except OSError:
                    return every_area(f"could not read {referrer}")
                code = _without_dotted_uses(_without_slash_comments(text), token)
                if not _names(code, token):
                    continue
                # Swift, TypeScript, JavaScript, Rust and Go run a script with an extension only by its file name or a
                # path; a bare stem there is an identifier (export-mirror-vectors.ts and the Swift sources name `sim`).
                if (token in script_suffixes
                        and not _names_script_file(code, token, script_suffixes[token],
                                             {Path(p).parent.name for p in script_paths.get(token, ())})):
                    continue
            if token in script_suffixes and not referrer.endswith(".py"):
                # Outside Python (which imports by stem, read above), a script that has an extension runs only by its
                # file name, a path or `-m pkg.stem`: the bare stem is a word. cmux#81709 met `sim` as a variable or a word
                # in Swift, TypeScript, minified JavaScript, shell, TOML and JSON before sim.py was ever named.
                try:
                    text = (root / referrer).read_text(encoding="utf-8", errors="replace")
                except OSError:
                    return every_area(f"could not read {referrer}")
                # Only `#`-comment sources drop comments here; elsewhere a `#` may sit inside a string that names it.
                if referrer.endswith(_HASH_COMMENT_SUFFIXES):
                    text = _without_comments(text)
                if not _names_script_file(text, token, script_suffixes[token],
                                             {Path(p).parent.name for p in script_paths.get(token, ())}):
                    continue
                if ((referrer.endswith(_DATA_FORMAT_SUFFIXES) or _file_name_is_shared(root, script_paths.get(token)))
                        and not _names_script_path(text, token, script_suffixes[token],
                                                   {Path(p).parent.name for p in script_paths.get(token, ())})):
                    # A bare file name another tracked file also has (main.ts: cloud-ts/apps/*/src/main.ts) does not
                    # pick out this script: Native/DiffSidecar/src/server/file_contents_tests.rs names `main.ts` as
                    # test data, and scripts/cmux-next/classic-migrate/main.ts made scripts/ci/owned_build_state.py
                    # every area (cmux#81709, 2026-12-13). Only a path through its directory or `./` names it.
                    continue
                if not _reaches_script(root, referrer, text, script_paths.get(token)):
                    continue
            tui_areas = cmux_tui_source_areas(referrer) if role is None else None
            if tui_areas is not None:
                # A cmux-tui Rust source runs only where a change to it is tested: its own workflow (outside
                # ci.yml's call tree) and the areas _classify_paths() gives the file itself. live_auto/tests.rs
                # names scripts/cmux-next/live_apply.py in a classify test's strings, and that made
                # live_apply.py, and every helper it reaches, every area (cmux#81253, 2026-12-12).
                selected = selected | tui_areas
                continue
            if role == "action":
                # An action runs in whatever job uses it; its directory is
                # the token those jobs name.
                tokens.append(str(Path(referrer).parent))
                continue
            if role == "test":
                if is_guard_only_test(referrer, test_references):
                    continue
                if (referrer.endswith(".py") and "/" not in referrer[len("tests/"):]
                        and not Path(referrer).name.startswith("test_")
                        and is_unrouted_test(referrer, test_references)):
                    # A helper module tests import (tests/runs_on_labels.py,
                    # tests/workflow_jobs.py) runs wherever those tests run:
                    # walk on through its importers, as for a script.
                    tokens.append(Path(referrer).stem)
                    module_tokens.add(Path(referrer).stem)
                    continue
                if is_unrouted_test(referrer, test_references):
                    _prefetch_naming(root, [referrer, *tokens])
                    runners = _files_naming(root, referrer)
                    if runners is None:
                        return every_area(f"could not search for {referrer}")
                    # The test itself, documentation and a Python test that
                    # names it only in a comment or docstring do not run it
                    # (docs/ci/cmux-next-tiers.md and a route test naming its
                    # own path as a routing input made these fail open).
                    runners = [
                        runner for runner in runners
                        if runner != referrer
                        and runner not in _TEST_PATH_LISTS
                        # Nor does a data file or a table under docs/ that lists it
                        # (.github/runners.json, docs/benches/relevance-map.toml).
                        and referrer_role(runner) not in ("documentation", "data")
                        and not (is_test_registry_path(runner) and _registry_lane_is_inert(root, referrer))
                        # So does a script under scripts/ (scripts/cmux-next/tests/
                        # test_build_names.py names tests/test_script_module_loads.py
                        # in a comment; #44759 made that fail open for every helper
                        # that test reaches).
                        and not (runner.startswith(("tests/", "scripts/")) and runner.endswith(".py")
                                 and _python_runner_names(root, runner, referrer) is False)
                        # A shell script that cites the test only in a comment
                        # (scripts/ci/github-egress-run.sh, whose header names
                        # tests/test_cmux_next_checks_workflow.py) does not run it.
                        # Nor does any `#`- or `//`-comment file that cites it only in a comment
                        # (ci-macos.yml and merge-freeze.yml cite tests/test_ci_fork_runner_routing.py).
                        and not _cites_only_in_comments(root, runner, referrer)
                        # A test that runs this test is judged by the rule for a
                        # test that names the helper: a Linux guard test, or a
                        # manual-lane test nothing runs or imports, reaches no
                        # Mac job (tests/test_script_module_loads.py, #41175,
                        # runs tests/test_cmux_next_route.py by hand).
                        and not (runner.startswith("tests/") and (
                            is_guard_only_test(runner, test_references)
                            or (is_unrouted_test(runner, test_references)
                                and _nothing_imports_test(root, runner, test_references))))
                    ]
                    if not runners and _nothing_imports_test(root, referrer, test_references):
                        # Nothing runs it or imports it: a manual-lane test
                        # people run by hand, which no pull request job reaches.
                        continue
                    if runners and all(
                        (referrer_role(runner) == "workflow" and runner not in routed)
                        or runner.startswith("scripts/")
                        for runner in runners
                    ):
                        # Only workflows outside ci.yml's call tree run this test
                        # (feat-cmux-next's cmux-next.yml and nightly.yml run a
                        # checks-job test and the nightly strip test): a dead end,
                        # like those workflows themselves. A script that runs it
                        # (a nightly step moved out of nightly.yml) is walked in
                        # turn, so a routed job that runs the script still counts;
                        # a script nothing names fails open.
                        for runner in runners:
                            if not runner.startswith("scripts/") or runner in visited_files:
                                continue
                            namers = _files_naming(root, Path(runner).stem)
                            if namers is None:
                                return every_area(f"could not search for {Path(runner).stem}")
                            if not [
                                namer for namer in namers
                                if namer != runner and _may_run(root, namer, runner)
                            ]:
                                # Nothing in the tree runs the script: a runner people start by hand, as a
                                # manual-lane test nothing runs or imports is (#79936's
                                # scripts/run_ci_linux_split_tests.sh made every helper its tests reach every area).
                                continue
                            if Path(runner).suffix:
                                script_suffixes.setdefault(Path(runner).stem, set()).add(Path(runner).suffix)
                            if Path(runner).suffix:
                                script_paths.setdefault(Path(runner).stem, set()).add(runner)
                            tokens.append(Path(runner).stem)
                        continue
                return every_area(f"{referrer} names {token} and runs outside the Linux guards")
            if role == "script":
                # A script with an extension is found by its stem (`import name`, `name.sh`); an extensionless
                # one (scripts/git-hooks/post-merge) only by its path, because its bare name is a word other files
                # use: cmux-tui's github_cli.rs names post-merge, which made scripts/ci/owned_build_state.py every
                # area.
                if Path(referrer).suffix:
                    script_suffixes.setdefault(Path(referrer).stem, set()).add(Path(referrer).suffix)
                if Path(referrer).suffix:
                    script_paths.setdefault(Path(referrer).stem, set()).add(referrer)
                tokens.append(Path(referrer).stem if Path(referrer).suffix else referrer)
                continue
            if _is_nested_script(referrer):
                # A script in a scripts/ directory below the root (cmux-next-ios/scripts/review.sh, the iPhone
                # hand-off people run by hand) runs only where the files that run it by its path run: judged as a
                # script under scripts/ is, and dropped when nothing in the tree runs it, as for a runner people start
                # by hand. review.sh runs scripts/cmux-next/build_select.py, which made scripts/ci/owned_build_state.py
                # every area (cmux#81709, 2026-12-13).
                runners = _files_naming(root, Path(referrer).name)
                if runners is None:
                    return every_area(f"could not search for {Path(referrer).name}")
                if not [runner for runner in runners if runner != referrer and _may_run(root, runner, referrer)]:
                    continue
                script_suffixes.setdefault(Path(referrer).stem, set()).add(Path(referrer).suffix)
                script_paths.setdefault(Path(referrer).stem, set()).add(referrer)
                tokens.append(Path(referrer).stem)
                continue
            return every_area(f"{referrer} names {token}")
    return selected if referenced else every_area(f"nothing names {Path(path).stem}")


def macos_job_test_references(
    workflow: str,
    indirect_guard_references: frozenset[str] = frozenset(),
) -> Optional[tuple[frozenset[str], frozenset[str]]]:
    """Return the tests/ paths ci.yml names in non-Linux jobs and in all jobs.

    A macOS job that runs tests through a glob yields the glob's literal prefix.
    Returns None when the jobs cannot be read, so the caller fails open.
    """
    _, found, body = workflow.partition("\njobs:\n")
    if not found:
        return None
    macos: set[str] = set()
    everywhere: set[str] = set()
    jobs = 0
    for block in re.split(r"(?m)^  (?=[A-Za-z0-9_-]+:\s*$)", body):
        runs_on = re.search(r"(?m)^    runs-on:[ \t]*(.*)$", block)
        if not runs_on:
            continue
        jobs += 1
        references = set(_TEST_REFERENCE_RE.findall(block))
        if _CI_GUARD_PROFILE_MARKER in block:
            references |= set(indirect_guard_references)
        everywhere |= references
        if not is_plainly_linux_runner(runs_on.group(1)):
            macos |= references
    if jobs == 0:
        return None
    return frozenset(macos), frozenset(everywhere)


# Set by ci.yml when the trusted base router classifies a routing-policy PR:
# the PR's own checkout, whose workflows may name tests the base has never seen.
HEAD_TEST_REFERENCE_ROOT_ENV = "CMUX_CI_HEAD_TEST_REFERENCE_ROOT"


def load_macos_job_test_references(root: Path = Path(".")) -> Optional[tuple[frozenset[str], frozenset[str]]]:
    """Test references from the workflows under `root`, merged with the PR
    head's when HEAD_TEST_REFERENCE_ROOT_ENV is set. A path either side names
    in a macOS job stays macOS-relevant; a head read failure keeps the base."""
    references = _load_macos_job_test_references(root)
    head_root = os.environ.get(HEAD_TEST_REFERENCE_ROOT_ENV, "")
    if references is None or not head_root:
        return references
    head_references = _load_macos_job_test_references(Path(head_root))
    if head_references is None:
        return references
    return (references[0] | head_references[0], references[1] | head_references[1])


def _step_table_test_references(root: Path) -> Optional[frozenset[str]]:
    """The tests/ paths the step table's steps run (ci/steps.toml and each ci/steps.d/NAME.toml, as
    scripts/ci/ci_steps.py merges them), or None when a step file does not read (the caller fails open). The PR
    pipeline runs these steps rather than workflow jobs: ci/steps.toml's skill-contracts step runs
    tests/test_cmux_bug_triage.py on the Linux VM, and before the table was read that test counted as run nowhere
    a workflow names, so every helper it names became every area.

    These count as run somewhere, never as run in a Mac job, whatever the step's job: pr-pipeline.yml selects each
    step by the step's own `inputs`, not by ci.yml's areas (referrer_role calls the step table a workflow dead end
    for the same reason). Counting a mac-job step's test as a Mac job's made every helper whose name it carries in
    a fixture (tests/test_head_compile.py names feat-parity-check) every area."""
    table = root / "ci" / "steps.toml"
    if not table.is_file():
        return frozenset()
    try:
        import tomllib
    except ImportError:
        return None
    step_dir = root / "ci" / "steps.d"
    everywhere: set[str] = set()
    for step_file in [table, *(sorted(step_dir.glob("*.toml")) if step_dir.is_dir() else [])]:
        try:
            steps = tomllib.loads(step_file.read_text(encoding="utf-8")).get("step", {})
        except (OSError, UnicodeDecodeError, ValueError):
            return None
        if not isinstance(steps, dict) or not all(isinstance(step, dict) for step in steps.values()):
            return None
        for step in steps.values():
            everywhere |= set(_TEST_REFERENCE_RE.findall(json.dumps(step.get("run", ""))))
    return frozenset(everywhere)


def _load_macos_job_test_references(root: Path) -> Optional[tuple[frozenset[str], frozenset[str]]]:
    macos: set[str] = set()
    everywhere: set[str] = set()
    try:
        guard_entrypoint = (root / _CI_GUARD_ENTRYPOINT).read_text(encoding="utf-8")
        indirect_guard_references = frozenset(_TEST_REFERENCE_RE.findall(guard_entrypoint))
        if not indirect_guard_references:
            return None
        for workflow_path in (CI_WORKFLOW_PATH, GUARD_WORKFLOW_PATH, WEB_WORKFLOW_PATH, MACOS_WORKFLOW_PATH):
            references = macos_job_test_references(
                (root / workflow_path).read_text(encoding="utf-8"),
                indirect_guard_references,
            )
            if references is None:
                return None
            workflow_macos, workflow_everywhere = references
            macos.update(workflow_macos)
            everywhere.update(workflow_everywhere)
    except OSError:
        return None
    steps = _step_table_test_references(root)
    if steps is None:
        return None
    return frozenset(macos), frozenset(everywhere | steps)


def _registry_lane_is_inert(root: Path, test: str, no_entry: bool = False) -> bool:
    """Whether the execution registry lists `test` only in lanes no Mac job runs.

    Read inline with tomllib, because the trusted base router that a PR's
    scripts/ci edit selects runs from a copy of only this file and a few
    workflows (ci.yml's trusted-ci-router step), so it cannot import
    test_execution_registry.py. An unreadable or invalid registry, a test with
    no entry, an entry without a lane, or any non-inert lane among duplicate
    entries counts as run (fails open).
    """
    try:
        entries = _test_registry_entries(_test_registry_text(root))
    except (OSError, UnicodeDecodeError, ImportError, ValueError, TypeError, KeyError) as error:
        print(f"Could not read {_TEST_REGISTRY_PATH}: {error}", file=sys.stderr)
        return False
    lanes = [entry.get("lane") for entry in entries if entry.get("path") == test]
    if not lanes:
        # `no_entry`: what a test with no entry counts as. No lane runs it, so only a caller that has
        # already found nothing else runs it (_nothing_imports_test) says so.
        return no_entry
    return all(lane in _TEST_REGISTRY_INERT_LANES for lane in lanes)


def _registry_names(root: Path, registry: str, token: str) -> Optional[bool]:
    """Whether a test registry file (tests/test-execution.toml or a tests/test-execution.d fragment)
    names `token` outside its `reason` prose, or None when it does not read as the registry.

    The lane runner runs each entry's `path`; `reason` only explains the entry. #70776's walk from
    scripts/blacksmith-testbox-source-mtimes.py reached base_red_excuse, which tests/test-execution.d/ci.toml
    names only in a manual entry's reason, and the fragment, read as a test, made the script every area.
    """
    try:
        import tomllib

        document = tomllib.loads((root / registry).read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, ImportError, ValueError):
        return None
    entries = document.get("test")
    if not set(document) <= {"version", "test"} or not isinstance(entries, list):
        return None
    if not all(isinstance(entry, dict) for entry in entries):
        return None
    if _names(document.get("version", "") if isinstance(document.get("version"), str) else "", token):
        return True
    return any(_names(json.dumps(value), token) for entry in entries for key, value in entry.items() if key != "reason")


def is_unrouted_test(path: str, references: Optional[tuple[frozenset[str], frozenset[str]]]) -> bool:
    """A tests/ file no job of ci.yml's workflows names, and no macOS job reaches by a glob prefix.

    ci_helper_areas() treats such a test as a dead end when only workflows outside
    ci.yml's call tree run it; anything else still answers every area. Unreadable
    references keep the old answer.
    """
    if references is None or not path.startswith("tests/"):
        return False
    macos, everywhere = references
    return path not in everywhere and not any(path.startswith(reference) for reference in macos)


def is_guard_only_test(path: str, references: Optional[tuple[frozenset[str], frozenset[str]]]) -> bool:
    # A tests/ file is macOS-neutral only when a CI workflow names it and every
    # job that names it runs on Linux. An unnamed file may be imported by a test a
    # macOS job runs, so it stays macOS-relevant.
    if references is None or not path.startswith("tests/"):
        return False
    macos, everywhere = references
    if path not in everywhere:
        return False
    return not any(path.startswith(reference) for reference in macos)


SHARED_WEB_WORKFLOW_EXACT = frozenset({
    "scripts/benchmark-diff-viewer.sh",
    "scripts/build-diff-sidecar.sh",
    "scripts/generate-diff-sidecar-types.sh",
    "scripts/install-rust-ci.sh",
    "scripts/run-diff-sidecar-cargo.sh",
})

RELAY_PARAMS_RULE = frozenset({
    "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/AcpmuxPaneMethods.swift",
    "cmux-tui/crates/cmux-agent-pane-policy/policy.json",
})

# The diff sidecar links this crate by path.
SHARED_WEB_WORKFLOW_PREFIXES = ("Native/DiffSidecar/", "cmux-tui/crates/cmux-git/")


# ---------------------------------------------------------------------------
# swift-package-tests lane
#
# ci-macos.yml's swift-package-tests job already narrows which packages it
# builds, with scripts/ci/select_package_tests.py. This area answers the prior
# question the job cannot answer for itself: is the lane worth a macOS runner
# on this pull request at all? The answer is yes exactly when that same script
# would pick at least one package, so the two cannot disagree.
#
# Only paths that feed a package are offered to the selector. That is
# deliberate on both sides:
#
#   * select_package_tests.py fails open, so an unrecognized path (or an edit
#     to the lane's own workflow) selects every package. On main that is
#     right, because the lane is running regardless and only its list is in
#     question. Routing a pull request that way would be the 30-minute sweep
#     under another name: over the last 200 merged pull requests it would have
#     queued 34 full package sweeps. Those changes keep their existing
#     coverage from the push to main.
#   * A package outside the job's own list selects nothing, so the lane would
#     start, check out submodules, and test zero packages. Asking the selector
#     instead of matching `Packages/` by prefix keeps those runs unqueued.
# ---------------------------------------------------------------------------

SWIFT_PACKAGE_ROOT_PREFIX = "Packages/"
# The job's package list, as a shell array in the lane script the job runs
# (on a runner or as a fleet step). Reading it here keeps one list rather than
# a copy that can drift.
SWIFT_PACKAGE_LANE_SCRIPT_PATH = "scripts/ci/package-test-lane.sh"
_SWIFT_PACKAGE_JOB_LIST_RE = re.compile(r"(?m)^[ \t]*PACKAGES=\(\n(?P<body>(?:[ \t]*[A-Za-z0-9_]+\n)+)[ \t]*\)\n")


@lru_cache(maxsize=1)
def _select_package_tests() -> Optional[object]:
    """Import the package-test job's own selector, or None when unavailable."""
    directory = str(Path(__file__).resolve().parent)
    sys.path.insert(0, directory)
    try:
        import select_package_tests

        return select_package_tests
    except Exception as error:  # pragma: no cover - defensive
        print(f"Could not load the package-test selector: {error}", file=sys.stderr)
        return None
    finally:
        if sys.path and sys.path[0] == directory:
            sys.path.pop(0)


@lru_cache(maxsize=1)
def swift_package_test_packages() -> Optional[tuple[str, ...]]:
    """The packages ci-macos.yml's swift-package-tests job runs, in job order."""
    root = Path(__file__).resolve().parents[2]
    try:
        script = (root / SWIFT_PACKAGE_LANE_SCRIPT_PATH).read_text(encoding="utf-8")
    except OSError as error:
        print(f"Could not read {SWIFT_PACKAGE_LANE_SCRIPT_PATH}: {error}", file=sys.stderr)
        return None
    matches = _SWIFT_PACKAGE_JOB_LIST_RE.findall(script)
    if len(matches) != 1:
        print(
            f"Expected one PACKAGES=( ... ) list in {SWIFT_PACKAGE_LANE_SCRIPT_PATH}, "
            f"found {len(matches)}",
            file=sys.stderr,
        )
        return None
    return tuple(dict.fromkeys(matches[0].split()))


def is_swift_package_input(path: str) -> bool:
    """True for a path that can feed a package's tests and nothing wider.

    The lane's global inputs (its workflow, the scripts its steps run, the
    pinned toolchain) are excluded on purpose: they make the selector pick
    every package, which is the sweep this routing exists to avoid.
    """
    select = _select_package_tests()
    return select is not None and select.is_routed_input(path, Path(__file__).resolve().parents[2])


def swift_package_test_selection(paths: Iterable[str]) -> tuple[str, ...]:
    """The job's packages that `paths` can affect, or () when none can."""
    candidates = [path for path in paths if is_swift_package_input(path)]
    if not candidates:
        return ()
    selector = _select_package_tests()
    packages = swift_package_test_packages()
    if selector is None or not packages:
        # The lane's own list is unreadable. Keep the existing behaviour
        # (unrouted on pull requests, full suite on main) rather than guess.
        return ()
    try:
        root = Path(__file__).resolve().parents[2]
        return tuple(selector.select(root, list(packages), candidates))
    except (Exception, SystemExit) as error:
        print(f"Could not select package tests: {error}", file=sys.stderr)
        return ()


# The web bundles' inputs outside webviews/ (the settings schema, the What's New
# highlights, the model catalog, the string catalogs gen-strings.mjs reads, the
# font the gallery frame imports...) run the web checks too, derived by
# web-bundle-key.py from what webviews sources import (`--routed`), not listed
# here by hand: #31238 changed only schemas/settings/settings-schema.json, Swift
# and a catalog, skipped every web check, and turned the webview suite red on
# base. The key script sits beside this one (ci.yml copies it into the trusted
# router's root) and reads the pull request's tree as data.
WEB_BUNDLE_KEY = Path(__file__).resolve().parents[1] / "cmux-next" / "web-bundle-key.py"


@lru_cache(maxsize=None)
def web_bundle_input_matcher(root: str):
    """A predicate for paths web-bundle-key.py routes the web checks on, for the
    tree at `root`. Without the derivation (no key script, no git tree) the
    key's declared inputs; without the script, None."""
    try:
        spec = importlib.util.spec_from_file_location("cmux_web_bundle_key", WEB_BUNDLE_KEY)
        if spec is None or spec.loader is None:
            return None
        key = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(key)
    except (OSError, SyntaxError, ImportError) as error:
        print(f"web bundle inputs unavailable ({error}); web routes on its own list only.", file=sys.stderr)
        return None
    try:
        # checked_inputs: the routed inputs and the paths a webviews file (a test included) reads by name.
        return key.pathspec_matcher(getattr(key, "checked_inputs", key.routed_inputs)(root))
    except (Exception, SystemExit) as error:  # noqa: BLE001  (fall back, never fail the router)
        print(f"web bundle inputs not derived ({error}); using the key's declared inputs.", file=sys.stderr)
        return key.pathspec_matcher(key.INPUTS)


def is_web_bundle_input(path: str) -> bool:
    root = os.environ.get(HEAD_TEST_REFERENCE_ROOT_ENV) or "."
    matcher = web_bundle_input_matcher(str(Path(root).resolve()))
    return matcher is not None and matcher(path)


def is_web_change(path: str) -> bool:
    # The diff-sidecar validation lives in ci-web.yml even for native-only
    # inputs. Mark those inputs web-routed explicitly so ordinary macOS changes
    # do not need to wake the reusable web workflow.
    if path in SHARED_WEB_WORKFLOW_EXACT or path.startswith(SHARED_WEB_WORKFLOW_PREFIXES):
        return True
    if path.startswith(("web/", "webviews/", "Resources/markdown-viewer/", "config/", "workers/")):
        return True
    if path == "CHANGELOG.md":
        return True
    # web/tests/next-docs.test.ts compares the generated docs references with
    # these (web_subareas.UNIT_TESTS_EXACT); #38631 changed the catalog alone,
    # skipped Web tests and turned them red on base.
    if path in ("plans/cmux-next/action-surfaces.json", "schemas/settings/settings-schema.json"):
        return True
    # webviews/test/agent-pane-relay-params-contract.test.ts checks every key the page sends
    # against the relay's params rule and its Rust mirror (web_subareas.REACT_EXACT): a PR that
    # changes only the rule runs it too (cmux#46563 refused every handshake).
    if path in RELAY_PARAMS_RULE:
        return True
    if is_web_bundle_input(path):
        return True
    return path in {
        "package.json",
        "bun.lock",
        "biome.json",
        ".vercelignore",
        "vercel.json",
        "bunfig.toml",
        ".npmrc",
        ".github/workflows/web-validation.yml",
        "scripts/ci/web_validation.py",
        "scripts/ci/web_subareas.py",
        "tests/test_web_validation.py",
        "scripts/build-webviews-app.sh",
        # react-apps-check runs the webviews tests through it.
        "scripts/ci/run-webviews-tests.sh",
        # and splits and orders its files by recorded duration through this.
        "scripts/ci/webviews_test_shards.py",
        # and compares its reds with the base's through these.
        "scripts/ci/webviews-tests-new-reds.sh",
        "scripts/ci/webviews_test_results.py",
        "scripts/ci/guards_new_reds.py",
        # It also runs the test of the PR scoping of ui-rules and gallery coverage.
        "scripts/tests/test_pr_scoped_webviews_checks.py",
        "scripts/check-webviews-bun-version.sh",
        "scripts/webviews_bun_version.py",
        "scripts/check-webviews-react-compiler.mjs",
        # The generated agent pane page, its build and regenerate scripts, and
        # the merge driver that keeps it mergeable: react-apps-check verifies
        # the page and runs the driver's test.
        "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Resources/agent-pane/index.html",
        "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Resources/agent-pane/pane.js",
        "scripts/cmux-next/build-agent-pane-web.sh",
        "Packages/macOS/CmuxNext/Sources/CmuxNextAgentActivity/Resources/agent-activity/index.html",
        "scripts/cmux-next/build-agent-activity-web.sh",
        "scripts/cmux-next/regenerate-web-bundles.sh",
        "scripts/cmux-next/build-web-bundles.sh",
        "scripts/cmux-next/web-bundle-key.py",
        ".gitattributes",
        "scripts/install-git-hooks.sh",
        "tests/test_install_git_hooks.py",
    }


def is_agent_session_web_change(path: str) -> bool:
    if path.startswith(
        (
            "webviews/src/agent-session/",
        )
    ):
        return True
    return path in {"package.json", "bun.lock", "webviews/package.json", "webviews/bun.lock"}


def _pbx_section(project: str, name: str) -> str:
    begin = f"/* Begin {name} section */"
    end = f"/* End {name} section */"
    if project.count(begin) != 1 or project.count(end) != 1:
        raise ValueError(f"expected one {name} section")
    start = project.index(begin) + len(begin)
    finish = project.index(end, start)
    return project[start:finish]


def _pbx_objects(section: str) -> dict[str, str]:
    objects: dict[str, str] = {}
    for match in _PBX_OBJECT_RE.finditer(section):
        identifier, body = match.groups()
        if identifier in objects:
            raise ValueError(f"duplicate pbx object {identifier}")
        objects[identifier] = body
    if not objects:
        raise ValueError("pbx section contained no readable objects")
    return objects


def _pbx_field(body: str, field: str, *, required: bool = True) -> Optional[str]:
    matches = re.findall(rf"(?:^|;)\s*{re.escape(field)}\s*=\s*([^;]+);", body, flags=re.MULTILINE)
    if len(matches) > 1:
        raise ValueError(f"duplicate pbx field {field}")
    if not matches:
        if required:
            raise ValueError(f"missing pbx field {field}")
        return None
    value = matches[0].strip()
    if len(value) >= 2 and value[0] == value[-1] == '"':
        value = value[1:-1]
    return value


def _pbx_reference_id(value: str) -> str:
    match = re.fullmatch(r"([A-Za-z0-9]+)(?:\s+/\*[^*]*\*/)?", value.strip())
    if match is None:
        raise ValueError(f"unreadable pbx reference {value!r}")
    return match.group(1)


def _pbx_list_ids(body: str, field: str, *, required: bool = False) -> list[str]:
    matches = re.findall(rf"(?:^|;)\s*{re.escape(field)}\s*=\s*\(([\s\S]*?)\);", body, flags=re.MULTILINE)
    if len(matches) > 1:
        raise ValueError(f"duplicate pbx list {field}")
    if not matches:
        if required:
            raise ValueError(f"missing pbx list {field}")
        if re.search(rf"(?:^|;)\s*{re.escape(field)}\s*=", body, flags=re.MULTILINE):
            raise ValueError(f"unreadable pbx list {field}")
        return []
    identifiers: list[str] = []
    for entry in matches[0].split(","):
        if not entry.strip():
            continue
        identifiers.append(_pbx_reference_id(entry))
    return identifiers


def _gitlink(root: Path, directory: str) -> bool:
    try:
        output = subprocess.check_output(
            ["git", "-C", str(root), "ls-files", "--stage", "--", directory],
            text=True,
            env=_git_env(),
            stderr=subprocess.DEVNULL,
        )
    except (OSError, subprocess.CalledProcessError):
        return False
    for line in output.splitlines():
        metadata, separator, indexed_path = line.partition("\t")
        if separator and indexed_path == directory and metadata.split()[0] == "160000":
            return True
    return False


def _repository_relative_directory(root: Path, directory: str, label: str) -> str:
    repository = root.resolve()
    resolved = (root / directory).resolve()
    try:
        relative = resolved.relative_to(repository)
    except ValueError as error:
        raise ValueError(f"{label} escapes repository: {directory}") from error
    if not relative.parts:
        raise ValueError(f"{label} cannot be the repository root")
    return relative.as_posix()


def _package_manifest(root: Path, directory: str) -> Optional[str]:
    manifest = root / directory / "Package.swift"
    try:
        return manifest.read_text(encoding="utf-8")
    except OSError:
        if _gitlink(root, directory):
            # Gitlinks are external package inputs. The routing checkout does not
            # initialize them, and a Packages/iOS change cannot modify their tree.
            return None
        raise ValueError(f"missing package manifest: {directory}/Package.swift")


def _local_path_dependencies(root: Path, directory: str, manifest: str) -> set[str]:
    declarations = _LOCAL_PATH_DECLARATION_RE.findall(manifest)
    relative_paths = _LOCAL_PATH_DEPENDENCY_RE.findall(manifest)
    if len(declarations) != len(relative_paths):
        raise ValueError(f"could not parse every local dependency in {directory}/Package.swift")

    repository = root.resolve()
    dependencies: set[str] = set()
    for relative in relative_paths:
        resolved = (root / directory / relative).resolve()
        try:
            dependency = resolved.relative_to(repository).as_posix()
        except ValueError as error:
            raise ValueError(f"local dependency escapes repository: {directory} -> {relative}") from error
        dependencies.add(dependency)
    return dependencies


def _native_target(project: str, target_name: str) -> tuple[dict[str, str], str]:
    native_targets = _pbx_objects(_pbx_section(project, "PBXNativeTarget"))
    roots = [identifier for identifier, body in native_targets.items() if _pbx_field(body, "name") == target_name]
    if len(roots) != 1:
        raise ValueError(f"expected one {target_name} native target")
    return native_targets, roots[0]


def _reachable_target_products(project: str, target_name: str = MACOS_PRODUCT_TARGET) -> list[str]:
    native_targets, root = _native_target(project, target_name)
    roots = [root]

    target_dependencies: dict[str, str] = {}
    dependency_ids = {dependency for body in native_targets.values() for dependency in _pbx_list_ids(body, "dependencies")}
    if dependency_ids:
        dependency_objects = _pbx_objects(_pbx_section(project, "PBXTargetDependency"))
        for identifier in dependency_ids:
            body = dependency_objects.get(identifier)
            if body is None:
                raise ValueError(f"missing target dependency {identifier}")
            target = _pbx_reference_id(_pbx_field(body, "target"))
            if target not in native_targets:
                raise ValueError(f"target dependency {identifier} has no local native target")
            target_dependencies[identifier] = target

    products: list[str] = []
    visited: set[str] = set()
    pending = roots[:]
    while pending:
        target = pending.pop()
        if target in visited:
            continue
        visited.add(target)
        body = native_targets[target]
        products.extend(_pbx_list_ids(body, "packageProductDependencies"))
        for dependency in _pbx_list_ids(body, "dependencies"):
            target = target_dependencies.get(dependency)
            if target is None:
                raise ValueError(f"unresolved target dependency {dependency}")
            pending.append(target)
    if not products:
        raise ValueError(f"{target_name} target reaches no package products")
    return products


def macos_ios_package_closure(root: Path) -> frozenset[str]:
    """Return Packages/iOS package directories reachable by the macOS product.

    Xcode's cmux target (plus native targets it depends on) supplies the local
    Swift-package roots. Package.swift path dependencies supply every transitive
    edge. Anything the lightweight parsers cannot prove is rejected so the
    caller can keep conservative macOS routing.
    """
    return frozenset(
        directory
        for directory in local_package_closure(root, MACOS_PRODUCT_TARGET)
        if directory.startswith("Packages/iOS/")
    )


def local_package_closure(root: Path, target_name: str) -> frozenset[str]:
    """Return every local package directory `target_name` can compile."""
    project_path = root / MACOS_XCODE_PROJECT_PATH
    project = project_path.read_text(encoding="utf-8")

    local_references = _pbx_objects(_pbx_section(project, "XCLocalSwiftPackageReference"))
    local_paths = {
        identifier: _repository_relative_directory(
            root,
            _pbx_field(body, "relativePath"),
            "Xcode local package path",
        )
        for identifier, body in local_references.items()
    }
    product_dependencies = _pbx_objects(
        _pbx_section(project, "XCSwiftPackageProductDependency")
    )

    explicit_roots: set[str] = set()
    unowned_products: set[str] = set()
    for identifier in _reachable_target_products(project, target_name):
        body = product_dependencies.get(identifier)
        if body is None:
            raise ValueError(f"missing package product dependency {identifier}")
        product_name = _pbx_field(body, "productName")
        package_reference = _pbx_field(body, "package", required=False)
        if package_reference is None:
            unowned_products.add(product_name)
            continue
        package_path = local_paths.get(_pbx_reference_id(package_reference))
        if package_path is None:
            # The product belongs to an XCRemoteSwiftPackageReference.
            continue
        explicit_roots.add(package_path)

    manifests: dict[str, Optional[str]] = {}

    # Some hand-maintained Xcode product entries omit their package reference.
    # Resolve those from the manifests of Xcode's local package references.
    # Zero or multiple owners means the graph is ambiguous and must fail open.
    local_package_paths = set(local_paths.values())
    for product_name in unowned_products:
        owners: list[str] = []
        for directory in local_package_paths:
            if directory not in manifests:
                manifests[directory] = _package_manifest(root, directory)
            manifest = manifests[directory]
            if manifest is not None and product_name in _PACKAGE_PRODUCT_RE.findall(manifest):
                owners.append(directory)
        if len(owners) != 1:
            raise ValueError(
                f"could not uniquely resolve package product {product_name!r}: {owners}"
            )
        explicit_roots.add(owners[0])

    if not explicit_roots:
        raise ValueError(f"{target_name} target has no readable local package roots")

    visited: set[str] = set()
    pending = list(explicit_roots)
    while pending:
        directory = pending.pop()
        if directory in visited:
            continue
        visited.add(directory)
        if directory not in manifests:
            manifests[directory] = _package_manifest(root, directory)
        manifest = manifests[directory]
        if manifest is None:
            continue
        for dependency in _local_path_dependencies(root, directory, manifest):
            if dependency not in visited:
                pending.append(dependency)

    return frozenset(visited)


@lru_cache(maxsize=1)
def load_macos_ios_package_closure() -> Optional[frozenset[str]]:
    root = Path(__file__).resolve().parents[2]
    try:
        return macos_ios_package_closure(root)
    except Exception as error:
        print(
            "Could not derive macOS local-package dependency closure; "
            f"keeping Packages/iOS macOS-relevant: {error}",
            file=sys.stderr,
        )
        return None


# Lint scripts that only Linux guard jobs, or Linux-only guard tests, execute.
# No build, app source or macOS job runs them, so an edit needs no Mac. Keep
# this an exact list: test_linux_guard_only_scripts_reach_no_other_runner
# fails if anything else starts naming one.
LINUX_GUARD_ONLY_SCRIPTS = frozenset({
    "scripts/check-package-resolved-policy.py",
    "scripts/lint-stored-dispatch-work-items.py",
})


def is_macos_neutral(path: str, macos_ios_packages: Optional[frozenset[str]]) -> bool:
    if path in CI_CONTROL_PLANE_ONLY or path in CI_PUBLISHING_ONLY:
        return True
    # Review configuration is not a build input. Keep this exact: unknown
    # policy files retain native coverage, and Linux guards still validate PRs.
    if path in {".coderabbit.yaml", ".greptile/rules.md", ".github/review-bot-rules/user-facing-errors.md"}:
        return True
    # Backend/deploy inputs are covered by required web CI and never enter the
    # desktop Xcode product. Keep the root config carveout narrow because
    # config/IrohRelayPolicyProduction.xcconfig is a real macOS build input.
    if path.startswith(("workers/", "config/iroh/")) or path in {".vercelignore", "vercel.json"}:
        return True
    # Package tests run in the dedicated Swift-package lane and are never
    # inputs to the macOS app target. Keep them macOS-neutral even when the
    # package itself is shared with the desktop product; the package-test lane
    # remains selected by is_swift_package_input() above. This avoids paying
    # for compile admission on iOS-only test changes without reducing source
    # coverage for shared package code.
    if re.match(r"Packages/iOS/[^/]+/Tests/", path):
        return True
    # Agent instructions at any depth, and skill documentation. The app bundles
    # skills/cmux-computer-use as a folder resource, and skill scripts and manifests are
    # executable inputs, so only Markdown outside that folder is neutral.
    if path.rsplit("/", 1)[-1] in {"CLAUDE.md", "AGENTS.md"}:
        return True
    # Contributor-facing prose. These are read by people, never by a build:
    # none is a bundle resource or an Xcode input. Keep this an exact list --
    # THIRD_PARTY_LICENSES.md is also root Markdown, but it ships in
    # Resources/ and is read by AboutLicenseContent.swift, so it stays
    # macOS-relevant.
    if path in {"STYLE.md", "CONTRIBUTING.md", ".github/pull_request_template.md"}:
        return True
    if path in LINUX_GUARD_ONLY_SCRIPTS:
        return True

    if (
        path.startswith("Packages/iOS/")
        and macos_ios_packages is not None
        and not any(
            path == package or path.startswith(f"{package}/")
            for package in macos_ios_packages
        )
    ):
        return True

    # `cmux-tui/` is the standalone cmux-tui Rust project, gated by its own
    # workflow. Packages/iOS is decided above from the desktop package graph;
    # an unknown graph deliberately falls through as macOS-relevant.
    if path.startswith(
        (
            "docs/",
            "design/",
            "plans/",
            "ios/",
            "web/",
            # Webview sources feed generated resources consumed by the native app.
            # Keep web CI routing and add one compile admission for webview-only
            # pull requests, so a resource integration break is caught without
            # escalating to the full macOS suite.
            # Lint and format settings for cmux-tui web only.
            "config/vite-plus/",
            "cmux-tui/",
            "cmux-browser/",
            "daemon/remote/",
        )
    ):
        return True
    if path == "README.md" or (path.startswith("README.") and path.endswith(".md")):
        return True
    return path.startswith("skills/") and path.endswith(".md") and not path.startswith("skills/cmux-computer-use/")


def is_macos_change(path: str, macos_ios_packages: Optional[frozenset[str]]) -> bool:
    if path.startswith("webviews/src/agent-session/"):
        return True
    if path in {"package.json", "bun.lock", "biome.json"}:
        return True
    return not is_macos_neutral(path, macos_ios_packages)


_PACKAGE_TESTS_RE = re.compile(r"Packages/[^/]+/[^/]+/Tests/")


def is_test_only_source(path: str) -> bool:
    # The Release app builds only the cmux-next target, so test sources cannot
    # reach it. A new test file also edits project.pbxproj, which is not matched here.
    return bool(_PACKAGE_TESTS_RE.match(path))


# Runtime script contents are copied into the app bundle; changing them does
# not exercise Swift/Release compilation, and the Release lane validates only
# compiled binaries' slices. Their focused regression suites and app-host
# tests are the useful signal, so avoid paying for a universal app build.
# Text scripts only: test_resources_bin_release_neutral_inputs_are_text_scripts
# fails if one of these becomes a binary.
RELEASE_BUILD_NEUTRAL_INPUTS = frozenset({"Resources/bin/start-cmux-profiling", "Resources/bin/submit-cmux-profile"})


def is_release_build_neutral(path: str) -> bool:
    return is_test_only_source(path) or path in RELEASE_BUILD_NEUTRAL_INPUTS


def _test_registry_entries(text: str) -> list[dict]:
    """The test registry's `[[test]]` entries (_test_registry_text), read with tomllib.

    Raises ValueError (tomllib.TOMLDecodeError is one) for an unknown schema,
    no entries or a non-table entry, and ImportError without tomllib.
    """
    import tomllib

    registry = tomllib.loads(text)
    if set(registry) != {"version", "test"} or registry["version"] != 1:
        raise ValueError("unknown registry schema")
    entries = registry["test"]
    if not isinstance(entries, list) or not entries:
        raise ValueError("missing test entries")
    if not all(isinstance(entry, dict) for entry in entries):
        raise ValueError("unknown test entry")
    return entries


def test_registry_change_is_linux_only(base: str, head: str) -> bool:
    """Ignore only Linux registrations; native execution entries must match."""
    try:
        def native_entries(text: str) -> list[dict]:
            """The entries a native lane runs, and the linux-guard entries with runtime requirements
            (which need more than a Linux guard, so they count as native too)."""
            entries = _test_registry_entries(text)
            seen = set()
            native = []
            for entry in entries:
                # `serial` runs an entry alone in its lane: on a native entry it is compared with the
                # rest of the entry; on a linux-guard entry it changes only the Linux run.
                if not isinstance(entry, dict) or set(entry) - {"path", "lane", "requirements", "reason", "serial"}:
                    raise ValueError("unknown test entry")
                path, lane = entry.get("path"), entry.get("lane")
                if not isinstance(path, str) or not isinstance(lane, str) or path in seen:
                    raise ValueError("missing or duplicate test identity")
                seen.add(path)
                if lane != "linux-guard" or entry.get("requirements"):
                    native.append(entry)
            return native

        # By path, not position: the split re-ordered the entries (by area, then path).
        def by_path(entries: list[dict]) -> list[dict]:
            return sorted(entries, key=lambda entry: entry["path"])

        return by_path(native_entries(base)) == by_path(native_entries(head))
    except (ImportError, ValueError, TypeError, KeyError):
        return False


def test_registry_linux_only(base_path: Optional[Path]) -> bool:
    """`base_path` is the base's registry: one file, or a directory holding the base's tests/ registry files."""
    if base_path is None:
        return False
    root = Path(os.environ.get("CMUX_CI_HEAD_TEST_REFERENCE_ROOT") or Path.cwd())
    try:
        base = _test_registry_text(base_path) if base_path.is_dir() else base_path.read_text(encoding="utf-8")
        return test_registry_change_is_linux_only(base, _test_registry_text(root))
    except OSError:
        return False


def classify_files(paths: Iterable[str], *,
                   ci_workflow_areas: Optional[ChangeAreas] = None,
                   macos_workflow_areas: Optional[ChangeAreas] = None,
                   test_registry_linux_only: bool = False,
                   fallbacks: Optional[list[tuple[str, str]]] = None) -> ChangeAreas:
    """`fallbacks`, when given, collects (rule, path) for every path a
    fail-open rule broadened because the planner could not narrow it."""
    if fallbacks is None:
        fallbacks = []
    macos = False
    web = False
    agent_session_web = False
    release_build = False
    # Collected across the diff: the lane is selected from the whole change,
    # not path by path, because the selector resolves package dependencies.
    swift_package_candidates: list[str] = []
    test_references = load_macos_job_test_references()
    # The trusted base router runs from a copy of main's router files; the
    # tree to search for referrers is the pull request's, read as data.
    helper_root = Path(os.environ.get(HEAD_TEST_REFERENCE_ROOT_ENV) or ".")
    macos_ios_packages = load_macos_ios_package_closure()

    with _helper_walk_scope():
        return _classify_paths(
            paths, ci_workflow_areas=ci_workflow_areas, macos_workflow_areas=macos_workflow_areas,
            test_registry_linux_only=test_registry_linux_only, fallbacks=fallbacks,
            macos=macos, web=web, agent_session_web=agent_session_web, release_build=release_build,
            swift_package_candidates=swift_package_candidates, test_references=test_references,
            helper_root=helper_root, macos_ios_packages=macos_ios_packages,
        )


def _classify_paths(paths, *, ci_workflow_areas, macos_workflow_areas, test_registry_linux_only, fallbacks,
                    macos, web, agent_session_web, release_build, swift_package_candidates,
                    test_references, helper_root, macos_ios_packages) -> ChangeAreas:
    """classify_files()'s per-path loop, inside one helper-walk scope."""
    paths = list(paths)
    # Every script the walk may start from is searched in one tree read before the loop (cmux#62625's
    # 110 scripts were 110 reads); a stem no walk asks for costs nothing more than that read.
    _prefetch_naming(helper_root, [
        Path(path).stem for path in map(normalize_path, paths)
        if path and (is_walkable_script(path) or is_unowned_ci_helper(path))
    ])
    for raw_path in paths:
        path = normalize_path(raw_path)
        if not path:
            continue
        if is_test_registry_path(path):
            # The guard workflow references this registry too, but native
            # Python lanes consume it indirectly through their lane runner.
            # A Linux reference alone cannot prove native execution unchanged.
            if not test_registry_linux_only:
                fallbacks.append(("test_registry_not_linux_only", path))
                macos = True
                release_build = True
            continue
        if path == CI_WORKFLOW_PATH and ci_workflow_areas is not None:
            # Compared job by job against the base; None runs every area.
            macos = macos or ci_workflow_areas.macos
            web = web or ci_workflow_areas.web
            agent_session_web = agent_session_web or ci_workflow_areas.agent_session_web
            release_build = release_build or ci_workflow_areas.release_build
            continue
        # Before every `continue` below: a package source or test selects the
        # package-test lane even when the path is otherwise macOS-neutral (a
        # Packages/iOS package outside the desktop closure) or test-only.
        if is_swift_package_input(path):
            swift_package_candidates.append(path)
        if is_unowned_ci_helper(path):
            helper_areas = ci_helper_areas(path, helper_root, test_references, base_root=Path("."))
            if helper_areas == NO_AREAS:
                print(f"{path} runs in no routed job an area gates; no product area.")
                continue
            if helper_areas is not None:
                # Only the lanes whose jobs run it, not every area.
                print(f"{path} runs only in routed jobs gated by: {helper_areas}")
                macos = macos or helper_areas.macos
                web = web or helper_areas.web
                agent_session_web = agent_session_web or helper_areas.agent_session_web
                release_build = release_build or helper_areas.release_build
                continue
        if forces_all_areas(path):
            fallbacks.append(("ci_yml_jobs_unreadable" if path == CI_WORKFLOW_PATH else "unowned_ci_helper", path))
            macos = True
            web = True
            agent_session_web = True
            release_build = True
            continue
        if path in CI_MACOS_ADMISSION_CONTROL_INPUTS:
            # These helpers decide whether compile admission is required.
            # Exercise the macOS admission path and its Linux contracts, but
            # they cannot affect web or Release app bytes.
            macos = True
            continue
        if path in CI_MACOS_TEST_PRODUCT_INPUTS:
            # These helpers own the reusable Debug/test product and its
            # admission/restore contract. Exercise macOS admission/consumption,
            # but they cannot affect the web deployment or Release app bytes.
            macos = True
            continue
        if path == MACOS_WORKFLOW_PATH:
            # A reusable macOS workflow edit exercises the Mac jobs it owns.
            # Compared job by job against the base, the Release check runs
            # only when a Release job or a job feeding it changed; without
            # the comparison, every job body including the Release check.
            macos = True
            if macos_workflow_areas is None:
                fallbacks.append(("ci_macos_yml_jobs_unreadable", path))
            if macos_workflow_areas is None or macos_workflow_areas.release_build:
                release_build = True
            continue
        if path == WEB_WORKFLOW_PATH:
            # A reusable web workflow edit must exercise every job body it owns.
            web = True
            agent_session_web = True
            continue
        # Web validation's own inputs still select its checks in CI, even when
        # the path is a workflow or guard that is neutral for macOS.
        if is_web_change(path):
            web = True
        if is_other_workflow_config(path) or is_guard_only_test(path, test_references):
            continue
        if is_agent_session_web_change(path):
            agent_session_web = True
        if is_macos_change(path, macos_ios_packages):
            # Any other script is placed by the same walk as the scripts/ci
            # helpers above. Whatever the walk cannot place (an Xcode build
            # phase, app source or native test names it, a Mac job runs it,
            # nothing names it) keeps the macOS route below.
            script_areas = (
                ci_helper_areas(path, helper_root, test_references, base_root=Path("."))
                if is_walkable_script(path) else None
            )
            if script_areas is not None:
                print(f"{path} runs only in routed jobs gated by: {script_areas if script_areas != NO_AREAS else 'none'}")
                macos = macos or script_areas.macos
                web = web or script_areas.web
                agent_session_web = agent_session_web or script_areas.agent_session_web
                release_build = release_build or script_areas.release_build
                continue
            if is_walkable_script(path):
                fallbacks.append(("unplaced_script", path))
            macos = True
            if not is_release_build_neutral(path):
                release_build = True

    return ChangeAreas(
        macos=macos,
        web=web,
        agent_session_web=agent_session_web,
        swift_packages=bool(swift_package_test_selection(swift_package_candidates)),
        release_build=release_build,
    )


def load_ci_workflow_areas(base_path: Optional[Path]) -> Optional[ChangeAreas]:
    if base_path is None:
        return None
    try:
        base = base_path.read_text(encoding="utf-8")
        head = Path(CI_WORKFLOW_PATH).read_text(encoding="utf-8")
    except OSError:
        return None
    selected = ci_workflow_change_areas(base, head)
    print(f"ci.yml changed; job-by-job areas: {selected or 'all'}")
    return selected


def load_macos_workflow_areas(base_path: Optional[Path]) -> Optional[ChangeAreas]:
    if base_path is None:
        return None
    # The trusted base router runs from a copy of main's workflows; the
    # pull request's ci-macos.yml is read from its checkout, as data.
    root = Path(os.environ.get(HEAD_TEST_REFERENCE_ROOT_ENV) or Path.cwd())
    try:
        base = base_path.read_text(encoding="utf-8")
        head = (root / MACOS_WORKFLOW_PATH).read_text(encoding="utf-8")
    except OSError:
        return None
    selected = macos_workflow_change_areas(base, head)
    release = "unknown" if selected is None else bool_output(selected.release_build)
    print(f"ci-macos.yml changed; a Release job or its input differs: {release}")
    return selected


def plan_line(reason: str, fallbacks: list[tuple[str, str]]) -> str:
    """One line naming the plan this run took, for a weekly roll-up of how
    often PR CI falls back to a broad plan and which rule forced it
    (docs/reading/2026-11-26-cloudflare-dns-targeted-zone-builds.md in
    cmuxterm-hq). `full` is the post-merge run, broad by design; `fail_open`
    is a PR run a fail-open rule broadened; `targeted` is a PR run the
    planner placed path by path."""
    if reason == "post_merge_event":
        plan = "full"
    elif reason or fallbacks:
        plan = "fail_open"
    else:
        plan = "targeted"
    rules: dict[str, int] = {}
    for rule, _ in fallbacks:
        rules[rule] = rules.get(rule, 0) + 1
    if not reason:
        reason = ",".join(f"{rule}:{count}" for rule, count in sorted(rules.items())) or "none"
    first = f" first={fallbacks[0][1]}" if fallbacks else ""
    return f"ci-plan v1 class={plan} fallback={reason}{first}"


def emit_plan(line: str) -> None:
    print(line)
    if os.environ.get("GITHUB_ACTIONS") == "true":
        # An annotation, so the roll-up reads it from the check run without downloading the job log.
        print(f"::notice title=ci-plan::{line}")


def run_git(args: list[str]) -> str:
    return subprocess.check_output(["git", *args], text=True, stderr=subprocess.STDOUT, env=_git_env()).strip()


def changed_files(base_sha: str, head_sha: str) -> list[str]:
    merge_base = run_git(["merge-base", base_sha, head_sha])
    output = run_git(["diff", "--name-only", merge_base, head_sha])
    return [line for line in output.splitlines() if line.strip()]


def write_outputs(areas: ChangeAreas, output_path: Optional[str]) -> None:
    if not output_path:
        return
    with Path(output_path).open("a", encoding="utf-8") as handle:
        for line in areas.as_output_lines():
            handle.write(f"{line}\n")


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--event-name", default=os.environ.get("GITHUB_EVENT_NAME", ""))
    parser.add_argument("--base-sha", default="")
    parser.add_argument("--head-sha", default="")
    parser.add_argument(
        "--github-output",
        default=os.environ.get("GITHUB_OUTPUT"),
        help="Path to append GitHub Actions step outputs to.",
    )
    parser.add_argument(
        "--ci-workflow-base",
        type=Path,
        help="The base revision of ci.yml, to compare its jobs with the checked-out one.",
    )
    parser.add_argument(
        "--macos-workflow-base",
        type=Path,
        help="The base revision of ci-macos.yml; edits outside its Release jobs skip the Release build.",
    )
    parser.add_argument(
        "--test-registry-base",
        type=Path,
        help="Base test registry (a file, or a directory with the base's tests/ registry files); "
             "Linux-only entry changes do not select native CI.",
    )
    parser.add_argument(
        "--files-from",
        type=Path,
        help="Read changed files from this newline-delimited file instead of git.",
    )
    return parser.parse_args(argv)


def main(argv: list[str]) -> int:
    args = parse_args(argv)

    if args.event_name not in {"pull_request", "merge_group"}:
        areas = ChangeAreas.all()
        print(f"Non-PR event '{args.event_name or 'unknown'}'; running all CI areas.")
        write_outputs(areas, args.github_output)
        print("Resolved areas: " + " ".join(areas.as_output_lines()))
        emit_plan(plan_line("post_merge_event", []))
        return 0

    files: list[str] = []
    fallbacks: list[tuple[str, str]] = []
    reason = ""
    try:
        if args.files_from:
            files = args.files_from.read_text(encoding="utf-8").splitlines()
        else:
            if not args.base_sha or not args.head_sha:
                raise RuntimeError("pull_request event is missing base/head SHA")
            files = changed_files(args.base_sha, args.head_sha)
        if files:
            areas = classify_files(
                files,
                ci_workflow_areas=load_ci_workflow_areas(args.ci_workflow_base),
                macos_workflow_areas=load_macos_workflow_areas(args.macos_workflow_base),
                test_registry_linux_only=test_registry_linux_only(args.test_registry_base),
                fallbacks=fallbacks,
            )
        else:
            areas = ChangeAreas.all()
            reason = "empty_diff"
            print("PR diff is empty; running all CI areas.")
    except Exception as error:
        areas = ChangeAreas.all()
        reason = "classify_error"
        print(f"Could not classify diff, running all CI areas: {error}", file=sys.stderr)

    if files:
        print("Changed files:")
        for path in files:
            print(path)
    else:
        print("Changed files: (none)")

    write_outputs(areas, args.github_output)
    print("Resolved areas: " + " ".join(areas.as_output_lines()))
    emit_plan(plan_line(reason, fallbacks))
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
