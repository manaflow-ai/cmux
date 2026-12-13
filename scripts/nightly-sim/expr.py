"""GitHub Actions expressions, evaluated the way the runner does, for the nightly simulator.

Covers the whole expression language a workflow can hold: literals (strings with '' escapes, numbers, hex, true,
false, null), property access (`a.b`, `a['b']`, `a.*` object filters), `!`, `<`, `<=`, `>`, `>=`, `==`, `!=`,
`&&`, `||` (both return an operand, not a boolean), and the functions contains, startsWith, endsWith, format, join,
toJSON, fromJSON, hashFiles and the status checks success, failure, cancelled and always.

GitHub's rules kept here, each one a source of real nightly bugs when guessed:
- `==` of two different types coerces both to numbers (null and '' are 0, 'true' is NaN), and strings compare
  case-insensitively; so on a push event `inputs.x == ''` is true (null == '').
- property names are case-insensitive; a missing property is null, never an error.
- an `if:` with no status function is `success() && (...)`.
- `${{ }}` pieces inside a longer string are rendered and joined as text.

The status functions are callbacks of the caller: a job's success() reads its needs chain, a step's reads the
steps before it.
"""
from __future__ import annotations

import json
import math
import re
from collections.abc import Callable, Mapping
from typing import Any

STATUS_FUNCTIONS = ("success", "failure", "cancelled", "always")


class ExprError(ValueError):
    pass


_TOKEN = re.compile(
    r"""\s*(?:
      (?P<str>'(?:[^']|'')*')
    | (?P<num>0x[0-9a-fA-F]+|-?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?)
    | (?P<op>&&|\|\||==|!=|<=|>=|[<>!()\[\].,*])
    | (?P<ident>[A-Za-z_][A-Za-z0-9_-]*)
    )""",
    re.VERBOSE,
)


def tokenize(text: str) -> list[tuple[str, Any]]:
    out: list[tuple[str, Any]] = []
    pos = 0
    text = text.rstrip()
    while pos < len(text):
        m = _TOKEN.match(text, pos)
        if not m or m.end() == pos:
            raise ExprError(f"cannot read the expression at {text[pos:pos + 40]!r}")
        pos = m.end()
        if m.group("str") is not None:
            out.append(("str", m.group("str")[1:-1].replace("''", "'")))
        elif m.group("num") is not None:
            # A '-' right after a value is not a sign: the language has no subtraction, so this only guards odd text.
            raw = m.group("num")
            out.append(("num", int(raw, 16) if raw.lower().startswith("0x") else float(raw)))
        elif m.group("op") is not None:
            out.append(("op", m.group("op")))
        else:
            word = m.group("ident")
            low = word.lower()
            if low in ("true", "false"):
                out.append(("lit", low == "true"))
            elif low == "null":
                out.append(("lit", None))
            else:
                out.append(("ident", word))
    out.append(("end", None))
    return out


