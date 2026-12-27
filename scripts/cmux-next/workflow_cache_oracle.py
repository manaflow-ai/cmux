#!/usr/bin/env python3
"""Symbolic GitHub Actions workflow path & cache-reachability oracle (< 1s, zero builds).

Symbolically evaluates GitHub Actions workflow execution paths, reusable workflow
calls, cache reader/writer reachability (respecting GitHub Actions branch-scoping
vs branch-agnostic R2 caches), cold-wipe steps on warm/RC paths, and exact cache
key forecasts without running any build.

Subcommands:
  simulate      Trace predicted job & step execution graph (RUNS/SKIPPED/CONDITIONAL).
  audit-caches  Audit cache reader/writer reachability & cold wipes across scenarios.
  forecast      Predict exact cache keys (with hashFiles) & optional R2 HEAD probes.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
from dataclasses import asdict, dataclass, field
from enum import Enum
from functools import lru_cache
import glob
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import sys
import time
from typing import Any
from urllib import error as urllib_error
from urllib import request as urllib_request

ROOT = Path(__file__).resolve().parents[2]
_SCRIPTS_CI = ROOT / "scripts" / "ci"
_TESTS_DIR = ROOT / "tests"
if str(_SCRIPTS_CI) not in sys.path:
    sys.path.insert(0, str(_SCRIPTS_CI))
if _TESTS_DIR.is_dir() and str(_TESTS_DIR) not in sys.path:
    sys.path.insert(0, str(_TESTS_DIR))

import gh_expressions  # noqa: E402

try:
    import gha_expr_eval  # noqa: E402
    _EXPR_TOKEN = gha_expr_eval.TOKEN
except Exception:
    _EXPR_TOKEN = re.compile(
        r"\s*(\|\||&&|==|!=|>=|<=|>|<|!|\(|\)|\[|\]|\.|,|'(?:[^']|'')*'|"
        r"[0-9]+(?:\.[0-9]+)?|[A-Za-z_][A-Za-z0-9_.*-]*)"
    )

try:
    import yaml  # noqa: E402
except ModuleNotFoundError:
    _VENDOR = _SCRIPTS_CI / "_vendor"
    if _VENDOR.is_dir() and str(_VENDOR) not in sys.path:
        sys.path.insert(0, str(_VENDOR))
    import yaml  # noqa: E402

_YAML_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
_YAML_CACHE: dict[tuple[str, int], dict[str, Any]] = {}


def load_workflow(path: Path) -> dict[str, Any]:
    """Load and cache a YAML workflow document using CSafeLoader when available."""
    resolved = path.resolve()
    mtime_ns = resolved.stat().st_mtime_ns
    cache_key = (str(resolved), mtime_ns)
    cached = _YAML_CACHE.get(cache_key)
    if cached is not None:
        return cached
    with resolved.open("r", encoding="utf-8") as fh:
        doc = yaml.load(fh, Loader=_YAML_LOADER)
    if not isinstance(doc, dict):
        doc = {}
    _YAML_CACHE[cache_key] = doc
    return doc


# ---------------------------------------------------------------------------
# Three-valued symbolic logic & GitHub Actions expression evaluator
# ---------------------------------------------------------------------------

class Tri(str, Enum):
    TRUE = "TRUE"
    FALSE = "FALSE"
    MAYBE = "MAYBE"

    def __and__(self, other: "Tri") -> "Tri":
        if self is Tri.FALSE or other is Tri.FALSE:
            return Tri.FALSE
        if self is Tri.TRUE and other is Tri.TRUE:
            return Tri.TRUE
        return Tri.MAYBE

    def __or__(self, other: "Tri") -> "Tri":
        if self is Tri.TRUE or other is Tri.TRUE:
            return Tri.TRUE
        if self is Tri.FALSE and other is Tri.FALSE:
            return Tri.FALSE
        return Tri.MAYBE

    def invert(self) -> "Tri":
        if self is Tri.TRUE:
            return Tri.FALSE
        if self is Tri.FALSE:
            return Tri.TRUE
        return Tri.MAYBE


class ExecStatus(str, Enum):
    RUNS = "RUNS"
    SKIPPED = "SKIPPED"
    CONDITIONAL = "CONDITIONAL"

    @classmethod
    def from_tri(cls, tri: Tri) -> "ExecStatus":
        if tri is Tri.TRUE:
            return cls.RUNS
        if tri is Tri.FALSE:
            return cls.SKIPPED
        return cls.CONDITIONAL

    def to_tri(self) -> Tri:
        if self is ExecStatus.RUNS:
            return Tri.TRUE
        if self is ExecStatus.SKIPPED:
            return Tri.FALSE
        return Tri.MAYBE

    def is_reachable(self) -> bool:
        return self is not ExecStatus.SKIPPED


@dataclass(frozen=True)
class Unknown:
    """Symbolic unknown runtime value (e.g. needs.*.outputs.*, steps.*.outputs.*)."""
    label: str

    def __str__(self) -> str:
        return f"<{self.label}>"


def is_unknown(val: Any) -> bool:
    return isinstance(val, Unknown)


def to_tri(val: Any) -> Tri:
    if isinstance(val, Tri):
        return val
    if isinstance(val, Unknown):
        return Tri.MAYBE
    if val is None or val is False or val == "" or val == 0 or val == 0.0:
        return Tri.FALSE
    return Tri.TRUE


def _gha_str(val: Any) -> str:
    if isinstance(val, Unknown):
        return str(val)
    if val is None:
        return ""
    if isinstance(val, bool):
        return "true" if val else "false"
    if isinstance(val, float) and val.is_integer():
        return str(int(val))
    return str(val)


def _gha_num(val: Any) -> float:
    if val is None or val == "":
        return 0.0
    if isinstance(val, bool):
        return float(val)
    try:
        return float(val)
    except (TypeError, ValueError):
        return float("nan")


_ORIG_GLOB = glob.glob


def compute_hash_files(patterns: list[str], repo_root: Path) -> str:
    """Compute the GitHub Actions hashFiles() SHA-256 digest over matching files."""
    included: set[str] = set()
    root_str = os.path.realpath(str(repo_root))
    root_prefix = root_str if root_str.endswith(os.sep) else root_str + os.sep
    use_fast_glob = glob.glob is _ORIG_GLOB
    for raw in patterns:
        pattern = str(raw).strip()
        if not pattern:
            continue
        negate = pattern.startswith("!")
        if negate:
            pattern = pattern[1:]
        full_pat = os.path.join(root_str, pattern)
        if use_fast_glob and not any(ch in pattern for ch in ("*", "?", "[")):
            candidates = [full_pat] if os.path.isfile(full_pat) else []
        else:
            candidates = [p for p in glob.glob(full_pat, recursive=True) if os.path.isfile(p)]
        safe_matched = []
        for cand in candidates:
            rp = os.path.realpath(cand)
            if rp == root_str or rp.startswith(root_prefix):
                safe_matched.append(rp)
        if negate:
            included.difference_update(safe_matched)
        else:
            included.update(safe_matched)
    if not included:
        return ""
    outer = hashlib.sha256()
    has_file_digest = hasattr(hashlib, "file_digest")
    root_prefix_len = len(root_prefix)
    ordered = sorted(
        included,
        key=lambda rp: ("" if rp == root_str else rp[root_prefix_len:]).replace(os.sep, "/"),
    )
    for rp in ordered:
        with open(rp, "rb") as fh:
            if has_file_digest:
                outer.update(hashlib.file_digest(fh, "sha256").digest())
            else:
                file_hash = hashlib.sha256()
                for chunk in iter(lambda: fh.read(65536), b""):
                    file_hash.update(chunk)
                outer.update(file_hash.digest())
    return outer.hexdigest()


class SymbolicDict(dict):
    """Dict where missing keys return Unknown(f'{prefix}.{key}') instead of None."""

    def __init__(self, prefix: str, *args: Any, **kwargs: Any) -> None:
        super().__init__(*args, **kwargs)
        self.prefix = prefix

    def get_symbolic(self, key: str) -> Any:
        if key in self:
            return self[key]
        return Unknown(f"{self.prefix}.{key}")


_STATUS_FUNCS = ("always", "success", "failure", "cancelled")


@lru_cache(maxsize=4096)
def _tokenize(text: str) -> tuple[str, ...]:
    tokens: list[str] = []
    at = 0
    while True:
        m = _EXPR_TOKEN.match(text, at)
        if not m:
            if text[at:].strip():
                raise ValueError(f"cannot parse {text[at:]!r}")
            break
        tokens.append(m.group(1))
        at = m.end()
    return tuple(tokens)


@lru_cache(maxsize=4096)
def has_status_function(expr: str) -> bool:
    """Return True if a GitHub Actions expression calls always/success/failure/cancelled."""
    text = expr.strip()
    match = gh_expressions.STRIPPED.fullmatch(text)
    if match:
        text = match.group(1)
    try:
        tokens = _tokenize(text)
    except ValueError:
        return False
    for i, tok in enumerate(tokens):
        if tok in _STATUS_FUNCS and i + 1 < len(tokens) and tokens[i + 1] == "(":
            return True
    return False


@lru_cache(maxsize=4096)
def _split_expr(text: str) -> tuple[str, ...]:
    if gh_expressions.OPEN not in text:
        return (text,)
    return tuple(gh_expressions.EXPRESSION.split(text))


@lru_cache(maxsize=4096)
def _strip_expr(text: str) -> str | None:
    if not text.startswith(gh_expressions.OPEN):
        return None
    m = gh_expressions.STRIPPED.fullmatch(text)
    return m.group(1) if m else None


def eval_expr(
    expression: Any,
    context: dict[str, Any],
    *,
    repo_root: Path | None = None,
    resolve_hash_files: bool = False,
) -> Any:
    """Symbolically evaluate a GitHub Actions expression or template with 3-valued logic."""
    if not isinstance(expression, str):
        return expression
    text = expression.strip()
    if not text:
        return ""

    # Template interpolation: "foo-${{ a }}-${{ b }}"
    parts = _split_expr(text)
    if len(parts) > 3 or (len(parts) == 3 and (parts[0] or parts[2])):
        out: list[str] = []
        for i, part in enumerate(parts):
            if i % 2 == 0:
                out.append(part)
                continue
            val = eval_expr(
                part,
                context,
                repo_root=repo_root,
                resolve_hash_files=resolve_hash_files,
            )
            out.append(_gha_str(val))
        return "".join(out)

    stripped = _strip_expr(text)
    if stripped is not None:
        text = stripped

    return _eval_bare_expr(
        text,
        context,
        repo_root=repo_root,
        resolve_hash_files=resolve_hash_files,
    )


def eval_template(
    value: Any,
    context: dict[str, Any],
    *,
    repo_root: Path | None = None,
    resolve_hash_files: bool = False,
) -> Any:
    """Evaluate a YAML scalar value that is a literal unless it contains `${{ ... }}`."""
    if not isinstance(value, str):
        return value
    if gh_expressions.OPEN not in value:
        return value
    try:
        return eval_expr(
            value,
            context,
            repo_root=repo_root,
            resolve_hash_files=resolve_hash_files,
        )
    except Exception:
        return Unknown(value[:60])


def eval_bool(
    expression: Any,
    context: dict[str, Any],
    *,
    repo_root: Path | None = None,
    resolve_hash_files: bool = False,
) -> Tri:
    """Evaluate a GitHub Actions `if:` or `save-if:` condition to Tri(TRUE/FALSE/MAYBE)."""
    if isinstance(expression, bool):
        return Tri.TRUE if expression else Tri.FALSE
    if expression is None:
        return Tri.TRUE
    if not isinstance(expression, str):
        return to_tri(expression)
    text = expression.strip()
    if not text:
        return Tri.TRUE
    if text.lower() == "true":
        return Tri.TRUE
    if text.lower() == "false":
        return Tri.FALSE
    try:
        val = eval_expr(
            text,
            context,
            repo_root=repo_root,
            resolve_hash_files=resolve_hash_files,
        )
    except Exception:
        return Tri.MAYBE
    return to_tri(val)


def _lookup_path(root: Any, dotted: str) -> Any:
    """Resolve a dotted path (supporting `.*` filter and SymbolicDict)."""
    parts = dotted.split(".")
    values: list[Any] = [root]
    filtered = False
    for idx, part in enumerate(parts):
        if part == "*":
            filtered = True
            next_vals: list[Any] = []
            for v in values:
                if isinstance(v, Unknown):
                    return Unknown(dotted)
                if isinstance(v, list):
                    next_vals.extend(v)
                elif isinstance(v, dict):
                    next_vals.extend(v.values())
            values = next_vals
            continue
        next_vals = []
        for v in values:
            if isinstance(v, Unknown):
                next_vals.append(Unknown(f"{v.label}.{part}"))
            elif isinstance(v, SymbolicDict):
                next_vals.append(v.get_symbolic(part))
            elif isinstance(v, dict):
                if part in v:
                    next_vals.append(v[part])
                else:
                    next_vals.append(None)
            else:
                next_vals.append(None)
        values = next_vals
    if filtered:
        return [v for v in values if v is not None]
    return values[0]


def _eval_bare_expr(
    text: str,
    context: dict[str, Any],
    *,
    repo_root: Path | None = None,
    resolve_hash_files: bool = False,
) -> Any:
    tokens = _tokenize(text)
    if not tokens:
        return ""

    pos = [0]
    skipped = [0]

    def peek() -> str | None:
        return tokens[pos[0]] if pos[0] < len(tokens) else None

    def take() -> str:
        pos[0] += 1
        return tokens[pos[0] - 1]

    def parse_args() -> list[Any]:
        args: list[Any] = []
        if peek() == ")":
            take()
            return args
        args.append(either())
        while peek() == ",":
            take()
            args.append(either())
        if take() != ")":
            raise ValueError("unbalanced parentheses")
        return args

    def primary() -> Any:
        val = atom()
        while peek() in ("[", "."):
            if peek() == ".":
                take()
                prop = take()
                if isinstance(val, Unknown):
                    val = Unknown(f"{val.label}.{prop}")
                elif isinstance(val, SymbolicDict):
                    val = val.get_symbolic(prop)
                elif isinstance(val, dict):
                    val = val.get(prop)
                else:
                    val = None
                continue
            take()
            index = either()
            if take() != "]":
                raise ValueError("unbalanced brackets")
            if isinstance(val, Unknown) or isinstance(index, Unknown):
                val = Unknown(f"{val}[{index}]")
            elif isinstance(val, list) and isinstance(index, (int, float)):
                i = int(index)
                val = val[i] if 0 <= i < len(val) else None
            elif isinstance(val, SymbolicDict):
                val = val.get_symbolic(str(index))
            elif isinstance(val, dict):
                val = val.get(str(index))
            else:
                val = None
        return val

    def atom() -> Any:
        tok = take()
        if tok == "(":
            val = either()
            if take() != ")":
                raise ValueError("unbalanced parentheses")
            return val
        if tok == "!":
            operand_val = primary()
            t = to_tri(operand_val)
            if t is Tri.MAYBE:
                return Unknown(f"!{operand_val}")
            return t is Tri.FALSE
        if tok.startswith("'"):
            return tok[1:-1].replace("''", "'")
        if tok in ("true", "false"):
            return tok == "true"
        if tok == "null":
            return None
        if tok[0].isdigit():
            return float(tok)

        # Function calls
        if peek() == "(":
            take()
            args = parse_args()
            if skipped[0]:
                return None
            return _eval_func(
                tok,
                args,
                context,
                repo_root=repo_root,
                resolve_hash_files=resolve_hash_files,
            )

        return _lookup_path(context, tok)

    def comparison() -> Any:
        left = primary()
        while peek() in ("==", "!=", ">", "<", ">=", "<="):
            op = take()
            right = primary()
            if isinstance(left, Unknown) or isinstance(right, Unknown):
                left = Unknown(f"({left} {op} {right})")
                continue
            if op in ("==", "!="):
                if any(
                    isinstance(side, (int, float)) and not isinstance(side, bool)
                    for side in (left, right)
                ):
                    eq = _gha_num(left) == _gha_num(right)
                else:
                    # GHA string comparisons are case-insensitive; exact match handles normal usage.
                    eq = _gha_str(left).lower() == _gha_str(right).lower()
                left = eq if op == "==" else not eq
            else:
                a, b = _gha_num(left), _gha_num(right)
                left = {">": a > b, "<": a < b, ">=": a >= b, "<=": a <= b}[op]
        return left

    def eval_operand(fn: Any, skip: bool) -> Any:
        skipped[0] += 1 if skip else 0
        try:
            return fn()
        finally:
            skipped[0] -= 1 if skip else 0

    def both() -> Any:
        left = comparison()
        while peek() == "&&":
            take()
            lt = to_tri(left)
            if lt is Tri.FALSE:
                # Short-circuit: FALSE && anything == left (falsy)
                eval_operand(comparison, True)
                continue
            right = eval_operand(comparison, False)
            rt = to_tri(right)
            if lt is Tri.TRUE:
                left = right
            else:
                # lt is MAYBE
                if rt is Tri.FALSE:
                    left = False
                else:
                    left = Unknown(f"({left} && {right})")
        return left

    def either() -> Any:
        left = both()
        while peek() == "||":
            take()
            lt = to_tri(left)
            if lt is Tri.TRUE:
                # Short-circuit: TRUE || anything == left (truthy)
                eval_operand(both, True)
                continue
            right = eval_operand(both, False)
            rt = to_tri(right)
            if lt is Tri.FALSE:
                left = right
            else:
                # lt is MAYBE
                if rt is Tri.TRUE:
                    left = right
                else:
                    left = Unknown(f"({left} || {right})")
        return left

    result = either()
    if pos[0] != len(tokens):
        raise ValueError(f"trailing tokens {tokens[pos[0]:]}")
    return result


def _eval_func(
    name: str,
    args: list[Any],
    context: dict[str, Any],
    *,
    repo_root: Path | None,
    resolve_hash_files: bool,
) -> Any:
    lname = name.lower()
    if lname == "always":
        return True
    if lname == "cancelled":
        return bool(context.get("__cancelled__", False))
    if lname == "failure":
        return context.get("__failure__", False)
    if lname == "success":
        return context.get("__success__", True)

    if lname == "fromjson":
        if not args or is_unknown(args[0]):
            return Unknown(f"fromJSON({args[0] if args else ''})")
        raw = _gha_str(args[0])
        if not raw:
            return None
        try:
            return json.loads(raw)
        except Exception:
            return Unknown(f"fromJSON({raw[:30]})")

    if lname == "tojson":
        if not args or is_unknown(args[0]) or isinstance(args[0], SymbolicDict):
            return Unknown("toJSON(...)")
        try:
            return json.dumps(args[0])
        except TypeError:
            return Unknown("toJSON(...)")

    if lname == "join":
        if not args or is_unknown(args[0]):
            return Unknown("join(...)")
        sep = "," if len(args) < 2 else _gha_str(args[1])
        val = args[0]
        if isinstance(val, list):
            return sep.join(_gha_str(x) for x in val)
        return _gha_str(val)

    if lname == "format":
        if not args:
            return ""
        tmpl = _gha_str(args[0])
        # Unescape {{ and }} per GitHub Actions format() rules
        sentinel_l, sentinel_r = "\x00L\x00", "\x00R\x00"
        tmpl = tmpl.replace("{{", sentinel_l).replace("}}", sentinel_r)
        for idx, arg in enumerate(args[1:]):
            tmpl = tmpl.replace("{" + str(idx) + "}", _gha_str(arg))
        return tmpl.replace(sentinel_l, "{").replace(sentinel_r, "}")

    if lname in ("startswith", "endswith", "contains"):
        if len(args) < 2:
            return False
        hay, needle = args[0], args[1]
        if is_unknown(hay) or is_unknown(needle):
            return Unknown(f"{name}({hay}, {needle})")
        n_str = _gha_str(needle).lower()
        if lname == "contains" and isinstance(hay, list):
            if any(is_unknown(item) for item in hay):
                if any(not is_unknown(item) and _gha_str(item).lower() == n_str for item in hay):
                    return True
                return Unknown(f"contains(list, {needle})")
            return any(_gha_str(item).lower() == n_str for item in hay)
        h_str = _gha_str(hay).lower()
        if lname == "startswith":
            return h_str.startswith(n_str)
        if lname == "endswith":
            return h_str.endswith(n_str)
        return n_str in h_str

    if lname == "hashfiles":
        if any(is_unknown(a) for a in args):
            return Unknown(f"hashFiles({','.join(_gha_str(a) for a in args)})")
        patterns = [_gha_str(a) for a in args]
        if resolve_hash_files and repo_root is not None:
            digest = compute_hash_files(patterns, repo_root)
            if digest:
                return digest
        return f"<hashFiles({','.join(patterns)})>"

    return Unknown(f"{name}({','.join(_gha_str(a) for a in args)})")


# ---------------------------------------------------------------------------
# Trigger matching (branches / tags / event filters)
# ---------------------------------------------------------------------------

def _glob_to_regex(pattern: str) -> re.Pattern[str]:
    """Convert a GitHub Actions branch/tag glob (supporting **, *, ?) to regex."""
    out = ["^"]
    i = 0
    n = len(pattern)
    while i < n:
        ch = pattern[i]
        if ch == "*":
            if i + 1 < n and pattern[i + 1] == "*":
                if i + 2 < n and pattern[i + 2] == "/":
                    out.append("(?:.*/)?")
                    i += 3
                else:
                    out.append(".*")
                    i += 2
            else:
                out.append("[^/]*")
                i += 1
        elif ch == "?":
            out.append("[^/]")
            i += 1
        else:
            out.append(re.escape(ch))
            i += 1
    out.append("$")
    return re.compile("".join(out))


def _matches_ref_filters(name: str, patterns: list[str] | None, ignore: list[str] | None) -> bool:
    if patterns:
        matched = False
        for raw in patterns:
            pat = str(raw)
            if pat.startswith("!"):
                if _glob_to_regex(pat[1:]).match(name):
                    matched = False
            else:
                if _glob_to_regex(pat).match(name):
                    matched = True
        if not matched:
            return False
    if ignore:
        for raw in ignore:
            pat = str(raw)
            if not pat.startswith("!") and _glob_to_regex(pat).match(name):
                return False
    return True


def _workflow_on_block(doc: dict[str, Any]) -> Any:
    if "on" in doc:
        return doc["on"]
    # YAML 1.1 SafeLoader parses unquoted `on:` as boolean True
    if True in doc:
        return doc[True]
    return {}


def workflow_triggers_on(doc: dict[str, Any], scenario: "Scenario") -> tuple[bool, str]:
    """Check whether a workflow's `on:` trigger matches `scenario`."""
    on_block = _workflow_on_block(doc)
    event = scenario.event_name
    if isinstance(on_block, str):
        return (on_block == event, f"on={on_block}")
    if isinstance(on_block, list):
        return (event in on_block, f"on={on_block}")
    if not isinstance(on_block, dict):
        return (False, "no on: block")
    if event not in on_block:
        return (False, f"event {event!r} not in {sorted(str(k) for k in on_block)}")

    cfg = on_block[event]
    if cfg is None or not isinstance(cfg, dict):
        return (True, f"event {event!r} matches (unfiltered)")

    if event == "push":
        if scenario.ref.startswith("refs/tags/"):
            tag = scenario.ref[len("refs/tags/"):]
            if "tags" in cfg or "tags-ignore" in cfg:
                ok = _matches_ref_filters(tag, cfg.get("tags"), cfg.get("tags-ignore"))
                return (ok, f"push tag {tag!r}")
            if "branches" in cfg or "branches-ignore" in cfg:
                return (False, f"push trigger has branch filter only, ref is tag {tag!r}")
            return (True, f"push tag {tag!r} (unfiltered)")
        branch = scenario.ref_name
        if "branches" in cfg or "branches-ignore" in cfg:
            ok = _matches_ref_filters(branch, cfg.get("branches"), cfg.get("branches-ignore"))
            return (ok, f"push branch {branch!r}")
        if "tags" in cfg and "branches" not in cfg:
            return (False, f"push trigger has tag filter only, ref is branch {branch!r}")
        return (True, f"push branch {branch!r} (unfiltered)")

    if event in ("pull_request", "pull_request_target"):
        base = scenario.base_ref or "main"
        if "branches" in cfg or "branches-ignore" in cfg:
            ok = _matches_ref_filters(base, cfg.get("branches"), cfg.get("branches-ignore"))
            return (ok, f"pr base {base!r}")
        return (True, f"pr base {base!r} (unfiltered)")

    return (True, f"event {event!r} matches")


