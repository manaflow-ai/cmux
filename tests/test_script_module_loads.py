#!/usr/bin/env python3
"""One module object per script, whichever test loads it first.

tests/test_ci_change_areas.py loaded scripts/ci/cmux_next_route.py by path and put that second module object in
sys.modules. Run in one pytest process after it, test_cmux_next_route.py's LinuxLaneTests imported the copy and
patched SWIFT_JOB_INPUTS there, while route() (imported when pytest collected the file) read the first object, so
test_a_linux_guard_test_a_mac_tier_reads_keeps_its_tier failed only in a shared process.

The class: a test loads a file by path (importlib's spec_from_file_location, SourceFileLoader, imp.load_source,
runpy.run_path or run_module) while another test imports the same file by name. Two module objects then exist for
one file, and a patch of one is not seen through the other. A test imports such a file by name instead (after
putting its folder on sys.path), which returns the module sys.modules already holds.

Three checks:
- No test loads by path a repository file that some test imports by name (static, every test file).
- Importing the test files that share script modules, forward and reversed, leaves one module object per file.
- The polluter and the test it broke pass together in both orders, in one process.
"""
from __future__ import annotations

import ast
import collections
import concurrent.futures
import importlib.util
import json
import math
import multiprocessing
import os
import re
import subprocess
import sys
import tempfile
import textwrap
import threading
import time
import unicodedata
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
LOADERS = {"spec_from_file_location", "SourceFileLoader", "load_source", "run_path", "run_module"}
IDENTIFIER = re.compile(r"[A-Za-z_]\w*")

# Test helpers loaded by path in each test file on purpose and never registered: `python3 -I` puts no folder on
# sys.path (tests/git_fixture_env.py, tests/process_gone.py, tests/guard_child_env.py, and tests/git_history.py and
# tests/known_red.py, whose docstrings say "Load this module by path, never `import ...`").
PRIVATE_COPIES = {"git_fixture_env", "process_gone", "guard_child_env", "git_history", "known_red"}

# Path loads this check found when it was widened to scripts' imports and to files more than one test loads, left
# to convert (the nine that made a second object at runtime are converted). Shrink-only: an entry that is no longer
# a finding fails the check, so remove it with the conversion; never add one.
LEFT = "no test in the shared set patches it through the other object yet; convert it to `import` when touched"
ALLOWED: dict[tuple[str, str], str] = {
    ("scripts/cmux-next/tests/test_bench_startup_daemon_build.py", "bench_ab"): LEFT,
    ("scripts/cmux-next/tests/test_perf_completeness.py", "xbench"): LEFT,
    ("scripts/cmux-next/tests/test_tag_teardown.py", "tag_teardown"): LEFT,
    ("scripts/measure/tests/bench-ab.test.py", "bench_ab"): LEFT,
    ("scripts/measure/tests/cu-arena.test.py", "arena"): LEFT,
    ("tests/test_app_crate_licenses.py", "check_app_crate_licenses"): LEFT,
    ("tests/test_app_ffi_release_workflow.py", "next_macos_cascade"): LEFT,
    ("tests/test_app_host_test_products.py", "app_host_test_products"): LEFT,
    ("tests/test_base_red_excuse.py", "cargo_test_verdict"): LEFT,
    ("tests/test_build_metrics.py", "build_metrics"): LEFT,
    ("tests/test_cargo_test_verdict.py", "cargo_test_verdict"): LEFT,
    ("tests/test_ci_owned_warm_state.py", "owned_warm_state"): LEFT,
    ("tests/test_ci_package_lane_suite_skips.py", "test_reds"): LEFT,
    ("tests/test_ci_package_result_reuse.py", "select_package_tests"): LEFT,
    ("tests/test_ci_parallel_artifact_transport.py", "parallel_artifact_download"): LEFT,
    ("tests/test_ci_r2_cache_census.py", "r2_cache_census"): LEFT,
    ("tests/test_ci_rescue_actors.py", "classify_failures"): LEFT,
    ("tests/test_ci_rescue_actors.py", "next_macos_cascade"): LEFT,
    ("tests/test_ci_rescue_actors.py", "pr_runner_pool"): LEFT,
    ("tests/test_ci_runs_on_fallback.py", "nightly_next_launch_smoke"): LEFT,
    ("tests/test_ci_test_touches_diff.py", "test_touches_diff"): LEFT,
    ("tests/test_ci_web_test_failure_census.py", "web_test_failure_census"): LEFT,
    ("tests/test_cloud_pair_proof.py", "cmux_next_cloud_pair_proof"): LEFT,
    ("tests/test_cmux_next_checks_workflow.py", "next_macos_cascade"): LEFT,
    ("tests/test_cmux_next_guardrails_observation.py", "test_cmux_next_guardrails"): LEFT,
    ("tests/test_cmux_next_guardrails_qos.py", "test_cmux_next_guardrails"): LEFT,
    ("tests/test_cmux_next_visual_gate.py", "nightly_next_canary_mode"): LEFT,
    ("tests/test_cmux_tui_tree_handoff.py", "cmux_tui_tree_handoff"): LEFT,
    ("tests/test_fresh_home_launch_smoke.py", "fresh_home_launch_smoke"): LEFT,
    ("tests/test_gh_app_token.py", "prune_nightly_release_assets"): LEFT,
    ("tests/test_gh_pages.py", "gh_pages"): LEFT,
    ("tests/test_hosted_queue_wait.py", "hosted_queue_wait"): LEFT,
    ("tests/test_lan_product_source.py", "node_product_cache"): LEFT,
    ("tests/test_lan_product_source.py", "peer_product_source"): LEFT,
    ("tests/test_nightly_next_artifact_check.py", "verify_appcast_item"): LEFT,
    ("tests/test_nightly_next_canary_mode.py", "nightly_next_canary_mode"): LEFT,
    ("tests/test_nightly_next_feed_rollback.py", "nightly_next_feed_rollback"): LEFT,
    ("tests/test_nightly_next_fix_forward.py", "nightly_next_fix_forward"): LEFT,
    ("tests/test_nightly_next_launch_smoke.py", "nightly_next_feed_rollback"): LEFT,
    ("tests/test_nightly_next_launch_smoke.py", "nightly_next_launch_smoke"): LEFT,
    ("tests/test_nightly_next_launch_smoke.py", "nightly_next_live_feed_check"): LEFT,
    ("tests/test_nightly_next_live_feed_check.py", "nightly_next_live_feed_check"): LEFT,
    ("tests/test_nightly_next_train.py", "nightly_build_runner"): LEFT,
    ("tests/test_nightly_next_train.py", "nightly_next_fix_forward"): LEFT,
    ("tests/test_nightly_next_train.py", "nightly_next_train"): LEFT,
    ("tests/test_nightly_release_notes.py", "nightly_release_notes"): LEFT,
    ("tests/test_nightly_signer_jobs.py", "verify_appcast_item"): LEFT,
    ("tests/test_node_product_cache.py", "node_product_cache"): LEFT,
    ("tests/test_node_product_cache.py", "peer_product_source"): LEFT,
    ("tests/test_prune_nightly_release_assets.py", "prune_nightly_release_assets"): LEFT,
    ("tests/test_publish_nightly_next_r2.py", "nightly_next_feed_rollback"): LEFT,
    ("tests/test_publish_nightly_next_r2.py", "nightly_next_ring"): LEFT,
    # cmux-infra's test, arriving with the overlay (not tracked in cmux): its fix lands in cmux-infra.
    ("tests/test_refuse_stray_workspace_root.py", "refuse_stray_processes"): LEFT,
    ("tests/test_risk_tier.py", "risk_tier"): LEFT,
    ("tests/test_test_reds.py", "test_reds"): LEFT,
    ("tests/test_triage_rules.py", "triage_rules"): LEFT,
    ("tests/test_verification_receipt.py", "verification_receipt"): LEFT,
}


