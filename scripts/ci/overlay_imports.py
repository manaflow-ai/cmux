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
import hashlib
import http.client
import json
import os
import socket
import sys
from pathlib import Path

try:
    import pwd
except ImportError:  # Windows
    pwd = None

_TRY_TYPES: tuple[type, ...] = (ast.Try, ast.TryStar) if hasattr(ast, "TryStar") else (ast.Try,)

_PRISM_AC_SCOPE = "ci-overlay-imports"
_PRISM_AC_SCHEMA = "overlay-imports/v1"
_PRISM_AC_TTL_S = 604800
_PRISM_CONNECT_TIMEOUT_S = 0.25
_PRISM_IO_TIMEOUT_S = 0.25
_DEFAULT_PRISMD_SOCKET = "/run/cmux-prismd/prismd.sock"
_SKIP_GENERIC_FIELDS = frozenset({
    "ctx", "op", "ops", "id", "attr", "arg", "name", "names",
    "kind", "level", "module", "asname", "is_async", "conversion",
    "simple", "type_comment", "type_ignores",
})
_CHILD_FIELDS_CACHE: dict[type, tuple[str, ...]] = {}
_SELF_SHA256_CACHE: str | None = None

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


class _ModuleScan:
    __slots__ = (
        "imports",
        "const_strings",
        "stored_attrs",
        "unguarded_rebinds",
        "unguarded_import_froms",
        "unguarded_attr_loads",
        "global_names",
        "open_module",
    )

    def __init__(self) -> None:
        self.imports: list[tuple[int, str, str | None, str, bool]] = []
        self.const_strings: set[str] = set()
        self.stored_attrs: set[tuple[str, str]] = set()
        self.unguarded_rebinds: set[str] = set()
        self.unguarded_import_froms: list[tuple[str | None, int, list[str]]] = []
        self.unguarded_attr_loads: list[tuple[int, str, str]] = []
        self.global_names: set[str] = set()
        self.open_module: bool = False


def _child_fields(cls: type) -> tuple[str, ...]:
    fields = _CHILD_FIELDS_CACHE.get(cls)
    if fields is None:
        raw = getattr(cls, "_fields", ())
        fields = tuple(f for f in raw if f not in _SKIP_GENERIC_FIELDS)
        _CHILD_FIELDS_CACHE[cls] = fields
    return fields


