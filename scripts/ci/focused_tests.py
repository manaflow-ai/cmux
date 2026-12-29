#!/usr/bin/env python3
"""The focused tests for a change: which tests to run when these source paths change.

    focused_tests.py --base A --head B        # the files A..B changes (git diff --name-only)
    focused_tests.py --files a.swift b.py     # explicit paths
    focused_tests.py ... --root DIR           # another checkout (tests)

Prints one JSON plan on stdout:

    {"files": [...],
     "python": [{"path": "tests/test_x.py", "lane": "linux-guard", "why": "..."}],
     "swift":  [{"package": "Packages/macOS/CmuxNext", "filter": "CmuxNextFilesTests", "why": "..."}],
     "cargo":  {"changed": true, "files": [...]},
     "web": [{"path": "test/x.test.ts", "why": "..."}],     # relative to webviews/
     "web_dropped": 0,      # reached, but past WEB_CAP (60) nearest tests
     "native": [{"manifest": "Native/OptChat/optchat-chief/Cargo.toml", "why": "..."}],
     "docs": [...],
     "unmapped": [...]}

Nothing here is a hand list that rots: the map is derived from the tree at the head.

  swift   A file under <package>/Sources/<Target>/ selects every test target, in that package
          or in any package that depends on it by path (select_package_tests.py's
          path_dependencies, transitively), whose sources import <Target> (`import X`,
          `@testable import X`), plus <Target>Tests when it exists. A file under
          <package>/Tests/<T>/ selects <T>. A Package.swift or Package.resolved change selects
          every test target of the package.
          CmuxNext itself is routed by scripts/ci/cmux_next_route.py (its committed SwiftPM target
          graph), the same selection the PR's swift test tier uses.
  web     A changed webviews test file runs itself. A file under webviews/src/ selects the
          webviews test files that import it (`../src/<path>` without its extension, or a
          directory index). Run one process per file (scripts/ci/run-webviews-tests.sh with
          CMUX_WEB_TEST_FILES).
  native  A file in a Native/ cargo workspace (a Cargo.toml beside a Cargo.lock, such as
          Native/OptChat/optchat-chief) selects `cargo test --locked` on that manifest.
  docs    Markdown needs no test. A plans/ or docs/ data file goes through the python scan (tests
          name plans/cmux-next/action-surfaces.json) and is a doc only when no test names it.
  caps    At most 60 webviews files (nearest by import distance) and 8 Swift test targets per
          car; more, or a CmuxNext route that selects everything, is deferred to the candidate.
  cargo   The cmux-tui files the change touches, and a file outside cmux-tui/ that a crate's
          source names with a "../" path (include_str!, CARGO_MANIFEST_DIR fixtures: cmux-config's
          tests read examples/looks/, schemas/ and Swift sources such as BackdropShader.swift;
          cargo_affected.outside_reads). The crates come from cargo_affected.py (owners plus
          reverse dependencies, from cargo metadata), which the runner calls where cargo is
          installed; this map does not repeat it.
  python  A changed tests/test_*.py runs itself. Any other file selects the tests/test_*.py
          that name its repo path, or, for a script or workflow with a distinctive basename,
          that basename (`fast-tier.py`, `cmux-next.yml`). The lane comes from
          tests/test-execution.d/; a runner runs only the lanes it can (linux-guard on Linux).

scripts/ci/focused-tests-extra.json adds what the tree cannot show: {"rules": [{"prefix":
"Resources/markdown-viewer/", "python": ["tests/test_x.py"]}]}. Keep it small; a rule there is
a sign a test should name the path it covers.

A file no rule maps is listed in `unmapped`. The car guards (car_guards.py) report it; the
broader tiers (fast tier, swift test) still cover it at the candidate build.
"""
from __future__ import annotations

import argparse
import ast
import contextvars
import hashlib
import inspect
import json
import multiprocessing
import os
import re
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

try:
    import tomllib
except ModuleNotFoundError:  # Python < 3.11
    tomllib = None

EXTRA = "scripts/ci/focused-tests-extra.json"
PYTHON_TEST_DIRS = ("tests", "scripts/tests")
WEB_CAP = int(os.environ.get("FOCUSED_WEB_CAP", "60"))
# More Swift test targets than this is a whole-package run: the candidate's swift test tier.
SWIFT_CAP = int(os.environ.get("FOCUSED_SWIFT_CAP", "8"))
REGISTRY = "tests/test-execution.toml"  # the single file before the split, read while present
REGISTRY_FRAGMENTS = "tests/test-execution.d"
REGISTRY_FRAGMENT = re.compile(r"tests/test-execution\.d/[^/]+\.toml")
IMPORT = re.compile(r"^\s*(?:@testable\s+)?import\s+(?:(?:struct|class|enum|func|protocol)\s+)?([A-Za-z_][A-Za-z0-9_]*)", re.M)
# A basename this common names many unrelated files; only its full path selects tests.
COMMON = {"README.md", "Package.swift", "Package.resolved", "Cargo.toml", "Cargo.lock", "index.ts",
          "index.js", "main.swift", "lib.rs", "main.rs", "mod.rs", "package.json", "Info.plist",
          "__init__.py", "action.yml", "CLAUDE.md", "AGENTS.md", "Makefile", "build.zig"}
BASENAME_DIRS = ("scripts/", ".github/workflows/", ".github/actions/", "tests/")


def changed_files(root: Path, base: str, head: str) -> list[str]:
    out = subprocess.run(["git", "-C", str(root), "diff", "--name-only", "-z", "--no-renames", f"{base}...{head}"],
                         check=True, capture_output=True).stdout
    return sorted({os.fsdecode(path) for path in out.split(b"\0") if path})


def registry_texts(root: Path) -> list[str]:
    """The registry's files in reading order: the old single file, then each area fragment by name."""
    paths = [str(root / REGISTRY)] if (root / REGISTRY).is_file() else []
    frag_dir = root / REGISTRY_FRAGMENTS
    if frag_dir.is_dir():
        frags: list[tuple[str, str]] = []
        with os.scandir(frag_dir) as it:
            for entry in it:
                if entry.name.endswith(".toml"):
                    frags.append((entry.name, entry.path))
        frags.sort(key=lambda item: item[0])
        paths.extend(fpath for _name, fpath in frags)
    out: list[str] = []
    for fpath in paths:
        with open(fpath, encoding="utf-8") as fh:
            out.append(fh.read())
    return out


def lanes(root: Path) -> dict[str, str]:
    found = {}
    for text in registry_texts(root):
        found.update(registry_lanes(text))
    return found


def registry_lanes(text: str) -> dict[str, str]:
    if tomllib:
        return {t["path"]: (t.get("lane", ""), bool(t.get("serial"))) for t in tomllib.loads(text).get("test", [])}
    found, current = {}, None
    for line in text.splitlines():  # the registry's flat [[test]] shape, for an old python3
        m = re.match(r'\s*(path|lane)\s*=\s*"([^"]*)"', line)
        if m and m.group(1) == "path":
            current = m.group(2)
            found[current] = ("", False)
        elif m and current:
            found[current] = (m.group(2), found[current][1])
        elif current and re.match(r"\s*serial\s*=\s*true", line):
            found[current] = (found[current][0], True)
    return found


def swift_package(root: Path, path: str) -> tuple[str, str, str] | None:
    """(package dir, Sources|Tests, target) for a file inside a SwiftPM package's target."""
    parts = path.split("/")
    for i in range(len(parts) - 2, 0, -1):
        if parts[i] in ("Sources", "Tests") and (root / "/".join(parts[:i]) / "Package.swift").is_file():
            return "/".join(parts[:i]), parts[i], parts[i + 1]
    return None


def swift_package_root(root: Path, path: str) -> str | None:
    if Path(path).name not in ("Package.swift", "Package.resolved"):
        return None
    package = str(Path(path).parent)
    return package if (root / package / "Package.swift").is_file() else None


