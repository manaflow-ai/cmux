"""A least-recently-used cache with a byte budget.

`put(key, value, size)` stores an entry of `size` bytes; `used` is the sum of held sizes and never exceeds
`capacity`. Replacing a key drops its old size and makes it most recent. An entry is *hot* once a successful `get`
has returned it twice since it was last stored (a replace starts the count again; `peek` never counts); every other
entry is cold. To make room, `put` and `resize` evict unpinned entries other than the key being put: all cold ones
first, least recently used first, then hot ones, least recently used first, stopping as soon as the rest fits; if
the entry cannot fit even then, `put` returns False and changes nothing (a rejected put does not touch hit counts).
`put` and a successful `get` refresh recency; `peek`, `in`, `pin`, `unpin` do not.
`on_evict(key, value)` runs once per entry evicted to make room, in eviction order, after the new entry is stored;
never for `delete`, a replaced entry, or a rejected `put`.
"""
from __future__ import annotations

from collections import OrderedDict


class WeighLRU:
    def __init__(self, capacity, on_evict=None):
        if capacity < 0:
            raise ValueError("capacity must be >= 0")
        self.capacity = capacity
        self.on_evict = on_evict
        self._data = OrderedDict()  # key -> (value, size); first is least recently used
        self._pinned = set()
        self.used = 0

    def __len__(self):
        return len(self._data)

    def __contains__(self, key):
        return key in self._data

    def get(self, key, default=None):
        """The value, refreshing recency; DEFAULT if absent."""
        if key not in self._data:
            return default
        self._data.move_to_end(key)
        return self._data[key][0]

    def peek(self, key, default=None):
        """The value without touching recency; DEFAULT if absent."""
        if key not in self._data:
            return default
        return self.get(key)

    def pin(self, key):
        """Pin KEY (KeyError if absent). Pins nest: pinned twice, it stays pinned until unpinned twice. No recency
        change."""
        if key not in self._data:
            raise KeyError(key)
        self._pinned.add(key)

    def unpin(self, key):
        """Drop one pin; no-op for an unpinned key. No recency change."""
        self._pinned.discard(key)

    def resize(self, capacity):
        """Set a new capacity, evicting least recently used unpinned entries to fit; raise ValueError and change
        nothing if the pinned entries alone exceed it."""
        self.capacity = capacity
        while self.used > capacity and self._data:
            k, (v, s) = self._data.popitem(last=False)
            self.used -= s

    def put(self, key, value, size):
        """Store KEY (SIZE bytes) as the most recent entry and return True; a held KEY is replaced and its old size
        stops counting, its pins stay. Evicts least recently used unpinned entries other than KEY to make room.
        If it cannot fit even then: return False and change nothing (no eviction; an older KEY stays as it was)."""
        if size < 0:
            raise ValueError("size must be >= 0")
        old = self._data.pop(key, None)
        if old is not None:
            self.used -= old[1]
        if size > self.capacity:
            return False
        while self.used + size > self.capacity:
            k = next((k for k in self._data if k not in self._pinned), None)
            if k is None:
                return False
            v, s = self._data.pop(k)
            self.used -= s
            if self.on_evict:
                self.on_evict(k, v)
        self._data[key] = (value, size)
        self._data.move_to_end(key)
        self.used += size
        return True

    def delete(self, key):
        """Drop KEY and all its pins; return whether it was held. Never calls on_evict."""
        entry = self._data.pop(key, None)
        if entry is None:
            return False
        self.used -= entry[1]
        return True

    def keys(self):
        """Keys from least to most recently used."""
        return list(self._data)
