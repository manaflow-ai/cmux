# sign-live-code-variant reads the overlay over parallel ranges (2026-12-01)

sign-live-code-variant failed in run 46576744096 (NIGHTLY 4657674409601, glaeda-1): "Download the live code
overlay" started at 05:35:08Z on the 237 MB `live-code-<build>` artifact and failed at 05:54:52Z with "Artifact
download failed after 5 retries". actions/download-artifact reads the blob over one connection and restarts the
whole file on each retry, so a stalled transfer spends about 20 minutes and then fails. The same failure hit
publish-nightly-next-github's 251 MB variant read in run 46198898199 (2026-11-28, 23:36 -> 23:56Z).

Now build-live-code-variant exports the upload's `artifact-id` and `artifact-digest` (from whichever upload try
succeeded), and the signing job first reads that exact ZIP with `scripts/ci/parallel_artifact_download.py`
(`ARTIFACT_PRODUCT_KIND=live-code`), the transport ci-macos.yml's test-product consumers already use: 16 range
requests, each retried and cut after 60 s of silence, a 6-minute deadline, the provider SHA-256 checked, and the
ZIP's two members (`overlay.tar.gz`, `live-code-modules-<commit>.tar.gz`) required by name. Any miss leaves the
destination untouched and the unchanged actions/download-artifact step runs as before. The overlay now lands in
`$RUNNER_TEMP/live-code` (the transport's destination), and prepare and publish read it there.

The job gains `actions: read` (the artifact ZIP endpoint); it has no write scope added.
