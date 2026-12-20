"""Pure GitHub Actions expression evaluator and context fixture (no workflow-directory reads).

Extracted from tests/test_seed_derived_data.py so tests that only evaluate workflow
expressions do not transitively inherit a full .github/workflows/ glob in focused test selection.
"""
from __future__ import annotations

import functools
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "scripts" / "ci") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import gh_expressions  # noqa: E402


TOKEN = re.compile(r"\s*(\|\||&&|==|!=|>=|<=|>|<|!|\(|\)|\[|\]|\.|,|'(?:[^']|'')*'|[0-9]+(?:\.[0-9]+)?|[A-Za-z_][A-Za-z0-9_.*-]*)")
_CMP_OPS = frozenset(("==", "!=", ">", "<", ">=", "<="))


def _number(value):
    if value is None or value == "":
        return 0.0
    if isinstance(value, bool):
        return float(value)
    try:
        return float(value)
    except (TypeError, ValueError):
        return float("nan")


@functools.lru_cache(maxsize=512)
def _compile_expression(expression: str):
    text = expression.strip()
    # A template (`a-${{ x }}${{ y }}`, #62221's ready_for_review group) is its literal text with each
    # expression's value in place, the way Actions renders one.
    parts = gh_expressions.EXPRESSION.split(text)
    if len(parts) > 3 or (len(parts) == 3 and (parts[0] or parts[2])):
        compiled = tuple(
            (True, _compile_expression(part)) if i % 2 == 1 else (False, part)
            for i, part in enumerate(parts)
        )
        return ("template", compiled)
    match = gh_expressions.STRIPPED.fullmatch(text)
    if match:
        text = match.group(1)
    tokens, at = [], 0
    # Linear in the expression: re-slicing and stripping the rest per token made a 5 KB runs-on cost 0.1 s, and
    # the cascade's release-compile sweep (7,500 cases x 2 expressions) ran past 30 minutes.
    while True:
        match = TOKEN.match(text, at)
        if not match:
            if text[at:].strip():
                raise ValueError(f"cannot parse {text[at:]!r}")
            break
        tokens.append(match.group(1))
        at = match.end()
    position = 0
    n_tokens = len(tokens)

    def peek():
        return tokens[position] if position < n_tokens else None

    def take():
        nonlocal position
        tok = tokens[position]
        position += 1
        return tok

    def primary():
        node = atom()
        suffixes = []
        while peek() in ("[", "."):
            if peek() == ".":
                take()
                suffixes.append(("prop", take()))
                continue
            take()
            index = either()
            if take() != "]":
                raise ValueError("unbalanced brackets")
            suffixes.append(("index", index))
        return ("primary", node, tuple(suffixes)) if suffixes else node

    def atom():
        token = take()
        if token == "fromJSON" and peek() == "(":
            take()
            arg = either()
            if take() != ")":
                raise ValueError("unbalanced parentheses")
            return ("fromJSON", arg)
        if token == "(":
            node = either()
            if take() != ")":
                raise ValueError("unbalanced parentheses")
            return node
        if token == "!":
            return ("not", primary())
        if token.startswith("'"):
            return ("lit", token[1:-1].replace("''", "'"))
        if token in ("true", "false"):
            return ("lit", token == "true")
        if token[0].isdigit():
            return ("lit", float(token))
        if token == "format" and peek() == "(":
            take()
            template = either()
            values = []
            while peek() == ",":
                take()
                values.append(either())
            if take() != ")":
                raise ValueError("unbalanced parentheses")
            return ("format", template, tuple(values))
        if token in ("startsWith", "endsWith", "contains") and peek() == "(":
            take()
            haystack = either()
            if take() != ",":
                raise ValueError(f"{token} takes two arguments")
            needle = either()
            if take() != ")":
                raise ValueError("unbalanced parentheses")
            return (token, haystack, needle)
        path_parts = tuple(token.split("."))
        return ("filter_path", path_parts) if "*" in path_parts else ("path", path_parts)

    def comparison():
        left = primary()
        ops = []
        while peek() in _CMP_OPS:
            ops.append((take(), primary()))
        return ("cmp", left, tuple(ops)) if ops else left

    def both():
        items = [comparison()]
        while peek() == "&&":
            take()
            items.append(comparison())
        return ("and", tuple(items)) if len(items) > 1 else items[0]

    def either():
        items = [both()]
        while peek() == "||":
            take()
            items.append(both())
        return ("or", tuple(items)) if len(items) > 1 else items[0]

    node = either()
    if position != n_tokens:
        raise ValueError(f"trailing tokens {tokens[position:]}")
    return node


