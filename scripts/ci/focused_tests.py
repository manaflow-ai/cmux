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
import json
import os
import re
import subprocess
import sys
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
    paths = [root / REGISTRY] if (root / REGISTRY).is_file() else []
    if (root / REGISTRY_FRAGMENTS).is_dir():
        paths += sorted((root / REGISTRY_FRAGMENTS).glob("*.toml"), key=lambda path: path.name)
    return [path.read_text(encoding="utf-8") for path in paths]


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
            for target in sorted(p for p in tests.iterdir() if p.is_dir()) if tests.is_dir() else []:
                names = set()
                for source in target.rglob("*.swift"):
                    names |= set(IMPORT.findall(source.read_text(encoding="utf-8", errors="replace")))
                found[target.name] = names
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
    names = set()
    for source, items, plain in PY_IMPORT.findall(text):
        for dotted in ([source] + items.replace("(", " ").replace(")", " ").split(",")) if source else plain.split(","):
            words = dotted.split()
            if words:
                names.update(words[0].split("."))
    return names


PY_MODULE_DIRS = ("scripts/", "tests/")  # where tests import modules from (scripts/ci, tests/ helpers)


def python_modules(root: Path, *, inventory: list[str] | None = None) -> dict[str, list[str]]:
    """Module stem -> the tracked scripts/ and tests/ .py paths of that stem, from git's listing alone (no file read):
    what test_reads() needs to find a test's helpers, so a sparse checkout without scripts/ derives the same reads."""
    modules: dict[str, list[str]] = {}
    paths = (tracked(root, "scripts") + tracked(root, "tests") if inventory is None
             else (path for path in inventory if path.startswith(PY_MODULE_DIRS)))
    for path in paths:
        if path.endswith(".py") and "/node_modules/" not in path:
            modules.setdefault(Path(path).stem, []).append(path)
    return modules


class PythonImports:
    """Which Python tests import a repo script or test helper module, directly or through others.
    Tests reach scripts by `sys.path.insert(0, ".../scripts/ci")` and `import affected_tests`,
    which names no path: a change to scripts/ci/gh_expressions.py must still select the tests that
    import it (a replay of merged PRs found reds the naming scan skipped). Matching is by module
    name; two scripts with the same stem both count, which only runs more."""

    def __init__(self, root: Path):
        modules = python_modules(root)
        self.modules = modules
        self.importers: dict[str, set[str]] = {}
        for stem, paths in modules.items():
            for path in paths:
                file = root / path
                text = file.read_text(encoding="utf-8", errors="replace") if file.is_file() else ""
                for name in python_imports(text):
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
        for source in files:
            if not source.endswith(EXTENSIONS):
                continue
            if WEB_TEST.search(source):
                self.tests.add(source)
            text = (root / source).read_text(encoding="utf-8", errors="replace")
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
        text = (self.root / test).read_text(encoding="utf-8", errors="replace")
        return "requireBrowserLane" in text or "playwright" in text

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
    return {str(p.relative_to(root)): p.read_text(encoding="utf-8", errors="replace")
            for directory in PYTHON_TEST_DIRS for p in sorted((root / directory).glob("test_*.py"))}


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