# Abstract syntax: tuples. ("lit", v) ("ctx", name) ("prop", obj, name) ("index", obj, expr) ("star", obj)
# ("not", e) ("and", a, b) ("or", a, b) ("cmp", op, a, b) ("call", name, [args])
class _Parser:
    def __init__(self, tokens):
        self.t = tokens
        self.i = 0

    def peek(self, kind=None, value=None):
        k, v = self.t[self.i]
        if kind and k != kind:
            return False
        if value is not None and v != value:
            return False
        return True

    def take(self, kind=None, value=None):
        if not self.peek(kind, value):
            raise ExprError(f"expected {value or kind}, found {self.t[self.i][1]!r}")
        tok = self.t[self.i]
        self.i += 1
        return tok

    def parse(self):
        node = self.or_()
        self.take("end")
        return node

    def or_(self):
        node = self.and_()
        while self.peek("op", "||"):
            self.i += 1
            node = ("or", node, self.and_())
        return node

    def and_(self):
        node = self.eq()
        while self.peek("op", "&&"):
            self.i += 1
            node = ("and", node, self.eq())
        return node

    def eq(self):
        node = self.rel()
        while self.peek("op", "==") or self.peek("op", "!="):
            op = self.take()[1]
            node = ("cmp", op, node, self.rel())
        return node

    def rel(self):
        node = self.unary()
        while any(self.peek("op", o) for o in ("<", "<=", ">", ">=")):
            op = self.take()[1]
            node = ("cmp", op, node, self.unary())
        return node

    def unary(self):
        if self.peek("op", "!"):
            self.i += 1
            return ("not", self.unary())
        return self.postfix()

    def postfix(self):
        node = self.primary()
        while True:
            if self.peek("op", "."):
                self.i += 1
                if self.peek("op", "*"):
                    self.i += 1
                    node = ("star", node)
                else:
                    node = ("prop", node, self.take("ident")[1])
            elif self.peek("op", "["):
                self.i += 1
                if self.peek("op", "*"):
                    self.i += 1
                    node = ("star", node)
                else:
                    node = ("index", node, self.or_())
                self.take("op", "]")
            else:
                return node

    def primary(self):
        kind, value = self.t[self.i]
        if kind in ("str", "num", "lit"):
            self.i += 1
            return ("lit", value)
        if kind == "op" and value == "(":
            self.i += 1
            node = self.or_()
            self.take("op", ")")
            return node
        if kind == "ident":
            self.i += 1
            if self.peek("op", "("):
                self.i += 1
                args = []
                if not self.peek("op", ")"):
                    args.append(self.or_())
                    while self.peek("op", ","):
                        self.i += 1
                        args.append(self.or_())
                self.take("op", ")")
                return ("call", value.lower(), args)
            return ("ctx", value.lower())
        raise ExprError(f"unexpected {value!r}")


_CACHE: dict[str, Any] = {}


def parse(text: str):
    node = _CACHE.get(text)
    if node is None:
        node = _CACHE[text] = _Parser(tokenize(text)).parse()
    return node


def uses_status_function(text: str) -> bool:
    def walk(node) -> bool:
        if not isinstance(node, tuple):
            return False
        if node[0] == "call" and node[1] in STATUS_FUNCTIONS:
            return True
        return any(walk(part) for part in node[1:] if isinstance(part, tuple)) or (
            node[0] == "call" and any(walk(arg) for arg in node[2]))
    return walk(parse(text))


# ---- GitHub's value rules ----
class _Filtered(list):
    """The result of `.*`: a later `.name` maps over it."""


def truthy(value: Any) -> bool:
    if value is None or value is False:
        return False
    if isinstance(value, (int, float)) and not isinstance(value, bool):
        return not (value == 0 or (isinstance(value, float) and math.isnan(value)))
    if isinstance(value, str):
        return value != ""
    return True


def to_number(value: Any) -> float:
    if value is None:
        return 0.0
    if isinstance(value, bool):
        return 1.0 if value else 0.0
    if isinstance(value, (int, float)):
        return float(value)
    if isinstance(value, str):
        s = value.strip()
        if s == "":
            return 0.0
        try:
            return float(int(s, 16)) if s.lower().startswith("0x") else float(s)
        except ValueError:
            return math.nan
    return math.nan


def to_string(value: Any) -> str:
    if value is None:
        return ""
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, float):
        if math.isnan(value):
            return "NaN"
        if value.is_integer():
            return str(int(value))
        return repr(value)
    if isinstance(value, int):
        return str(value)
    if isinstance(value, str):
        return value
    if isinstance(value, (list, tuple)):
        return "Array"
    return "Object"


def _kind(value: Any) -> str:
    if value is None:
        return "null"
    if isinstance(value, bool):
        return "bool"
    if isinstance(value, (int, float)):
        return "num"
    if isinstance(value, str):
        return "str"
    return "obj"


