#!/usr/bin/env python3
"""Every file a path-filtered workflow's tests read starts that workflow.

A workflow with `paths:` or `paths-ignore:` on `pull_request` or `push` runs only for the files its filter admits. A
test it runs that reads a file outside the filter (an import from a sibling tool, a sourced shell library, a fixture
it opens by a path built from `__file__`) misses every change to that file: the PR that breaks it merges green and
the next PR that touches a listed path inherits the red (2026-11-10: a suite imported a sibling tool's module that
its workflow did not list, and two PRs broke it unseen).

For each filtered event this reads the steps that event can run (a step or job whose `if:` names only another event
is left out; reusable workflows and local composite actions are followed), finds the tests they run (a test file a
command or interpreter runs or a `for` list names, `unittest discover`, `python -m unittest a.b`, `pytest DIR`,
`go test ./...`; a test is `test_*`, `*_test.*`, `*.test.*`, `*_tests.*` or under `test/` or `tests/`), and follows
each test's inputs, transitively:

  python  imports, resolved against the importing file's directory, every directory a visited file puts on sys.path
          (`sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "tools" / "x"))`) and the step's working
          directory; and every tracked file a path built from `__file__` names (Path / os.path.join / .parent /
          .parents[n] / with_name). A file passed to subprocess, spec_from_file_location or runpy is followed in
          turn; any other (a fixture, a text it asserts on) is an input read as data.
  shell   `source X` / `. X` and what a command runs (its first word, or an interpreter's script), once
          `$(dirname "$0")`, `${BASH_SOURCE%/*}`, `$(cd X && pwd)`, `$(git rev-parse --show-toplevel)`,
          $GITHUB_WORKSPACE, `cd` and the script's own literal assignments are substituted; `< FILE` is read as data.
  go      a `go test` package's .go files and the packages it imports from the same module.

An input it cannot resolve without guessing (an import of no tracked module outside the standard library, a path
that keeps a `$VAR` or a `${{ }}`, a directory listing) is listed as unknown and never fails the check. A push filter
on a workflow no pull request runs picks what to release, not what to test (widening it would publish more), so it
is listed, not checked. A gap is a resolved input the event's filter does not admit; `covered(test, input, workflow,
event, document)`, a repository's own router that already runs that test for that input whenever the event runs,
can excuse a test; the input is a gap unless it excuses every test that reads it. GitHub's `?` and `+` filter
operators (zero-or-one and one-or-more of the previous character) are read as one character and a literal `+`:
that can only miss a gap, never report a false one.

    python3 workflow_paths_cover_inputs.py [--root DIR] [--json] [--unknown]   # exit 1 when a gap is found
"""
from __future__ import annotations

import argparse
import ast
import fnmatch
import functools
import json
import multiprocessing
import os
import threading
import re
import shlex
import subprocess
import sys
import warnings
from bisect import bisect_left
from dataclasses import dataclass, field
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))
import gh_expressions  # noqa: E402  (finds each ${{ }}: a regex cuts at a }} in a string)

EVENTS = ("pull_request", "pull_request_target", "push")
FILTERS = ("paths", "paths-ignore")
STDLIB = set(getattr(sys, "stdlib_module_names", ())) | set(sys.builtin_module_names) | {"__future__"}
TEST_NAME = re.compile(r"(^test_.*|.*_test\.[^/]+|.*\.test\.[^/]+|.*_tests?\.[^/]+|^tests?\.(sh|py)|.*-tests?\.sh)$")
TEST_DIR = re.compile(r"(^|/)tests?/")
EVENT_TERM = re.compile(r"github\.event_name\s*(==|!=)\s*'([a-z_]+)'")
SCRIPT_DIR_EXPR = re.compile(
    r"\$\(\s*dirname\s+(?:--\s+)?\"?\$(?:0|\{0\}|\{BASH_SOURCE\[0\]\}|\{BASH_SOURCE\}|BASH_SOURCE)\"?\s*\)"
    r"|\$\{(?:BASH_SOURCE(?:\[0\])?|0)%/\*\}")
CD_PWD = re.compile(r"\$\(\s*cd\s+(?:--\s+)?\"?([^\"$()`;&|]+?)\"?\s*(?:&&|;)\s*pwd(?:\s+-P)?\s*\)")
TOPLEVEL = re.compile(r"\$\(\s*git\s+(?:-C\s+\S+\s+)?rev-parse\s+--show-toplevel\s*\)")
ASSIGN = re.compile(r"^\s*(?:export\s+|readonly\s+|local\s+|declare\s+(?:-\w+\s+)*)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$")
VAR = re.compile(r"\$\{([A-Za-z_][A-Za-z0-9_]*)(?::?-([^}]*))?\}|\$([A-Za-z_][A-Za-z0-9_]*)")
SHELLS = {"bash", "sh", "zsh", "source", "."}
INTERPRETERS = re.compile(r"^(bash|sh|zsh|dash|python3?(\.\d+)?|node|bun|deno|ruby|perl|pytest)$")
PREFIXES = {"exec", "env", "command", "time", "sudo", "nice", "timeout", "xargs", "then", "do", "else", "!", "{"}
# Calls whose path arguments a Python file runs or loads as code; any other path it builds is read as data.
RUN_CALLS = {"run", "call", "check_call", "check_output", "Popen", "execv", "execvp", "execve", "spawnv",
             "spec_from_file_location", "run_path", "SourceFileLoader", "import_path", "load_source"}


# --------------------------------------------------------------------------------------------- filters
@functools.lru_cache(maxsize=None)
def glob_regex(pattern: str) -> re.Pattern:
    """A GitHub paths-filter glob: `**` crosses directories, `*` and `?` do not, `[..]` is a class."""
    out, i = "", 0
    while i < len(pattern):
        if pattern.startswith("**/", i):
            out, i = out + "(?:.*/)?", i + 3
        elif pattern.startswith("**", i):
            out, i = out + ".*", i + 2
        elif pattern[i] == "*":
            out, i = out + "[^/]*", i + 1
        elif pattern[i] == "?":
            out, i = out + "[^/]", i + 1
        elif pattern[i] == "[" and "]" in pattern[i + 2:]:
            end = pattern.index("]", i + 2)
            body = pattern[i + 1:end]
            body = ("^" + body[1:]) if body.startswith("!") else body
            klass = "[" + body.replace("\\", "\\\\") + "]"
            try:
                with warnings.catch_warnings():
                    warnings.simplefilter("ignore")
                    re.compile(klass)
            except re.error:
                klass = re.escape(pattern[i:end + 1])
            out, i = out + klass, end + 1
        else:
            out, i = out + re.escape(pattern[i]), i + 1
    return re.compile(out + r"\Z")


@functools.lru_cache(maxsize=256)
def compiled_filter(patterns: tuple[str, ...]) -> tuple[tuple[bool, re.Pattern], ...]:
    """Compile the exact ordered filter once, newest pattern first."""
    return tuple((p.startswith("!"), glob_regex(p[1:] if p.startswith("!") else p))
                 for p in reversed(patterns))


def admits(kind: str, patterns: list[str], path: str) -> bool:
    """Whether a change to `path` alone starts the event under this filter (later patterns win; `!` negates)."""
    ignored = kind == "paths-ignore"
    # The last matching pattern owns the verdict. Earlier patterns cannot change it.
    for negated, regex in compiled_filter(tuple(map(str, patterns))):
        if regex.match(path):
            return negated if ignored else not negated
    return ignored


def triggers(document) -> dict:
    events = document.get("on", document.get(True)) if isinstance(document, dict) else None
    if isinstance(events, str):
        return {events: {}}
    if isinstance(events, list):
        return {e: {} for e in events}
    return events if isinstance(events, dict) else {}


def filtered_events(document) -> dict[str, tuple[str, list[str]]]:
    """{event: (filter kind, patterns)} for each push / pull_request event that has a path filter."""
    out = {}
    for event, config in triggers(document).items():
        if event in EVENTS and isinstance(config, dict):
            for kind in FILTERS:
                if kind in config:
                    out[event] = (kind, [str(p) for p in (config.get(kind) or [])])
    return out


def may_run_for(condition, event: str) -> bool:
    """False only when an `if:` made of `&&` terms has one that names another event."""
    text = str(condition or "")
    if "||" in text or "!(" in text:
        return True
    for op, name in EVENT_TERM.findall(text):
        if (op == "==") != (name == event):
            return False
    return True


