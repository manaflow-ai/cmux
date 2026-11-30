"""Key-binding resolution with multi-key chords and scopes.

`Resolver(bindings)` takes `(scope, keys, action)` tuples. `feed(key, scope)` is called once per key press with the
focused scope and returns the actions to run now; `flush()` is called when the chord timeout fires.
"""
from __future__ import annotations


class Resolver:
    def __init__(self, bindings):
        self.bindings = [(scope, tuple(keys.split()), action) for scope, keys, action in bindings]
        self.pending: list[str] = []
        self.scope = "global"

    def _visible(self, scope):
        return [(k, a) for s, k, a in self.bindings if s in ("global", scope)]

    def feed(self, key: str, scope: str = "global") -> list:
        self.scope = scope
        self.pending.append(key)
        seq = tuple(self.pending)
        vis = self._visible(scope)
        for keys, action in vis:
            if keys == seq:
                self.pending = []
                return [action]
        if any(keys[:len(seq)] == seq for keys, _ in vis):
            return []
        self.pending = []
        return []

    def flush(self) -> list:
        self.pending = []
        return []
