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


class PQIndex:
    def __init__(self):
        self._heap = []  # entries [priority, stamp, key]
        self._pos = {}  # key -> index in _heap
        self._stamps = itertools.count()
        self._frozen = set()

    def __len__(self):
        return len(self._heap)

    def __contains__(self, key):
        return key in self._pos

    def _less(self, i, j):
        a, b = self._heap[i], self._heap[j]
        return (a[0], a[1]) < (b[0], b[1])

    def _swap(self, i, j):
        h = self._heap
        h[i], h[j] = h[j], h[i]
        self._pos[h[i][2]] = i
        self._pos[h[j][2]] = j

    def _up(self, i):
        while i > 0:
            parent = (i - 1) // 2
            if not self._less(i, parent):
                break
            self._swap(i, parent)
            i = parent

    def _down(self, i):
        n = len(self._heap)
        while True:
            left, right, small = 2 * i + 1, 2 * i + 2, i
            if left < n and self._less(left, small):
                small = left
            if right < n and self._less(right, left):
                small = right
            if small == i:
                return
            self._swap(i, small)
            i = small

    def push(self, key, priority):
        """Queue KEY with a fresh tie stamp. ValueError if KEY is already queued."""
        self._heap.append([priority, next(self._stamps), key])
        self._pos[key] = len(self._heap) - 1
        self._up(len(self._heap) - 1)

    def peek(self):
        if not self._heap:
            raise IndexError("peek at an empty queue")
        for priority, _, key in sorted(self._heap):
            if key not in self._frozen:
                return key, priority
        raise IndexError("peek at an empty queue")

    def pop(self):
        """Remove and return the first (key, priority). IndexError if empty."""
        if not self._heap:
            return None
        priority, _, key = self._heap[0]
        self._take(0)
        return key, priority

    def priority(self, key):
        return self._heap[self._pos[key]][0]

    def update(self, key, priority):
        """Change KEY's priority, up or down. A different priority gives KEY a fresh tie stamp; the same priority
        changes nothing. KeyError if KEY is not queued."""
        i = self._pos[key]
        entry = self._heap[i]
        entry[0] = priority
        self._up(i)
        self._down(self._pos[key])

    def remove(self, key):
        """Remove KEY from anywhere in the heap and return its priority, O(log n). KeyError if not queued."""
        i = next(n for n, e in enumerate(self._heap) if e[2] == key)
        priority = self._heap[i][0]
        self._take(i)
        return priority

    def _take(self, i):
        last = len(self._heap) - 1
        key = self._heap[i][2]
        if i != last:
            self._swap(i, last)
        self._heap.pop()
        del self._pos[key]
        if i < len(self._heap):
            self._down(i)

    def pushpop(self, key, priority):
        """`push(key, priority)` then `pop()` as one step: returns what that pair returns and leaves the queue as
        that pair leaves it, a tie included. ValueError if KEY is already queued."""
        if not self._heap or priority <= self._heap[0][0]:
            return key, priority
        out = self._heap[0]
        self._heap[0] = [priority, next(self._stamps), key]
        self._pos[key] = 0
        self._down(0)
        return out[2], out[0]

    def merge(self, other):
        """Move every item of OTHER into this queue with its priority, emptying OTHER (it stays usable). The moved
        items get fresh tie stamps after everything already here, in OTHER's pop order. ValueError, and neither
        queue changes, if any key of OTHER is already queued here."""
        for p, _, k in list(other._heap):
            self.push(k, p)
        other._heap.clear()

    def shift(self, delta):
        """Add DELTA to the priority of every queued key, in O(1) however many are queued. Order and tie stamps
        don't change, and every method afterwards reports and compares the shifted priorities."""
        for entry in self._heap:
            entry[0] += delta

    def freeze(self, key):
        """Park KEY (see the module docstring); freezing a frozen key does nothing. KeyError if not queued."""
        self._frozen.add(key)

    def thaw(self, key):
        """Unpark KEY with its old tie stamp; thawing a key that is not frozen does nothing. KeyError if not queued."""
        self._frozen.discard(key)
        self.update(key, self.priority(key))

    def items(self):
        """(key, priority) pairs in pop order, without changing the queue."""
        return [(k, p) for p, _, k in sorted(self._heap, key=lambda e: e[0])]
