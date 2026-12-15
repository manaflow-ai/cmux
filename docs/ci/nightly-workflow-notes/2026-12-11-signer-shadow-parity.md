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
- "Compare the signer shadow with the live signed app" (`mode: compare`, after the signed app is restored) waits up
  to five seconds for the shadow job. A queued or running job gets a “not finished” entry. Run 49144872492
  spent ten minutes waiting for a queued shadow. A two-minute step limit also bounds client setup, log retrieval
  and comparison. For a completed job it compares the manifest with the live app's and writes match or MISMATCH to the job
  summary. The fields compared, for each Mach-O, are the identifier, the Team ID, the entitlements and the designated
  requirement. CDHashes and timestamps differ between two signings by design.
- The step is continue-on-error, so a mismatch shows in the summary and as a warning but does not fail the nightly.
- Two known input differences are handled:
  - The shadow signs the app as packaged before the channel identity step, so its main bundle id is read as live's.
    Only the whole identifier is renamed, not helpers' own identifiers.
  - Live moves the Chromium runtime and the packs out of the bundle when they are on. Mach-Os that only one side has
    are counted, not compared.

2026-12-13: the compare step runs after "Restore signed app". Before it, `signed/` is empty, so run 49126218544 read "Signer shadow parity: not run (no live signed app at signed/cmux NIGHTLY.app)" and compared nothing.