# --------------------------------------------------------------------------------------------- the tree
@dataclass
class Repo:
    root: Path
    tracked: set[str] = field(default_factory=set)
    dirs: set[str] = field(default_factory=set)
    py_dirs: set[str] = field(default_factory=set)  # directories holding Python somewhere below
    ordered: list[str] = field(default_factory=list)
    globs: dict[str, list[str]] = field(default_factory=dict)
    _is_file_cache: dict[str, bool] = field(default_factory=dict)
    _go_by_dir: dict[str, list[str]] | None = field(default=None, repr=False)
    _go_non_test_by_dir: dict[str, list[str]] | None = field(default=None, repr=False)
    _root_str: str = field(default="", repr=False)
    _root_prefix: str = field(default="", repr=False)

    def __post_init__(self):
        self._root_str = str(self.root)
        self._root_prefix = self._root_str + os.sep

    @classmethod
    def load(cls, root: Path) -> "Repo":
        out = subprocess.run(["git", "-C", str(root), "ls-files", "-z"],
                             capture_output=True, check=True, timeout=60).stdout
        tracked = {p for p in out.decode("utf-8", "replace").split("\0") if p}
        dirs, py_dirs = {""}, {""}
        for path in tracked:
            slash = path.rfind("/")
            if slash > 0:
                d = path[:slash]
                if d not in dirs:
                    cur = d
                    while cur and cur not in dirs:
                        dirs.add(cur)
                        s = cur.rfind("/")
                        cur = cur[:s] if s > 0 else ""
                if path.endswith(".py") and d not in py_dirs:
                    cur = d
                    while cur and cur not in py_dirs:
                        py_dirs.add(cur)
                        s = cur.rfind("/")
                        cur = cur[:s] if s > 0 else ""
        return cls(root.resolve(), tracked, dirs, py_dirs)

    def rel(self, absolute: str) -> str | None:
        """The repo path of an absolute path, or None outside the repo."""
        norm = os.path.normpath(absolute)
        root = self._root_str
        if norm == root:
            return ""
        if norm.startswith(self._root_prefix):
            return norm[len(self._root_prefix):].replace(os.sep, "/")
        return None

    def sorted(self) -> list[str]:
        if not self.ordered:
            self.ordered = sorted(self.tracked)
        return self.ordered

    def abs(self, rel: str) -> str:
        if not rel:
            return self._root_str
        if rel[0] != "/" and not rel.startswith("./") and "//" not in rel and rel != ".":
            return f"{self._root_prefix}{rel}"
        return str(self.root / rel)

    def is_file(self, rel: str | None) -> bool:
        if rel is None or rel not in self.tracked:
            return False
        cached = self._is_file_cache.get(rel)
        if cached is None:
            cached = (self.root / rel).is_file()
            self._is_file_cache[rel] = cached
        return cached

    def is_dir(self, rel: str | None) -> bool:
        return rel is not None and rel in self.dirs

    def _ensure_go_index(self) -> None:
        if self._go_by_dir is not None:
            return
        by_dir: dict[str, list[str]] = {}
        non_test: dict[str, list[str]] = {}
        for path in self.sorted():
            if path.endswith(".go"):
                d = path.rsplit("/", 1)[0] if "/" in path else ""
                by_dir.setdefault(d, []).append(path)
                if not path.endswith("_test.go"):
                    non_test.setdefault(d, []).append(path)
        self._go_by_dir = by_dir
        self._go_non_test_by_dir = non_test

    def go_files_in(self, directory: str, *, include_tests: bool = False) -> list[str]:
        self._ensure_go_index()
        table = self._go_by_dir if include_tests else self._go_non_test_by_dir
        return list(table.get(directory, ()))

    def glob(self, rel_pattern: str) -> list[str]:
        """Tracked files matching a shell glob (`*` stays within one directory, `**` crosses them)."""
        if rel_pattern in self.globs:
            return self.globs[rel_pattern]
        if not self.ordered:
            self.ordered = sorted(self.tracked)
        literal = _GLOB_META_RE.split(rel_pattern, maxsplit=1)[0]
        prefix = literal.rsplit("/", 1)[0] + "/" if "/" in literal else ""
        with warnings.catch_warnings():
            warnings.simplefilter("ignore")
            regex = glob_regex(rel_pattern)
        out = []
        for path in self.ordered[bisect_left(self.ordered, prefix):]:
            if not path.startswith(prefix):
                break
            if regex.match(path):
                out.append(path)
        self.globs[rel_pattern] = out
        return out


_GLOB_META_RE = re.compile(r"[*?\[]")


def is_test(rel: str) -> bool:
    return bool(TEST_NAME.match(rel.rsplit("/", 1)[-1]) or TEST_DIR.search(rel))


# --------------------------------------------------------------------------------------------- python
@dataclass
class PyFacts:
    imports: list[tuple[str, int, tuple[str, ...]]]  # (module, level, names imported from it)
    paths: list[str]  # absolute paths the file builds from __file__ (files and directories)
    sys_path: list[str]  # absolute directories the file puts on sys.path
    globs: list[str]  # absolute glob patterns (a directory's glob / rglob)
    runs: list[str]  # the paths among `paths` the file runs or loads (a subprocess, spec_from_file_location, runpy)
    # glob patterns of a listing whose base the walker could not evaluate (`root / rel`, `root` a parameter or
    # `--root`'s value), relative to that unknown root; the walker keeps the ones naming a repository directory
    rooted_globs: list[str] = field(default_factory=list)


class PathEval:
    """Evaluates the expressions a Python file builds paths with; each value is a list of candidates."""

    PATH_CALLS = {"Path", "PurePath", "PosixPath", "PurePosixPath"}
    IDENTITY = {"resolve", "absolute", "expanduser", "as_posix", "__fspath__"}
    IDENTITY_FUNCS = {"str", "os.fspath", "os.path.abspath", "os.path.realpath", "os.path.normpath",
                      "fspath", "abspath", "realpath", "normpath"}

    def __init__(self, file: str, nodes: list[ast.AST], *, _env: dict[str, list[ast.AST]] | None = None):
        self.file = file
        if _env is not None:
            self.env = _env
        else:
            self.env = {}
            name_loops: list[tuple[str, str]] = []
            for node in nodes:
                t = type(node)
                if t is ast.Assign:
                    for target in node.targets:
                        if type(target) is ast.Name:
                            self.env.setdefault(target.id, []).append(node.value)
                elif (t is ast.AnnAssign or t is ast.NamedExpr) and type(node.target) is ast.Name and node.value:
                    self.env.setdefault(node.target.id, []).append(node.value)
                elif (t is ast.For or t is ast.comprehension) and type(node.target) is ast.Name:
                    it = type(node.iter)
                    if it is ast.Tuple or it is ast.List:
                        self.env.setdefault(node.target.id, []).extend(node.iter.elts)
                    elif it is ast.Name:
                        name_loops.append((node.target.id, node.iter.id))
            for target_id, iter_id in name_loops:  # `for rel in SOURCE_DIRS:` over a name bound to a tuple or list literal
                for value in self.env.get(iter_id, ()):
                    if type(value) is ast.Tuple or type(value) is ast.List:
                        self.env.setdefault(target_id, []).extend(value.elts)
        self.stack: set[int] = set()
        self.memo: dict[int, list] = {}

    @staticmethod
    def dotted(node) -> str:
        if isinstance(node, ast.Name):
            return node.id
        if isinstance(node, ast.Attribute):
            base = PathEval.dotted(node.value)
            return f"{base}.{node.attr}" if base else ""
        return ""

    def eval(self, node) -> list:
        """Candidates: ("p", absolute path) or ("s", string)."""
        key = id(node)
        if key in self.memo:
            return self.memo[key]
        if key in self.stack:
            return []
        self.stack.add(key)
        try:
            value = list(dict.fromkeys(self._eval(node)))[:32]
        finally:
            self.stack.discard(key)
        self.memo[key] = value
        return value

    def _eval(self, node) -> list:
        if isinstance(node, ast.Constant) and isinstance(node.value, str):
            return [("s", node.value)]
        if isinstance(node, ast.Name):
            if node.id == "__file__":
                return [("p", self.file)]
            out = []
            for value in self.env.get(node.id, [])[:8]:
                out.extend(self.eval(value))
            return out
        if isinstance(node, ast.JoinedStr):
            return []
        if isinstance(node, ast.BinOp) and isinstance(node.op, ast.Div):
            return [("p", os.path.join(left, right)) for kl, left in self.eval(node.left) if kl == "p"
                    for kr, right in self.eval(node.right) if kr == "s"]
        if isinstance(node, ast.BinOp) and isinstance(node.op, ast.Add):
            return [(kl, left + right) for kl, left in self.eval(node.left)
                    for kr, right in self.eval(node.right) if kr == "s"]
        if isinstance(node, ast.Attribute):
            if node.attr == "parent":
                return [("p", os.path.dirname(os.path.normpath(v))) for k, v in self.eval(node.value) if k == "p"]
            return []
        if isinstance(node, ast.Subscript) and isinstance(node.value, ast.Attribute) and node.value.attr == "parents":
            index = node.slice
            if isinstance(index, ast.Constant) and isinstance(index.value, int) and index.value >= 0:
                out = []
                for k, v in self.eval(node.value.value):
                    if k == "p":
                        v = os.path.normpath(v)
                        for _ in range(index.value + 1):
                            v = os.path.dirname(v)
                        out.append(("p", v))
                return out
            return []
        if isinstance(node, ast.Call):
            name = self.dotted(node.func)
            short = name.rsplit(".", 1)[-1]
            args = node.args
            if short in self.PATH_CALLS and args:
                out = [(("p" if k == "p" else "s"), v) for k, v in self.eval(args[0])]
                for arg in args[1:]:
                    out = [(k, os.path.join(v, s)) for k, v in out for ks, s in self.eval(arg) if ks == "s"]
                return [("p", v) for k, v in out if k == "p"]
            if name in ("os.path.join", "path.join") and args:
                out = [(k, v) for k, v in self.eval(args[0]) if k == "p"]
                for arg in args[1:]:
                    out = [("p", os.path.join(v, s)) for _, v in out for ks, s in self.eval(arg) if ks == "s"]
                return out
            if name in ("os.path.dirname", "dirname") and len(args) == 1:
                return [("p", os.path.dirname(os.path.normpath(v))) for k, v in self.eval(args[0]) if k == "p"]
            if name in self.IDENTITY_FUNCS and len(args) == 1:
                return self.eval(args[0])
            if isinstance(node.func, ast.Attribute):
                attr = node.func.attr
                if attr in self.IDENTITY:
                    return self.eval(node.func.value)
                if attr in ("joinpath",):
                    out = [(k, v) for k, v in self.eval(node.func.value) if k == "p"]
                    for arg in args:
                        out = [("p", os.path.join(v, s)) for _, v in out for ks, s in self.eval(arg) if ks == "s"]
                    return out
                if attr == "with_name" and len(args) == 1:
                    return [("p", os.path.join(os.path.dirname(os.path.normpath(v)), s))
                            for k, v in self.eval(node.func.value) if k == "p" for ks, s in self.eval(args[0]) if ks == "s"]
        return []

    def rooted(self, node, depth: int = 0) -> list[str]:
        """A directory expression whose root eval cannot resolve, as paths under that unknown root: `root / "a"`
        gives "a", `(root / rel)` with `rel` from `SOURCE_DIRS` gives each of them, a bare unknown root gives ""."""
        if depth > 8:
            return []
        if isinstance(node, ast.BinOp) and isinstance(node.op, ast.Div):
            if any(k == "p" for k, _ in self.eval(node.left)):
                return []  # resolved from __file__: eval already has it
            rights = [v for k, v in self.eval(node.right) if k == "s"]
            return [os.path.normpath(os.path.join(left, right)) for left in self.rooted(node.left, depth + 1)
                    for right in rights][:32]
        if isinstance(node, ast.Name):
            values = self.env.get(node.id, [])
            if not values:
                return [""]  # a parameter
            out = []
            for value in values[:8]:
                out.extend(self.rooted(value, depth + 1))
            return out or [""]
        if isinstance(node, ast.Attribute):
            return [""]  # `self.root`, `repo.root`
        if isinstance(node, ast.Call):
            if isinstance(node.func, ast.Attribute) and node.func.attr in self.IDENTITY:
                return self.rooted(node.func.value, depth + 1)
            return [""]  # `Path(args.root)`
        return []