def extract_input_defaults(doc: dict[str, Any], event_name: str) -> dict[str, Any]:
    on_block = _workflow_on_block(doc)
    if not isinstance(on_block, dict):
        return {}
    cfg = on_block.get(event_name)
    if not isinstance(cfg, dict):
        return {}
    raw_inputs = cfg.get("inputs")
    if not isinstance(raw_inputs, dict):
        return {}
    defaults: dict[str, Any] = {}
    for k, spec in raw_inputs.items():
        if isinstance(spec, dict) and "default" in spec:
            defaults[str(k)] = spec["default"]
        elif isinstance(spec, dict) and spec.get("type") == "boolean":
            defaults[str(k)] = False
        else:
            defaults[str(k)] = ""
    return defaults


# ---------------------------------------------------------------------------
# Scenario & Trace Data Models
# ---------------------------------------------------------------------------

@dataclass
class Scenario:
    name: str
    event_name: str
    ref: str
    ref_name: str = ""
    base_ref: str = ""
    head_ref: str = ""
    repository: str = "manaflow-ai/cmux"
    repository_owner: str = "manaflow-ai"
    repository_id: str = "1144115288"
    sha: str = "0" * 40
    run_attempt: str = "1"
    run_id: str = "1"
    schedule: str = ""
    inputs: dict[str, Any] = field(default_factory=dict)
    vars: dict[str, Any] = field(default_factory=dict)
    needs_outputs: dict[str, dict[str, Any]] = field(default_factory=dict)
    runner_os: str = ""
    runner_arch: str = ""
    is_warm_path: bool = False
    target_workflows: tuple[str, ...] = ()
    audit_enabled: bool = True

    def __post_init__(self) -> None:
        if not self.ref_name:
            if self.ref.startswith("refs/heads/"):
                self.ref_name = self.ref[len("refs/heads/"):]
            elif self.ref.startswith("refs/tags/"):
                self.ref_name = self.ref[len("refs/tags/"):]
            else:
                self.ref_name = self.ref

    @property
    def ref_type(self) -> str:
        return "tag" if self.ref.startswith("refs/tags/") else "branch"

    def to_context(self, doc: dict[str, Any], extra_inputs: dict[str, Any] | None = None) -> dict[str, Any]:
        merged_inputs = extract_input_defaults(doc, self.event_name)
        merged_inputs.update(self.inputs)
        if extra_inputs:
            merged_inputs.update(extra_inputs)

        default_vars = {
            "CI_CACHE_BACKEND": "r2",
            "RUNNER_POOLS": json.dumps({
                "macos_15": "mac-std",
                "linux_32": "ubuntu-24.04",
            }),
        }
        default_vars.update(self.vars)

        runner_ctx: dict[str, Any] = SymbolicDict("runner")
        if self.runner_os:
            runner_ctx["os"] = self.runner_os
        if self.runner_arch:
            runner_ctx["arch"] = self.runner_arch

        github_event: dict[str, Any] = {}
        if self.schedule:
            github_event["schedule"] = self.schedule
        if self.event_name in ("pull_request", "pull_request_target"):
            github_event["pull_request"] = {
                "draft": False,
                "base": {"ref": self.base_ref or "feat-cmux-next"},
                "head": {
                    "ref": self.head_ref or "lane/example",
                    "repo": {"full_name": self.repository},
                },
                "labels": [],
            }

        return {
            "github": {
                "event_name": self.event_name,
                "ref": self.ref,
                "ref_name": self.ref_name,
                "ref_type": self.ref_type,
                "base_ref": self.base_ref,
                "head_ref": self.head_ref,
                "repository": self.repository,
                "repository_owner": self.repository_owner,
                "repository_id": self.repository_id,
                "sha": self.sha,
                "run_attempt": self.run_attempt,
                "run_id": self.run_id,
                "token": "ghs_symbolic",
                "event": github_event,
            },
            "inputs": merged_inputs,
            "vars": default_vars,
            "env": dict(doc.get("env") or {}) if isinstance(doc.get("env"), dict) else {},
            "secrets": SymbolicDict("secrets"),
            "runner": runner_ctx,
            "matrix": SymbolicDict("matrix"),
            "needs": {},
            "steps": {},
            "__success__": True,
            "__failure__": False,
            "__cancelled__": False,
        }


