# publish-nightly: off the signer (RFD 0217, the signer only signs)

Leo asked that the signer only signs and compiling runs anywhere. Before: `publish-nightly` ran on
`glaeda-trusted-next-signing` behind the whole-Mac claim (`hold-the-whole-mac`, `signing-runner-claim.sh`), so a
publish held a signer while it downloaded artifacts, uploaded release assets, wrote the feed and moved tags.

It holds no signing key: no Developer ID certificate, no notary key and no Sparkle private key. Its secrets are the
release App token and the R2 upload keys, which are environment secrets that any job in the same environment
reads. So it now runs on the trusted nightly-only build pool (`vars.CI_NIGHTLY_ONLY_RUNNER`, default
`glaeda-nightly-only-m4pro`), the same route as `nightly-next-build` and `nightly-next-hedge`: trusted refs only,
no PR code, so the publish credentials' exposure is unchanged. It takes no whole-Mac claim and leaves
`SIGNING_JOBS` (`scripts/ci/signing_runner.py`, a cmux-infra copy: edited there in cmux-infra#5306). Forks still publish on `ubuntu-24.04`.

Still on the signer, and why (hq `docs/design/signer-service.md`: the keys stay with the signer):

- `build-sign-notarize-nightly`, `recover-nightly-next-notarization`, `sign-live-code-variant`: codesign and notarize.
- `nightly-next-one`: compiles nothing since 2026-12-09 (`nightly-next-build` does); it still smoke-launches, verifies
  and publishes after signing. Next cut: those steps to the pool behind the signed DMG's sha256.
- `nightly-next-deltas`, `generate-nightly-deltas`: they hold the Sparkle key (cmux#78956 undid the move to the
  shared pool). Next cut: BinaryDelta keyless on the pool (`appcast-with-nearest-deltas.sh prebuild`), the signer
  only signs the items.

Rollback: revert this change (pointing `vars.CI_NIGHTLY_ONLY_RUNNER` at a signer label is not enough: the claim step is gone).
