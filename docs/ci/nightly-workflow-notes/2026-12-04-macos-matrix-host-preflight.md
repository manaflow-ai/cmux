# macOS matrix: host preflight before the DMG wait

On 2026-12-03 (runs 47187656696..47231628853) the macOS VM matrix host was short of disk. The gate learned that only
after the DMG came: the first image's fetch ran in the background during the DMG wait, and its result was read when the
DMG was there. Each nightly waited out its build and then its matrix to learn that the host had no room, and no
cmux NEXT nightly published for 7 h.

Now `scripts/ci/nightly-steps/macos-matrix-gate.sh` does a host preflight before it waits for the DMG:

- Tart must answer `tart list` in 60 s, else the leg is cannot-run.
- The largest image of the leg is cached or fetched now. A host that cannot hold it above its floor, after the LRU
  eviction and the reclaimer, says noroom now.

So a host problem gives its verdict (the fallback leg, or "gate skipped: infra") while the build is still running.
The fetch itself is the same as before; only its result is read before the wait, not after it. A fetch that failed
for another reason (the network) is tried once more after the DMG arrives, as before.