def loose_equal(a: Any, b: Any) -> bool:
    ka, kb = _kind(a), _kind(b)
    if ka == kb:
        if ka == "str":
            return a.casefold() == b.casefold()
        if ka == "num":
            return float(a) == float(b)
        if ka == "obj":
            return a is b
        return a == b
    if ka == "obj" or kb == "obj":
        return False
    return to_number(a) == to_number(b)


def _compare(op: str, a: Any, b: Any) -> bool:
    if op == "==":
        return loose_equal(a, b)
    if op == "!=":
        return not loose_equal(a, b)
    if _kind(a) == "str" and _kind(b) == "str":
        x, y = a.casefold(), b.casefold()
    else:
        x, y = to_number(a), to_number(b)
        if math.isnan(x) or math.isnan(y):
            return False
    return {"<": x < y, "<=": x <= y, ">": x > y, ">=": x >= y}[op]


def _get(obj: Any, name: str) -> Any:
    if isinstance(obj, _Filtered):
        out = _Filtered()
        for item in obj:
            v = _get(item, name)
            if v is not None:
                out.append(v)
        return out
    if isinstance(obj, Mapping):
        if name in obj:
            return obj[name]
        low = name.casefold()
        for key in obj:
            if isinstance(key, str) and key.casefold() == low:
                return obj[key]
        return None
    if isinstance(obj, (list, tuple)) and isinstance(name, (int, float)) and not isinstance(name, bool):
        i = int(name)
        return obj[i] if 0 <= i < len(obj) else None
    return None


def _format(template: str, *args: Any) -> str:
    out, i = [], 0
    while i < len(template):
        c = template[i]
        if c == "{" and template.startswith("{{", i):
            out.append("{")
            i += 2
        elif c == "}" and template.startswith("}}", i):
            out.append("}")
            i += 2
        elif c == "{":
            end = template.index("}", i)
            out.append(to_string(args[int(template[i + 1:end])]))
            i = end + 1
        else:
            out.append(c)
            i += 1
    return "".join(out)


def _to_json(value: Any) -> str:
    return json.dumps(value, indent=2)


class Evaluator:
    """Evaluate against a context dict: {'github': {...}, 'needs': {...}, ...}.

    status: {'success': fn, 'failure': fn, 'cancelled': fn} (always() is True).
    hash_files: fn(patterns) -> str, '' when nothing matches.
    """

    def __init__(self, context: Mapping[str, Any], status: Mapping[str, Callable[[], bool]] | None = None,
                 hash_files: Callable[[list[str]], str] | None = None):
        self.context = context
        self.status = status or {}
        self.hash_files = hash_files or (lambda patterns: "")

    def eval(self, text: str) -> Any:
        return self._eval(parse(text))

    def _eval(self, node) -> Any:
        tag = node[0]
        if tag == "lit":
            return node[1]
        if tag == "ctx":
            return _get(self.context, node[1])
        if tag == "prop":
            return _get(self._eval(node[1]), node[2])
        if tag == "index":
            obj = self._eval(node[1])
            key = self._eval(node[2])
            if isinstance(obj, (list, tuple)) and not isinstance(obj, _Filtered):
                return _get(obj, to_number(key))
            return _get(obj, to_string(key))
        if tag == "star":
            obj = self._eval(node[1])
            if isinstance(obj, Mapping):
                return _Filtered(obj.values())
            if isinstance(obj, (list, tuple)):
                return _Filtered(obj)
            return _Filtered()
        if tag == "not":
            return not truthy(self._eval(node[1]))
        if tag == "and":
            left = self._eval(node[1])
            return self._eval(node[2]) if truthy(left) else left
        if tag == "or":
            left = self._eval(node[1])
            return left if truthy(left) else self._eval(node[2])
        if tag == "cmp":
            return _compare(node[1], self._eval(node[2]), self._eval(node[3]))
        if tag == "call":
            return self._call(node[1], node[2])
        raise ExprError(f"unknown node {tag}")

    def _call(self, name: str, arg_nodes) -> Any:
        if name == "always":
            return True
        if name in ("success", "failure", "cancelled"):
            fn = self.status.get(name)
            if fn is None:
                raise ExprError(f"{name}() is not available here")
            return bool(fn())
        args = [self._eval(a) for a in arg_nodes]
        if name == "contains":
            hay, needle = args
            if isinstance(hay, (list, tuple)):
                return any(loose_equal(item, needle) for item in hay)
            return to_string(needle).casefold() in to_string(hay).casefold()
        if name == "startswith":
            return to_string(args[0]).casefold().startswith(to_string(args[1]).casefold())
        if name == "endswith":
            return to_string(args[0]).casefold().endswith(to_string(args[1]).casefold())
        if name == "format":
            return _format(to_string(args[0]), *args[1:])
        if name == "join":
            sep = to_string(args[1]) if len(args) > 1 else ","
            if isinstance(args[0], (list, tuple)):
                return sep.join(to_string(v) for v in args[0])
            return to_string(args[0])
        if name == "tojson":
            return _to_json(args[0])
        if name == "fromjson":
            try:
                return json.loads(to_string(args[0]))
            except ValueError as error:
                raise ExprError(f"fromJSON of {to_string(args[0])[:60]!r}: {error}") from error
        if name == "hashfiles":
            return self.hash_files([to_string(a) for a in args])
        raise ExprError(f"unknown function {name}()")


