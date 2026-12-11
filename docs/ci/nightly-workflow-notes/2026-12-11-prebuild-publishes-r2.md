# The prebuild publishes its hand-off to R2 when its job has the CI-cache keys

Run 48757528629 (2026-12-11): `nightly-next-build` packed the app and uploaded the GitHub artifact, but no step
ever ran `nightly_prebuild.py publish`, so R2 had no `cmux-prebuilt-app.json`. The signer's take found no R2 copy,
fell back to the 723 MB GitHub artifact at about 1 MB/s and timed out, and Leo's NIGHTLY stayed on the old build.

`Publish the prebuilt app to R2` runs right after `Pack the prebuilt app`, in the shared prebuild steps (so both
`nightly-next-prebuild` and `nightly-next-build` run it), as `python3 scripts/ci/nightly_prebuild.py publish`.

The `CI_CACHE_R2_*` secrets live only in the `ci-cache-writer` environment, and `NIGHTLY_NEXT_R2_*` only in
`release-next`; the prebuild jobs run in `ci-routing-agent`, where both sets expand empty. Run 48805536335 (and
48793725119 before it) uploaded to `https://.r2.cloudflarestorage.com`, failed, and so skipped the GitHub artifact
upload and the direct LAN seed: the signer's take then had nothing at all. cmux-infra's `publish` (cmux-infra#5514)
therefore:

- with none of the three keys, warns (`nightly prebuild R2 publish skipped`) and exits 0, so the artifact upload
  and the direct LAN seed still run;
- with only some keys, or no `vars.CI_CACHE_R2_BUCKET`, fails naming what is empty;
- with all of them, publishes, and an upload failure fails the build.

Giving this job the CI-cache keys is a secrets-scope decision for their owner, not a workflow edit.

The signer side (cmux-infra overlay `nightly_prebuild.py take`) tries R2, then the direct LAN hand-off, then the
GitHub artifact (cmux-infra 21d5e8803b).

Detector: `tests/test_nightly_prebuild_publishes_r2.py`; cmux-infra `tests/test_nightly_prebuild.py` `R2PublishKeys`.