class SwiftTests:
    """A package's test targets and the modules each imports, read once."""

    def __init__(self, root: Path):
        self.root, self._imports = root, {}

    def imports(self, package: str) -> dict[str, set[str]]:
        if package not in self._imports:
            found: dict[str, set[str]] = {}
            tests = self.root / package / "Tests"
            if tests.is_dir():
                targets: list[tuple[str, str]] = []
                with os.scandir(tests) as it:
                    for entry in it:
                        if entry.is_dir(follow_symlinks=True):
                            targets.append((entry.name, entry.path))
                targets.sort(key=lambda item: item[0])
                for tname, tpath in targets:
                    names: set[str] = set()
                    stack = [tpath]
                    while stack:
                        cur = stack.pop()
                        try:
                            with os.scandir(cur) as sub_it:
                                for entry in sub_it:
                                    if entry.is_dir(follow_symlinks=False):
                                        stack.append(entry.path)
                                    elif entry.name.endswith(".swift") and entry.is_file(follow_symlinks=True):
                                        try:
                                            with open(entry.path, "rb") as fh:
                                                raw = fh.read()
                                        except OSError:
                                            continue
                                        if b"import" in raw:
                                            names.update(IMPORT.findall(raw.decode("utf-8", errors="replace")))
                        except OSError:
                            continue
                    found[tname] = names
            self._imports[package] = found
        return self._imports[package]

    def for_source(self, package: str, target: str) -> list[str]:
        tests = self.imports(package)
        return sorted(t for t, names in tests.items() if target in names or t == f"{target}Tests")


def dependents(root: Path) -> dict[str, set[str]]:
    """Package dir -> the package dirs that depend on it by path, transitively (itself included)."""
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    import select_package_tests as packages  # noqa: E402

    dirs = sorted(packages.package_dirs(root).values())
    direct = {d: {dep for dep in packages.path_dependencies(root, d)} for d in dirs}
    out = {}
    for target in dirs:
        found, frontier = {target}, {target}
        while frontier:
            frontier = {d for d in dirs if direct[d] & frontier} - found
            found |= frontier
        out[target] = found
    return out


WEB = "webviews/"
WEB_TEST = re.compile(r"\.(test|spec)\.(ts|tsx|js|jsx|mjs)$|_(test|spec)\.(ts|tsx)$")


SPECIFIER = re.compile(r"""(?:from\s+|import\s*\(\s*|import\s+|require\(\s*)["'](\.{1,2}/[^"']+)["']""")
EXTENSIONS = (".ts", ".tsx", ".js", ".jsx", ".mjs")


def tracked(root: Path, prefix: str) -> list[str]:
    out = subprocess.run(["git", "-C", str(root), "ls-files", "-z", "--", prefix], capture_output=True, text=True)
    return [p for p in out.stdout.split("\0") if p] if out.returncode == 0 else []


PY_IMPORT = re.compile(r"^[ \t]*(?:from[ \t]+([\w.]+)[ \t]+import[ \t]+([\w, \t()]+)|import[ \t]+([\w., \t]+))", re.M)


def python_imports(text: str) -> set[str]:
    """Every module name a Python source imports: `import a.b, c` gives a, b, c; `from a import b`
    gives a and b (b may be a module of package a)."""
    if "import" not in text:
        return set()
    filtered = "\n".join(line for line in text.split("\n") if "import" in line)
    if not filtered:
        return set()
    names = set()
    for source, items, plain in PY_IMPORT.findall(filtered):
        for dotted in ([source] + items.replace("(", " ").replace(")", " ").split(",")) if source else plain.split(","):
            words = dotted.split()
            if words:
                names.update(words[0].split("."))
    return names


PY_MODULE_DIRS = ("scripts/", "tests/")  # where tests import modules from (scripts/ci, tests/ helpers)


def _read_text_if_file(path: Path) -> str:
    try:
        return path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return ""


def python_modules(root: Path, *, inventory: list[str] | None = None) -> dict[str, list[str]]:
    """Module stem -> the tracked scripts/ and tests/ .py paths of that stem, from git's listing alone (no file read):
    what test_reads() needs to find a test's helpers, so a sparse checkout without scripts/ derives the same reads."""
    modules: dict[str, list[str]] = {}
    paths = (tracked(root, "scripts") + tracked(root, "tests") if inventory is None
             else (path for path in inventory if path.startswith(PY_MODULE_DIRS)))
    for path in paths:
        if path.endswith(".py") and "/node_modules/" not in path:
            slash = path.rfind("/")
            base = path if slash == -1 else path[slash + 1:]
            stem = base[:-3]
            modules.setdefault(stem, []).append(path)
    return modules


_PLAN_PREFETCH: contextvars.ContextVar[tuple[Path, list[str] | None, dict[str, str]] | None] = (
    contextvars.ContextVar("_PLAN_PREFETCH", default=None)
)


class PythonImports:
    """Which Python tests import a repo script or test helper module, directly or through others.
    Tests reach scripts by `sys.path.insert(0, ".../scripts/ci")` and `import affected_tests`,
    which names no path: a change to scripts/ci/gh_expressions.py must still select the tests that
    import it (a replay of merged PRs found reds the naming scan skipped). Matching is by module
    name; two scripts with the same stem both count, which only runs more."""

    def __init__(self, root: Path, *, inventory: list[str] | None = None,
                 corpus: dict[str, str] | None = None):
        if inventory is None and corpus is None:
            prefetch = _PLAN_PREFETCH.get()
            if prefetch is not None and prefetch[0] == root:
                _, inventory, corpus = prefetch
        modules = python_modules(root, inventory=inventory)
        self.modules = modules
        self.importers: dict[str, set[str]] = {}
        self.imports_by_path: dict[str, set[str]] = {}

        corpus_map = corpus or {}
        to_read: list[tuple[str, str]] = []
        in_mem: list[tuple[str, str, str]] = []
        for stem, paths in modules.items():
            for path in paths:
                if path in corpus_map:
                    in_mem.append((stem, path, corpus_map[path]))
                else:
                    to_read.append((stem, path))

        if len(to_read) > 32:
            with ThreadPoolExecutor(max_workers=8) as pool:
                disk_texts = list(pool.map(lambda item: _read_text_if_file(root / item[1]), to_read))
        else:
            disk_texts = [_read_text_if_file(root / path) for _stem, path in to_read]

        for stem, path, text in in_mem:
            imported = python_imports(text)
            self.imports_by_path[path] = imported
            for name in imported:
                if name in modules and name != stem:
                    self.importers.setdefault(name, set()).add(stem)
        for (stem, path), text in zip(to_read, disk_texts):
            imported = python_imports(text)
            self.imports_by_path[path] = imported
            for name in imported:
                if name in modules and name != stem:
                    self.importers.setdefault(name, set()).add(stem)

    def reach(self, path: str) -> set[str]:
        """The module names whose import reaches the script at `path` (itself included)."""
        if not (path.startswith(PY_MODULE_DIRS) and path.endswith(".py")):
            return set()
        seen, pending = {Path(path).stem}, [Path(path).stem]
        while pending:
            for parent in self.importers.get(pending.pop(), ()):
                if parent not in seen:
                    seen.add(parent)
                    pending.append(parent)
        return seen


