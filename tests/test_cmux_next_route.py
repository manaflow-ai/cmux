#!/usr/bin/env python3
"""cmux-next pull requests run the tiers their change can break, and no fewer.

scripts/ci/cmux_next_route.py reads the committed SwiftPM target graph
(Packages/macOS/CmuxNext/ci-target-graph.json). These cases use the real graph,
so a manifest change that moves a dependency changes what they expect only
through the regenerated graph.
"""

from __future__ import annotations

import fnmatch
import functools
import importlib.util
import io
import json
import multiprocessing
import os
import re
import sys
import threading
import time
import unittest
from unittest import mock
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

from cmux_next_push_attribution import (MAX_COMMENTED_PRS, failed_jobs, bisect_history, last_green,
                                         never_passed, should_comment)  # noqa: E402
import cmux_next_route  # noqa: E402
from cmux_next_route import MAX_PRIORITY_SUITES, outputs, route  # noqa: E402
# The router's dependent-suite shard (cmux-infra cmux/scripts/ci/swift_dependent_suites.py), laid from ci-stable once
# cmux-infra#8667 lands; until then the route keeps the changed suites alone and DependentSuites skips.
DEPENDENT_SHARD = importlib.util.find_spec("swift_dependent_suites") is not None
from cmux_next_route import matches as route_matches  # noqa: E402
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
sys.path.insert(0, str(Path(__file__).resolve().parent))
from cmux_next_step_text import step_run  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

PACKAGE = "Packages/macOS/CmuxNext"
GRAPH = json.loads((ROOT / PACKAGE / "ci-target-graph.json").read_text(encoding="utf-8"))
_WORKFLOW_SAFE_CACHE: dict[Path, dict] = {}
_WORKFLOW_BASE_CACHE: dict[Path, dict] = {}


def _load_workflow_safe(path: Path) -> dict:
    cached = _WORKFLOW_SAFE_CACHE.get(path)
    if cached is None:
        import yaml
        loader = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
        cached = yaml.load(path.read_text(encoding="utf-8"), Loader=loader)
        _WORKFLOW_SAFE_CACHE[path] = cached
    return cached


def _load_workflow_base(path: Path) -> dict:
    cached = _WORKFLOW_BASE_CACHE.get(path)
    if cached is None:
        import yaml
        loader = getattr(yaml, "CBaseLoader", yaml.BaseLoader)
        cached = yaml.load(path.read_text(encoding="utf-8"), Loader=loader)
        _WORKFLOW_BASE_CACHE[path] = cached
    return cached


_ROUTE_CACHES_INSTALLED = False


def _install_route_caches() -> None:
    """Memoize read-only ROOT lookups used repeatedly across test cases (never bypassing mocks or non-ROOT paths)."""
    global _ROUTE_CACHES_INSTALLED
    if _ROUTE_CACHES_INSTALLED:
        return
    _ROUTE_CACHES_INSTALLED = True

    orig_load_graph = cmux_next_route.load_graph
    orig_tree_inputs = cmux_next_route.tree_input_paths
    orig_linux_guards = cmux_next_route.linux_guard_tests
    tree_inputs_cache: list[str] | None = None
    linux_guards_cache: frozenset[str] | None = None
    try:
        import test_execution_registry as _ter
        orig_load_tree = _ter.load_tree
    except Exception:
        _ter = None
        orig_load_tree = None

    def cached_load_graph(root: Path) -> dict:
        if root == ROOT:
            return GRAPH
        return orig_load_graph(root)

    def cached_tree_input_paths(root: Path) -> list[str]:
        nonlocal tree_inputs_cache
        if root == ROOT:
            if tree_inputs_cache is None:
                tree_inputs_cache = orig_tree_inputs(root)
            return list(tree_inputs_cache)
        return orig_tree_inputs(root)

    def cached_linux_guard_tests(root: Path) -> frozenset[str]:
        nonlocal linux_guards_cache
        if root == ROOT and _ter is not None and _ter.load_tree is orig_load_tree:
            if linux_guards_cache is None:
                linux_guards_cache = orig_linux_guards(root)
            return linux_guards_cache
        return orig_linux_guards(root)

    cmux_next_route.load_graph = cached_load_graph
    cmux_next_route.tree_input_paths = cached_tree_input_paths
    cmux_next_route.linux_guard_tests = cached_linux_guard_tests

    if DEPENDENT_SHARD:
        import swift_dependent_suites as _sds
        pkg_root = (ROOT / PACKAGE).resolve()
        orig_swift_text = _sds._swift_text
        orig_top_level = _sds.top_level_types
        orig_pkg_declares = _sds.package_declares
        orig_dependent_suites = _sds.dependent_suites
        swift_text_cache: dict[Path, str | None] = {}
        pkg_declares_cache: dict[frozenset[str], set[str]] = {}
        dep_suites_cache: dict[tuple[tuple[str, ...], frozenset[str], frozenset[str]], list[str]] = {}

        @functools.lru_cache(maxsize=None)
        def _cached_top_level(text: str) -> tuple[frozenset[str], frozenset[str]]:
            decl, ext = orig_top_level(text)
            return frozenset(decl), frozenset(ext)

        def cached_swift_text(path: Path) -> str | None:
            if path in swift_text_cache:
                return swift_text_cache[path]
            try:
                in_pkg = path.resolve().is_relative_to(pkg_root)
            except OSError:
                in_pkg = False
            if in_pkg:
                val = orig_swift_text(path)
                swift_text_cache[path] = val
                return val
            return orig_swift_text(path)

        def cached_top_level_types(text: str) -> tuple[set[str], set[str]]:
            decl, ext = _cached_top_level(text)
            return set(decl), set(ext)

        def cached_package_declares(root: Path, names: set[str]) -> set[str]:
            if root == ROOT:
                key = frozenset(names)
                if key not in pkg_declares_cache:
                    pkg_declares_cache[key] = orig_pkg_declares(root, names)
                return set(pkg_declares_cache[key])
            return orig_pkg_declares(root, names)

        def cached_dependent_suites(root: Path, graph: dict, changed: list[str], tests: set[str],
                                    isolated: frozenset[str] = frozenset()) -> list[str]:
            if root == ROOT and graph is GRAPH:
                key = (tuple(changed), frozenset(tests), isolated)
                if key not in dep_suites_cache:
                    dep_suites_cache[key] = orig_dependent_suites(root, graph, changed, tests, isolated)
                return list(dep_suites_cache[key])
            return orig_dependent_suites(root, graph, changed, tests, isolated)

        _sds._swift_text = cached_swift_text
        _sds.top_level_types = cached_top_level_types
        _sds.package_declares = cached_package_declares
        _sds.dependent_suites = cached_dependent_suites


def _prewarm_route_caches() -> None:
    _install_route_caches()
    cmux_next_route.tree_input_paths(ROOT)
    cmux_next_route.linux_guard_tests(ROOT)
    cmux_next_route.action_export_closure(ROOT)
    _load_workflow_safe(ROOT / ".github/workflows/cmux-next.yml")
    _load_workflow_base(ROOT / ".github/workflows/cmux-next.yml")
    if (ROOT / ".github/workflows/cmux-next-guards.yml").exists():
        _load_workflow_safe(ROOT / ".github/workflows/cmux-next-guards.yml")
    if (ROOT / ".github/workflows/fleet-test-compile.yml").exists():
        _load_workflow_safe(ROOT / ".github/workflows/fleet-test-compile.yml")
    if DEPENDENT_SHARD:
        import swift_dependent_suites as _sds
        for entry in GRAPH["targets"].values():
            if entry.get("kind") == "test" and entry.get("path"):
                target_dir = ROOT / entry["path"]
                if target_dir.is_dir():
                    for src_file in target_dir.rglob("*.swift"):
                        body = _sds._swift_text(src_file)
                        if body is not None:
                            _sds.top_level_types(body)

# #17470 (a new workspace opens on the New Tab page): its own files.
PR_17470 = [
    f"{PACKAGE}/Sources/CmuxNextApp/AgentTabs+Wiring.swift",
    f"{PACKAGE}/Sources/CmuxNextApp/AppActions+Workspaces.swift",
    f"{PACKAGE}/Sources/CmuxNextApp/Handlers/RoomHandlers.swift",
    f"{PACKAGE}/Sources/CmuxNextApp/Windows/WindowManager.swift",
    f"{PACKAGE}/Sources/CmuxNextApp/WorkspaceSpawn.swift",
    f"{PACKAGE}/Tests/CmuxNextAppTests/WorkspaceSpawnFirstTabTests.swift",
]


# A shell `case` arm whose body is empty (`images/*|art/*) ;;`): the paths it lists are named to be ignored.
EMPTY_CASE_ARM = re.compile(r"^[ \t]*[^\n#()]+\)[ \t]*;;[^\n]*$", re.MULTILINE)


# A path under a home folder (`$HOME/.claude/...`, `{home}/.claude/...` in a fixture HOME), not the repository's.
HOME_PATH = re.compile(r"(?:~|\$\{?(?:HOME|home)\}?|\{home\})/[^\s\"'`]*")


def names_path(text: str, pattern: str) -> bool:
    """Whether TEXT names a NO_APP_INPUT PATTERN's path anywhere but an empty `case` arm or under a home folder
    (scripts/cmux-next/migrate-journey-ci.sh seeds a throwaway HOME's `.claude/projects`)."""
    prefix = pattern.removesuffix("*")
    named = re.compile(r"(^|[^A-Za-z0-9_.-])" + re.escape(prefix) + ("" if prefix.endswith("/") else r"\b"))
    return named.search(HOME_PATH.sub(" ", EMPTY_CASE_ARM.sub("", text))) is not None


def call_arguments(text: str, index: int) -> str:
    """The top-level arguments of the call open at INDEX (just inside its parenthesis), up to the parenthesis
    that closes it. String literals ("...", \"\"\"...\"\"\", raw #"..."#) are kept whole at the top level;
    comments (//, nested /* */) and everything inside a nested call, array or closure become spaces, so
    `path:` matches only the target's own argument."""
    out: list[str] = []
    depth = 0
    closers = {"(": ")", "[": "]", "{": "}"}
    while index < len(text):
        if text.startswith("//", index):
            newline = text.find("\n", index)
            index = len(text) if newline < 0 else newline
            continue
        if text.startswith("/*", index):
            nesting, index = 1, index + 2
            while index < len(text) and nesting:
                if text.startswith("/*", index):
                    nesting, index = nesting + 1, index + 2
                elif text.startswith("*/", index):
                    nesting, index = nesting - 1, index + 2
                else:
                    index += 1
            out.append(" ")
            continue
        literal = re.match(r'(#*)("""|")', text[index:])
        if literal:
            hashes, quote = literal.groups()
            close = quote + hashes
            cursor = index + len(literal.group(0))
            while cursor < len(text) and not text.startswith(close, cursor):
                cursor += 2 if (text[cursor] == "\\" and not hashes) else 1
            cursor = min(len(text), cursor + len(close))
            out.append(text[index:cursor] if depth == 0 else " ")
            index = cursor
            continue
        char = text[index]
        if char in closers:
            depth += 1
        elif char in ")]}":
            if depth == 0:
                return "".join(out)
            depth -= 1
        elif depth == 0:
            out.append(char)
        index += 1
    return "".join(out)


def manifest_target_paths() -> set[str]:
    """The path of each target Package.swift declares: its own `path:` when it sets one
    (CmuxNextTestExitTrace lives in Tests/Support), else the SwiftPM default directory."""
    manifest = (ROOT / PACKAGE / "Package.swift").read_text(encoding="utf-8")
    paths = set()
    # Comment lines may sit between `.testTarget(` and `name:` (CmuxScreenKitTests has three).
    for start in re.finditer(r'\.(target|testTarget|executableTarget|plugin)\((?:\s*//[^\n]*)*\s*name:\s*"([^"]+)"', manifest):
        # Only the target's own top-level `path:` argument: the last target in the list must not read one further
        # down (the package dependencies' `.package(path:)` follow it since #24978), nor one in a nested call.
        arguments = call_arguments(manifest, start.end())
        kind, name = start.groups()
        # A target can use .plugin(name:) from a different package. Only a plugin declaration
        # has a capability and owns a local directory.
        if kind == "plugin" and not re.search(r"\bcapability\s*:", arguments):
            continue
        own = re.search(r'\bpath:\s*"([^"]+)"', arguments)
        directory = {"testTarget": "Tests", "plugin": "Plugins"}.get(kind, "Sources")
        path = own.group(1) if own else f"{directory}/{name}"
        paths.add(f"{PACKAGE}/{path}")
    return paths


def tiers(changed: list[str], event: str = "pull_request", labels: frozenset[str] = frozenset()) -> dict[str, str]:
    return outputs(route(ROOT, event, changed, set(labels)))


# The build and packaging scripts outside the Xcode project's build phases: the GhosttyKit fetch, the tagged
# dev-build driver, and the release strip, thin and signing steps.
NATIVE_SCRIPT_SEEDS = (
    "cmux.xcodeproj/project.pbxproj",
    "scripts/ensure-ghosttykit.sh", "scripts/download-prebuilt-ghosttykit.sh",
    "scripts/reload.sh", "scripts/reloads.sh", "scripts/reload2.sh", "scripts/reloadp.sh",
    "scripts/strip-release-bundle.sh", "scripts/write-app-symbol-map.py", "scripts/thin-app-bundle.sh",
    "scripts/sign-cmux-bundle.sh", "scripts/sign-cmux-bundle-helpers.sh",
)
_GLOB_LITERAL = re.compile(r"""["']([A-Za-z0-9_@-]{5,}[A-Za-z0-9_.@-]*\*[A-Za-z0-9_.@*-]*\.[a-z]{2,6})["']""")
_PATH_TOKEN = re.compile(r"[A-Za-z0-9_.@-]*(?:/[A-Za-z0-9_.@-]+)+|[A-Za-z0-9_-]+\.[A-Za-z]{2,6}\b|\b[A-Z][A-Z_]+[A-Z]\b")
_PY_SIBLING_DIR = re.compile(r"""Path\(__file__\)(?:\.resolve\(\))?\.parent\s*/\s*["']([A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*)["']""")
_PY_GLOB = re.compile(r"""\.glob\(\s*["']([^"']*[*?][^"']*)["']\s*\)""")
# Comments, docstrings and messages name files they do not read.
_NOT_A_READ = re.compile(r"^\s*(#|//|\"\"\")|\b(echo|printf|print|warn|die|fail|log)\b[ (]")


# Where a shell line runs or sources a script it names: at the start of a command (after `;`, `&&`, `|`, `$(`,
# a keyword or an opening quote) or as the argument of an interpreter or wrapper.
# `!` negates a command (`if ! "$D/x.sh"`); a `{` opens a group but not `${VAR}`; an interpreter may take flags
# first (`python3 -I x.py`, `bash -euo pipefail x.sh`).
_SHELL_RUN = (r"(?:^|[;&|(`!]|(?<!\$)\{|\b(?:then|do|else|exec|source|env|xcrun|nice|timeout\s+\S+|time)\b|^\s*\."
              r"|\b(?:bash|sh|zsh|python3?)\b(?:\s+-\S+(?:\s+pipefail)?)*)"
              r"\s*(?:[A-Z_]+=\S*\s+)*[\"']?")
_PY_RUN = re.compile(r"\b(?:run|call|check_call|check_output|Popen|execv[pe]?|run_path)\(")


# Files a walked script reads that are not inputs of what it builds, each with why.
NOT_A_BUILD_INPUT = {
    # local-build-cache-preflight.py (reload.sh) hashes it into the SwiftPM cache key: it picks which cache a
    # build restores, never what the build makes.
    "scripts/ci/swiftpm-cache-layout",
    # daemon_capability_needs.py (the bundle step's static capability check) names it in its docstring as
    # its other caller: nightly_fallback_covers.py imports that script, the app build never runs it.
    "scripts/ci/nightly_fallback_covers.py",
    # reload.sh's agent fast path (#77184) runs `hot-verify.py plan` to decide whether a build is needed at all; the
    # build never runs it, so neither it nor what it reads (ci/proof-record/, the look scripts) is a build input.
    "scripts/cmux-next/hot-verify.py",
    # cmux_next_cas_bound (scripts/cmux-next/lib/compilation-cache.sh, sourced by reload.sh) runs this advisory
    # post-build pruner to keep dead Xcode CAS generations under the disk cap; it never affects what the build makes.
    "scripts/ci/prune-xcode-compilation-cache.py",
    # embed-cef.sh tries apfs_clone.py (clonefile(2)) as a fast-copy optimization before falling back to
    # /bin/cp -cR and ditto; it never changes what the build makes.
    "scripts/ci/apfs_clone.py",
}


def _runs(line: str, token: str, script: str) -> bool:
    """Whether `line` of `script` runs or sources the file `token` names, not only mentions it."""
    if script.endswith(".py"):
        return bool(_PY_RUN.search(line))
    if re.match(r"\s*(?:source|\.)\s", line):
        return True  # a source line names one file, however its path is built (`"$(dirname ...)/lib/x.sh"`)
    return re.search(_SHELL_RUN + r"[^\s\"';|&]*" + re.escape(token) + r"(?![\w./-])", line) is not None


def native_script_reads() -> dict[str, set[str]]:
    """{repository file: the build or packaging files that read it}. Walks the seeds, the scripts the Xcode
    project's phases name, and every script a walked script runs or sources (`bash x.sh`, `"$DIR/x.sh"`,
    `python3 x.py`, a subprocess call), however deep; a read is a path literal outside a
    comment or message that names an existing file, from the root or the script's folder, with or without
    its leading variable (`$SCRIPT_DIR/...`, `$(SRCROOT)/...`)."""
    def resolve(token: str, folder: Path) -> str | None:
        token = token.lstrip("/").removeprefix("./")
        candidates = [token] + ([token.split("/", 1)[1]] if "/" in token else [])
        for candidate in candidates:
            for base in (ROOT, folder):
                path = base / candidate
                if path.is_file():
                    try:
                        return path.resolve().relative_to(ROOT).as_posix()
                    except ValueError:
                        return None
        return None

    reads: dict[str, set[str]] = {}
    seen: set[str] = set()
    pending = list(NATIVE_SCRIPT_SEEDS)
    while pending:
        script = pending.pop()
        # A script listed as no build input is a reader's mention, never walked: what it reads is no build input.
        if script in seen or script in NOT_A_BUILD_INPUT or not (ROOT / script).is_file():
            continue
        seen.add(script)
        project = script.endswith(".pbxproj")
        text = (ROOT / script).read_text(encoding="utf-8", errors="replace")
        lines = text.splitlines() if project else [line for line in text.splitlines() if not _NOT_A_READ.search(line)]
        for line in lines:
            if not project:
                # A glob literal (`directory.glob("swift-exports-*.bin")`) reads every file it matches beside the script.
                for pattern in _GLOB_LITERAL.findall(line):
                    for match in (ROOT / script).parent.rglob(pattern):
                        if match.is_file() and (rel := match.relative_to(ROOT).as_posix()) != script:
                            reads.setdefault(rel, set()).add(script)
            for token in _PATH_TOKEN.findall(line):
                if not project and f"({token})" in line:
                    continue  # a citation in a message: "... (plans/cmux-next/crash-elimination.md)"
                path = resolve(token, (ROOT / script).parent)
                if path is None or path == script:
                    continue
                reads.setdefault(path, set()).add(script)
                runnable = path.endswith((".sh", ".py")) or (path.startswith("scripts/") and "." not in path.rsplit("/", 1)[-1])
                if runnable and (project or _runs(line, token, script)):
                    pending.append(path)
        if script.endswith(".py"):
            code = "\n".join(lines)
            sibling_dirs = [m.group(1) for m in _PY_SIBLING_DIR.finditer(code)]
            globs = [m.group(1) for m in _PY_GLOB.finditer(code)]
            for rel_dir in sibling_dirs:
                directory = (ROOT / script).parent / rel_dir
                if not directory.is_dir():
                    continue
                for pattern in globs:
                    for match in sorted(directory.glob(pattern)):
                        if not match.is_file():
                            continue
                        try:
                            rel = match.resolve().relative_to(ROOT).as_posix()
                        except ValueError:
                            continue
                        if rel != script:
                            reads.setdefault(rel, set()).add(script)
    return reads


def graph_dependencies(name: str) -> set[str]:
    """Every target `name` depends on, directly or not, read straight from the graph."""
    found: set[str] = set()
    pending = list(GRAPH["targets"][name]["targets"])
    while pending:
        dependency = pending.pop()
        if dependency not in found:
            found.add(dependency)
            pending.extend(GRAPH["targets"][dependency]["targets"])
    return found


def graph_dependents(changed_targets: set[str]) -> set[str]:
    """The test targets a change to `changed_targets` can break: each test target that is
    one of them or depends on one of them. Expectations come from the regenerated graph,
    so a new target or dependency (#22683's CmuxNextChiefViewsTests) moves them with it."""
    return {
        name for name, target in GRAPH["targets"].items()
        if target["kind"] == "test" and (name in changed_targets or graph_dependencies(name) & changed_targets)
    }


