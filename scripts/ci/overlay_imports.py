#!/usr/bin/env python3
"""Every scripts/ci module of a laid tree finds the names it reads from the sibling modules it imports.

Leo, 2026-12-01: "you guys need to be more proactive and creative and just taking action". cmux CI lays cmux-infra's
scripts/ci at ci-stable over a cmux checkout (RFD 0284, hq docs/design/cmux-ci-live-infra-ref.md: the trusted ref is
ci-stable). A file the overlay does not lay keeps the checkout's copy: one ci-stable lacks, or one a lay keeps because
the checkout holds it newer. The tree then runs modules from two trees side by side, and a module that calls a name
the other tree's copy of its import lacks crashes when it gets there. 2026-12-14: every feat-cmux-next pull request's
"swift isolation typecheck" failed to load the step table with "module 'focused_tests' has no attribute
'tracked_inventory'": ci-stable's python_tests_reading_changes.py next to the checkout's focused_tests.py. hq
docs/handbook/overlaid-script-test-version-skew.md decided that a test rides with its script; here a module rides
with the modules it imports, and a tree where one does not is refused before the job runs, naming the pair.

  overlay_imports.py check [--root TREE] [--entry FILE]... [--quiet]
      Read every Python file under TREE/scripts/ci (default: the tree this file is in) and each --entry (a file that
      puts scripts/ci on sys.path, such as ci/run). For each import of a sibling module, the names it reads must be
      defined at that module's top level: `from M import a`, and `M.a` where M is bound only by its import. Exit 1
      with one ::error:: line per missing name (`importer.py:LINE: M.a: M.py defines no a`), else 0. With --entry,
      only the import closure of the entries is checked (what the job can reach), not every module.

What it never flags, so a green tree is not called mixed: an import inside `try` whose `except ImportError` (or a
broader except) holds a fallback, and every read inside that handler (post_merge_batch.py's inline job_deadline
class is such a fallback); a module with a top-level `__getattr__`, a star import or a `globals()` write (its names
are open); a name some file of the tree assigns as `M.a = ...`; an import of a module the tree does not hold
(standard library, a package). Detector: cmux/test_overlay_imports.py. Callers: scripts/ci/run-step.sh (every
fleet step, before ci/run loads the step table), staged_tests.py overlay (land gates), ci_infra_overlay.sh (Actions).
"""
from __future__ import annotations

import argparse
import ast
from concurrent.futures import ThreadPoolExecutor
import os
import sys
from pathlib import Path

_TRY_TYPES: tuple[type, ...] = (ast.Try, ast.TryStar) if hasattr(ast, "TryStar") else (ast.Try,)

FALLBACK_ERRORS = {"ImportError", "ModuleNotFoundError", "Exception", "BaseException"}
# Every module object has these, whatever its source defines.
MODULE_ATTRS = {"__name__", "__file__", "__doc__", "__dict__", "__spec__", "__loader__", "__package__", "__path__",
                "__builtins__", "__cached__", "__all__", "__annotations__"}


def defined_names(tree: ast.Module) -> set[str] | None:
    """The names a module defines at its top level (in any if, try, with or for block, not inside a def or class),
    plus each `global` declaration; None when its names are open (a top-level __getattr__, a star import, a
    globals() write)."""
    names: set[str] = set()

    def bind(target: ast.AST) -> None:
        if isinstance(target, ast.Name):
            names.add(target.id)
        elif isinstance(target, (ast.Tuple, ast.List)):
            for t in target.elts:
                bind(t)
        elif isinstance(target, ast.Starred):
            bind(target.value)

    def walk(stmts: list[ast.stmt]) -> bool:
        for s in stmts:
            if isinstance(s, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
                names.add(s.name)
            elif isinstance(s, ast.Assign):
                for t in s.targets:
                    bind(t)
            elif isinstance(s, (ast.AnnAssign, ast.AugAssign)):
                bind(s.target)
            elif isinstance(s, ast.Import):
                for a in s.names:
                    names.add(a.asname or a.name.split(".")[0])
            elif isinstance(s, ast.ImportFrom):
                for a in s.names:
                    if a.name == "*":
                        return False
                    names.add(a.asname or a.name)
            elif isinstance(s, (ast.For, ast.AsyncFor)):
                bind(s.target)
            elif isinstance(s, (ast.With, ast.AsyncWith)):
                for item in s.items:
                    if item.optional_vars is not None:
                        bind(item.optional_vars)
            elif hasattr(ast, "TypeAlias") and isinstance(s, getattr(ast, "TypeAlias")):
                bind(s.name)
            for block in ("body", "orelse", "finalbody"):
                if not isinstance(s, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)) and not walk(getattr(s, block, []) or []):
                    return False
            for h in getattr(s, "handlers", []) or []:
                if h.name:
                    names.add(h.name)
                if not walk(h.body):
                    return False
            for case in getattr(s, "cases", []) or []:
                if not walk(case.body):
                    return False
        return True

    if not walk(tree.body):
        return None
    for node in ast.walk(tree):
        if isinstance(node, ast.Global):
            names.update(node.names)
        elif (isinstance(node, ast.Call) and isinstance(node.func, ast.Name) and node.func.id == "globals"):
            return None  # globals()[...] = ... or globals().update(...): open
        elif (isinstance(node, ast.Call) and isinstance(node.func, ast.Name) and node.func.id == "setattr"
              and node.args and isinstance(node.args[0], ast.Call) and isinstance(node.args[0].func, ast.Attribute)
              and node.args[0].func.attr == "modules"):
            return None
    if "__getattr__" in names:
        return None
    return names


