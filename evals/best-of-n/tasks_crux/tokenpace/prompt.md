Fix `tokenpace.py`, the token-bucket limiter the agent gateway uses to pace model calls per key.

Bug report: "Our host clock stepped back 5 seconds (NTP) and then caught up. Right after, a key with rate 1/s and
burst 2 was allowed 7 calls in a row instead of 2."

Contract (the module docstring says the same; every rule holds, not only the reported one):
- `Bucket(rate, burst)` starts full (`burst` tokens). Before any `allow` or `retry_after` at time `now`, it refills
  `rate` tokens per second elapsed since the latest time it has seen, capped at `burst`.
- Time never runs backward for a bucket: a `now` earlier than the latest seen adds nothing, and the latest seen stays
  where it was (so the span is not counted again when the clock catches up).
- `allow(now, cost=1)` takes `cost` tokens and returns True if that many are there; otherwise it takes nothing and
  returns False. A cost above `burst` can never succeed and raises ValueError; so do a cost, rate or burst <= 0.
- `retry_after(now, cost=1)` returns the seconds from `now` until `allow(now + s, cost)` would succeed (0.0 if it
  would now), and changes nothing.
- `Limiter(rate, burst)` keeps one bucket per key; `Limiter.allow(key, now, cost=1)` uses the key's bucket, made
  full at first use. `Limiter.forget_idle(now)` drops buckets that are full at `now` and returns how many it
  dropped (a full bucket behaves as a new one would).
- Keep the public API as it is.
