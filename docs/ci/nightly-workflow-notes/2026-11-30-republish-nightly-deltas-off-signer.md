# 2026-11-30-republish-nightly-deltas-off-signer

`republish-nightly-deltas` only downloads signed results and publishes them. It runs on the Linux publisher route.

The Finish tail now separates preparation from signing. `generate-nightly-deltas` prepares the DMG, feed and unkeyed delta handoff on the ordinary nightly route; `sign-nightly-deltas` consumes that handoff and uses the Sparkle key on the signing route. `prepare-nightly-next-pkg` extracts the published app and builds an unsigned package on the ordinary nightly route; `nightly-next-pkg` signs and notarizes it on the signing route.

This keeps credential access confined to the short signing phases while the longer downloads, delta generation and package construction run in parallel with the signer queue.