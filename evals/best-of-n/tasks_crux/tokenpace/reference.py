"""Token-bucket pacing for model calls, one bucket per key.

Bucket(rate, burst): starts full (burst tokens). Before any allow or retry_after at time `now` it refills `rate`
tokens per second elapsed since the latest time it has seen, capped at `burst`. Time never runs backward for a
bucket: an earlier `now` adds nothing and the latest seen time stays where it was.

allow(now, cost=1) takes `cost` tokens and returns True if that many are there, else takes nothing and returns
False. A cost above burst raises ValueError, as do cost, rate or burst <= 0.
retry_after(now, cost=1): seconds from `now` until allow(now + s, cost) would succeed (0.0 if now); changes nothing.

Limiter(rate, burst): a bucket per key, full at first use. forget_idle(now) drops buckets full at `now`, returns
the count dropped. Only a call that can succeed counts as a use: a Limiter.allow that raises, and any
Limiter.retry_after on a key with no bucket (answered as a full bucket would), leave no bucket behind.
"""
from __future__ import annotations


class Bucket:
    def __init__(self, rate: float, burst: float):
        if rate <= 0 or burst <= 0:
            raise ValueError("rate and burst must be positive")
        self.rate = rate
        self.burst = burst
        self.tokens = float(burst)
        self.seen: float | None = None

    def _level(self, now: float) -> float:
        if self.seen is None or now <= self.seen:
            return self.tokens
        return min(self.burst, self.tokens + (now - self.seen) * self.rate)

    def _advance(self, now: float) -> None:
        self.tokens = self._level(now)
        if self.seen is None or now > self.seen:
            self.seen = now

    def _check_cost(self, cost: float) -> None:
        if cost <= 0:
            raise ValueError("cost must be positive")
        if cost > self.burst:
            raise ValueError(f"cost {cost} exceeds burst {self.burst}")

    def allow(self, now: float, cost: float = 1) -> bool:
        self._check_cost(cost)
        self._advance(now)
        if self.tokens >= cost:
            self.tokens -= cost
            return True
        return False

    def retry_after(self, now: float, cost: float = 1) -> float:
        self._check_cost(cost)
        level = self._level(now)
        if level >= cost:
            return 0.0
        wait = (cost - level) / self.rate
        if self.seen is not None and now < self.seen:
            wait += self.seen - now  # refill only starts once the clock is back past the latest seen time
        return wait

    def full_at(self, now: float) -> bool:
        return self._level(now) >= self.burst


class Limiter:
    def __init__(self, rate: float, burst: float):
        Bucket(rate, burst)  # validate
        self.rate = rate
        self.burst = burst
        self.buckets: dict[str, Bucket] = {}

    def bucket(self, key: str) -> Bucket:
        if key not in self.buckets:
            self.buckets[key] = Bucket(self.rate, self.burst)
        return self.buckets[key]

    def allow(self, key: str, now: float, cost: float = 1) -> bool:
        if key not in self.buckets:
            Bucket(self.rate, self.burst)._check_cost(cost)
        return self.bucket(key).allow(now, cost)

    def retry_after(self, key: str, now: float, cost: float = 1) -> float:
        b = self.buckets.get(key) or Bucket(self.rate, self.burst)
        return b.retry_after(now, cost)

    def forget_idle(self, now: float) -> int:
        idle = [k for k, b in self.buckets.items() if b.full_at(now)]
        for k in idle:
            del self.buckets[k]
        return len(idle)