def _eval_node(node, context):
    kind = node[0]
    if kind == "lit":
        return node[1]
    if kind == "path":
        value = context
        for part in node[1]:
            if isinstance(value, dict):
                value = value.get(part)
            else:
                return None
        return value
    if kind == "or":
        items = node[1]
        for item in items[:-1]:
            value = _eval_node(item, context)
            if value:
                return value
        return _eval_node(items[-1], context)
    if kind == "and":
        items = node[1]
        for item in items[:-1]:
            value = _eval_node(item, context)
            if not value:
                return value
        return _eval_node(items[-1], context)
    if kind == "cmp":
        left = _eval_node(node[1], context)
        for operator, right_node in node[2]:
            right = _eval_node(right_node, context)
            if operator in ("==", "!="):
                # Actions compares a number with a string numerically
                # (github.run_attempt == 2), and strings as strings.
                if (isinstance(left, (int, float)) and not isinstance(left, bool)) or (
                        isinstance(right, (int, float)) and not isinstance(right, bool)):
                    equal = _number(left) == _number(right)
                else:
                    equal = ("" if left is None else str(left)) == ("" if right is None else str(right))
                left = equal if operator == "==" else not equal
            else:
                a, b = _number(left), _number(right)
                if operator == ">":
                    left = a > b
                elif operator == "<":
                    left = a < b
                elif operator == ">=":
                    left = a >= b
                else:
                    left = a <= b
        return left
    if kind == "not":
        return not _eval_node(node[1], context)
    if kind == "primary":
        value = _eval_node(node[1], context)
        for op, arg in node[2]:
            if op == "prop":
                value = value.get(arg) if isinstance(value, dict) else None
            else:
                index = _eval_node(arg, context)
                if isinstance(value, list) and isinstance(index, float):
                    i = int(index)
                    value = value[i] if 0 <= i < len(value) else None
                else:
                    value = value.get(str(index)) if isinstance(value, dict) else None
        return value
    if kind == "contains":
        haystack = _eval_node(node[1], context)
        needle = _eval_node(node[2], context)
        needle = ("" if needle is None else str(needle)).lower()
        if isinstance(haystack, list):
            # An array holds the item when an element equals it, ignoring case.
            return any(str(item).lower() == needle for item in haystack)
        return needle in ("" if haystack is None else str(haystack)).lower()
    if kind == "startsWith":
        haystack = _eval_node(node[1], context)
        needle = _eval_node(node[2], context)
        return ("" if haystack is None else str(haystack)).lower().startswith(
            ("" if needle is None else str(needle)).lower()
        )
    if kind == "endsWith":
        haystack = _eval_node(node[1], context)
        needle = _eval_node(node[2], context)
        return ("" if haystack is None else str(haystack)).lower().endswith(
            ("" if needle is None else str(needle)).lower()
        )
    if kind == "fromJSON":
        return json.loads(_eval_node(node[1], context))
    if kind == "format":
        text = str(_eval_node(node[1], context))
        for index, arg_node in enumerate(node[2]):
            value = _eval_node(arg_node, context)
            rendered = (str(int(value)) if isinstance(value, float) and value.is_integer()
                        else "" if value is None else str(value))
            text = text.replace("{" + str(index) + "}", rendered)
        return text
    if kind == "filter_path":
        values = [context]
        for part in node[1]:
            if part == "*":
                values = [item for value in values
                          for item in (value if isinstance(value, list) else
                                       list(value.values()) if isinstance(value, dict) else [])]
            else:
                values = [value.get(part) if isinstance(value, dict) else None for value in values]
        return [value for value in values if value is not None]
    if kind == "template":
        out = []
        for is_expr, part in node[1]:
            if not is_expr:
                out.append(part)
                continue
            value = _eval_node(part, context)
            out.append("" if value is None else ("true" if value is True else "false" if value is False else str(value)))
        return "".join(out)
    raise ValueError(f"unknown expression node {kind!r}")


def evaluate(expression, context):
    """Evaluate the GitHub Actions expression subset these workflows use.

    `a && b` is b when a is truthy, else a; `a || b` is a when truthy,
    else b. Names resolve by dotted path in `context`; a missing one is null,
    which compares equal to ''. startsWith() and endsWith() compare case-insensitively.
    `<`, `>`, `<=` and `>=` compare as numbers, the way Actions coerces: null
    and '' are 0, and a string that is not a number never compares true.
    `&&` and `||` short-circuit, as in Actions, so `x && fromJSON(x)` never
    parses an empty x; fromJSON() and `[index]` read JSON arrays and objects.
    contains() on an array compares whole elements, as in Actions.
    A `.*` path segment is an object filter: it maps the rest of the path over
    an array's elements (or an object's values), as in `labels.*.name`.
    """
    return _eval_node(_compile_expression(expression), context)


@functools.lru_cache(maxsize=8)
def _runner_pools_json(path_str: str, mtime_ns: int, size: int) -> str:
    runner_pools = json.loads(Path(path_str).read_text(encoding="utf-8"))["pools"]
    return json.dumps({name: pool["members"][0] for name, pool in runner_pools.items()
                       if isinstance(pool, dict) and pool.get("members")})


def github_context(event_name, ref="refs/heads/main", **variables):
    runners_path = ROOT / ".github/runners.json"
    st = runners_path.stat()
    runner_pools = _runner_pools_json(str(runners_path), st.st_mtime_ns, st.st_size)
    return {
        "github": {"event_name": event_name, "ref": ref, "repository_owner": "manaflow-ai", "run_attempt": "1"},
        "env": {"CI_OWNED_HEAD_REPOS": '["manaflow-ai/cmux", "teamleaderleo/cmux"]'},
        "vars": {
            "MACOS_RUNNER_PR": "pool-pr",
            "MACOS_RUNNER_15": "pool-15-paid",
            "CMUX_CI_XCODE_APP_PR": "/Applications/Xcode-pr.app",
            "CMUX_CI_XCODE_APP_MACOS_15": "/Applications/Xcode-15.app",
            "RUNNER_POOLS": runner_pools,
            **variables,
        },
        "inputs": {"cache_backend": "default", "owned_head_repos": '["manaflow-ai/cmux", "teamleaderleo/cmux"]'},
        "steps": {},
    }