def graph_readers(path: str) -> set[str]:
    """The test targets whose sources name `path` (the graph's `reads`; a trailing / is a directory)."""
    return {
        name for name, target in GRAPH["targets"].items()
        if target["kind"] == "test" and any(route_matches(path, read) for read in target.get("reads", []))
    }


class GraphCoversThePackage(unittest.TestCase):
    """The graph names every target directory, so no source falls through it."""

    def test_every_source_and_test_directory_is_a_target(self):
        paths = {target["path"] for target in GRAPH["targets"].values() if target["path"]}
        # The graph is bot-only (#21946): a pull request that adds a target to the
        # manifest cannot add it to the graph, and the base autofix regenerates the
        # graph after the merge. Such a pull request routes every tier, so a target
        # the manifest declares is covered until then. A directory the manifest does
        # not declare still fails.
        declared = manifest_target_paths()
        for kind in ("Sources", "Tests", "Plugins"):
            for directory in sorted((ROOT / PACKAGE / kind).iterdir()):
                # A folder with no Swift sources (a fixture another language reads) is not a target.
                if directory.is_dir() and any(directory.rglob("*.swift")):
                    with self.subTest(directory=directory.name):
                        path = f"{PACKAGE}/{kind}/{directory.name}"
                        if path not in paths and path in declared:
                            continue
                        self.assertIn(path, paths)

    def test_the_manifest_reader_finds_the_graph_targets(self):
        """The allowance above reads target names from the manifest text; it must see every
        graph target whose directory still exists, or it could let a stray directory through."""
        declared = manifest_target_paths()
        for name, target in GRAPH["targets"].items():
            directory = ROOT / target["path"] if target["path"] else None
            # A folder with no Swift sources left (a fixture another language reads) is not a
            # target, as above: a deleted target's leftover fixture waits for the graph's regeneration.
            if directory and directory.is_dir() and any(directory.rglob("*.swift")):
                with self.subTest(target=name):
                    self.assertIn(target["path"], declared)

    def test_dependencies_name_known_targets_and_packages(self):
        for name, target in GRAPH["targets"].items():
            with self.subTest(target=name):
                self.assertLessEqual(set(target["targets"]), set(GRAPH["targets"]))
                self.assertLessEqual(set(target["packages"]), set(GRAPH["packages"]))


class ManifestReader(unittest.TestCase):
    def test_only_plugin_declarations_own_local_paths(self):
        manifest = (
            '.target(name: "Tool", plugins: [.plugin(name: "External", package: "Tools")]),'
            '.plugin(name: "Policy", capability: .buildTool(), path: "Plugins/MyPolicy")'
        )
        with mock.patch.object(Path, "read_text", return_value=manifest):
            self.assertEqual(manifest_target_paths(), {f"{PACKAGE}/Sources/Tool", f"{PACKAGE}/Plugins/MyPolicy"})

    def path_of(self, manifest: str) -> str | None:
        start = re.search(r'\.target\(\s*name:\s*"T"', manifest)
        own = re.search(r'\bpath:\s*"([^"]+)"', call_arguments(manifest, start.end()))
        return own.group(1) if own else None

    def test_a_path_after_the_call_is_not_the_target_s(self):
        self.assertIsNone(self.path_of('.target(name: "T", dependencies: ["A"])\n] + [x]\n.package(path: "../Other")'))

    def test_the_target_s_own_path_is_read(self):
        self.assertEqual(self.path_of('.target(name: "T", path: "Tests/Support/T")'), "Tests/Support/T")

    def test_a_nested_path_argument_is_not_the_target_s(self):
        self.assertEqual(self.path_of('.target(name: "T", resources: [helper(path: "Nested")], path: "Actual")'), "Actual")
        self.assertIsNone(self.path_of('.target(name: "T", resources: [.copy(path: "Nested")])'))

    def test_parentheses_in_strings_and_comments_do_not_end_the_call(self):
        manifest = ('.target(name: "T", /* ) /* nested ) */ ) */ swiftSettings: [.define("A)")],\n'
                    '  // a comment )\n  exclude: [#"raw ) \\"#, """\n  ) multi\n  """], path: "Real")\n'
                    '.package(path: "../Other")')
        self.assertEqual(self.path_of(manifest), "Real")


class GraphGenerator(unittest.TestCase):
    def test_a_literal_too_long_for_a_path_is_not_a_read(self):
        """macOS stat fails with ENAMETOOLONG on a base64 certificate in a test (run 37411671734)."""
        import importlib.util
        import tempfile
        spec = importlib.util.spec_from_file_location("ci_target_graph", ROOT / "scripts/cmux-next/ci-target-graph.py")
        generator = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(generator)
        # Inside the checkout: reads are repository paths.
        with tempfile.TemporaryDirectory(dir=ROOT) as directory:
            source = Path(directory) / "CertTests.swift"
            source.write_text('let pem = "MIIC' + "A" * 300 + '/b"\nlet plan = "plans/cmux-next/actions.md"\n', encoding="utf-8")
            real_exists = Path.exists

            def exists(path, *args, **kwargs):
                # Python 3.13 (the minis) raises here; 3.14 returns False.
                if any(len(part) > 255 for part in path.parts):
                    raise OSError(63, "File name too long", str(path))
                return real_exists(path, *args, **kwargs)

            with mock.patch.object(Path, "exists", exists):
                self.assertEqual(generator.literal_reads(Path(directory)), ["plans/cmux-next/actions.md"])


class CefShimInputs(unittest.TestCase):
    """cef_shim: what only scripts/cmux-next/build-cef-shim.sh compiles (CEF_SHIM_INPUTS). #66874 merged a shim that
    did not compile with the fleet's app compile green; the nightly was the first thing to compile it."""

    def test_a_shim_compile_input_asks_for_the_mac_release_compile(self):
        for changed in ([f"{PACKAGE}/CEFShim/src/shim_history_actor.mm"], [f"{PACKAGE}/CEFShim/src/download_state.h"],
                        [f"{PACKAGE}/Sources/CmuxNextBrowser/CEF/Shim/cmux_cef_shim.h"],
                        ["scripts/cmux-next/build-cef-shim.sh"], ["scripts/cmux-next/cef-manifest.json"]):
            for labels in (set(), {"full-ci"}):
                with self.subTest(changed=changed, labels=labels):
                    values = outputs(route(ROOT, "pull_request", changed, labels))
                    self.assertEqual((values["cef_shim"], values["mac_release"], values["native"], values["macos"]),
                                     ("true", "true", "true", "true"))

    def test_nothing_else_sets_it(self):
        for changed in ([f"{PACKAGE}/CEFShim/tests/download_state_test.cpp"], [f"{PACKAGE}/Package.swift"],
                        [f"{PACKAGE}/Sources/CmuxNextBrowser/CEF/CEFShimABI.swift"], ["scripts/cmux-next/ensure-cef.sh"],
                        ["webviews/src/main.tsx"]):
            with self.subTest(changed=changed):
                self.assertEqual(outputs(route(ROOT, "pull_request", changed, set()))["cef_shim"], "false")
        # The push run is as it was: its Release compile path does not read this.
        self.assertEqual(outputs(route(ROOT, "push", [f"{PACKAGE}/CEFShim/src/shim_history_actor.mm"], set()))["cef_shim"],
                         "false")


class MacReleaseInputs(unittest.TestCase):
    """mac_release: what the Mac Release compile (the package through xcodebuild) sees and the fleet SwiftPM compile check does not."""

    def test_package_sources_stay_on_the_compile_check(self):
        for changed in ([f"{PACKAGE}/Sources/CmuxNextApp/WorkspaceSpawn.swift"],
                        [f"{PACKAGE}/Sources/CmuxNextApp/Resources/Localizable.xcstrings"],
                        # The Xcode app target is not in this compile (the scheme compile builds it).
                        ["App/main.swift"], ["cmux.xcodeproj/project.pbxproj"]):
            with self.subTest(changed=changed):
                self.assertEqual(outputs(route(ROOT, "pull_request", changed, set()))["mac_release"], "false")

    def test_inputs_only_xcodebuild_sees_need_the_mac(self):
        for changed in ([f"{PACKAGE}/Package.swift"], [f"{PACKAGE}/Package.resolved"],
                        ["Packages/Shared/CmuxTheme/Package.swift"], [f"{PACKAGE}/Sources/CmuxNextApp/Info.plist"],
                        [f"{PACKAGE}/Sources/CmuxNextApp/Resources/Media.xcassets/Contents.json"],
                        ["scripts/ci/xcode-pins.txt"], ["scripts/cmux-next/check-release-compile.sh"],
                        ["scripts/cmux-next/lib/fleet-only.sh"], ["scripts/cmux-next/stale-pcm-retry-needed.sh"]):
            with self.subTest(changed=changed):
                self.assertEqual(outputs(route(ROOT, "pull_request", changed, set()))["mac_release"], "true")

    def test_every_tier_includes_it(self):
        self.assertEqual(outputs(route(ROOT, "push", [], set()))["mac_release"], "true")
        source = f"{PACKAGE}/Sources/CmuxNextApp/WorkspaceSpawn.swift"
        self.assertEqual(outputs(route(ROOT, "pull_request", [source], {"full-ci"}))["mac_release"], "true")

    def test_full_ci_runs_it_only_when_the_diff_reaches_an_app_compile(self):
        # ready-to-land adds full-ci; a daemon-Rust- or iOS-only head reaches no app compile, so the PR skips the
        # Release compile and the feat-cmux-next push runs it. The other full-ci tiers stay.
        for changed in (["cmux-tui/crates/acpmux/src/hub/queue.rs"],
                        ["cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileKit/Placeholder.swift"]):
            with self.subTest(changed=changed):
                result = route(ROOT, "pull_request", changed, {"full-ci", "ready-to-land"})
                values = outputs(result)
                self.assertEqual((values["native"], values["mac_release"]), ("false", "false"))
                self.assertEqual((values["full"], values["scheme"], values["swift"]), ("true", "true", "true"))
                self.assertIn(cmux_next_route.FULL_CI_NO_APP_COMPILE_REASON, result.reasons)
        for changed in ([f"{PACKAGE}/Sources/CmuxNextApp/WorkspaceSpawn.swift"], ["webviews/src/main.tsx"],
                        ["scripts/ci/xcode-pins.txt"], ["unplaced/new-input.bin"]):
            with self.subTest(changed=changed):
                values = outputs(route(ROOT, "pull_request", changed, {"full-ci"}))
                self.assertEqual((values["native"], values["mac_release"]), ("true", "true"))
        self.assertEqual(outputs(route(ROOT, "push", ["cmux-tui/crates/acpmux/src/hub/queue.rs"], set()))["mac_release"],
                         "true")