class WebTests:
    """The webviews import graph by relative path, read once. A test file (in test/ or beside its
    source) covers what it imports, transitively: `./ops` from src/pages/settings/x.test.ts is
    src/pages/settings/ops.ts, `../src/agent-session` is that directory's index, and a component
    imported by a module that a test imports is covered by that test. A .css file is covered
    through the module that imports it."""

    def __init__(self, root: Path):
        self.root = root
        files = [f for f in tracked(root, WEB) if "/node_modules/" not in f]
        self.known = set(files)
        self.importers: dict[str, set[str]] = {}
        self.tests: set[str] = set()
        self._browser: dict[str, bool] = {}
        root_str = str(root)
        for source in files:
            if not source.endswith(EXTENSIONS):
                continue
            is_test = bool(WEB_TEST.search(source))
            if is_test:
                self.tests.add(source)
            try:
                with open(os.path.join(root_str, source), encoding="utf-8", errors="replace") as fh:
                    text = fh.read()
            except OSError:
                text = ""
            if is_test:
                self._browser[source] = ("requireBrowserLane" in text or "playwright" in text)
            if "import" in text or "from" in text or "require(" in text:
                for spec in SPECIFIER.findall(text):
                    target = self.resolve(source, spec)
                    if target:
                        self.importers.setdefault(target, set()).add(source)

    def resolve(self, source: str, spec: str) -> str | None:
        base = os.path.normpath(os.path.join(os.path.dirname(source), spec))
        for candidate in (base, *(base + e for e in EXTENSIONS), *(f"{base}/index{e}" for e in EXTENSIONS)):
            if candidate in self.known:
                return candidate
        return None

    def browser(self, test: str) -> bool:
        """A file that launches a browser engine (requireBrowserLane, playwright) needs the
        webviews job's bundles and engines; the car defers it to the candidate's web tier."""
        cached = self._browser.get(test)
        if cached is not None:
            return cached
        text = (self.root / test).read_text(encoding="utf-8", errors="replace")
        result = "requireBrowserLane" in text or "playwright" in text
        self._browser[test] = result
        return result

    def for_file(self, path: str) -> list[tuple[int, str]]:
        """(import distance, test) for every test that reaches `path`, nearest first."""
        distance, frontier, found = 0, [path], []
        seen = {path}
        while frontier:
            found += [(distance, f) for f in sorted(frontier) if f in self.tests]
            distance += 1
            frontier = sorted({i for f in frontier for i in self.importers.get(f, ()) if i not in seen})
            seen.update(frontier)
        return found


def native_manifest(root: Path, path: str) -> str | None:
    if not path.startswith("Native/"):
        return None
    parts = path.split("/")
    for i in range(len(parts) - 1, 0, -1):
        directory = root / "/".join(parts[:i])
        if (directory / "Cargo.toml").is_file() and (directory / "Cargo.lock").is_file():
            return "/".join(parts[:i]) + "/Cargo.toml"
    return None


def is_doc(path: str) -> bool:
    return path.endswith(".md") or path.startswith("plans/") or path.startswith("docs/")


def cargo_outside_reads(root: Path) -> dict[str, set[str]]:
    """Paths outside cmux-tui/ that a crate's source reads ("../" literals): path -> crates."""
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    import cargo_affected  # noqa: E402

    return cargo_affected.outside_reads(root) if (root / cargo_affected.WORKSPACE).is_dir() else {}


def cmux_next_tests(root: Path, files: list[str]) -> tuple[list[str] | None, set[str]]:
    """(test targets or None for all, the files the graph owns) from cmux_next_route.py."""
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    import cmux_next_route as route  # noqa: E402

    mine = [f for f in files if f.startswith(route.PACKAGE)]
    if not mine or not (root / route.GRAPH).is_file():
        return [], set()
    result = route.route(root, "pull_request", mine, set())
    return (None if result.full else sorted(result.tests)), set(mine)


def python_tests(root: Path) -> dict[str, str]:
    entries: list[tuple[str, str]] = []
    for directory in PYTHON_TEST_DIRS:
        base = root / directory
        try:
            with os.scandir(base) as it:
                names = [
                    (f"{directory}/{entry.name}", entry.path)
                    for entry in it
                    if entry.name.startswith("test_") and entry.name.endswith(".py")
                ]
        except OSError:
            continue
        names.sort(key=lambda item: item[0])
        entries.extend(names)

    def _read(path_str: str) -> str:
        with open(path_str, encoding="utf-8", errors="replace") as fh:
            return fh.read()

    if len(entries) > 32:
        with ThreadPoolExecutor(max_workers=8) as pool:
            texts = list(pool.map(lambda item: _read(item[1]), entries))
        return {rel: txt for (rel, _p), txt in zip(entries, texts)}
    return {rel: _read(p) for rel, p in entries}


# A folder a test enumerates counts only when it is small: one that lists cmux-tui/crates to find the crates reads
# no single file of it, and would route every Rust change to every such test.
MAX_READ_DIR_FILES = 500
CODE_DIRS = ("scripts/", "tests/")  # imports already map these; a read of one is not a data dependency
# The module a whole-tree scan guard imports to read only a pull request's changed files (tests/guard_delta.py).
SCAN_SCOPE = "guard_delta"


def _chain(node: ast.AST) -> str | None:
    """`ROOT / "docs" / "privacy.md"` (any Path chain of string parts) as "docs/privacy.md"; a bare string constant too."""
    if isinstance(node, ast.Constant) and isinstance(node.value, str):
        return node.value
    if isinstance(node, ast.BinOp) and isinstance(node.op, ast.Div):
        left, right = _chain(node.left), _chain(node.right)
        if right is not None and isinstance(node.right, ast.Constant):
            return right if left is None else f"{left}/{right}"
    return None


# A call that opens, copies or lists what it is given: its path argument is a read (`open("docs/x.md")`,
# `load_toml(p)`, `ROOT.joinpath(p)`). A fixed set and the read_/load_ helper prefixes, not a substring: `upload`,
# `status`, `Popen` and `open_pull_request` take paths as data.
OPENERS = {"open", "Path", "PurePath", "PosixPath", "join", "joinpath", "exists", "is_file", "is_dir", "isfile",
           "isdir", "glob", "rglob", "iterdir", "listdir", "scandir", "walk", "stat", "copy", "copy2", "copyfile",
           "copytree", "read_text", "read_bytes", "load", "loads", "safe_load", "parse"}
OPENER_PREFIX = re.compile(r"^(?:read|load)_\w+$")
# A method that writes the path it is called on: a fixture tree's file, not a read of the checkout's.
WRITES = {"write_text", "write_bytes", "mkdir", "touch", "symlink_to", "hardlink_to", "unlink", "rmdir", "rename",
          "replace"}


def _opener(call: ast.Call) -> bool:
    name = call.func.attr if isinstance(call.func, ast.Attribute) else getattr(call.func, "id", "")
    return name in OPENERS or bool(OPENER_PREFIX.match(name))


def _div(node: ast.AST | None) -> bool:
    return isinstance(node, ast.BinOp) and isinstance(node.op, ast.Div)


def _is_assertion(node: ast.AST) -> bool:
    """`self.assertIn(...)`, `self.assertNotIn(...)` and the other unittest assertions."""
    return (isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute)
            and node.func.attr.startswith("assert"))


def _call_arguments(call: ast.Call) -> list[ast.AST]:
    return [*call.args, *(keyword.value for keyword in call.keywords)]


_LEAF_AST_TYPES = (
    ast.Constant,
    ast.Name,
    ast.Load,
    ast.Store,
    ast.Del,
    ast.Div,
    ast.Add,
    ast.Sub,
    ast.Mult,
    ast.Eq,
    ast.NotEq,
    ast.In,
    ast.NotIn,
    ast.Is,
    ast.IsNot,
    ast.And,
    ast.Or,
    ast.Not,
    ast.Pass,
    ast.Break,
    ast.Continue,
)
_LOOP_COMP_TYPES = (ast.For, ast.AsyncFor, ast.ListComp, ast.SetComp, ast.GeneratorExp, ast.DictComp)