OVERLAY = ".github/actions/ci-infra-lay/action.yml"
OVERLAY_DIR = "scripts/ci/"


def carried(root: Path = ROOT):
    """A predicate on a repository-relative path: is this file one cmux-infra carries (and so this check's to hold)?
    In a cmux checkout (it has the ci-infra-lay action, RFD 0284) that is scripts/ci/**, which each CI job lays from
    ci-stable, plus any file the overlay added that cmux does not track yet. A file cmux tracks outside scripts/ci is
    cmux's own (scripts/cmux-next/tests/*, tests/*): cmux edits it, so a finding there must never fail this
    repository's check. With no lay action (cmux-infra's own tree) every file is carried."""
    if not (root / OVERLAY).is_file():
        return lambda rel: True
    # A git that fails (or answers nothing) must fail this check loudly. Read as "nothing tracked", it held every
    # cmux-owned test to the check and reported dozens of findings that were none (cmux#81507, run 49049269485).
    # A read-only listing of this checkout: a CI job whose user does not own the checkout gets "detected dubious
    # ownership" from git, so the root is named safe for this one call (no hook or config of it runs).
    command = ["git", "-c", f"safe.directory={root}", "-C", str(root), "ls-files", "-z", "--", "tests", "scripts"]
    try:
        done = subprocess.run(command, capture_output=True, text=True)
    except OSError as error:
        raise RuntimeError(f"carried(): cannot run git to list the files cmux tracks: {error}") from error
    if done.returncode != 0:
        raise RuntimeError(f"carried(): `{' '.join(command)}` failed (exit {done.returncode}): {done.stderr.strip()}")
    tracked = {rel for rel in done.stdout.split("\0") if rel}
    if not tracked:
        raise RuntimeError(f"carried(): `{' '.join(command)}` lists no tracked file under tests or scripts in a "
                           "checkout with the ci-infra-lay action: git read the wrong repository or an empty index")
    return lambda rel: rel.startswith(OVERLAY_DIR) or rel not in tracked


def test_files(root: Path = ROOT) -> list[Path]:
    found = set(root.glob("tests/*.py")) | set(root.glob("scripts/**/tests/*.py")) | set(root.glob("scripts/tests/*.py"))
    return sorted(found)


# Files of which a run of the sharing test files, in either order, found two module objects on 2026-12-12 (cmux-ci job
# e8083226099d1a05791bfa38 at 7ed7e4cc14e): they built up while the driver below died at import (a test's
# sys.exit). Shrink-only, like ALLOWED: fix one (its test registers the path load under its import name and reuses
# what sys.modules holds) and remove it here; never add one.
# CI runs this on cmux-infra's scripts/ci and tests (the ci-infra-overlay, which moves with ci-stable), so a scripts/ci
# entry is found in one overlay and not the next: three came from GitHub's run (job 150513707558 at 4a51886e05b) and
# the shrink-only removal below holds only files outside scripts/ci.
TWO_OBJECTS_LEFT = frozenset({
    "scripts/ci/affected_jobs.py",
    "scripts/ci/affected_tests.py",
    "scripts/ci/cargo_test_verdict.py",
    "scripts/ci/check_short_timeouts.py",
    "scripts/ci/ci_steps.py",
    "scripts/ci/cmux_next_fast_gates.py",
    "scripts/ci/cmux_next_pair_e2e.py",
    "scripts/ci/cmux_next_route.py",
    "scripts/ci/cmux_tui_linux_retry_plan.py",
    "scripts/ci/cmux_tui_tree_handoff.py",
    "scripts/ci/compile_preflight.py",
    "scripts/ci/compile_rust_inputs_key.py",
    "scripts/ci/fast_gate_static_checks.py",
    "scripts/ci/fast_gate_webviews_checks.py",
    "scripts/ci/fresh_home_launch_smoke.py",
    "scripts/ci/ios_internal_notes.py",
    "scripts/ci/nightly_interaction_latency.py",
    "scripts/ci/nightly_next_live_feed_check.py",
    "scripts/ci/pr_router.py",
    "scripts/ci/refuse_stray_processes.py",
    "scripts/ci/run_python_test_lane.py",
    "scripts/ci/swiftpm_prefetch_binary_artifacts.py",
    "scripts/ci/test_reds.py",
    "scripts/ci/test_touches_diff.py",
    "scripts/ci/warm-verdict-worker.py",
    "scripts/ci/web_subareas.py",
    "scripts/ci/webviews_affected.py",
    "tests/git_fixture_env.py",
})


BY_NAME = {"import_module", "__import__"}


_SCANS: dict[tuple[str, int, int], tuple] = {}


def _scan_one_for_pool(item: tuple[str, int, int, bool]):
    path_str, mtime_ns, size, ignore_errors = item
    try:
        return (path_str, mtime_ns, size), scan_file(Path(path_str)), None
    except (SyntaxError, UnicodeDecodeError) as err:
        if ignore_errors:
            return (path_str, mtime_ns, size), None, None
        return (path_str, mtime_ns, size), None, err


def _prewarm_scans(paths: list[Path], *, ignore_errors: bool = False) -> None:
    missing: list[tuple[str, int, int, bool]] = []
    for path in paths:
        st = path.stat()
        key = (str(path), st.st_mtime_ns, st.st_size)
        if key not in _SCANS:
            missing.append((key[0], key[1], key[2], ignore_errors))
    if (
        len(missing) < 32
        or sys.modules.get(__name__) is None
        or os.environ.get("TEST_SCRIPT_MODULE_LOADS_SERIAL") == "1"
        or threading.active_count() != 1
        or multiprocessing.current_process().daemon
        or not hasattr(os, "fork")
    ):
        return
    workers = min(_available_cpus(), 8, len(missing))
    if workers <= 1:
        return
    ctx = multiprocessing.get_context("fork")
    with concurrent.futures.ProcessPoolExecutor(max_workers=workers, mp_context=ctx) as pool:
        for key, value, err in pool.map(_scan_one_for_pool, missing, chunksize=8):
            if err is not None:
                raise err
            if value is not None:
                _SCANS[key] = value


