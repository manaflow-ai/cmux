#!/usr/bin/env python3
"""Classify a PR diff into CI areas that should run."""

from __future__ import annotations

import argparse
import importlib.util
import json
import os
import re
import stat
import subprocess
import sys
import time
from dataclasses import dataclass
from functools import lru_cache
from pathlib import Path
from typing import Iterable, Optional
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded, usable_cpus  # noqa: E402
from ci_source_refs import (  # noqa: E402,F401 - re-exported: callers and tests read them here
    GIT_LOCATION_VARIABLES, _git_env, _WALKABLE_SCRIPT_SUFFIXES, _COMMENT_RE, _without_comments, _parsed_python,
    _names, _LOCALIZATION_SUFFIXES, _MINIFIED_SUFFIXES, _names_script_file, _DATA_FORMAT_SUFFIXES,
    _names_script_path, _without_dotted_uses, _is_assertion, _assertion_only_strings, _OTHER_FILE_SUFFIX_LOOKAHEAD,
    _reaches_directory, _same_stem_files, _file_name_is_shared, _python_imports_or_names_file,
    _sys_path_only_outside_the_repository, _reaches_script, _imported_siblings, _python_names, _PROCESS_MODULES,
    _PROCESS_CALLS, _LOADER_MODULES, _LOADER_CALLS, _LOADER_BUILTINS, _python_file_can_run, _python_can_run,
    _INERT_STDLIB_MODULES, _python_runner_names,
)
from ci_package_closure import (  # noqa: E402,F401 - re-exported: callers and tests read them here
    MACOS_XCODE_PROJECT_PATH, MACOS_PRODUCT_TARGET, _LOCAL_PATH_DEPENDENCY_RE, _LOCAL_PATH_DECLARATION_RE,
    _PACKAGE_PRODUCT_RE, _PBX_OBJECT_RE, _pbx_section, _pbx_objects, _pbx_field, _pbx_reference_id, _pbx_list_ids,
    _gitlink, _repository_relative_directory, _package_manifest, _local_path_dependencies, _native_target,
    _reachable_target_products, macos_ios_package_closure, local_package_closure,
)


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


# Cache token searches within a classification and fail open at its deadline. cmux#62625 repeated
# ~165 whole-tree searches and exceeded the changes job's five-minute timeout.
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
    """Share search results and a deadline across nested walks in one classification."""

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
            _cached_overlay_sources.cache_clear()


def _helper_walk_out_of_time() -> bool:
    return _walk_deadline is not None and time.monotonic() > _walk_deadline


def _helper_walk_time_left() -> Optional[float]:
    return None if _walk_deadline is None else max(0.0, _walk_deadline - time.monotonic())


def _grep_tree(root: Path, tokens: list[str]) -> Optional[subprocess.CompletedProcess]:
    """Search tracked files, stopping at the walk's deadline even during a single search."""
    command = ["git", "-C", str(root), "grep", "-I", "-l", "-F"]
    for token in tokens:
        command += ["-e", token]
    try:
        result = run_bounded(command, capture_output=True, text=True, timeout=_helper_walk_time_left(), env=_git_env())
    except (OSError, subprocess.TimeoutExpired):
        return None
    return result if result.returncode in (0, 1) else None


def _read_overlay_sources(root: Path) -> dict[str, bytes]:
    """Read regular untracked scripts/ci files, including ignored files laid by RFD 0284."""
    inventory = subprocess.run(
        ["git", "-C", str(root), "ls-files", "--others", "-z", "--", "scripts/ci/"],
        capture_output=True, check=True, timeout=_helper_walk_time_left(), env=_git_env(),
    )
    sources = {}
    for relative in map(os.fsdecode, inventory.stdout.split(b"\0")[:-1]):
        if _helper_walk_out_of_time():
            raise subprocess.TimeoutExpired(inventory.args, 0)
        path = root / relative
        if stat.S_ISREG(path.lstat().st_mode):
            data = path.read_bytes()
            if b"\0" not in data[:8000]:  # git grep -I's binary rule
                sources[relative] = data
    return sources


_cached_overlay_sources = lru_cache(maxsize=None)(_read_overlay_sources)


