# nightly-next publish critical path: the pick beside resolve, the hedge placed after the build (2026-12-04)

Where: nightly.yml `pick-nightly-next-signer` (`needs`, `if`), the new `place-nightly-next-hedge`
(scripts/ci/nightly_next_hedge_place.py), `nightly-next-hedge` (`needs`, `if`, `runs-on`) and
`nightly-next-hedge-verdict` (its `if` and HEDGE_HOST).

Leo, 2026-12-03: "yikes we need to be able to think of ways to get allllll those down, p95s included, p50s included".

The publish critical path of a nightly-next push run (13 runs, 2026-12-03 18:58Z to 2026-12-04 01:31Z, job times from
the Actions API): decide (ends +58 to +104 s) -> resolve-nightly-cmux-tui-client (+113 to +256 s) ->
pick-nightly-next-signer (39 s p50, ends +151 to +308 s) -> nightly-next-one (build 488 to 686 s, notarize 244 to
272 s, launch smoke 24 to 271 s, the deltas join 40 to 153 s, the macOS matrix verdict wait 1 to 493 s, publish).
The hedge, the delta jobs, the dSYMs, the release notes and the reel are after the feed or beside it: signals.

Two serial waits that were not work:

1. The pick waited for resolve, though it reads only the runner census and the open loop runs, never resolve's
   outputs. It now needs only decide and runs beside resolve; nightly-next-one still needs resolve and keeps its
   superseded and already-published checks. Saves the pick's ~40 s on every run. A superseded run's pick is seen by
   another run's pick as a pending claim only until its nightly-next-one is listed as skipped.
2. The hedge took the build's Mac. Since cmux#70704 nightly-next-one takes any glaeda-trusted-next-signing runner,
   but the hedge kept the pick's pin for "the other signer Mac", and both jobs were created in the same second. Run
   47196140840: the build landed on ultra1 and waited 496 s in glaeda's start hook for its own hedge ("held by
   fast-0: ultra1-glaeda nightly-next-hedge (run 47196140840)"). Run 47222493715: the hedge took ultra1 at +210 s and
   the build queued until +687 s. place-nightly-next-hedge now waits (one jobs read every 15 s, at most 10 min, on
   the Linux pool) until nightly-next-one has a runner, then gives the hedge a picked signer Mac the build is not on:
   the hedge's pick when the build went elsewhere, else the Mac picked for the build; else no hedge that run. The
   hedge's compile is unchanged; it only never takes a Mac the build waits for.

nightly.yml room for the new job: the ten copies of the JIT Linux `runs-on` are one anchor (`&nightly-jit-runs-on`).

Not changed here: the macOS VM matrix's daily cadence (cmux#73982, its own lane); the 3601 s wait of run
47190818842's nightly-next-one on a fleet host ("a fleet build holds the host lock": glaeda's runner took a signing job
while its host lock was held, an hq runner-hook matter).

Tests: tests/test_nightly_next_hedge_place.py.

## Gate the hedge on primary progress

A primary that finishes Release or installs a prebuilt app already has a compile verdict. Wait for failure or a
stalled phase before using the second signer. The observer gives runner setup five minutes and any other active
phase 30 minutes. After ten minutes without a runner, 45 minutes without a verdict, or repeated failed reads,
the optional hedge skips. The placement still requires a different signer. Neither the diagnostic build nor its
split-verdict job gates signing or publication.
