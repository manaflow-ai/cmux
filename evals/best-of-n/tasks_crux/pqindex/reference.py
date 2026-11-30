"""An indexed min-priority queue.

Each key is queued at most once with a priority. A smaller priority pops first; equal priorities pop in the order of
their tie stamps, oldest first. A key gets a fresh tie stamp when pushed, and when `update` changes its priority to a
different value; updating to the priority it already has changes nothing.
"""
from __future__ import annotations

import itertools


class PQIndex:
    def __init__(self):
        self._heap = []  # entries [priority, stamp, key]
        self._pos = {}  # key -> index in _heap
        self._stamps = itertools.count()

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
            if right < n and self._less(right, small):
                small = right
            if small == i:
                return
            self._swap(i, small)
            i = small

    def push(self, key, priority):
        """Queue KEY with a fresh tie stamp. ValueError if KEY is already queued."""
        if key in self._pos:
            raise ValueError(f"{key!r} is already queued")
        self._heap.append([priority, next(self._stamps), key])
        self._pos[key] = len(self._heap) - 1
        self._up(len(self._heap) - 1)

    def peek(self):
        if not self._heap:
            raise IndexError("peek at an empty queue")
        priority, _, key = self._heap[0]
        return key, priority

    def pop(self):
        """Remove and return the first (key, priority). IndexError if empty."""
        if not self._heap:
            raise IndexError("pop from an empty queue")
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
        if entry[0] == priority:
            return
        entry[0] = priority
        entry[1] = next(self._stamps)
        self._up(i)
        self._down(self._pos[key])

    def remove(self, key):
        """Remove KEY from anywhere in the heap and return its priority, O(log n). KeyError if not queued."""
        i = self._pos[key]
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
            self._up(i)
            self._down(i)

    def pushpop(self, key, priority):
        """`push(key, priority)` then `pop()` as one step: returns what that pair returns and leaves the queue as
        that pair leaves it, a tie included. ValueError if KEY is already queued."""
        if key in self._pos:
            raise ValueError(f"{key!r} is already queued")
        if not self._heap or priority < self._heap[0][0]:
            return key, priority
        out = self._heap[0]
        self._pos[key] = 0
        del self._pos[out[2]]
        self._heap[0] = [priority, next(self._stamps), key]
        self._down(0)
        return out[2], out[0]

    def merge(self, other):
        """Move every item of OTHER into this queue with its priority, emptying OTHER (it stays usable). The moved
        items get fresh tie stamps after everything already here, in OTHER's pop order. ValueError, and neither
        queue changes, if any key of OTHER is already queued here."""
        clash = [k for k in other._pos if k in self._pos]
        if clash:
            raise ValueError(f"already queued: {clash!r}")
        for p, _, k in sorted(other._heap, key=lambda e: (e[0], e[1])):
            self.push(k, p)
        other._heap.clear()
        other._pos.clear()

    def items(self):
        """(key, priority) pairs in pop order, without changing the queue."""
        return [(k, p) for p, _, k in sorted(self._heap, key=lambda e: (e[0], e[1]))]
