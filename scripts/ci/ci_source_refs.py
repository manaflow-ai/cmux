#!/usr/bin/env python3
"""What a source file names, for detect_ci_change_areas.py's helper walk: comments stripped, Python
imports, names and whether a file can run anything, and the git environment every walk's git uses.

Split out of detect_ci_change_areas.py, which re-exports every name here, to keep that router under its
tests/test_ci_routers_ratchet.py budget. Leo, 2026-12-04: "fix every single class of problem"."""

from __future__ import annotations

import ast
import os
import re
import subprocess
from functools import lru_cache
from pathlib import Path
from typing import Optional


# Variables that point git at another repository, index or work tree. Every git call here names its
# tree (`-C root`, or the job's checkout), so one of these left set by the caller only misroutes it:
# a commit hook's relative GIT_INDEX_FILE=.git/index, leaked into an agent's shell from a test
# fixture's commit, failed `sparse-checkout set` in a worktree whose .git is a file ("index file
# open failed: Not a directory"), and every helper walk read "could not search" (2026-12-10).
GIT_LOCATION_VARIABLES = frozenset({"GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_PREFIX", "GIT_COMMON_DIR"})


def _git_env() -> dict[str, str]:
    """os.environ without GIT_LOCATION_VARIABLES, for every git this router runs."""
    return {key: value for key, value in os.environ.items() if key not in GIT_LOCATION_VARIABLES}


# Script sources ci_helper_areas() can trace through the tree by name.
# .ps1: a Windows job's PowerShell script (#42833 added .github/scripts/cmux-rd-motion.ps1 unplaced).
# .cjs: an actions/github-script module (#78452's .github/scripts/nightly/promote-*.cjs were unplaced).
_WALKABLE_SCRIPT_SUFFIXES = (".py", ".sh", ".bash", ".zsh", ".js", ".mjs", ".cjs", ".ts", ".ps1")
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