class PullRequestTiers(unittest.TestCase):
    def test_changed_swift_suite_is_prioritized(self):
        result = tiers([f"{PACKAGE}/Tests/CmuxNextAppTests/AgentChatJumpTests.swift"])
        self.assertEqual(result["swift_priority_filter"], r".*(AgentChatJumpTests)\.")

    def test_changed_swift_source_prioritizes_its_matching_suite(self):
        result = tiers([f"{PACKAGE}/Sources/CmuxNextApp/LaunchCleanup.swift"])
        # The changed suite runs; the suites that use LaunchCleanup's declarations run beside it (DependentSuites).
        suites = re.fullmatch(r"\.\*\((.*)\)\\\.", result["swift_priority_filter"]).group(1).split("|")
        self.assertIn("LaunchCleanupTests", suites)

    def test_nested_changed_swift_suite_is_prioritized(self):
        # The changed suite runs; the suites that use WebAuthCallback's types run beside it (DependentSuites).
        self.assertIn("WebAuthCallbackTests",
                      priority_suite_names([f"{PACKAGE}/Sources/CmuxNextPopups/WebAuth/WebAuthCallback.swift"]))

    def test_isolated_suites_are_left_to_their_dedicated_steps(self):
        result = tiers([f"{PACKAGE}/Tests/CmuxNextControlTests/CLISurfaceParityTests.swift"])
        self.assertEqual(result["swift_priority_filter"], "")

    def test_a_diff_past_the_cap_keeps_a_capped_shard(self):
        # On a pull request into feat-cmux-next this shard is every Swift suite the pull request runs, so a diff
        # past the cap keeps the first MAX_PRIORITY_SUITES suites, within the fleet's env bound, and names the rest;
        # before, it ran none at all.
        suites = sorted(path.stem for path in (ROOT / PACKAGE / "Tests/CmuxNextAppTests").glob("*Tests.swift"))
        changed = [f"{PACKAGE}/Tests/CmuxNextAppTests/{name}.swift" for name in suites]
        self.assertGreater(len(changed), MAX_PRIORITY_SUITES)
        result = route(ROOT, "pull_request", changed, set())
        capped = outputs(result)["swift_priority_filter"]
        if not DEPENDENT_SHARD:  # the router before swift_dependent_suites.py: no shard past the cap
            self.assertEqual(capped, "")
            return
        self.assertTrue(capped)
        self.assertLessEqual(capped.count("|") + 1, MAX_PRIORITY_SUITES)
        self.assertLessEqual(len(capped.encode()), 1024)
        self.assertTrue(any("left out" in reason for reason in result.reasons), result.reasons)
        # The changed suites come first, so a shorter diff keeps every one that fits the bounds.
        at_cap = priority_suite_names(changed[:10])
        self.assertLessEqual({name for name in suites[:10]} - cmux_next_route.ISOLATED_PRIORITY_SUITES, at_cap)

    def test_ui_pr_runs_its_own_tests_without_the_daemon(self):
        result = tiers(PR_17470)
        # CmuxNextDesignTests (#39966) scans every app Swift source for SF Symbol names, so any .swift change runs it.
        self.assertEqual(result["swift_targets"], "CmuxNextAppTests CmuxNextDesignTests")
        self.assertEqual(result["daemon"], "false")
        self.assertEqual(result["scheme"], "false")
        # No action or settings export input changed: the generated files job would repeat the base's verdict.
        self.assertEqual(result["generated"], "false")
        self.assertEqual(result["native"], "true")
        self.assertEqual(result["swift_filter"], r"^(CmuxNextAppTests|CmuxNextDesignTests)\.")

    def test_a_shared_module_selects_its_dependents(self):
        path = f"{PACKAGE}/Sources/CmuxNextSidebar/SidebarView.swift"
        result = tiers([path])
        selected = result["swift_targets"].split()
        self.assertEqual(selected, sorted(graph_dependents({"CmuxNextSidebar"}) | graph_readers(path)))
        # CmuxNextDesignTests (#39966) reads every app Swift source (the SF Symbol scan), not the sidebar's module.
        # CmuxNextAppTests, CmuxNextBridgeTests, CmuxNextSidebarTests and CmuxNextWorkspaceNamingTests depend on CmuxNextSidebar.
        for name in ("CmuxNextAppTests", "CmuxNextBridgeTests", "CmuxNextDesignTests", "CmuxNextSidebarTests",
                     "CmuxNextWorkspaceNamingTests"):
            self.assertIn(name, selected)
        self.assertNotIn("CmuxNextDaemonTests", selected)
        self.assertEqual(result["daemon"], "false")

    def test_every_target_selects_the_tests_that_reach_it(self):
        """A source file in any target selects exactly the test targets that are it, depend on
        it, or read the file, so no target in the graph is under- or over-routed."""
        for name, target in sorted(GRAPH["targets"].items()):
            if not target["path"]:
                continue
            path = f"{target['path']}/RouteProbe.swift"
            with self.subTest(target=name):
                result = tiers([path])
                self.assertEqual(result["full"], "false", path)
                self.assertEqual(result["swift_targets"].split(), sorted(graph_dependents({name}) | graph_readers(path)))

    def test_daemon_client_sources_run_the_daemon_tier(self):
        result = tiers([f"{PACKAGE}/Sources/CmuxNextDaemon/Connection/DaemonEndpoint.swift"])
        self.assertEqual(result["daemon"], "true")
        self.assertIn("CmuxNextDaemonTests", result["swift_targets"].split())

    def test_cmux_tui_runs_the_daemon_tier_without_a_mac_compile(self):
        """Rust no Swift compile reads runs the daemon tier only: no fleet Release compile (cmux-next/compile)
        and no scheme compile (#27921, #27815, #28180 held for hours on a compile that changed nothing)."""
        # cmux-app-host is an app FFI input now (cmux-config depends on it), so a daemon-only crate stands in.
        for changed in (["cmux-tui/crates/cmux-tui-core/src/lib.rs"],
                        ["cmux-tui/crates/acpmux/src/peer.rs", "cmux-tui/crates/acpmux/tests/durable_agents.rs"],
                        ["cmux-tui/crates/acpmux/Cargo.toml"]):
            with self.subTest(changed=changed):
                result = tiers(changed)
                self.assertEqual(result["daemon"], "true")
                self.assertEqual(result["native"], "false")
                self.assertEqual(result["scheme"], "false")
                self.assertEqual(result["swift_targets"], "")

    def test_a_path_no_mac_build_reads_runs_no_mac_compile(self):
        """#29013 (the Cloud VM image lock and its web test) waited 80 minutes on the fleet Release
        compile (cmux-next/compile) for a compile its diff could not change."""
        for changed in (["images/cmux-vm/inputs.lock.json", "web/scripts/cmux-vm-image/lock.ts",
                         "web/tests/vm-image-cmux-vm-lock.test.ts"],
                        ["images/cmux-vm/guest/vm-agent.ts"], ["services/conversation-sim/audio.ts"],
                        ["vault/cmd/cmux-vault/main.go"], [".claude/settings.json"], [".coderabbit.yaml"]):
            with self.subTest(changed=changed):
                result = tiers(changed)
                for tier in ("native", "scheme", "macos", "swift", "generated", "daemon"):
                    self.assertEqual(result[tier], "false", tier)

    def test_the_selector_lint_table_runs_no_mac_compile(self):
        """#29032 changed only scripts/cmux-next/objc-selector-table.json, which the crash-class lint
        reads on Linux, and waited on the fleet Release compile."""
        for path in ("scripts/cmux-next/objc-selector-table.json", "scripts/cmux-next/check-objc-selectors.py",
                     "scripts/cmux-next/check-objc-selectors.sh"):
            with self.subTest(path=path):
                result = tiers([path])
                for tier in ("native", "scheme", "macos", "swift", "generated", "daemon"):
                    self.assertEqual(result[tier], "false", tier)

    def test_a_workflow_and_its_script_only_tool_run_no_mac_compile(self):
        """#40575 changed only classic-migration-staging.yml and the classic-migrate .ts it runs with
        bun, and waited on cmux-next/compile, a compile its diff could not change."""
        for changed in (["scripts/cmux-next/classic-migrate/staging-proof.test.ts",
                         "scripts/cmux-next/classic-migrate/staging-proof.ts"],
                        ["scripts/cmux-next/classic-migrate/fixtures/base-cli-ledger.jsonl"],
                        ["scripts/cmux-next/proxy-demo/demo.py"], ["scripts/cmux-next/team-vm-spike/caps.sh"],
                        ["scripts/cmux-next/mac-screen-rd-rig/run.sh"]):
            with self.subTest(changed=changed):
                result = tiers(changed)
                for tier in ("native", "scheme", "macos", "mac_release", "swift", "generated", "daemon"):
                    self.assertEqual(result[tier], "false", tier)

    def test_a_path_no_mac_build_reads_beside_swift_keeps_the_swift_tiers(self):
        swift = f"{PACKAGE}/Sources/CmuxNextDaemon/Connection/DaemonEndpoint.swift"
        mixed, alone = tiers(["images/cmux-vm/inputs.lock.json", swift]), tiers([swift])
        for tier in ("native", "scheme", "macos", "swift", "swift_targets", "generated", "daemon", "mac_release"):
            self.assertEqual(mixed[tier], alone[tier], tier)

    def test_no_app_input_is_named_by_a_build_input(self):
        """NO_APP_INPUT holds only paths no Mac compile reads: no Xcode project, Package.swift or
        scripts/ build script names one. A path that becomes a build input must leave the list."""
        import cmux_next_route as route_module
        inputs = [ROOT / "cmux.xcodeproj/project.pbxproj"]
        inputs += [p for p in ROOT.glob("Packages/**/Package.swift") if ".build" not in p.parts]
        inputs += sorted(ROOT.glob("scripts/*.sh")) + sorted(ROOT.glob("scripts/cmux-next/**/*.sh"))
        inputs += [p for p in ROOT.glob("Packages/macOS/CmuxNext/**/*.sh") if ".build" not in p.parts]
        self.assertGreater(len(inputs), 50)
        for pattern in route_module.NO_APP_INPUT:
            for path in inputs:
                with self.subTest(pattern=pattern, input=str(path.relative_to(ROOT))):
                    self.assertFalse(names_path(path.read_text(encoding="utf-8", errors="replace"), pattern))

    def test_a_path_only_an_empty_case_arm_names_is_not_read(self):
        """swap-binary.sh (#46110) lists paths a swap ignores as empty `case` arms (`images/*) ;;`): naming a path to
        do nothing with it is not reading it. A non-empty arm, or any other mention, still is."""
        ignored = 'case "$p" in\n  .agents/*|tests_v2/*) ;;\n  art/*|images/*) ;;       # not in the app\nesac\n'
        self.assertFalse(names_path(ignored, "images/*"))
        self.assertFalse(names_path(ignored, ".agents/*"))
        self.assertTrue(names_path('case "$p" in\n  images/*) cp -R "$p" "$out" ;;\nesac\n', "images/*"))
        self.assertTrue(names_path("cp -R images/ \"$out\"\n", "images/*"))
        self.assertTrue(names_path('"images/*"\n', "images/*"))

    def test_cmux_tui_a_dev_build_still_bundles_it(self):
        result = tiers(["cmux-tui/crates/acpmux/src/peer.rs"], labels=frozenset({"dev-build"}))
        self.assertEqual(result["scheme"], "true")
        self.assertEqual(result["native"], "false")

    def test_app_ffi_sources_run_the_swift_compiles(self):
        """CCmuxAppFFI links into the app: its crates, and every crate they reach through Cargo path or
        workspace dependencies (check-app-ffi-pin.sh --list-inputs), still run native and scheme."""
        for path in ("cmux-tui/crates/cmux-app-ffi/src/lib.rs", "cmux-tui/crates/cmux-layout-reducer-ffi/src/lib.rs",
                     "cmux-tui/crates/cmux-rd-ffi/src/lib.rs", "cmux-tui/crates/cmux-remote-browser/src/lib.rs",
                     "cmux-tui/rust-toolchain.toml"):
            with self.subTest(path=path):
                result = tiers([path])
                self.assertEqual(result["native"], "true")
                self.assertEqual(result["scheme"], "true")
                # The daemon tier runs the published binaries, which build none of the FFI-only crates; the
                # toolchain builds them all (scripts/ci/affected-jobs.json daemon-test).
                self.assertEqual(result["daemon"], "true" if path.endswith("rust-toolchain.toml") else "false")

    def test_app_ffi_inputs_match_the_pin_check(self):
        """The router's CCmuxAppFFI crates are the ones check-app-ffi-pin.sh derives."""
        import subprocess
        import cmux_next_route as route_module
        listed = subprocess.run(["bash", str(ROOT / "scripts/cmux-next/check-app-ffi-pin.sh"), "--list-inputs"],
                                check=True, capture_output=True, text=True).stdout.split()
        crates = {p + "/" for p in listed if p.startswith("cmux-tui/crates/")}
        self.assertTrue(crates)
        self.assertLessEqual(crates, set(route_module.app_ffi_inputs(ROOT)))

    def test_rust_an_app_scheme_build_phase_reads_runs_the_scheme_compile(self):
        """The diff sidecar and mobile host phases build crates of their own; those still compile the scheme."""
        for path in ("cmux-tui/crates/cmux-git/src/lib.rs", "cmux-tui/crates/cmux-wg/src/lib.rs", "cmux-tui/Cargo.lock"):
            with self.subTest(path=path):
                result = tiers([path])
                self.assertEqual(result["scheme"], "true")
                self.assertEqual(result["native"], "false")

    def test_a_file_a_test_reads_selects_that_test(self):
        # CmuxNextSettingsTests reads the schema. The schema is also a web-bundle input, but
        # no suite reads a built bundle (BundleInputs), so only the targets that read it run.
        import cmux_next_route as route_module
        path = "schemas/settings/settings-schema.json"
        result = tiers([path])
        selected = result["swift_targets"].split()
        # The targets that ship a bundle are pinned here, so dropping one from the router
        # fails this test instead of moving the expectation with it.
        bundles = {"CmuxNextAgentPane", "CmuxNextPages", "CmuxNextAgentActivity"}
        self.assertEqual(set(route_module.BUNDLE_TARGETS), bundles)
        self.assertLessEqual(bundles, set(GRAPH["targets"]))
        self.assertEqual(selected, sorted(graph_readers(path)))
        self.assertIn("CmuxNextSettingsTests", selected)
        for name in ("CmuxNextAppTests", "CmuxNextAgentPaneTests", "CmuxNextDaemonTests", "CmuxNextMobileTests"):
            self.assertNotIn(name, selected)
        self.assertEqual(result["native"], "true", "the compiles still ship the schema's bundles")

    def test_a_local_package_selects_the_targets_that_use_it(self):
        result = tiers(["Packages/Shared/CmuxHomeCore/Sources/CmuxHomeCore/Thread.swift"])
        self.assertIn("CmuxNextAppTests", result["swift_targets"].split())
        self.assertNotIn("CmuxNextDaemonTests", result["swift_targets"].split())

    def test_app_ffi_sources_run_the_pin_check(self):
        """check-app-ffi-pin.sh and the reducer cargo test live in swift test."""
        for path in ("cmux-tui/crates/cmux-layout-reducer/src/lib.rs", "cmux-tui/rust-toolchain.toml",
                     "scripts/cmux-next/build-app-ffi.sh", "cmux-tui/crates/cmux-rd-core/src/lib.rs"):
            with self.subTest(path=path):
                self.assertEqual(tiers([path])["swift"], "true")

    def test_every_routed_input_triggers_the_workflow(self):
        """A path the router acts on but the pull_request paths filter misses never runs."""
        import fnmatch
        import yaml
        workflow = _load_workflow_safe(ROOT / ".github/workflows/cmux-next.yml")
        patterns = workflow[True]["pull_request"]["paths"]
        import cmux_next_route as route_module
        inputs = list(route_module.FULL_INPUTS) + list(route_module.DAEMON_PATHS) + list(route_module.SWIFT_JOB_INPUTS)
        inputs += [p + "x" if p.endswith("/") else p for p in route_module.tree_input_paths(ROOT)]
        for directory in GRAPH["packages"].values():
            inputs.append(directory + "/Sources/x.swift")
        from select_package_tests import input_prefixes, package_dirs
        dirs = package_dirs(ROOT)
        for directory in GRAPH["packages"].values():
            for prefix in input_prefixes(ROOT, Path(directory).name, dirs):
                inputs.append(prefix + "x")
        for target in GRAPH["targets"].values():
            inputs += [read + "x" if read.endswith("/") else read for read in target.get("reads", [])]
        for path in sorted(set(inputs)):
            with self.subTest(path=path):
                self.assertTrue(any(fnmatch.fnmatch(path, pattern.replace("**", "*")) for pattern in patterns), path)

    def test_macos_placement_starts_only_where_a_mac_job_of_a_pull_request_can(self):
        """A feat-cmux-next PR's placement follows its consumers' routes, not the broader `macos` (note-369).

        Every job that needs macos-placement is either gated by a route output the placement clause names, or
        never runs on an unlabeled feat-cmux-next PR's first attempt. A new consumer fails here until the clause
        (and this map) names how it runs."""
        import yaml
        jobs = _load_workflow_base(ROOT / ".github/workflows/cmux-next.yml")["jobs"]
        clause = ("needs.path_route.outputs.macos == 'true' && (github.event_name != 'pull_request'"
                  " || github.event.pull_request.base.ref != 'feat-cmux-next'"
                  " || (contains(github.event.pull_request.labels.*.name, 'full-ci')"
                  " && (github.event.pull_request.base.ref != 'feat-cmux-next'"
                  " || (github.event.action == 'labeled' && github.event.label.name == 'full-ci')"
                  " || (vars.CI_FULL_CI_ONE_SHOT || '1') == '0'))"
                  " || contains(github.event.pull_request.labels.*.name, 'dev-build')"
                  " || needs.path_route.outputs.mac_release == 'true'"
                  " || needs.path_route.outputs.daemon == 'true' && needs.path_route.outputs.tree_state == 'ready'"
                  " || needs.path_route.outputs.generated_host == 'generated-files')")
        self.assertIn(clause, jobs["macos-placement"]["if"])
        gate = {
            # Push tier only (#54763): no pull request starts them.
            "fast-tier": "github.event_name == 'push' && github.ref == 'refs/heads/feat-cmux-next'",
            "fast-tier-fleet": "github.event_name == 'push' && github.ref == 'refs/heads/feat-cmux-next'",
            "swift-canary": "github.event_name != 'pull_request'",
            "swift-canary-fleet": "github.event_name != 'pull_request'",
            "daemon-test": "needs.path_route.outputs.tree_state == 'ready'",
            "generated-files": "needs.path_route.outputs.generated_host == 'generated-files'",
            # The PR's Release compile fallback: the clause's mac_release.
            "release-compile": "needs.path_route.outputs.mac_release == 'true'",
            # Never on a feat-cmux-next PR (not even full-ci): other bases only.
            "swift-test": "github.event_name != 'pull_request' || !(startsWith(github.event.pull_request.base.ref, 'feat-cmux-next') || startsWith(github.event.pull_request.base.ref, 'lane/'))",
            # Dev-build only on a feat-cmux-next PR: the label branch of the clause.
            "cmux-scheme-compile": "contains(needs.path_route.outputs.labels, ',dev-build,')",
            # Push only.
            "release-compile-fast": "github.event_name == 'push' && github.ref == 'refs/heads/feat-cmux-next'",
        }
        consumers = sorted(name for name, job in jobs.items() if "macos-placement" in job.get("needs", []))
        self.assertEqual(consumers, sorted(gate), "a new macos-placement consumer: name its route in the clause")
        for name in consumers:
            with self.subTest(job=name):
                self.assertIn(gate[name], jobs[name]["if"])

    def test_dev_build_label_keeps_the_scheme_compile(self):
        """The dogfood artifact (#17500) is the scheme compile's app."""
        result = tiers(PR_17470, labels=frozenset({"dev-build"}))
        self.assertEqual(result["scheme"], "true")
        self.assertEqual(result["daemon"], "false")

    def test_web_and_docs_need_no_mac(self):
        result = tiers(["web/app/page.tsx", "docs/cmux-next.md"])
        self.assertEqual(result["macos"], "false")
        self.assertEqual(result["swift"], "false")

    def test_a_web_nit_runs_no_mac_tier(self):
        """A webviews change and its regenerated agent-pane bundle (#18296, one CSS line) need no Mac.

        ci-web type-checks, lints and tests the sources and proves with build-agent-pane-web.sh --check
        that the committed bundle matches them; the bundle is a `.copy` resource, so the app takes any
        file set without a compile. The daemon embeds the built bundle (webviews/ is an input of the
        daemon-test job since #48817), so a webviews source keeps the daemon tier, and with it the placement
        flag `macos`; no app compile or package test runs.
        """
        for changed in (
            ["webviews/src/agent-session/pane.tsx"],
            # The bundle is build output (only GENERATED.md is committed), and a file under the agent-pane
            # resource folder is read by CmuxNextAppTests since the web pieces suites (#50159, #50760) name that
            # folder: committing one selects those tests, so it is no longer part of a web nit.
            ["webviews/src/agent-session/acpmux/composerAttachments.css"],
            ["Resources/markdown-viewer/webviews-app/index.js", "docs/cmux-next.md"],
        ):
            with self.subTest(changed=changed):
                result = tiers(changed)
                reaches_daemon = any(path.startswith("webviews/") for path in changed)
                for tier in ("scheme", "native", "swift", "generated"):
                    self.assertEqual(result[tier], "false", tier)
                for tier in ("macos", "daemon"):
                    self.assertEqual(result[tier], "true" if reaches_daemon else "false", tier)

    def test_a_web_change_beside_native_code_keeps_the_mac_tiers(self):
        result = tiers(["webviews/src/agent-session/pane.tsx", f"{PACKAGE}/Sources/CmuxNextAgentPane/AgentPaneView.swift"])
        self.assertEqual(result["native"], "true")
        self.assertEqual(result["scheme"], "true")

    def test_a_ci_only_change_runs_no_mac_tier(self):
        """Workflows, CI scripts, the router and gh-merge-green: actionlint, the CI unit tests and the
        routing replay check them on Linux, and one command reverts them."""
        result = tiers(["scripts/ci/cmux_next_route.py", "tests/test_cmux_next_route.py"])
        for tier in ("macos", "scheme", "native", "swift", "generated", "daemon", "full"):
            self.assertEqual(result[tier], "false", tier)

        # The warm-sources table is read only by its Linux guard test.
        result = tiers([".github/warm-sources.json", "tests/test_ci_warm_sources.py"])
        for tier in ("macos", "scheme", "native", "swift", "generated", "daemon", "full"):
            self.assertEqual(result[tier], "false", tier)

        result = tiers([".github/workflows/cmux-next.yml", "scripts/ci/cmux_next_route.py"])
        for tier in ("macos", "scheme", "native", "swift", "generated", "daemon", "full"):
            self.assertEqual(result[tier], "true", tier)

        # A CI file that routes itself (CI_SELF) beside a file a tier reads runs every tier, and a webviews
        # source is one the daemon tier reads, so the web nit beside it is a markdown viewer bundle source here.
        result = tiers(["scripts/ci/select_package_tests.py", "Resources/markdown-viewer/webviews-app/index.js"])
        for tier in ("macos", "scheme", "native", "swift", "generated", "daemon", "full"):
            self.assertEqual(result[tier], "false", tier)
        result = tiers(["scripts/ci/select_package_tests.py", "webviews/src/agent-session/pane.tsx"])
        for tier in ("macos", "scheme", "native", "swift", "generated", "daemon", "full"):
            self.assertEqual(result[tier], "true", tier)

    def test_a_checks_job_tooling_input_runs_no_mac_tier(self):
        """A file the checks job's tests read and no build reads (a CI table, a lint, a git hook) is CI-only:
        a pull request changing one runs the Linux checks, not the Mac compiles."""
        for path in (".github/runners.json", "scripts/web-lint.sh", "scripts/install-git-hooks.sh"):
            with self.subTest(path=path):
                result = tiers([path])
                for tier in ("macos", "scheme", "native", "mac_release", "swift", "generated", "daemon", "full"):
                    self.assertEqual(result[tier], "false", tier)

    def test_checks_job_inputs_a_build_reads_keep_the_mac_tiers(self):
        """Admitted for the checks job's tests too, but each can change what the app build gets: the GhosttyKit
        download, the reload script's instance stop, the release strip and its symbol map, and the checkout's
        text attributes (the bundled license texts are `-text`). They stay out of CI_ONLY. The scripts are outside
        every Swift compile's inputs (NO_SWIFT_COMPILE_ROOTS): the scheme compile runs, the SwiftPM app compiles
        (`native`) do not."""
        for path in ("scripts/download-prebuilt-ghosttykit.sh", "scripts/lib/stop-app-instances.sh",
                     "scripts/strip-release-bundle.sh", "scripts/write-app-symbol-map.py", ".gitattributes"):
            with self.subTest(path=path):
                result = tiers([path])
                self.assertEqual(result["scheme"], "true")
                self.assertEqual(result["native"], "false" if path.startswith("scripts/") else "true")

    def test_a_tree_no_swift_compile_reads_runs_no_app_compile(self):
        """Leo, 2026-11-21: "de facto, im asking for 99% fewer minutes of ci time, period". A measure script, a
        script test, Chief's Rust (a scheme build phase builds it) or a Python test changes nothing the fleet's
        SwiftPM app compiles read (Packages/ only): no `native`, so no fleet Release compile and no app compile
        (build fleet); the scheme compile still lists it. Beside a Swift change, `native` stays."""
        for path in ("scripts/measure/launch.py", "scripts/cmux-next/tests/foo.test.sh",
                     "Native/OptChat/optchat-chief/tests/harness.rs", "backend/apps/api/src/index.ts",
                     "cmux-next-ios/scripts/x.sh", ".github/actionlint.yaml"):
            with self.subTest(path=path):
                result = tiers([path])
                self.assertEqual(result["native"], "false")
                self.assertEqual(result["scheme"], "true")
        mixed = tiers(["scripts/measure/launch.py", "Packages/macOS/CmuxNext/Sources/CmuxNextApp/App.swift"])
        self.assertEqual(mixed["native"], "true")
        # A packaging input the build names keeps native, under scripts/ or not.
        self.assertEqual(tiers(["scripts/cmux-next/check-release-compile.sh"])["native"], "true")
        self.assertEqual(tiers(["THIRD_PARTY_LICENSES.md"])["native"], "true")
        self.assertEqual(tiers(["App/main.swift"])["native"], "true")
        # An unknown top-level tree still runs it (fail open).
        self.assertEqual(tiers(["somewhere-new/thing.txt.cfg"])["native"], "true")

    def test_a_ci_file_beside_another_change_adds_no_app_compile(self):
        """A CI file alone runs no Mac tier; beside a Native/ change it adds no `native` either."""
        result = tiers(["scripts/ci/pr_router.py", "Native/OptChat/optchat-chief/src/main.rs"])
        self.assertEqual(result["native"], "false")

    def test_native_script_inputs_run_the_app_compiles(self):
        """Every file the app build or its packaging reads runs the app compiles, whatever its name: the
        Xcode project's resources and build phase inputs, the scripts its phases run, and the GhosttyKit,
        reload, strip and signing scripts, with what each of those reads or sources. A `.txt`, `.md` or
        scripts/ci/ file among them used to route to a Linux tier by its name alone
        (scripts/ghosttykit-checksums.txt, which ensure-ghosttykit.sh checks the download against)."""
        import cmux_next_route as route_module
        reads = native_script_reads()
        self.assertIn("scripts/ghosttykit-checksums.txt", reads)
        self.assertIn("THIRD_PARTY_LICENSES.md", reads)
        # An interpreter with flags first (`exec python3 -I .../check-version-surfaces.py`).
        self.assertIn("scripts/cmux-next/check-version-surfaces.sh", {s for r in reads.values() for s in r})
        for line, token in (('exec python3 -I "$here/check.py" "$@"', "check.py"),
                            ('bash -euo pipefail "$D/z.sh"', "z.sh"), ('if ! "$D/z.sh"; then', "z.sh")):
            self.assertTrue(_runs(line, token, "x.sh"), line)
        self.assertTrue(_runs('source "$(dirname "${BASH_SOURCE[0]}")/lib/x.sh"', "lib/x.sh", "y.sh"))
        self.assertFalse(_runs('cp "${ROOT}/scripts/x.sh" out', "scripts/x.sh", "y.sh"))
        # Two scripts deep: sign-cmux-bundle.sh runs sign-cmux-bundle-helpers.sh, which runs codesign-retry.sh.
        # (reload.sh no longer runs build-acpmux.sh: the app bundles the multi-call cmux binary.)
        self.assertIn("scripts/sign-cmux-bundle.sh", reads["scripts/sign-cmux-bundle-helpers.sh"])
        self.assertIn("scripts/sign-cmux-bundle-helpers.sh", reads["scripts/codesign-retry.sh"])
        bundle = route_module.WEBVIEW + route_module.BUNDLE_INPUTS + route_module.CHECKED_WEB_BUNDLES
        in_bundle = lambda path: any(fnmatch.fnmatch(path, p) for p in bundle)  # noqa: E731
        # ci-web's bundle --check stands in for the app compile for the web bundles' own inputs, and for what
        # only those read, however deep (build-pages-web.sh runs scripts/ci/oops/isolate.py, which reads
        # optional-units.json).
        covered = {path for path in reads if in_bundle(path)}
        grown = True
        while grown:
            more = {path for path, readers in reads.items() if path not in covered and readers <= covered}
            covered |= more
            grown = bool(more)
        misrouted = sorted(
            f"{path} (read by {', '.join(sorted(readers))})" for path, readers in reads.items()
            if path not in covered
            and (route_module.web_fast(path) or route_module.ci_only(path)) and path not in NOT_A_BUILD_INPUT
        )
        self.assertEqual(misrouted, [], "add these to NATIVE_SCRIPT_INPUTS in scripts/ci/cmux_next_route.py")
        import yaml
        import workflow_paths_cover_inputs as path_filters
        workflow = _load_workflow_safe(ROOT / ".github/workflows/cmux-next.yml")
        filters = path_filters.filtered_events(workflow)
        self.assertEqual(set(filters), {"push", "pull_request"})
        for path in route_module.NATIVE_SCRIPT_INPUTS:
            with self.subTest(path=path):
                self.assertIn(path, reads, "a NATIVE_SCRIPT_INPUTS entry no build script reads any more")
                # The router only routes what starts the workflow: a base push must run the compiles too.
                for event, (kind, patterns) in sorted(filters.items()):
                    self.assertTrue(path_filters.admits(kind, patterns, path), f"add it to cmux-next.yml's {event} paths")
                result = tiers([path])
                self.assertEqual(result["native"], "true")
                self.assertEqual(result["scheme"], "true")

    def test_ci_files_a_mac_job_consumes_keep_their_tier(self):
        self.assertEqual(tiers(["scripts/ci/xcode-pins.txt"])["full"], "true")
        self.assertEqual(tiers([".github/actions/setup-cmux-tui-rust/action.yml"])["swift"], "true")

    def test_a_doc_a_generator_reads_keeps_the_generated_tier(self):
        """`*.md` looks like docs, but plans/cmux-next/ feeds the action contracts."""
        self.assertEqual(tiers(["plans/cmux-next/actions.md"])["generated"], "true")

    def test_dev_build_label_keeps_the_scheme_compile_for_a_web_change(self):
        result = tiers(["webviews/src/agent-session/pane.tsx"], labels=frozenset({"dev-build"}))
        self.assertEqual(result["scheme"], "true")

    def test_the_app_host_compiles_the_scheme_without_package_tests(self):
        result = tiers(["App/main.swift"])
        self.assertEqual(result["scheme"], "true")
        self.assertEqual(result["swift"], "false")

    def test_action_plans_check_generated_files(self):
        result = tiers(["plans/cmux-next/actions.md"])
        self.assertEqual(result["generated"], "true")
        self.assertIn("CmuxNextActionsTests", result["swift_targets"].split())

    def test_generator_inputs_alone_run_the_generated_files_job(self):
        """The job's verdict reads the action exports' closure (action_export_inputs.py) and the settings source
        stamp's files; any other CmuxNext path gets the base's verdict there (2026-11-21: 104 of 290 runs)."""
        for path in (f"{PACKAGE}/Sources/CmuxNextActions/ActionCatalog.swift",
                     f"{PACKAGE}/Tests/CmuxNextActionsTests/ActionCatalogTests.swift",
                     f"{PACKAGE}/Sources/CmuxNextSettings/SettingsSchema.swift",
                     f"{PACKAGE}/Tests/CmuxNextSettingsTests/SettingsSchemaExportTests.swift",
                     f"{PACKAGE}/Package.swift"):
            with self.subTest(path=path):
                self.assertEqual(tiers([path])["generated"], "true")
        for path in (f"{PACKAGE}/Sources/CmuxNextApp/Windows/WindowManager.swift",
                     f"{PACKAGE}/Tests/CmuxNextAppTests/CommitBoundaryAppKitTests.swift",
                     f"{PACKAGE}/Tests/CmuxNextSettingsTests/OtherSettingsTests.swift"):
            with self.subTest(path=path):
                result = route(ROOT, "pull_request", [path], set())
                self.assertFalse(result.generated)
                self.assertTrue(result.swift)
                self.assertTrue(any("(no generator input)" in reason for reason in result.reasons))

    def test_an_unreadable_action_closure_keeps_every_package_path_an_input(self):
        with mock.patch.object(cmux_next_route, "action_export_closure", return_value=None):
            self.assertEqual(tiers([f"{PACKAGE}/Sources/CmuxNextApp/Windows/WindowManager.swift"])["generated"], "true")