def _scan_ast(tree: ast.Module) -> _ModuleScan:
    """Single-pass AST scan collecting imports, string constants, stored/loaded attributes,
    unguarded rebinds, globals, and open-module markers without building an ast.walk deque
    or parent dictionary."""
    scan = _ModuleScan()
    imports_append = scan.imports.append
    const_add = scan.const_strings.add
    stored_add = scan.stored_attrs.add
    rebind_add = scan.unguarded_rebinds.add
    imp_from_append = scan.unguarded_import_froms.append
    attr_load_append = scan.unguarded_attr_loads.append
    global_update = scan.global_names.update

    t_name = ast.Name
    t_attr = ast.Attribute
    t_const = ast.Constant
    t_call = ast.Call
    t_import = ast.Import
    t_import_from = ast.ImportFrom
    t_try = ast.Try
    t_trystar = getattr(ast, "TryStar", None)
    t_handler = ast.ExceptHandler
    t_store = ast.Store
    t_load = ast.Load
    t_func = ast.FunctionDef
    t_afunc = ast.AsyncFunctionDef
    t_class = ast.ClassDef
    t_arg = ast.arg
    t_global = ast.Global
    t_ast = ast.AST
    t_list = list

    stack: list[tuple[ast.AST, bool]] = [(tree, False)]
    pop = stack.pop
    append = stack.append

    while stack:
        node, guarded = pop()
        nt = type(node)

        if nt is t_name:
            if not guarded and type(node.ctx) is t_store:
                rebind_add(node.id)
            continue

        if nt is t_const:
            val = node.value
            if type(val) is str:
                const_add(val)
            continue

        if nt is t_attr:
            val = node.value
            if type(val) is t_name:
                ct = type(node.ctx)
                if ct is t_store:
                    stored_add((val.id, node.attr))
                elif ct is t_load and not guarded:
                    attr_load_append((node.lineno, val.id, node.attr))
            else:
                append((val, guarded))
            continue

        if nt is t_import:
            ln = node.lineno
            for a in node.names:
                imports_append((ln, a.name, None, a.asname or a.name, guarded))
            continue

        if nt is t_import_from:
            ln = node.lineno
            mod_name = node.module
            lvl = node.level
            if not lvl and mod_name:
                for a in node.names:
                    imports_append((ln, mod_name, a.name, a.asname or a.name, guarded))
            if not guarded:
                imp_from_append((mod_name, lvl or 0, [a.asname or a.name for a in node.names]))
            continue

        if nt is t_global:
            global_update(node.names)
            continue

        if nt is t_arg:
            if not guarded:
                rebind_add(node.arg)
            ann = node.annotation
            if ann is not None:
                append((ann, guarded))
            continue

        if nt is t_try or (t_trystar is not None and nt is t_trystar):
            handlers = node.handlers
            body_guarded = guarded or any(_catches_import_error(h) for h in handlers)
            for s in reversed(node.finalbody):
                append((s, guarded))
            for s in reversed(node.orelse):
                append((s, guarded))
            for h in reversed(handlers):
                append((h, guarded or _catches_import_error(h)))
            for s in reversed(node.body):
                append((s, body_guarded))
            continue

        if nt is t_handler:
            h_guarded = guarded or _catches_import_error(node)
            for s in reversed(node.body):
                append((s, h_guarded))
            ht = node.type
            if ht is not None:
                append((ht, h_guarded))
            continue

        if nt is t_call:
            fn = node.func
            if type(fn) is t_name:
                fid = fn.id
                if fid == "globals":
                    scan.open_module = True
                elif (fid == "setattr" and node.args and type(node.args[0]) is t_call
                      and type(node.args[0].func) is t_attr and node.args[0].func.attr == "modules"):
                    scan.open_module = True
            for kw in reversed(node.keywords):
                if kw.value is not None:
                    append((kw.value, guarded))
            for arg_node in reversed(node.args):
                append((arg_node, guarded))
            append((fn, guarded))
            continue

        if nt is t_func or nt is t_afunc or nt is t_class:
            if not guarded:
                rebind_add(node.name)

        d = node.__dict__
        for fname in reversed(_child_fields(nt)):
            child = d.get(fname)
            if child is None:
                continue
            ct = type(child)
            if ct is t_list:
                for item in reversed(child):
                    if isinstance(item, t_ast):
                        append((item, guarded))
            elif isinstance(child, t_ast):
                append((child, guarded))

    return scan


def _defined_names_fast(tree: ast.Module, scan: _ModuleScan) -> set[str] | None:
    if scan.open_module:
        return None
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
    names.update(scan.global_names)
    if "__getattr__" in names:
        return None
    return names


class Module:
    def __init__(self, path: Path, label: str):
        self.path, self.label = path, label
        self._tree: ast.Module | None | bool = False
        self._names: set[str] | None | bool = False
        self._imports: list | None = None
        self._nodes: list[ast.AST] | None = None
        self._parents: dict[ast.AST, ast.AST] | None = None
        self._scan: _ModuleScan | None | bool = False

    @property
    def tree(self) -> ast.Module | None:
        if self._tree is False:
            try:
                self._tree = ast.parse(self.path.read_bytes(), filename=str(self.path))
            except (SyntaxError, ValueError, OSError):
                self._tree = None
        return self._tree  # type: ignore[return-value]

    @property
    def scan(self) -> _ModuleScan | None:
        if self._scan is False:
            tree = self.tree
            self._scan = _scan_ast(tree) if tree is not None else None
        return self._scan  # type: ignore[return-value]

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
            if self.tree is None or self.scan is None:
                self._names = None
            else:
                self._names = _defined_names_fast(self.tree, self.scan)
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
    sc = mod.scan
    if sc is None:
        return []
    return [i for i in sc.imports if i[1] in known]


def named_modules(mod: Module, known: dict[str, Module]) -> set[str]:
    """Sibling modules MOD names in a string constant: what importlib.import_module(NAME) can load (ci_steps.py's
    BUILT_INPUTS maps a file to the module that builds it). The closure follows them as imports."""
    sc = mod.scan
    if sc is None:
        return set()
    return sc.const_strings & known.keys()


