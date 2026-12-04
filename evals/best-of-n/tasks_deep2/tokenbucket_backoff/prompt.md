## `tokenbucket.py`

Fix `TokenBucket` in `tokenbucket.py`, the rate limiter in front of our outbound API client.

Bug report: our job runner drains a bucket, then asks `wait_time()` how long to sleep before the next request. Ten
seconds later (the bucket refills at 1 token/s) `wait_time()` still says 1.0, while `try_acquire()` succeeds at once.
So the runner keeps sleeping when it could be sending.

Contract:
- A bucket starts full. Tokens accrue continuously at `rate` per second of clock time, but the bucket never holds
  more than `burst` tokens: time the bucket spends full earns nothing toward later.
- Every public read answers for the clock at the moment of the call. `wait_time(cost)` is exactly how long from now
  until `try_acquire(cost)` would succeed if nothing else happened in between (0.0 when it would succeed now).
- A cost above `burst` can never be granted: `try_acquire` returns `False`, `wait_time` returns `math.inf` and
  `acquire` raises `ValueError`.
- `refund` gives tokens back, but never raises the bucket above `burst`.
- Keep the public API as it is.

The clock is the host's monotonic clock in production but a wall clock in some deployments, where NTP can step it
backwards. A backwards step must never create tokens or leave the bucket stuck: the bucket keeps what it had and
accrues from the new reading onward.

## `backoff.py`

Fix the retry scheduling in `backoff.py`.

Bug report: the object store answered 429 with `Retry-After: 120`. Our client retried after a few seconds (and never
later than 30 s, our `max_delay`), got 429 again, and burned through its attempts. When a server tells us when to
come back, we have to listen.

Contract for `RetryPolicy.next_delay(failures, elapsed, retry_after=None)` (and so for `call_with_retries`):
- `max_attempts` is the total number of times the callable may be called, the first call included.
- Without a server hint, the delay after the n-th failure is the nominal delay `min(max_delay, base * factor**(n-1))`;
  with `jitter` it is `rng() * nominal` instead, so it always lies in `[0, nominal)` (one `rng()` draw per delay).
- A server's `retry_after` replaces that delay with exactly `retry_after` seconds: no jitter, no `max_delay` cap.
  A `retry_after` of zero or less (clock skew between us and the server) means retry at once: a delay of 0.0.
- With a `deadline`, no attempt may start more than `deadline` seconds after the first one started. A computed delay
  that would cross the deadline is shortened to end exactly at it; when no time remains, or a server's `retry_after`
  would cross the deadline, give up (`None`).
- Keep the public API as it is.