# cmux#77305 (2026-12-08, focus the front window on a nightly update relaunch): its own Swift files.
PR_77305 = [f"{PACKAGE}/{name}" for name in (
    "Sources/CmuxNextApp/AppDelegate.swift",
    "Sources/CmuxNextApp/AppEnvironment.swift",
    "Sources/CmuxNextApp/AppServices.swift",
    "Sources/CmuxNextApp/CmuxApplication.swift",
    "Sources/CmuxNextApp/CmuxNextApp.swift",
    "Sources/CmuxNextApp/UpdaterService+App.swift",
    "Sources/CmuxNextApp/Windows/WindowController.swift",
    "Sources/CmuxNextApp/Windows/WindowManager.swift",
    "Sources/CmuxNextApp/Windows/WindowRecordSaver.swift",
    "Sources/CmuxNextControl/AppLaunchRecord.swift",
    "Sources/CmuxNextDesign/Launch/LaunchShell.swift",
    "Sources/CmuxNextDesign/Launch/LayoutCache.swift",
    "Sources/CmuxNextDesign/WindowActivation.swift",
    "Sources/CmuxNextDesign/Windows/LaunchDisplay.swift",
    "Sources/CmuxNextDesign/Windows/WindowPlacementFallback.swift",
    "Sources/CmuxNextLaunchImages/WindowLaunchImages.swift",
    "Sources/CmuxNextPalette/RestartToUpdatePaletteRows.swift",
    "Sources/CmuxNextUpdater/UpdateRelaunchFocus.swift",
    "Sources/CmuxNextUpdater/UpdateWindowHandoff.swift",
    "Sources/CmuxNextUpdater/UpdaterService+ActionDelegate.swift",
    "Sources/CmuxNextUpdater/UpdaterService+Flow.swift",
    "Sources/CmuxNextUpdater/UpdaterService+IdleInstall.swift",
    "Sources/CmuxNextUpdater/UpdaterService+InstallStatus.swift",
    "Sources/CmuxNextUpdater/UpdaterService+InstalledBuild.swift",
    "Sources/CmuxNextUpdater/UpdaterService+Relaunch.swift",
    "Tests/CmuxNextAppTests/UpdatePaletteRowsTests.swift",
    "Tests/CmuxNextAppTests/UpdateRelaunchFocusTests.swift",
    "Tests/CmuxNextDesignTests/LaunchShellTests.swift",
    "Tests/CmuxNextDesignTests/RestoredWindowPlacementTests.swift",
    "Tests/CmuxNextDesignTests/WindowActivationStartsBehindTests.swift",
)]


def priority_suite_names(changed: list[str]) -> set[str]:
    """The suite names in a route's swift_priority_filter (`.*(A|B)\\.`)."""
    match = re.fullmatch(r"\.\*\((.*)\)\\\.", tiers(changed)["swift_priority_filter"])
    return set(match.group(1).split("|")) if match else set()


@unittest.skipUnless(DEPENDENT_SHARD, "swift_dependent_suites.py is laid from ci-stable once cmux-infra#8667 lands")
class DependentSuites(unittest.TestCase):
    """A pull request into feat-cmux-next runs the suites that use what it changed, not only those named after its
    files. Its Swift shard was the suites named like its changed files (`FooTests` for `Foo.swift`), so a product
    change that broke a suite named otherwise merged green and the tip found it: cmux#77305 changed the updater,
    and the UpdateClick suites, which reach `UpdaterService` only through UpdateStagedYieldsToNewerTests' Harness,
    were first red on the tip (12-08, with about 130 other tests). Leo, 2026-12-14: "we canT ALWAYS BE ENCOUNTERING
    REDS IN THE FIRST PLACE"."""

    def test_cmux_77305_an_updater_change_runs_the_update_click_suites(self):
        # 52 test files name UpdaterService, past the cap; the UpdateClick suites call `installClicked` and
        # `prefetchForInstallClick`, which this file declares and few suites call, so they rank first.
        suites = priority_suite_names([f"{PACKAGE}/Sources/CmuxNextUpdater/UpdaterService+Flow.swift"])
        for suite in ("UpdateClickInstallsNewestTests", "UpdateClickReadAheadTests"):
            self.assertIn(suite, suites)

    def test_a_changed_test_harness_runs_the_suites_built_on_it(self):
        suites = priority_suite_names([f"{PACKAGE}/Tests/CmuxNextAppTests/UpdateStagedYieldsToNewerTests.swift"])
        self.assertLessEqual({"UpdateClickInstallsNewestTests", "UpdateClickReadAheadTests"}, suites)

    def test_cmux_77305_whole_diff_keeps_its_own_suites_within_the_fleet_bounds(self):
        changed = [path for path in PR_77305 if (ROOT / path).is_file()]
        pattern = tiers(changed)["swift_priority_filter"]
        suites = priority_suite_names(changed)
        self.assertLessEqual(len(suites), MAX_PRIORITY_SUITES)
        self.assertLessEqual(len(pattern.encode()), 1024)
        # Its own changed suites come first, so a cut never drops them for a dependent.
        self.assertLessEqual({"LaunchShellTests", "UpdateRelaunchFocusTests", "UpdatePaletteRowsTests"}, suites)
        self.assertGreater(len(suites), 6, "only the suites named like its files")

    def test_a_product_file_no_suite_is_named_after_still_runs_its_users(self):
        # StagedUpdateRefresh.swift has no StagedUpdateRefreshTests; UpdateClickReadAheadTests reads
        # StagedUpdateRefresh.clickReadFreshness.
        self.assertFalse((ROOT / PACKAGE / "Tests/CmuxNextAppTests/StagedUpdateRefreshTests.swift").exists())
        suites = priority_suite_names([f"{PACKAGE}/Sources/CmuxNextUpdater/StagedUpdateRefresh.swift"])
        self.assertIn("UpdateClickReadAheadTests", suites)


class EveryTier(unittest.TestCase):
    def assert_everything(self, result: dict[str, str]) -> None:
        for key in ("native", "macos", "scheme", "generated", "swift", "daemon", "full"):
            self.assertEqual(result[key], "true", key)
        self.assertEqual(result["swift_filter"], "")
        self.assertEqual(result["swift_targets"], "all")

    def test_push_runs_every_tier(self):
        self.assert_everything(tiers([], event="push"))

    def test_full_ci_label_runs_every_tier(self):
        self.assert_everything(tiers(PR_17470, labels=frozenset({"full-ci"})))

    def test_the_manifest_runs_every_tier(self):
        self.assert_everything(tiers([f"{PACKAGE}/Package.swift"]))

    def test_an_unplaced_package_file_runs_every_tier(self):
        self.assert_everything(tiers([f"{PACKAGE}/Fixtures/new.json"]))

    def test_an_unknown_diff_runs_every_tier(self):
        self.assert_everything(tiers([]))

    def test_a_vendored_pin_bump_marks_every_tier_for_the_batch(self):
        # The GhosttyNextKit binary pin and the CEF pin change code no app diff
        # shows (classic's #19672 passed on macos-26 and crashed on macOS 27).
        # A pin bump marks every tier for the batch integration run. Ordinary
        # pull requests still keep the Swift suite on the batch cadence.
        for pin in ("Packages/Shared/CmuxGhosttyKit/Package.swift", "scripts/cmux-next/cef-manifest.json"):
            result = tiers([pin])
            self.assert_everything(result)
            self.assertEqual(result["vendored_pin"], "true", pin)
        self.assertEqual(tiers(PR_17470)["vendored_pin"], "false")
        self.assertEqual(tiers([], event="push")["vendored_pin"], "false")
        workflow = (ROOT / ".github/workflows/cmux-next.yml").read_text(encoding="utf-8")
        self.assertIn("vendored_pin: ${{ steps.route.outputs.vendored_pin }}", workflow)
        swift_test = workflow[workflow.index("\n  swift-test:\n"):workflow.index("\n  daemon-test:\n")]
        # Swift runs on a PR into another base (#49046) and on dispatches, never on a PR into feat-cmux-next
        # (2026-11-26, full-ci or not: 0 real catches in 518 PR runs over 30 days, cmuxterm-hq
        # docs/findings/2026-11-25-ci-value.md; the tip suite dispatch runs it after merge); a feat-cmux-next
        # push skips it (push CI is the app build).
        condition = next(line for line in swift_test.splitlines() if line.startswith("    if: "))
        self.assertNotIn("github.event.pull_request.head.repo.full_name == github.repository", condition)
        self.assertIn("(github.event_name != 'pull_request' || !(startsWith(github.event.pull_request.base.ref, 'feat-cmux-next') || startsWith(github.event.pull_request.base.ref, 'lane/')))",
                      condition)
        self.assertIn("github.ref == 'refs/heads/feat-cmux-next'", condition)
        self.assertIn("    continue-on-error: false\n", swift_test)
        self.assertIn("    name: cmux-next swift test\n", swift_test)


MAC_TIERS = ("full", "native", "scheme", "generated", "swift", "daemon", "mac_release", "swift_canary")


def mac_tiers(result: dict[str, str]) -> list[str]:
    return [key for key in MAC_TIERS if result.get(key) == "true"]


class LinuxLaneTests(unittest.TestCase):
    """A tests/test_*.py whose registry lane is linux-guard, and that no Mac tier reads, needs no Mac tier."""

    @classmethod
    def setUpClass(cls):
        import cmux_next_route as route_module
        cls.route = route_module
        graph = route_module.load_graph(ROOT)
        tests = [name for name, target in graph["targets"].items() if target["kind"] == "test"]
        cls.read = staticmethod(lambda path: any(route_module.matches(path, r) for name in tests
                                                 for r in graph["targets"][name].get("reads", [])))
        cls.tree_inputs = route_module.tree_input_paths(ROOT)
        cls.linux = route_module.linux_guard_tests(ROOT)
        # A linux-guard test the CI-only patterns do not already cover: the new fast path is what skips it.
        cls.sample = next(path for path in sorted(cls.linux)
                          if not route_module.ci_only(path) and not route_module.web_fast(path)
                          and not route_module.consumed(path, cls.tree_inputs, cls.read))

    def test_the_allowlist_comes_from_the_registry(self):
        from test_execution_registry import load_tree
        entries = load_tree(ROOT)
        expected = {e["path"] for e in entries if e.get("lane") == "linux-guard" and str(e["path"]).startswith("tests/test_")}
        self.assertEqual(set(self.linux), expected)
        self.assertGreater(len(self.linux), 100)

    def test_a_linux_guard_test_alone_skips_the_mac_tiers(self):
        result = tiers([self.sample])
        self.assertEqual(mac_tiers(result), [], self.sample)
        self.assertEqual(tiers([self.sample, "tests/test-execution.toml"])["native"], "false")
        self.assertEqual(tiers([self.sample, "tests/test-execution.d/ci.toml"])["native"], "false")

    def test_a_test_moved_off_linux_guard_routes_to_mac_again(self):
        from test_execution_registry import load_tree
        entries = [dict(e, lane="macos-shell") if e["path"] == self.sample else e
                   for e in load_tree(ROOT)]
        with mock.patch("test_execution_registry.load_tree", return_value=entries):
            self.assertIn("scheme", mac_tiers(tiers([self.sample])))

    def test_an_unreadable_registry_allowlists_nothing(self):
        with mock.patch("test_execution_registry.load_tree", side_effect=ValueError("bad registry")):
            self.assertEqual(self.route.linux_guard_tests(ROOT), frozenset())
            # A test under tests/ no Mac tier reads is outside every Swift compile's inputs: the scheme lists it.
            self.assertIn("scheme", mac_tiers(tiers([self.sample])))
            self.assertIn("scheme", mac_tiers(tiers(["tests/test-execution.toml"])))
            self.assertIn("scheme", mac_tiers(tiers(["tests/test-execution.d/ci.toml"])))

    def test_a_linux_guard_test_a_mac_tier_reads_keeps_its_tier(self):
        with mock.patch.object(self.route, "SWIFT_JOB_INPUTS", self.route.SWIFT_JOB_INPUTS + (self.sample,)):
            self.assertIn("swift", mac_tiers(tiers([self.sample])))

    def test_no_allowlisted_test_is_a_mac_input(self):
        """Over the real registry: every linux-guard test the fast path lets skip is read by no Mac tier."""
        for path in sorted(self.linux):
            with self.subTest(path=path):
                if self.route.consumed(path, self.tree_inputs, self.read):
                    self.assertNotEqual(mac_tiers(tiers([path])), [], path)
                    continue
                self.assertNotIn(path, self.route.FULL_INPUTS + self.route.DAEMON_PATHS)
                for pattern in (self.route.SWIFT_JOB_INPUTS + self.route.GENERATED_INPUTS
                                + self.route.BUNDLE_INPUTS + self.route.MAC_RELEASE_INPUTS + tuple(self.tree_inputs)):
                    self.assertFalse(self.route.matches(path, pattern) or fnmatch.fnmatch(path, pattern),
                                     f"{path} matches Mac input {pattern}")
                self.assertEqual(mac_tiers(tiers([path])), [], path)

    def test_an_unknown_path_still_routes_to_mac(self):
        self.assertIn("native", mac_tiers(tiers(["newdir/tool.py"])))
        # Under tests/ (NO_SWIFT_COMPILE_ROOTS) no Swift compile reads it: a Mac tier still lists it, `native` does not.
        for path in ("tests/helper_not_registered.py", "tests/test_not_in_registry_xyz.py"):
            with self.subTest(path=path):
                self.assertEqual(mac_tiers(tiers([path])), ["scheme"])

    def test_a_linux_guard_test_with_another_file_still_compiles(self):
        for other in ("Resources/new.json", f"{PACKAGE}/Sources/CmuxNextApp/AgentTabs+Wiring.swift"):
            with self.subTest(other=other):
                self.assertIn("native", mac_tiers(tiers([self.sample, other])))
        self.assertIn("scheme", mac_tiers(tiers([self.sample, "scripts/cmux-next/new-step.sh"])))


class UnreadDocs(unittest.TestCase):
    """A design note under a directory a test reads only through an interpolated literal
    ("plans/cmux-next/\\(name)") needs no Mac tier; one a test or generator names keeps its tiers."""

    @classmethod
    def setUpClass(cls):
        import cmux_next_route as route_module
        cls.route = route_module

    def test_a_design_note_alone_runs_no_mac_tier(self):
        """#28326 at 5d76d56f changed only plans/cmux-next/sidebar-owner.md (+3 lines) and queued the
        fast tier and swift test (CmuxNextActionsTests, CmuxNextAppTests) behind a full Mac queue. Tests
        name the file only in comments; the reads are planURL("plans/cmux-next/\\(name)") helpers."""
        result = tiers(["plans/cmux-next/sidebar-owner.md"])
        self.assertEqual(mac_tiers(result), [])
        self.assertEqual(result["macos"], "false")
        self.assertEqual(result["swift_targets"], "")

    def test_a_sidebar_owner_entry_file_alone_runs_no_mac_tier(self):
        """New entries are one file each under plans/cmux-next/sidebar-owner/ (scripts/ci/entry_logs.py)."""
        result = tiers(["plans/cmux-next/sidebar-owner/2026-11-25-title-inset.md"])
        self.assertEqual(mac_tiers(result), [])
        self.assertEqual(result["macos"], "false")

    def test_a_note_beside_swift_keeps_the_swift_route(self):
        result = tiers(["plans/cmux-next/sidebar-owner.md", *PR_17470])
        self.assertEqual(result, tiers(PR_17470))

    def test_a_named_doc_keeps_its_tiers(self):
        """actions.md is a generated export (generated_outputs.py) that ActionSurfaceParityTests names."""
        result = tiers(["plans/cmux-next/actions.md"])
        self.assertEqual(result["generated"], "true")
        self.assertIn("CmuxNextActionsTests", result["swift_targets"].split())
        with mock.patch.object(self.route, "generated_output", return_value=False):
            self.assertIn("CmuxNextActionsTests", tiers(["plans/cmux-next/actions.md"])["swift_targets"].split())

    def test_non_doc_files_keep_the_directory_read(self):
        """Only docs are narrowed: a JSON or text file there may be read by a computed name."""
        for path in ("plans/cmux-next/not-a-real-file.json", "plans/cmux-next/notes.txt"):
            with self.subTest(path=path):
                self.assertIn("swift", mac_tiers(tiers([path])))

    def _fixture(self, sources: dict[str, str]) -> tuple[Path, dict]:
        import tempfile
        root = Path(tempfile.mkdtemp(prefix="unread-doc-"))
        for name, text in sources.items():
            (root / "Tests/T").mkdir(parents=True, exist_ok=True)
            (root / "Tests/T" / name).write_text(text, encoding="utf-8")
        graph = {"targets": {"T": {"kind": "test", "path": "Tests/T", "reads": ["plans/x/"]}}}
        self.route.source_literals.cache_clear()
        self.route.generated_output.cache_clear()
        self.addCleanup(self.route.source_literals.cache_clear)
        self.addCleanup(self.route.generated_output.cache_clear)
        return root, graph

    def test_literals_decide_whether_a_doc_is_read(self):
        helper = 'func url(_ n: String) -> URL { URL(fileURLWithPath: "plans/x/\\(n)") }\n'
        cases = (
            ({"A.swift": helper + "/// see plans/x/note.md\n"}, True),
            ({"A.swift": helper, "B.swift": 'let u = url("note.md")\n'}, False),
            ({"A.swift": 'let all = list("plans/x")\n'}, False),
            ({"A.swift": 'let u = URL(fileURLWithPath: "../../plans/x/note.md")\n'}, False),
        )
        for sources, unread in cases:
            with self.subTest(sources=sources):
                root, graph = self._fixture(sources)
                with mock.patch.object(self.route, "generated_output", return_value=False):
                    self.assertEqual(self.route.unread_doc(root, graph, "plans/x/note.md", []), unread)

    def test_a_doc_no_directory_read_covers_routes_as_before(self):
        root, graph = self._fixture({"A.swift": "let a = 1\n"})
        with mock.patch.object(self.route, "generated_output", return_value=False):
            self.assertFalse(self.route.unread_doc(root, graph, "plans/y/note.md", []))
            self.assertFalse(self.route.unread_doc(root, graph, "Packages/iOS/Kit/README.md", []))

    def test_unreadable_sources_or_outputs_keep_the_read(self):
        root, graph = self._fixture({})
        self.assertFalse(self.route.unread_doc(root, graph, "plans/x/note.md", []))
        root, graph = self._fixture({"A.swift": "let a = 1\n"})
        self.assertFalse(self.route.unread_doc(root, graph, "plans/x/note.md", []), "no generated_outputs.py there")


