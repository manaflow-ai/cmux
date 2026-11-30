"""A small INI reader for cmux profile files.

parse(text) returns {section: {key: value}}, sections and keys in file order, every value a str. Lines:

- `[name]` starts a section. Keys that come before any section header belong to the section "".
- `key = value` or `key: value` sets a key; the separator is whichever of "=" and ":" comes first on the line, and
  key and value are stripped of surrounding whitespace.
- A line whose first non-space character is "#" or ";" is a comment line.
- Anything else is a ParseError naming its 1-based line number.

get(conf, section, key, default=None) reads one value; key names are case-insensitive.
"""
from __future__ import annotations


class ParseError(ValueError):
    def __init__(self, lineno: int, msg: str):
        super().__init__(f"line {lineno}: {msg}")
        self.lineno = lineno


class InterpolationError(ValueError):
    pass


def _strip_comment(text: str) -> str:
    """Cut an inline comment: "#" or ";" preceded by whitespace, outside double quotes."""
    in_quote = False
    i = 0
    while i < len(text):
        c = text[i]
        if c == "\\" and in_quote:
            i += 2
            continue
        if c == '"':
            in_quote = not in_quote
        elif c in "#;" and not in_quote and i > 0 and text[i - 1] in " \t":
            return text[:i].rstrip()
        i += 1
    return text.rstrip()


def _unquote(value: str) -> str:
    if len(value) >= 2 and value[0] == '"' and value[-1] == '"':
        body, out, i = value[1:-1], [], 0
        while i < len(body):
            c = body[i]
            if c == "\\" and i + 1 < len(body) and body[i + 1] in '"\\n':
                out.append("\n" if body[i + 1] == "n" else body[i + 1])
                i += 2
                continue
            out.append(c)
            i += 1
        return "".join(out)
    return value


def _split(line: str):
    cut = [i for i in (line.find("="), line.find(":")) if i >= 0]
    if not cut:
        return None
    i = min(cut)
    return line[:i].strip(), line[i + 1:].strip()


def parse(text: str) -> dict[str, dict[str, str]]:
    raw: dict[str, dict[str, str]] = {}
    section = None
    last_key = None
    for lineno, line in enumerate(text.splitlines(), 1):
        stripped = line.strip()
        if not stripped:
            last_key = None
            continue
        if stripped[0] in "#;":
            continue
        if line[0] in " \t" and last_key is not None:
            raw[section][last_key] += "\n" + _strip_comment(stripped)
            continue
        if stripped.startswith("["):
            if not stripped.endswith("]") or not stripped[1:-1].strip():
                raise ParseError(lineno, "bad section header")
            section = stripped[1:-1].strip()
            raw.setdefault(section, {})
            last_key = None
            continue
        kv = _split(stripped)
        if kv is None or not kv[0]:
            raise ParseError(lineno, "expected key = value")
        if section is None:
            section = ""
            raw.setdefault("", {})
        key = kv[0].lower()
        raw[section][key] = _strip_comment(kv[1])
        last_key = key
    unquoted = {s: {k: _unquote(v) for k, v in keys.items()} for s, keys in raw.items()}
    return {s: {k: _interpolate(unquoted, s, k, ()) for k in keys} for s, keys in unquoted.items()}


def _interpolate(conf, section: str, key: str, stack: tuple) -> str:
    if (section, key) in stack:
        raise InterpolationError(f"cycle through {section}:{key}")
    value = conf[section][key]
    out, i = [], 0
    while i < len(value):
        if value.startswith("$$", i):
            out.append("$")
            i += 2
        elif value.startswith("${", i):
            end = value.find("}", i)
            if end < 0:
                raise InterpolationError(f"unclosed reference in {section}:{key}")
            ref = value[i + 2:end]
            sec, _, name = ref.rpartition(":") if ":" in ref else (section, "", ref)
            name = name.strip().lower()
            if sec not in conf or name not in conf[sec]:
                raise InterpolationError(f"no {sec}:{name} (in {section}:{key})")
            out.append(_interpolate(conf, sec, name, stack + ((section, key),)))
            i = end + 1
        else:
            out.append(value[i])
            i += 1
    return "".join(out)


def get(conf: dict, section: str, key: str, default=None):
    return conf.get(section, {}).get(key.lower(), default)