def scan(path: Path) -> tuple[set[str], list[tuple[int, str, str]], list[tuple[int, str]]]:
    """scan_file(path), once per file version: three tests walk the same ~1,400 files (about 47 s each on a loaded
    runner, 2026-12-12), so a file's parse is kept by its path, mtime and size. A raise is not kept."""
    st = path.stat()
    key = (str(path), st.st_mtime_ns, st.st_size)
    if key not in _SCANS:
        _SCANS[key] = scan_file(path)
    imported, loads, unread = _SCANS[key]
    return set(imported), list(loads), list(unread)


def scan_file(path: Path) -> tuple[set[str], list[tuple[int, str, str]], list[tuple[int, str]]]:
    """(names the file imports, [(line, loader, stem)] of its path loads of a repository file, [(line, call)] of its
    imports by a name this scan cannot read). An import by name is `import x`, import_module("x") or __import__("x"),
    or a call of the file's own import helper (`def load(name, ...): ... importlib.import_module(name)`) as
    load("x"); any other import_module or __import__ call, or a helper call with a computed name, is unread."""
    source = path.read_text(encoding="utf-8")
    tree = ast.parse(source)
    if not any(name in source for name in _CALL_NAMES) and (
            source.isascii() or not any(name in unicodedata.normalize("NFKC", source) for name in _CALL_NAMES)):
        # Every path load, load helper, import helper and by-name import below starts from a call of one of these
        # names (Python reads identifiers after NFKC). With none in the file, the walks below find its import
        # statements and nothing else (test_the_import_only_scan_matches_the_full_scan): about 7 in 10 files, read at
        # a fraction of the cost of four walks over every expression.
        return set(_import_statements(tree)), [], []
    return _scan_tree(tree)


# Every name scan_file's path loads, helpers and by-name imports start from.
_CALL_NAMES = tuple(sorted(LOADERS | BY_NAME))


def _import_statements(tree: ast.AST) -> frozenset[str]:
    """The top-level names `import` and absolute `from` statements bring in, read from the statement lists alone. An
    import is always a statement, and a statement only ever sits in another statement's (or an except or match case's)
    list, so this finds every one ast.walk() does without visiting the expressions, most of a tree's nodes."""
    imported: set[str] = set()
    pending = [tree]
    while pending:
        node = pending.pop()
        if isinstance(node, ast.Import):
            imported.update(alias.name.split(".")[0] for alias in node.names)
        elif isinstance(node, ast.ImportFrom):
            if node.module and not node.level:
                imported.add(node.module.split(".")[0])
        for _, value in ast.iter_fields(node):
            if isinstance(value, list):
                pending.extend(v for v in value if isinstance(v, (ast.stmt, ast.excepthandler, ast.match_case)))
    return frozenset(imported)


def _scan_tree(tree: ast.AST) -> tuple[set[str], list[tuple[int, str, str]], list[tuple[int, str]]]:
    """scan_file's full reading of a parsed file: single BFS walk, for a file that names a loader or by-name import."""
    imported: set[str] = set()
    assign_nodes: list[tuple[list[ast.expr], ast.AST]] = []
    calls: list[tuple[str, ast.Call]] = []
    functions: list[ast.FunctionDef | ast.AsyncFunctionDef] = []
    has_loader_call = False
    has_by_name_call = False

    for node in ast.walk(tree):
        node_type = type(node)
        if node_type is ast.Import:
            for alias in node.names:
                imported.add(alias.name.split(".")[0])
        elif node_type is ast.ImportFrom:
            if node.module and not node.level:
                imported.add(node.module.split(".")[0])
        elif node_type is ast.Assign:
            assign_nodes.append((node.targets, node.value))
        elif node_type is ast.AnnAssign and node.value is not None:
            assign_nodes.append(([node.target], node.value))
        elif node_type is ast.Call:
            func = node.func
            func_type = type(func)
            called = func.attr if func_type is ast.Attribute else (func.id if func_type is ast.Name else None)
            if called is not None:
                calls.append((called, node))
                if called in LOADERS:
                    has_loader_call = True
                if called in BY_NAME:
                    has_by_name_call = True
        elif node_type in (ast.FunctionDef, ast.AsyncFunctionDef) and node.args.args:
            functions.append(node)

    if not has_loader_call and not has_by_name_call:
        return imported, [], []

    names_cache: dict[int, frozenset[str]] = {}
    py_literal_cache: dict[int, str | None] = {}

    def names(node: ast.AST) -> frozenset[str]:
        key = id(node)
        cached = names_cache.get(key)
        if cached is None:
            cached = frozenset(n.id for n in ast.walk(node) if type(n) is ast.Name)
            names_cache[key] = cached
        return cached

    def direct_py_literal(node: ast.AST) -> str | None:
        key = id(node)
        if key not in py_literal_cache:
            found_lit = None
            for n in ast.walk(node):
                if type(n) is ast.Constant and isinstance(n.value, str) and n.value.endswith(".py"):
                    found_lit = n.value
                    break
            py_literal_cache[key] = found_lit
        return py_literal_cache[key]

    helpers: set[str] = set()
    import_helpers: set[str] = set()
    forwarded: set[int] = set()
    for function in functions:
        first = function.args.args[0].arg
        for n in ast.walk(function):
            if type(n) is not ast.Call:
                continue
            func = n.func
            func_type = type(func)
            called = func.attr if func_type is ast.Attribute else (func.id if func_type is ast.Name else None)
            if has_loader_call and called in LOADERS and first in {name for arg in n.args for name in names(arg)}:
                helpers.add(function.name)
            if has_by_name_call and called in BY_NAME and n.args and type(n.args[0]) is ast.Name and n.args[0].id == first:
                import_helpers.add(function.name)
                forwarded.add(id(n))

    assigns: dict[str, list[ast.AST]] | None = None
    repo_path_names: set[str] | None = None

    def get_assigns() -> dict[str, list[ast.AST]]:
        nonlocal assigns
        if assigns is None:
            assigns = collections.defaultdict(list)
            for targets, value in assign_nodes:
                for target in targets:
                    if type(target) is ast.Name:
                        assigns[target.id].append(value)
        return assigns

    def in_repo(node: ast.AST) -> bool:
        nonlocal repo_path_names
        if repo_path_names is None:
            # Follow assignments backwards from __file__ so each reachable name is visited once,
            # including when multiple assignments or cycles lead to the same path.
            dependents: dict[str, set[str]] = collections.defaultdict(set)
            for target, values in get_assigns().items():
                for value in values:
                    for name in names(value):
                        dependents[name].add(target)
            repo_path_names = {"__file__"}
            pending = collections.deque(repo_path_names)
            while pending:
                for target in dependents[pending.popleft()] - repo_path_names:
                    repo_path_names.add(target)
                    pending.append(target)
        return not repo_path_names.isdisjoint(names(node))

    def file_name(node: ast.AST) -> str | None:
        direct = direct_py_literal(node)
        if direct is not None:
            return direct
        table = get_assigns()
        # Shared visited set makes reachability O(V + E) instead of O(N!) across flat file-wide assigns.
        visited: set[str] = set()
        pending = collections.deque(names(node))
        while pending:
            name = pending.popleft()
            if name in visited:
                continue
            visited.add(name)
            for value in table.get(name, ()):
                found = direct_py_literal(value)
                if found is not None:
                    return found
                for nxt in names(value):
                    if nxt not in visited:
                        pending.append(nxt)
        return None

    def literal(call: ast.Call) -> str | None:
        arg = call.args[0] if call.args else None
        if type(arg) is ast.Constant and isinstance(arg.value, str) and arg.value:
            return arg.value.split(".")[0]
        return None

    unread: list[tuple[int, str]] = []
    loads: list[tuple[int, str, str]] = []
    for called, node in calls:
        if called in BY_NAME or called in import_helpers:
            name = literal(node)
            if name:
                imported.add(name)
            elif id(node) not in forwarded:
                unread.append((node.lineno, f"{called}()"))
            if called in BY_NAME:
                continue
        if called in helpers and node.args and type(node.args[0]) is ast.Constant \
                and isinstance(node.args[0].value, str) and IDENTIFIER.fullmatch(node.args[0].value):
            loads.append((node.lineno, f"{called}()", node.args[0].value))
            continue
        if called not in LOADERS:
            continue
        if called == "run_module":
            if node.args and type(node.args[0]) is ast.Constant:
                loads.append((node.lineno, called, str(node.args[0].value).split(".")[0]))
            continue
        target = node.args[0] if called == "run_path" else (node.args[1] if len(node.args) > 1 else None)
        if target is None:
            continue
        name = file_name(target)
        if name and in_repo(target) and IDENTIFIER.fullmatch(Path(name).stem):
            loads.append((node.lineno, called, Path(name).stem))
    return imported, loads, unread


