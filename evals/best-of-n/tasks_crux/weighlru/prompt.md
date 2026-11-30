Fix `weighlru.py`, the byte-budgeted LRU cache that holds decoded thumbnails in our image pipeline.

Bug report: "After a burst of re-renders, the cache reports `used` far above what it actually holds, and it starts
evicting thumbnails that should easily fit. It seems to happen when the same key is `put` again with a new image."

Contract: after every call, `used` is the sum of the sizes held and never exceeds `capacity`, and the cache holds
exactly the entries, pins, recency order and `on_evict` calls that the module docstring and each method's docstring
describe, whichever methods ran before. Keep the public API as it is.