def python_facts(file_abs: str) -> PyFacts | None:
    """What FILE_ABS imports, builds as paths, puts on sys.path, globs and runs, or None when it does not parse.
    Cached on the path and its text: tooling_steps.py's router asks again for every step whose closure holds the file
    (611 parses of a few hundred files, about half its 10 s), and a file edited in between is parsed afresh."""
    if _ACTIVE_RUN_FACTS is not None and file_abs in _ACTIVE_RUN_FACTS:
        return _ACTIVE_RUN_FACTS[file_abs]
    try:
        source = Path(file_abs).read_text(encoding="utf-8")
    except (OSError, UnicodeError):
        return None
    key = (file_abs, source)
    if key not in _PY_FACTS:
        _PY_FACTS[key] = _python_facts(file_abs, source)
    if _ACTIVE_RUN_FACTS is not None:
        _ACTIVE_RUN_FACTS[file_abs] = _PY_FACTS[key]
    return _PY_FACTS[key]


_PY_FACTS: dict[tuple[str, str], "PyFacts | None"] = {}
_ACTIVE_RUN_FACTS: dict[str, "PyFacts | None"] | None = None


_DOTTED_IDENT_RE = re.compile(r"[A-Za-z_][\w.]*")
_PATH_CALL_NAMES = {"os.path.join", "path.join", "os.path.dirname", "dirname"} | PathEval.IDENTITY_FUNCS
_PATH_ATTR_CALLS = PathEval.IDENTITY | {"joinpath", "with_name"}
_INTERESTING_CALL_NAMES = frozenset({
    "import_module", "__import__", "dirname",
}) | PathEval.PATH_CALLS | PathEval.IDENTITY_FUNCS | RUN_CALLS
_INTERESTING_CALL_ATTRS = frozenset({
    "import_module", "insert", "append", "extend", "glob", "rglob", "iglob",
    "join", "dirname", "joinpath", "with_name",
}) | PathEval.PATH_CALLS | PathEval.IDENTITY_FUNCS | PathEval.IDENTITY | RUN_CALLS
_AST_FIELDS_CACHE: dict[type, tuple[str, ...]] = {}
_SKIP_AST_TYPES = frozenset({
    int, str, type(None), bool, bytes, float, complex,
    ast.Load, ast.Store, ast.Del, ast.Name, ast.Constant,
    ast.Pass, ast.Break, ast.Continue, ast.Global, ast.Nonlocal, ast.alias,
    ast.Add, ast.Sub, ast.Mult, ast.Div, ast.Mod, ast.Pow, ast.LShift, ast.RShift,
    ast.BitOr, ast.BitXor, ast.BitAnd, ast.FloorDiv, ast.MatMult,
    ast.And, ast.Or, ast.Invert, ast.Not, ast.UAdd, ast.USub,
    ast.Eq, ast.NotEq, ast.Lt, ast.LtE, ast.Gt, ast.GtE, ast.Is, ast.IsNot, ast.In, ast.NotIn,
})


def _walk_ast(root: ast.AST) -> list[ast.AST]:
    """Iterative BFS walk over AST nodes (including ast.Name for RUN_CALLS arg scanning)."""
    queue: list[ast.AST] = [root]
    idx = 0
    while idx < len(queue):
        node = queue[idx]
        idx += 1
        for value in node.__dict__.values():
            vt = type(value)
            if vt is list:
                for item in value:
                    if isinstance(item, ast.AST):
                        queue.append(item)
            elif vt not in (int, str, type(None), bool, bytes, float, complex) and isinstance(value, ast.AST):
                queue.append(value)
    return queue


def _collect_imports_only(tree: ast.Module) -> list[tuple[str, int, tuple[str, ...]]]:
    """Fast statement-only BFS walk collecting Import/ImportFrom without traversing expressions."""
    imports: list[tuple[str, int, tuple[str, ...]]] = []
    queue: list[ast.AST] = list(tree.body)
    idx = 0
    while idx < len(queue):
        node = queue[idx]
        idx += 1
        t = type(node)
        if t is ast.Import:
            imports.extend((alias.name, 0, ()) for alias in node.names)
        elif t is ast.ImportFrom:
            imports.append((node.module or "", node.level, tuple(a.name for a in node.names)))
        else:
            d = node.__dict__
            for attr in ("body", "handlers", "orelse", "finalbody", "cases"):
                children = d.get(attr)
                if type(children) is list and children:
                    queue.extend(children)
    return imports


def _python_facts(file_abs: str, source: str) -> PyFacts | None:
    try:
        with warnings.catch_warnings():
            warnings.simplefilter("ignore")
            tree = ast.parse(source, file_abs)
    except (SyntaxError, ValueError):
        return None
    has_file = "__file__" in source
    has_dyn_import = "import_module" in source or "__import__" in source
    has_glob = "glob" in source
    if not has_file and not has_dyn_import and not has_glob:
        return PyFacts(_collect_imports_only(tree), [], [], [], [], [])

    has_sys_path = has_file and "sys.path" in source
    env: dict[str, list[ast.AST]] = {}
    name_loops: list[tuple[str, str]] = []
    interesting: list[ast.AST] = []
    skip = _SKIP_AST_TYPES
    fields_cache = _AST_FIELDS_CACHE
    call_names = _INTERESTING_CALL_NAMES
    call_attrs = _INTERESTING_CALL_ATTRS
    _Import = ast.Import
    _ImportFrom = ast.ImportFrom
    _Call = ast.Call
    _BinOp = ast.BinOp
    _Assign = ast.Assign
    _AnnAssign = ast.AnnAssign
    _NamedExpr = ast.NamedExpr
    _For = ast.For
    _comprehension = ast.comprehension
    _Name = ast.Name
    _Attribute = ast.Attribute
    _Constant = ast.Constant
    _Tuple = ast.Tuple
    _List = ast.List
    _Div = ast.Div
    _Add = ast.Add
    _AST = ast.AST

    _Expr = ast.Expr
    _Subscript = ast.Subscript
    _Set = ast.Set
    _Dict = ast.Dict
    _Compare = ast.Compare
    _Return = ast.Return
    _If = ast.If
    _JoinedStr = ast.JoinedStr
    _FormattedValue = ast.FormattedValue

    queue: list[ast.AST] = [tree]
    append = queue.append
    extend = queue.extend
    idx = 0
    while idx < len(queue):
        node = queue[idx]
        idx += 1
        t = type(node)
        if t in skip:
            continue
        if t is _Import or t is _ImportFrom:
            interesting.append(node)
            continue
        if t is _Attribute:
            val = node.value
            if type(val) not in skip:
                append(val)
            continue
        if t is _Expr:
            val = node.value
            if type(val) not in skip:
                append(val)
            continue
        if t is _Call:
            fn = node.func
            ft = type(fn)
            if (ft is _Name and fn.id in call_names) or (ft is _Attribute and fn.attr in call_attrs):
                interesting.append(node)
            if ft not in skip:
                append(fn)
            if node.args:
                extend(node.args)
            if node.keywords:
                for kw in node.keywords:
                    append(kw.value)
            continue
        if t is _Subscript:
            val = node.value
            if type(val) not in skip:
                append(val)
            sl = node.slice
            if type(sl) not in skip:
                append(sl)
            continue
        if t is _BinOp:
            left = node.left
            if has_file and type(left) is not _Constant:
                ot = type(node.op)
                if ot is _Div or ot is _Add:
                    interesting.append(node)
            if type(left) not in skip:
                append(left)
            right = node.right
            if type(right) not in skip:
                append(right)
            continue
        if t is _Assign:
            for target in node.targets:
                if type(target) is _Name:
                    env.setdefault(target.id, []).append(node.value)
            if has_sys_path and type(node.value) in (_List, _Tuple):
                interesting.append(node)
            if node.targets:
                extend(node.targets)
            if type(node.value) not in skip:
                append(node.value)
            continue
        if t is _List or t is _Tuple or t is _Set:
            if node.elts:
                extend(node.elts)
            continue
        if t is _Dict:
            for k in node.keys:
                if k is not None and type(k) not in skip:
                    append(k)
            if node.values:
                extend(node.values)
            continue
        if t is _Compare:
            if type(node.left) not in skip:
                append(node.left)
            if node.comparators:
                extend(node.comparators)
            continue
        if t is _Return:
            if node.value is not None and type(node.value) not in skip:
                append(node.value)
            continue
        if t is _If:
            if type(node.test) not in skip:
                append(node.test)
            if node.body:
                extend(node.body)
            if node.orelse:
                extend(node.orelse)
            continue
        if t is _JoinedStr:
            if node.values:
                extend(node.values)
            continue
        if t is _FormattedValue:
            if type(node.value) not in skip:
                append(node.value)
            if node.format_spec is not None and type(node.format_spec) not in skip:
                append(node.format_spec)
            continue
        if t is _AnnAssign or t is _NamedExpr:
            if type(node.target) is _Name and node.value:
                env.setdefault(node.target.id, []).append(node.value)
        elif t is _For or t is _comprehension:
            if type(node.target) is _Name:
                it = type(node.iter)
                if it is _Tuple or it is _List:
                    env.setdefault(node.target.id, []).extend(node.iter.elts)
                elif it is _Name:
                    name_loops.append((node.target.id, node.iter.id))
        fields = fields_cache.get(t)
        if fields is None:
            fields = t._fields
            fields_cache[t] = fields
        d = node.__dict__
        for fname in fields:
            value = d.get(fname)
            vt = type(value)
            if vt in skip:
                continue
            if vt is list:
                for item in value:
                    it = type(item)
                    if it not in skip and isinstance(item, _AST):
                        append(item)
            elif isinstance(value, _AST):
                append(value)

    for target_id, iter_id in name_loops:
        for value in env.get(iter_id, ()):
            vt = type(value)
            if vt is _Tuple or vt is _List:
                env.setdefault(target_id, []).extend(value.elts)

    evaluator = PathEval(file_abs, [], _env=env)
    imports, paths, sys_path, globs, runs, rooted_globs = [], [], [], [], [], []
    for node in interesting:
        t = type(node)
        if t is _Import:
            imports.extend((alias.name, 0, ()) for alias in node.names)
        elif t is _ImportFrom:
            imports.append((node.module or "", node.level, tuple(a.name for a in node.names)))
        elif t is _Call:
            name = PathEval.dotted(node.func)
            short = name.rsplit(".", 1)[-1]
            if has_dyn_import and name in ("importlib.import_module", "import_module", "__import__") and node.args:
                for kind, value in evaluator.eval(node.args[0]):
                    if kind == "s" and _DOTTED_IDENT_RE.fullmatch(value):
                        imports.append((value, 0, ()))
            if has_file and name in ("sys.path.insert", "sys.path.append") and node.args:
                for kind, value in evaluator.eval(node.args[-1]):
                    if kind == "p":
                        sys_path.append(value)
            if has_file and name == "sys.path.extend" and node.args and isinstance(node.args[0], (ast.List, ast.Tuple)):
                for element in node.args[0].elts:
                    sys_path.extend(v for k, v in evaluator.eval(element) if k == "p")
            if has_glob and isinstance(node.func, ast.Attribute) and node.func.attr in ("glob", "rglob") and node.args:
                listed = 0
                if has_file:
                    if name in ("glob.glob", "glob.iglob"):  # the module's glob: the pattern is the path
                        for kind, pattern in evaluator.eval(node.args[0]):
                            if kind == "p":
                                globs.append(pattern)
                                listed += 1
                    else:
                        for kind, base in evaluator.eval(node.func.value):
                            for ks, pattern in evaluator.eval(node.args[0]):
                                if kind == "p" and ks == "s":
                                    prefix = "**/" if node.func.attr == "rglob" else ""
                                    globs.append(os.path.join(base, prefix + pattern))
                                    listed += 1
                if not listed and name not in ("glob.glob", "glob.iglob"):
                    prefix = "**/" if node.func.attr == "rglob" else ""
                    for directory in evaluator.rooted(node.func.value):
                        for ks, pattern in evaluator.eval(node.args[0]):
                            if directory and ks == "s":
                                rooted_globs.append(f"{directory}/{prefix}{pattern}")
            if has_file:
                if (short in PathEval.PATH_CALLS or name in _PATH_CALL_NAMES
                        or (isinstance(node.func, ast.Attribute) and node.func.attr in _PATH_ATTR_CALLS)):
                    paths.extend(v for k, v in evaluator.eval(node) if k == "p")
                if short in RUN_CALLS:
                    for arg in [*node.args, *(k.value for k in node.keywords if k.arg in (None, "args", "location", "path"))]:
                        for inner in _walk_ast(arg):
                            runs.extend(v for k, v in evaluator.eval(inner) if k == "p")
        elif t is _BinOp:
            paths.extend(v for k, v in evaluator.eval(node) if k == "p")
        elif t is _Assign and any(PathEval.dotted(tgt) == "sys.path" or (
                isinstance(tgt, ast.Subscript) and PathEval.dotted(tgt.value) == "sys.path") for tgt in node.targets):
            if isinstance(node.value, (ast.List, ast.Tuple)):
                for element in node.value.elts:
                    sys_path.extend(v for k, v in evaluator.eval(element) if k == "p")
    return PyFacts(imports, sorted(set(paths)), sys_path, globs, sorted(set(runs)), sorted(set(rooted_globs)))


