# sign-live-code-variant's parallel overlay read takes the CI pool tokens (2026-12-06)

Run 47727630581 (NIGHTLY 4772763058101, glaeda-1) failed in sign-live-code-variant: "Download the live code overlay
(parallel ranges)" missed 0.6 s after it started with `HTTPError: HTTP Error 403: Forbidden`, and the
actions/download-artifact fallback read the 245 MB overlay over one connection for 10 minutes and failed after 5
retries. Run 47653087497 missed the same way. Runs where the parallel read got through (47693082357, 47736886324)
moved the same ZIP in about 234 s.

The 403 came from the transport's first REST call (the artifact's metadata) on `github.token`, which draws on the
repository installation's shared REST bucket; when CI is busy that bucket is spent and GitHub answers 403 with
`actions: read` granted (cmuxterm-hq docs/handbook/own-run-state-read-over-the-shared-rest-bucket.md).

Now the step also passes `GH_TOKEN_SPARES` (the CI pool tokens, each its own hourly bucket, as the job's other
artifact readers do), and `scripts/ci/parallel_artifact_download.py` moves a refused metadata or redirect call to
the next token at once, logging GitHub's message and `X-RateLimit-*` headers through `scripts/ci/github_refusal.py`.
The blob range reads are unchanged (signed URLs, no token). The job runs no PR code (nightly-next only).
