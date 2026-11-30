"""SGR (Select Graphic Rendition, `ESC [ ... m`) handling for the terminal's cell attributes.

`apply_sgr(state, params)` takes the current `Attrs` and the raw parameter string between `ESC[` and `m`
("1;31", "38;5;208", "" ...) and returns the new `Attrs`. Colors are `None` (the terminal default),
`("idx", n)` for a palette index 0-255, or `("rgb", r, g, b)`.
"""
from __future__ import annotations

from dataclasses import dataclass, replace


@dataclass(frozen=True)
class Attrs:
    fg: tuple | None = None
    bg: tuple | None = None
    bold: bool = False
    dim: bool = False
    italic: bool = False
    underline: str | None = None
    inverse: bool = False
    strike: bool = False


_FLAGS_ON = {1: "bold", 2: "dim", 3: "italic", 7: "inverse", 9: "strike"}
_FLAGS_OFF = {22: ("bold", "dim"), 23: ("italic",), 27: ("inverse",), 29: ("strike",)}
_UL = {0: None, 1: "single", 2: "double", 3: "curly", 4: "dotted", 5: "dashed"}


def _num(text: str):
    if text == "":
        return 0
    return int(text) if text.isdigit() else None


def _color(vals):
    """vals: the numbers after 38/48 (None for a non-number). A color tuple, or None when invalid."""
    if not vals:
        return None
    if vals[0] == 5 and len(vals) >= 2 and vals[1] is not None and 0 <= vals[1] <= 255:
        return ("idx", vals[1])
    if vals[0] == 2 and len(vals) >= 4 and all(v is not None and 0 <= v <= 255 for v in vals[1:4]):
        return ("rgb", vals[1], vals[2], vals[3])
    return None


def apply_sgr(state: Attrs, params: str) -> Attrs:
    s = state
    parts = params.split(";")
    i = 0
    while i < len(parts):
        part = parts[i]
        i += 1
        if ":" in part:
            subs = part.split(":")
            head = _num(subs[0])
            if head in (38, 48):
                rest = subs[1:]
                if len(rest) >= 1 and rest[0] == "2" and len(rest) == 5 and rest[1] == "":
                    rest = rest[:1] + rest[2:]
                c = _color([_num(x) for x in rest]) if all(x != "" for x in rest) else None
                if c is not None:
                    s = replace(s, **{"fg" if head == 38 else "bg": c})
            elif head == 4 and len(subs) == 2:
                v = _num(subs[1]) if subs[1] != "" else None
                if v in _UL:
                    s = replace(s, underline=_UL[v])
            continue
        p = _num(part)
        if p is None:
            continue
        if p in (38, 48):
            kind = _num(parts[i]) if i < len(parts) else None
            need = 1 if kind == 5 else 3 if kind == 2 else 0
            vals = [_num(x) for x in parts[i:i + 1 + need]]
            i += 1 + need if kind in (5, 2) else (1 if i < len(parts) else 0)
            c = _color(vals) if len(vals) == 1 + need else None
            if c is not None:
                s = replace(s, **{"fg" if p == 38 else "bg": c})
        elif p == 0:
            s = Attrs()
        elif p in _FLAGS_ON:
            s = replace(s, **{_FLAGS_ON[p]: True})
        elif p in _FLAGS_OFF:
            s = replace(s, **{name: False for name in _FLAGS_OFF[p]})
        elif p == 4:
            s = replace(s, underline="single")
        elif p == 21:
            s = replace(s, underline="double")
        elif p == 24:
            s = replace(s, underline=None)
        elif 30 <= p <= 37:
            s = replace(s, fg=("idx", p - 30))
        elif 40 <= p <= 47:
            s = replace(s, bg=("idx", p - 40))
        elif 90 <= p <= 97:
            s = replace(s, fg=("idx", p - 90 + 8))
        elif 100 <= p <= 107:
            s = replace(s, bg=("idx", p - 100 + 8))
        elif p == 39:
            s = replace(s, fg=None)
        elif p == 49:
            s = replace(s, bg=None)
    return s
