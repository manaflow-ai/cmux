"""An indexed min-priority queue.

Each key is queued at most once with a priority. A smaller priority pops first; equal priorities pop in the order of
their tie stamps, oldest first. A key gets a fresh tie stamp when pushed, and when `update` changes its priority to a
different value; updating to the priority it already has changes nothing. `shift(delta)` moves every queued
priority at once; everything after it (pushes, updates, merges, `pushpop`) sees the shifted priorities.

`freeze(key)` parks a queued key: it stays queued (`in`, `len`, `priority`, `update`, `remove`, `shift` and `merge` all
still see it) but `peek`, `pop`, `pushpop` and `items` skip it, as if it were not there, until `thaw(key)`. Freezing
and thawing never change a key's tie stamp, so a thawed key takes back exactly the place it would have had.
Every method but `items`, `merge` and `shift` is O(log n), however many keys are frozen.
"""
from __future__ import annotations

import itertools


class _Heap:
    """A binary min-heap of [stored priority, stamp, key] entries with a key -> index map."""

    def __init__(self):
        self.h = []
        self.pos = {}

    def __len__(self):
        return len(self.h)

    def _less(self, i, j):
        a, b = self.h[i], self.h[j]
        return (a[0], a[1]) < (b[0], b[1])

    def _swap(self, i, j):
        h = self.h
        h[i], h[j] = h[j], h[i]
        self.pos[h[i][2]] = i
        self.pos[h[j][2]] = j

    def up(self, i):
        while i > 0:
            parent = (i - 1) // 2
            if not self._less(i, parent):
                break
            self._swap(i, parent)
            i = parent

    def down(self, i):
        n = len(self.h)
        while True:
            left, right, small = 2 * i + 1, 2 * i + 2, i
            if left < n and self._less(left, small):
                small = left
            if right < n and self._less(right, small):
                small = right
            if small == i:
                return
            self._swap(i, small)
            i = small

    def add(self, entry):
        self.h.append(entry)
        self.pos[entry[2]] = len(self.h) - 1
        self.up(len(self.h) - 1)

    def take(self, key):
        i = self.pos[key]
        entry = self.h[i]
        last = len(self.h) - 1
        if i != last:
            self._swap(i, last)
        self.h.pop()
        del self.pos[key]
        if i < len(self.h):
            self.up(i)
            self.down(i)
        return entry

    def resift(self, key):
        self.up(self.pos[key])
        self.down(self.pos[key])


class PQIndex:
    def __init__(self):
        self._live = _Heap()
        self._cold = _Heap()  # frozen keys
        self._stamps = itertools.count()
        self._off = 0  # stored priority + _off = real priority

    def __len__(self):
        return len(self._live) + len(self._cold)

    def __contains__(self, key):
        return key in self._live.pos or key in self._cold.pos

    def _where(self, key):
        if key in self._live.pos:
            return self._live
        if key in self._cold.pos:
            return self._cold
        raise KeyError(key)

    def push(self, key, priority):
        """Queue KEY with a fresh tie stamp. ValueError if KEY is already queued."""
        if key in self:
            raise ValueError(f"{key!r} is already queued")
        self._live.add([priority - self._off, next(self._stamps), key])

    def peek(self):
        if not self._live.h:
            raise IndexError("peek at an empty queue")
        priority, _, key = self._live.h[0]
        return key, priority + self._off

    def pop(self):
        """Remove and return the first (key, priority). IndexError if empty."""
        if not self._live.h:
            raise IndexError("pop from an empty queue")
        priority, _, key = self._live.take(self._live.h[0][2])
        return key, priority + self._off

    def priority(self, key):
        h = self._where(key)
        return h.h[h.pos[key]][0] + self._off

    def update(self, key, priority):
        """Change KEY's priority, up or down. A different priority gives KEY a fresh tie stamp; the same priority
        changes nothing. KeyError if KEY is not queued."""
        h = self._where(key)
        entry = h.h[h.pos[key]]
        if entry[0] + self._off == priority:
            return
        entry[0] = priority - self._off
        entry[1] = next(self._stamps)
        h.resift(key)

    def remove(self, key):
        """Remove KEY from anywhere in the heap and return its priority, O(log n). KeyError if not queued."""
        return self._where(key).take(key)[0] + self._off

    def pushpop(self, key, priority):
        """`push(key, priority)` then `pop()` as one step: returns what that pair returns and leaves the queue as
        that pair leaves it, a tie included. ValueError if KEY is already queued."""
        if key in self:
            raise ValueError(f"{key!r} is already queued")
        if not self._live.h or priority < self._live.h[0][0] + self._off:
            next(self._stamps)
            return key, priority
        out = self._live.take(self._live.h[0][2])
        self._live.add([priority - self._off, next(self._stamps), key])
        return out[2], out[0] + self._off

    def merge(self, other):
        """Move every item of OTHER into this queue with its priority, emptying OTHER (it stays usable). The moved
        items get fresh tie stamps after everything already here, in OTHER's pop order. ValueError, and neither
        queue changes, if any key of OTHER is already queued here."""
        clash = [k for h in (other._live, other._cold) for k in h.pos if k in self]
        if clash:
            raise ValueError(f"already queued: {clash!r}")
        moving = sorted([(e, h is other._cold) for h in (other._live, other._cold) for e in h.h],
                        key=lambda ef: (ef[0][0], ef[0][1]))
        for (p, _, k), cold in moving:
            (self._cold if cold else self._live).add([p + other._off - self._off, next(self._stamps), k])
        other._live, other._cold = _Heap(), _Heap()

    def shift(self, delta):
        """Add DELTA to the priority of every queued key, in O(1) however many are queued. Order and tie stamps
        don't change, and every method afterwards reports and compares the shifted priorities."""
        self._off += delta

    def freeze(self, key):
        """Park KEY (see the module docstring); freezing a frozen key does nothing. KeyError if not queued."""
        if self._where(key) is self._live:
            self._cold.add(self._live.take(key))

    def thaw(self, key):
        """Unpark KEY with its old tie stamp; thawing a key that is not frozen does nothing. KeyError if not queued."""
        if self._where(key) is self._cold:
            self._live.add(self._cold.take(key))

    def items(self):
        """(key, priority) pairs in pop order, without changing the queue."""
        return [(k, p + self._off) for p, _, k in sorted(self._live.h, key=lambda e: (e[0], e[1]))]
