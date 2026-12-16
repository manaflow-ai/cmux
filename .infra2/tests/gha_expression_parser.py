"""Pure GitHub Actions ${{ }} expression parser (no workflow-directory reads).

Extracted from tests/fork_runner_routing.py so tests that only parse expressions
do not transitively inherit a full .github/workflows/ glob in focused test selection.
"""
from __future__ import annotations

import re


class ExpressionSyntaxError(ValueError):
    pass


_TOKEN = re.compile(
    r"""
    \s*(?:
      (?P<string>'(?:[^']|'')*')
    | (?P<number>-?\d+(?:\.\d+)?)
    | (?P<op>&&|\|\||==|!=|<=|>=|[!<>()\[\],.*])
    | (?P<name>[A-Za-z_][A-Za-z0-9_-]*)
    )
    """,
    re.VERBOSE,
)


def _tokenize(source: str) -> list[tuple[str, str]]:
    tokens: list[tuple[str, str]] = []
    position = 0
    source = source.rstrip()
    while position < len(source):
        match = _TOKEN.match(source, position)
        if not match or match.end() == position:
            raise ExpressionSyntaxError(f"unexpected {source[position:]!r}")
        kind = match.lastgroup
        assert kind is not None
        tokens.append((kind, match.group(kind)))
        position = match.end()
    return tokens


class _Parser:
    """Recursive-descent parser for GitHub Actions `${{ }}` expressions.

    Nodes are tuples:
      ("or", [node, ...]) and ("and", [node, ...]), flattened;
      ("not", node); ("cmp", op, left, right);
      ("literal", source text); ("ref", "a.b['c'].*"); ("call", name, [args]).
    A parenthesized `||` chain inside a `||` chain flattens into it, because
    `a || (b || c)` evaluates exactly like `a || b || c`.
    """

    def __init__(self, source: str) -> None:
        self.tokens = _tokenize(source)
        self.index = 0

    def parse(self) -> tuple:
        node = self._or()
        if self.index != len(self.tokens):
            raise ExpressionSyntaxError(f"trailing {self.tokens[self.index][1]!r}")
        return node

    def _peek(self) -> str | None:
        return self.tokens[self.index][1] if self.index < len(self.tokens) else None

    def _take(self, expected: str | None = None) -> tuple[str, str]:
        if self.index >= len(self.tokens):
            raise ExpressionSyntaxError("unexpected end of expression")
        token = self.tokens[self.index]
        if expected is not None and token[1] != expected:
            raise ExpressionSyntaxError(f"expected {expected!r}, got {token[1]!r}")
        self.index += 1
        return token

    def _chain(self, operator: str, operand) -> tuple:
        items = [operand()]
        while self._peek() == operator:
            self._take()
            items.append(operand())
        if len(items) == 1:
            return items[0]
        kind = "or" if operator == "||" else "and"
        flat: list[tuple] = []
        for item in items:
            flat.extend(item[1] if item[0] == kind else [item])
        return (kind, flat)

    def _or(self) -> tuple:
        return self._chain("||", self._and)

    def _and(self) -> tuple:
        return self._chain("&&", self._comparison)

    def _comparison(self) -> tuple:
        left = self._unary()
        while self._peek() in ("==", "!=", "<", "<=", ">", ">="):
            operator = self._take()[1]
            left = ("cmp", operator, left, self._unary())
        return left

    def _unary(self) -> tuple:
        if self._peek() == "!":
            self._take()
            return ("not", self._unary())
        return self._primary()

    def _primary(self) -> tuple:
        kind, text = self._take()
        if text == "(":
            node = self._or()
            self._take(")")
            return node
        if kind in ("string", "number") or (kind == "name" and text in ("true", "false", "null")):
            return ("literal", text)
        if kind != "name":
            raise ExpressionSyntaxError(f"unexpected {text!r}")
        if self._peek() == "(":
            self._take()
            args: list[tuple] = []
            if self._peek() != ")":
                args.append(self._or())
                while self._peek() == ",":
                    self._take()
                    args.append(self._or())
            self._take(")")
            call = ("call", text, args)
            # Keep the declared pool member selected by a RUNNER_POOLS
            # property so expression test evaluators can resolve it from the
            # repository's pool declaration. Preserve the historical AST for
            # other fromJSON() property/index expressions.
            if (text.lower() == "fromjson" and len(args) == 1 and args[0] == ("ref", "vars.RUNNER_POOLS")
                    and self._peek() == "."):
                self._take(".")
                property_token = self._take()
                if property_token[0] != "name":
                    raise ExpressionSyntaxError(f"bad pool property {property_token[1]!r}")
                return ("pool", property_token[1])
            if self._peek() not in (".", "["):
                return call
            # e.g. fromJSON(x)[0]: an index into a call's result. Its refs are
            # the call's, so keep the call and drop the index.
            self._path("")
            return call
        return ("ref", self._path(text))

    def _path(self, path: str) -> str:
        while self._peek() in (".", "["):
            if self._take()[1] == ".":
                part = self._take()
                if part[0] != "name" and part[1] != "*":
                    raise ExpressionSyntaxError(f"bad property {part[1]!r}")
                path += "." + part[1]
            else:
                inner = self._take()
                if inner[0] not in ("string", "number") and inner[1] != "*":
                    raise ExpressionSyntaxError(f"bad index {inner[1]!r}")
                self._take("]")
                path += f"[{inner[1]}]"
        return path


def parse_expression(source: str) -> tuple:
    return _Parser(source).parse()

