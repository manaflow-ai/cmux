# The live code variant leaves the signer for everything but signing (2026-12-13)

RFD 0217 asks that the signing Mac run only steps that need a signing identity or notary credentials
(`cicd.nightly_signer_nonsign_steps`). sign-live-code-variant used to download the overlay, graft it into the
published nightly's app, upload the module outputs to R2 and publish the variant, all while holding the signer.

The job is now four:

- **prepare-live-code-variant** (pool Mac): downloads the overlay (parallel ranges, then the plain download), grafts it
  into the published nightly's app with `live-code-variant.sh graft`, packs the unsigned app with
  `live-code-variant.sh pack` and uploads it as `live-code-variant-unsigned-<build>`.
- **sign-live-code-variant** (signer): downloads that artifact, `live-code-variant.sh unpack-sign` signs it as the
  nightly is signed, notarizes and staples the app and DMG, and uploads the DMG as `live-code-variant-signed-<build>`.
  Output `signed` is true only after that upload.
- **upload-live-code-modules** (Linux secret runner): uploads the module outputs to R2 straight from the overlay,
  beside the signer's Apple wait (this replaces `upload-start`).
- **publish-live-code-variant** (Linux secret runner): downloads the signed DMG and the overlay, then runs
  `live-code-variant.sh publish` with `LIVE_CODE_MODULES_UPLOADED=true` when the modules job passed, so the record is
  still the last write and names both files.

To keep nightly.yml under its byte budget (tests/test_ci_workflow_file_size.py), three inline bodies moved to
scripts with the same text: nightly-shipping-summary's summary (`scripts/ci/nightly-steps/shipping-summary.sh`, now
fetched through the run's scripts artifact like the other publish jobs), and build-sign-notarize-nightly's manual
source fence and keychain-controls install (`sign-manual-source-fence.sh`,
`sign-install-current-keychain-controls.sh`). The mirror read step is shared as `&nightly-scripts-mirror`.