# --------------------------------------------------------------------------------------------- shell
# `<<EOF`, `<<-'EOF'`, `<< "EOF"`; not a here-string (`<<<`).
HEREDOC = re.compile(r"(?<!<)<<(?!<)-?\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\1")
HEREDOC_SHELL = re.compile(r"(?:^|[\s;&|(])(?:bash|sh|zsh|dash)(?:\s+-\w+)*\s*(?:-\s*)?<<")
QUOTED_LINES_MAX = 400
_Q_OUTSIDE_RE = re.compile(r"""['"\\#]""")
_Q_DOUBLE_RE = re.compile(r"""["\\]""")


def _quote_state(text: str, state: int = 0) -> int:
    """POSIX shlex quote/escape state after scanning TEXT from STATE.
    0=outside, 1=in single-quote, 2=in double-quote, 3=trailing backslash from 0, 4=trailing backslash from 2."""
    i, n = 0, len(text)
    while i < n:
        if state == 0:
            m = _Q_OUTSIDE_RE.search(text, i)
            if m is None:
                return 0
            c = m.group(0)
            i = m.end()
            if c == "#":
                nl = text.find("\n", i)
                if nl < 0:
                    return 0
                i = nl + 1
            elif c == "\\":
                if i >= n:
                    return 3
                i += 1
            elif c == "'":
                state = 1
            else:
                state = 2
        elif state == 1:
            end = text.find("'", i)
            if end < 0:
                return 1
            i = end + 1
            state = 0
        elif state == 2:
            m = _Q_DOUBLE_RE.search(text, i)
            if m is None:
                return 2
            c = m.group(0)
            i = m.end()
            if c == "\\":
                if i >= n:
                    return 4
                i += 1
            else:
                state = 0
        else:
            # Continuing after a trailing backslash at the end of a previous line (the joined '\n' is escaped).
            state = 0 if state == 3 else 2
            i += 1
    return state


@functools.lru_cache(maxsize=None)  # pure; the router lexes the same script lines once per step that reaches them
def _quotes_close(line: str) -> bool:
    return _quote_state(line, 0) == 0


def shell_lines(logical: str):
    """The script's command lines, comments dropped. A quoted string that goes on over several lines (`perl -e '`
    with a program after it, a long message) is one line, not a command per line of its text. A here-document's
    body is data, not commands: it is left out unless a shell reads it (`bash <<EOF`) or a line of it holds a command
    substitution (`$(` in an unquoted one), and then its lines are read as before."""
    lines = logical.split("\n")
    index = 0
    while index < len(lines):
        line = lines[index].strip()
        index += 1
        if not line or line.startswith("#"):
            continue
        state = _quote_state(line, 0)
        if state != 0:
            parts = [line]
            extra = 0
            while index + extra < len(lines) and extra < QUOTED_LINES_MAX:
                nxt = lines[index + extra]
                parts.append(nxt)
                extra += 1
                # Joining with "\n": a trailing backslash from the previous line escapes this "\n".
                next_state = 0 if state == 3 else (2 if state == 4 else state)
                state = _quote_state(nxt, next_state)
                if state == 0:
                    line, index = "\n".join(parts), index + extra
                    break
        yield line
        for match in HEREDOC.finditer(line):
            quoted, delimiter = bool(match.group(1)), match.group(2)
            if HEREDOC_SHELL.search(line[:match.end()]):
                continue
            while index < len(lines) and lines[index].strip() != delimiter:
                if not quoted and "$(" in lines[index]:
                    yield lines[index].strip()
                index += 1
            index += 1


# `$ROOT/scripts/x.sh`, `"${base}/tools/y.py"`: a variable then a literal path. It runs the tracked file at that path
# below the checkout (a script finds its siblings from the repository root or a copy of the tree).
ROOTED_RUN = re.compile(r"^\$\{?[A-Za-z_][A-Za-z0-9_]*\}?/([^$`*?\[\s]+)$")
# `# tooling-steps runs: scripts/measure/tests/*.test.sh ...` or `# tooling-steps runs: nothing tracked`: what every
# command this script runs from a variable (`bash "$t"`, `"$candidate" "$@"`) can be. The named tracked files are
# its inputs, walked as code; with `nothing tracked` those commands are tools from the system (timeout, a Python).
RUNS_DECLARED = re.compile(r"(?m)^\s*#\s*tooling-steps runs:\s*(.+?)\s*$")


_DECLARED_NOTE_RE = re.compile(r"\s*\(.*\)$")
_LINE_CONT_RE = re.compile(r"\\\n")
_SHLEX_SPECIAL_RE = re.compile(r"""['"\\#;&|()<>\x0b\x0c]""")
_SHLEX_WS_RE = re.compile(r"[ \t\r\n]+")
_SHLEX_WORD_RE = re.compile(r"""[^ \t\r\n#;&|()<>'"\\]+""")
_SHLEX_PUNCT_RE = re.compile(r"[;&|()<>]+")
_SHLEX_DQ_RE = re.compile(r"""[^"\\]+""")
_ARRAY_ASSIGN_RE = re.compile(r"[A-Za-z_][A-Za-z0-9_]*(?:\[[^]]*\])?\+?=")
_PUNCT_CHARS = frozenset(";&|()<>")
_REDIR_CHARS = frozenset("<>")
_REDIR_TOKEN_CHARS = frozenset("<>&|0123456789")


def _shlex_split_line(line: str) -> list[str]:
    """Exact equivalent of shlex.shlex(line, posix=True, punctuation_chars=';&|()<>')
    with whitespace_split=True and commenters='#', scanning runs with compiled regexes."""
    n = len(line)
    i = 0
    tokens: list[str] = []
    ws_match = _SHLEX_WS_RE.match
    word_match = _SHLEX_WORD_RE.match
    punct_match = _SHLEX_PUNCT_RE.match
    dq_match = _SHLEX_DQ_RE.match
    punct_set = _PUNCT_CHARS
    while i < n:
        m = ws_match(line, i)
        if m is not None:
            i = m.end()
            if i >= n:
                break
        ch = line[i]
        if ch == "#":
            nl = line.find("\n", i + 1)
            if nl < 0:
                break
            i = nl + 1
            continue
        if ch in punct_set:
            m = punct_match(line, i)
            tokens.append(m.group(0))
            i = m.end()
            continue
        parts: list[str] = []
        quoted = False
        while i < n:
            m = word_match(line, i)
            if m is not None:
                parts.append(m.group(0))
                i = m.end()
                if i >= n:
                    break
            ch = line[i]
            if ch in " \t\r\n":
                i += 1
                break
            if ch == "#":
                nl = line.find("\n", i + 1)
                i = n if nl < 0 else nl + 1
                break
            if ch in punct_set:
                break
            if ch == "\\":
                i += 1
                if i >= n:
                    raise ValueError("No escaped character")
                parts.append(line[i])
                i += 1
            elif ch == "'":
                quoted = True
                end = line.find("'", i + 1)
                if end < 0:
                    raise ValueError("No closing quotation")
                if end > i + 1:
                    parts.append(line[i + 1 : end])
                i = end + 1
            elif ch == '"':
                quoted = True
                i += 1
                while True:
                    if i >= n:
                        raise ValueError("No closing quotation")
                    m = dq_match(line, i)
                    if m is not None:
                        parts.append(m.group(0))
                        i = m.end()
                        if i >= n:
                            raise ValueError("No closing quotation")
                    c = line[i]
                    if c == '"':
                        i += 1
                        break
                    i += 1
                    if i >= n:
                        raise ValueError("No escaped character")
                    nxt = line[i]
                    if nxt == '"' or nxt == "\\":
                        parts.append(nxt)
                    else:
                        parts.append("\\" + nxt)
                    i += 1
            else:
                parts.append(ch)
                i += 1
        if parts or quoted:
            tokens.append("".join(parts) if len(parts) > 1 else (parts[0] if parts else ""))
    return tokens


