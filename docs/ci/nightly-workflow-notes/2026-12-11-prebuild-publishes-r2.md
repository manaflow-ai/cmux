# The prebuild publishes its hand-off to R2, and a failed publish fails the build

Run 48757528629 (2026-12-11): `nightly-next-build` packed the app and uploaded the GitHub artifact, but no step
ever ran `nightly_prebuild.py publish`, so R2 had no `cmux-prebuilt-app.json`. The signer's take found no R2 copy,
fell back to the 723 MB GitHub artifact at about 1 MB/s and timed out, and Leo's NIGHTLY stayed on the old build.

`Publish the prebuilt app to R2` runs right after `Pack the prebuilt app`, in the shared prebuild steps (so both
`nightly-next-prebuild` and `nightly-next-build` run it). It has no `continue-on-error`: a publish that fails
(missing keys, endpoint, bucket, or an upload error) turns the build job red with the error annotation from
`nightly_prebuild.py publish`, instead of handing the signer a GitHub-only copy it cannot download in time. The
step uses the `NIGHTLY_NEXT_R2_ACCESS_KEY_ID`, `NIGHTLY_NEXT_R2_SECRET_ACCESS_KEY`, and
`NIGHTLY_NEXT_R2_ACCOUNT_ID` repository secrets because the `ci-routing-agent` environment leaves the legacy
`CI_CACHE_R2_*` secret names empty. Run 48793725119 proved the old mapping by reporting missing AWS credentials and
an endpoint of `https://.r2.cloudflarestorage.com`.

The signer side (cmux-infra overlay `nightly_prebuild.py take`) reads only R2 or the direct LAN hand-off, never the
GitHub artifact download.

Detector: `tests/test_nightly_prebuild_publishes_r2.py`.
