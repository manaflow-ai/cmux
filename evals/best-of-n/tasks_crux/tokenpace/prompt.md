Fix `tokenpace.py`, the token-bucket limiter the agent gateway uses to pace model calls per key.

Bug report: "Our host clock stepped back 5 seconds (NTP) and then caught up. Right after, a key with rate 1/s and
burst 2 was allowed 7 calls in a row instead of 2."

The module docstring is the contract: every rule in it holds, not only the reported one. Keep the public API.