@dataclass
class StepTrace:
    index: int
    step_id: str
    name: str
    status: ExecStatus
    uses: str
    if_expr: str
    raw_step: dict[str, Any] = field(repr=False)
    step_context: dict[str, Any] = field(default_factory=dict, repr=False)


@dataclass
class JobTrace:
    job_id: str
    workflow: str
    status: ExecStatus
    needs: list[str]
    if_expr: str
    uses_reusable: str
    steps: list[StepTrace] = field(default_factory=list)
    called_jobs: list["JobTrace"] = field(default_factory=list)


@dataclass
class WorkflowSimulation:
    workflow: str
    scenario: str
    triggered: bool
    trigger_reason: str
    jobs: list[JobTrace]
    elapsed_ms: float


# ---------------------------------------------------------------------------
# Symbolic Workflow Path Tracer (`simulate`)
# ---------------------------------------------------------------------------

def _topo_order(jobs: dict[str, Any]) -> list[str]:
    visited: set[str] = set()
    visiting: set[str] = set()
    order: list[str] = []

    def visit(jid: str) -> None:
        if jid in visited or jid in visiting:
            return
        visiting.add(jid)
        jdef = jobs.get(jid)
        if isinstance(jdef, dict):
            needs = jdef.get("needs") or []
            if isinstance(needs, str):
                needs = [needs]
            for dep in needs:
                if dep in jobs:
                    visit(dep)
        visiting.remove(jid)
        visited.add(jid)
        order.append(jid)

    for jid in jobs:
        visit(jid)
    return order


def _normalize_needs(raw: Any) -> list[str]:
    if not raw:
        return []
    if isinstance(raw, str):
        return [raw]
    if isinstance(raw, list):
        return [str(x) for x in raw]
    return []


def _is_interesting_step(step: dict[str, Any], is_warm_path: bool) -> bool:
    """Fast check for whether a step can read/write a cache or perform a cold wipe."""
    uses = step.get("uses")
    if isinstance(uses, str) and (
        uses.startswith("Swatinem/rust-cache")
        or uses.startswith("actions/cache")
        or uses.startswith("WarpBuilds/cache")
        or uses in (
            "./.github/actions/cache-restore",
            "./.github/actions/cache-restore-r2",
            "./.github/actions/cache-save",
        )
    ):
        return True
    run_cmd = step.get("run")
    if isinstance(run_cmd, str) and "r2-cache.sh" in run_cmd:
        return True
    if is_warm_path:
        sname = step.get("name")
        if isinstance(sname, str) and _COLD_WIPE_NAME_RE.search(sname):
            return True
        if isinstance(run_cmd, str) and _COLD_WIPE_RUN_RE.search(run_cmd):
            return True
    return False


