# 2026-11-30-republish-nightly-deltas-off-signer

Above `runs-on:` of job `republish-nightly-deltas` in `.github/workflows/nightly.yml`.

Leo: "the publishing notarizing step, like that doesn't need to take over the entire machine ... give it relatively ample for its needs, reservations ... Just keep the train going like 24/7, constantly."

Measured 2026-11-29: the post-publish tail held a signer Mac for about 35 minutes per build (nightly-next-deltas 15, nightly-next-pkg 1, generate-nightly-deltas 5-9, republish-nightly-deltas 10 with 4 minutes of runner wait and 4 of download), against about 23 for compile and sign. With two signers the next build's picker logged "no signer is free: busy only with a signer tail job".

nightly-next-deltas and generate-nightly-deltas are not duplicates. The first ships the 3 nearest deltas; the second adds only the ~1 and ~3 day bases (NIGHTLY_DELTAS_NEAREST_SHIPPED). generate-nightly-deltas signs, so it stays on the signer.

republish-nightly-deltas only downloads results and uploads to R2 and the feed. It needs no Mac, so on nightly-next it takes the Linux publisher label (as the other tracks already do). `vars.NIGHTLY_NEXT_REPUBLISH_ON_SIGNER == 'on'` restores the signer route (then CI_NIGHTLY_MINI_PUBLISHER applies as before).

2026-12-05: `NIGHTLY_NEXT_REPUBLISH_ON_SIGNER` was set nowhere, so #75070 folded the switch out of `runs-on`; the job now runs on the Linux nightly label on every ref, and no variable puts it back on a signer.

Patched; root fix still open: generate-nightly-deltas and nightly-next-deltas still occupy a signer, and nightly-next-deltas downloads the DMG the same Mac built.
