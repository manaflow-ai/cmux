# nightly.yml, jobs `nightly-next-one` and `nightly-next-one-publish`: the signer hands publication to a pool runner

Leo, 2026-12-11: "signer only signs, compile anywhere". RFD 0217 moves every non-signing step off the signing Mac.
This cut moves nightly-next-one's publication tail (the publish lease, release notes, the final publication gate,
the R2 download, feed and language-pack writes, the feed read-back, the variant and tested-digest uploads and the
refusal check) into `nightly-next-one-publish` on the pool runner that `publish-nightly` already publishes from. It
picks forward #77582, which split the same job before the prebuild and presign jobs existed.

- The signer selects the build as before (`one-job.sh source`). That step now also writes `publish-handoff/`: its
  outputs and the build's `NIGHTLY_*`/`CHANNEL_*` environment (one line each, nothing named like a key, token or
  secret). The signer uploads `nightly-out`, `final-dmg`, `tested`, `cef-runtime`, `language-packs` and
  `publish-handoff` as `nightly-next-one-publish-RUN-ATTEMPT` (retention 1 day).
- `nightly-next-one-publish` runs whenever nightly-next-one ran. When nightly-next-one did not succeed, its first
  step fails, so readers of the publication result see `failure` as before. When the signer left its slot or selected
  no build (`source != own`), the job sets `LEFT_SLOT` and skips every publication step, as the signer did.
- It forwards every nightly-next-one output, so the downstream jobs read `needs.nightly-next-one-publish` alone.
  `release-unadopted-nightly-next-source` still reads nightly-next-one: it releases the signer's reservation.
- The in-job .pkg (`one-pkg`) and its notary-key fence are gone from nightly-next-one. `nightly-next-pkg` builds the
  package for every published build whose record has no `one_pkg`, as it already did for builds that skipped it.
  The newer-push hand-off after the feed goes with it: the signer now frees the Mac before publication.
- The deltas inputs and the bundle size budget stay on the signer (they read the signed app and mount the final
  DMG) and run before the hand-off. The size budget compares with the current GitHub release asset instead of the
  just-written feed. The deltas job still waits for a written feed: the publish job's `deltas` output requires it.