def _simulate_doc(
    doc: dict[str, Any],
    workflow_rel: str,
    scenario: Scenario,
    *,
    repo_root: Path,
    expand_reusable: bool = True,
    resolve_hash_files: bool = False,
    interesting_steps_only: bool = False,
    caller_inputs: dict[str, Any] | None = None,
    caller_status: ExecStatus = ExecStatus.RUNS,
    depth: int = 0,
    is_reusable_call: bool = False,
) -> list[JobTrace]:
    jobs = doc.get("jobs")
    if not isinstance(jobs, dict):
        return []

    base_ctx = scenario.to_context(doc, extra_inputs=caller_inputs)
    if is_reusable_call:
        call_defaults = extract_input_defaults(doc, "workflow_call")
        merged = dict(call_defaults)
        if caller_inputs:
            merged.update(caller_inputs)
        base_ctx["inputs"] = merged
        # Infer matrix target hints when a caller passes a concrete or named target_set
        ts_val = str(merged.get("target_set") or "").lower()
        if ts_val:
            if (
                ts_val == "linux"
                or "linux_target_set" in ts_val
                or ("linux" in ts_val and "darwin" not in ts_val and "macos" not in ts_val)
            ):
                base_ctx["matrix"]["darwin_on_linux"] = False
                base_ctx["matrix"]["cross"] = True
            elif "darwin" in ts_val or "macos" in ts_val:
                base_ctx["matrix"]["darwin_on_linux"] = True
                base_ctx["matrix"]["cross"] = False

    job_statuses: dict[str, ExecStatus] = {}
    traces: list[JobTrace] = []

    for jid in _topo_order(jobs):
        jdef = jobs.get(jid)
        if not isinstance(jdef, dict):
            continue
        needs = _normalize_needs(jdef.get("needs"))
        raw_if = jdef.get("if")
        if_str = "" if raw_if is None else str(raw_if)

        # Build job-scoped needs context
        needs_ctx: dict[str, Any] = {}
        any_need_skipped = False
        any_need_conditional = False
        for dep in needs:
            dep_status = job_statuses.get(dep, ExecStatus.CONDITIONAL)
            if dep_status is ExecStatus.SKIPPED:
                any_need_skipped = True
                needs_ctx[dep] = {"result": "skipped", "outputs": {}}
            elif dep_status is ExecStatus.RUNS:
                out_map = SymbolicDict(f"needs.{dep}.outputs")
                if dep in scenario.needs_outputs:
                    out_map.update(scenario.needs_outputs[dep])
                needs_ctx[dep] = {"result": "success", "outputs": out_map}
            else:
                any_need_conditional = True
                out_map = SymbolicDict(f"needs.{dep}.outputs")
                if dep in scenario.needs_outputs:
                    out_map.update(scenario.needs_outputs[dep])
                needs_ctx[dep] = {
                    "result": Unknown(f"needs.{dep}.result"),
                    "outputs": out_map,
                }

        job_ctx = dict(base_ctx)
        job_ctx["needs"] = needs_ctx
        # Merge job env lazily (skip giant non-routing hooks like BASH_ENV in fast audit mode)
        if isinstance(jdef.get("env"), dict) and jdef["env"]:
            merged_env = dict(base_ctx.get("env") or {})
            for ek, ev in jdef["env"].items():
                ks = str(ek)
                if interesting_steps_only and ks == "BASH_ENV":
                    continue
                if isinstance(ev, str) and gh_expressions.OPEN in ev:
                    if interesting_steps_only and ks != "CI_CACHE_R2_NAMESPACE" and f"env.{ks}" not in if_str:
                        merged_env[ks] = ev
                    else:
                        merged_env[ks] = eval_template(
                            ev,
                            job_ctx,
                            repo_root=repo_root,
                            resolve_hash_files=resolve_hash_files,
                        )
                else:
                    merged_env[ks] = ev
            job_ctx["env"] = merged_env

        # Apply GHA implicit success() semantics
        explicit_status = has_status_function(if_str) if if_str else False
        if any_need_skipped:
            job_ctx["__success__"] = False
        elif any_need_conditional:
            job_ctx["__success__"] = Unknown("success()")
        else:
            job_ctx["__success__"] = True

        if not explicit_status and any_need_skipped:
            job_tri = Tri.FALSE
        else:
            cond_tri = eval_bool(
                raw_if,
                job_ctx,
                repo_root=repo_root,
                resolve_hash_files=resolve_hash_files,
            )
            if not explicit_status and any_need_conditional:
                job_tri = cond_tri & Tri.MAYBE
            else:
                job_tri = cond_tri

        job_tri = job_tri & caller_status.to_tri()
        status = ExecStatus.from_tri(job_tri)
        job_statuses[jid] = status

        uses_reusable = str(jdef.get("uses") or "")
        step_traces: list[StepTrace] = []
        called_jobs: list[JobTrace] = []

        if status.is_reachable() and uses_reusable.startswith("./.github/workflows/") and expand_reusable and depth < 4:
            callee_path = repo_root / uses_reusable[2:]
            if callee_path.is_file():
                callee_doc = load_workflow(callee_path)
                raw_with = jdef.get("with") or {}
                eval_with: dict[str, Any] = {}
                if isinstance(raw_with, dict):
                    for wk, wv in raw_with.items():
                        eval_with[str(wk)] = eval_template(
                            wv,
                            job_ctx,
                            repo_root=repo_root,
                            resolve_hash_files=resolve_hash_files,
                        )
                called_jobs = _simulate_doc(
                    callee_doc,
                    uses_reusable[2:],
                    scenario,
                    repo_root=repo_root,
                    expand_reusable=expand_reusable,
                    resolve_hash_files=resolve_hash_files,
                    interesting_steps_only=interesting_steps_only,
                    caller_inputs=eval_with,
                    caller_status=status,
                    depth=depth + 1,
                    is_reusable_call=True,
                )

        raw_steps = jdef.get("steps")
        if status.is_reachable() and isinstance(raw_steps, list):
            steps_ctx: dict[str, Any] = {}
            job_ctx["steps"] = steps_ctx
            job_ctx["__success__"] = True
            static_if_cache: dict[str, Tri] = {}
            for idx, step in enumerate(raw_steps):
                if not isinstance(step, dict):
                    continue
                sid = str(step.get("id") or "")
                interesting = _is_interesting_step(step, scenario.is_warm_path)
                if interesting_steps_only and not interesting:
                    # Only record step id as reachable/conditional if it has an id, skipping full eval when safe
                    if sid:
                        s_raw_if = step.get("if")
                        if s_raw_if is None:
                            steps_ctx[sid] = {
                                "outcome": Unknown(f"steps.{sid}.outcome"),
                                "conclusion": Unknown(f"steps.{sid}.conclusion"),
                                "outputs": SymbolicDict(f"steps.{sid}.outputs"),
                            }
                        else:
                            s_if_str = str(s_raw_if)
                            if "steps." not in s_if_str and "env." not in s_if_str and s_if_str in static_if_cache:
                                s_tri = static_if_cache[s_if_str]
                            else:
                                s_tri = eval_bool(
                                    s_raw_if,
                                    job_ctx,
                                    repo_root=repo_root,
                                    resolve_hash_files=resolve_hash_files,
                                )
                                if "steps." not in s_if_str and "env." not in s_if_str:
                                    static_if_cache[s_if_str] = s_tri
                            if s_tri is Tri.FALSE:
                                steps_ctx[sid] = {"outcome": "skipped", "conclusion": "skipped", "outputs": {}}
                            else:
                                steps_ctx[sid] = {
                                    "outcome": Unknown(f"steps.{sid}.outcome"),
                                    "conclusion": Unknown(f"steps.{sid}.conclusion"),
                                    "outputs": SymbolicDict(f"steps.{sid}.outputs"),
                                }
                    continue

                sname = str(step.get("name") or step.get("uses") or f"step-{idx + 1}")
                suses = str(step.get("uses") or "")
                s_raw_if = step.get("if")
                s_if_str = "" if s_raw_if is None else str(s_raw_if)

                # Only allocate a step_ctx copy if step defines env we need
                raw_s_env = step.get("env")
                if isinstance(raw_s_env, dict) and ("env." in s_if_str or "CI_CACHE_R2_NAMESPACE" in raw_s_env):
                    step_ctx = dict(job_ctx)
                    s_env = dict(job_ctx.get("env") or {})
                    for ek, ev in raw_s_env.items():
                        ks = str(ek)
                        if interesting_steps_only and ks != "CI_CACHE_R2_NAMESPACE" and f"env.{ks}" not in s_if_str:
                            continue
                        if isinstance(ev, str) and gh_expressions.OPEN in ev:
                            s_env[ks] = eval_template(
                                ev,
                                step_ctx,
                                repo_root=repo_root,
                                resolve_hash_files=resolve_hash_files,
                            )
                        else:
                            s_env[ks] = ev
                    step_ctx["env"] = s_env
                else:
                    step_ctx = job_ctx

                if not s_if_str:
                    s_tri = Tri.TRUE
                elif "steps." not in s_if_str and "env." not in s_if_str and s_if_str in static_if_cache:
                    s_tri = static_if_cache[s_if_str]
                else:
                    s_tri = eval_bool(
                        s_raw_if,
                        step_ctx,
                        repo_root=repo_root,
                        resolve_hash_files=resolve_hash_files,
                    )
                    if "steps." not in s_if_str and "env." not in s_if_str:
                        static_if_cache[s_if_str] = s_tri
                s_status = ExecStatus.from_tri(status.to_tri() & s_tri)

                if sid:
                    if s_status is ExecStatus.SKIPPED:
                        steps_ctx[sid] = {"outcome": "skipped", "conclusion": "skipped", "outputs": {}}
                    else:
                        steps_ctx[sid] = {
                            "outcome": Unknown(f"steps.{sid}.outcome"),
                            "conclusion": Unknown(f"steps.{sid}.conclusion"),
                            "outputs": SymbolicDict(f"steps.{sid}.outputs"),
                        }

                step_traces.append(
                    StepTrace(
                        index=idx,
                        step_id=sid,
                        name=sname,
                        status=s_status,
                        uses=suses,
                        if_expr=s_if_str,
                        raw_step=step,
                        step_context=step_ctx if step_ctx is not job_ctx else dict(job_ctx),
                    )
                )

        traces.append(
            JobTrace(
                job_id=jid,
                workflow=workflow_rel,
                status=status,
                needs=needs,
                if_expr=if_str,
                uses_reusable=uses_reusable,
                steps=step_traces,
                called_jobs=called_jobs,
            )
        )

    return traces


