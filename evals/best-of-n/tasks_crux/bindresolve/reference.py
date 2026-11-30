"""Key-binding resolution with multi-key chords and scopes.

`Resolver(bindings)` takes `(scope, keys, action)` tuples. `feed(key, scope)` is called once per key press with the
focused scope and returns the actions to run now; `flush()` is called when the chord timeout fires.
"""
from __future__ import annotations

_MODS = ("cmd", "ctrl", "alt", "shift")


def _norm(key: str) -> str:
    parts = key.lower().split("+")
    mods = sorted({p for p in parts[:-1]}, key=_MODS.index)
    return "+".join(mods + [parts[-1]])


class Resolver:
    def __init__(self, bindings):
        self.bindings = [(scope, tuple(_norm(k) for k in keys.split()), action) for scope, keys, action in bindings]
        self.pending: list[str] = []
        self.scope = "global"

    def _table(self, scope):
        table = {}
        for s, k, a in self.bindings:
            if s == "global":
                table.setdefault(k, {})["global"] = a
        for s, k, a in self.bindings:
            if s == scope and s != "global":
                table.setdefault(k, {})["pane"] = a
        merged = {k: v.get("pane", v.get("global")) for k, v in table.items()}
        return {k: a for k, a in merged.items() if a is not None}

    def _resolve(self, keys, final):
        """Resolve a key list; returns (actions, still-pending keys). final=True: nothing more is coming."""
        table = self._table(self.scope)
        out = []
        while keys:
            seq = tuple(keys)
            longer = any(len(k) > len(seq) and k[:len(seq)] == seq for k in table)
            if longer and not final:
                return out, keys
            best = 0
            for n in range(len(keys), 0, -1):
                if tuple(keys[:n]) in table:
                    best = n
                    break
            if best:
                out.append(table[tuple(keys[:best])])
                keys = keys[best:]
            else:
                keys = keys[1:]
        return out, []

    def feed(self, key: str, scope: str = "global") -> list:
        out = []
        if self.pending and scope != self.scope:
            out = self.flush()
        self.scope = scope
        more, self.pending = self._resolve(self.pending + [_norm(key)], final=False)
        return out + more

    def flush(self) -> list:
        out, self.pending = self._resolve(self.pending, final=True)
        return out