def two_object_loads(root: Path = ROOT) -> tuple[list[str], dict[str, set[str]], dict[str, set[str]]]:
    """Path loads of a repository module that something else also reaches: a test or a script imports it by name,
    or another test file loads it by path too. Each makes a second module object for one file. Returns the findings
    (less PRIVATE_COPIES), plus who among the tests imports and who loads each module."""
    # Only a stem that names one repository file: run.py, publish.py and driver.py each name several, and which one
    # a by-name import reaches depends on the importer's folder.
    stems = collections.Counter(p.stem for p in [*root.glob("scripts/**/*.py"), *root.glob("tests/*.py")])
    modules = {stem for stem, count in stems.items() if count == 1}
    importers: dict[str, set[str]] = collections.defaultdict(set)
    loaders: dict[str, list[tuple[str, int, str]]] = collections.defaultdict(list)
    unread: list[str] = []
    tests = test_files(root)
    scripts = sorted(set(root.glob("scripts/**/*.py")) - set(tests))
    _prewarm_scans(tests, ignore_errors=False)
    _prewarm_scans(scripts, ignore_errors=True)
    for path in tests:
        rel = path.relative_to(root).as_posix()
        imported, loads, unknown = scan(path)
        unread.extend(f"{rel}:{line}: {called} imports a module by a name this check cannot read, so it cannot tell "
                      "which files share it. Pass a literal name (to import_module or the file's own load helper)."
                      for line, called in unknown)
        for name in imported:
            importers[name].add(rel)
        for line, called, stem in loads:
            loaders[stem].append((rel, line, called))
    # Scripts import their siblings by name, and a test that imports such a script imports them with it.
    script_importers: dict[str, set[str]] = collections.defaultdict(set)
    for path in scripts:
        try:
            imported, _, _ = scan(path)
        except (SyntaxError, UnicodeDecodeError):
            continue
        for name in imported:
            script_importers[name].add(path.relative_to(root).as_posix())
    # Only the files the pin carries are held to this check; cmux's own files still count as importers above, so
    # a carried test that path-loads a module a cmux-owned test imports by name is still a finding.
    is_carried = carried(root)
    findings = [line for line in unread if is_carried(line.split(":", 1)[0])]
    for stem, sites in sorted(loaders.items()):
        if stem not in modules or stem in PRIVATE_COPIES:
            continue
        loading_files = {rel for rel, _, _ in sites}
        for rel, line, called in sites:
            if not is_carried(rel):
                continue
            others = sorted((importers.get(stem, set()) | script_importers.get(stem, set())) - {rel})
            also_loaded = sorted(loading_files - {rel})
            if others:
                why = f"{', '.join(others[:3])} import it by name"
            elif also_loaded:
                why = f"{', '.join(also_loaded[:3])} load it by path too"
            else:
                continue
            findings.append(f"{rel}:{line}: {called} loads {stem}.py by path, but {why}: two module objects for one "
                            f"file. Put its folder on sys.path and `import {stem}` instead.")
    return findings, importers, {stem: {rel for rel, _, _ in sites} for stem, sites in loaders.items()}


def sharing_test_files(root: Path = ROOT) -> list[str]:
    """Every test file that imports a repository module two or more test files import by name, plus every file that
    loads by path a module some test imports by name. Found from the imports, not from the path loads left, so a file
    whose path load became an import stays covered."""
    _, importers, loaders = two_object_loads(root)
    modules = {p.stem for p in [*root.glob("scripts/**/*.py"), *root.glob("tests/*.py")]}
    shared = {rel for stem, files in importers.items() if stem in modules and len(files) >= 2 for rel in files}
    shared |= {rel for stem in importers if stem in loaders for rel in importers[stem] | loaders[stem]}
    return sorted(rel for rel in shared if (root / rel).is_file())


# Run in a fresh interpreter: imports each test module in the given order, then reports any repository file that
# sys.modules holds a module object of (what `import name` returns) while a test module's globals hold another.
# A test file this host cannot import (one that loads a Mac library) is listed apart and skipped.
# Private copies nothing registers (tests/git_fixture_env.py, loaded by path in each test file by design because
# `python3 -I` puts no folder on sys.path) are no second object of an importable module, so they do not count.
ONE_OBJECT_PER_FILE = textwrap.dedent('''
    import importlib, json, os, sys, types
    root, order = sys.argv[1], json.loads(sys.argv[2])
    for folder in {os.path.dirname(os.path.join(root, rel)) for rel in order}:
        sys.path.insert(0, folder)
    loaded, unimportable = [], {}
    for rel in order:
        try:
            loaded.append(importlib.import_module(os.path.basename(rel)[:-3]))
        except (Exception, SystemExit) as error:  # a test that needs a Mac library (bench_launch's libproc) cannot
            # import here. A test that exits at import is recorded too, not left to end this driver with exit 1 and
            # empty stderr (2026-12-12: tests/test_nightly_deltas_keyless_prebuild.py's sys.exit(1) did).
            unimportable[rel] = type(error).__name__ + ": " + str(error)[:200]
    def file_of(module):
        path = getattr(module, "__file__", None)
        real = os.path.realpath(path) if path else ""
        return real if real.startswith(os.path.realpath(root) + os.sep) else None
    registered = {}
    for name, module in list(sys.modules.items()):
        if isinstance(module, types.ModuleType) and file_of(module):
            registered.setdefault(file_of(module), {})[id(module)] = name
    held = {}
    for test in loaded:
        for value in vars(test).values():
            if isinstance(value, types.ModuleType) and file_of(value) in registered:
                held.setdefault(file_of(value), {})[id(value)] = test.__name__ + "." + value.__name__
    two = {}
    for path, objects in registered.items():
        every = {**held.get(path, {}), **objects}
        if len(every) > 1:
            two[os.path.relpath(path, root)] = sorted(every.values())
    print(json.dumps({"two": two, "unimportable": unimportable}))
''')

