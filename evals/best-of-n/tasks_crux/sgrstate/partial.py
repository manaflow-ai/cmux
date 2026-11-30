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
_FLAGS_OFF = {22: ("bold",), 23: ("italic",), 27: ("inverse",), 29: ("strike",)}


def _parse(params: str) -> list[int]:
    out = []
    for part in params.split(";"):
        part = part.split(":")[0]
        try:
            out.append(int(part) if part else 0)
        except ValueError:
            out.append(-1)
    return out or [0]


def apply_sgr(state: Attrs, params: str) -> Attrs:
    s = state
    ps = _parse(params)
    i = 0
    while i < len(ps):
        p = ps[i]
        i += 1
        if p in (38, 48):
            key = "fg" if p == 38 else "bg"
            if i < len(ps) and ps[i] == 5 and i + 1 < len(ps):
                s = replace(s, **{key: ("idx", ps[i + 1])})
                i += 2
            elif i < len(ps) and ps[i] == 2 and i + 3 < len(ps):
                s = replace(s, **{key: ("rgb", ps[i + 1], ps[i + 2], ps[i + 3])})
                i += 4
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
            s = replace(s, fg=("idx", p - 90))
        elif 100 <= p <= 107:
            s = replace(s, bg=("idx", p - 100))
        elif p == 39:
            s = replace(s, fg=None)
        elif p == 49:
            s = replace(s, bg=None)
    return s