def simulate_workflow(
    workflow_path: Path,
    scenario: Scenario,
    *,
    repo_root: Path | None = None,
    expand_reusable: bool = True,
    resolve_hash_files: bool = False,
    interesting_steps_only: bool = False,
) -> WorkflowSimulation:
    """Symbolically simulate a workflow under a given Scenario."""
    t0 = time.perf_counter()
    root = (repo_root or ROOT).resolve()
    wf_resolved = workflow_path.resolve()
    try:
        wf_rel = wf_resolved.relative_to(root).as_posix()
    except ValueError:
        wf_rel = wf_resolved.name

    doc = load_workflow(wf_resolved)
    triggered, reason = workflow_triggers_on(doc, scenario)
    if not triggered:
        return WorkflowSimulation(
            workflow=wf_rel,
            scenario=scenario.name,
            triggered=False,
            trigger_reason=reason,
            jobs=[],
            elapsed_ms=(time.perf_counter() - t0) * 1000.0,
        )

    jobs = _simulate_doc(
        doc,
        wf_rel,
        scenario,
        repo_root=root,
        expand_reusable=expand_reusable,
        resolve_hash_files=resolve_hash_files,
        interesting_steps_only=interesting_steps_only,
    )
    return WorkflowSimulation(
        workflow=wf_rel,
        scenario=scenario.name,
        triggered=True,
        trigger_reason=reason,
        jobs=jobs,
        elapsed_ms=(time.perf_counter() - t0) * 1000.0,
    )


# ---------------------------------------------------------------------------
# Cache Operation & Cold-Wipe Extraction + Reachability Audit (`audit-caches`)
# ---------------------------------------------------------------------------

@dataclass
class CacheOp:
    workflow: str
    job_path: str
    step_name: str
    scenario: str
    event_name: str
    ref: str
    base_ref: str
    op: str  # "read" or "write"
    backend: str  # "github", "r2", "warp", "local"
    action: str
    key: str
    restore_keys: list[str]
    path: str
    reachability: ExecStatus
    save_if: Tri | None = None
    shared_key: str = ""
    workspaces: str = ""
    r2_namespace: str = ""


@dataclass
class ColdWipe:
    workflow: str
    job_path: str
    step_name: str
    scenario: str
    ref: str
    reachability: ExecStatus
    reason: str


@dataclass
class AuditFinding:
    kind: str  # "UNREACHABLE_CACHE_WRITER" or "COLD_WIPE_ON_WARM_PATH"
    workflow: str
    job_path: str
    step_name: str
    scenario: str
    ref: str
    backend: str
    key: str
    reachability: str
    detail: str
    writers_blocked_by_branch_scope: list[str] = field(default_factory=list)

    def fingerprint(self) -> tuple[str, str, str, str, str]:
        return (self.kind, self.workflow, self.job_path, self.step_name, self.scenario)


@dataclass
class AuditReport:
    workflows: list[str]
    scenarios: list[str]
    readers: list[CacheOp]
    writers: list[CacheOp]
    cold_wipes: list[ColdWipe]
    findings: list[AuditFinding]
    elapsed_ms: float


_R2_CACHE_CMD = re.compile(
    r"(?:scripts/ci/r2-cache\.sh)\s+(restore|save)\s+([^\n;|&]+)"
)
_COLD_WIPE_NAME_RE = re.compile(
    r"(?i)\b(?:start\s+release\s+deriveddata\s+empty|"
    r"(?:wipe|clear|clean|purge|reset)\s+(?:release\s+)?(?:derived\s*data|cargo\s+target|target/?))"
)
_COLD_WIPE_RUN_RE = re.compile(
    r"(?i)(?:app-start-release-derived-data-empty\.sh|"
    r"clear-dirs\.sh\s+[^\n]*build-universal|"
    r"\brm\s+-[^\n]*r[^\n]*\s+[^\n]*DerivedData\b|"
    r"\bcargo\s+clean\b)"
)
_GUARDED_HIT_WIPE_RE = re.compile(r'if\s+\[\[?\s*"?\$[A-Z0-9_]*HIT"?\s*==\s*true')


def _iter_reachable_job_steps(
    jobs: list[JobTrace],
    prefix: str = "",
) -> list[tuple[str, JobTrace, StepTrace]]:
    out: list[tuple[str, JobTrace, StepTrace]] = []
    for job in jobs:
        if not job.status.is_reachable():
            continue
        jpath = f"{prefix}/{job.job_id}" if prefix else job.job_id
        for step in job.steps:
            if step.status.is_reachable():
                out.append((jpath, job, step))
        if job.called_jobs:
            out.extend(_iter_reachable_job_steps(job.called_jobs, prefix=jpath))
    return out


def _eval_str(
    val: Any,
    ctx: dict[str, Any],
    *,
    repo_root: Path,
    resolve_hash_files: bool,
) -> str:
    if val is None:
        return ""
    res = eval_template(val, ctx, repo_root=repo_root, resolve_hash_files=resolve_hash_files)
    return _gha_str(res).strip()


def _parse_restore_keys(
    raw: Any,
    ctx: dict[str, Any],
    *,
    repo_root: Path,
    resolve_hash_files: bool,
) -> list[str]:
    if not raw:
        return []
    text = _eval_str(raw, ctx, repo_root=repo_root, resolve_hash_files=resolve_hash_files)
    return [line.strip() for line in text.splitlines() if line.strip()]


def _normalize_backend(raw_backend: str) -> str:
    b = raw_backend.strip().lower()
    if b == "r2":
        return "r2"
    if b == "warp":
        return "warp"
    if b in ("", "github", "default"):
        return "github"
    if "<" in b:
        # Symbolic backend expression that didn't resolve to r2 defaults to github unless r2 appears
        return "r2" if "r2" in b else "github"
    return b