def declared_runs(repo: "Repo", text: str) -> list[str] | None:
    """The tracked files a script declares its variable commands run (`# tooling-steps runs:`), or None."""
    if "tooling-steps runs:" not in text:
        return None
    found = RUNS_DECLARED.findall(text)
    if not found:
        return None
    out: list[str] = []
    for value in found:
        value = _DECLARED_NOTE_RE.sub("", value)  # a closing note in parentheses says why
        if value == "nothing tracked":
            continue
        for pattern in value.split():
            out.extend(repo.glob(pattern) if any(c in pattern for c in "*?[") else
                       [pattern] if repo.is_file(pattern) else [])
    return sorted(set(out))


def rooted_run(repo: "Repo", target: str) -> str | None:
    """The tracked file `$VAR/literal/path` runs, or None."""
    match = ROOTED_RUN.match(target)
    return match.group(1) if match and repo.is_file(match.group(1)) else None


def shell_words(text: str, script_dir: str | None, env: dict[str, str], unknown: list[str]):
    """Each command's words once the forms this resolves are substituted; a word left with `$` is dropped. Cached on
    its arguments (the words depend on nothing else): the router lexes a script once per step whose closure holds it."""
    key = (text, script_dir, tuple(sorted(env.items())))
    if key not in _SHELL_WORDS:
        _SHELL_WORDS[key] = tuple(_shell_words(text, script_dir, env))
    for command in _SHELL_WORDS[key]:
        yield list(command)


_SHELL_WORDS: dict[tuple, tuple[list[str], ...]] = {}


def _shell_words(text: str, script_dir: str | None, env: dict[str, str]):
    variables = dict(env)
    logical = _LINE_CONT_RE.sub(" ", text) if "\\\n" in text else text
    toplevel_val = env.get("GITHUB_WORKSPACE", "$__TOPLEVEL")

    def substitute(match):
        name, default, bare = match.group(1), match.group(2), match.group(3)
        key = name or bare
        if key in variables:
            return variables[key]
        if default is not None and "$" not in default:
            return default
        return match.group(0)

    for line in shell_lines(logical):
        if "$" in line:
            if script_dir:
                line = SCRIPT_DIR_EXPR.sub(lambda _: script_dir, line)
            if "rev-parse" in line:
                line = TOPLEVEL.sub(lambda _: toplevel_val, line)
            for _ in range(3):
                if "$" not in line:
                    break
                prev = line
                line = VAR.sub(substitute, line)
                if "$(" in line:
                    line = CD_PWD.sub(lambda m: m.group(1), line)
                if line == prev:
                    break
        assignment = ASSIGN.match(line) if "=" in line else None
        if assignment and " " not in assignment.group(2).strip().strip("\"'"):
            try:
                value = shlex.split(assignment.group(2), comments=True)
            except ValueError:
                value = []
            if len(value) == 1 and "$" not in value[0] and "`" not in value[0]:
                variables[assignment.group(1)] = value[0]
            else:
                variables.pop(assignment.group(1), None)
            continue
        if line.isascii() and not _SHLEX_SPECIAL_RE.search(line):
            words = line.split()
            if words:
                yield words
            continue
        try:
            words = _shlex_split_line(line)
        except ValueError:
            continue
        command: list[str] = []
        closer = None  # inside `[[ ... ]]` or an array value `x=( ... )`: `&&`, `||` and parentheses split nothing
        for word in words + [";"]:
            if closer:
                if word == closer:
                    closer = None
                command.append(word)
                continue
            if word == "[[":
                closer = "]]"
                command.append(word)
            elif word == "(" and command and _ARRAY_ASSIGN_RE.fullmatch(command[-1]):
                closer = ")"
                command.append(word)
            elif word and _PUNCT_CHARS.issuperset(word) and _REDIR_CHARS.isdisjoint(word):
                if command:
                    yield command
                command = []
            else:
                command.append(word)


def without_redirections(words: list[str]) -> list[str]:
    """The command's words with each redirection (`<`, `>`, `2>&1`, `>>`) and its operand taken out."""
    has_redir = False
    for word in words:
        if "<" in word or ">" in word:
            has_redir = True
            break
    if not has_redir:
        return words
    out, skip = [], False
    for word in words:
        if skip:
            skip = False
            continue
        if word and not _REDIR_CHARS.isdisjoint(word) and _REDIR_TOKEN_CHARS.issuperset(word):
            skip = not word.endswith(("&", "&1", "&2"))
            continue
        out.append(word)
    return out


def run_targets(words: list[str]) -> list[str]:
    """The words a command runs: its first word, an interpreter's script, or a `for X in ...` list."""
    words = without_redirections(words)
    while words and (words[0] in PREFIXES or (ASSIGN.match(words[0]) and "=" in words[0])):
        words = words[1:]
    if not words:
        return []
    if words[0] in ("[[", "[", "test"):  # a condition runs nothing
        return []
    if words[0] == "for" and "in" in words:
        items = words[words.index("in") + 1:]
        return items[:items.index("do")] if "do" in items else items
    if "\n" in words[0]:  # a quoted string over several lines is text, not a path
        return []
    if INTERPRETERS.match(words[0].rsplit("/", 1)[-1]):
        index = 1
        while index < len(words) and words[index].startswith("-"):
            if words[index] in ("-m", "-c", "-e", "-E", "-s"):  # a module, a program in the argument or on stdin
                return []
            index += 2 if words[index] in ("-o", "-O", "-W", "-X") else 1
        return words[index:index + 1]
    return words[:1]


# --------------------------------------------------------------------------------------------- the walk
class Data(str):
    """An input read as data (a directory listing's files): its own imports and paths are not followed."""


@dataclass
class Finding:
    workflow: str
    event: str
    input: str
    chain: tuple[str, ...]  # test -> ... -> input


_GO_LIST_RE = re.compile(r"(?m)^\s*([A-Za-z_]\w*)=\$\(\s*go\s+list\s+([^|)]*)")
_EXT_ALPHA_RE = re.compile(r"\.[A-Za-z]+$")
_UNITTEST_MOD_RE = re.compile(r"[A-Za-z_]\w*(\.[A-Za-z_]\w*)*")
_PYTEST_FILE_RE = re.compile(r"(test_.*|.*_test)\.py$")
_SHEBANG_SH_RE = re.compile(rb"\b(ba|z)?sh\b")
_SH_EXT_RE = re.compile(r"\.(sh|py|bash)$")
_GO_IMPORT_BLOCK_RE = re.compile(r"(?ms)^import\s*\((.*?)\)")
_GO_IMPORT_LINE_RE = re.compile(r'(?m)^import\s+(?:[\w.]+\s+)?("[^"]+")')
_GO_QUOTED_RE = re.compile(r'"([^"\s]+)"')
_GO_OPEN_RE = re.compile(r"\bos\.(?:ReadFile|Open)\(")
_GO_CONST_RE = re.compile(r'(?m)^\s*(?:const\s+)?([A-Za-z_]\w*)\s*=\s*"([^"\\]*)"\s*$')
_GO_MOD_RE = re.compile(r"(?m)^module\s+(\S+)")
_GO_STR_LIT_RE = re.compile(r'"[^"\\]*"')