class _Index:
    """One parse of a source, walked once: its nodes in ast.walk order, each node's parent and children,
    plus pre-bucketed AST node subsets so declared_reads(), asserted_only(), and _git_listed() skip
    leaf/unrelated nodes completely."""

    __slots__ = (
        "tree",
        "nodes",
        "parent",
        "children",
        "assigns",
        "seq_literals",
        "loops_and_comps",
        "calls",
        "str_or_div",
        "div_nodes",
    )

    def __init__(self, tree: ast.AST):
        self.tree = tree
        nodes: list[ast.AST] = []
        parent: dict[ast.AST, ast.AST] = {}
        children: dict[ast.AST, list[ast.AST]] = {}
        assigns: list[ast.Assign] = []
        seq_literals: list[ast.AST] = []
        loops_and_comps: list[ast.AST] = []
        calls: list[ast.Call] = []
        str_or_div: list[ast.AST] = []
        div_nodes: list[ast.BinOp] = []

        ast_base = ast.AST
        const_t = ast.Constant
        binop_t = ast.BinOp
        div_t = ast.Div
        call_t = ast.Call
        assign_t = ast.Assign
        seq_t = (ast.List, ast.Tuple)
        leaf_t = _LEAF_AST_TYPES
        loop_comp_t = _LOOP_COMP_TYPES

        todo: list[ast.AST] = [tree]
        while todo:  # breadth-first, as ast.walk
            batch, todo = todo, []
            for node in batch:
                nodes.append(node)
                t = type(node)
                if t is const_t:
                    if isinstance(node.value, str):
                        str_or_div.append(node)
                    continue
                if t in leaf_t:
                    continue
                if t is binop_t and type(node.op) is div_t:
                    str_or_div.append(node)
                    div_nodes.append(node)
                elif t is call_t:
                    calls.append(node)
                elif t is assign_t:
                    assigns.append(node)
                elif t in seq_t:
                    seq_literals.append(node)
                elif t in loop_comp_t:
                    loops_and_comps.append(node)

                kids: list[ast.AST] = []
                for field in node._fields:
                    val = getattr(node, field, None)
                    if isinstance(val, ast_base):
                        kids.append(val)
                        parent[val] = node
                    elif type(val) is list:
                        for item in val:
                            if isinstance(item, ast_base):
                                kids.append(item)
                                parent[item] = node
                if kids:
                    children[node] = kids
                    todo.extend(kids)

        self.nodes = nodes
        self.parent = parent
        self.children = children
        self.assigns = assigns
        self.seq_literals = seq_literals
        self.loops_and_comps = loops_and_comps
        self.calls = calls
        self.str_or_div = str_or_div
        self.div_nodes = div_nodes

    def walk(self, top: ast.AST) -> list[ast.AST]:
        out, todo = [], [top]
        children = self.children
        while todo:
            node = todo.pop()
            out.append(node)
            kids = children.get(node)
            if kids:
                todo.extend(kids)
        return out


def _index(text: str) -> _Index | None:
    try:
        return _Index(ast.parse(text))
    except (SyntaxError, ValueError):
        return None


_NO_NAMES: frozenset[str] = frozenset()


def declared_reads(text: str, index: _Index | None = None) -> set[str]:
    """The repo-relative paths a Python source reads from the tree, spelled out:

    - a Path-division chain (`ROOT / "docs" / "privacy.md"`), or its constant head when it ends in a name
      (`ROOT / "backend/catalog" / name` reads under backend/catalog);
    - a string an opener is given, by position or keyword (`open("x/y")`, `load_toml(path="x/y.toml")`);
    - a string (or a collection of them) assigned to a name the module later joins onto a path (not to
      write it) or opens it, or iterates it into a name it joins or opens (`LOCK = "cmux-tui/Cargo.lock"` then
      `ROOT / LOCK`; `FILES = ("ci/steps.toml",)` then `for f in FILES: ROOT / f`);
    - a string in a literal a loop or comprehension iterates into a name it joins or opens.

    A path spelled only as data does not count: a path list handed to the code under test
    (`route(["cmux-tui/Cargo.lock"])`), a fixture tree's key, a fixture write (`(repo / p).write_text(...)`,
    through a loop or a name too), a comment. #76039 (2026-12-06): 30 tests spelled cmux-tui/Cargo.lock that way, a
    lockfile change selected them all and python-tests-reading-changes ran past its 900 s. Whether a path is a file
    or a directory is decided against the tree by test_reads()."""
    index = index or _index(text)
    if index is None:
        return set()
    tree, parent = index.tree, index.parent

    def written(node: ast.AST) -> bool:
        """NODE is part of a chain a write method is called on."""
        while _div(parent.get(node)):
            node = parent[node]
        up = parent.get(node)
        return isinstance(up, ast.Attribute) and up.attr in WRITES

    # Sparse upward propagation: only nodes that actually join/open a Name populate `below`,
    # avoiding O(|all AST nodes|) frozenset allocations on leaf/unrelated nodes.
    below: dict[ast.AST, set[str]] = {}

    def _propagate(start: ast.AST, names: list[str]) -> None:
        cur: ast.AST | None = start
        while cur is not None:
            bucket = below.get(cur)
            if bucket is None:
                below[cur] = set(names)
            else:
                before = len(bucket)
                bucket.update(names)
                if len(bucket) == before:
                    break
            cur = parent.get(cur)

    for n in index.div_nodes:
        if isinstance(n.right, ast.Name) and not written(n):
            _propagate(n, [n.right.id])

    for c in index.calls:
        if _opener(c):
            call_names = [a.id for a in c.args if isinstance(a, ast.Name)]
            for kw in c.keywords:
                if isinstance(kw.value, ast.Name):
                    call_names.append(kw.value.id)
            if call_names:
                _propagate(c, call_names)

    def used(scope) -> set[str]:
        """The names SCOPE joins onto a path (not to write it) or hands to an opener."""
        out_names: set[str] = set()
        for top in scope:
            b = below.get(top)
            if b:
                out_names.update(b)
        return out_names

    def targets(target: ast.AST) -> set[str]:
        if isinstance(target, ast.Name):
            return {target.id}
        return {n.id for n in index.walk(target) if isinstance(n, ast.Name)}

    joined: set[str] = below.get(tree) or set()
    # A name bound to a collection is read when a loop or comprehension iterates it into a name it joins or opens.
    iterated: set[str] = set()
    if joined:
        for n in index.loops_and_comps:
            if isinstance(n, (ast.For, ast.AsyncFor)):
                if isinstance(n.iter, ast.Name) and targets(n.target) & used(n.body):
                    iterated.add(n.iter.id)
            else:
                body = [n.elt] if not isinstance(n, ast.DictComp) else [n.key, n.value]
                for gen in n.generators:
                    if isinstance(gen.iter, ast.Name) and targets(gen.target) & used([*body, *gen.ifs]):
                        iterated.add(gen.iter.id)

    def loop_reads(literal: ast.AST) -> bool:
        """LITERAL is what a loop or comprehension iterates into a name it joins or opens."""
        if not joined:
            return False
        up = parent.get(literal)
        if isinstance(up, (ast.For, ast.AsyncFor)) and up.iter is literal:
            return bool(targets(up.target) & used(up.body))
        if isinstance(up, ast.comprehension) and up.iter is literal:
            comp = parent.get(up)
            body = [comp.key, comp.value] if isinstance(comp, ast.DictComp) else [getattr(comp, "elt", comp)]
            return bool(targets(up.target) & used([*body, *up.ifs]))
        return False

    def bound_reads(assign: ast.AST) -> bool:
        if not joined and not iterated:
            return False
        names = assign.targets if isinstance(assign, ast.Assign) else [assign.target]
        return any(isinstance(n, ast.Name) and (n.id in joined or n.id in iterated) for n in names)

    def reads(node: ast.AST) -> bool:
        if written(node):
            return False
        up = parent.get(node)
        if _div(node) or _div(up):
            return True  # ROOT / "docs" / "privacy.md", ROOT / "docs/privacy.md"
        if isinstance(up, ast.keyword):
            up = parent.get(up)
            return isinstance(up, ast.Call) and _opener(up)
        if isinstance(up, ast.Call):
            return node in up.args and _opener(up)
        if isinstance(up, (ast.Assign, ast.AnnAssign)):
            return bound_reads(up)
        if isinstance(up, (ast.Tuple, ast.List, ast.Set)):
            holder = parent.get(up)
            return loop_reads(up) or (isinstance(holder, (ast.Assign, ast.AnnAssign)) and bound_reads(holder))
        return False

    found: set[str] = set(_git_listed(index))
    for node in index.str_or_div:
        up = parent.get(node)
        if _div(up) and _chain(up) is not None:
            continue  # part of a longer chain that resolves: read whole, from its top
        value = _chain(node)
        if value and len(value) < 200 and "\n" not in value and " " not in value and reads(node):
            found.add(value.strip("/").removeprefix("./"))
    return found