def extract_ops_and_wipes(
    sim: WorkflowSimulation,
    scenario: Scenario,
    *,
    repo_root: Path,
    resolve_hash_files: bool = False,
) -> tuple[list[CacheOp], list[CacheOp], list[ColdWipe]]:
    readers: list[CacheOp] = []
    writers: list[CacheOp] = []
    wipes: list[ColdWipe] = []

    if not sim.triggered:
        return readers, writers, wipes

    for jpath, job, step in _iter_reachable_job_steps(sim.jobs):
        ctx = step.step_context
        uses = step.uses
        with_map = step.raw_step.get("with")
        if not isinstance(with_map, dict):
            with_map = {}
        step_env = ctx.get("env") if isinstance(ctx.get("env"), dict) else {}
        r2_ns = str(step_env.get("CI_CACHE_R2_NAMESPACE") or "")

        # 1. Swatinem/rust-cache
        if uses.startswith("Swatinem/rust-cache"):
            provider = _normalize_backend(
                _eval_str(
                    with_map.get("cache-provider", "github"),
                    ctx,
                    repo_root=repo_root,
                    resolve_hash_files=resolve_hash_files,
                )
            )
            save_if_raw = with_map.get("save-if", True)
            save_if_tri = eval_bool(
                save_if_raw,
                ctx,
                repo_root=repo_root,
                resolve_hash_files=resolve_hash_files,
            )
            prefix_key = _eval_str(
                with_map.get("prefix-key", "v0-rust"),
                ctx,
                repo_root=repo_root,
                resolve_hash_files=resolve_hash_files,
            ) or "v0-rust"
            shared_key = _eval_str(
                with_map.get("shared-key", ""),
                ctx,
                repo_root=repo_root,
                resolve_hash_files=resolve_hash_files,
            )
            extra_key = _eval_str(
                with_map.get("key", ""),
                ctx,
                repo_root=repo_root,
                resolve_hash_files=resolve_hash_files,
            )
            workspaces = " ".join(str(with_map.get("workspaces") or "").split())
            key_parts = [p for p in (prefix_key, shared_key or workspaces or "default", extra_key) if p]
            key = "-".join(key_parts)
            restore_prefixes = [f"{prefix_key}-{shared_key or workspaces or 'default'}"]
            readers.append(
                CacheOp(
                    workflow=job.workflow,
                    job_path=jpath,
                    step_name=step.name,
                    scenario=scenario.name,
                    event_name=scenario.event_name,
                    ref=scenario.ref,
                    base_ref=scenario.base_ref,
                    op="read",
                    backend=provider,
                    action="Swatinem/rust-cache",
                    key=key,
                    restore_keys=restore_prefixes,
                    path=workspaces or "target",
                    reachability=step.status,
                    save_if=save_if_tri,
                    shared_key=shared_key,
                    workspaces=workspaces,
                )
            )
            if save_if_tri is not Tri.FALSE:
                writers.append(
                    CacheOp(
                        workflow=job.workflow,
                        job_path=jpath,
                        step_name=step.name,
                        scenario=scenario.name,
                        event_name=scenario.event_name,
                        ref=scenario.ref,
                        base_ref=scenario.base_ref,
                        op="write",
                        backend=provider,
                        action="Swatinem/rust-cache",
                        key=key,
                        restore_keys=[],
                        path=workspaces or "target",
                        reachability=ExecStatus.from_tri(step.status.to_tri() & save_if_tri),
                        save_if=save_if_tri,
                        shared_key=shared_key,
                        workspaces=workspaces,
                    )
                )

        # 2. actions/cache/restore, actions/cache/save, actions/cache
        elif uses.startswith("actions/cache"):
            key = _eval_str(with_map.get("key", ""), ctx, repo_root=repo_root, resolve_hash_files=resolve_hash_files)
            rkeys = _parse_restore_keys(
                with_map.get("restore-keys"),
                ctx,
                repo_root=repo_root,
                resolve_hash_files=resolve_hash_files,
            )
            cpath = _eval_str(with_map.get("path", ""), ctx, repo_root=repo_root, resolve_hash_files=resolve_hash_files)
            if uses.startswith("actions/cache/restore"):
                readers.append(
                    CacheOp(
                        workflow=job.workflow,
                        job_path=jpath,
                        step_name=step.name,
                        scenario=scenario.name,
                        event_name=scenario.event_name,
                        ref=scenario.ref,
                        base_ref=scenario.base_ref,
                        op="read",
                        backend="github",
                        action="actions/cache/restore",
                        key=key,
                        restore_keys=rkeys,
                        path=cpath,
                        reachability=step.status,
                    )
                )
            elif uses.startswith("actions/cache/save"):
                writers.append(
                    CacheOp(
                        workflow=job.workflow,
                        job_path=jpath,
                        step_name=step.name,
                        scenario=scenario.name,
                        event_name=scenario.event_name,
                        ref=scenario.ref,
                        base_ref=scenario.base_ref,
                        op="write",
                        backend="github",
                        action="actions/cache/save",
                        key=key,
                        restore_keys=[],
                        path=cpath,
                        reachability=step.status,
                    )
                )
            else:
                # Combined actions/cache@v*
                lookup_only = eval_bool(
                    with_map.get("lookup-only", False),
                    ctx,
                    repo_root=repo_root,
                    resolve_hash_files=resolve_hash_files,
                )
                readers.append(
                    CacheOp(
                        workflow=job.workflow,
                        job_path=jpath,
                        step_name=step.name,
                        scenario=scenario.name,
                        event_name=scenario.event_name,
                        ref=scenario.ref,
                        base_ref=scenario.base_ref,
                        op="read",
                        backend="github",
                        action="actions/cache",
                        key=key,
                        restore_keys=rkeys,
                        path=cpath,
                        reachability=step.status,
                        save_if=lookup_only.invert(),
                    )
                )
                if lookup_only is not Tri.TRUE:
                    writers.append(
                        CacheOp(
                            workflow=job.workflow,
                            job_path=jpath,
                            step_name=step.name,
                            scenario=scenario.name,
                            event_name=scenario.event_name,
                            ref=scenario.ref,
                            base_ref=scenario.base_ref,
                            op="write",
                            backend="github",
                            action="actions/cache",
                            key=key,
                            restore_keys=[],
                            path=cpath,
                            reachability=step.status,
                            save_if=lookup_only.invert(),
                        )
                    )

        # 3. Local composite actions: cache-restore, cache-restore-r2, cache-save
        elif uses in (
            "./.github/actions/cache-restore",
            "./.github/actions/cache-restore-r2",
            "./.github/actions/cache-save",
        ):
            if uses == "./.github/actions/cache-restore-r2":
                backend = "r2"
            else:
                backend = _normalize_backend(
                    _eval_str(
                        with_map.get("backend", ""),
                        ctx,
                        repo_root=repo_root,
                        resolve_hash_files=resolve_hash_files,
                    )
                )
            key = _eval_str(with_map.get("key", ""), ctx, repo_root=repo_root, resolve_hash_files=resolve_hash_files)
            rkeys = _parse_restore_keys(
                with_map.get("restore-keys"),
                ctx,
                repo_root=repo_root,
                resolve_hash_files=resolve_hash_files,
            )
            cpath = _eval_str(with_map.get("path", ""), ctx, repo_root=repo_root, resolve_hash_files=resolve_hash_files)
            op_kind = "write" if uses.endswith("cache-save") else "read"
            op = CacheOp(
                workflow=job.workflow,
                job_path=jpath,
                step_name=step.name,
                scenario=scenario.name,
                event_name=scenario.event_name,
                ref=scenario.ref,
                base_ref=scenario.base_ref,
                op=op_kind,
                backend=backend,
                action=uses,
                key=key,
                restore_keys=rkeys,
                path=cpath,
                reachability=step.status,
                r2_namespace=r2_ns,
            )
            if op_kind == "write":
                writers.append(op)
            else:
                readers.append(op)

        # 4. Direct scripts/ci/r2-cache.sh restore|save in `run:`
        run_cmd = step.raw_step.get("run")
        if isinstance(run_cmd, str) and "r2-cache.sh" in run_cmd:
            for match in _R2_CACHE_CMD.finditer(run_cmd):
                mode = match.group(1)
                arg_str = match.group(2).strip()
                try:
                    parts = shlex.split(arg_str)
                except ValueError:
                    parts = arg_str.split()
                if len(parts) >= 2:
                    cpath, key = parts[0], parts[1]
                    rkeys = parts[2:] if mode == "restore" else []
                    op = CacheOp(
                        workflow=job.workflow,
                        job_path=jpath,
                        step_name=step.name,
                        scenario=scenario.name,
                        event_name=scenario.event_name,
                        ref=scenario.ref,
                        base_ref=scenario.base_ref,
                        op="write" if mode == "save" else "read",
                        backend="r2",
                        action="r2-cache.sh",
                        key=key,
                        restore_keys=rkeys,
                        path=cpath,
                        reachability=step.status,
                        r2_namespace=r2_ns,
                    )
                    if mode == "save":
                        writers.append(op)
                    else:
                        readers.append(op)

        # 5. Cold-wipe detection on warm/RC paths
        if scenario.is_warm_path:
            # Skip teardown/failure-only steps
            if step.if_expr and ("always()" in step.if_expr or "failure()" in step.if_expr):
                continue
            reason = ""
            if _COLD_WIPE_NAME_RE.search(step.name):
                reason = f"step name matches cold-wipe pattern ({step.name!r})"
            elif isinstance(run_cmd, str) and _COLD_WIPE_RUN_RE.search(run_cmd):
                if not _GUARDED_HIT_WIPE_RE.search(run_cmd):
                    matched_frag = _COLD_WIPE_RUN_RE.search(run_cmd)
                    reason = f"run script wipes build cache ({matched_frag.group(0) if matched_frag else 'wipe'})"
            if reason:
                wipes.append(
                    ColdWipe(
                        workflow=job.workflow,
                        job_path=jpath,
                        step_name=step.name,
                        scenario=scenario.name,
                        ref=scenario.ref,
                        reachability=step.status,
                        reason=reason,
                    )
                )

    return readers, writers, wipes


def _static_prefix(key: str) -> str:
    """Return the static literal prefix before the first symbolic `<...>` or `$` placeholder."""
    idx_angle = key.find("<")
    idx_dollar = key.find("$")
    cut = len(key)
    if idx_angle != -1:
        cut = min(cut, idx_angle)
    if idx_dollar != -1:
        cut = min(cut, idx_dollar)
    return key[:cut].rstrip("-")


def _normalized_cache_path_tail(path: str) -> str:
    """Return the static trailing path suffix (after any leading `<...>` placeholder)."""
    p = path.strip()
    if not p:
        return ""
    idx = p.rfind(">")
    if idx != -1:
        p = p[idx + 1:]
    return p.lstrip("/").rstrip("/")


def _keys_compatible(reader: CacheOp, writer: CacheOp) -> bool:
    if reader.backend != writer.backend:
        return False

    # Swatinem/rust-cache: compare shared-key prefix or workspaces
    if reader.action == "Swatinem/rust-cache" and writer.action == "Swatinem/rust-cache":
        if reader.shared_key and writer.shared_key:
            rp, wp = _static_prefix(reader.shared_key), _static_prefix(writer.shared_key)
            if rp and wp:
                return rp.startswith(wp) or wp.startswith(rp)
            return reader.shared_key == writer.shared_key
        if reader.workspaces and writer.workspaces:
            return reader.workspaces == writer.workspaces

    # General key / restore-keys prefix matching
    w_key = writer.key
    w_pref = _static_prefix(w_key)
    candidates = [reader.key, *reader.restore_keys]
    for cand in candidates:
        if not cand:
            continue
        if cand == w_key:
            return True
        c_pref = _static_prefix(cand)
        if len(c_pref) >= 4 and len(w_pref) >= 4:
            if w_pref.startswith(c_pref) or c_pref.startswith(w_pref):
                return True

    # Dynamic-only keys (e.g. computed by a script into step outputs in a seed workflow):
    # match when both have no static key prefix and target the same non-trivial cache path suffix.
    if not w_pref and all(not _static_prefix(c) for c in candidates):
        r_tail = _normalized_cache_path_tail(reader.path)
        w_tail = _normalized_cache_path_tail(writer.path)
        if len(r_tail) >= 6 and r_tail == w_tail:
            return True
    return False


def _writer_visible_to_reader(
    reader: CacheOp,
    writer: CacheOp,
    *,
    default_branch: str = "refs/heads/main",
) -> bool:
    """Enforce GitHub Actions vs R2 cache branch-scoping rules.

    - R2 caches are branch-agnostic: any writer on any branch is visible to any reader.
    - GitHub Actions caches (`actions/cache*`, `Swatinem/rust-cache` with `cache-provider: github`)
      are strictly scoped to:
        1. the same branch (`writer.ref == reader.ref`),
        2. the repository default branch (`writer.ref == default_branch`), or
        3. for a `pull_request` reader, the PR's base branch (`refs/heads/<reader.base_ref>`).
      Crucially, `rc/*` CANNOT read `feat-cmux-next`'s GitHub cache!
    """
    if reader.backend == "r2":
        return True
    if reader.backend == "github":
        if writer.ref == reader.ref:
            return True
        if writer.ref == default_branch:
            return True
        if reader.event_name in ("pull_request", "pull_request_target") and reader.base_ref:
            if writer.ref == f"refs/heads/{reader.base_ref}":
                return True
        return False
    # Warp or local runner caches
    return True