class Walker:
    def __init__(self, repo: Repo):
        self.repo = repo
        self.py_cache: dict[str, PyFacts | None] = {}
        self.unknown: dict[str, set[str]] = {}
        self.closures: dict[tuple[str, str], dict[str, tuple[str, ...]]] = {}
        self.results: dict[tuple, tuple[list[str], tuple[str, ...], tuple[tuple[str, str], ...]]] = {}
        self.shebang_cache: dict[str, str] = {}
        self.go_const_cache: dict[str, dict[str, str]] = {}
        self.go_module_cache: dict[str, tuple[str, str | None]] = {}

    def note_unknown(self, where: str, what: str, sink: dict | None = None):
        sink = self.unknown if sink is None else sink
        sink.setdefault(where, set()).add(what)

    # ---- entries from run text
    def entries(self, run: str, cwd: str, env: dict[str, str]) -> list[str]:
        """The test files (repo paths) a step's run text names."""
        repo = self.repo
        found: list[str] = []
        env = {"GITHUB_WORKSPACE": str(repo.root), **env}
        # `pkgs=$(go list ./... | ...)` then `go test $pkgs`: the variable stands for go list's own patterns (a
        # filter after the pipe only drops packages, so this reads at most a few more tests than run).
        if "go" in run and "list" in run:
            for name, patterns in _GO_LIST_RE.findall(run):
                words = [w for w in patterns.split() if not w.startswith("-")]
                if words and all("$" not in w for w in words):
                    env[name] = " ".join(words)
        for words in shell_words(run, None, env, []):
            if words[0] == "cd" and len(words) == 2 and "$" not in words[1] and not words[1].startswith("-"):
                target = os.path.normpath(os.path.join(cwd, words[1]))
                if repo.is_dir(repo.rel(target)):
                    cwd = target  # the step's later commands run from here
                continue
            if len(words) > 1 and words[0] == "go" and words[1] == "test":
                words = [part for w in words for part in w.split(" ")]  # an expanded package list
            found.extend(self.command_entries(words, cwd))
        return [p for p in dict.fromkeys(found) if is_test(p)]

    def word_paths(self, word: str, cwd: str) -> list[str]:
        """Tracked files a word names (a path, or a glob) relative to cwd (absolute)."""
        if "$" in word or "`" in word or not word or word.startswith("-"):
            return []
        if "=" in word and not word.startswith(("./", "/")):
            word = word.split("=", 1)[1]
            if not word:
                return []
        has_glob = "*" in word or "?" in word or "[" in word
        if not has_glob and "/" not in word and word not in (".", ".."):
            repo = self.repo
            if cwd == repo._root_str:
                return [word] if repo.is_file(word) else []
            cwd_rel = repo.rel(cwd)
            if cwd_rel is None:
                return []
            rel = f"{cwd_rel}/{word}" if cwd_rel else word
            return [rel] if repo.is_file(rel) else []
        absolute = os.path.normpath(os.path.join(cwd, word))
        rel = self.repo.rel(absolute)
        if rel is None:
            return []
        if has_glob:
            # Only a file glob under a literal directory (`tests/test_*.py`); a `[[ x == */* ]]` or `case` pattern
            # and a bare `*` are not run lists.
            directory, _, name = rel.rpartition("/")
            if not directory or any(c in directory for c in "*?[$'\"") or not _EXT_ALPHA_RE.search(name):
                return []
            return self.repo.glob(rel)
        return [rel] if self.repo.is_file(rel) else []

    def command_entries(self, words: list[str], cwd: str) -> list[str]:
        repo = self.repo
        out: list[str] = []
        for word in run_targets(words):
            out.extend(self.word_paths(word, cwd))
        # python -m unittest discover [-s DIR] [-p PATTERN] [-t TOP]
        if "unittest" in words and "discover" in words:
            start, pattern = ".", "test*.py"
            rest = words[words.index("discover") + 1:]
            positional = [w for w in rest if not w.startswith("-")]
            for j, w in enumerate(rest):
                if w in ("-s", "--start-directory") and j + 1 < len(rest):
                    start = rest[j + 1]
                if w in ("-p", "--pattern") and j + 1 < len(rest):
                    pattern = rest[j + 1]
            if not any(w in ("-s", "--start-directory") for w in rest) and positional:
                start = positional[0]
                if len(positional) > 1:
                    pattern = positional[1]
            base = repo.rel(os.path.join(cwd, start))
            if base is not None and "$" not in start:
                ordered = repo.sorted()
                if base == "":
                    for path in ordered:
                        if fnmatch.fnmatchcase(path.rsplit("/", 1)[-1], pattern):
                            out.append(path)
                else:
                    prefix = base + "/"
                    for path in ordered[bisect_left(ordered, prefix):]:
                        if not path.startswith(prefix):
                            break
                        if fnmatch.fnmatchcase(path.rsplit("/", 1)[-1], pattern):
                            out.append(path)
        # python -m unittest a.b.c / pytest DIR
        has_dash_m = "-m" in words
        if has_dash_m:
            m_idx = words.index("-m")
            module = words[m_idx + 1] if m_idx + 1 < len(words) else ""
            if module == "unittest":
                for w in words[m_idx + 2:]:
                    if w != "discover" and _UNITTEST_MOD_RE.fullmatch(w):
                        rel = repo.rel(os.path.join(cwd, w.replace(".", "/") + ".py"))
                        while rel and not repo.is_file(rel) and "/" in rel:
                            rel = rel.rsplit("/", 1)[0] + ".py"
                        if repo.is_file(rel):
                            out.append(rel)
        if any(w == "pytest" or w.endswith("/pytest") for w in words) or (has_dash_m and "pytest" in words):
            ordered = None
            for w in words:
                rel = repo.rel(os.path.join(cwd, w)) if "$" not in w and not w.startswith("-") else None
                if rel and repo.is_dir(rel):
                    if ordered is None:
                        ordered = repo.sorted()
                    prefix = rel + "/"
                    for path in ordered[bisect_left(ordered, prefix):]:
                        if not path.startswith(prefix):
                            break
                        if _PYTEST_FILE_RE.match(path.rsplit("/", 1)[-1]):
                            out.append(path)
        # go test PKG... (./... recurses)
        if len(words) >= 2 and words[1] == "test" and (words[0] == "go" or words[0].endswith("/go")):
            repo._ensure_go_index()
            go_by_dir = repo._go_by_dir or {}
            for w in words[2:] or ["."]:
                if w.startswith("-") or "$" in w:
                    continue
                recursive = w.endswith("/...")
                base = repo.rel(os.path.join(cwd, w[:-4] if recursive else w))
                if base is None or not (w.startswith(".") or w.startswith("/")):
                    continue
                if not recursive:
                    for path in go_by_dir.get(base, ()):
                        if path.endswith("_test.go"):
                            out.append(path)
                else:
                    prefix = base + "/" if base else ""
                    for directory, paths in go_by_dir.items():
                        if base == "" or directory == base or directory.startswith(prefix):
                            for path in paths:
                                if path.endswith("_test.go"):
                                    out.append(path)
        return out

    # ---- inputs of one file, one step
    def closure(self, test: str, cwd: str) -> dict[str, tuple[str, ...]]:
        """{input repo path: chain from the test} for one test run from cwd (absolute)."""
        key = (test, cwd)
        if key in self.closures:
            return self.closures[key]
        chains: dict[str, tuple[str, ...]] = {test: (test,)}
        code = {test}  # files run or imported, whose own inputs count; a globbed file is read as data only
        sys_path: list[str] = []  # one process: a directory any visited file adds serves every later import
        expanded: set[str] = set()
        while True:
            before = (len(chains), len(code), len(sys_path))
            for path in [p for p in chains if p in code]:
                if path in expanded:
                    continue
                expanded.add(path)
                for found in self.inputs_of(path, cwd, sys_path, None):
                    if found not in chains:
                        chains[found] = chains[path] + (str(found),)
                    if not isinstance(found, Data):
                        code.add(str(found))
            if len(sys_path) != before[2]:
                expanded.clear()
            if (len(chains), len(code), len(sys_path)) == before:
                break
        for path in code:  # unknowns only once the search path is complete
            self.inputs_of(path, cwd, sys_path, self.unknown)
        self.closures[key] = chains
        return chains

    def _file_kind(self, rel: str) -> str:
        if rel.endswith(".py"):
            return "py"
        if rel.endswith((".sh", ".bash")):
            return "sh"
        if rel.endswith(".go"):
            return "go"
        sb = self.shebang(rel)
        if sb == "python":
            return "py"
        if sb == "shell":
            return "sh"
        return ""

    def inputs_of(self, rel: str, cwd: str, sys_path: list[str], unknown: dict | None) -> list[str]:
        """The files `rel` reads; with `unknown`, also records there what it could not resolve."""
        kind = self._file_kind(rel)
        if not kind:
            return []
        if kind == "py":
            key: tuple = ("py", rel, cwd, tuple(sys_path))
        elif kind == "sh":
            key = ("sh", rel, cwd)
        else:
            key = ("go", rel)
        cached = self.results.get(key)
        if cached is not None:
            out, added, unk = cached
            if added:
                sys_path.extend(d for d in added if d not in sys_path)  # what the file adds, whoever walked it first
            if unknown is not None and unk:
                for where, what in unk:
                    self.note_unknown(where, what, unknown)
            return out
        sink: dict[str, set[str]] = {}
        before = len(sys_path)
        if kind == "py":
            out = self.python_inputs(rel, cwd, sys_path, sink)
        elif kind == "sh":
            out = self.shell_inputs(rel, cwd, sink)
        else:
            out = self.go_inputs(rel)
        unk_tuple = tuple((w, what) for w, items in sink.items() for what in items)
        self.results[key] = (out, tuple(sys_path[before:]), unk_tuple)
        if unknown is not None and unk_tuple:
            for where, what in unk_tuple:
                self.note_unknown(where, what, unknown)
        return out

    def _inputs_of(self, rel: str, cwd: str, sys_path: list[str], sink: dict) -> list[str]:
        kind = self._file_kind(rel)
        if kind == "py":
            return self.python_inputs(rel, cwd, sys_path, sink)
        if kind == "sh":
            return self.shell_inputs(rel, cwd, sink)
        if kind == "go":
            return self.go_inputs(rel)
        return []

    def shebang(self, rel: str) -> str:
        cached = self.shebang_cache.get(rel)
        if cached is not None:
            return cached
        try:
            with open(self.repo.abs(rel), "rb") as handle:
                first = handle.readline(200)
        except OSError:
            self.shebang_cache[rel] = ""
            return ""
        if not first.startswith(b"#!"):
            res = ""
        elif b"python" in first:
            res = "python"
        elif _SHEBANG_SH_RE.search(first):
            res = "shell"
        else:
            res = ""
        self.shebang_cache[rel] = res
        return res

    def python_inputs(self, rel: str, cwd: str, sys_path: list[str], sink: dict) -> list[str]:
        repo = self.repo
        absolute = repo.abs(rel)
        if absolute not in self.py_cache:
            self.py_cache[absolute] = python_facts(absolute)
        facts = self.py_cache[absolute]
        if facts is None:
            return []
        for directory in facts.sys_path:
            directory = os.path.normpath(directory)
            if directory not in sys_path:
                sys_path.append(directory)
        out = []
        runs = set(facts.runs)
        for path in facts.paths:
            prel = repo.rel(path)
            if repo.is_file(prel):
                out.append(prel if path in runs else Data(prel))
        for pattern in facts.globs:  # a listing reads whatever is there: listed, not checked
            prel = repo.rel(pattern)
            if prel is not None:
                self.note_unknown(rel, f"lists {prel}", sink)
        for pattern in facts.rooted_globs:  # a listing under `--root` (the repository when CI runs it)
            directory = pattern.split("/**/")[0] if "/**/" in pattern else pattern.rsplit("/", 1)[0]
            if repo.is_dir(directory):
                self.note_unknown(rel, f"lists {pattern}", sink)
        here = os.path.dirname(absolute)
        search = [here] + sys_path + [cwd]
        for module, level, names in facts.imports:
            if level:
                base = here
                for _ in range(level - 1):
                    base = os.path.dirname(base)
                found = self.resolve_module(module, names, [base], relative=True)
                if found is None:
                    self.note_unknown(rel, "." * level + module, sink)
                out.extend(found or [])
                continue
            top = module.split(".")[0]
            if top in STDLIB:
                continue
            found = self.resolve_module(module, names, search)
            if found is None:
                self.note_unknown(rel, module, sink)
            out.extend(found or [])
        return out

    def resolve_module(self, module: str, names: tuple[str, ...], search: list[str],
                       relative: bool = False) -> list[str] | None:
        """The tracked files `import module` (and `from module import names`) loads, or None if nothing matches."""
        repo = self.repo
        parts = module.split(".") if module else []
        for directory in search:
            base = repo.rel(directory)
            if base is None or not repo.is_dir(base) or (not parts and not relative):
                continue
            files: list[str] = []
            current: str | None = base
            ok = True
            for index, part in enumerate(parts):
                stem = f"{current}/{part}" if current else part
                if repo.is_file(stem + ".py"):
                    files.append(stem + ".py")
                    ok, current = index == len(parts) - 1, None
                    break
                if repo.is_file(stem + "/__init__.py"):
                    files.append(stem + "/__init__.py")
                elif stem not in repo.py_dirs:  # a namespace package holds Python somewhere
                    ok = False
                    break
                current = stem
            if not ok:
                continue
            if current is not None:
                for name in names:
                    stem = f"{current}/{name}" if current else name
                    if repo.is_file(stem + ".py"):
                        files.append(stem + ".py")
                    elif repo.is_file(stem + "/__init__.py"):
                        files.append(stem + "/__init__.py")
            return files
        return None

    def shell_inputs(self, rel: str, cwd: str, sink: dict) -> list[str]:
        repo = self.repo
        try:
            text = Path(repo.abs(rel)).read_text(encoding="utf-8")
        except (OSError, UnicodeError):
            return []
        script_dir = os.path.dirname(repo.abs(rel))
        declared = declared_runs(repo, text)
        out: list[str] = list(declared or [])
        env = {"GITHUB_WORKSPACE": str(repo.root)}
        for words in shell_words(text, script_dir, env, []):
            while words and (words[0] in PREFIXES or (ASSIGN.match(words[0]) and "=" in words[0])):
                words = words[1:]
            if not words:
                continue
            if words[0] == "cd" and len(words) == 2 and "$" not in words[1] and not words[1].startswith("-"):
                target = os.path.normpath(os.path.join(cwd, words[1]))
                if repo.is_dir(repo.rel(target)):
                    cwd = target  # later relative paths in this script resolve from here
                continue
            if words[0] in ("source", ".") and len(words) > 1:
                target = words[1]
                found = [] if ("$" in target or "`" in target) else self.word_paths(target, cwd)
                if not found:
                    self.note_unknown(rel, f"source {target}", sink)
                out.extend(found)
                continue
            for run in run_targets(words):
                if "$" in run and (rooted := rooted_run(repo, run)):
                    out.append(rooted)
                elif "$" in run and declared is None and _SH_EXT_RE.search(run):
                    self.note_unknown(rel, f"runs {run}", sink)
                elif not any(c in run for c in "*?["):  # a script's glob is a listing, not a run list
                    out.extend(self.word_paths(run, cwd))
            for index, word in enumerate(words[:-1]):
                if word in ("<", "0<"):
                    out.extend(Data(p) for p in self.word_paths(words[index + 1], cwd))
        return out

    def go_inputs(self, rel: str) -> list[str]:
        """A Go file's package siblings and the packages it imports from its own module."""
        repo = self.repo
        directory = rel.rsplit("/", 1)[0] if "/" in rel else ""
        out = repo.go_files_in(directory)
        out.extend(Data(p) for p in self.go_reads(rel, directory))
        module_dir, module = self.go_module(directory)
        if module is None:
            return out
        out.append(f"{module_dir}/go.mod" if module_dir else "go.mod")
        try:
            text = Path(repo.abs(rel)).read_text(encoding="utf-8")
        except (OSError, UnicodeError):
            return out
        blocks = _GO_IMPORT_BLOCK_RE.findall(text) + _GO_IMPORT_LINE_RE.findall(text)
        for path in _GO_QUOTED_RE.findall("\n".join(blocks)):
            if path == module or path.startswith(module + "/"):
                sub = path[len(module):].lstrip("/")
                package = "/".join(x for x in (module_dir, sub) if x)
                out.extend(repo.go_files_in(package))
        return out

    def go_reads(self, rel: str, directory: str) -> list[str]:
        """Tracked files a Go file opens (os.ReadFile / os.Open) by a path built only from string literals, its
        package's string constants and filepath.Join, relative to the package directory (go test's working
        directory). Any other argument is not followed."""
        try:
            text = Path(self.repo.abs(rel)).read_text(encoding="utf-8")
        except (OSError, UnicodeError):
            return []
        if "os.ReadFile(" not in text and "os.Open(" not in text:
            return []
        consts = self.go_consts(directory)
        out = []
        for match in _GO_OPEN_RE.finditer(text):
            argument = balanced(text, match.end())
            value = go_eval(argument, consts) if argument is not None else None
            if value is None:
                continue
            target = self.repo.rel(os.path.join(self.repo.abs(directory), value))
            if self.repo.is_file(target):
                out.append(target)
        return out

    def go_consts(self, directory: str) -> dict[str, str]:
        if directory not in self.go_const_cache:
            consts: dict[str, str] = {}
            for path in self.repo.go_files_in(directory, include_tests=True):
                try:
                    text = Path(self.repo.abs(path)).read_text(encoding="utf-8")
                except (OSError, UnicodeError):
                    continue
                for name, value in _GO_CONST_RE.findall(text):
                    consts.setdefault(name, value)
            self.go_const_cache[directory] = consts
        return self.go_const_cache[directory]

    def go_module(self, directory: str) -> tuple[str, str | None]:
        cached = self.go_module_cache.get(directory)
        if cached is not None:
            return cached
        current = directory
        while True:
            mod = f"{current}/go.mod" if current else "go.mod"
            if self.repo.is_file(mod):
                match = _GO_MOD_RE.search(Path(self.repo.abs(mod)).read_text(encoding="utf-8"))
                res = (current, match.group(1) if match else None)
                self.go_module_cache[directory] = res
                return res
            if not current:
                self.go_module_cache[directory] = ("", None)
                return "", None
            current = current.rsplit("/", 1)[0] if "/" in current else ""


