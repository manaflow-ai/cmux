"""A least-recently-used cache with a byte budget.

`put(key, value, size)` stores an entry of `size` bytes; `used` is the sum of held sizes and never exceeds
`capacity`. Replacing a key drops its old size and makes it most recent. To make room, `put` evicts the least
recently used unpinned entries other than the key being put; if the entry cannot fit even then, `put` returns False
and changes nothing. `put` and a successful `get` refresh recency; `peek`, `in`, `pin`, `unpin` do not.
`on_evict(key, value)` runs once per entry evicted to make room, oldest first, after the new entry is stored; never
for `delete`, a replaced entry, or a rejected `put`.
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
        self._pinned = {}  # key -> pin depth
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
        entry = self._data.get(key)
        return default if entry is None else entry[0]

    def pin(self, key):
        """Pin KEY (KeyError if absent). Pins nest: pinned twice, it stays pinned until unpinned twice. No recency
        change."""
        if key not in self._data:
            raise KeyError(key)
        self._pinned[key] = self._pinned.get(key, 0) + 1

    def unpin(self, key):
        """Drop one pin; no-op for an unpinned key. No recency change."""
        depth = self._pinned.get(key, 0)
        if depth <= 1:
            self._pinned.pop(key, None)
        else:
            self._pinned[key] = depth - 1

    def resize(self, capacity):
        """Set a new capacity, evicting least recently used unpinned entries to fit; raise ValueError and change
        nothing if the pinned entries alone exceed it."""
        if capacity < 0:
            raise ValueError("capacity must be >= 0")
        need = self.used - capacity
        victims = []
        for k, (_, s) in self._data.items():
            if need <= 0:
                break
            if k in self._pinned:
                continue
            victims.append(k)
            need -= s
        if need > 0:
            raise ValueError("pinned entries exceed the new capacity")
        self.capacity = capacity
        evicted = []
        for k in victims:
            v, s = self._data.pop(k)
            self.used -= s
            evicted.append((k, v))
        if self.on_evict:
            for k, v in evicted:
                self.on_evict(k, v)

    def put(self, key, value, size):
        """Store KEY (SIZE bytes) as the most recent entry and return True; a held KEY is replaced and its old size
        stops counting, its pins stay. Evicts least recently used unpinned entries other than KEY to make room.
        If it cannot fit even then: return False and change nothing (no eviction; an older KEY stays as it was)."""
        if size < 0:
            raise ValueError("size must be >= 0")
        old = self._data.get(key)
        base = self.used - (old[1] if old else 0)
        need = base + size - self.capacity
        victims = []
        if need > 0:
            for k, (_, s) in self._data.items():
                if need <= 0:
                    break
                if k == key or k in self._pinned:
                    continue
                victims.append(k)
                need -= s
            if need > 0:
                return False
        evicted = []
        for k in victims:
            v, s = self._data.pop(k)
            self.used -= s
            evicted.append((k, v))
        if old is not None:
            del self._data[key]
            self.used -= old[1]
        self._data[key] = (value, size)
        self.used += size
        if self.on_evict:
            for k, v in evicted:
                self.on_evict(k, v)
        return True

    def delete(self, key):
        """Drop KEY and all its pins; return whether it was held. Never calls on_evict."""
        entry = self._data.pop(key, None)
        if entry is None:
            return False
        self.used -= entry[1]
        self._pinned.pop(key, None)
        return True

    def keys(self):
        """Keys from least to most recently used."""
        return list(self._data)