class BundleInputs(unittest.TestCase):
    """A web bundle source (BUNDLE_INPUTS) runs the compiles that ship the bundles, and swift test only for
    the test targets that read the file itself: no suite reads a built bundle's content."""

    @classmethod
    def setUpClass(cls):
        import cmux_next_route as route_module
        cls.route = route_module

    # Page JavaScript a suite runs, and the ways a suite gives the page its own document. An agent pane
    # pointed at a dev server URL (AgentPaneSource.devURLVariable, honored in Debug test builds) loads that
    # URL, not the built bundle: AgentPageHibernationTests points it at a loopback port nobody serves and
    # waits for that load to end (#30312).
    TALKS_TO_PAGE = re.compile(r"\b(?:evaluateJavaScript|callAsyncJavaScript|waitUntilLoaded|WKUserScript)\b")
    OWN_DOCUMENT = re.compile(r'loadHTMLString|registerBundledRoot|allowFixtureRoot|AgentPageTestRoot'
                              r'|source:\s*\.bundled\(|index\.html|\.html"|AgentPaneSource\.devURLVariable')
    OPT_IN = re.compile(r"\.enabled\(if:\s*ProcessInfo\.processInfo\.environment\[")
    # Swift's own document-start flag (PageWebView.parkedScript): reading only `globalThis.__cmuxPageParked === true`
    # checks whether WebKit injected the native parked script, never any built-bundle JavaScript (#74061).
    OTHER_PAGE_JS = re.compile(r"\b(?:evaluateJavaScript|WKUserScript)\b")
    ASYNC_JS_CALL = re.compile(r"\bcallAsyncJavaScript\(")
    NATIVE_PARKED_CHECK = re.compile(r'\bcallAsyncJavaScript\(\s*"return globalThis\.__cmuxPageParked === true;"')

    def test_the_bundle_targets_are_the_ones_the_bundle_build_writes_into(self):
        """BUNDLE_TARGETS is every CmuxNext target build-web-bundles.sh writes a bundle into, each taking it as
        a resource; a new bundle target fails here until the router (and the check below) place it."""
        script = (ROOT / "scripts/cmux-next/build-web-bundles.sh").read_text(encoding="utf-8")
        outputs = dict(re.findall(rf'="{PACKAGE}/Sources/(\w+)/(Resources[^"]*)"', script))
        self.assertEqual(set(outputs), set(self.route.BUNDLE_TARGETS))
        manifest = (ROOT / PACKAGE / "Package.swift").read_text(encoding="utf-8")
        for target, output in outputs.items():
            with self.subTest(target=target):
                start = re.search(rf'\.target\(\s*name:\s*"{target}"', manifest)
                self.assertIsNotNone(start)
                arguments = call_arguments(manifest, start.end())
                resources = re.findall(r'\.(?:copy|process)\("([^"]+)"\)', manifest[start.end():start.end() + 2000])
                self.assertIn("resources", arguments)
                self.assertTrue(any(output == r or output.startswith(r.rstrip("/") + "/") for r in resources),
                                f"{target} does not take {output} as a resource: {resources}")

    def test_no_suite_runs_page_javascript_on_a_built_bundle(self):
        """Why a bundle source runs no swift test. In every test target that links a bundle target, a suite
        that runs page JavaScript loads its own document (a fixture page, loadHTMLString, a scratch root) or is
        an opt-in bench swift test does not run. A suite that needs a built page must route BUNDLE_INPUTS to
        its target again (cmux_next_route.py) before it lands."""
        reaching = graph_dependents(set(self.route.BUNDLE_TARGETS))
        self.assertIn("CmuxNextAppTests", reaching)
        offenders, talking = [], 0
        for name in sorted(reaching):
            for source in sorted((ROOT / GRAPH["targets"][name]["path"]).rglob("*.swift")):
                code = "\n".join(line for line in source.read_text(encoding="utf-8").splitlines()
                                 if not line.lstrip().startswith(("//", "/*", "*")))
                if not self.TALKS_TO_PAGE.search(code):
                    continue
                talking += 1
                async_calls = self.ASYNC_JS_CALL.findall(code)
                native_parked_only = (bool(async_calls) and not self.OTHER_PAGE_JS.search(code)
                                      and len(self.NATIVE_PARKED_CHECK.findall(code)) == len(async_calls))
                if not (self.OWN_DOCUMENT.search(code) or self.OPT_IN.search(code) or native_parked_only):
                    offenders.append(str(source.relative_to(ROOT)))
        self.assertGreater(talking, 5, "the scan found no suite that runs page JavaScript")
        self.assertEqual(offenders, [])

    def test_a_bundle_source_alone_runs_the_compiles_but_no_swift_test(self):
        """#28272, #27930: agent pane sources reach all four bundle targets' resources, and no test reads them."""
        for changed in (["webviews/src/agent-session/acpmux/sessionPages.ts", "mux/host/src/acpmux-client.ts"],
                        ["webviews/src/agent-session/acpmux/subagents/SubagentTray.tsx",
                         "scripts/cmux-next/media/states/subagent-tray.json"],
                        ["scripts/cmux-next/build-pages-web.sh"]):
            with self.subTest(changed=changed):
                result = tiers(changed)
                self.assertEqual(result["native"], "true", "the compiles ship the bundles")
                self.assertEqual(result["swift"], "false")
                self.assertEqual(result["generated"], "false")
                self.assertEqual(result["swift_targets"], "")
                self.assertEqual(result["fast_tier"], "false")

    def test_onboarding_cloud_and_usage_billing_pages_are_in_the_bundle_builder(self):
        """The first-run, Cloud, Cloud Pricing and Usage & Billing surfaces ship as page bundles."""
        script = (ROOT / "scripts/cmux-next/build-pages-web.sh").read_text(encoding="utf-8")
        pages = set(re.search(r'PAGES="\n(.*?)\n"', script, re.DOTALL).group(1).split())
        self.assertTrue({"onboarding", "cloud", "cloud-pricing", "chief-usage"} <= pages)

    def test_what_still_runs_swift_test(self):
        """A file a test names, a Swift bridge source and a shared fixture keep their suites."""
        cases = {
            # The Swift half of the page bridge: its own target and every test target above it.
            f"{PACKAGE}/Sources/CmuxNextPages/PageSchemeHandler.swift": "CmuxNextPagesTests",
            f"{PACKAGE}/Sources/CmuxNextAgentPane/AgentPaneView.swift": "CmuxNextAgentPaneTests",
            # A webviews fixture an app suite reads (NewTabIntentTableTests).
            "webviews/test/fixtures/new-tab-intents.json": "CmuxNextAppTests",
            # The dev server's entries (PageDevServerTests): a page's main.tsx.
            "webviews/src/pages/settings/main.tsx": "CmuxNextPagesTests",
            "webviews/src/pages/onboarding/main.tsx": "CmuxNextPagesTests",
            "webviews/src/pages/cloud/main.tsx": "CmuxNextPagesTests",
            "webviews/src/pages/cloud-pricing/main.tsx": "CmuxNextPagesTests",
            "webviews/src/pages/chief-usage/main.tsx": "CmuxNextPagesTests",
            # Read by CmuxNextSettingsTests as well as built into the bundles.
            "schemas/settings/settings-schema.json": "CmuxNextSettingsTests",
        }
        for path, target in cases.items():
            with self.subTest(path=path):
                result = tiers([path])
                self.assertEqual(result["swift"], "true")
                self.assertIn(target, result["swift_targets"].split())

    def test_a_pattern_read_selects_only_what_it_matches(self):
        """The graph records a test's `*` literal as a pattern read (ci-target-graph.py glob_read)."""
        graph = json.loads(json.dumps(GRAPH))
        reads = graph["targets"]["CmuxNextPagesTests"]["reads"]
        graph["targets"]["CmuxNextPagesTests"]["reads"] = [
            read for read in reads if read != "webviews/src/pages/"] + ["webviews/src/pages/*/main.tsx"]
        with mock.patch.object(self.route, "load_graph", return_value=graph):
            entry = tiers(["webviews/src/pages/settings/main.tsx"])
            self.assertEqual(entry["swift_targets"].split(), ["CmuxNextPagesTests"])
            inside = tiers(["webviews/src/pages/settings/components/ThemePicker.tsx",
                            "webviews/src/pages/settings/layout.css"])
            self.assertEqual(mac_tiers(inside), ["daemon"],
                             "a page-internal edit is a web nit: ci-web covers it, the daemon tier embeds the bundle")
        self.assertTrue(self.route.matches("webviews/src/pages/a/b/main.tsx", "webviews/src/pages/*/main.tsx"),
                        "fnmatch's * crosses /: a pattern read is never narrower than the test")
        self.assertFalse(self.route.matches("webviews/src/pages/a/App.tsx", "webviews/src/pages/*/main.tsx"))
        self.assertTrue(self.route.matches("Sources/CmuxConversationMacUI/MacComposerView.swift",
                                           "Sources/CmuxConversationMacUI/**/*.swift"),
                        "/**/ is zero or more folders, as in the generator's pathlib glob")
        self.assertTrue(self.route.matches("Sources/A/B/C.swift", "Sources/**/*.swift"))
        self.assertFalse(self.route.matches("Sources/A/Resources/index.html", "Sources/**/*.swift"))

    def test_the_dev_server_test_reads_only_the_page_entries(self):
        """PageDevServerTests names its entries by a pattern, which the graph generator records."""
        spec = importlib.util.spec_from_file_location("ci_target_graph_for_route", ROOT / "scripts/cmux-next/ci-target-graph.py")
        generator = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(generator)
        reads = generator.literal_reads(ROOT / PACKAGE / "Tests/CmuxNextPagesTests")
        self.assertIn("webviews/src/pages/*/main.tsx", reads)
        self.assertNotIn("webviews/src/pages/", reads)


class FastTierRoute(unittest.TestCase):
    """The Mac fast tier (fast-tier.json's swift entries) builds the CmuxNext package and runs a few of
    its suites. It runs when that build or those suites can change, and not for a change only the
    daemon or the app scheme sees."""

    def test_package_and_test_inputs_run_it(self):
        for changed in (PR_17470,
                        ["Packages/Shared/CmuxTheme/Package.swift"],
                        ["Packages/Shared/CmuxHomeRender/Sources/CmuxHomeRender/x.swift"],
                        ["scripts/cmux-next/fast-tier.json"],
                        ["scripts/cmux-next/quarantine.json"],
                        [".github/actions/cache-restore/action.yml"],
                        [".xcode-version"]):
            with self.subTest(changed=changed):
                self.assertEqual(tiers(changed)["fast_tier"], "true")

    def test_a_file_its_suites_targets_read_runs_it(self):
        """cmux-tui/spec/ is read by CmuxNextAgentPaneTests, which holds AgentSubagentPanesFocusTests."""
        result = tiers(["cmux-tui/crates/acpmux/src/rpc.rs", "cmux-tui/spec/sdk-schema.json"])
        self.assertEqual(result["swift"], "true")
        self.assertEqual(result["fast_tier"], "true")

    def test_web_bundle_inputs_beside_rust_skip_it(self):
        """#28160 and #28015: acpmux Rust and the pane's protocol types. The fast tier job builds no
        bundle, and no suite reads one (BundleInputs): the daemon tier carries them, and a running app
        takes both live (HotOnlyRoute), so no app compile runs."""
        for changed in (["cmux-tui/crates/acpmux/src/rpc.rs", "webviews/src/agent-session/acpmux/direct.ts",
                         "webviews/src/agent-session/acpmux/protocol/generated/methods.ts"],
                        ["cmux-tui/crates/acpmux/src/lib.rs",
                         "webviews/src/agent-session/acpmux/protocol/generated/types.ts"]):
            with self.subTest(changed=changed):
                result = tiers(changed)
                self.assertEqual(result["fast_tier"], "false")
                self.assertEqual(result["swift"], "false")
                self.assertEqual(result["daemon"], "true")
                self.assertEqual(result["native"], "false")
                self.assertEqual(result["hot_only"], "true")
        # Read only by CmuxNextSettingsTests (no fast tier suite) and a bundle input.
        result = tiers(["schemas/settings/settings-schema.json"])
        self.assertEqual((result["swift"], result["fast_tier"]), ("true", "false"))

    def test_app_ffi_sources_keep_swift_test_but_not_it(self):
        """The package links CCmuxAppFFI as a pinned binary (a URL and checksum in Package.swift), so its
        Rust sources reach the fast tier's build only through a new pin, which runs every tier."""
        self.assertEqual(GRAPH["targets"]["CCmuxAppFFI"]["kind"], "binary")
        result = tiers(["cmux-tui/crates/cmux-app-ffi/src/lib.rs"])
        self.assertEqual(result["native"], "true")
        self.assertEqual(result["swift"], "true")
        self.assertEqual(result["fast_tier"], "false")
        self.assertEqual(tiers([f"{PACKAGE}/Package.swift"])["fast_tier"], "true")

    def test_an_action_only_swift_test_runs_skips_it(self):
        result = tiers([".github/actions/setup-cmux-tui-rust/action.yml"])
        self.assertEqual(result["swift"], "true")
        self.assertEqual(result["fast_tier"], "false")

    def test_every_suite_is_placed_in_a_test_target(self):
        """An unplaced suite makes every test target's reads run the tier (safe, but wide): keep them placed."""
        import cmux_next_route as route_module
        scope = route_module.fast_tier_scope(ROOT, GRAPH)
        self.assertIsNotNone(scope.targets)
        self.assertIn(PACKAGE + "/", scope.packages)

    def test_suite_lookup_walks_each_target_once_and_preserves_filename_precedence(self):
        from tempfile import TemporaryDirectory

        with TemporaryDirectory() as directory:
            root = Path(directory)
            for name in ("Named", "Declared", "Unreadable"):
                (root / name).mkdir()
            (root / "Named" / "NamedTests.swift").write_text("struct NamedTests {}", encoding="utf-8")
            (root / "Declared" / "Combined.swift").write_text(
                "struct NamedTests {}\nactor OtherTests {}", encoding="utf-8"
            )
            (root / "Unreadable" / "Invalid.swift").write_bytes(b"\xff")
            graph = {"targets": {name: {"kind": "test", "path": name}
                                 for name in ("Named", "Declared", "Unreadable")}}
            rglob = Path.rglob
            with mock.patch.object(Path, "rglob", autospec=True, side_effect=rglob) as walk:
                targets = cmux_next_route.suite_targets(root, graph, {"NamedTests", "OtherTests"})

        self.assertEqual(targets, {"NamedTests": {"Named"}, "OtherTests": {"Declared", "Unreadable"}})
        self.assertEqual(walk.call_count, len(graph["targets"]))

    def test_the_fast_tier_job_builds_no_web_bundle(self):
        """Why a bundle input alone skips it. A fast tier that builds or fetches the bundles reads their
        sources: route BUNDLE_INPUTS to it again before adding such a step."""
        import yaml
        workflow = _load_workflow_base(ROOT / ".github/workflows/cmux-next.yml")
        job = json.dumps(workflow["jobs"]["fast-tier"])
        runner = (ROOT / "scripts/cmux-next/fast-tier.py").read_text(encoding="utf-8")
        for text in (job, runner):
            for needle in ("build-web-bundles", "fetch-web-bundles", "web-bundle", "webviews"):
                self.assertNotIn(needle, text)

    def test_daemon_or_app_host_only_changes_skip_it(self):
        for changed in (["cmux-tui/crates/acpmux/src/cli/help_examples/session.rs"],
                        ["cmux-tui/crates/acpmux/src/hub/queue.rs", "cmux-tui/crates/acpmux/src/hub/transfer_out.rs"],
                        ["App/main.swift"]):
            with self.subTest(changed=changed):
                result = tiers(changed)
                self.assertEqual(result["macos"], "true")
                self.assertEqual(result["fast_tier"], "false")
        # Chief's Rust is outside every Swift compile's inputs: no Mac tier places at all.
        self.assertEqual(tiers(["Native/OptChat/optchat-chief/tests/harness.rs"])["fast_tier"], "false")

    def test_web_and_ci_only_changes_skip_it(self):
        for changed in (["web/app/page.tsx"], ["scripts/ci/cmux_next_route.py"], ["plans/cmux-next/sidebar-owner.md"]):
            with self.subTest(changed=changed):
                self.assertEqual(tiers(changed)["fast_tier"], "false")

    def test_every_tier_runs_it(self):
        self.assertEqual(tiers([], event="push")["fast_tier"], "true")
        self.assertEqual(tiers(["cmux-tui/crates/acpmux/src/hub/queue.rs"], labels=frozenset({"full-ci"}))["fast_tier"], "true")
        self.assertEqual(tiers(["scripts/cmux-next/cef-manifest.json"])["fast_tier"], "true")