# Run in a fresh interpreter: imports each test module in the given order and reports, per file, every sys.modules
# entry named after a repository module (a stem from argv[3]) that its import added or replaced with a stub (None, a
# SimpleNamespace, a bare ModuleType with no spec or file), a None entry too: absent before is not None before. A stub left there is what the next test's `import name`
# gets instead of the real module.
STUBS_LEFT = textwrap.dedent('''
    import importlib, json, os, sys, types
    root = sys.argv[1]
    if len(sys.argv) >= 4:
        order, stems = json.loads(sys.argv[2]), set(json.loads(sys.argv[3]))
    else:
        payload = json.loads(sys.stdin.read())
        order, stems = payload["order"], set(payload["stems"])
    def real(module):
        return isinstance(module, types.ModuleType) and (
            getattr(module, "__spec__", None) is not None or getattr(module, "__file__", None))
    left, unimportable = {}, {}
    MISSING = object()  # a name absent before the import: `.get()`'s None would match a stored None entry
    for rel in order:
        folder = os.path.dirname(os.path.join(root, rel))
        if folder not in sys.path:
            sys.path.insert(0, folder)
        before = dict(sys.modules)
        try:
            importlib.import_module(os.path.basename(rel)[:-3])
        except BaseException as error:  # a test that needs a Mac library cannot import here
            unimportable[rel] = type(error).__name__ + ": " + str(error)[:200]
        names = sorted(name for name, module in sys.modules.items()
                       if name in stems and before.get(name, MISSING) is not module and not real(module))
        if names:
            left[rel] = names
    print(json.dumps({"left": left, "unimportable": unimportable}))
''')

# A test file that stubs a module others import for real must take its stub back out (#41653 review).
STUB_POLLUTER, STUB_VICTIM = "test_perf_completeness", "test_teardown_clone_cleanup"
STUB_SUITES = ROOT / "scripts/cmux-next/tests"


def stubbing_test_files(root: Path = ROOT) -> list[str]:
    """Every test file whose source writes to sys.modules: the ones that can leave a stub there."""
    found = set(test_files(root)) | set(root.glob("scripts/**/test_*.py"))
    return sorted(p.relative_to(root).as_posix() for p in found if "sys.modules" in p.read_text(encoding="utf-8"))


POLLUTER = "tests/test_ci_change_areas.py::test_cmux_next_does_not_run_full_suite_for_unrelated_packages"
VICTIM = "tests/test_cmux_next_route.py::LinuxLaneTests::test_a_linux_guard_test_a_mac_tier_reads_keeps_its_tier"


EXIT_CALLS = {"sys.exit", "exit", "quit", "os._exit", "SystemExit"}


_EXIT_HINT_TOKENS = ("exit", "quit", "SystemExit")
_EXIT_BARE_NAMES = frozenset({"exit", "quit", "SystemExit"})
_EXIT_ATTR_PAIRS = frozenset({("sys", "exit"), ("os", "_exit")})


def _is_exit_call(func: ast.AST) -> bool:
    ft = type(func)
    if ft is ast.Name:
        return func.id in _EXIT_BARE_NAMES
    if ft is ast.Attribute and type(func.value) is ast.Name:
        return (func.value.id, func.attr) in _EXIT_ATTR_PAIRS
    return False


def exits_at_import(root: Path = ROOT) -> list[str]:
    """Test files with a top-level statement (outside a def, a class and `if __name__ == "__main__"`) that can end
    the process: imported by the driver below, one exits the whole run. Its checks may pass on cmux's tree and fail on
    the ci-infra overlay's scripts/ci, so the source is read, not the run."""

    def ends(node) -> bool:
        stack = [node]
        while stack:
            x = stack.pop()
            xt = type(x)
            if xt in (ast.FunctionDef, ast.AsyncFunctionDef, ast.Lambda, ast.ClassDef):
                continue
            if xt is ast.Call and _is_exit_call(x.func):
                return True
            if xt is ast.Raise and x.exc is not None and "SystemExit" in ast.unparse(x.exc):
                return True
            stack.extend(ast.iter_child_nodes(x))
        return False

    found = []
    for path in sorted(set(test_files(root)) | set(root.glob("scripts/**/tests/*.py"))):
        try:
            source = path.read_text(encoding="utf-8")
        except UnicodeDecodeError:
            continue
        if not any(tok in source for tok in _EXIT_HINT_TOKENS) and source.isascii():
            continue
        try:
            tree = ast.parse(source)
        except SyntaxError:
            continue
        for node in tree.body:
            if type(node) in (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef, ast.Import, ast.ImportFrom):
                continue
            if type(node) is ast.If and "__name__" in ast.unparse(node.test):
                continue
            if ends(node):
                found.append(f"{path.relative_to(root).as_posix()}:{node.lineno}")
                break
    return found