def canonical_scenarios() -> list[Scenario]:
    """Canonical repository scenarios used by `audit-caches`."""
    return [
        # Producer-context scenarios so default-branch / nightly-next writers are modeled
        Scenario(
            name="push-main",
            event_name="push",
            ref="refs/heads/main",
            needs_outputs={
                "decide": {
                    "track": "nightly",
                    "should_build": "true",
                    "one_job": "false",
                    "cold_cache": "false",
                    "fast_build": "false",
                    "build_only": "false",
                },
            },
            is_warm_path=False,
            audit_enabled=False,
        ),
        Scenario(
            name="push-nightly-next",
            event_name="push",
            ref="refs/heads/nightly-next",
            needs_outputs={
                "decide": {
                    "track": "nightly-next",
                    "should_build": "true",
                    "one_job": "true",
                    "cold_cache": "false",
                    "fast_build": "false",
                    "build_only": "false",
                    "notary_test": "false",
                    "notary_probe": "false",
                },
            },
            is_warm_path=False,
            audit_enabled=False,
        ),
        Scenario(
            name="workflow-dispatch-release-main",
            event_name="workflow_dispatch",
            ref="refs/heads/main",
            inputs={"variants": "all"},
            target_workflows=(".github/workflows/release.yml",),
            is_warm_path=False,
            audit_enabled=False,
        ),
        # Audited canonical scenarios
        Scenario(
            name="push-feat-cmux-next",
            event_name="push",
            ref="refs/heads/feat-cmux-next",
            is_warm_path=False,
            audit_enabled=True,
        ),
        Scenario(
            name="push-rc",
            event_name="push",
            ref="refs/heads/rc/v2.0.0",
            needs_outputs={
                "decide": {
                    "track": "rc",
                    "should_build": "true",
                    "one_job": "false",
                    "cold_cache": "false",
                    "fast_build": "false",
                    "build_only": "false",
                    "notary_test": "false",
                    "notary_probe": "false",
                    "compile_archs": "arm64 x86_64",
                },
            },
            is_warm_path=True,
            audit_enabled=True,
        ),
        Scenario(
            name="workflow-dispatch-release-prepare",
            event_name="workflow_dispatch",
            ref="refs/heads/rc/v2.0.0",
            inputs={
                "prepare_tag": "v2.0.0",
                "prepare_sha": "a" * 40,
                "variants": "all",
            },
            target_workflows=(".github/workflows/release.yml",),
            is_warm_path=True,
            audit_enabled=True,
        ),
        Scenario(
            name="pull-request-feat-cmux-next",
            event_name="pull_request",
            ref="refs/pull/1/merge",
            base_ref="feat-cmux-next",
            head_ref="lane/example",
            is_warm_path=False,
            audit_enabled=True,
        ),
    ]


CORE_WORKFLOWS = (
    ".github/workflows/cmux-tui-artifacts.yml",
    ".github/workflows/nightly.yml",
    ".github/workflows/release.yml",
    ".github/workflows/cmux-next.yml",
)

DEFAULT_PRODUCER_WORKFLOWS = (
    ".github/workflows/build-ghosttykit.yml",
    ".github/workflows/cmux-next-fast-tier-seed.yml",
    ".github/workflows/seed-swiftpm-manifests.yml",
    ".github/workflows/nightly-compilation-cache.yml",
)


def audit_caches(
    workflow_paths: list[Path],
    scenarios: list[Scenario] | None = None,
    *,
    repo_root: Path | None = None,
    default_branch: str = "refs/heads/main",
    extra_producer_workflows: list[Path] | None = None,
    audit_scenarios: set[str] | None = None,
) -> AuditReport:
    """Audit cache reader/writer reachability and cold wipes across scenarios."""
    t0 = time.perf_counter()
    root = (repo_root or ROOT).resolve()
    scen_list = scenarios if scenarios is not None else canonical_scenarios()
    audited_names = (
        audit_scenarios
        if audit_scenarios is not None
        else {s.name for s in scen_list if s.audit_enabled}
    )

    all_readers: list[CacheOp] = []
    all_writers: list[CacheOp] = []
    all_wipes: list[ColdWipe] = []

    wf_rels: list[str] = []
    for wf in workflow_paths:
        wf_res = wf.resolve()
        try:
            wf_rel = wf_res.relative_to(root).as_posix()
        except ValueError:
            wf_rel = wf_res.name
        wf_rels.append(wf_rel)
        for scen in scen_list:
            if scen.target_workflows and wf_rel not in scen.target_workflows:
                continue
            sim = simulate_workflow(
                wf_res,
                scen,
                repo_root=root,
                expand_reusable=True,
                interesting_steps_only=True,
            )
            r, w, cw = extract_ops_and_wipes(sim, scen, repo_root=root)
            all_readers.extend(r)
            all_writers.extend(w)
            all_wipes.extend(cw)

    # Optional extra producer workflows (writers only, e.g. seed workflows)
    for wf in (extra_producer_workflows or []):
        wf_res = wf.resolve()
        if not wf_res.is_file():
            continue
        try:
            wf_rel = wf_res.relative_to(root).as_posix()
        except ValueError:
            wf_rel = wf_res.name
        for scen in scen_list:
            if scen.target_workflows and wf_rel not in scen.target_workflows:
                continue
            sim = simulate_workflow(
                wf_res,
                scen,
                repo_root=root,
                expand_reusable=True,
                interesting_steps_only=True,
            )
            _, w, _ = extract_ops_and_wipes(sim, scen, repo_root=root)
            all_writers.extend(w)

    findings: list[AuditFinding] = []
    seen_fps: set[tuple[str, str, str, str, str]] = set()

    for reader in all_readers:
        if reader.scenario not in audited_names:
            continue
        visible_writers: list[CacheOp] = []
        blocked_writers: list[CacheOp] = []
        for writer in all_writers:
            if not _keys_compatible(reader, writer):
                continue
            if _writer_visible_to_reader(reader, writer, default_branch=default_branch):
                visible_writers.append(writer)
            else:
                blocked_writers.append(writer)

        if not visible_writers:
            blocked_desc = sorted({
                f"{w.ref} ({w.workflow}:{w.job_path}/{w.step_name})"
                for w in blocked_writers
            })
            if blocked_desc:
                detail = (
                    f"{reader.action} ({reader.backend}) on {reader.ref} has 0 reachable writers "
                    f"in scope (same branch or {default_branch}); "
                    f"{len(blocked_desc)} writer(s) exist on other branches blocked by GitHub cache scoping"
                )
            else:
                detail = (
                    f"{reader.action} ({reader.backend}) on {reader.ref} has 0 reachable writers "
                    f"(save-if={reader.save_if.value if reader.save_if else 'n/a'})"
                )
            finding = AuditFinding(
                kind="UNREACHABLE_CACHE_WRITER",
                workflow=reader.workflow,
                job_path=reader.job_path,
                step_name=reader.step_name,
                scenario=reader.scenario,
                ref=reader.ref,
                backend=reader.backend,
                key=reader.key,
                reachability=reader.reachability.value,
                detail=detail,
                writers_blocked_by_branch_scope=blocked_desc,
            )
            fp = finding.fingerprint()
            if fp not in seen_fps:
                seen_fps.add(fp)
                findings.append(finding)

    for wipe in all_wipes:
        if wipe.scenario not in audited_names:
            continue
        finding = AuditFinding(
            kind="COLD_WIPE_ON_WARM_PATH",
            workflow=wipe.workflow,
            job_path=wipe.job_path,
            step_name=wipe.step_name,
            scenario=wipe.scenario,
            ref=wipe.ref,
            backend="local",
            key="DerivedData/target",
            reachability=wipe.reachability.value,
            detail=f"Reachable cold wipe on warm/RC path {wipe.ref}: {wipe.reason}",
        )
        fp = finding.fingerprint()
        if fp not in seen_fps:
            seen_fps.add(fp)
            findings.append(finding)

    return AuditReport(
        workflows=wf_rels,
        scenarios=[s.name for s in scen_list],
        readers=all_readers,
        writers=all_writers,
        cold_wipes=all_wipes,
        findings=findings,
        elapsed_ms=(time.perf_counter() - t0) * 1000.0,
    )


# ---------------------------------------------------------------------------
# Cache Hit Forecast (`forecast`, optional parallel `--check-r2` HEAD probes)
# ---------------------------------------------------------------------------

@dataclass
class ForecastEntry:
    workflow: str
    job_path: str
    step_name: str
    action: str
    backend: str
    key: str
    restore_keys: list[str]
    reachability: str
    predicted_status: str  # "LIKELY_HIT", "CONDITIONAL", "GUARANTEED_COLD_MISS", "LIVE_HIT", "LIVE_MISS"
    r2_probe_urls: list[str] = field(default_factory=list)
    r2_probe_status: str = ""


@dataclass
class ForecastReport:
    workflow: str
    scenario: str
    ref: str
    entries: list[ForecastEntry]
    elapsed_ms: float


def _probe_url_head(url: str, timeout: float = 3.0) -> tuple[str, int]:
    req = urllib_request.Request(url, method="HEAD")
    try:
        with urllib_request.urlopen(req, timeout=timeout) as resp:
            return (url, int(getattr(resp, "status", 200)))
    except urllib_error.HTTPError as exc:
        return (url, int(exc.code))
    except Exception:
        return (url, 0)


def build_r2_probe_urls(
    op: CacheOp,
    r2_public_url: str,
    platform: str = "macOS-ARM64",
) -> list[str]:
    base = r2_public_url.rstrip("/")
    if not base:
        return []
    ns = op.r2_namespace or platform
    urls: list[str] = []
    if op.key and "<" not in op.key and "$" not in op.key:
        urls.append(f"{base}/v1/{ns}/objects/{op.key}.tar.zst")
    for rk in op.restore_keys:
        if rk and "<" not in rk and "$" not in rk:
            urls.append(f"{base}/v1/{ns}/latest/{rk}")
    return urls