def stored_attributes(mods: list[Module]) -> set[tuple[str, str]]:
    """(binding, attr) for every `binding.attr = ...` in the tree: a test or a seam that sets a module's name."""
    out: set[tuple[str, str]] = set()
    for m in mods:
        sc = m.scan
        if sc is not None:
            out.update(sc.stored_attrs)
    return out


def missing(mod: Module, known: dict[str, Module], stored: set[tuple[str, str]]) -> list[str]:
    """One line per name MOD reads from a sibling module that does not define it."""
    sc = mod.scan
    if sc is None:
        return []
    found = []
    imps = [i for i in sc.imports if i[1] in known]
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
    for target_name in sc.unguarded_rebinds:
        bound.pop(target_name, None)
    for mod_name, lvl, bound_names in sc.unguarded_import_froms:
        if not (mod_name in known and not lvl):
            for b in bound_names:
                bound.pop(b, None)
    for _ln, target, name, binding, guarded in sc.imports:
        if guarded or name is not None:
            continue
        b = binding if binding != target else target.split(".")[0]
        if b in bound and target != bound[b]:
            bound.pop(b, None)
    if not bound:
        return found
    seen = set()
    for lineno, name_id, attr in sc.unguarded_attr_loads:
        if name_id not in bound:
            continue
        target = bound[name_id]
        tm = known[target]
        if (tm.names is None or attr in tm.names or attr in MODULE_ATTRS
                or (name_id, attr) in stored):
            continue
        if (target, attr) in seen:
            continue
        seen.add((target, attr))
        found.append(f"{mod.label}:{lineno}: {target}.{attr}: {tm.label} defines no {attr}")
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


class _PrismUnixConn(http.client.HTTPConnection):
    def __init__(self, sock_path: str, timeout: float = _PRISM_IO_TIMEOUT_S) -> None:
        super().__init__("localhost", timeout=timeout)
        self._sock_path = sock_path

    def connect(self) -> None:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(self.timeout)
        s.connect(self._sock_path)
        self.sock = s


def _prism_is_disabled(env: dict[str, str] | None = None) -> bool:
    e = os.environ if env is None else env
    if e.get("CMUX_OVERLAY_IMPORTS_CACHE", "1").strip().lower() in ("0", "false", "off", "no"):
        return True
    if e.get("CMUX_PRISMD_DISABLE", "").strip() == "1":
        return True
    if e.get("CMUX_PRISM_DAEMON", "").strip().lower() in ("0", "off", "false", "no"):
        return True
    return False


def _prism_probe_socket(path: str) -> bool:
    if not path or not hasattr(socket, "AF_UNIX"):
        return False
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(_PRISM_CONNECT_TIMEOUT_S)
    try:
        s.connect(path)
        return True
    except OSError:
        return False
    finally:
        try:
            s.close()
        except OSError:
            pass


def _prism_resolve_socket(env: dict[str, str] | None = None) -> str:
    if not hasattr(socket, "AF_UNIX"):
        return ""
    e = os.environ if env is None else env
    if _prism_is_disabled(e):
        return ""
    # Rule #0 (Yield-If-Set): preserve explicit PRISM_DAEMON_SOCKET, including "".
    if "PRISM_DAEMON_SOCKET" in e:
        explicit = e.get("PRISM_DAEMON_SOCKET", "").strip()
        return explicit if (explicit and _prism_probe_socket(explicit)) else ""
    candidates: list[str] = []
    if e.get("CMUX_PRISMD_SOCKET"):
        candidates.append(e["CMUX_PRISMD_SOCKET"])
    real_home = ""
    if pwd is not None:
        try:
            real_home = pwd.getpwuid(os.getuid()).pw_dir
        except KeyError:
            real_home = ""
    if real_home:
        candidates.append(os.path.join(real_home, "Library", "Caches", "cmux-prismd", "prismd.sock"))
    env_home = e.get("HOME", "")
    if env_home and env_home != real_home:
        candidates.append(os.path.join(env_home, "Library", "Caches", "cmux-prismd", "prismd.sock"))
    candidates.append(_DEFAULT_PRISMD_SOCKET)
    for cand in candidates:
        if _prism_probe_socket(cand):
            return cand
    return ""


def _hash_file(path: Path) -> str | None:
    try:
        file_digest = getattr(hashlib, "file_digest", None)
        with path.open("rb") as fh:
            if file_digest is not None:
                return file_digest(fh, "sha256").hexdigest()
            h = hashlib.sha256()
            for chunk in iter(lambda: fh.read(65536), b""):
                h.update(chunk)
            return h.hexdigest()
    except OSError:
        return None