class ScriptModuleLoadTests(unittest.TestCase):
    def test_no_test_file_can_exit_at_import(self):
        """The detector for the driver's silent exit 1 (2026-12-12): a script-style test exits only under __main__."""
        self.assertEqual(exits_at_import(), [], "put the verdict (sys.exit) under `if __name__ == \"__main__\":`")

        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "tests").mkdir()
            (root / "tests/test_a.py").write_text("import sys\nfailures = [1]\nif failures:\n    sys.exit(1)\n")
            (root / "tests/test_b.py").write_text("import sys\nif __name__ == '__main__':\n    sys.exit(1)\n"
                                                 "def f():\n    sys.exit(1)\n")
            self.assertEqual(exits_at_import(root), ["tests/test_a.py:3"])

    def test_no_test_loads_by_path_a_file_another_test_imports_by_name(self):
        findings, _, _ = two_object_loads()
        unread = [finding for finding in findings if " loads " not in finding]  # never allowed
        found = {(finding.split(":")[0], finding.split(" loads ", 1)[1].split(".py by path")[0]): finding
                 for finding in findings if " loads " in finding}
        new = sorted([*unread, *(finding for key, finding in found.items() if key not in ALLOWED)])
        self.assertEqual(new, [], "\n" + "\n".join(new))
        # An entry for a file cmux owns (not in the pin) is not this repository's to hold: its findings are not made.
        is_carried = carried()
        converted = sorted(f"{rel} ({stem})" for rel, stem in ALLOWED if (rel, stem) not in found and is_carried(rel)
                           and (ROOT / rel).is_file())  # an overlay-only test is absent without the overlay
        self.assertEqual(converted, [], "no longer path-loaded: remove from ALLOWED (shrink-only)\n" + "\n".join(converted))

    def test_the_import_only_scan_matches_the_full_scan(self):
        """scan_file skips its walks when no loader, helper or by-name import can be named. Proof that the short path
        loses nothing: on a source with imports nested everywhere a statement can sit, and on a fixed sample of the
        repository's own files, it equals the full reading."""
        nested = textwrap.dedent('''
            import a.b, c as d
            from e.f import g
            from . import rel
            from .h import i
            def f():
                import j
                class K:
                    from l import m
                    def n(self):
                        if x:
                            import o
                        elif y:
                            import p
                        else:
                            import q
            async def r():
                async with s:
                    import t
                async for u in v:
                    import w
            try:
                import aa
            except ImportError:
                import bb
            else:
                import dd
            finally:
                import ee
            try:
                pass
            except* ValueError:
                import cc
            with ff:
                import gg
            for hh in ii:
                import jj
            else:
                import kk
            while ll:
                import mm
            else:
                import nn
            match oo:
                case 1:
                    import pp
                case _:
                    from qq.rr import ss
            value = [z for z in range(3)]
        ''')
        self.assertEqual(_import_statements(ast.parse(nested)),
                         {"a", "c", "e", "j", "l", "o", "p", "q", "t", "w", "aa", "bb", "cc", "dd", "ee", "gg", "jj",
                          "kk", "mm", "nn", "pp", "qq"})
        sources = [nested, "", "x = 1\n", "import importlib\nimportlib.reload(importlib)\n"]
        files = sorted(set(ROOT.glob("tests/*.py")) | set(ROOT.glob("scripts/**/*.py")))
        sources += [path.read_text(encoding="utf-8") for path in files[::max(1, len(files) // 300)]]
        short = 0
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            for index, source in enumerate(sources):
                if any(name in unicodedata.normalize("NFKC", source) for name in _CALL_NAMES):
                    continue
                short += 1
                tree = ast.parse(source)
                imported, loads, unread = _scan_tree(tree)
                self.assertEqual((loads, unread), ([], []), source[:200])
                self.assertEqual(_import_statements(tree), imported, source[:200])
                path = Path(tmp) / f"f{index}.py"
                path.write_text(source, encoding="utf-8")
                self.assertEqual(scan_file(path), (imported, [], []))
        self.assertGreater(short, 100)

    def test_the_scan_finds_the_route_copy_that_broke_linux_lane_tests(self):
        """The detector itself: the polluting load, in a scratch tree, is a finding."""
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "tests").mkdir()
            (root / "tests/test_a.py").write_text(textwrap.dedent('''
                import importlib.util, sys
                from pathlib import Path
                ROOT = Path(__file__).resolve().parents[1]
                def test_copy():
                    spec = importlib.util.spec_from_file_location("cmux_next_route", ROOT / "scripts/ci/cmux_next_route.py")
                    router = importlib.util.module_from_spec(spec)
                    sys.modules[spec.name] = router
                    spec.loader.exec_module(router)
                def test_runpy():
                    import runpy
                    runpy.run_path(str(ROOT / "scripts/ci/cmux_next_route.py"))
                def test_temporary_copy(tmp):
                    spec = importlib.util.spec_from_file_location("cmux_next_route", tmp / "cmux_next_route.py")
            '''))
            (root / "tests/test_b.py").write_text("import cmux_next_route\n")
            (root / "scripts/ci").mkdir(parents=True)
            for name in ("cmux_next_route", "ring", "placement"):
                (root / f"scripts/ci/{name}.py").write_text("")
            # A script imports placement by name; a test loads it through its own helper.
            (root / "scripts/ci/runner.py").write_text("import placement\n")
            (root / "tests/test_c.py").write_text(textwrap.dedent('''
                import importlib.util
                from pathlib import Path
                SCRIPTS = Path(__file__).resolve().parents[1] / "scripts/ci"
                def load(name):
                    spec = importlib.util.spec_from_file_location(name, SCRIPTS / f"{name}.py")
                    module = importlib.util.module_from_spec(spec)
                    spec.loader.exec_module(module)
                    return module
                placement = load("placement")
                ring = importlib.util.spec_from_file_location("ring", SCRIPTS / "ring.py")
            '''))
            # Two test files load ring.py by path, and nothing imports it by name.
            (root / "tests/test_d.py").write_text(
                "import importlib.util\nfrom pathlib import Path\nROOT = Path(__file__).resolve().parents[1]\n"
                "ring = importlib.util.spec_from_file_location(\"ring\", ROOT / \"scripts/ci/ring.py\")\n")
            findings, _, _ = two_object_loads(root)
        route = [f for f in findings if "cmux_next_route.py by path" in f]
        self.assertEqual(len(route), 2, findings)
        self.assertTrue(all(f.startswith("tests/test_a.py:") for f in route), findings)
        self.assertEqual(len([f for f in findings if "load() loads placement.py" in f and "runner.py" in f]), 1, findings)
        self.assertEqual(sorted(f.split(":")[0] for f in findings if "ring.py by path" in f),
                         ["tests/test_c.py", "tests/test_d.py"], findings)
        self.assertEqual(len(findings), 5, findings)

    def test_importing_the_sharing_test_files_in_either_order_leaves_one_module_per_file(self):
        shared = sharing_test_files()
        # The files whose path loads became imports, so a path load put back in any of them is caught here too.
        required = ("tests/test_cmux_next_route.py", "tests/test_ci_change_areas.py",
                    "tests/test_ci_guard_check_isolation.py", "scripts/cmux-next/tests/test_build_names.py")
        for rel in required:
            self.assertIn(rel, shared)
        found: dict[str, list[str]] = {}
        # Both orders at once, each in its own interpreter: one after the other they were the longest single guard
        # file's main cost in CI (about 190 s, 2026-12-12).
        orders = (shared, list(reversed(shared)))
        def _run_one_object(order):
            with tempfile.TemporaryDirectory(prefix="sml-one-obj-") as sub_tmp:
                return subprocess.run([sys.executable, "-c", ONE_OBJECT_PER_FILE, str(ROOT), json.dumps(order)],
                                      cwd=ROOT, capture_output=True, text=True, timeout=600,
                                      env={**os.environ, "PYTHONDONTWRITEBYTECODE": "1", "TMPDIR": sub_tmp})

        with concurrent.futures.ThreadPoolExecutor(len(orders)) as pool:
            runs = [pool.submit(_run_one_object, order) for order in orders]
        for order, run in zip(orders, runs):
            with self.subTest(first=order[0]):
                done = run.result()
                self.assertEqual(done.returncode, 0, done.stdout[-2000:] + done.stderr[-4000:])
                result = json.loads(done.stdout.strip().splitlines()[-1])
                found.update(result["two"])
                new = {path: names for path, names in result["two"].items() if path not in TWO_OBJECTS_LEFT}
                self.assertEqual(new, {}, "a second module object of these files (sys.modules' and a test's): "
                                 "register a path load under the name `import` uses, in sys.modules before "
                                 "exec_module, and reuse the module sys.modules already holds for that file")
                # A shared test that exits at import is no skip: it ended the whole driver until 2026-12-12.
                exits = {rel: why for rel, why in result["unimportable"].items() if why.startswith("SystemExit")}
                self.assertEqual(exits, {}, "run a test file's checks in test functions or under __main__, never "
                                 "at import")
                # Files this host cannot import are skipped, never the ones the check is about, and never most.
                for rel in required:
                    self.assertNotIn(rel, result["unimportable"])
                self.assertLess(len(result["unimportable"]), len(order) // 10, result["unimportable"])
        # Shrink-only: an entry neither order finds any more is removed with its fix.
        fixed = sorted(rel for rel in set(TWO_OBJECTS_LEFT) - set(found) if not rel.startswith("scripts/ci/"))
        self.assertEqual(fixed, [], "fixed: take these out of TWO_OBJECTS_LEFT")

    def test_a_git_that_fails_is_an_error_not_findings(self):
        """cmux#81507: `git ls-files` failing made carried() hold every file, so each cmux-owned path load read as a
        finding. A failed or empty answer is now an error that names git, and the scan makes no findings from it."""
        import tempfile
        from unittest import mock
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / OVERLAY).parent.mkdir(parents=True)
            (root / OVERLAY).write_text("name: lay\n")
            (root / "tests").mkdir()
            (root / "tests/test_user.py").write_text("import ring\n")
            (root / "tests/test_owned.py").write_text(
                "import importlib.util\nfrom pathlib import Path\n"
                "spec = importlib.util.spec_from_file_location(\"ring\", Path(__file__).parents[1] / \"scripts/ring.py\")\n")
            (root / "scripts").mkdir()
            (root / "scripts/ring.py").write_text("")
            failed = subprocess.CompletedProcess(["git"], 128, stdout="", stderr="fatal: detected dubious ownership")
            with mock.patch.object(subprocess, "run", return_value=failed):
                with self.assertRaisesRegex(RuntimeError, "dubious ownership"):
                    carried(root)
                with self.assertRaises(RuntimeError):
                    two_object_loads(root)
            empty = subprocess.CompletedProcess(["git"], 0, stdout="", stderr="")
            with mock.patch.object(subprocess, "run", return_value=empty):
                with self.assertRaisesRegex(RuntimeError, "no tracked file"):
                    carried(root)
            with mock.patch.object(subprocess, "run", side_effect=FileNotFoundError("git")):
                with self.assertRaisesRegex(RuntimeError, "cannot run git"):
                    carried(root)

    def test_a_file_cmux_owns_is_not_held_but_a_carried_or_new_one_is(self):
        """A path load in a file cmux tracks outside scripts/ci (cmux's own) is no finding of this repository; the same
        load in one the overlay added, still is, and scripts/ci itself is carried."""
        import tempfile
        spec = importlib.util.spec_from_file_location("git_fixture_env", Path(__file__).resolve().parent / "git_fixture_env.py")
        git_fixture_env = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(git_fixture_env)
        load = textwrap.dedent('''
            import importlib.util
            from pathlib import Path
            spec = importlib.util.spec_from_file_location("ring", Path(__file__).parents[1] / "scripts/ci/ring.py")
        ''')
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "tests").mkdir()
            (root / "scripts/ci").mkdir(parents=True)
            (root / ".github").mkdir()
            (root / "scripts/ci/ring.py").write_text("")
            (root / "tests/test_user.py").write_text("import ring\n")
            for name in ("test_owned", "test_new"):
                (root / f"tests/{name}.py").write_text(load)
            (root / OVERLAY).parent.mkdir(parents=True)
            (root / OVERLAY).write_text("name: lay\n")
            git_fixture_env.init_repo(root)
            env = git_fixture_env.fixture_env()
            subprocess.run(["git", "add", "tests/test_owned.py", "tests/test_user.py", "scripts/ci/ring.py"],
                           cwd=root, check=True, env=env, capture_output=True)
            findings, _, _ = two_object_loads(root)
            self.assertTrue(carried(root)("scripts/ci/ring.py"))
        self.assertEqual(sorted(f.split(":")[0] for f in findings), ["tests/test_new.py"], findings)

    def test_files_importing_through_a_load_helper_are_in_the_sharing_set(self):
        """#41653 review: `def load(name): ... return importlib.import_module(name)` called as load("procs") is an
        import by name, so the files that do it share their modules; an import by a name scan() cannot read fails."""
        shared = sharing_test_files()
        for rel in ("tests/test_ci_route_refusal_detail.py", "tests/test_gh_call_log.py",
                    "scripts/cmux-next/tests/test_teardown_clone_cleanup.py"):
            self.assertIn(rel, shared)
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "tests").mkdir()
            (root / "scripts/ci").mkdir(parents=True)
            (root / "scripts/ci/ring.py").write_text("")
            (root / "tests/test_a.py").write_text(textwrap.dedent('''
                import importlib, sys
                def load(name, path=None):
                    sys.path.insert(0, "scripts/ci")
                    return importlib.import_module(name)
                ring = load("ring")
            '''))
            (root / "tests/test_b.py").write_text("import ring\n")
            (root / "tests/test_c.py").write_text(textwrap.dedent('''
                import importlib
                NAME = "ri" + "ng"
                ring = importlib.import_module(NAME)
                def go(stem):
                    return __import__(stem.upper())
            '''))
            imported, _, _ = scan(root / "tests/test_a.py")
            self.assertIn("ring", imported)
            self.assertIn("tests/test_a.py", sharing_test_files(root))
            findings, _, _ = two_object_loads(root)
        unread = sorted(f for f in findings if "cannot read" in f)
        self.assertEqual([f.split(":")[:2] for f in unread], [["tests/test_c.py", "4"], ["tests/test_c.py", "6"]], findings)

    def test_no_test_file_leaves_a_stub_module_behind(self):
        """#41653 review: test_perf_completeness.py put an empty `procs` in sys.modules at import and left it, so
        test_teardown_clone_cleanup.py's `import procs` got the stub when it ran later in one process."""
        order = stubbing_test_files()
        for rel in ("scripts/cmux-next/tests/test_perf_completeness.py", "scripts/tests/test_readiness_soak.py",
                    "scripts/cmux-next/test_split_scale_background.py"):
            self.assertIn(rel, order)
        stems = sorted({p.stem for p in [*ROOT.glob("scripts/**/*.py"), *ROOT.glob("tests/*.py")]})
        with tempfile.TemporaryDirectory(prefix="sml-stubs-") as sub_tmp:
            done = subprocess.run([sys.executable, "-c", STUBS_LEFT, str(ROOT)], cwd=ROOT,
                                  input=json.dumps({"order": order, "stems": stems}),
                                  capture_output=True, text=True, timeout=600,
                                  env={**os.environ, "PYTHONDONTWRITEBYTECODE": "1", "TMPDIR": sub_tmp})
        self.assertEqual(done.returncode, 0, done.stderr[-4000:])
        result = json.loads(done.stdout.strip().splitlines()[-1])
        self.assertEqual(result["left"], {}, json.dumps(result, indent=1))
        self.assertNotIn("scripts/cmux-next/tests/test_perf_completeness.py", result["unimportable"])
        self.assertLess(len(result["unimportable"]), len(order) // 4, result["unimportable"])

    def test_a_none_entry_left_in_sys_modules_is_a_stub(self):
        """#41747 review: `sys.modules["ring"] = None` (which makes `import ring` raise) is a stub left behind too, though
        `before.get("ring")` is also None for a name that was absent."""
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "tests").mkdir()
            (root / "tests/test_blocks.py").write_text("import sys\nsys.modules['ring'] = None\n")
            (root / "tests/test_stubs.py").write_text("import sys, types\nsys.modules['hub'] = types.SimpleNamespace()\n")
            (root / "tests/test_clean.py").write_text("import sys\nsys.modules['ring'] = None\ndel sys.modules['ring']\n")
            order = ["tests/test_clean.py", "tests/test_blocks.py", "tests/test_stubs.py"]
            done = subprocess.run([sys.executable, "-c", STUBS_LEFT, str(root), json.dumps(order),
                                   json.dumps(["ring", "hub"])], cwd=root, capture_output=True, text=True, timeout=60)
        self.assertEqual(done.returncode, 0, done.stderr[-2000:])
        result = json.loads(done.stdout.strip().splitlines()[-1])
        self.assertEqual(result["left"], {"tests/test_blocks.py": ["ring"], "tests/test_stubs.py": ["hub"]})

    def test_the_procs_stub_polluter_and_its_victim_pass_in_either_order(self):
        driver = ("import sys, unittest\nsys.path.insert(0, sys.argv[1])\n"
                  "suite = unittest.defaultTestLoader.loadTestsFromNames(sys.argv[2:])\n"
                  "sys.exit(not unittest.TextTestRunner(verbosity=1).run(suite).wasSuccessful())\n")
        orders = ((STUB_POLLUTER, STUB_VICTIM), (STUB_VICTIM, STUB_POLLUTER))
        def _run_procs(order):
            with tempfile.TemporaryDirectory(prefix="sml-procs-") as sub_tmp:
                return subprocess.run([sys.executable, "-c", driver, str(STUB_SUITES), *order],
                                      cwd=ROOT, capture_output=True, text=True, timeout=600,
                                      env={**os.environ, "TMPDIR": sub_tmp})

        with concurrent.futures.ThreadPoolExecutor(len(orders)) as pool:
            runs = [pool.submit(_run_procs, order) for order in orders]
        for order, run in zip(orders, runs):
            with self.subTest(first=order[0]):
                done = run.result()
                self.assertEqual(done.returncode, 0, done.stdout[-2000:] + done.stderr[-4000:])

    @unittest.skipUnless(importlib.util.find_spec("pytest"), "needs pytest")
    def test_the_route_polluter_and_its_victim_pass_in_either_order(self):
        orders = ((POLLUTER, VICTIM), (VICTIM, POLLUTER))
        def _run_route(order):
            with tempfile.TemporaryDirectory(prefix="sml-route-") as sub_tmp:
                return subprocess.run([sys.executable, "-m", "pytest", "-q", "-p", "no:cacheprovider",
                                       "-p", "no:randomly", *order],
                                      cwd=ROOT, capture_output=True, text=True, timeout=600,
                                      env={**os.environ, "TMPDIR": sub_tmp})

        with concurrent.futures.ThreadPoolExecutor(len(orders)) as pool:
            runs = [pool.submit(_run_route, order) for order in orders]
        for order, run in zip(orders, runs):
            with self.subTest(first=order[0]):
                done = run.result()
                self.assertEqual(done.returncode, 0, done.stdout[-4000:] + done.stderr[-2000:])


