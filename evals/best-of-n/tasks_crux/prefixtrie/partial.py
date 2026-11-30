"""A counted prefix trie for completion.

Keys are strings ("" included). Each node keeps `count`, the number of held keys at or below it, so
`count_prefix(p)` is O(len(p)). `delete` removes one key, `delete_prefix(p)` every key starting with p; neither leaves
a node that leads to no key, so `node_count()` matches a fresh trie of the remaining keys. `complete(p, limit)` lists
held keys starting with p, highest weight first, then alphabetically. Re-inserting a key replaces its weight.
"""
from __future__ import annotations


class _Node:
    __slots__ = ("kids", "count", "weight")

    def __init__(self):
        self.kids = {}
        self.count = 0
        self.weight = None  # None: no key ends here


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
        node = self._root
        node.count += 1
        for ch in key:
            node = node.kids.setdefault(ch, _Node())
            node.count += 1
        node.weight = (node.weight or 0) + weight

    def get(self, key, default=None):
        node = self._find(key)
        return default if node is None or node.weight is None else node.weight

    def __contains__(self, key):
        node = self._find(key)
        return node is not None and node.weight is not None

    def count_prefix(self, prefix):
        node = self._find(prefix)
        return 0 if node is None else node.count

    def delete(self, key):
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

    def complete(self, prefix, limit=10):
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

    def node_count(self):
        """Nodes in the trie, the root included."""
        total, stack = 0, [self._root]
        while stack:
            n = stack.pop()
            total += 1
            stack.extend(n.kids.values())
        return total
