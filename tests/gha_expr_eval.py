"""Pure GitHub Actions expression evaluator and context fixture (no workflow-directory reads).

Extracted from tests/test_seed_derived_data.py so tests that only evaluate workflow
expressions do not transitively inherit a full .github/workflows/ glob in focused test selection.
"""
from __future__ import annotations

import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "scripts" / "ci") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import gh_expressions  # noqa: E402


TOKEN = re.compile(r"\s*(\|\||&&|==|!=|>=|<=|>|<|!|\(|\)|\[|\]|\.|,|'(?:[^']|'')*'|[0-9]+(?:\.[0-9]+)?|[A-Za-z_][A-Za-z0-9_.*-]*)")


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
    text = expression.strip()
    # A template (`a-${{ x }}${{ y }}`, #62221's ready_for_review group) is its literal text with each
    # expression's value in place, the way Actions renders one.
    parts = gh_expressions.EXPRESSION.split(text)
    if len(parts) > 3 or (len(parts) == 3 and (parts[0] or parts[2])):
        out = []
        for i, part in enumerate(parts):
            if i % 2 == 0:
                out.append(part)
                continue
            value = evaluate(part, context)
            out.append("" if value is None else ("true" if value is True else "false" if value is False else str(value)))
        return "".join(out)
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
    position = [0]
    # How many enclosing operands are short-circuited: parsed, not evaluated.
    skipped = [0]

    def peek():
        return tokens[position[0]] if position[0] < len(tokens) else None

    def take():
        position[0] += 1
        return tokens[position[0] - 1]

    def primary():
        value = atom()
        while peek() in ("[", "."):
            if peek() == ".":
                take()
                property_name = take()
                value = value.get(property_name) if isinstance(value, dict) else None
                continue
            take()
            index = either()
            if take() != "]":
                raise ValueError("unbalanced brackets")
            if isinstance(value, list) and isinstance(index, float):
                value = value[int(index)] if 0 <= int(index) < len(value) else None
            else:
                value = value.get(str(index)) if isinstance(value, dict) else None
        return value

    def atom():
        token = take()
        if token == "fromJSON" and peek() == "(":
            take()
            text = either()
            if take() != ")":
                raise ValueError("unbalanced parentheses")
            return None if skipped[0] else json.loads(text)
        if token == "(":
            value = either()
            if take() != ")":
                raise ValueError("unbalanced parentheses")
            return value
        if token == "!":
            return not primary()
        if token.startswith("'"):
            return token[1:-1].replace("''", "'")
        if token in ("true", "false"):
            return token == "true"
        if token[0].isdigit():
            return float(token)
        if token == "format" and peek() == "(":
            take()
            template, values = either(), []
            while peek() == ",":
                take()
                value = either()
                values.append(str(int(value)) if isinstance(value, float) and value.is_integer()
                              else "" if value is None else str(value))
            if take() != ")":
                raise ValueError("unbalanced parentheses")
            text = str(template)
            for index, value in enumerate(values):
                text = text.replace("{" + str(index) + "}", value)
            return text
        if token in ("startsWith", "endsWith", "contains") and peek() == "(":
            take()
            haystack = either()
            if take() != ",":
                raise ValueError(f"{token} takes two arguments")
            needle = either()
            if take() != ")":
                raise ValueError("unbalanced parentheses")
            needle = ("" if needle is None else str(needle)).lower()
            if token == "contains" and isinstance(haystack, list):
                # An array holds the item when an element equals it, ignoring case.
                return any(str(item).lower() == needle for item in haystack)
            haystack = ("" if haystack is None else str(haystack)).lower()
            if token == "startsWith":
                return haystack.startswith(needle)
            return haystack.endswith(needle) if token == "endsWith" else needle in haystack
        values, filtered = [context], False
        for part in token.split("."):
            if part == "*":
                filtered = True
                values = [item for value in values
                          for item in (value if isinstance(value, list) else
                                       list(value.values()) if isinstance(value, dict) else [])]
            else:
                values = [value.get(part) if isinstance(value, dict) else None for value in values]
        if filtered:
            return [value for value in values if value is not None]
        return values[0]

    def number(value):
        if value is None or value == "":
            return 0.0
        if isinstance(value, bool):
            return float(value)
        try:
            return float(value)
        except (TypeError, ValueError):
            return float("nan")

    def comparison():
        left = primary()
        while peek() in ("==", "!=", ">", "<", ">=", "<="):
            operator, right = take(), primary()
            if operator in ("==", "!="):
                # Actions compares a number with a string numerically
                # (github.run_attempt == 2), and strings as strings.
                if any(isinstance(side, (int, float)) and not isinstance(side, bool) for side in (left, right)):
                    equal = number(left) == number(right)
                else:
                    equal = ("" if left is None else str(left)) == ("" if right is None else str(right))
                left = equal if operator == "==" else not equal
            else:
                a, b = number(left), number(right)
                left = {">": a > b, "<": a < b, ">=": a >= b, "<=": a <= b}[operator]
        return left

    def operand(parse, skip):
        skipped[0] += skip
        try:
            return parse()
        finally:
            skipped[0] -= skip

    def both():
        left = comparison()
        while peek() == "&&":
            take()
            right = operand(comparison, not left)
            left = right if left else left
        return left

    def either():
        left = both()
        while peek() == "||":
            take()
            right = operand(both, bool(left))
            left = left if left else right
        return left

    value = either()
    if position[0] != len(tokens):
        raise ValueError(f"trailing tokens {tokens[position[0]:]}")
    return value


def github_context(event_name, ref="refs/heads/main", **variables):
    runner_pools = json.loads((ROOT / ".github/runners.json").read_text())["pools"]
    runner_pools = json.dumps({name: pool["members"][0] for name, pool in runner_pools.items()
                               if isinstance(pool, dict) and pool.get("members")})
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