def _available_cpus() -> int:
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                return max(1, math.ceil(quota / period))
    except OSError:
        pass
    try:
        if hasattr(os, "sched_getaffinity"):
            return max(1, len(os.sched_getaffinity(0)))
    except OSError:
        pass
    return max(1, os.cpu_count() or 1)


_PARALLEL_PRIORITY = {
    "test_importing_the_sharing_test_files_in_either_order_leaves_one_module_per_file": 0,
    "test_the_route_polluter_and_its_victim_pass_in_either_order": 1,
    "test_no_test_file_leaves_a_stub_module_behind": 2,
    "test_the_procs_stub_polluter_and_its_victim_pass_in_either_order": 3,
    "test_no_test_file_can_exit_at_import": 4,
    "test_no_test_loads_by_path_a_file_another_test_imports_by_name": 5,
    "test_the_import_only_scan_matches_the_full_scan": 6,
}


def _run_one_case(item: tuple[str, str]):
    cls_name, method_name = item
    cls = globals()[cls_name]
    result = unittest.TestResult()
    cls(method_name).run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _maybe_run_parallel() -> None:
    if (
        not set(sys.argv[1:]).issubset({"-v", "--verbose"})
        or os.environ.get("TEST_SCRIPT_MODULE_LOADS_SERIAL") == "1"
        or threading.active_count() != 1
        or multiprocessing.current_process().daemon
        or not hasattr(os, "fork")
    ):
        return
    loader = unittest.defaultTestLoader
    work: list[tuple[str, str]] = []
    for name, obj in list(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if obj.__module__ != __name__:
                continue
            for method in loader.getTestCaseNames(obj):
                work.append((name, method))
    workers = min(_available_cpus(), 6, len(work))
    if workers <= 1 or len(work) < 4:
        return
    work.sort(key=lambda item: (_PARALLEL_PRIORITY.get(item[1], 99), item[0], item[1]))
    started = time.monotonic()
    # Pre-warm _SCANS in parallel across a fork pool while single-threaded, then run the
    # subprocess-heavy test methods concurrently via threads (never forking a second pool).
    try:
        two_object_loads()
    except Exception:
        pass
    serial_methods = {"test_a_git_that_fails_is_an_error_not_findings"}
    serial_work = [item for item in work if item[1] in serial_methods]
    parallel_work = [item for item in work if item[1] not in serial_methods]
    total_run = 0
    all_failures: list[tuple[str, str]] = []
    all_errors: list[tuple[str, str]] = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0
    for item in serial_work:
        ran, fails, errs, sk, xf, xp = _run_one_case(item)
        total_run += ran
        all_failures.extend(fails)
        all_errors.extend(errs)
        total_skipped += sk
        total_xfail += xf
        total_xpass += xp
    with concurrent.futures.ThreadPoolExecutor(max_workers=min(workers, len(parallel_work))) as pool:
        for ran, fails, errs, sk, xf, xp in pool.map(_run_one_case, parallel_work):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    elapsed = time.monotonic() - started
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK" if ok else "FAILED")
    if all_failures:
        infos.append(f"failures={len(all_failures)}")
    if all_errors:
        infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