class WorkflowRoute(unittest.TestCase):
    """A change to cmux-next.yml runs every tier unless, against its base, it leaves every Mac job and
    every job one needs as it was."""

    HEAD = (ROOT / ".github/workflows/cmux-next.yml").read_text(encoding="utf-8")

    def route_with_base(self, base: str, changed=(".github/workflows/cmux-next.yml",)) -> dict[str, str]:
        return outputs(route(ROOT, "pull_request", list(changed), set(), base))

    def base_without(self, old: str, new: str) -> str:
        self.assertEqual(self.HEAD.count(old), 1, old)
        return self.HEAD.replace(old, new)

    def test_paths_filter_only_runs_no_mac_tier(self):
        """#28459: its cmux-next.yml change was one more `on:` path."""
        result = self.route_with_base(self.base_without("    paths:\n      - App/**\n", "    paths:\n"),
                                      [".github/workflows/cmux-next.yml", "tests/test_intent_familiar_warning.py"])
        for tier in ("macos", "fast_tier", "swift", "native", "full"):
            self.assertEqual(result[tier], "false", tier)

    def test_a_pool_backed_job_change_keeps_the_mac_tier_conservatively(self):
        base = self.base_without("    name: cmux-next checks (god files, concurrency, crash safety, l10n)",
                                 "    name: cmux-next checks (old)")
        # Pool-backed runner expressions are route-sensitive until the workflow comparator
        # resolves the declared pool, so a workflow edit conservatively keeps the Mac tier.
        self.assertEqual(self.route_with_base(base)["macos"], "true")

    def test_cmux_linux_reads_as_linux_and_no_job_output_does(self):
        """checks takes cmux-linux; it runs no Mac tier there, so an edit to it runs none. A job output may name a Mac."""
        import cmux_next_route as route_module
        own = "github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'cmux-linux'"
        self.assertTrue(route_module.linux_values(own))
        self.assertFalse(route_module.linux_values(own.replace("'cmux-linux'", "needs.macos-placement.outputs.runner")))

    def test_a_swift_change_beside_it_routes_as_without_it(self):
        swift = f"{PACKAGE}/Sources/CmuxNextApp/WorkspaceSpawn.swift"
        result = self.route_with_base(self.base_without("    paths:\n      - App/**\n", "    paths:\n"),
                                      [".github/workflows/cmux-next.yml", swift])
        alone = tiers([swift])
        self.assertEqual(result["full"], "false")
        # The canary gates only a diff of nothing but CmuxNext Swift sources; every other tier is the same.
        for key in ("swift_canary", "swift_canary_targets"):
            result.pop(key), alone.pop(key)
        self.assertEqual(result, alone)

    def test_a_job_a_mac_job_runs_or_needs_runs_every_tier(self):
        """Path routing, placement, the web bundles and the fast tier feed or are Mac jobs WORKFLOW_JOB_TIERS
        does not place: a change to one runs every tier."""
        for old, new in (("    name: cmux-next path routing", "    name: cmux-next path routing (old)"),
                         ("    name: cmux-next web bundles (source-keyed cache)", "    name: old bundles")):
            with self.subTest(job=new):
                self.assertEqual(self.route_with_base(self.base_without(old, new))["full"], "true")
        # A pull request's fast tier is pr-pipeline.yml's `mac` job (ci/steps.toml, note-556): this file's fast-tier
        # job runs off the pull request only, so an edit to it routes no tier here.
        self.assertEqual(self.route_with_base(self.base_without("    name: cmux-next fast tier\n",
                                                                "    name: old fast tier\n"))["full"], "false")
        for job in ("macos-placement", "swift-canary-fleet", "push-head-preflight"):
            with self.subTest(job=job):
                self.assertEqual(self.route_with_base(self.base_with_job_edited(job))["full"], "true")

    def base_with_job_edited(self, job: str) -> str:
        """The head workflow with only `job`'s own timeout-minutes changed: a base that differs in that job."""
        start = re.search(rf"^  {re.escape(job)}:\n", self.HEAD, re.M)
        self.assertIsNotNone(start, job)
        end = re.compile(r"^  [\w-]+:\n", re.M).search(self.HEAD, start.end())
        block = self.HEAD[start.start():end.start() if end else len(self.HEAD)]
        # A job's bound may say why after it ("timeout-minutes: 45  # up to 16 min reading the tip check", #48979).
        edited, count = re.subn(r"^    timeout-minutes: (\d+)(?=\s*(?:#.*)?$)",
                                lambda m: f"    timeout-minutes: {int(m.group(1)) + 1}", block, count=1, flags=re.M)
        self.assertEqual(count, 1, f"{job} has no job-level timeout-minutes")
        return self.HEAD.replace(block, edited)

    def test_a_change_to_the_swift_test_job_runs_swift_test_on_every_target(self):
        """#5424: a change to how swift test runs ran the daemon suites and every compile too. It runs the
        swift test job on every CmuxNext test target (and the generated-files check it folds in), not the rest."""
        result = self.route_with_base(self.base_with_job_edited("swift-test"))
        for tier in ("swift", "generated", "macos"):
            self.assertEqual(result[tier], "true", tier)
        self.assertEqual((result["swift_targets"], result["swift_filter"]), ("all", ""))
        for tier in ("daemon", "native", "scheme", "mac_release", "fast_tier", "full"):
            self.assertEqual(result[tier], "false", tier)

    def test_a_change_to_one_mac_job_runs_that_job_s_tiers(self):
        cases = {
            "daemon-test": ({"daemon", "generated"}, {"swift", "native", "scheme", "mac_release"}),
            "generated-files": ({"generated"}, {"swift", "daemon", "native", "scheme"}),
            "release-compile": ({"native", "mac_release"}, {"swift", "daemon", "generated", "scheme"}),
            "app-compile-fleet": ({"native", "mac_release"}, {"swift", "daemon", "generated", "scheme"}),
            "cmux-scheme-compile": ({"native", "scheme"}, {"swift", "daemon", "generated", "mac_release"}),
        }
        for job, (run, skip) in cases.items():
            with self.subTest(job=job):
                result = self.route_with_base(self.base_with_job_edited(job))
                self.assertEqual({tier for tier in run | skip if result[tier] == "true"}, run)
                self.assertEqual((result["full"], result["swift_targets"]), ("false", ""))

    def test_a_job_no_pull_request_runs_adds_no_tier(self):
        """#26896 changed only the DEV landing compile, which runs on feat-cmux-next pushes: its pull request
        ran every tier and still never ran that job. The base push runs it."""
        # The DEV landing jobs now run in their own push-only file (cmux-next-dev-landing.yml), outside the route.
        for job in ("release-compile-fast", "request-nightly-next"):
            with self.subTest(job=job):
                result = self.route_with_base(self.base_with_job_edited(job) if job != "request-nightly-next"
                                              else self.base_without("  request-nightly-next:\n", "  request-nightly-next:\n    continue-on-error: false\n"))
                for tier in ("macos", "swift", "daemon", "native", "full"):
                    self.assertEqual(result[tier], "false", tier)

    def test_jobs_beside_one_another_take_both_tiers(self):
        base = self.base_with_job_edited("swift-test")
        self.HEAD, head = base, self.HEAD  # edit the daemon job on top of the swift test one
        try:
            base = self.base_with_job_edited("daemon-test")
        finally:
            self.HEAD = head
        result = self.route_with_base(base)
        self.assertEqual({tier for tier in ("swift", "daemon", "generated", "native") if result[tier] == "true"},
                         {"swift", "daemon", "generated"})

    def test_a_changed_if_or_an_added_job_runs_every_tier(self):
        """A listed job's `if:` decides when it runs on every route, and a new or removed job is not listed."""
        job = yaml_jobs(self.HEAD)["swift-test"]
        self.assertEqual(self.HEAD.count(f"    if: {job['if']}\n"), 1)
        changed_if = self.HEAD.replace(f"    if: {job['if']}\n", "    if: ${{ needs.path_route.outputs.swift == 'true' }}\n")
        self.assertEqual(self.route_with_base(changed_if)["full"], "true")
        start = self.HEAD.index("  swift-test:\n")
        removed = self.HEAD[:start] + self.HEAD[start:].replace("  swift-test:\n", "  swift-test-old:\n", 1)
        self.assertEqual(self.route_with_base(removed)["full"], "true")

    def test_a_job_change_beside_other_files_keeps_their_tiers(self):
        rust = "cmux-tui/crates/acpmux/src/hub/queue.rs"
        result = self.route_with_base(self.base_with_job_edited("cmux-scheme-compile"),
                                      [".github/workflows/cmux-next.yml", rust])
        alone = tiers([rust])
        self.assertEqual(result["daemon"], alone["daemon"])
        self.assertEqual((result["native"], result["scheme"], result["swift"]), ("true", "true", alone["swift"]))

    def test_the_job_tiers_cover_what_each_job_gates_on(self):
        """Each WORKFLOW_JOB_TIERS job of cmux-next.yml runs on a Mac or feeds a Mac job (the fleet gateways run
        on cmux-linux since #77235 and a Mac job needs them), so the router reads a change to it, and its
        tiers include every tier output its `if:` reads, so the tiers a change to it selects make that job run."""
        from cmux_next_route import WORKFLOW_JOB_TIERS, WORKFLOW_TIER_FIELDS, Route, linux_job
        jobs = yaml_jobs(self.HEAD)

        def needs(job):
            value = jobs[job].get("needs", [])
            return [value] if isinstance(value, str) else value

        reach = {name for name, job in jobs.items() if not linux_job(job, ROOT)}
        pending = list(reach)
        while pending:
            for need in needs(pending.pop()):
                if need in jobs and need not in reach:
                    reach.add(need)
                    pending.append(need)
        for job, job_tiers in WORKFLOW_JOB_TIERS.items():
            with self.subTest(job=job):
                self.assertIn(job, jobs)
                self.assertIn(job, reach, f"{job} runs only on Linux and no Mac job needs it")
                self.assertTrue(set(job_tiers) <= set(WORKFLOW_TIER_FIELDS) and all(hasattr(Route(), t) for t in job_tiers))
                read = set(re.findall(r"needs\.path_route\.outputs\.(\w+)", str(jobs[job].get("if", ""))))
                self.assertLessEqual(read & set(WORKFLOW_TIER_FIELDS), set(job_tiers))

    def test_a_matrix_runs_on_is_linux_only_when_every_cell_is(self):
        """linux_job reads runs-on per matrix cell (workflow_jobs.runs_on_label_cells). Read as one string,
        `${{ matrix.os }}` was never Linux, so an all-Linux matrix job counted as a Mac job and an edit to it
        ran every tier; a matrix with a Mac cell, or one nothing resolves, is still not Linux."""
        from cmux_next_route import linux_job

        def matrix(*values):
            return {"runs-on": "${{ matrix.os }}", "strategy": {"matrix": {"os": list(values)}}}
        self.assertTrue(linux_job(matrix("ubuntu-24.04", "ubuntu-22.04"), ROOT))
        self.assertFalse(linux_job(matrix("ubuntu-24.04", "macos-15"), ROOT))
        self.assertFalse(linux_job({"runs-on": "${{ matrix.os }}",
                                    "strategy": {"matrix": "${{ fromJSON(needs.a.outputs.m) }}"}}, ROOT))
        self.assertFalse(linux_job({"runs-on": ["self-hosted", "ubuntu-24.04"]}, ROOT))
        self.assertTrue(linux_job({"runs-on": "ubuntu-24.04"}, ROOT))
        self.assertFalse(linux_job({"steps": []}, ROOT))

    def test_never_on_pull_request(self):
        from cmux_next_route import never_on_pull_request
        jobs = yaml_jobs(self.HEAD)
        for job in ("release-compile-fast", "request-nightly-next",
                    "request-cmux-next-dev-publish", "dev-daily-tree-wait", "dev-daily-place",
                    # pr-pipeline.yml's `mac` job runs a pull request's fast tier (note-556).
                    "fast-tier"):
            self.assertTrue(never_on_pull_request(job, jobs), job)
        for job in ("swift-test", "daemon-test", "generated-files", "release-compile", "app-compile-fleet",
                    "cmux-scheme-compile", "macos-placement", "path_route", "web-bundles"):
            self.assertFalse(never_on_pull_request(job, jobs), job)
        synthetic = {
            "push": {"if": "${{ !cancelled() && github.event_name == 'push' }}"},
            "either": {"if": "${{ github.event_name == 'push' || github.event_name == 'pull_request' }}"},
            "grouped": {"if": "${{ (github.event_name == 'push' && a || inputs.dev_daily == true) && b }}"},
            "half": {"if": "${{ (github.event_name == 'push' || b) && c }}"},
            "after": {"needs": ["push"], "if": "${{ needs.push.result == 'success' }}"},
            "unlisted": {"if": "${{ needs.push.result == 'success' }}"},
            "maybe": {"needs": "push", "if": "${{ always() && needs.push.result != 'success' }}"},
            "none": {}, "nested": {"if": "${{ github.event_name == 'push' && ${{ x }} }}"},
        }
        self.assertEqual({name for name in synthetic if never_on_pull_request(name, synthetic)},
                         {"push", "grouped", "after"})


    def test_top_level_env_runs_every_tier(self):
        base = self.base_without("  CI_CACHE_R2_PUBLIC_URL: ${{ vars.CI_CACHE_R2_PUBLIC_URL || 'https://ci-cache.cmux.com' }}",
                                 "  CI_CACHE_R2_PUBLIC_URL: https://old.example")
        self.assertEqual(self.route_with_base(base)["full"], "true")

    def test_an_unknown_or_unreadable_base_runs_every_tier(self):
        self.assertEqual(self.route_with_base(None)["full"], "true")
        self.assertEqual(self.route_with_base("jobs: [")["full"], "true")
        self.assertEqual(self.route_with_base("name: no jobs\n")["full"], "true")

    def test_linux_runs_on(self):
        from cmux_next_route import linux_runs_on
        linux = ("ubuntu-24.04",
                 "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || vars.CI_CLOUD_OVERFLOW_SAVED && 'blacksmith-16vcpu-ubuntu-2404' || 'blacksmith-4vcpu-ubuntu-2404' }}",
                 "${{ !startsWith(vars.LINUX_RUNNER, 'blacksmith-') && vars.LINUX_RUNNER || 'blacksmith-32vcpu-ubuntu-2404' }}")
        mac = ("macos-26", None, "", "${{ needs.macos-placement.outputs.runner }}",
               "${{ vars.MACOS_RUNNER_26 || 'blacksmith-6vcpu-ubuntu-2404' }}",
               "${{ github.event_name == 'push' && 'ubuntu-24.04' || 'glaeda-gui-std-xcode-26.6' }}",
               "${{ inputs.runner || 'ubuntu-24.04' }}",
               "${{ github.event_name == 'push' && 'ubuntu-24.04' || github.event.inputs.label }}",
               "${{ vars.X && 'ubuntu-24.04' || format('{0}', needs.a.outputs.runner) }}",
               "${{ (vars.X && 'ubuntu-24.04' || needs.a.outputs.runner) }}",
               "blacksmith-${{ vars.LINUX_RUNNER }}")
        for value in linux:
            self.assertTrue(linux_runs_on(value), value)
        for value in mac:
            self.assertFalse(linux_runs_on(value), value)


def yaml_jobs(text: str) -> dict:
    import yaml
    return yaml.load(text, Loader=getattr(yaml, "CBaseLoader", yaml.BaseLoader))["jobs"]


class RunnerAndScriptRoutes(unittest.TestCase):
    """#5424 fix 3: a pull request of workflows, scripts or tests runs swift test and the daemon suites only
    when a Swift target or one of those jobs reads what it changed."""

    def test_an_unrelated_workflow_runs_no_mac_tier(self):
        result = tiers([".github/workflows/ci-web.yml"])
        for tier in ("macos", "swift", "daemon", "native"):
            self.assertEqual(result[tier], "false", tier)

    def test_a_python_only_script_runs_no_swift_test_or_daemon(self):
        for script in ("scripts/ci/triage-radar.py", "scripts/cmux-next/gen-layout-grid.py"):
            with self.subTest(script=script):
                result = tiers([script])
                self.assertEqual((result["swift"], result["daemon"], result["full"]), ("false", "false", "false"))

    def test_scripts_the_swift_test_and_daemon_jobs_run_or_tests_read_keep_them(self):
        self.assertEqual(tiers(["scripts/cmux-next/swift-test-with-hang-sampler.sh"])["full"], "true")
        self.assertEqual(tiers(["scripts/cmux-next/tests/bundle-server-helper.test.sh"])["swift"], "true")
        pin = tiers(["scripts/cmux-next/pin-cmux-tui.sh"])
        self.assertEqual((pin["swift"], pin["daemon"]), ("true", "true"))
        self.assertEqual(tiers(["scripts/cmux-next/check-daemon-capabilities.sh"])["daemon"], "true")

    def test_a_script_a_build_phase_runs_keeps_the_compiles_not_swift_test(self):
        """A script only the Xcode app's build phases run is the scheme compile's: the fleet compiles (SwiftPM
        package and app executable) and the Mac Release compile (package scheme CmuxNextApp) run no build phase.
        The web bundle build runs before every package build, so it keeps `native`."""
        for script in ("scripts/build-diff-sidecar.sh", "scripts/cmux-next/build-mobile-host.sh"):
            with self.subTest(script=script):
                result = tiers([script])
                self.assertEqual((result["native"], result["scheme"], result["swift"], result["daemon"]),
                                 ("false", "true", "false", "false"))
        result = tiers(["scripts/cmux-next/build-web-bundles.sh"])
        self.assertEqual((result["native"], result["swift"], result["daemon"]), ("true", "false", "false"))

    def test_a_rust_only_change_runs_the_daemon_tier_not_swift_test(self):
        result = tiers(["cmux-tui/crates/acpmux/src/hub/queue.rs"])
        self.assertEqual((result["daemon"], result["swift"], result["native"]), ("true", "false", "false"))


