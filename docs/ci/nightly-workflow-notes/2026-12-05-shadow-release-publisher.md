# shadow-release-publisher (2026-12-05)

RFD 0217 (the simplest CI and release pipeline that could work), part 6: the release publisher as a
merge-event consumer, run first as a shadow.

Since 2026-12-06 the job waits for publish-nightly, reads the feed named by decide's feeds output, has
15 min and checks out blobless. Run 47649534508's row compared against the feed as it was before that
run published (real build 3752664687401, shadow build 4764953450801), because the job ran before
publish-nightly wrote the feed; run 47636171499's job spent its whole 5 min in the 60-commit checkout on a
slow runner and was cancelled before it wrote a row.

Per run on nightly-next (one per landing), after nightly-next-one ends or is skipped, the job walks the
newest 40 first-parent commits, computes each one's app-input digest (`scripts/ci/app_input_digest.py`)
and picks the newest commit whose digest has a build manifest
(`nightly-next/builds/app/<digest>/manifest.json`, written by `app_build_manifest.py` after a notarized
publish, cmux#56726 and #64429). It writes:

- `nightly-next/shadow/appcast.xml`: the pick's item. No app reads this prefix.
- `nightly-next/shadow/compare/<run_id>.json` and `nightly-next/shadow/latest.json`: the pick
  (commit, digest, bundle SHA-256) beside the real feed's newest item (build, source commit, digest,
  bundle SHA-256 from that digest's manifest) and `match` (true, false, or null when a side has no
  manifest).

It reads only git and the R2 store (no GitHub API), runs on the Linux pool, has a 5 min bound, is
`continue-on-error`, and its script exits 0 on every error, so it cannot hold or change a publish.
The switch (the real feed written by this consumer) waits until the comparison rows match.