# The index reads the tracked tree once in parallel and checks only candidate files per token. A clean
# worktree keeps its index for the process, a dirty one for a classification. Small and sparse trees grep.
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

    if subprocess.run(["git", "-C", root, "config", "--bool", "core.sparseCheckout"], capture_output=True, text=True,
                      env=_git_env()).stdout.strip() == "true":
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
    """Tracked and overlaid files naming a whole token. `tests/test_foo.py` names the test's own stem."""
    key = (str(root), token)
    if _naming_cache is not None and key in _naming_cache:
        return _naming_cache[key]
    named = _files_naming_uncached(root, token)
    if _naming_cache is not None:
        _naming_cache[key] = named
    return named


def _prefetch_naming(root: Path, tokens: Iterable[str]) -> None:
    """Fill the classification cache with one whole-tree grep for all missing tokens."""
    if _naming_cache is None:
        return
    todo = sorted({token for token in tokens if token and (str(root), token) not in _naming_cache})
    if len(todo) < 2 or not _tree_is_complete(str(root)) or _name_index(str(root)) is not None:
        return
    hits = _search_naming(root, todo, grep_tracked=True)
    if hits is not None:
        _naming_cache.update(((str(root), token), named) for token, named in hits.items())


def _whole_name(token: str) -> "re.Pattern[str]":
    return re.compile(rf"(?<![A-Za-z0-9_-]){re.escape(token)}(?![A-Za-z0-9_-])")


def _search_naming(root: Path, tokens: list[str], *, grep_tracked: bool) -> Optional[dict[str, list[str]]]:
    tracked = []
    if grep_tracked:
        result = _grep_tree(root, tokens)
        if result is None:
            return None
        tracked = result.stdout.splitlines()
    hits: dict[str, list[str]] = {token: [] for token in tokens}
    needles = [(token, os.fsencode(token), _whole_name(token)) for token in tokens]
    try:
        # The tracked index survives clean classifications; ignored overlay contents can change with the same HEAD.
        read_overlay = _cached_overlay_sources if _naming_cache is not None else _read_overlay_sources
        overlay = read_overlay(root)
        for candidate in sorted(set(tracked) | overlay.keys()):
            if _helper_walk_out_of_time():
                return None
            data = overlay[candidate] if candidate in overlay else (root / candidate).read_bytes()
            matched = [(token, pattern) for token, needle, pattern in needles if needle in data]
            if matched:
                source = data.decode("utf-8", errors="replace")
                for token, pattern in matched:
                    if pattern.search(source):
                        hits[token].append(candidate)
    except (OSError, subprocess.SubprocessError):
        return None
    return hits


def _files_naming_uncached(root: Path, token: str) -> Optional[list[str]]:
    if not _tree_is_complete(str(root)):
        return None
    indexed = _indexed_naming(root, token)
    if indexed is None:
        return None
    hits = _search_naming(root, [token], grep_tracked=indexed is _NOT_INDEXED)
    if hits is None:
        return None
    return hits[token] if indexed is _NOT_INDEXED else sorted(set(indexed) | set(hits[token]))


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
    "scripts/ci/ci_source_refs.py",
    "scripts/ci/ci_package_closure.py",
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
    "scripts/ci/cmux_next_rust_inputs.py",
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
    _prefetch_naming(root, [Path(n).stem for n in namers if n.startswith("scripts/") and n.endswith((".sh", ".bash", ".zsh"))])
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

    Walks back from the helper through tracked and overlaid files that run it: a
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
        _prefetch_naming(root, [q for r in referrers if referrer_role(r) == "test" and not is_guard_only_test(r, test_references) and is_unrouted_test(r, test_references) for q in (r, Path(r).stem)] + list(tokens))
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
                    _prefetch_naming(root, [referrer, Path(referrer).stem, *tokens])
                    runners = _files_naming(root, referrer)
                    if runners is None:
                        return every_area(f"could not search for {referrer}")
                    _prefetch_naming(root, [Path(r).stem for r in runners if r.startswith("tests/") and is_unrouted_test(r, test_references)] + [Path(referrer).stem, *tokens])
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

# cmux-tui's warm-target helpers run only on Linux testbox workflows. Keep
# these separate from the guard-only list because their referrer policy is
# different: they may be named by the workflow that invokes them.
LINUX_ONLY_SCRIPTS = frozenset({
    "scripts/blacksmith-testbox-target-prune.sh",
    "scripts/blacksmith-testbox-source-mtimes.py",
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
    if path in LINUX_ONLY_SCRIPTS:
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
