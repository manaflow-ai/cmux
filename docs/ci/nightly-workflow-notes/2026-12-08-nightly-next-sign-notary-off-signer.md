# nightly-next: codesign on the signer; notarize, DMG and publication off it (2026-12-08)

Ask (Leo): "cant we just move the step onto a base m4"

Step 3 of `docs/design/signer-service.md` (the signer only signs). The signer used to hold one whole Mac for the
whole publication (about 38 min on the 2026-12-08 09:43Z run: build 893 s, codesign 80 s, notarize through final
DMG 493 s, publish about 6 min). Now there are four jobs:

| Job | Runner | Secrets | Does |
|---|---|---|---|
| `nightly-next-sign-app` | signer, push slot | the existing prefix's, the signing identity | build or take the prebuilt app, codesign, hand off |
| `nightly-next-notary-app` | trusted build pool | notary key only | notarize and staple the app, unsigned DMG around it |
| `nightly-next-sign-dmg` | signer | signing identity only | sign the DMG (no Apple wait) |
| `nightly-next-one` | trusted build pool | notary key + the publication secrets it had | notarize and staple the DMG, smokes, publish |

- The hand-off (`scripts/ci/nightly-steps/split-handoff.sh`) carries the signed app, the SSH daemon assets, the
  language and Chromium runtime packs, the shadow manifest, and every variable the prefix steps set through
  GITHUB_ENV, never a name that reads like a credential (public keys excepted).
- `nightly-next-one` hands the DMG to `notarize-nightly-dmg.sh` as a continuation (`CMUX_NOTARY_CONTINUE_STATE`,
  `stapled_app=true`), the path the recovery job already uses; that path signs nothing, so it no longer asks for the
  signing inputs.
- The source reservation is adopted and released under `nightly-next-sign-app`'s job id (released by that job on
  failure, by `nightly-next-one` otherwise).
- Supersedes the 2026-11-29 finding that kept one job; its hop cost (32-63 s per artifact hop) and research#5900
  (the 12-hop split ran past 1 h) are the risks this split carries: two extra signer pickups and three hand-offs.
  The signer-service.md gate (p50 <= 1370 s, p90 <= 1733 s over >= 20 runs, no sign wait over 60 s) decides whether
  it stays. The first real numbers come from the first nightly-next push after merge (the release environment admits
  only that branch, so a PR cannot dry-run it).
- Stage 2 (not here): the prefix (build, store signing, Sparkle key derive) moves off the signer too, so its visit
  holds only the signing identity.