def _catches_import_error(handler: ast.ExceptHandler) -> bool:
    t = handler.type
    if t is None:
        return True
    kinds = t.elts if isinstance(t, ast.Tuple) else [t]
    return any(isinstance(k, ast.Name) and k.id in FALLBACK_ERRORS
               or isinstance(k, ast.Attribute) and k.attr in FALLBACK_ERRORS for k in kinds)


def _guarded(node: ast.AST, parents: dict[ast.AST, ast.AST]) -> bool:
    """Whether NODE sits in the body of a try with an ImportError fallback, or inside such a fallback handler."""
    child, p = node, parents.get(node)
    while p is not None:
        if isinstance(p, ast.Try) or (hasattr(ast, "TryStar") and isinstance(p, getattr(ast, "TryStar"))):
            if child in p.body and any(_catches_import_error(h) for h in p.handlers):
                return True
        if isinstance(p, ast.ExceptHandler) and _catches_import_error(p):
            return True
        child, p = p, parents.get(p)
    return False


class Module:
    def __init__(self, path: Path, label: str):
        self.path, self.label = path, label
        self._tree: ast.Module | None | bool = False
        self._names: set[str] | None | bool = False
        self._imports: list | None = None
        self._nodes: list[ast.AST] | None = None
        self._parents: dict[ast.AST, ast.AST] | None = None

    @property
    def tree(self) -> ast.Module | None:
        if self._tree is False:
            try:
                self._tree = ast.parse(self.path.read_bytes(), filename=str(self.path))
            except (SyntaxError, ValueError, OSError):
                self._tree = None
        return self._tree  # type: ignore[return-value]

    @property
    def nodes(self) -> list[ast.AST]:
        """Every node of the module, walked once."""
        if self._nodes is None:
            self._nodes = list(ast.walk(self.tree)) if self.tree is not None else []
        return self._nodes

    @property
    def parents(self) -> dict[ast.AST, ast.AST]:
        if self._parents is None:
            nodes = self.nodes
            if not any(isinstance(n, _TRY_TYPES) for n in nodes):
                self._parents = {}
            else:
                self._parents = {c: n for n in nodes for c in ast.iter_child_nodes(n)}
        return self._parents

    @property
    def names(self) -> set[str] | None:
        if self._names is False:
            self._names = defined_names(self.tree) if self.tree is not None else None
        return self._names  # type: ignore[return-value]


def modules_of(scripts: Path) -> dict[str, Module]:
    """Top-level module name -> Module for each scripts/ci/*.py (what `import M` finds with scripts/ci on sys.path)."""
    out = {}
    for p in sorted(scripts.glob("*.py")):
        if p.is_file():
            out[p.stem] = Module(p, f"scripts/ci/{p.name}")
    return out


def imports_of(mod: Module, known: dict[str, Module]) -> list[tuple[int, str, str | None, str, bool]]:
    """[(line, module, name or None, binding, guarded)] for each import of a known sibling module in MOD."""
    if mod._imports is None:
        mod._imports = []
        if mod.tree is not None:
            parents = mod.parents
            for node in mod.nodes:
                if isinstance(node, ast.Import):
                    for a in node.names:
                        mod._imports.append((node.lineno, a.name, None, a.asname or a.name, _guarded(node, parents)))
                elif isinstance(node, ast.ImportFrom) and not node.level and node.module:
                    for a in node.names:
                        mod._imports.append((node.lineno, node.module, a.name, a.asname or a.name,
                                             _guarded(node, parents)))
    return [i for i in mod._imports if i[1] in known]


def named_modules(mod: Module, known: dict[str, Module]) -> set[str]:
    """Sibling modules MOD names in a string constant: what importlib.import_module(NAME) can load (ci_steps.py's
    BUILT_INPUTS maps a file to the module that builds it). The closure follows them as imports."""
    if mod.tree is None:
        return set()
    return {n.value for n in mod.nodes
            if isinstance(n, ast.Constant) and isinstance(n.value, str) and n.value in known}


