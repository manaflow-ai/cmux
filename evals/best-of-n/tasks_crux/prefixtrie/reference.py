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

    def _refresh(self, key):
        """Recompute `best` bottom-up on the existing path toward KEY."""
        path, node = [self._root], self._root
        for ch in key:
            node = node.kids.get(ch)
            if node is None:
                break
            path.append(node)
        for depth in range(len(path) - 1, -1, -1):
            n = path[depth]
            b = (-n.weight, key[:depth]) if n.weight is not None else None
            for kid in n.kids.values():
                if kid.best is not None and (b is None or kid.best < b):
                    b = kid.best
            n.best = b

    def _find(self, s):
        node = self._root
        for ch in s:
            node = node.kids.get(ch)
            if node is None:
                return None
        return node

    def insert(self, key, weight=0):
        """Hold KEY with WEIGHT. Inserting a held key replaces its weight; `len` and every count stay as they were."""
        node = self._find(key)
        if node is not None and node.weight is not None:
            node.weight = weight
            self._refresh(key)
            return
        node = self._root
        node.count += 1
        for ch in key:
            node = node.kids.setdefault(ch, _Node())
            node.count += 1
        node.weight = weight
        self._refresh(key)

    def get(self, key, default=None):
        node = self._find(key)
        return default if node is None or node.weight is None else node.weight

    def __contains__(self, key):
        node = self._find(key)
        return node is not None and node.weight is not None

    def count_prefix(self, prefix):
        """How many held keys start with PREFIX (every key starts with ""), in O(len(PREFIX)): no subtree walk."""
        node = self._find(prefix)
        return 0 if node is None else node.count

    def _remove(self, path_key, gone, cut_subtree):
        """Subtract GONE from every node on the path to PATH_KEY, pruning nodes whose count hits 0."""
        node = self._root
        node.count -= gone
        for ch in path_key:
            child = node.kids[ch]
            child.count -= gone
            if child.count == 0:
                del node.kids[ch]
                break
            node = child
        else:
            if cut_subtree:
                node.kids.clear()
            node.weight = None
        self._refresh(path_key)

    def delete(self, key):
        """Remove exactly KEY; return whether it was held. No other key changes."""
        if key not in self:
            return False
        self._remove(key, 1, False)
        return True

    def delete_prefix(self, prefix):
        """Remove every key starting with PREFIX, PREFIX itself and "" included; return how many. No other key
        changes."""
        node = self._find(prefix)
        if node is None or node.count == 0:
            return 0
        n = node.count
        if prefix == "":
            self._root = _Node()
            return n
        self._remove(prefix, n, True)
        return n

    def move_prefix(self, src, dst):
        """Rekey every held key that starts with SRC to DST + the rest of the key, keeping its weight; a moved key
        replaces any key already held under its new name. Returns how many keys moved. SRC and DST may overlap
        (one may start with the other). Counts and pruning hold afterwards exactly as after `delete` and `insert`."""
        node = self._find(src)
        if node is None or node.count == 0:
            return 0
        moved = []
        stack = [("", node)]
        while stack:
            s, n = stack.pop()
            if n.weight is not None:
                moved.append((s, n.weight))
            for ch, kid in n.kids.items():
                stack.append((s + ch, kid))
        self.delete_prefix(src)
        for rest, w in moved:
            self.insert(dst + rest, w)
        return len(moved)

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
        found.sort(key=lambda kw: (-kw[1], kw[0]))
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