def forecast_workflow(
    workflow_path: Path,
    scenario: Scenario,
    *,
    repo_root: Path | None = None,
    default_branch: str = "refs/heads/main",
    check_r2: bool = False,
    r2_public_url: str = "",
    platform: str = "macOS-ARM64",
    head_prober: Any = None,
) -> ForecastReport:
    """Predict exact cache keys (resolving hashFiles) and optional R2 live hit/miss."""
    t0 = time.perf_counter()
    root = (repo_root or ROOT).resolve()
    wf_res = workflow_path.resolve()

    sim = simulate_workflow(
        wf_res,
        scenario,
        repo_root=root,
        expand_reusable=True,
        resolve_hash_files=True,
        interesting_steps_only=True,
    )
    readers, local_writers, _ = extract_ops_and_wipes(
        sim,
        scenario,
        repo_root=root,
        resolve_hash_files=True,
    )

    # Also collect writers from canonical default/feat branches for reachability prediction
    all_writers = list(local_writers)
    for prod_ref in (default_branch, "refs/heads/feat-cmux-next"):
        if prod_ref == scenario.ref:
            continue
        prod_scen = Scenario(name=f"prod-{prod_ref}", event_name="push", ref=prod_ref)
        prod_sim = simulate_workflow(
            wf_res,
            prod_scen,
            repo_root=root,
            expand_reusable=True,
            resolve_hash_files=True,
            interesting_steps_only=True,
        )
        _, pw, _ = extract_ops_and_wipes(
            prod_sim,
            prod_scen,
            repo_root=root,
            resolve_hash_files=True,
        )
        all_writers.extend(pw)

    entries: list[ForecastEntry] = []
    urls_to_probe: list[tuple[int, str]] = []
    pub_url = r2_public_url or os.environ.get("CI_CACHE_R2_PUBLIC_URL", "")

    for idx, reader in enumerate(readers):
        has_writer = any(
            _keys_compatible(reader, w)
            and _writer_visible_to_reader(reader, w, default_branch=default_branch)
            for w in all_writers
        )
        if not has_writer:
            pred = "GUARANTEED_COLD_MISS"
        elif reader.reachability is ExecStatus.RUNS:
            pred = "LIKELY_HIT"
        else:
            pred = "CONDITIONAL"

        probe_urls = build_r2_probe_urls(reader, pub_url, platform=platform) if reader.backend == "r2" else []
        if check_r2 and probe_urls:
            for u in probe_urls:
                urls_to_probe.append((idx, u))

        entries.append(
            ForecastEntry(
                workflow=reader.workflow,
                job_path=reader.job_path,
                step_name=reader.step_name,
                action=reader.action,
                backend=reader.backend,
                key=reader.key,
                restore_keys=reader.restore_keys,
                reachability=reader.reachability.value,
                predicted_status=pred,
                r2_probe_urls=probe_urls,
            )
        )

    if check_r2 and urls_to_probe:
        probe_fn = head_prober or _probe_url_head
        results_by_idx: dict[int, list[int]] = {}
        with ThreadPoolExecutor(max_workers=min(16, len(urls_to_probe))) as pool:
            futs = {pool.submit(probe_fn, url): (idx, url) for idx, url in urls_to_probe}
            for fut in as_completed(futs):
                idx, _ = futs[fut]
                _, code = fut.result()
                results_by_idx.setdefault(idx, []).append(code)
        for idx, codes in results_by_idx.items():
            if any(200 <= c < 300 for c in codes):
                entries[idx].r2_probe_status = "LIVE_HIT"
                entries[idx].predicted_status = "LIVE_HIT"
            elif any(c == 404 for c in codes):
                entries[idx].r2_probe_status = "LIVE_MISS"
                entries[idx].predicted_status = "LIVE_MISS"
            else:
                entries[idx].r2_probe_status = "PROBE_ERROR"

    return ForecastReport(
        workflow=sim.workflow,
        scenario=scenario.name,
        ref=scenario.ref,
        entries=entries,
        elapsed_ms=(time.perf_counter() - t0) * 1000.0,
    )


# ---------------------------------------------------------------------------
# CLI formatting & entry point
# ---------------------------------------------------------------------------

def _parse_kv(items: list[str] | None) -> dict[str, Any]:
    out: dict[str, Any] = {}
    for item in (items or []):
        if "=" not in item:
            out[item] = "true"
            continue
        k, v = item.split("=", 1)
        if v.lower() == "true":
            out[k] = True
        elif v.lower() == "false":
            out[k] = False
        else:
            out[k] = v
    return out


def _job_to_dict(job: JobTrace) -> dict[str, Any]:
    return {
        "job_id": job.job_id,
        "workflow": job.workflow,
        "status": job.status.value,
        "needs": job.needs,
        "uses_reusable": job.uses_reusable,
        "steps": [
            {
                "index": s.index,
                "id": s.step_id,
                "name": s.name,
                "status": s.status.value,
                "uses": s.uses,
            }
            for s in job.steps
        ],
        "called_jobs": [_job_to_dict(c) for c in job.called_jobs],
    }


def _print_sim(sim: WorkflowSimulation, *, show_steps: bool = False) -> None:
    print(f"Workflow: {sim.workflow} | Scenario: {sim.scenario} | Elapsed: {sim.elapsed_ms:.1f}ms")
    if not sim.triggered:
        print(f"  TRIGGER_SKIPPED ({sim.trigger_reason})")
        return

    def _dump(jobs: list[JobTrace], indent: str = "  ") -> None:
        for job in jobs:
            tag = f"[{job.status.value:11s}]"
            extra = f" -> {job.uses_reusable}" if job.uses_reusable else ""
            print(f"{indent}{tag} {job.job_id}{extra}")
            if show_steps:
                for st in job.steps:
                    print(f"{indent}    [{st.status.value:11s}] {st.name}")
            if job.called_jobs:
                _dump(job.called_jobs, indent + "    ")

    _dump(sim.jobs)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Symbolic GitHub Actions workflow path & cache-reachability oracle."
    )
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_sim = sub.add_parser("simulate", help="Symbolically trace job & step execution graph")
    p_sim.add_argument("workflow", type=Path, help="Path to workflow YAML")
    p_sim.add_argument("--event", default="push")
    p_sim.add_argument("--ref", default="refs/heads/rc/v2.0.0")
    p_sim.add_argument("--base-ref", default="")
    p_sim.add_argument("--head-ref", default="")
    p_sim.add_argument("--input", action="append", default=[], help="key=value input override")
    p_sim.add_argument("--var", action="append", default=[], help="key=value vars override")
    p_sim.add_argument("--no-expand-reusable", action="store_true")
    p_sim.add_argument("--steps", action="store_true", help="Print step-level trace")
    p_sim.add_argument("--json", action="store_true")

    p_aud = sub.add_parser("audit-caches", help="Audit cache reachability & cold wipes")
    p_aud.add_argument(
        "--workflows",
        nargs="*",
        type=Path,
        default=None,
        help="Workflows to audit (defaults to core release/nightly/tui/cmux-next workflows)",
    )
    p_aud.add_argument("--default-branch", default="refs/heads/main")
    p_aud.add_argument("--scenario", action="append", default=None, help="Filter reported scenario names")
    p_aud.add_argument("--fail-on-findings", action="store_true")
    p_aud.add_argument("--json", action="store_true")

    p_fc = sub.add_parser("forecast", help="Forecast exact cache keys & optional R2 HEAD probes")
    p_fc.add_argument("workflow", type=Path, help="Path to workflow YAML")
    p_fc.add_argument("--event", default="push")
    p_fc.add_argument("--ref", default="refs/heads/rc/v2.0.0")
    p_fc.add_argument("--base-ref", default="")
    p_fc.add_argument("--sha", default="0" * 40)
    p_fc.add_argument("--input", action="append", default=[])
    p_fc.add_argument("--var", action="append", default=[])
    p_fc.add_argument("--check-r2", action="store_true", help="Run parallel HTTP HEAD against public R2 URLs")
    p_fc.add_argument("--r2-public-url", default="")
    p_fc.add_argument("--platform", default="macOS-ARM64")
    p_fc.add_argument("--json", action="store_true")

    args = parser.parse_args(argv)

    if args.cmd == "simulate":
        scen = Scenario(
            name=f"{args.event}:{args.ref}",
            event_name=args.event,
            ref=args.ref,
            base_ref=args.base_ref,
            head_ref=args.head_ref,
            inputs=_parse_kv(args.input),
            vars=_parse_kv(args.var),
        )
        sim = simulate_workflow(
            args.workflow,
            scen,
            expand_reusable=not args.no_expand_reusable,
        )
        if args.json:
            print(json.dumps({
                "workflow": sim.workflow,
                "scenario": sim.scenario,
                "triggered": sim.triggered,
                "trigger_reason": sim.trigger_reason,
                "elapsed_ms": round(sim.elapsed_ms, 2),
                "jobs": [_job_to_dict(j) for j in sim.jobs],
            }, indent=2))
        else:
            _print_sim(sim, show_steps=args.steps)
        return 0

    if args.cmd == "audit-caches":
        wfs = args.workflows if args.workflows else [ROOT / p for p in CORE_WORKFLOWS]
        producers = [] if args.workflows else [ROOT / p for p in DEFAULT_PRODUCER_WORKFLOWS]
        report = audit_caches(
            wfs,
            default_branch=args.default_branch,
            extra_producer_workflows=producers,
            audit_scenarios=set(args.scenario) if args.scenario else None,
        )
        if args.json:
            print(json.dumps({
                "workflows": report.workflows,
                "scenarios": report.scenarios,
                "readers_count": len(report.readers),
                "writers_count": len(report.writers),
                "cold_wipes_count": len(report.cold_wipes),
                "findings_count": len(report.findings),
                "elapsed_ms": round(report.elapsed_ms, 2),
                "findings": [asdict(f) for f in report.findings],
            }, indent=2))
        else:
            print(
                f"Audited {len(report.workflows)} workflow(s) across {len(report.scenarios)} scenario(s) "
                f"in {report.elapsed_ms:.1f}ms: "
                f"{len(report.readers)} reads, {len(report.writers)} writes, "
                f"{len(report.cold_wipes)} cold wipes, {len(report.findings)} finding(s)"
            )
            for f in report.findings:
                print(
                    f"  [{f.kind}] {f.workflow} :: {f.job_path} :: {f.step_name} "
                    f"(scenario={f.scenario}, ref={f.ref}, backend={f.backend}, status={f.reachability})"
                )
                print(f"      {f.detail}")
                if f.writers_blocked_by_branch_scope:
                    print(f"      blocked writers: {', '.join(f.writers_blocked_by_branch_scope[:3])}")
        return 1 if (args.fail_on_findings and report.findings) else 0

    if args.cmd == "forecast":
        scen = Scenario(
            name=f"{args.event}:{args.ref}",
            event_name=args.event,
            ref=args.ref,
            base_ref=args.base_ref,
            sha=args.sha,
            inputs=_parse_kv(args.input),
            vars=_parse_kv(args.var),
        )
        fc = forecast_workflow(
            args.workflow,
            scen,
            check_r2=args.check_r2,
            r2_public_url=args.r2_public_url,
            platform=args.platform,
        )
        if args.json:
            print(json.dumps({
                "workflow": fc.workflow,
                "scenario": fc.scenario,
                "ref": fc.ref,
                "elapsed_ms": round(fc.elapsed_ms, 2),
                "entries": [asdict(e) for e in fc.entries],
            }, indent=2))
        else:
            print(f"Forecast: {fc.workflow} ({fc.ref}) in {fc.elapsed_ms:.1f}ms — {len(fc.entries)} cache read(s)")
            for e in fc.entries:
                print(
                    f"  [{e.predicted_status:20s}] {e.job_path} :: {e.step_name} "
                    f"({e.backend}) key={e.key}"
                )
        return 0

    return 2


if __name__ == "__main__":
    raise SystemExit(main())