def balanced(text: str, start: int) -> str | None:
    """The text from `start` up to the `)` that closes the call opened just before it."""
    depth = 1
    for index in range(start, min(len(text), start + 400)):
        if text[index] == "(":
            depth += 1
        elif text[index] == ")":
            depth -= 1
            if depth == 0:
                return text[start:index]
    return None


def split_top(text: str, separator: str) -> list[str]:
    parts, depth, current, quoted = [], 0, "", False
    for char in text:
        if char == '"':
            quoted = not quoted
        elif not quoted and char == "(":
            depth += 1
        elif not quoted and char == ")":
            depth -= 1
        if char == separator and depth == 0 and not quoted:
            parts.append(current)
            current = ""
        else:
            current += char
    return parts + [current]


def go_eval(expression: str, consts: dict[str, str]) -> str | None:
    """A Go string expression of literals, package constants, `+` and filepath.Join; None for anything else."""
    pieces = []
    for part in split_top(expression.strip(), "+"):
        part = part.strip()
        if _GO_STR_LIT_RE.fullmatch(part):
            pieces.append(part[1:-1])
        elif part in consts:
            pieces.append(consts[part])
        elif part.startswith(("filepath.Join(", "path.Join(")) and part.endswith(")"):
            args = [go_eval(a, consts) for a in split_top(part[part.index("(") + 1:-1], ",")]
            if any(a is None for a in args):
                return None
            pieces.append(os.path.join(*args) if args else "")
        else:
            return None
    return "".join(pieces)


# --------------------------------------------------------------------------------------------- workflows
_YAML_CACHE: dict[str, tuple[int, int, int, int, object]] = {}
_YAML_CACHE_MAX = 512


def load_yaml(path: Path):
    import yaml  # noqa: PLC0415 - the one dependency; CI installs PyYAML

    key = str(path)
    try:
        st = os.stat(key)
    except OSError:
        st = None
    if st is not None:
        cached = _YAML_CACHE.get(key)
        if (
            cached is not None
            and cached[0] == st.st_dev
            and cached[1] == st.st_ino
            and cached[2] == st.st_mtime_ns
            and cached[3] == st.st_size
        ):
            return cached[4]
    loader = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
    doc = yaml.load(path.read_text(encoding="utf-8"), Loader=loader)
    if st is not None:
        if len(_YAML_CACHE) >= _YAML_CACHE_MAX:
            _YAML_CACHE.clear()
        _YAML_CACHE[key] = (st.st_dev, st.st_ino, st.st_mtime_ns, st.st_size, doc)
    return doc


def mapping(value) -> dict:
    return value if isinstance(value, dict) else {}


def steps_for(repo: Repo, document, event: str, seen: set[str] | None = None, unknown=None):
    """(run text, working directory (repo path), env) for each step `event` can run, reusable workflows and local
    composite actions included. A nested file that cannot be read is noted in `unknown`, not followed."""
    seen = seen if seen is not None else set()
    document = mapping(document)
    defaults = mapping(mapping(document.get("defaults")).get("run"))
    top_env = literal_env(document.get("env"))
    for job in mapping(document.get("jobs")).values():
        if not isinstance(job, dict) or not may_run_for(job.get("if"), event):
            continue
        job_dir = (mapping(mapping(job.get("defaults")).get("run")).get("working-directory")
                   or defaults.get("working-directory") or "")
        job_env = {**top_env, **literal_env(job.get("env"))}
        uses = str(job.get("uses") or "")
        if uses.startswith("./.github/workflows/") and uses not in seen:
            seen.add(uses)
            nested = load_quietly(repo.root / uses[2:], unknown)
            if nested is not None:
                yield from steps_for(repo, nested, event, seen, unknown)
        steps = job.get("steps")
        for step in steps if isinstance(steps, list) else []:
            if not isinstance(step, dict) or not may_run_for(step.get("if"), event):
                continue
            step_dir = str(step.get("working-directory") or job_dir)
            env = {**job_env, **literal_env(step.get("env"))}
            if "run" in step:
                yield str(step["run"]), step_dir, env
            action = str(step.get("uses") or "")
            if action.startswith("./") and action not in seen:
                seen.add(action)
                for name in ("action.yml", "action.yaml"):
                    target = repo.root / action[2:] / name
                    if target.is_file():
                        inner_steps = mapping(mapping(load_quietly(target, unknown)).get("runs")).get("steps")
                        for inner in inner_steps if isinstance(inner_steps, list) else []:
                            if isinstance(inner, dict) and "run" in inner:
                                yield (str(inner["run"]), str(inner.get("working-directory") or step_dir),
                                       {**env, **literal_env(inner.get("env"))})
                        break


