"""A small INI reader for cmux profile files: parse(text) -> {section: {key: value}}; get(conf, section, key)."""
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


def _take_join(raw, section, key):
    """A value ending in an unquoted backslash joins the next line: drop the backslash, return the key."""
    v = raw[section][key]
    if v.endswith("\\") and not v.endswith("\\\\"):
        raw[section][key] = v[:-1]
        return key
    return None


def parse(text: str) -> dict[str, dict[str, str]]:
    raw: dict[str, dict[str, str]] = {}
    section = None
    last_key = None
    joining = None
    for lineno, line in enumerate(text.splitlines(), 1):
        stripped = line.strip()
        if not stripped and joining is None:
            last_key = None
            continue
        if stripped[0] in "#;":
            continue
        if joining is not None:
            raw[section][joining] += _strip_comment(stripped)
            joining = _take_join(raw, section, joining)
            continue
        if line[0] in " \t" and last_key is not None:
            raw[section][last_key] += "\n" + _strip_comment(stripped)
            joining = _take_join(raw, section, last_key)
            continue
        if stripped.startswith("["):
            stripped = _strip_comment(stripped)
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
        joining = _take_join(raw, section, key)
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
            if name not in conf.get(sec, {}) and name in conf.get("", {}):
                sec = ""
            if sec not in conf or name not in conf[sec]:
                raise InterpolationError(f"no {sec}:{name} (in {section}:{key})")
            out.append(_interpolate(conf, sec, name, stack + ((section, key),)))
            i = end + 1
        else:
            out.append(value[i])
            i += 1
    return "".join(out)


def get(conf: dict, section: str, key: str, default=None):
    key = key.lower()
    if key in conf.get(section, {}):
        return conf[section][key]
    return conf.get("", {}).get(key, default)
