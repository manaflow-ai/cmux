Fix `weighlru.py`, the byte-budgeted LRU cache that holds decoded thumbnails in our image pipeline.

Bug report: "After a burst of re-renders, the cache reports `used` far above what it actually holds, and it starts
evicting thumbnails that should easily fit. It seems to happen when the same key is `put` again with a new image."

Contract (the module docstring says the same):
- `put(key, value, size)` stores an entry weighing `size` bytes and returns `True`. `used` is always the sum of the
  sizes of the entries held, and never exceeds `capacity` after any call returns.
- `put` of a key already held replaces it: its old size stops counting, and the key becomes the most recently used.
- To make room, `put` evicts least recently used entries first, but never a pinned one (`pin(key)` / `unpin(key)`),
  and never the key being put. If the entry cannot fit even after evicting every unpinned entry, `put` returns
  `False` and changes nothing at all: no eviction, and an older entry under that key stays as it was.
- Pins nest: an entry pinned twice stays pinned until it is unpinned twice. `unpin` of an unpinned key does
  nothing. Replacing a pinned key with `put` keeps its pins; `delete` drops the entry and all its pins.
- `resize(capacity)` sets a new capacity and evicts least recently used unpinned entries until `used` fits, calling
  `on_evict` for each, oldest first. If the pinned entries alone exceed the new capacity, it raises `ValueError` and
  changes nothing, the capacity included.
- Recency: `put` and a successful `get` make a key the most recently used; `peek`, `in`, `pin` and `unpin` never
  change recency.
- `on_evict(key, value)` is called once for each entry `put` or `resize` evicts to make room, oldest first, after the new entry
  is stored. It is not called for `delete`, for a replaced entry, or for a rejected `put`.
- Keep the public API as it is.
