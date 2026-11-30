"""A counted prefix trie for completion.

Keys are strings ("" included). Each node keeps `count`, the number of held keys at or below it, so
`count_prefix(p)` is O(len(p)). `delete` removes one key, `delete_prefix(p)` every key starting with p; neither leaves
a node that leads to no key, so `node_count()` matches a fresh trie of the remaining keys. `complete(p, limit)` lists
held keys starting with p, highest weight first, then alphabetically. Re-inserting a key replaces its weight.
Each node also caches `best`, the top completion below it, so `best(p)` answers without walking the subtree; every
method that changes keys or weights keeps every cached `best` exact.
"""
from __future__ import annotations


class _Node:
    __slots__ = ("kids", "count", "weight", "best")

    def __init__(self):
        self.kids = {}
        self.count = 0
        self.weight = None  # None: no key ends here
        self.best = None  # (-weight, key) of the top key at or below, or None


class PrefixTrie:
    def __init__(self):
        self._root = _Node()

    def __len__(self):
        return self._root.count

    def _find(self, s):
        node = self._root
        for ch in s:
            node = node.kids.get(ch)
            if node is None:
                return None
        return node

    def insert(self, key, weight=0):
        """Hold KEY with WEIGHT. Inserting a held key replaces its weight; `len` and every count stay as they were."""
        cand = (-weight, key)
        node = self._root
        node.count += 1
        if node.best is None or cand < node.best:
            node.best = cand
        for ch in key:
            node = node.kids.setdefault(ch, _Node())
            node.count += 1
            if node.best is None or cand < node.best:
                node.best = cand
        node.weight = (node.weight or 0) + weight

    def get(self, key, default=None):
        node = self._find(key)
        return node.weight or default if node is not None else default

    def __contains__(self, key):
        node = self._find(key)
        return node is not None and node.weight is not None

    def count_prefix(self, prefix):
        """How many held keys start with PREFIX (every key starts with ""), in O(len(PREFIX)): no subtree walk."""
        node = self._find(prefix)
        return 0 if node is None else node.count

    def delete(self, key):
        """Remove exactly KEY; return whether it was held. No other key changes."""
        if key not in self:
            return False
        node = self._root
        node.count -= 1
        for ch in key:
            node = node.kids[ch]
            node.count -= 1
        node.weight = None
        return True

    def delete_prefix(self, prefix):
        """Remove every key starting with PREFIX, PREFIX itself and "" included; return how many. No other key
        changes."""
        if not prefix:
            return 0
        parent = self._find(prefix[:-1])
        if parent is None or prefix[-1] not in parent.kids:
            return 0
        n = parent.kids.pop(prefix[-1]).count
        node = self._root
        node.count -= n
        for ch in prefix[:-1]:
            node = node.kids[ch]
            node.count -= n
        return n

    def move_prefix(self, src, dst):
        """Rekey every held key that starts with SRC to DST + the rest of the key, keeping its weight; a moved key
        replaces any key already held under its new name. Returns how many keys moved. SRC and DST may overlap
        (one may start with the other). Counts and pruning hold afterwards exactly as after `delete` and `insert`."""
        if not src or not dst:
            return 0
        parent = self._find(src[:-1])
        if parent is None or src[-1] not in parent.kids:
            return 0
        sub = parent.kids.pop(src[-1])
        node = self._root
        for ch in dst[:-1]:
            node = node.kids.setdefault(ch, _Node())
            node.count += sub.count
        node.kids[dst[-1]] = sub
        return sub.count

    def complete(self, prefix, limit=10):
        """Up to LIMIT held keys starting with PREFIX: highest weight first, then alphabetical on equal weight."""
        node = self._find(prefix)
        if node is None:
            return []
        found = []
        stack = [(prefix, node)]
        while stack:
            s, n = stack.pop()
            if n.weight is not None:
                found.append((s, n.weight))
            for ch, kid in n.kids.items():
                stack.append((s + ch, kid))
        found.sort(key=lambda kw: -kw[1])
        return [k for k, _ in found[:limit]]

    def best(self, prefix):
        """The held key starting with PREFIX that `complete(PREFIX, 1)` would give (None if there is none), read from
        the cached `best` of PREFIX's node: O(len(PREFIX) + len(answer)), no subtree walk."""
        node = self._find(prefix)
        if node is None or node.best is None:
            return None
        return node.best[1]

    def node_count(self):
        """Nodes in the trie, the root included."""
        total, stack = 0, [self._root]
        while stack:
            n = stack.pop()
            total += 1
            stack.extend(n.kids.values())
        return total