def load_quietly(path: Path, unknown):
    """The parsed YAML file, or None (noted in `unknown`) when it is missing or does not parse."""
    try:
        return load_yaml(path) if path.is_file() else None
    except Exception as error:  # noqa: BLE001 - a broken nested file is listed, not fatal
        if unknown is not None:
            unknown(str(path), f"unreadable: {error}")
        return None


def literal_env(env) -> dict[str, str]:
    if not isinstance(env, dict):
        return {}
    return {str(k): str(v) for k, v in env.items() if isinstance(v, (str, int)) and "${{" not in str(v)}


def _available_cpus() -> int:
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").split()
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


def _py_facts_worker(batch: list[str]) -> list[tuple[str, PyFacts | None]]:
    out: list[tuple[str, PyFacts | None]] = []
    for file_abs in batch:
        try:
            source = Path(file_abs).read_text(encoding="utf-8")
        except (OSError, UnicodeError):
            out.append((file_abs, None))
            continue
        out.append((file_abs, _python_facts(file_abs, source)))
    return out


def _prewarm_py_facts(repo: Repo, walker: Walker, entry_pairs: list[tuple[str, str]],
                      active_cache: dict[str, PyFacts | None]) -> None:
    if (
        os.environ.get("CMUX_WPCI_SERIAL") == "1"
        or sys.platform == "win32"
        or threading.active_count() != 1
        or multiprocessing.current_process().daemon
        or getattr(sys.modules.get(__name__), "_py_facts_worker", None) is not _py_facts_worker
    ):
        return
    workers = min(8, _available_cpus())
    if workers < 2:
        return

    def collect_wave(rels: set[str]) -> list[str]:
        todo: list[str] = []
        for rel in sorted(rels):
            if rel.endswith(".py"):
                abs_path = repo.abs(rel)
                if abs_path not in active_cache:
                    todo.append(abs_path)
        return todo

    wave1_rels = {test for test, _ in entry_pairs if test.endswith(".py")}
    # Include scripts/ci/*.py, scripts/cmux-next/*.py, and helper tests/*.py in wave 1 when workflows test
    # Python files under tests/ or scripts/, since guard suites transitively import/run them and parsing
    # them in one parallel map avoids ~180 serial ast.parse calls during closure expansion.
    if any(r.startswith(("tests/", "scripts/")) for r in wave1_rels):
        for rel in repo.sorted():
            if rel.endswith(".py") and (
                rel.startswith(("scripts/ci/", "scripts/cmux-next/"))
                or (rel.startswith("tests/") and "/" not in rel[6:] and not rel.startswith("tests/test_"))
            ):
                wave1_rels.add(rel)
    wave1 = collect_wave(wave1_rels)
    if len(wave1) < 32:
        return

    def expand_imports(source_rels: set[str]) -> set[str]:
        next_rels: set[str] = set()
        for rel in source_rels:
            facts = active_cache.get(repo.abs(rel))
            if facts is None:
                continue
            here = os.path.dirname(rel)
            search = [here] + [d for raw in facts.sys_path if (d := repo.rel(raw)) is not None]
            for raw in facts.runs:
                r = repo.rel(raw)
                if r and r.endswith(".py") and repo.is_file(r):
                    next_rels.add(r)
            for module, level, names in facts.imports:
                if level:
                    base = here
                    for _ in range(level - 1):
                        base = os.path.dirname(base)
                    found = walker.resolve_module(module, names, [base], relative=True)
                else:
                    if module.split(".")[0] in STDLIB:
                        continue
                    found = walker.resolve_module(module, names, search)
                if found:
                    for f in found:
                        if f.endswith(".py"):
                            next_rels.add(f)
        return next_rels

    try:
        ctx = multiprocessing.get_context("fork")
    except ValueError:
        return
    pool = ctx.Pool(processes=workers)
    try:
        chunks = [wave1[i::workers] for i in range(workers)]
        for batch_out in pool.map(_py_facts_worker, [c for c in chunks if c]):
            for file_abs, facts in batch_out:
                active_cache[file_abs] = facts
        frontier = wave1_rels
        for _ in range(2):
            next_rels = expand_imports(frontier)
            wave = collect_wave(next_rels)
            if len(wave) < 16:
                break
            chunks_next = [wave[i::workers] for i in range(workers)]
            for batch_out in pool.map(_py_facts_worker, [c for c in chunks_next if c]):
                for file_abs, facts in batch_out:
                    active_cache[file_abs] = facts
            frontier = next_rels
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: pool workers terminated
        raise
    else:
        pool.close()
        pool.join()  # bounded: all map tasks completed and pool closed


def find_gaps(root: Path, covered=None, workflows: list[Path] | None = None, *, repo: Repo | None = None):
    """(gaps, unknown, checked): every input a filtered event's tests read that its filter does not admit."""
    global _ACTIVE_RUN_FACTS
    repo = repo if repo is not None else Repo.load(root)
    walker = Walker(repo)
    gaps: list[Finding] = []
    checked: dict[str, list[str]] = {}
    paths = workflows if workflows is not None else sorted(
        [*(repo.root / ".github/workflows").glob("*.yml"), *(repo.root / ".github/workflows").glob("*.yaml")])
    planned: list[tuple[str, object, str, str, list[str], list[tuple[str, str]]]] = []
    all_entries: list[tuple[str, str]] = []
    for workflow in paths:
        name = repo.rel(str(workflow)) or workflow.name
        try:
            document = load_yaml(workflow)
        except Exception as error:  # noqa: BLE001 - an unreadable workflow is listed, not fatal
            walker.note_unknown(name, f"unreadable: {error}")
            continue
        reviewed = any(e in triggers(document) for e in ("pull_request", "pull_request_target"))
        for event, (kind, patterns) in filtered_events(document).items():
            if event == "push" and not reviewed:
                # No pull request runs it: the push filter picks what to release or publish, not what to test.
                walker.note_unknown(name, "push-only filter (a release trigger) not checked")
                continue
            step_entries: list[tuple[str, str]] = []
            for run, workdir, env in steps_for(repo, document, event, unknown=walker.note_unknown):
                if "${{" in workdir or "$" in workdir:
                    walker.note_unknown(name, f"working-directory {workdir}")
                    continue
                cwd = repo.abs(os.path.normpath(workdir)) if workdir and workdir != "." else str(repo.root)
                try:
                    run = gh_expressions.EXPRESSION.sub("$__EXPR", run)
                except gh_expressions.Unterminated:
                    walker.note_unknown(name, "a step whose ${{ never ends")
                    continue
                for test in walker.entries(run, cwd, env):
                    step_entries.append((test, cwd))
                    all_entries.append((test, cwd))
            planned.append((name, document, event, kind, patterns, step_entries))

    prev_active = _ACTIVE_RUN_FACTS
    active_cache: dict[str, PyFacts | None] = {}
    _ACTIVE_RUN_FACTS = active_cache
    try:
        _prewarm_py_facts(repo, walker, all_entries, active_cache)
        for name, document, event, kind, patterns, step_entries in planned:
            closures: dict[str, list[tuple[str, ...]]] = {}  # input -> one chain per test that reads it
            for test, cwd in step_entries:
                for found, chain in walker.closure(test, cwd).items():
                    chains = closures.setdefault(found, [])
                    if all(c[0] != chain[0] for c in chains):
                        chains.append(chain)
            checked.setdefault(name, []).extend(sorted({c[0] for cs in closures.values() for c in cs}))
            for found, chains in sorted(closures.items()):
                if admits(kind, patterns, found):
                    continue
                # A gap unless every test that reads it runs for it some other way (the repository's router).
                open_chains = [c for c in sorted(chains) if not (covered and covered(c[0], found, name, event,
                                                                                    document))]
                if open_chains:
                    gaps.append(Finding(name, event, found, open_chains[0]))
    finally:
        _ACTIVE_RUN_FACTS = prev_active
    unknown = {k: sorted(v) for k, v in sorted(walker.unknown.items())}
    return gaps, unknown, checked


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--root", default=str(Path(__file__).resolve().parents[2]))
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--unknown", action="store_true", help="also list inputs that could not be resolved")
    args = parser.parse_args(argv)
    root = Path(args.root)
    prism_sock = ""
    prism_digest = None
    prism_meta = None
    prism_cache = None
    try:
        import workflow_paths_cover_inputs_prism_cache as prism_cache  # noqa: PLC0415

        prism_sock = prism_cache.resolve_prism_socket()
        if prism_sock:
            script_paths = [
                Path(__file__).resolve(),
                Path(gh_expressions.__file__).resolve(),
            ]
            prism_digest, prism_meta = prism_cache.compute_ac_key(
                root=root,
                json_mode=args.json,
                unknown_mode=args.unknown,
                script_paths=script_paths,
            )
            if prism_digest and prism_meta is not None:
                cached = prism_cache.ac_get_verdict(prism_sock, prism_digest, prism_meta)
                if cached is not None:
                    sys.stdout.write(cached["stdout"])
                    return 0
    except Exception:
        prism_sock = ""
        prism_digest = None
        prism_meta = None

    gaps, unknown, checked = find_gaps(root)
    out_lines: list[str] = []
    if args.json:
        out_lines.append(
            json.dumps(
                {"gaps": [f.__dict__ for f in gaps], "unknown": unknown, "checked": checked},
                indent=1,
                default=list,
            )
        )
    else:
        for finding in gaps:
            out_lines.append(
                f"{finding.workflow} ({finding.event}): {finding.input} is read by "
                f"{' -> '.join(finding.chain)} but does not start the workflow"
            )
        if args.unknown:
            for where, what in unknown.items():
                out_lines.append(f"unknown in {where}: {', '.join(what)}")
        out_lines.append(f"{len(gaps)} gap(s) in {len(checked)} path-filtered workflow(s)")
    out_text = "\n".join(out_lines) + "\n"
    sys.stdout.write(out_text)
    if not gaps and prism_cache is not None and prism_sock and prism_digest and prism_meta is not None:
        try:
            prism_cache.ac_put_verdict(prism_sock, prism_digest, prism_meta, out_text)
        except Exception:
            pass
    return 1 if gaps else 0


if __name__ == "__main__":
    sys.exit(main())