def _self_sha256() -> str | None:
    global _SELF_SHA256_CACHE
    if _SELF_SHA256_CACHE is None:
        _SELF_SHA256_CACHE = _hash_file(Path(__file__).resolve())
    return _SELF_SHA256_CACHE


def _prism_cache_key(known: dict[str, Module], entry_mods: list[Module]) -> str | None:
    self_sha = _self_sha256()
    if not self_sha:
        return None
    items: list[tuple[str, Path]] = [(m.label, m.path) for m in known.values()]
    items.extend((f"entry:{m.label}", m.path) for m in entry_mods)
    items.sort(key=lambda pair: pair[0])
    if len(items) >= 32:
        workers = min(8, os.cpu_count() or 4)
        with ThreadPoolExecutor(max_workers=workers) as pool:
            digests = list(pool.map(lambda pair: _hash_file(pair[1]), items))
    else:
        digests = [_hash_file(p) for _, p in items]
    if any(d is None for d in digests):
        return None
    doc = {
        "schema": _PRISM_AC_SCHEMA,
        "checker_sha256": self_sha,
        "python": f"{sys.version_info[0]}.{sys.version_info[1]}",
        "files": [[label, dig] for (label, _), dig in zip(items, digests)],
    }
    return hashlib.sha256(json.dumps(doc, sort_keys=True, separators=(",", ":")).encode("utf-8")).hexdigest()


def _prism_ac_get_ok(sock_path: str, digest_hex: str) -> bool:
    conn = _PrismUnixConn(sock_path, timeout=_PRISM_IO_TIMEOUT_S)
    try:
        conn.request("GET", f"/v1/ac/{_PRISM_AC_SCOPE}/{digest_hex}")
        resp = conn.getresponse()
        raw = resp.read(4096)
        if resp.status != 200:
            return False
        data = json.loads(raw.decode("utf-8"))
        return isinstance(data, dict) and data.get("schema") == _PRISM_AC_SCHEMA and data.get("ok") is True
    except Exception:  # noqa: BLE001 - fail-open local cache
        return False
    finally:
        try:
            conn.close()
        except Exception:  # noqa: BLE001
            pass


def _prism_ac_put_ok(sock_path: str, digest_hex: str) -> bool:
    body = json.dumps({"schema": _PRISM_AC_SCHEMA, "ok": True}, separators=(",", ":")).encode("utf-8")
    conn = _PrismUnixConn(sock_path, timeout=_PRISM_IO_TIMEOUT_S)
    try:
        conn.request(
            "PUT",
            f"/v1/ac/{_PRISM_AC_SCOPE}/{digest_hex}",
            body=body,
            headers={
                "Content-Type": "application/json",
                "Content-Length": str(len(body)),
                "X-Prism-TTL-Seconds": str(_PRISM_AC_TTL_S),
            },
        )
        resp = conn.getresponse()
        resp.read(1024)
        return 200 <= resp.status < 300
    except Exception:  # noqa: BLE001 - fail-open local cache
        return False
    finally:
        try:
            conn.close()
        except Exception:  # noqa: BLE001
            pass


def check(root: Path, entries: list[Path] | None = None) -> list[str]:
    scripts = root / "scripts" / "ci"
    if not scripts.is_dir():
        return [f"{scripts}: no scripts/ci to check"]
    for e in entries or []:
        if not e.is_file():
            return [f"{e}: no such entry"]
    known = modules_of(scripts)
    entry_mods = [
        Module(
            e,
            e.resolve().relative_to(root.resolve()).as_posix()
            if e.resolve().is_relative_to(root.resolve())
            else str(e),
        )
        for e in (entries or [])
    ]
    prism_sock = _prism_resolve_socket()
    prism_key = _prism_cache_key(known, entry_mods) if prism_sock else None
    if prism_sock and prism_key and _prism_ac_get_ok(prism_sock, prism_key):
        return []
    mods = closure(entry_mods, known) if entry_mods else list(known.values())
    stored = stored_attributes(mods)
    out = []
    for m in mods:
        out.extend(missing(m, known, stored))
    if not out and prism_sock and prism_key:
        _prism_ac_put_ok(prism_sock, prism_key)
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