# ---- `${{ }}` in workflow values ----
def _pieces(text: str) -> list[tuple[bool, str]]:
    """[(is_expression, text)] using the same rule as scripts/ci/gh_expressions.py: an expression ends at the first
    `}}` outside a single-quoted literal."""
    out: list[tuple[bool, str]] = []
    pos = 0
    while True:
        start = text.find("${{", pos)
        if start == -1:
            if pos < len(text):
                out.append((False, text[pos:]))
            return out
        if start > pos:
            out.append((False, text[pos:start]))
        i, quoted = start + 3, False
        while i < len(text):
            if text[i] == "'":
                if quoted and text.startswith("''", i):
                    i += 2
                    continue
                quoted = not quoted
            elif not quoted and text.startswith("}}", i):
                break
            i += 1
        else:
            raise ExprError(f"unterminated ${{{{ in {text[start:start + 60]!r}")
        out.append((True, text[start + 3:i]))
        pos = i + 2


def render(value: Any, ev: Evaluator) -> Any:
    """A workflow value with `${{ }}` in it: one whole expression keeps its type, anything else is joined text."""
    if not isinstance(value, str):
        return value
    pieces = _pieces(value)
    if len(pieces) == 1 and pieces[0][0]:
        return ev.eval(pieces[0][1])
    if not any(is_expr for is_expr, _ in pieces):
        return value
    return "".join(to_string(ev.eval(t)) if is_expr else t for is_expr, t in pieces)


def condition_text(value: Any) -> str | None:
    """The expression of an `if:` value (None: no condition). `${{ x }}` around the whole value is dropped."""
    if value is None:
        return None
    if isinstance(value, bool):
        return "true" if value else "false"
    text = str(value).strip()
    pieces = _pieces(text)
    if len(pieces) == 1 and pieces[0][0]:
        return pieces[0][1].strip()
    if any(is_expr for is_expr, _ in pieces):
        # GitHub renders it as text; the text is then read as truthy when not empty. Rare; keep it a literal.
        return None if not text else text
    return text


def check_condition(value: Any, ev: Evaluator) -> bool:
    text = condition_text(value)
    if text is None:
        return bool(ev.status.get("success", lambda: True)())
    if "${{" in text:
        return truthy(render(text, ev))
    if not uses_status_function(text):
        if not ev.status.get("success", lambda: True)():
            return False
    return truthy(ev.eval(text))