def _spellings(nodes):
    """Yield each path spelling without constructing a set for unrelated nodes."""
    for node in nodes:
        value = _chain(node) if isinstance(node, (ast.Constant, ast.BinOp)) else None
        if value and len(value) < 200 and "\n" not in value and " " not in value:
            yield value.strip("/").removeprefix("./")


def _spelled(tree: ast.AST, nodes) -> set[str]:
    """Every path NODES spell out (string constants, Path-division chains), read or not."""
    return set(_spellings(nodes))


def asserted_only(text: str, index: _Index | None = None, candidates: set[str] | None = None) -> set[str]:
    """The paths a source spells only as a bare string handed straight to an assertion (`self.assertIn("a/b/", out)`):
    the output it expects. One names a file the test depends on (renaming it fails the test), but never a folder it
    enumerates."""
    index = index or _index(text)
    if index is None:
        return set()
    tree = index.tree
    expected = [arg for node in index.calls if _is_assertion(node) for arg in _call_arguments(node)
                if isinstance(arg, ast.Constant)]
    remaining = _spelled(tree, expected)
    if candidates is not None:
        remaining &= candidates
    if not remaining:
        return remaining
    held = {id(arg) for arg in expected}
    # Only assertion candidates can survive the difference. Stop once every
    # candidate also occurs elsewhere; unrelated spellings need no set entries.
    for value in _spellings(node for node in index.str_or_div if id(node) not in held):
        remaining.discard(value)
        if not remaining:
            break
    return remaining


ENUMERATES = re.compile(r"\.(?:glob|rglob|iterdir)\(|os\.(?:walk|listdir|scandir)\(|\bglob\.glob\(|[\"']ls-files[\"']")
# git subcommands whose pathspecs (after `--`) name what a test lists or searches: `git ls-files -- *DIRS`.
GIT_LISTERS = {"ls-files", "grep"}


def _git_listed(index: _Index) -> set[str]:
    """The pathspecs a `git ls-files` or `git grep` argument list names after `--`: string constants, or a starred
    name bound to a tuple or list of them (`DIRS = ("scripts", ".github")` then `["git", "ls-files", "--", *DIRS]`).
    A whole-tree scan guard lists its tree this way, which no Path chain or opener spells
    (tests/test_ci_noclobber_sweep.py, cmux#80932)."""
    bound: dict[str, list[str]] = {}
    for node in index.assigns:
        if (len(node.targets) == 1 and isinstance(node.targets[0], ast.Name)
                and isinstance(node.value, (ast.Tuple, ast.List)) and node.value.elts
                and all(isinstance(e, ast.Constant) and isinstance(e.value, str) for e in node.value.elts)):
            bound[node.targets[0].id] = [e.value for e in node.value.elts]
    out: set[str] = set()
    for node in index.seq_literals:
        words = [e.value if isinstance(e, ast.Constant) and isinstance(e.value, str) else None for e in node.elts]
        if "git" not in words or not GIT_LISTERS & set(words) or "--" not in words:
            continue
        for e in node.elts[words.index("--") + 1:]:
            if isinstance(e, ast.Constant) and isinstance(e.value, str):
                out.add(e.value)
            elif isinstance(e, ast.Starred) and isinstance(e.value, ast.Name):
                out.update(bound.get(e.value.id, ()))
    return {p.strip("/").removeprefix("./") for p in out
            if p and not p.startswith((":", "-")) and "*" not in p and " " not in p}


def _raw_reads(text: str) -> tuple[set[str], set[str], bool]:
    """What a source alone says, before the tree is consulted: declared_reads(), asserted_only(), and whether it
    enumerates a folder. A pure function of the text, so test_reads() spreads it over processes."""
    index = _index(text)
    enumerates = bool(ENUMERATES.search(text))
    if index is None:
        return set(), set(), enumerates
    declared = declared_reads(text, index)
    expected = asserted_only(text, index, candidates=declared) if (enumerates and declared) else set()
    return declared, expected, enumerates


# Parsing is most of test_reads()' cost, so uncached sources spread over up to READ_JOBS processes
# and results are cached per content SHA-256 across shards/runs (a pure function of text).
READ_JOBS = 8
RAW_READS_CACHE_VERSION = "v1"
RAW_READS_CACHE_MAX_ENTRIES = 16_000
RAW_READS_CACHE = (
    Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache")
    / "cmux-ci-raw-reads"
    / f"raw-reads-{RAW_READS_CACHE_VERSION}.json"
)