class PushAttribution(unittest.TestCase):
    def test_bisect_history_probes_midpoints_and_names_adjacent_green_red(self):
        commits = [f"c{i}" for i in range(1, 33)]
        runs = [("green", {"job": "success"})] + [
            (sha, {"job": "success" if i < 13 else "failure"}) for i, sha in enumerate(commits, 1)
        ]
        verdict = bisect_history(["job"], runs, "green", commits)["job"]
        self.assertEqual((verdict["method"], verdict["green"], verdict["culprit"]), ("bisect", "c12", "c13"))
        self.assertEqual([p["sha"] for p in verdict["probes"]], ["c16", "c8", "c12", "c14", "c13"])
        self.assertEqual([p["conclusion"] for p in verdict["probes"]],
                         ["failure", "success", "success", "failure", "failure"])

    def test_bisect_history_rejects_non_monotonic_failure(self):
        runs = [("green", {"job": "success"}), ("c1", {"job": "failure"}),
                ("c2", {"job": "success"}), ("c3", {"job": "failure"})]
        verdict = bisect_history(["job"], runs, "green", ["c1", "c2", "c3"])["job"]
        self.assertEqual(verdict["method"], "unresolved")
        self.assertIn("not monotonic", verdict["reason"])
        self.assertEqual(verdict["probes"], [])

    def test_bisect_history_requires_explicit_complete_consistent_verdicts(self):
        for value in ("skipped", "cancelled", "timed_out", "startup_failure", "neutral", "", None):
            with self.subTest(value=value):
                runs = [("green", {"job": "success"}), ("c1", {"job": value}), ("c2", {"job": "failure"})]
                self.assertEqual(bisect_history(["job"], runs, "green", ["c1", "c2"])["job"]["method"], "unresolved")
        for runs in (
            [("green", {"job": "success"}), ("c2", {"job": "failure"})],
            [("green", {"job": "failure"}), ("c1", {"job": "success"}), ("c2", {"job": "failure"})],
            [("green", {"job": "success"}), ("c1", {"job": "success"}),
             ("c1", {"job": "failure"}), ("c2", {"job": "failure"})],
        ):
            self.assertEqual(bisect_history(["job"], runs, "green", ["c1", "c2"])["job"]["method"], "unresolved")

    def test_bisect_history_never_falls_back_to_an_unvalidated_range(self):
        verdict = bisect_history(["job"], [("green", {"job": "success"}), ("c2", {"job": "failure"})],
                                 "green", [])["job"]
        self.assertEqual(verdict["method"], "unresolved")
        self.assertIsNone(verdict["culprit"])

    def test_bisect_history_keeps_unresolved_when_midpoint_budget_runs_out(self):
        runs = [("green", {"job": "success"})] + [(f"c{i}", {"job": "failure"}) for i in range(8)]
        verdict = bisect_history(["job"], runs, "green", [f"c{i}" for i in range(8)], max_probes=1)["job"]
        self.assertEqual(verdict["method"], "unresolved")
        self.assertEqual(len(verdict["probes"]), 1)

    def test_compare_walks_first_parents_without_reversing_github_order(self):
        import cmux_next_push_attribution as attribution
        a, b, c, side = (x * 40 for x in "abcd")
        payload = {"status": "ahead", "merge_base_commit": {"sha": a}, "total_commits": 3,
                   "commits": [{"sha": side, "parents": [{"sha": a}]},
                               {"sha": b, "parents": [{"sha": a}, {"sha": side}]},
                               {"sha": c, "parents": [{"sha": b}]}]}
        with mock.patch.object(attribution, "gh_api", return_value=payload):
            self.assertEqual(attribution.compare_commits("o/r", a, c), [b, c])
        payload["total_commits"] = 4
        with mock.patch.object(attribution, "gh_api", return_value=payload):
            self.assertEqual(attribution.compare_commits("o/r", a, c), [])
        payload.update(total_commits=3, merge_base_commit={"sha": side})
        with mock.patch.object(attribution, "gh_api", return_value=payload):
            self.assertEqual(attribution.compare_commits("o/r", a, c), [])

    def test_range_and_culprit_come_from_first_parent_git_history(self):
        """Squash subjects name their pull requests from local git; only commits git cannot name
        (a rebase merge, a direct push) share one GraphQL lookup, and nothing asks compare or
        commits/{sha}/pulls."""
        import os
        import subprocess
        import tempfile
        import cmux_next_push_attribution as attribution

        with tempfile.TemporaryDirectory() as repo:
            def git(*args):
                return subprocess.run(["git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@example.com", *args],
                                      check=True, capture_output=True, text=True).stdout.strip()
            git("init", "-q")
            shas = []
            for subject in ("base", "feat: one (#11)", "fix: rebased, no number", "Revert \"x (#9)\" (#12)", "two (#11)"):
                git("commit", "-q", "--allow-empty", "-m", subject)
                shas.append(git("rev-parse", "HEAD"))
            git("checkout", "-q", "-b", "side", shas[1])
            git("commit", "-q", "--allow-empty", "-m", "side (#99)")
            git("checkout", "-q", "-")
            git("merge", "-q", "--no-ff", "-m", "Merge pull request #13 from o/side", "side")
            shas.append(git("rev-parse", "HEAD"))
            base, head = shas[0], shas[-1]
            asked = []
            cwd = os.getcwd()
            os.chdir(repo)
            try:
                with mock.patch.object(attribution, "gh_api", side_effect=lambda path: self.fail(f"REST read {path}")), \
                     mock.patch.object(attribution, "merged_pulls_batch",
                                       side_effect=lambda r, unnamed, b: asked.append(unnamed) or {unnamed[0]: [20]}):
                    self.assertEqual(attribution.pull_requests("o/r", base, head, "feat-cmux-next"), [11, 20, 12, 13])
                    self.assertEqual(asked, [[shas[2]]])
                    self.assertEqual(attribution.compare_commits("o/r", base, head), shas[1:])
                    self.assertEqual(attribution.pull_requests_for_commit("o/r", shas[3], "feat-cmux-next"), [12])
                # A base off the fetched first-parent chain falls back to the API.
                with mock.patch.object(attribution, "gh_api", return_value={"commits": []}) as api:
                    self.assertEqual(attribution.pull_requests("o/r", "f" * 40, head, "feat-cmux-next"), [])
                    api.assert_called_once()
            finally:
                os.chdir(cwd)

    def test_reads_use_the_read_token_and_retry_on_the_workflow_token(self):
        import subprocess
        import cmux_next_push_attribution as attribution
        calls = []

        def run(args, **kwargs):
            token = (kwargs.get("env") or {}).get("GH_TOKEN", "workflow")
            calls.append(token)
            if token == "app":
                raise subprocess.CalledProcessError(1, args)
            return subprocess.CompletedProcess(args, 0, stdout="{}")

        with mock.patch.dict("os.environ", {"GH_READ_TOKEN": "app"}), \
             mock.patch.object(attribution.subprocess, "run", side_effect=run):
            self.assertEqual(attribution.gh_api("repos/o/r/actions/runs/1/jobs"), {})
        self.assertEqual(calls, ["app", "workflow"])

    def test_culprit_mapping_requires_the_prs_actual_merge_commit(self):
        import cmux_next_push_attribution as attribution
        pulls = [{"number": 7, "merged_at": "now", "base": {"ref": "feat-cmux-next"}, "merge_commit_sha": "other"}]
        with mock.patch.object(attribution, "gh_api", return_value=pulls):
            self.assertEqual(attribution.pull_requests_for_commit("o/r", "sha", "feat-cmux-next"), [])
        pulls[0]["merge_commit_sha"] = "sha"
        with mock.patch.object(attribution, "gh_api", return_value=pulls):
            self.assertEqual(attribution.pull_requests_for_commit("o/r", "sha", "feat-cmux-next"), [7])

    def test_main_includes_current_jobs_and_notifies_proved_culprit_owner(self):
        import cmux_next_push_attribution as attribution
        lower, culprit, head = (x * 40 for x in "abc")
        runs = [{"id": 1, "head_sha": lower, "status": "completed"},
                {"id": 2, "head_sha": culprit, "status": "completed"}]
        jobs = {1: {"check": "success"}, 2: {"check": "failure"}, 3: {"check": "failure"}}
        writes = []
        with mock.patch.object(attribution, "run_jobs", side_effect=lambda repo, run_id: attribution.JobVerdicts(jobs[run_id], jobs[run_id])), \
             mock.patch.object(attribution, "gh_api", side_effect=lambda path: {"user": {"login": "alice"}}
                               if path.endswith("/pulls/7") else {"workflow_runs": runs}), \
             mock.patch.object(attribution, "compare_commits", return_value=[culprit, head]), \
             mock.patch.object(attribution, "pull_requests", return_value=[]), \
             mock.patch.object(attribution, "pull_requests_for_commit", return_value=[7]), \
             mock.patch.object(attribution.pr_status, "upsert", side_effect=lambda *args, **kwargs: writes.append(args)):
            self.assertEqual(attribution.main(["--repo", "o/r", "--run-id", "3", "--sha", head,
                                               "--last-known-green", lower]), 0)
        self.assertEqual(len(writes), 1)
        self.assertEqual(writes[0][:3], ("o/r", 7, "push-culprit"))
        self.assertIn("@alice", writes[0][3])
        self.assertIn("Bisected completed CI verdicts", writes[0][3])
        self.assertIn(culprit, writes[0][3])

    def test_run_jobs_refuses_ambiguous_incomplete_or_unfinished_receipts(self):
        import cmux_next_push_attribution as attribution
        for payload in (
            {"total_count": 2, "jobs": [{"name": "job", "status": "completed", "conclusion": "success"}]},
            {"jobs": [{"name": "job", "status": "completed", "conclusion": "success"},
                      {"name": "job", "status": "completed", "conclusion": "failure"}]},
            {"jobs": [{"name": "job", "status": "in_progress", "conclusion": "success"}]},
        ):
            with mock.patch.object(attribution, "gh_api", return_value=payload):
                self.assertNotIn(attribution.run_jobs("o/r", 1).proof.get("job"), ("success", "failure"))

    def test_release_compile_alternatives_preserve_the_active_failure_in_either_order(self):
        import cmux_next_push_attribution as attribution
        skipped = {"name": "Release compile", "status": "completed", "conclusion": "skipped"}
        failed = {"name": "Release compile", "status": "completed", "conclusion": "failure",
                  "steps": [{"name": "Release compile", "status": "completed", "conclusion": "failure"}]}
        for jobs in ([skipped, failed], [failed, skipped]):
            with mock.patch.object(attribution, "gh_api", return_value={"jobs": jobs}):
                got = attribution.run_jobs("o/r", 1)
                self.assertEqual(attribution.failed_jobs(got), ["Release compile"])
                self.assertEqual(got.proof, {"Release compile": "failure"})

    def test_current_head_conflicting_receipts_cannot_notify_an_exact_culprit(self):
        import cmux_next_push_attribution as attribution
        lower, head = "a" * 40, "b" * 40
        jobs = {1: {"check": "success"}, 2: {"check": "success"}, 3: {"check": "failure"}}
        runs = [{"id": 1, "head_sha": lower, "status": "completed"},
                {"id": 2, "head_sha": head, "status": "completed"}]
        writes = []
        with mock.patch.object(attribution, "run_jobs", side_effect=lambda repo, run_id: attribution.JobVerdicts(jobs[run_id], jobs[run_id])), \
             mock.patch.object(attribution, "gh_api", return_value={"workflow_runs": runs}), \
             mock.patch.object(attribution, "compare_commits", return_value=[head]), \
             mock.patch.object(attribution, "pull_requests", return_value=[]), \
             mock.patch.object(attribution, "pull_requests_for_commit", return_value=[7]), \
             mock.patch.object(attribution.pr_status, "upsert", side_effect=lambda *args, **kwargs: writes.append(args)):
            self.assertEqual(attribution.main(["--repo", "o/r", "--run-id", "3", "--sha", head,
                                               "--last-known-green", lower]), 0)
        self.assertEqual(writes, [])

    def test_checkout_only_failure_is_not_a_bisection_receipt(self):
        import cmux_next_push_attribution as attribution
        payload = {"jobs": [{"name": "job", "status": "completed", "conclusion": "failure", "steps": [
            {"name": "Checkout", "status": "completed", "conclusion": "failure"},
            {"name": "Run the tests", "status": "completed", "conclusion": "skipped"}]}]}
        with mock.patch.object(attribution, "gh_api", return_value=payload):
            self.assertEqual(attribution.run_jobs("o/r", 1).get("job"), "failure")
            self.assertNotEqual(attribution.run_jobs("o/r", 1).proof.get("job"), "failure")

    def test_only_completed_check_steps_supply_exact_receipts(self):
        import cmux_next_push_attribution as attribution
        for result in ("success", "failure"):
            with self.subTest(result=result):
                payload = {"jobs": [{"name": "job", "status": "completed", "conclusion": result,
                                    "steps": [{"name": "Run the daemon tests", "status": "completed",
                                               "conclusion": result}]}]}
                with mock.patch.object(attribution, "gh_api", return_value=payload):
                    self.assertEqual(attribution.run_jobs("o/r", 1).proof, {"job": result})
        for name in ("Checkout", "Set up job", "Install test dependencies", "Record the Release compile admission"):
            payload = {"jobs": [{"name": "job", "status": "completed", "conclusion": "failure",
                                "steps": [{"name": name, "status": "completed", "conclusion": "failure"}]}]}
            with mock.patch.object(attribution, "gh_api", return_value=payload):
                self.assertEqual(attribution.run_jobs("o/r", 1).proof, {"job": ""})

    def test_repeated_push_failures_edit_the_shared_status_comment(self):
        import cmux_next_push_attribution as attribution
        import pr_status

        comments = [{"id": 1, "user": {"login": pr_status.BOT},
                     "body": pr_status.render({"checks": "Existing check evidence"})},
                    {"id": 2, "user": {"login": pr_status.BOT},
                     "body": "<!-- cmux-next-push-attribution:10 -->\nOld failure"}]
        writes = []

        def api(method, path, payload):
            if method == "GET":
                return comments
            writes.append((method, path))
            number = int(path.rsplit("/", 1)[-1])
            if method == "PATCH":
                next(c for c in comments if c["id"] == number)["body"] = payload["body"]
            elif method == "DELETE":
                comments[:] = [c for c in comments if c["id"] != number]
            else:
                self.fail(f"unexpected timeline comment: {method} {path}")

        real_upsert = pr_status.upsert
        def upsert(*args, **kwargs):
            return real_upsert(*args, **kwargs, api=api, sleep=None)

        with mock.patch.object(attribution, "run_jobs", return_value=attribution.JobVerdicts({"check": "failure"}, {"check": "failure"})), \
             mock.patch.object(attribution, "gh_api", side_effect=lambda path: comments if "/comments" in path else {"workflow_runs": []}), \
             mock.patch.object(attribution, "never_passed", return_value=[]), \
             mock.patch.object(attribution, "last_green", return_value="good"), \
             mock.patch.object(attribution, "pull_requests", return_value=[7]), \
             mock.patch.object(pr_status, "upsert", side_effect=upsert):
            for run_id in (11, 12, 12):
                self.assertEqual(attribution.main(["--repo", "o/r", "--run-id", str(run_id),
                                                   "--sha", "head"]), 0)
        self.assertEqual([method for method, _ in writes], ["PATCH", "DELETE", "PATCH"])
        self.assertEqual(len(comments), 1)
        sections = pr_status.parse(comments[0]["body"])
        self.assertEqual(sections["checks"], "Existing check evidence")
        self.assertIn("<!-- cmux-next-push-attribution:12 -->", sections["push-attribution"])

    def test_a_base_tier_run_starts_the_range_at_the_commit_it_tested(self):
        """cmuxterm-hq#5424: the base Mac tier runs in `cmux-next base tier · <sha>` dispatches. Its
        same-tree run's head_sha is the branch tip when it started, not the commit it tested, so the
        range since the last pass starts at the sha in the run's name."""
        import cmux_next_push_attribution as attribution

        tested, newer, red = "a" * 40, "b" * 40, "c" * 40
        runs = [{"id": 30, "head_sha": newer, "status": "completed", "display_title": f"cmux-next base tier · {tested}"},
                {"id": 20, "head_sha": "d" * 40, "status": "completed", "display_title": "cmux-next · " + "d" * 40}]
        self.assertEqual(attribution.tested_sha(runs[0]), tested)
        self.assertEqual(attribution.tested_sha({"head_sha": newer, "display_title": "cmux NEXT DEV daily"}), newer)
        jobs = {40: {"cmux-next daemon tests": "failure"}, 30: {"cmux-next daemon tests": "success"},
                20: {"cmux-next daemon tests": "skipped"}}
        ranges = []
        with mock.patch.object(attribution, "run_jobs", side_effect=lambda repo, run_id: attribution.JobVerdicts(jobs[run_id], jobs[run_id])), \
             mock.patch.object(attribution, "gh_api", return_value={"workflow_runs": runs}), \
             mock.patch.object(attribution, "pull_requests",
                               side_effect=lambda repo, good, head, branch: ranges.append((good, head)) or []):
            self.assertEqual(attribution.main(["--repo", "o/r", "--run-id", "40", "--sha", red,
                                               "--events", "push,workflow_dispatch"]), 0)
        self.assertEqual(ranges, [(tested, red)])

    def test_skipped_jobs_do_not_end_the_range(self):
        earlier = [
            ("c3", {"cmux-next swift test": "skipped"}),
            ("c2", {"cmux-next swift test": "failure"}),
            ("c1", {"cmux-next swift test": "success"}),
        ]
        self.assertEqual(last_green(["cmux-next swift test"], earlier), "c1")

    def test_the_range_covers_every_failed_job(self):
        earlier = [
            ("c2", {"cmux-next swift test": "success", "cmux-next generated files": "failure"}),
            ("c1", {"cmux-next swift test": "success", "cmux-next generated files": "success"}),
        ]
        self.assertEqual(last_green(["cmux-next generated files", "cmux-next swift test"], earlier), "c1")

    def test_no_pass_means_no_range(self):
        self.assertIsNone(last_green(["cmux-next swift test"], [("c1", {"cmux-next swift test": "failure"})]))

    def test_a_job_that_never_passed_does_not_hide_the_others_range(self):
        """The checks job ran on pushes from 10-19, red on the base; swift test's culprits still count."""
        earlier = [("c1", {"cmux-next swift test": "success", "cmux-next checks": "failure"})]
        failed = ["cmux-next checks", "cmux-next swift test"]
        self.assertEqual(never_passed(failed, earlier), ["cmux-next checks"])
        attributable = [name for name in failed if name not in never_passed(failed, earlier)]
        self.assertEqual(last_green(attributable, earlier), "c1")

    def test_a_long_red_range_comments_on_nobody(self):
        """The first push on ae20394 would have named 22 PRs for one known crash."""
        self.assertTrue(should_comment(list(range(MAX_COMMENTED_PRS))))
        self.assertFalse(should_comment(list(range(MAX_COMMENTED_PRS + 1))))
        self.assertFalse(should_comment(list(range(22))))
        self.assertFalse(should_comment([]))

    def test_reporting_jobs_are_not_culprits(self):
        self.assertEqual(failed_jobs({"cmux-next swift test": "failure", "cmux-next push attribution": "failure",
                                      "cmux-next checks": "success"}), ["cmux-next swift test"])


