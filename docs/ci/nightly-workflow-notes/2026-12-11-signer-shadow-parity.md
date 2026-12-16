# nightly.yml: signer shadow parity

The signer design's step 3, "parity in shadow": the fleet's sign worker signs a copy of the night's app through
the signer, and the nightly compares it with the app its live step signed. Everything stays behind
`vars.NIGHTLY_SIGNER_SHADOW == 'on'`, and nothing the shadow makes ships.

- "Sign a copy on the fleet's sign workers (shadow)" (`mode: submit`, before any signing secret) uploads the
  unsigned app and submits `scripts/ci/nightly-sign-shadow.sh`. That script runs the live
  `scripts/sign-cmux-bundle.sh` with `CMUX_CODESIGN_TOOL` set to the signer's `codesign-via-signer`, so every
  `codesign --sign` call (one per helper, framework and app, with the same per-helper entitlements) is made by the
  signer. It then notarizes, staples and runs spctl, and ends its log with a per-Mach-O manifest line
  (`scripts/signed-app-manifest.py manifest --encode`).
- "Record the live signed app for the signer shadow compare" (`mode: record`, after the signed app is restored)
  waits for nothing: it writes the submitted shadow step's id and the live app's manifest
  (`signed-app-manifest.py manifest --encode`, about 2 KB) to the job's outputs `shadow_step` and `shadow_live`.
- The job `signer-shadow-compare` (`mode: compare`, on the nightly-only pool like `decide`, not the signer; its
  `id-token: write` reaches the controller's public route, so it is a credentialed control) waits up to
  20 minutes for the shadow step, then compares its manifest with the live one and writes match or MISMATCH to its
  job summary. The fields compared, for each Mach-O, are the identifier, the Team ID, the entitlements and the
  designated requirement. CDHashes and timestamps differ between two signings by design. A step still queued or
  running at the deadline gets a "not finished" entry.
- The record step and the compare job are continue-on-error, so a mismatch shows in the summary and as a warning but does not fail the nightly.
- Two known input differences are handled:
  - The shadow signs the app as packaged before the channel identity step, so its main bundle id is read as live's.
    Only the whole identifier is renamed, not helpers' own identifiers.
  - Live moves the Chromium runtime and the packs out of the bundle when they are on. Mach-Os that only one side has
    are counted, not compared.

2026-12-13: the compare step runs after "Restore signed app". Before it, `signed/` is empty, so run 49126218544 read "Signer shadow parity: not run (no live signed app at signed/cmux NIGHTLY.app)" and compared nothing.

2026-12-15: the compare moved off the signer into `signer-shadow-compare`. The shadow notarizes too, so it ends
minutes after the live job reaches the compare: run 49545050424's 5 s wait read "not finished" while the shadow
signed, notarized and matched (34 Mach-Os, 0 differences, compared by hand). A longer wait in the live job would
hold the signing Mac and delay publish; the separate job holds neither.