def _text_sha256(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8", "surrogateescape")).hexdigest()


def _load_raw_reads_cache() -> dict[str, list]:
    if os.environ.get("CMUX_FOCUSED_TESTS_CACHE") == "0":
        return {}
    try:
        raw = json.loads(RAW_READS_CACHE.read_text(encoding="utf-8"))
        if isinstance(raw, dict) and raw.get("v") == RAW_READS_CACHE_VERSION and isinstance(raw.get("entries"), dict):
            return raw["entries"]
    except (OSError, ValueError, TypeError):
        pass
    return {}


def _save_raw_reads_cache(entries: dict[str, list]) -> None:
    if os.environ.get("CMUX_FOCUSED_TESTS_CACHE") == "0":
        return
    try:
        if len(entries) > RAW_READS_CACHE_MAX_ENTRIES:
            # Keep the most recently inserted entries within the bounded cap.
            keys = list(entries.keys())[-RAW_READS_CACHE_MAX_ENTRIES:]
            entries = {k: entries[k] for k in keys}
        RAW_READS_CACHE.parent.mkdir(parents=True, exist_ok=True)
        partial = RAW_READS_CACHE.with_suffix(f".{os.getpid()}.tmp")
        partial.write_text(
            json.dumps({"v": RAW_READS_CACHE_VERSION, "entries": entries}, separators=(",", ":")),
            encoding="utf-8",
        )
        partial.replace(RAW_READS_CACHE)
    except OSError:
        pass


def _raw_reads_of(texts: list[str]) -> dict[str, tuple[set[str], set[str], bool]]:
    disk_entries = _load_raw_reads_cache()
    out: dict[str, tuple[set[str], set[str], bool]] = {}
    missed_texts: list[str] = []
    missed_digests: list[str] = []

    for text in texts:
        digest = _text_sha256(text)
        hit = disk_entries.get(digest)
        if (
            isinstance(hit, list)
            and len(hit) == 3
            and isinstance(hit[0], list)
            and isinstance(hit[1], list)
            and isinstance(hit[2], bool)
        ):
            out[text] = (set(hit[0]), set(hit[1]), hit[2])
        else:
            missed_texts.append(text)
            missed_digests.append(digest)

    if missed_texts:
        try:
            from ci_process_tree import usable_cpus  # the slot's CPUs, not the host's
            cpus = usable_cpus()
        except ImportError:  # a sparse checkout without it
            cpus = os.cpu_count() or 1
        jobs = min(READ_JOBS, cpus)
        # On `spawn` start methods (e.g. macOS), spawning worker interpreters has ~1s fixed overhead,
        # so only fan out across processes when there are enough uncached sources to pay it back.
        start_method = multiprocessing.get_start_method(allow_none=True) or (
            "fork" if sys.platform.startswith("linux") else "spawn"
        )
        min_parallel = 64 if start_method == "fork" else 256
        computed: list[tuple[set[str], set[str], bool]] | None = None
        if jobs > 1 and len(missed_texts) > min_parallel:
            from concurrent.futures import ProcessPoolExecutor

            try:
                with ProcessPoolExecutor(jobs) as pool:
                    computed = list(pool.map(_raw_reads, missed_texts, chunksize=16))
            except (OSError, RuntimeError):  # no processes here (a sandbox, a broken pool): one process reads them
                computed = None
        if computed is None:
            computed = [_raw_reads(text) for text in missed_texts]

        for text, digest, val in zip(missed_texts, missed_digests, computed):
            out[text] = val
            disk_entries[digest] = [sorted(val[0]), sorted(val[1]), val[2]]
        _save_raw_reads_cache(disk_entries)

    return out


def tracked_folder_counts(files: set[str]) -> dict[str, int]:
    """Count tracked descendants once per distinct immediate parent.

    Preserve pathlib's ancestor spelling and exclude the checkout root, just
    as the original folder-membership and descendant-count scans did.
    """
    immediate: dict[str, int] = {}
    special: list[str] = []
    for f in files:
        if "\\" in f or "//" in f or f.startswith(("./", "/")) or f.endswith("/"):
            special.append(f)
            continue
        slash = f.rfind("/")
        if slash > 0:
            folder = f[:slash]
            immediate[folder] = immediate.get(folder, 0) + 1

    counts: dict[str, int] = {}
    for folder, count in immediate.items():
        cur = folder
        while cur:
            counts[cur] = counts.get(cur, 0) + count
            slash = cur.rfind("/")
            cur = cur[:slash] if slash > 0 else ""

    if special:
        for f in special:
            folder = str(Path(f).parent)
            for name in (folder, *(str(parent) for parent in Path(folder).parents)):
                if name != ".":
                    counts[name] = counts.get(name, 0) + 1

    return counts


def tracked_inventory(root: Path) -> list[str] | None:
    """One full Git index listing; distinguish an empty index from an unreadable one."""
    listing = subprocess.run(["git", "-C", str(root), "ls-files", "-z"], capture_output=True, text=True)
    return [p for p in listing.stdout.split("\0") if p] if listing.returncode == 0 else None


def test_reads(root: Path, corpus: dict[str, str], modules: dict[str, list[str]], *,
               inventory: list[str] | None = None,
               imports_by_text: dict[str, set[str]] | None = None) -> dict[str, set[str]]:
    """Per test: the tracked files, and the directories it enumerates (a glob, rglob, iterdir, walk or listdir in
    its source), that it spells with two or more segments outside scripts/ and tests/ (the import graph covers
    those), itself and transitively through the tests/ helper modules it imports. A directory a source only names to open one
    file under it counts for that file, which the exact read already gives. This is the detector for "a PR edits a
    file a test reads and the test does not run": test_ci_step_table.py reaches every .github/workflows file
    through test_ci_post_merge_checks.load_workflows (a glob); test_egress_gate.py spells ROOT / "docs" / "privacy.md"."""
    exists: dict[str, bool] = {}
    cache: dict[str, set[str]] = {}
    imp_cache: dict[str, set[str]] = dict(imports_by_text) if imports_by_text else {}

    def imports_of(text: str) -> set[str]:
        got = imp_cache.get(text)
        if got is None:
            got = python_imports(text)
            imp_cache[text] = got
        return got

    # Only what git tracks: a path on disk alone (a `.build/` folder, `.git/HEAD` where `.git` is a folder, a file a
    # local tool wrote) differs between a CI checkout, a lane's worktree and a laptop, so the derived read map
    # (python_tests_reading_changes.derived_inputs) drifted by the machine (cmux-next checks, Companion workflows,
    # 2026-12-01). No git: what is on disk.
    if inventory is None:
        inventory = tracked_inventory(root)
    files = set(inventory) if inventory is not None else None
    under = tracked_folder_counts(files or set())

    def on_disk(r: str) -> bool:
        return (root / r).exists() if files is None else r in files or r in under

    def is_file(r: str) -> bool:
        return (root / r).is_file() if files is None else r in files

    def files_under(r: str) -> int:
        if files is None:
            return len(tracked(root, r))
        return under.get(r.rstrip("/"), 0)

    helper_texts: dict[str, str] = {}
    for paths in modules.values():
        for path in paths:
            if path.startswith("tests/") and path not in corpus and path not in helper_texts:
                target = root / path
                if target.is_file():
                    helper_texts[path] = target.read_text(encoding="utf-8", errors="replace")

    all_texts = list(dict.fromkeys([*corpus.values(), *helper_texts.values()]))
    raw = _raw_reads_of(all_texts)

    def reads_of(text: str) -> set[str]:
        if text in cache:
            return cache[text]
        # A folder named only in an assertion is expected output, not one the test lists: the pre-push gate test
        # asserts its refusal names "plans/cmux-next/sidebar-owner/", and with an unrelated iterdir() in the file that
        # counted as enumerating the real folder, so every sidebar look change (each adds an entry there) ran its 193
        # git fixture cases here and went past the step's 900 s (#74905, #76285). declared_reads() already leaves out
        # a string handed to an assertion (an assertion is not an opener); this stays as a second guard, so a later
        # widening of declared_reads cannot bring that folder back.
        declared, expected, enumerates = raw.pop(text, None) or _raw_reads(text)
        # A whole-tree scan guard (it imports guard_delta) reads on a pull request only the files the change touched,
        # so the folders it lists route it whatever their size, one segment (scripts, .github) or code: its cost is
        # its delta run. Left out, cmux#80932 edited a line tests/test_ci_noclobber_sweep.py's allowance named, no
        # step ran the sweep, and cmux-next-guards went red on the push.
        scan = SCAN_SCOPE in imports_of(text)
        out = set()
        for r in declared:
            if "*" in r or r.startswith(("/", "..")) or (not scan and ("/" not in r or r.startswith(CODE_DIRS))):
                continue
            if r not in exists:
                exists[r] = on_disk(r)
            if not exists[r] or r in expected and not is_file(r):
                continue
            if is_file(r) or (enumerates and (scan or files_under(r) <= MAX_READ_DIR_FILES)):
                out.add(r)
        cache[text] = out
        return out

    helper: dict[str, tuple[set[str], set[str]]] = {}
    module_keys = modules.keys()

    def helper_info(stem: str) -> tuple[set[str], set[str]]:
        if stem not in helper:
            reads: set[str] = set()
            imports: set[str] = set()
            for path in modules.get(stem, ()):
                # Keep sparse-checkout parity: follow test helpers only,
                # without opening scripts/ or any other source tree.
                if not path.startswith("tests/"):
                    continue
                if path in corpus:
                    text = corpus[path]
                elif path in helper_texts:
                    text = helper_texts[path]
                elif (root / path).is_file():
                    text = (root / path).read_text(encoding="utf-8", errors="replace")
                else:
                    continue
                reads.update(reads_of(text))
                imports.update(imports_of(text) & module_keys)
            helper[stem] = reads, imports
        return helper[stem]

    def through_helpers(text: str) -> set[str]:
        reads = reads_of(text).copy()
        pending = imports_of(text) & module_keys
        seen: set[str] = set()
        while pending:
            stem = pending.pop()
            if stem in seen:
                continue
            seen.add(stem)
            found, imports = helper_info(stem)
            reads.update(found)
            pending.update(imports - seen)
        return reads

    return {test: through_helpers(text) for test, text in corpus.items()}


_DEFAULT_TEST_READS = test_reads


def _call_test_reads(
    root: Path,
    corpus: dict[str, str],
    modules: dict[str, list[str]],
    *,
    inventory: list[str] | None,
    imports_by_text: dict[str, set[str]] | None,
) -> dict[str, set[str]]:
    """Call test_reads(), omitting optional kwargs for legacy 3-arg monkeypatches (e.g. test_invalidation_cases.py)."""
    if test_reads is _DEFAULT_TEST_READS:
        return test_reads(root, corpus, modules, inventory=inventory, imports_by_text=imports_by_text)
    try:
        params = inspect.signature(test_reads).parameters
    except (TypeError, ValueError):
        return test_reads(root, corpus, modules)
    has_var_kw = any(p.kind is inspect.Parameter.VAR_KEYWORD for p in params.values())
    kwargs: dict[str, object] = {}
    if has_var_kw or (
        "inventory" in params and params["inventory"].kind is not inspect.Parameter.POSITIONAL_ONLY
    ):
        kwargs["inventory"] = inventory
    if has_var_kw or (
        "imports_by_text" in params and params["imports_by_text"].kind is not inspect.Parameter.POSITIONAL_ONLY
    ):
        kwargs["imports_by_text"] = imports_by_text
    return test_reads(root, corpus, modules, **kwargs)


def index_readers(reads: dict[str, set[str]]) -> dict[str, list[str]]:
    """Invert the declared reads once, without changing their selection semantics."""
    indexed: dict[str, list[str]] = {}
    for test, found in reads.items():
        for ref in found:
            indexed.setdefault(ref, []).append(test)
    return indexed


def matching_readers(indexed: dict[str, list[str]], path: str) -> dict[str, str]:
    """Tests reading PATH or an ancestor, with the same first sorted match as the scan.

    All matching references are prefixes of PATH, so shortest first is also
    lexicographically first. Preserve literal slash-boundary matching.
    """
    matched: dict[str, str] = {}
    for end, char in enumerate(path):
        if char == "/":
            ref = path[:end]
            for test in indexed.get(ref, ()):
                matched.setdefault(test, ref)
    for test in indexed.get(path, ()):
        matched.setdefault(test, path)
    return matched


def distinctive(path: str) -> str | None:
    name = Path(path).name
    if not path.startswith(BASENAME_DIRS) or name in COMMON or "." not in name or len(name) < 8:
        return None
    return name


def extract_char_windows(text: str, ch: str, left: int, right: int) -> set[str]:
    """Return every substring ``text[i-left : i+right+1]`` centered at occurrences of ``ch``."""
    out: set[str] = set()
    limit = len(text) - right
    if limit <= left:
        return out
    idx = text.find(ch, left)
    span = right + 1
    while 0 <= idx < limit:
        out.add(text[idx - left : idx + span])
        idx = text.find(ch, idx + 1)
    return out


class BasenameCandidateIndex:
    """Bit-exact anchor-window prefilter for ``cand_path in text or (dist_name and dist_name in text)``.

    Indexes each candidate on an 11-char ``(8, 2)`` window around its last ``.`` (or a 7-char
    ``(2, 4)`` window around its last ``/`` when no dot window fits). Any literal occurrence in
    ``text`` MUST produce that exact window; candidates shorter than the window fall back to direct
    substring checks, and every bucket hit is verified with exact ``in text`` for 100% bit-exactness.
    """

    def __init__(self, candidates: list[tuple[str, str | None]]) -> None:
        self._dot_map: dict[str, list[tuple[str, str | None]]] = {}
        self._slash_map: dict[str, list[tuple[str, str | None]]] = {}
        self._fallback_paths: list[tuple[str, str | None]] = []
        self._fallback_dists: list[tuple[str, str]] = []
        for cand_path, dist_name in candidates:
            d = cand_path.rfind(".")
            covered_by_dot = False
            if d >= 8 and d + 3 <= len(cand_path):
                self._dot_map.setdefault(cand_path[d - 8 : d + 3], []).append((cand_path, dist_name))
                covered_by_dot = True
            else:
                s = cand_path.rfind("/")
                if s >= 2 and s + 5 <= len(cand_path):
                    self._slash_map.setdefault(cand_path[s - 2 : s + 5], []).append((cand_path, dist_name))
                else:
                    self._fallback_paths.append((cand_path, dist_name))
            if dist_name:
                dd = dist_name.rfind(".")
                if not (covered_by_dot and dd >= 8 and dd + 3 <= len(dist_name) and dist_name[dd - 8 : dd + 3] == cand_path[d - 8 : d + 3]):
                    if dd >= 8 and dd + 3 <= len(dist_name):
                        self._dot_map.setdefault(dist_name[dd - 8 : dd + 3], []).append((cand_path, dist_name))
                    else:
                        self._fallback_dists.append((cand_path, dist_name))

    def match_text(self, text: str, *, exclude: str = "") -> set[str]:
        hits: set[str] = set()
        if not text:
            return hits
        if self._dot_map:
            for win in extract_char_windows(text, ".", 8, 2):
                pairs = self._dot_map.get(win)
                if pairs is not None:
                    for cand_path, dist_name in pairs:
                        if cand_path != exclude and cand_path not in hits and (cand_path in text or (dist_name and dist_name in text)):
                            hits.add(cand_path)
        if self._slash_map:
            for win in extract_char_windows(text, "/", 2, 4):
                pairs = self._slash_map.get(win)
                if pairs is not None:
                    for cand_path, dist_name in pairs:
                        if cand_path != exclude and cand_path not in hits and (cand_path in text or (dist_name and dist_name in text)):
                            hits.add(cand_path)
        for cand_path, dist_name in self._fallback_paths:
            if cand_path != exclude and cand_path not in hits and (cand_path in text or (dist_name and dist_name in text)):
                hits.add(cand_path)
        for cand_path, dist_name in self._fallback_dists:
            if cand_path != exclude and cand_path not in hits and dist_name in text:
                hits.add(cand_path)
        return hits


class _CorpusWindowIndex:
    """Inverted `(dot_window, slash_window) -> [test_path]` index over ``corpus`` for ``plan()``."""

    def __init__(self, corpus: dict[str, str]) -> None:
        self._corpus = corpus
        self._by_dot: dict[str, list[str]] = {}
        self._by_slash: dict[str, list[str]] = {}
        for test, text in corpus.items():
            for win in extract_char_windows(text, ".", 8, 2):
                self._by_dot.setdefault(win, []).append(test)
            for win in extract_char_windows(text, "/", 2, 4):
                self._by_slash.setdefault(win, []).append(test)

    def tests_naming(self, path: str, name: str | None) -> list[tuple[str, str]]:
        d = path.rfind(".")
        if d >= 8 and d + 3 <= len(path):
            path_cands: list[str] | None = self._by_dot.get(path[d - 8 : d + 3], [])
        else:
            s = path.rfind("/")
            if s >= 2 and s + 5 <= len(path):
                path_cands = self._by_slash.get(path[s - 2 : s + 5], [])
            else:
                path_cands = None
        if name:
            dd = name.rfind(".")
            if dd >= 8 and dd + 3 <= len(name):
                name_cands: list[str] | None = self._by_dot.get(name[dd - 8 : dd + 3], [])
            else:
                name_cands = None
        else:
            name_cands = []
        if path_cands is None or name_cands is None:
            out: list[tuple[str, str]] = []
            for test, text in self._corpus.items():
                if test != path and (path in text or (name and name in text)):
                    out.append((test, path if path in text else name))  # type: ignore[arg-type]
            return out
        seen: set[str] = set()
        ordered: list[str] = []
        for test in path_cands:
            if test != path and test not in seen:
                seen.add(test)
                ordered.append(test)
        for test in name_cands:
            if test != path and test not in seen:
                seen.add(test)
                ordered.append(test)
        out = []
        for test in ordered:
            text = self._corpus[test]
            if path in text:
                out.append((test, path))
            elif name and name in text:
                out.append((test, name))
        return out


def plan(root: Path, files: list[str], names_data: bool = True, *, python_only: bool = False) -> dict:
    """NAMES_DATA False: a test that only spells a data path (outside BASENAME_DIRS) is not selected for it;
    its readers are, through test_reads(). PYTHON_ONLY returns just the identical ``python`` rows, without
    constructing the language graphs the Python-only CI step would otherwise discard."""
    swift_tests, registry = (None if python_only else SwiftTests(root)), lanes(root)
    users = None
    corpus = python_tests(root)
    extra = json.loads((root / EXTRA).read_text(encoding="utf-8")).get("rules", []) if (root / EXTRA).is_file() else []
    python: dict[str, str] = {}
    swift: dict[tuple[str, str], str] = {}
    cargo: list[str] = []
    outside = None  # cargo_outside_reads(root), read on the first path outside cmux-tui/
    web: dict[str, str] = {}
    native: dict[str, str] = {}
    docs: list[str] = []
    unmapped = []
    reads = None  # indexed test_reads(), read on the first path
    corpus_windows: _CorpusWindowIndex | None = None
    corpus_web = None  # WebTests, read on the first webviews change
    inventory: list[str] | None = None
    inventory_loaded = False

    def shared_inventory() -> list[str] | None:
        nonlocal inventory, inventory_loaded
        if not inventory_loaded:
            inventory = tracked_inventory(root)
            inventory_loaded = True
        return inventory

    py_imports = None
    if any(f.startswith(PY_MODULE_DIRS) and f.endswith(".py") for f in files):
        token = _PLAN_PREFETCH.set((root, shared_inventory(), corpus))
        try:
            py_imports = PythonImports(root)
        finally:
            _PLAN_PREFETCH.reset(token)
    if py_imports is not None:
        by_path = getattr(py_imports, "imports_by_path", None)
        test_imports = {
            test: by_path[test] if (by_path is not None and test in by_path) else python_imports(text)
            for test, text in corpus.items()
        }
    else:
        test_imports = {}
    next_tests, next_files = ([], set()) if python_only else cmux_next_tests(root, files)
    next_package = "Packages/macOS/CmuxNext"
    swift_deferred = ""
    if next_files and next_tests is None:
        # The route marks everything (a manifest, the target graph, a file in no target): every
        # CmuxNext suite is the candidate's swift test tier, not a fast guard.
        swift_deferred = "cmux_next_route.py selects every CmuxNext test target"
    elif next_files:
        for target in next_tests:
            swift.setdefault((next_package, target), "cmux_next_route.py")
    for path in files:
        hit = path in next_files and bool(next_tests is None or next_tests)
        if not python_only:
            if path.startswith(WEB):
                if corpus_web is None:
                    corpus_web = WebTests(root)
                for distance, test in corpus_web.for_file(path):
                    rel = test[len(WEB):]
                    if rel not in web or web[rel][0] > distance:
                        web[rel] = (distance, "changed" if test == path else f"imports {path[len(WEB):]} ({distance} hop{'s' if distance > 1 else ''})")
                    hit = True
            manifest = native_manifest(root, path)
            if manifest:
                native.setdefault(manifest, path)
                hit = True
        if path.startswith(tuple(d + "/" for d in PYTHON_TEST_DIRS)) and Path(path).name.startswith("test_") and path.endswith(".py"):
            if (root / path).is_file():
                python.setdefault(path, "changed")
                hit = True
        if not python_only:
            package = swift_package_root(root, path)
            if package and package != next_package:
                if len(swift_tests.imports(package)) > SWIFT_CAP:
                    swift_deferred = swift_deferred or f"{path} selects every test target of {package}"
                else:
                    for target in swift_tests.imports(package):
                        swift.setdefault((package, target), f"{path} changed")
                hit = True
            found = None if path in next_files else swift_package(root, path)
            if found:
                package, kind, target = found
                if kind == "Tests":
                    selected = [(package, target)]
                else:
                    if users is None:
                        users = dependents(root)
                    selected = [(user, test) for user in sorted(users.get(package, {package}))
                                for test in swift_tests.for_source(user, target)]
                for key in selected:
                    swift.setdefault(key, path)
                hit = hit or bool(selected)
            if path.startswith("cmux-tui/"):
                cargo.append(path)
                hit = True
            else:
                if outside is None:
                    outside = cargo_outside_reads(root)
                if any(path == ref or path.startswith(ref + "/") for ref in outside):
                    cargo.append(path)
                    hit = True
        if reads is None:
            # Data-only changes need the module inventory for helper reads, not
            # the reverse import graph (which reads every Python source).
            inv = shared_inventory()
            modules = py_imports.modules if py_imports is not None else python_modules(root, inventory=inv)
            imp_by_text = {corpus[test]: imps for test, imps in test_imports.items()} if test_imports else None
            reads = index_readers(_call_test_reads(root, corpus, modules, inventory=inv, imports_by_text=imp_by_text))
        for test, via in matching_readers(reads, path).items():
            if test != path and via:
                python.setdefault(test, f"reads {via} (reaches {path})")
                hit = True
        name = distinctive(path)
        if names_data or path.startswith(BASENAME_DIRS):
            if corpus_windows is None and len(files) >= 4:
                corpus_windows = _CorpusWindowIndex(corpus)
            if corpus_windows is not None:
                for test, matched_ref in corpus_windows.tests_naming(path, name):
                    python.setdefault(test, f"names {matched_ref}")
                    hit = True
            else:
                for test, text in corpus.items():
                    if test != path and (path in text or (name and name in text)):
                        python.setdefault(test, f"names {path if path in text else name}")
                        hit = True
        reached = py_imports.reach(path) if py_imports else set()
        for test, imported in test_imports.items():
            via = sorted(imported & reached)
            if test != path and via:
                python.setdefault(test, f"imports {via[0]} (reaches {path})")
                hit = True
        if REGISTRY_FRAGMENT.fullmatch(path):
            # A registry fragment selects what the single file did: the tests that read the registry.
            for test, text in corpus.items():
                if REGISTRY in text or REGISTRY_FRAGMENTS in text:
                    python.setdefault(test, f"reads the test registry ({path})")
                    hit = True
        for rule in extra:
            if path.startswith(rule["prefix"]):
                for test in rule.get("python", []):
                    python.setdefault(test, f"{EXTRA}: {rule['prefix']}")
                hit = True
        if python_only:
            continue
        if not hit and is_doc(path):
            docs.append(path)  # a plans/ or docs/ file no test names
        elif not hit:
            unmapped.append(path)
    python_rows = [{"path": p, "lane": registry.get(p, ("", False))[0], "serial": registry.get(p, ("", False))[1], "why": why}
                   for p, why in sorted(python.items())]
    if python_only:
        return {"python": python_rows}
    # A module most of the suite reaches would make the car's guard the whole web suite: keep the
    # nearest WEB_CAP tests (by import distance, then name). The candidate's web tier runs the rest.
    nearest = sorted(web.items(), key=lambda item: (item[1][0], item[0]))[:WEB_CAP]
    return {
        "files": files,
        "python": python_rows,
        "swift": [] if swift_deferred or len(swift) > SWIFT_CAP else
                 [{"package": p, "filter": t, "why": why} for (p, t), why in sorted(swift.items())],
        "swift_deferred": swift_deferred or (f"{len(swift)} Swift test targets (over {SWIFT_CAP})" if len(swift) > SWIFT_CAP else ""),
        "cargo": {"changed": bool(cargo), "files": cargo},
        "web": [{"path": p, "why": why, "browser": corpus_web.browser(WEB + p)} for p, (_, why) in sorted(nearest)],
        "web_dropped": len(web) - len(nearest),
        "native": [{"manifest": m, "why": why} for m, why in sorted(native.items())],
        "docs": docs,
        "unmapped": unmapped,
    }


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--root", default=".")
    parser.add_argument("--base")
    parser.add_argument("--head", default="HEAD")
    parser.add_argument("--files", nargs="*")
    args = parser.parse_args(argv)
    root = Path(args.root).resolve()
    if args.files is not None:
        files = sorted(set(args.files))
    elif args.base:
        files = changed_files(root, args.base, args.head)
    else:
        parser.error("give --base (and --head) or --files")
    print(json.dumps(plan(root, files), indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