class RouteLabels(unittest.TestCase):
    """The route step reads the pull request's live labels on every attempt, and the event's only when that read fails.

    #57329: a synchronize event delivered after full-ci was added carried no labels and, sharing the concurrency
    group, cancelled the labeled run (docs/ci/cmux-next-workflow-notes.md#note-97). A re-run keeps its event, so
    adding full-ci or dev-build and re-running routes on the live labels too.
    """

    def run_route(self, attempt: str, gh_fails: bool = False) -> tuple[str, list[str]]:
        import os
        import subprocess
        import tempfile
        import yaml
        workflow = _load_workflow_safe(ROOT / ".github/workflows/cmux-next.yml")
        step = next(s for s in workflow["jobs"]["path_route"]["steps"] if s.get("id") == "route")
        with tempfile.TemporaryDirectory() as tmp:
            repo, bin_dir = Path(tmp) / "repo", Path(tmp) / "bin"
            (repo / "scripts/ci").mkdir(parents=True)
            (repo / "scripts/cmux-next").mkdir(parents=True)
            bin_dir.mkdir()
            (repo / "scripts/ci/cmux_next_route.py").write_text(
                "import sys, pathlib\n"
                "args = sys.argv[1:]\n"
                "pathlib.Path(sys.argv[0]).with_name('labels.txt').write_text(args[args.index('--labels') + 1])\n")
            (repo / "scripts/cmux-next/cmux-tui-tree-inputs.txt").write_text("tree cmux-tui\n")
            gh_log = Path(tmp) / "gh.log"
            (bin_dir / "gh").write_text(f'#!/usr/bin/env bash\necho "$*" >> {gh_log}\n'
                                        + ("exit 1\n" if gh_fails else "echo dev-build\n"))
            (bin_dir / "gh").chmod(0o755)
            git = ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@example.com"]
            subprocess.run(["git", "init", "-q", str(repo)], check=True)
            subprocess.run([*git, "add", "-A"], check=True)
            subprocess.run([*git, "commit", "-qm", "base"], check=True)
            (repo / "webviews.txt").write_text("x\n")
            subprocess.run([*git, "add", "-A"], check=True)
            subprocess.run([*git, "commit", "-qm", "head"], check=True)
            out = Path(tmp) / "out"
            # Every variable the step's env block sets exists on a runner, so the fixture sets each one
            # (empty unless named below): a new env line under `set -u` no longer fails this test
            # (#44253 added SAME_REPO_PR and the step stopped at "unbound variable").
            step_env = {name: "" for name in step.get("env", {})}
            env = {**step_env, **os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}", "EVENT_NAME": "pull_request",
                   "PR_NUMBER": "7", "GITHUB_REPOSITORY": "o/r", "GITHUB_RUN_ATTEMPT": attempt,
                   "EVENT_LABELS": "full-ci,risk:low", "RUNNER_TEMP": tmp, "GITHUB_OUTPUT": str(out),
                   "GITHUB_STEP_SUMMARY": str(Path(tmp) / "summary"), "DEV_DAILY": "false",
                   "DEV_DAILY_SHA": "", "SAME_TREE_SHA": "", "GH_TOKEN": "t"}
            result = subprocess.run(["bash", "-e", "-c", step_run(step)], cwd=repo, env=env,
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            labels = (repo / "scripts/ci/labels.txt").read_text()
            return labels, gh_log.read_text().splitlines() if gh_log.exists() else []

    def test_a_first_attempt_routes_on_the_event_labels(self):
        """Only when the live read fails (#57329); otherwise the first attempt routes on the live labels."""
        labels, gh_calls = self.run_route("1", gh_fails=True)
        self.assertEqual(labels, "full-ci,risk:low")
        self.assertEqual(len(gh_calls), 1)
        labels, gh_calls = self.run_route("1")
        self.assertEqual(labels, "dev-build")
        self.assertEqual(len(gh_calls), 1)
        self.assertIn("issues/7/labels", gh_calls[0])

    def test_a_rerun_routes_on_the_live_labels(self):
        labels, gh_calls = self.run_route("2")
        self.assertEqual(labels, "dev-build")
        self.assertEqual(len(gh_calls), 1)
        self.assertIn("issues/7/labels", gh_calls[0])


class DevDailySuperseded(unittest.TestCase):
    """A dev_daily dispatch whose feat-cmux-next tip moved before it started ends green with every tier off.

    Run 45753471212 (2026-11-26) exited 1 at "Classify pull request paths" with "dev_daily asked for X but
    feat-cmux-next moved to Y", so the feat-cmux-next run read as a base red and paged the incident desk though
    nothing was broken. The dispatcher counts a run only at the SHA it asked for, so a green one stands in for no tip.
    """

    TIERS = ("native", "swift_canary", "cmuxnext_swift", "mac_release", "macos", "scheme", "generated", "swift",
             "daemon", "full", "fast_tier")

    def classify(self, dev_daily_sha: str, github_sha: str, same_tree_sha: str = ""):
        import os
        import subprocess
        import tempfile
        import yaml
        workflow = _load_workflow_safe(ROOT / ".github/workflows/cmux-next.yml")
        step = next(s for s in workflow["jobs"]["path_route"]["steps"] if s.get("id") == "route")
        with tempfile.TemporaryDirectory() as tmp:
            out, summary = Path(tmp) / "out", Path(tmp) / "summary"
            env = {**{name: "" for name in step.get("env", {})}, **os.environ, "EVENT_NAME": "workflow_dispatch",
                   "DEV_DAILY": "true", "DEV_DAILY_SHA": dev_daily_sha, "GITHUB_SHA": github_sha,
                   "SAME_TREE_SHA": same_tree_sha, "GITHUB_REF": "refs/heads/feat-cmux-next",
                   "TIP_SWIFT_SUITE": "false", "TIP_DAEMON_SUITE": "false", "BASE_TIER": "false",
                   "RUNNER_TEMP": tmp, "GITHUB_OUTPUT": str(out), "GITHUB_STEP_SUMMARY": str(summary)}
            result = subprocess.run(["bash", "-e", str(ROOT / "scripts/ci/cmux-next-steps/classify-pull-request-paths.sh")],
                                    cwd=ROOT, env=env, capture_output=True, text=True)
            outputs = {}
            for line in (out.read_text().splitlines() if out.exists() else []):
                key, _, value = line.partition("=")
                outputs[key] = value  # a later line of an output wins, as on a runner
            return result, outputs, summary.read_text() if summary.exists() else ""

    def test_a_moved_tip_ends_green_with_every_tier_off(self):
        result, outputs, summary = self.classify("a" * 40, "b" * 40)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("::notice title=cmux-next dev_daily superseded::", result.stdout)
        self.assertNotIn("error:", result.stderr)
        self.assertEqual(outputs.get("superseded"), "true")
        for tier in self.TIERS:
            self.assertEqual(outputs.get(tier), "false", tier)
        self.assertIn("superseded dev-daily dispatch", summary)

    def test_the_asked_tip_still_builds_the_scheme(self):
        result, outputs, _ = self.classify("a" * 40, "a" * 40)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn("superseded", outputs)
        self.assertEqual(outputs.get("scheme"), "true")
        self.assertEqual(outputs.get("macos"), "true")

    def test_a_same_tree_mismatch_still_fails(self):
        result, _, _ = self.classify("a" * 40, "b" * 40, same_tree_sha="c" * 40)
        self.assertEqual(result.returncode, 1)
        self.assertIn("same-tree mode is", result.stderr)


class FfiRepinRoute(unittest.TestCase):
    """A pure app FFI re-pin runs compile and handler coverage; any other diff keeps every tier (2026-11-10: re-pin
    #40576 sat 2 h 49 min behind the Mac queue every Package.swift change took, and base stayed red on
    "Check the app FFI pin" from 13:36 to 18:25Z)."""

    MANIFEST = f"{PACKAGE}/Package.swift"
    PIN = f"{PACKAGE}/app-ffi-pin.json"  # the pin Package.swift's loader block reads (scripts/ci/app_ffi_pin.py)
    CRATE = "cmux-tui/crates/cmux-app-ffi"

    def setUp(self):
        import subprocess
        import tempfile
        from app_ffi_pin import read, rewrite
        self.read, self.rewrite = read, rewrite
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.repo = Path(self.tmp.name) / "repo"
        self.git = ["git", "-C", str(self.repo), "-c", "user.name=t", "-c", "user.email=t@example.com",
                    "-c", "commit.gpgsign=false"]
        subprocess.run(["git", "init", "-q", str(self.repo)], check=True)
        (self.repo / PACKAGE).mkdir(parents=True)
        for path in (self.MANIFEST, self.PIN):
            (self.repo / path).write_text((ROOT / path).read_text(encoding="utf-8"), encoding="utf-8")
        (self.repo / self.CRATE / "src").mkdir(parents=True)
        (self.repo / self.CRATE / "Cargo.toml").write_text('[package]\nname = "cmux-app-ffi"\n')
        self.old_source = self.commit({f"{self.CRATE}/src/lib.rs": "// v1\n"}, "ffi v1")
        self.new_source = self.commit({f"{self.CRATE}/src/lib.rs": "// v2\n"}, "ffi v2")
        self.commit({"README.md": "unrelated\n"}, "base")

    def commit(self, files: dict[str, str], message: str) -> str:
        import subprocess
        for path, text in files.items():
            (self.repo / path).parent.mkdir(parents=True, exist_ok=True)
            (self.repo / path).write_text(text, encoding="utf-8")
        subprocess.run([*self.git, "add", "-A"], check=True)
        subprocess.run([*self.git, "commit", "-qm", message], check=True)
        return subprocess.run([*self.git, "rev-parse", "HEAD"], check=True, capture_output=True,
                              text=True).stdout.strip()

    def repin(self, sha: str, extra: dict[str, str] | None = None, edit=lambda text: text) -> list[str]:
        """Commit a head that pins cmux-app-ffi-SHA (plus EXTRA files and EDIT of Package.swift); its changed files."""
        import subprocess
        pin, text = self.rewrite((self.repo / self.PIN).read_text(encoding="utf-8"),
                                 (self.repo / self.MANIFEST).read_text(encoding="utf-8"), sha, "ab" * 32)
        self.commit({self.PIN: pin, self.MANIFEST: edit(text), **(extra or {})}, "re-pin")
        return subprocess.run([*self.git, "diff", "--no-renames", "--name-only", "HEAD^1", "HEAD"], check=True,
                              capture_output=True, text=True).stdout.split()

    def test_a_pure_repin_routes_to_compile_and_handler_coverage(self):
        changed = self.repin(self.new_source)
        reason = cmux_next_route.pure_ffi_repin(self.repo, changed, "HEAD^1")
        self.assertIsNotNone(reason)
        self.assertIn(self.new_source[:12], reason)
        result = outputs(route(ROOT, "pull_request", changed, set(), repin=reason))
        self.assertEqual(result["native"], "true")
        self.assertEqual(result["mac_release"], "true", "the Mac Release compile stays the no-verdict fallback")
        self.assertEqual(result["macos"], "true")
        self.assertEqual(result["fast_tier"], "true")
        self.assertEqual(result["ffi_repin"], "true", "both runners select only HandlerCoverageTests")
        for tier in ("full", "scheme", "generated", "swift", "daemon"):
            self.assertEqual(result[tier], "false", tier)

    def test_the_same_files_without_the_repin_reason_run_every_tier(self):
        self.assertEqual(tiers([self.MANIFEST])["full"], "true")
        self.assertEqual(tiers([self.PIN])["full"], "true")
        self.assertEqual(tiers([self.MANIFEST, self.PIN])["full"], "true")

    def test_a_label_asking_for_more_keeps_every_tier(self):
        changed = self.repin(self.new_source)
        reason = cmux_next_route.pure_ffi_repin(self.repo, changed, "HEAD^1")
        for label in ("full-ci", "dev-build"):
            result = outputs(route(ROOT, "pull_request", changed, {label}, repin=reason))
            self.assertEqual(result["full"] if label == "full-ci" else result["scheme"], "true", label)

    def test_a_second_changed_file_is_not_a_repin(self):
        changed = self.repin(self.new_source, extra={"README.md": "changed too\n"})
        self.assertEqual(sorted(changed), sorted([self.MANIFEST, self.PIN, "README.md"]))
        self.assertIsNone(cmux_next_route.pure_ffi_repin(self.repo, changed, "HEAD^1"))
        self.assertEqual(outputs(route(ROOT, "pull_request", changed, set(), repin=None))["full"], "true")

    def test_another_package_swift_edit_is_not_a_repin(self):
        changed = self.repin(self.new_source, edit=lambda text: text.replace(
            "let appFFI: Target", "// a new dependency rides along\nlet appFFI: Target", 1))
        self.assertEqual(sorted(changed), sorted([self.MANIFEST, self.PIN]))
        self.assertIsNone(cmux_next_route.pure_ffi_repin(self.repo, changed, "HEAD^1"))

    def test_a_release_whose_sources_are_not_heads_is_not_a_repin(self):
        changed = self.repin(self.old_source)
        self.assertEqual(sorted(changed), sorted([self.MANIFEST, self.PIN]))
        self.assertIsNone(cmux_next_route.pure_ffi_repin(self.repo, changed, "HEAD^1"))

    def test_an_unpublished_or_unreadable_pin_is_not_a_repin(self):
        changed = self.repin("0" * 40)  # no such commit, and no origin to fetch it from
        self.assertIsNone(cmux_next_route.pure_ffi_repin(self.repo, changed, "HEAD^1"))
        self.assertIsNone(cmux_next_route.pure_ffi_repin(self.repo, changed, None))
        self.assertIsNone(cmux_next_route.pure_ffi_repin(self.repo, changed, "no-such-rev"))

    def test_an_unchanged_pin_is_not_a_repin(self):
        text = (self.repo / self.MANIFEST).read_text(encoding="utf-8")
        self.commit({self.MANIFEST: text + "// the pin is as it was\n"}, "not a re-pin")
        self.assertIsNone(cmux_next_route.pure_ffi_repin(self.repo, [self.MANIFEST], "HEAD^1"))
        self.assertIsNone(cmux_next_route.pure_ffi_repin(self.repo, [self.MANIFEST, self.PIN], "HEAD^1"))

    def test_a_pin_file_change_without_its_checksum_line_is_not_a_repin(self):
        # The loader's checksum line must move with the pin (SwiftPM caches the manifest by its text).
        import subprocess
        pin, _ = self.rewrite((self.repo / self.PIN).read_text(encoding="utf-8"),
                              (self.repo / self.MANIFEST).read_text(encoding="utf-8"), self.new_source, "ab" * 32)
        text = (self.repo / self.MANIFEST).read_text(encoding="utf-8")
        self.commit({self.PIN: pin, self.MANIFEST: text + "// another line\n"}, "pin file only")
        changed = subprocess.run([*self.git, "diff", "--name-only", "HEAD^1", "HEAD"], check=True,
                                 capture_output=True, text=True).stdout.split()
        self.assertEqual(sorted(changed), sorted([self.MANIFEST, self.PIN]))
        self.assertIsNone(cmux_next_route.pure_ffi_repin(self.repo, changed, "HEAD^1"))


class HotOnlyRoute(unittest.TestCase):
    """Leo, 2026-11-15: "if it's only needing to swap out the app, isn't there like a more minimal set of CI that we
    can get it to do". A pull request a running app takes live (web bundle sources, daemon Rust hot-apply.py swaps)
    runs no app compile or package test tier; the daemon tier stays. Anything else keeps the full routing."""

    APP_TIERS = ("native", "scheme", "swift", "generated", "fast_tier", "mac_release", "swift_canary")

    def assert_hot(self, changed, layers):
        result = tiers(changed)
        self.assertEqual(result["hot_only"], "true", changed)
        self.assertEqual(result["hot_layers"], layers)
        for tier in self.APP_TIERS:
            self.assertEqual(result[tier], "false", tier)
        self.assertEqual(result["swift_targets"], "")
        return result

    def assert_not_hot(self, result):
        self.assertEqual(result["hot_only"], "false")
        self.assertEqual(result["hot_layers"], "")

    def test_web_only(self):
        result = self.assert_hot(["webviews/src/agent-session/pane.tsx", "webviews/src/agent-session/pane.css"], "web")
        # The daemon embeds the built bundle (webviews/ is a daemon-test input, #48817): its tier stays.
        self.assertEqual(result["daemon"], "true")
        self.assertEqual(result["macos"], "true")

    def test_onboarding_cloud_and_usage_billing_page_sources_stay_hot(self):
        for path in (
            "webviews/src/pages/onboarding/AgentsStep.tsx",
            "webviews/src/pages/cloud/CloudPage.tsx",
            "webviews/src/pages/cloud-pricing/CloudPricingSheetPage.tsx",
            "webviews/src/pages/chief-usage/UsageBillingPage.tsx",
        ):
            with self.subTest(path=path):
                result = self.assert_hot([path], "web")
                self.assertEqual(result["daemon"], "true")
                self.assertEqual(result["macos"], "true")

    def test_daemon_rust_only_keeps_the_daemon_tier(self):
        for changed in (["cmux-tui/crates/acpmux/src/lib.rs"],
                        ["cmux-tui/crates/acpmux/src/rpc.rs", "cmux-tui/crates/cmux-tui-core/src/lib.rs"]):
            with self.subTest(changed=changed):
                result = self.assert_hot(changed, "rust")
                self.assertEqual(result["daemon"], "true")
                self.assertEqual(result["macos"], "true")

    def test_web_and_daemon_rust_drop_the_app_compiles(self):
        """Before hot_only the web sources ran the scheme and Release compiles beside the daemon tier."""
        result = self.assert_hot(["cmux-tui/crates/acpmux/src/rpc.rs", "webviews/src/agent-session/acpmux/direct.ts"],
                                 "rust web")
        self.assertEqual(result["daemon"], "true")
        self.assertEqual(result["macos"], "true")

    def test_docs_and_ci_files_beside_a_hot_change_stay_hot(self):
        self.assert_hot(["webviews/src/agent-session/pane.tsx", "docs/cmux-next.md", "tests/test_ci_warm_sources.py"],
                        "web")

    def test_rust_beside_swift_runs_the_full_routing(self):
        result = tiers(["cmux-tui/crates/acpmux/src/lib.rs", f"{PACKAGE}/Sources/CmuxNextApp/WorkspaceSpawn.swift"])
        self.assert_not_hot(result)
        self.assertEqual(result["native"], "true")
        self.assertEqual(result["swift"], "true")
        self.assertEqual(result["daemon"], "true")

    def test_web_beside_resources_runs_the_app_compiles(self):
        for changed in (["webviews/src/agent-session/pane.tsx", "Resources/markdown-viewer/viewer-navigation.js"],
                        ["webviews/src/agent-session/pane.tsx", "App/Assets.xcassets/AppIcon.appiconset/Contents.json"],
                        ["cmux-tui/crates/acpmux/src/lib.rs", f"{PACKAGE}/Sources/CmuxNextApp/Resources/x.json"]):
            with self.subTest(changed=changed):
                result = tiers(changed)
                self.assert_not_hot(result)
                self.assertEqual(result["native"], "true")

    def test_rust_the_app_links_or_bundles_is_not_hot(self):
        """CCmuxAppFFI and the swift test job's crates need a new app (hot-apply.py linked_rust), as does Rust the
        scheme's build phases bundle (helper_rust)."""
        import cmux_next_route as route_module
        changed = [["cmux-tui/crates/cmux-app-ffi/src/lib.rs"], ["cmux-tui/rust-toolchain.toml"]]
        changed += [[p.rstrip("/") + "/src/lib.rs" if p.endswith("/") else p]
                    for p in route_module.scheme_phase_rust_inputs(ROOT)[:3] if p.startswith("cmux-tui/")]
        for paths in changed:
            with self.subTest(changed=paths):
                self.assert_not_hot(tiers(paths))

    def test_the_web_abi_and_files_a_swift_test_reads_are_not_hot(self):
        self.assert_not_hot(tiers(["webviews/src/web-abi.json"]))
        self.assert_not_hot(tiers(["webviews/test/fixtures/new-tab-intents.json"]))
        self.assert_not_hot(tiers(["cmux-tui/crates/acpmux/src/rpc.rs", "cmux-tui/spec/sdk-schema.json"]))

    def test_full_ci_dev_build_and_pushes_run_the_full_routing(self):
        changed = ["cmux-tui/crates/acpmux/src/rpc.rs", "webviews/src/agent-session/acpmux/direct.ts"]
        result = tiers(changed, labels=frozenset({"full-ci"}))
        self.assert_not_hot(result)
        self.assertEqual(result["full"], "true")
        result = tiers(changed, labels=frozenset({"dev-build"}))
        self.assert_not_hot(result)
        self.assertEqual(result["scheme"], "true")
        for event in ("push", "workflow_dispatch"):
            with self.subTest(event=event):
                result = tiers(changed, event=event)
                self.assert_not_hot(result)
                self.assertEqual(result["full"], "true")

    def test_the_replay_explains_the_dropped_app_tiers(self):
        import cmux_next_route_replay as replay
        changed = ["cmux-tui/crates/acpmux/src/rpc.rs", "webviews/src/agent-session/acpmux/direct.ts"]
        before = outputs(cmux_next_route.path_route(ROOT, "pull_request", changed, set()))
        self.assertEqual(before["native"], "true")
        result = route(ROOT, "pull_request", changed, set())
        verdict = replay.explain(before, outputs(result), list(result.reasons))
        self.assertEqual(verdict.kind, "explained", verdict.detail)
        # The reason never explains a dropped daemon tier.
        after = dict(outputs(result), daemon="false")
        self.assertEqual(replay.explain(before, after, list(result.reasons)).kind, "unexplained")

    def test_the_hot_only_flag_writes_only_the_hot_outputs(self):
        import tempfile
        with tempfile.TemporaryDirectory() as scratch:
            changed, output = Path(scratch) / "changed.txt", Path(scratch) / "output"
            for files, hot, layers in ((["webviews/src/agent-session/pane.tsx"], "true", "web"),
                                       ([f"{PACKAGE}/Sources/CmuxNextApp/WorkspaceSpawn.swift"], "false", "")):
                with self.subTest(files=files):
                    changed.write_text("\n".join(files) + "\n", encoding="utf-8")
                    output.write_text("", encoding="utf-8")
                    with mock.patch("builtins.print"):
                        cmux_next_route.main(["--hot-only", "--event", "pull_request", "--changed-files", str(changed),
                                              "--github-output", str(output)])
                    self.assertEqual(output.read_text(encoding="utf-8").splitlines(),
                                     [f"hot_only={hot}", f"hot_layers={layers}"])


def workflow_step(workflow: str, job: str, step: str) -> dict:
    import yaml
    document = _load_workflow_safe(ROOT / ".github" / "workflows" / workflow)
    return next(s for s in document["jobs"][job]["steps"] if s.get("name") == step)


class HotAwareWorkflows(unittest.TestCase):
    """Leo, 2026-11-15: "if it's only needing to swap out the app, isn't there like a more minimal set of CI that we
    can get it to do". The two feat-cmux-next pull request workflows outside cmux-next.yml that spent Mac time on
    hot-only pull requests (2026-11-08..14: tooling-tests 0.9 min, fleet-test-compile 0.4 min a PR) no longer do:
    tooling-tests is always on Linux, and fleet-test-compile reads the router's `--hot-only` verdict on the same
    merge-commit diff, so its test compile plan is empty. Anything else keeps its route, and a router failure reads as not hot."""

    HOT = ["webviews/src/agent-session/pane.tsx", "cmux-tui/crates/acpmux/src/lib.rs"]
    APP = ["webviews/src/agent-session/pane.tsx", f"{PACKAGE}/Sources/CmuxNextApp/WorkspaceSpawn.swift"]

    def run_step(self, script: str, cwd: Path, changed: list[str], labels: str = "") -> tuple[object, dict, str]:
        """Run a workflow step's script in `cwd` with a git whose merge-commit diff is `changed`."""
        import os
        import shutil
        import subprocess
        import tempfile
        with tempfile.TemporaryDirectory() as scratch:
            scratch_path = Path(scratch)
            (scratch_path / "bin").mkdir()
            files = scratch_path / "files.txt"
            files.write_text("".join(f"{path}\n" for path in changed), encoding="utf-8")
            fake = scratch_path / "bin" / "git"
            fake.write_text("#!/usr/bin/env bash\n"
                            'if [ "$1" = rev-parse ] && [ "$2" = HEAD^1 ]; then echo ' + "b" * 40 + "; exit 0; fi\n"
                            f'if [ "$1" = diff ] && [ "$2" = --no-renames ]; then cat {files}; exit 0; fi\n'
                            f'exec {shutil.which("git")} "$@"\n', encoding="utf-8")
            fake.chmod(0o755)
            output, summary = scratch_path / "output", scratch_path / "summary"
            env = {key: value for key, value in os.environ.items() if not key.startswith("GITHUB_")}
            env.update(PATH=f"{scratch_path / 'bin'}:{env.get('PATH', '')}", RUNNER_TEMP=scratch,
                       GITHUB_OUTPUT=str(output), GITHUB_STEP_SUMMARY=str(summary), EVENT_LABELS=labels)
            done = subprocess.run(["bash", "-c", script], cwd=cwd, env=env, capture_output=True, text=True,
                                  timeout=120)
            values = dict(line.split("=", 1) for line in output.read_text(encoding="utf-8").splitlines()
                          if "=" in line) if output.exists() else {}
            return done, values, summary.read_text(encoding="utf-8") if summary.exists() else ""

    def test_tooling_tests_uses_linux_for_internal_and_fork_pull_requests(self):
        import yaml
        guards = _load_workflow_safe(ROOT / ".github/workflows/cmux-next-guards.yml")
        self.assertNotIn("hot-route", guards["jobs"])
        # The job's eligibility and coalescing are covered in test_ci_tooling_steps.
        # A fork runs on hosted Linux. An internal change runs on the owned Linux pool (or the overflow label the repository variable names).
        self.assertEqual(
            guards["jobs"]["tooling-tests"]["runs-on"],
            "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
            "github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name != "
            "github.repository && 'ubuntu-24.04' || vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}",
        )

    # fleet-test-compile.yml: the plan step.

    def plan(self, changed: list[str], labels: str = "", fake_plan: str | None = "Packages/macOS/CmuxNext",
             router: str | None = None) -> tuple[object, dict, str]:
        """The plan step over `changed`, with a stand-in compile_test_plan.py printing `fake_plan` (None: the real
        one) and the real router (or `router`'s text in its place)."""
        import tempfile
        step = workflow_step("fleet-test-compile.yml", "plan", "Plan the test targets this change reaches")
        with tempfile.TemporaryDirectory() as work:
            ci = Path(work) / "scripts" / "ci"
            ci.mkdir(parents=True)
            planner = ci / "compile_test_plan.py"
            if fake_plan is None:
                planner.symlink_to(ROOT / "scripts" / "ci" / "compile_test_plan.py")
            else:
                planner.write_text(f"print({fake_plan!r})\n", encoding="utf-8")
            if router is None:
                (ci / "cmux_next_route.py").symlink_to(ROOT / "scripts" / "ci" / "cmux_next_route.py")
            else:
                (ci / "cmux_next_route.py").write_text(router, encoding="utf-8")
            done, values, summary = self.run_step(step_run(step), Path(work), changed, labels)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        return done, values, summary

    def test_a_hot_only_pull_request_compiles_nothing(self):
        _, values, summary = self.plan(self.HOT)
        self.assertEqual(values["needed"], "false")
        self.assertEqual(values["packages"], "")
        self.assertIn("Hot-only pull request", summary)
        self.assertIn("Packages/macOS/CmuxNext", summary)  # what the path plan would have compiled
        # With the real planner a hot-only diff plans nothing either (its CmuxNext targets come from the router).
        self.assertEqual(self.plan(self.HOT, fake_plan=None)[1]["needed"], "false")

    def test_any_other_pull_request_keeps_its_plan(self):
        for changed, labels in ((self.APP, ""), (self.HOT, "full-ci"), (self.HOT, "dev-build")):
            with self.subTest(changed=changed, labels=labels):
                _, values, summary = self.plan(changed, labels)
                self.assertEqual(values["needed"], "true")
                self.assertEqual(values["packages"], "CmuxNext")
                self.assertNotIn("Hot-only", summary)

    def test_a_router_failure_keeps_the_plan(self):
        done, values, _ = self.plan(self.HOT, router="import sys\nsys.exit(3)\n")
        self.assertEqual(values["needed"], "true")
        self.assertIn("::warning", done.stdout)


def _available_cpus() -> int:
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
    except (OSError, ValueError):
        try:
            quota = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_quota_us").read_text(encoding="utf-8").strip())
            period = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_period_us").read_text(encoding="utf-8").strip())
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
        except (OSError, ValueError):
            pass
    return max(1, cpus)


def _run_one_route_test(item: tuple[str, str]) -> tuple[int, list[tuple[str, str]], list[tuple[str, str]], int, int, int]:
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TextTestRunner(stream=io.StringIO(), verbosity=0).run(suite)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


_ROUTE_CLASS_PRIORITY = {
    "DependentSuites": 0,
    "PullRequestTiers": 1,
    "HotAwareWorkflows": 2,
    "LinuxLaneTests": 3,
    "FfiRepinRoute": 4,
    "UnreadDocs": 5,
    "FastTierRoute": 6,
    "WorkflowRoute": 7,
    "EveryTier": 8,
    "BundleInputs": 9,
}


def _run_parallel_main() -> int:
    t0 = time.perf_counter()
    _prewarm_route_caches()

    loader = unittest.defaultTestLoader
    work: list[tuple[str, str]] = []
    setup_classes = []
    for obj in list(globals().values()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if "setUpClass" in obj.__dict__:
                setup_classes.append(obj)
            for method in loader.getTestCaseNames(obj):
                work.append((obj.__name__, method))

    # Run read-only class setups once before fork() so workers share class state copy-on-write.
    for cls in setup_classes:
        cls.setUpClass()

    work.sort(key=lambda item: (_ROUTE_CLASS_PRIORITY.get(item[0], 20), item[0], item[1]))
    workers = min(len(work), min(_available_cpus(), 8))

    total_run = 0
    all_failures: list[tuple[str, str]] = []
    all_errors: list[tuple[str, str]] = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_route_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    finally:
        pool.close()
        pool.join()

    elapsed = time.perf_counter() - t0
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    if not ok:
        out.write("FAILED")
        if all_failures:
            infos.append(f"failures={len(all_failures)}")
        if all_errors:
            infos.append(f"errors={len(all_errors)}")
    else:
        out.write("OK")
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
    return 0 if ok else 1


if __name__ == "__main__":
    _install_route_caches()
    if (
        len(sys.argv) == 1
        and os.environ.get("TEST_CMUX_NEXT_ROUTE_SERIAL") != "1"
        and _available_cpus() > 1
        and len(threading.enumerate()) == 1
        and hasattr(os, "fork")
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