def stored_attributes(mods: list[Module]) -> set[tuple[str, str]]:
    """(binding, attr) for every `binding.attr = ...` in the tree: a test or a seam that sets a module's name."""
    out = set()
    for m in mods:
        if m.tree is None:
            continue
        for node in m.nodes:
            if isinstance(node, ast.Attribute) and isinstance(node.ctx, ast.Store) and isinstance(node.value, ast.Name):
                out.add((node.value.id, node.attr))
    return out


def missing(mod: Module, known: dict[str, Module], stored: set[tuple[str, str]]) -> list[str]:
    """One line per name MOD reads from a sibling module that does not define it."""
    if mod.tree is None:
        return []
    found = []
    imps = imports_of(mod, known)
    bound: dict[str, str] = {}
    for line, target, name, binding, guarded in imps:
        tm = known[target]
        if tm is mod or tm.names is None or guarded:
            continue
        if name is not None and name not in tm.names and name not in MODULE_ATTRS:
            found.append(f"{mod.label}:{line}: from {target} import {name}: {tm.label} defines no {name}")
        if name is None:
            bound.setdefault(binding, target)
    if not bound:
        return found
    # A binding also assigned another way (outside an ImportError fallback) is ambiguous: its reads are not judged.
    parents = mod.parents
    for node in mod.nodes:
        target = None
        if isinstance(node, ast.Name) and isinstance(node.ctx, ast.Store):
            target = node.id
        elif isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
            target = node.name
        elif isinstance(node, ast.arg):
            target = node.arg
        elif isinstance(node, ast.ImportFrom) and not (node.module in known and not node.level):
            for a in node.names:
                if (a.asname or a.name) in bound:
                    bound.pop(a.asname or a.name, None)
        elif isinstance(node, ast.Import):
            for a in node.names:
                b = a.asname or a.name.split(".")[0]
                if b in bound and a.name != bound[b]:
                    bound.pop(b, None)
        if target in bound and not _guarded(node, parents):
            bound.pop(target, None)
    seen = set()
    for node in mod.nodes:
        if (isinstance(node, ast.Attribute) and isinstance(node.ctx, ast.Load) and isinstance(node.value, ast.Name)
                and node.value.id in bound):
            target = bound[node.value.id]
            tm = known[target]
            if (tm.names is None or node.attr in tm.names or node.attr in MODULE_ATTRS
                    or (node.value.id, node.attr) in stored):
                continue
            if _guarded(node, parents) or (target, node.attr) in seen:
                continue
            seen.add((target, node.attr))
            found.append(f"{mod.label}:{node.lineno}: {target}.{node.attr}: {tm.label} defines no {node.attr}")
    return found


def closure(entries: list[Module], known: dict[str, Module]) -> list[Module]:
    """ENTRIES and every sibling module they reach through imports, lazy ones included."""
    out, todo, seen = [], list(entries), set()
    while todo:
        m = todo.pop()
        if id(m) in seen:
            continue
        seen.add(id(m))
        out.append(m)
        for _, target, _, _, _ in imports_of(m, known):
            todo.append(known[target])
        for target in named_modules(m, known):
            todo.append(known[target])
    return out


def check(root: Path, entries: list[Path] | None = None) -> list[str]:
    scripts = root / "scripts" / "ci"
    if not scripts.is_dir():
        return [f"{scripts}: no scripts/ci to check"]
    for e in entries or []:
        if not e.is_file():
            return [f"{e}: no such entry"]
    known = modules_of(scripts)
    if entries:
        mods = closure([Module(e, e.resolve().relative_to(root.resolve()).as_posix()
                               if e.resolve().is_relative_to(root.resolve()) else str(e)) for e in entries], known)
    else:
        mods = list(known.values())
    if len(mods) > 4:
        workers = min(8, os.cpu_count() or 4)
        with ThreadPoolExecutor(max_workers=workers) as pool:
            list(pool.map(lambda m: (m.tree, m.nodes, m.names), mods))
    stored = stored_attributes(mods)
    out = []
    for m in mods:
        out.extend(missing(m, known, stored))
    return out


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    c = sub.add_parser("check")
    c.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[2])
    c.add_argument("--entry", type=Path, action="append", default=[])
    c.add_argument("--quiet", action="store_true")
    a = ap.parse_args(argv)
    if not (a.root / "scripts" / "ci").is_dir():
        print(f"overlay_imports: {a.root} has no scripts/ci", file=sys.stderr)
        return 2
    found = check(a.root, [e if e.is_absolute() else a.root / e for e in a.entry])
    for line in found:
        print(f"::error title=mixed scripts/ci::{line}: this tree mixes two versions of scripts/ci (a module laid "
              f"from ci-stable next to one kept from the checkout, RFD 0284); lay or keep them together")
    if found:
        print(f"overlay_imports: {len(found)} name(s) missing between scripts/ci modules of {a.root}", file=sys.stderr)
        return 1
    if not a.quiet:
        print(f"overlay_imports: every scripts/ci import of {a.root} finds its names")
    return 0


if __name__ == "__main__":
    sys.exit(main())
