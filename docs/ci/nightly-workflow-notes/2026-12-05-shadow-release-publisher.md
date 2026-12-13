# Shadow release publisher

After either publication path reports a feed write, the shadow job passes that writer's
build number and source commit to `scripts/ci/shadow_release_publisher.py`. Sampling the
newest feed entry at comparison time can measure a later run. A skipped publication
has no build to compare and produces no comparison row.

The pick remains independent. Starting at the workflow commit, the script walks the
first-parent history and picks the newest app input digest with a build manifest.
The signed feed supplies a copy of the exact item when available. The shadow feed
lives at `nightly-next/shadow/appcast.xml` and no app reads it.

The script writes `nightly-next/shadow/compare/<run_id>.json` and
`nightly-next/shadow/latest.json`. Check `comparison_target` before pooling results.
A publication comparison uses bundle hashes when the manifest identifies the
published build, then falls back to build numbers. A missing pick is inconclusive.

The job runs after publication, has a fifteen-minute timeout and tolerates failure.
It cannot change the live feed.