class _Index:
    """One parse of a source, walked once: its nodes in ast.walk order, each node's parent and children.
    declared_reads() and asserted_only() share it, and used() reads a subtree's names from a memo, so a source costs
    one parse and a linear walk, not one walk per loop it holds (python_tests_reading_changes' derived inputs took
    26 s cold on a lane host and past 60 s on the overflow runner, where `ci/run route` built them: #79289)."""

    def __init__(self, tree: ast.AST):
        self.tree = tree
        self.nodes: list[ast.AST] = []
        self.parent: dict[ast.AST, ast.AST] = {}
        self.children: dict[ast.AST, list[ast.AST]] = {}
        todo = [tree]
        while todo:  # breadth-first, as ast.walk
            batch, todo = todo, []
            for node in batch:
                self.nodes.append(node)
                kids = list(ast.iter_child_nodes(node))
                self.children[node] = kids
                for child in kids:
                    self.parent[child] = node
                todo.extend(kids)

    def walk(self, top: ast.AST) -> list[ast.AST]:
        out, todo = [], [top]
        while todo:
            node = todo.pop()
            out.append(node)
            todo.extend(self.children.get(node, ()))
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
    - a string a name holds, alone or in a tuple, list or set, when the source joins that name onto a path (not to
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
    tree, parent, children = index.tree, index.parent, index.children

    def written(node: ast.AST) -> bool:
        """NODE is part of a chain a write method is called on."""
        while _div(parent.get(node)):
            node = parent[node]
        up = parent.get(node)
        return isinstance(up, ast.Attribute) and up.attr in WRITES

    def own(n: ast.AST) -> frozenset[str]:
        """The names node N itself joins onto a path (not to write it) or hands to an opener."""
        if _div(n) and isinstance(n.right, ast.Name) and not written(n):
            return frozenset((n.right.id,))
        if isinstance(n, ast.Call) and _opener(n):
            return frozenset(a.id for a in [*n.args, *(k.value for k in n.keywords)] if isinstance(a, ast.Name))
        return _NO_NAMES

    below: dict[ast.AST, frozenset[str]] = {}
    for n in reversed(index.nodes):  # children before parents: each subtree's names, once
        names = own(n)
        for child in children[n]:
            if below[child]:
                names = names | below[child]
        below[n] = names

    def used(scope) -> set[str]:
        """The names SCOPE joins onto a path (not to write it) or hands to an opener."""
        return set().union(*(below[top] if top in below else _NO_NAMES for top in scope))

    def targets(target: ast.AST) -> set[str]:
        return {n.id for n in index.walk(target) if isinstance(n, ast.Name)}

    joined = used([tree])
    # A name bound to a collection is read when a loop or comprehension iterates it into a name it joins or opens.
    iterated: set[str] = set()
    for n in index.nodes:
        if isinstance(n, (ast.For, ast.AsyncFor)) and isinstance(n.iter, ast.Name) and targets(n.target) & used(n.body):
            iterated.add(n.iter.id)
        elif isinstance(n, (ast.ListComp, ast.SetComp, ast.GeneratorExp, ast.DictComp)):
            body = [n.elt] if not isinstance(n, ast.DictComp) else [n.key, n.value]
            for gen in n.generators:
                if isinstance(gen.iter, ast.Name) and targets(gen.target) & used([*body, *gen.ifs]):
                    iterated.add(gen.iter.id)

    def loop_reads(literal: ast.AST) -> bool:
        """LITERAL is what a loop or comprehension iterates into a name it joins or opens."""
        up = parent.get(literal)
        if isinstance(up, (ast.For, ast.AsyncFor)) and up.iter is literal:
            return bool(targets(up.target) & used(up.body))
        if isinstance(up, ast.comprehension) and up.iter is literal:
            comp = parent.get(up)
            body = [comp.key, comp.value] if isinstance(comp, ast.DictComp) else [getattr(comp, "elt", comp)]
            return bool(targets(up.target) & used([*body, *up.ifs]))
        return False

    def bound_reads(assign: ast.AST) -> bool:
        names = assign.targets if isinstance(assign, ast.Assign) else [assign.target]
        return any(isinstance(n, ast.Name) and (n.id in joined or n.id in iterated) for n in names)

    def reads(node: ast.AST) -> bool:
        if written(node):
            return False
        if _div(node) or _div(parent.get(node)):
            return True  # ROOT / "docs" / "privacy.md", ROOT / "docs/privacy.md"
        up = parent.get(node)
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
    for node in index.nodes:
        if not isinstance(node, (ast.Constant, ast.BinOp)):
            continue
        if _div(parent.get(node)) and _chain(parent[node]) is not None:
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
    expected = [arg for node in index.nodes if _is_assertion(node) for arg in _call_arguments(node)
                if isinstance(arg, ast.Constant)]
    remaining = _spelled(tree, expected)
    if candidates is not None:
        remaining &= candidates
    if not remaining:
        return remaining
    held = {id(arg) for arg in expected}
    # Only assertion candidates can survive the difference. Stop once every
    # candidate also occurs elsewhere; unrelated spellings need no set entries.
    for value in _spellings(node for node in index.nodes if id(node) not in held):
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
    for node in index.nodes:
        if (isinstance(node, ast.Assign) and len(node.targets) == 1 and isinstance(node.targets[0], ast.Name)
                and isinstance(node.value, (ast.Tuple, ast.List)) and node.value.elts
                and all(isinstance(e, ast.Constant) and isinstance(e.value, str) for e in node.value.elts)):
            bound[node.targets[0].id] = [e.value for e in node.value.elts]
    out: set[str] = set()
    for node in index.nodes:
        if not isinstance(node, (ast.List, ast.Tuple)):
            continue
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


# Parsing is most of test_reads()' cost (the whole tests/ corpus is 12 s of ast.parse on one core), so it runs on
# up to this many processes; the answer is the same as one process's.
READ_JOBS = 8


def _raw_reads_of(texts: list[str]) -> dict[str, tuple[set[str], set[str], bool]]:
    try:
        from ci_process_tree import usable_cpus  # the slot's CPUs, not the host's
        cpus = usable_cpus()
    except ImportError:  # a sparse checkout without it
        cpus = os.cpu_count() or 1
    jobs = min(READ_JOBS, cpus)
    if jobs > 1 and len(texts) > 64:
        from concurrent.futures import ProcessPoolExecutor

        try:
            with ProcessPoolExecutor(jobs) as pool:
                return dict(zip(texts, pool.map(_raw_reads, texts, chunksize=8)))
        except (OSError, RuntimeError):  # no processes here (a sandbox, a broken pool): one process reads them
            pass
    return {text: _raw_reads(text) for text in texts}


def tracked_folder_counts(files: set[str]) -> dict[str, int]:
    """Count tracked descendants once per distinct immediate parent.

    Preserve pathlib's ancestor spelling and exclude the checkout root, just
    as the original folder-membership and descendant-count scans did.
    """
    from collections import Counter

    counts: dict[str, int] = {}
    # Use the spelling as the key, even on a case-insensitive pathlib flavour.
    for folder, count in Counter(str(Path(f).parent) for f in files).items():
        for name in (folder, *(str(parent) for parent in Path(folder).parents)):
            if name != ".":
                counts[name] = counts.get(name, 0) + count
    return counts


def tracked_inventory(root: Path) -> list[str] | None:
    """One full Git index listing; distinguish an empty index from an unreadable one."""
    listing = subprocess.run(["git", "-C", str(root), "ls-files", "-z"], capture_output=True, text=True)
    return [p for p in listing.stdout.split("\0") if p] if listing.returncode == 0 else None


def test_reads(root: Path, corpus: dict[str, str], modules: dict[str, list[str]], *,
               inventory: list[str] | None = None) -> dict[str, set[str]]:
    """Per test: the tracked files, and the directories it enumerates (a glob, rglob, iterdir, walk or listdir in
    its source), that it spells with two or more segments outside scripts/ and tests/ (the import graph covers
    those), itself and transitively through the tests/ helper modules it imports. A directory a source only names to open one
    file under it counts for that file, which the exact read already gives. This is the detector for "a PR edits a
    file a test reads and the test does not run": test_ci_step_table.py reaches every .github/workflows file
    through test_ci_post_merge_checks.load_workflows (a glob); test_egress_gate.py spells ROOT / "docs" / "privacy.md"."""
    exists: dict[str, bool] = {}
    cache: dict[str, set[str]] = {}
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

    raw = _raw_reads_of(list(dict.fromkeys(corpus.values())))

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
        scan = SCAN_SCOPE in python_imports(text)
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

    def helper_info(stem: str) -> tuple[set[str], set[str]]:
        if stem not in helper:
            reads: set[str] = set()
            imports: set[str] = set()
            for path in modules.get(stem, ()):
                # Keep sparse-checkout parity: follow test helpers only,
                # without opening scripts/ or any other source tree.
                if not path.startswith("tests/") or not (root / path).is_file():
                    continue
                text = corpus[path] if path in corpus else (root / path).read_text(
                    encoding="utf-8", errors="replace")
                reads.update(reads_of(text))
                imports.update(python_imports(text) & modules.keys())
            helper[stem] = reads, imports
        return helper[stem]

    def through_helpers(text: str) -> set[str]:
        reads = reads_of(text).copy()
        pending = python_imports(text) & modules.keys()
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
    corpus_web = None  # WebTests, read on the first webviews change
    py_imports = PythonImports(root) if any(f.startswith(PY_MODULE_DIRS) and f.endswith(".py") for f in files) else None
    test_imports = {test: python_imports(text) for test, text in corpus.items()} if py_imports else {}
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
            modules = py_imports.modules if py_imports is not None else python_modules(root)
            reads = index_readers(test_reads(root, corpus, modules))
        for test, via in matching_readers(reads, path).items():
            if test != path and via:
                python.setdefault(test, f"reads {via} (reaches {path})")
                hit = True
        name = distinctive(path)
        for test, text in (corpus.items() if names_data or path.startswith(BASENAME_DIRS) else ()):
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
